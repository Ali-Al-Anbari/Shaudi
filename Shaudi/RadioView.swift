//
//  RadioView.swift
//  Shaudi
//

import SwiftUI

// MARK: - Starting stations

@MainActor
enum RadioLauncher {
    /// Plays a station from where it left off, from its song, or from `song`. Playback starts the way any song does;
    /// nothing here waits for a recommendation.
    static func play(
        _ station: RadioStation, resume: Bool, from song: RadioSongRef? = nil, store: RadioStationStore, playback: PlaybackManager
    ) {
        let resumed = (resume ? station.resumePoint : nil).map {
            RadioSongRef(identity: $0.identity, videoID: $0.videoID, artworkURL: $0.artworkURL ?? station.artworkURL)
        }
        let first = song ?? resumed ?? RadioSongRef(identity: station.seedIdentity, videoID: station.seedVideoID, artworkURL: station.artworkURL)
        // Resume continues the same song at the same second; starting over forgets where it was.
        let resumeAt = resume ? station.resumeSeconds : nil
        if !resume { store.forgetPosition(for: station.id) }
        let track = PlayableTrack(
            youtubeVideoID: first.videoID, title: first.identity.title, channelTitle: first.identity.artist,
            thumbnailURL: first.artworkURL, duration: nil
        )
        playback.prepareForManualSearchPlayback()
        playback.playRadioStation(
            stationID: station.id, seed: station.seedIdentity, seedVideoID: station.seedVideoID,
            start: track, startIdentity: first.identity, tuning: store.tuning(for: station),
            recentlyPlayed: station.recent.map(\.identity),
            seeds: station.seeds, exclusions: station.exclusions, resumeAt: resumeAt
        )
    }

    /// The song as the listener will see it: "Queen — Bohemian Rhapsody", not "Queen - Bohemian Rhapsody (Official Video)".
    static func identity(for result: YouTubeSearchResult, query: String) async -> SongIdentity {
        if let learned = await PersistentYouTubeResolutionCache.shared.learnedIdentity(forVideoID: result.youtubeVideoID) { return learned }
        let seed = RecommendationSeed(
            youtubeVideoID: result.youtubeVideoID, rawTitle: result.title, displayedArtist: nil,
            sourceChannel: result.channelTitle, userArtistOverride: nil, searchQuery: query
        )
        return seed.songIdentity
    }
}

extension RadioStationStore {
    /// Lets the store and the player talk to each other without either knowing the other's internals.
    func connect(to playback: PlaybackManager) {
        playback.radioSongStartedHandler = { [weak self] id, identity, videoID, artwork in
            self?.recordPlayed(stationID: id, identity: identity, videoID: videoID, artworkURL: artwork)
        }
        tuningDidChange = { [weak playback] id, tuning in playback?.updateRadioTuning(tuning, for: id) }
        contentDidChange = { [weak self, weak playback] id in
            if let station = self?.station(id) { playback?.updateRadioStation(station) }
        }
        if positionTracker == nil { positionTracker = RadioPositionTracker(store: self, playback: playback) }
    }
}

// MARK: - Radio tab

struct RadioView: View {
    @EnvironmentObject private var playbackManager: PlaybackManager
    @EnvironmentObject private var appearanceSettings: AppearanceSettings
    @ObservedObject private var store: RadioStationStore
    @StateObject private var search = RadioSearchModel()
    @StateObject private var connectivity = RadioConnectivity()
    @StateObject private var stationViewport = PreResolutionViewport(owner: "radio.savedStations", context: .savedStations, priority: .background)
    @State private var path: [UUID] = []
    @State private var startingID: String?
    @State private var startError: String?
    @State private var showsDefaults = false
    @State private var showsPlaylistPicker = false
    @State private var renaming: RadioStation?
    @State private var deleting: RadioStation?
    @State private var isAskingToDelete = false
    @State private var launched = 0
    @State private var light: Color?
    @FocusState private var searchFocused: Bool
    @Namespace private var covers
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(store: RadioStationStore? = nil) {
        _store = ObservedObject(wrappedValue: store ?? .shared)
    }

    /// The station that played last lies on top; the others follow, pinned ones first.
    private var stations: (last: RadioStation?, others: [RadioStation]) {
        let sorted = store.sorted
        let last = sorted.filter { $0.lastPlayedAt != nil }
            .max { ($0.lastPlayedAt ?? .distantPast) < ($1.lastPlayedAt ?? .distantPast) }
        return (last, sorted.filter { $0.id != last?.id })
    }

    var body: some View {
        let stations = stations
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    header
                    SearchField(text: $search.query, prompt: "Start a station from a song", onSubmit: search.retryIfFailed)
                        .focused($searchFocused)
                        .padding(.top, 6)
                    if !connectivity.isOnline {
                        hint("You’re offline. Saved stations still open; a new one needs a connection.", systemImage: "wifi.slash")
                    }
                    if let startError { hint(startError, systemImage: "exclamationmark.circle") }

                    if !search.trimmed.isEmpty {
                        RadioSongResults(
                            search: search, isOnline: connectivity.isOnline, busyID: startingID,
                            hint: "Pick the song to start from", choose: start
                        )
                        .padding(.top, 14)
                    } else if store.stations.isEmpty {
                        emptyNote
                    } else {
                        if let last = stations.last { lastStation(last).padding(.top, 28) }
                        if !stations.others.isEmpty { grid(stations.others).padding(.top, 34) }
                    }
                }
                .padding(.horizontal, ShaudiTheme.margin)
                .padding(.bottom, 16)
            }
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.immediately)
            .pageRoom(light: light.map(ShaudiTheme.roomLight))
            .toolbarVisibility(.hidden, for: .navigationBar)
            .navigationDestination(for: UUID.self) { id in
                RadioStationView(stationID: id, store: store)
                    .navigationTransition(.zoom(sourceID: id, in: covers))
            }
        }
        .tint(appearanceSettings.primaryTextColor)
        .sheet(isPresented: $showsDefaults) { RadioDefaultsView(store: store) }
        .sheet(isPresented: $showsPlaylistPicker) { RadioPlaylistPicker(onPick: start) }
        .sheet(item: $renaming) { RadioRenameSheet(station: $0, store: store) }
        .alert("Delete “\(deleting?.displayName ?? "")”?", isPresented: $isAskingToDelete, presenting: deleting) { station in
            Button("Delete", role: .destructive) { withAnimation { store.delete(station.id) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(RadioStation.deletionNote)
        }
        .onChange(of: store.openRequest?.token) { _, token in
            if token != nil, let id = store.consumeOpenRequest() { path = [id] }
        }
        .onAppear {
            if let id = store.consumeOpenRequest() { path = [id] }
            stationViewport.attach(playbackManager)
        }
        .onDisappear { stationViewport.reset() }
        .sensoryFeedback(.success, trigger: launched)
        .task(id: stations.last.map(RadioLightKey.init)) {
            light = if let last = stations.last { await RadioPalette.shared.color(for: last) } else { nil }
        }
        .task {
            // The song graph unpacks once, in the background, and only while playback is not busy.
            _ = await RecommendationGraphManager.shared.installBundledGraphIfNeeded()
        }
    }

    private var header: some View {
        PageTitle(title: "Radio") {
            Menu {
                Button("From a Song", systemImage: "music.note") { searchFocused = true }
                Button("From a Playlist", systemImage: "music.note.list") { showsPlaylistPicker = true }
            } label: {
                PageAction(title: "New Station", systemImage: "plus")
            }
            Button { showsDefaults = true } label: {
                PageAction(title: "Radio Defaults", systemImage: "slider.horizontal.3")
            }
            .padding(.trailing, -10)
        }
    }

    // MARK: Stations

    private func lastStation(_ station: RadioStation) -> some View {
        LastPlayed(name: station.displayName, id: station.id, covers: covers) {
            path.append(station.id)
        } cover: {
            RadioStationArtwork(station: station, cornerRadius: 20)
                .overlay(alignment: .topTrailing) { if station.isPinned { PinMark() } }
        } details: {
            StationLines(station: station, isOnAir: isOnAir(station))
        } playButton: {
            RoundPlayButton(name: station.displayName, isActive: isOnAir(station), size: 52) { play(station) }
        }
        .preResolvesWhileVisible(station.resumePoint?.videoID ?? "", order: 0, in: stationViewport)
        .contextMenu { menu(for: station) }
    }

    private func grid(_ stations: [RadioStation]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionTitle("Your stations")
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: dynamicTypeSize.isAccessibilitySize ? 280 : 130), spacing: 16, alignment: .top)],
                alignment: .leading, spacing: 24
            ) {
                ForEach(Array(stations.enumerated()), id: \.element.id) { index, station in
                    Button { path.append(station.id) } label: {
                        RadioStationTile(station: station, covers: covers, isOnAir: isOnAir(station), isPlaying: playbackManager.state == .playing)
                    }
                    .buttonStyle(RadioPressStyle())
                    // Only stations that were played have a resume song worth resolving.
                    .preResolvesWhileVisible(station.lastPlayedAt == nil ? "" : (station.resumePoint?.videoID ?? ""), order: index + 1, in: stationViewport)
                    .contextMenu { menu(for: station) }
                }
            }
        }
    }

    @ViewBuilder
    private func menu(for station: RadioStation) -> some View {
        Button(station.resumePoint == nil ? "Play" : "Resume", systemImage: "play.fill") { play(station) }
        Button(station.isPinned ? "Unpin" : "Pin to Top", systemImage: station.isPinned ? "pin.slash" : "pin") {
            withAnimation { store.setPinned(!station.isPinned, for: station.id) }
        }
        Button("Rename", systemImage: "pencil") { renaming = station }
        Button("Duplicate", systemImage: "plus.square.on.square") { withAnimation { _ = store.duplicate(station.id) } }
        Button("Delete Station", systemImage: "trash", role: .destructive) {
            deleting = station
            isAskingToDelete = true
        }
    }

    private func isOnAir(_ station: RadioStation) -> Bool { playbackManager.activeRadioStationID == station.id }

    private func play(_ station: RadioStation) {
        launched += 1
        RadioLauncher.play(station, resume: true, store: store, playback: playbackManager)
    }

    // MARK: New stations

    private func start(_ result: YouTubeSearchResult) {
        guard startingID == nil else { return }
        startingID = result.youtubeVideoID
        startError = nil
        let query = search.trimmed
        Task {
            let identity = await RadioLauncher.identity(for: result, query: query)
            startingID = nil
            guard !identity.artist.isEmpty, !identity.title.isEmpty else {
                startError = "That one didn’t look like a song. Try another result."
                return
            }
            searchFocused = false
            search.query = ""
            open(store.station(seededBy: identity, videoID: result.youtubeVideoID, artworkURL: result.thumbnailURL))
        }
    }

    private func start(_ playlist: Playlist) {
        guard let station = RadioActions.station(for: playlist, store: store) else {
            store.notice = "That playlist has no songs Radio can use yet"
            return
        }
        open(station)
    }

    /// Plays a new station from its song and shows its page.
    private func open(_ station: RadioStation) {
        launched += 1
        RadioLauncher.play(station, resume: false, store: store, playback: playbackManager)
        path = [station.id]
    }

    // MARK: Notes

    private var emptyNote: some View {
        VStack(spacing: 0) {
            QuietNote(
                systemImage: "dot.radiowaves.left.and.right", title: "Nothing on the dial yet",
                message: "Choose a song you love and Radio builds a station around it. It remembers where you left off.",
                actionTitle: "Choose a Song"
            ) { searchFocused = true }
            Button("Start from a Playlist") { showsPlaylistPicker = true }
                .buttonStyle(QuietButtonStyle())
        }
        .padding(.top, 40)
    }

    private func hint(_ text: String, systemImage: String) -> some View {
        Label(text, systemImage: systemImage)
            .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
            .foregroundStyle(ShaudiTheme.lavenderText)
            .padding(.top, 14)
    }
}

/// Changes when the picture a station shows may have changed.
struct RadioLightKey: Equatable {
    let seeds: [String]
    let artworkID: UUID?

    init(_ station: RadioStation) {
        seeds = station.seeds.prefix(4).map(\.videoID)
        artworkID = station.artworkID
    }
}

extension RadioStation {
    static let deletionNote = "Its dial and the songs it played go with it. Your Library and your listening history stay."
}

/// Who a station grew from, and where it stopped.
struct StationLines: View {
    let station: RadioStation
    let isOnAir: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(station.origin)
                .font(ShaudiTheme.bodyFont(size: 17, relativeTo: .subheadline))
                .lineLimit(1)
            if let song = station.resumePoint?.title {
                Text(isOnAir ? "Playing “\(song)”" : "You left off in “\(song)”\(station.resumeSeconds.map { " at \(YouTubeDuration.formatted($0))" } ?? "")")
                    .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .footnote))
                    .lineLimit(2)
            }
        }
    }
}

extension RadioStation {
    var origin: String { seeds.count > 1 ? "A mix of \(seeds.count) songs" : seedArtist }
}

struct RadioPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(PressEffect(isPressed: configuration.isPressed))
    }
}

/// Says that a station keeps its place at the top.
private struct PinMark: View {
    var body: some View {
        Image(systemName: "pin.fill")
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 26, height: 26)
            .background(.black.opacity(0.55), in: Circle())
            .padding(9)
    }
}

// MARK: - Station tile

struct RadioStationTile: View {
    let station: RadioStation
    let covers: Namespace.ID
    let isOnAir: Bool
    let isPlaying: Bool
    @State private var glow = Color.clear
    @ObservedObject private var appearance = AppearanceSettings.shared
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let isLarge = dynamicTypeSize.isAccessibilitySize
        let layout = isLarge ? AnyLayout(HStackLayout(spacing: 16)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
        layout {
            RadioStationArtwork(station: station, cornerRadius: 22)
                .frame(maxWidth: isLarge ? 110 : nil)
                .matchedTransitionSource(id: station.id, in: covers) { $0.clipShape(.rect(cornerRadius: 22, style: .continuous)) }
                .shadow(color: glow.opacity(0.38), radius: 14, y: 8)
                .overlay(alignment: .topLeading) {
                    if isOnAir {
                        RadioOnAirBars(isPlaying: isPlaying, tint: ShaudiTheme.onAccent)
                            .padding(.horizontal, 9)
                            .frame(height: 28)
                            .background(ShaudiTheme.accent, in: Capsule())
                            .padding(10)
                    }
                }
                .overlay(alignment: .topTrailing) { if station.isPinned { PinMark() } }
            VStack(alignment: .leading, spacing: 1) {
                Text(station.displayName)
                    .font(ShaudiTheme.scriptFont(size: 25, relativeTo: .title3, for: station.displayName))
                    .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                HStack(spacing: 6) {
                    Text(station.origin).lineLimit(1)
                    // Its dial was turned by hand.
                    if station.override != nil { Image(systemName: "slider.horizontal.3").imageScale(.small) }
                }
                .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            }
        }
        .contentShape(Rectangle())
        .task(id: RadioLightKey(station)) { glow = await RadioPalette.shared.color(for: station) ?? ShaudiTheme.accent }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(station.displayName), \(station.origin)")
        .accessibilityValue([
            isOnAir ? "On the air" : nil, station.isPinned ? "Pinned" : nil, station.override == nil ? nil : "Own settings"
        ].compactMap(\.self).joined(separator: ", "))
    }
}
