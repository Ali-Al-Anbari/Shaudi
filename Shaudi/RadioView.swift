//
//  RadioView.swift
//  Shaudi
//

import Combine
import SwiftData
import SwiftUI

// MARK: - Starting stations

@MainActor
enum RadioLauncher {
    /// Plays a station from where it left off (or from its song). Playback starts the way any song does; nothing
    /// here waits for a recommendation.
    static func play(_ station: RadioStation, resume: Bool, store: RadioStationStore, playback: PlaybackManager) {
        let point = resume ? station.resumePoint : nil
        let identity = point?.identity ?? station.seedIdentity
        let videoID = point?.videoID ?? station.seedVideoID
        let artwork = point?.artworkURL ?? station.artworkURL
        // Resume continues the same song at the same second; starting over forgets where it was.
        let resumeAt = resume ? station.resumeSeconds : nil
        if !resume { store.forgetPosition(for: station.id) }
        let track = PlayableTrack(youtubeVideoID: videoID, title: identity.title, channelTitle: identity.artist, thumbnailURL: artwork, duration: nil)
        playback.prepareForManualSearchPlayback()
        playback.playRadioStation(
            stationID: station.id, seed: station.seedIdentity, seedVideoID: station.seedVideoID,
            start: track, startIdentity: identity, tuning: store.tuning(for: station),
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

// MARK: - Search

@MainActor
final class RadioSearchModel: ObservableObject {
    enum Phase: Equatable { case idle, tooShort, loading, results, empty, failed(String) }

    @Published var query = ""
    @Published private(set) var results: [YouTubeSearchResult] = []
    /// What the relevance filter set aside, kept so it can be revealed without another request.
    @Published private(set) var filtered: [FilteredSearchResult] = []
    @Published var showsFiltered = false
    @Published private(set) var phase: Phase = .idle
    /// Set when what was sent to YouTube is a confident spelling correction of what was typed.
    @Published private(set) var correction: QueryCorrection?

    private let client = YouTubeMetadataClient()
    private let correctionProvider: @Sendable (String) async -> QueryCorrection?
    private var task: Task<Void, Never>?
    private var cache: [String: (results: [YouTubeSearchResult], filtered: [FilteredSearchResult], correction: QueryCorrection?)] = [:]
    private var uncorrected: Set<String> = []

    init(correctionProvider: @escaping @Sendable (String) async -> QueryCorrection? = { await QueryLexiconStore.shared.correction(for: $0) }) {
        self.correctionProvider = correctionProvider
    }

    private func show(_ results: [YouTubeSearchResult], _ filtered: [FilteredSearchResult], correction: QueryCorrection? = nil) {
        self.correction = correction
        self.results = results; self.filtered = filtered; showsFiltered = false
        phase = results.isEmpty && filtered.isEmpty ? .empty : .results
    }

    var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// "Search instead for what I typed": one deliberate extra request, never made on its own.
    func searchOriginal() {
        guard correction != nil else { return }
        uncorrected.insert(trimmed.lowercased())
        cache.removeValue(forKey: trimmed.lowercased())
        queryChanged()
    }

    func queryChanged() {
        task?.cancel()
        let text = trimmed
        correction = nil
        guard !text.isEmpty else { results = []; filtered = []; phase = .idle; return }
        guard text.count >= 3 else { results = []; filtered = []; phase = .tooShort; return }
        if let cached = cache[text.lowercased()] { show(cached.results, cached.filtered, correction: cached.correction); return }
        phase = .loading
        task = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, !Task.isCancelled else { return }
            do {
                // A confident correction replaces the words of this one request; it never adds a request.
                var applied: QueryCorrection?
                if !uncorrected.contains(text.lowercased()) { applied = await correctionProvider(text) }
                guard !Task.isCancelled, trimmed == text else { return }
                let sent = applied?.corrected ?? text
                let page = try await client.search(query: sent)
                guard !Task.isCancelled, trimmed == text else { return }
                let knowledge = await SearchLocalKnowledge.live()
                guard !Task.isCancelled, trimmed == text else { return }
                let outcome = SearchRelevanceFilter.process(query: sent, results: page.results, knowledge: knowledge)
                // Rejected results stay rejected: they are only ever revealed by the listener.
                let found = Array(outcome.rankedResults.prefix(8))
                cache[text.lowercased()] = (found, outcome.filteredResults, applied)
                show(found, outcome.filteredResults, correction: applied)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, trimmed == text else { return }
                results = []; filtered = []
                phase = .failed(error.localizedDescription)
            }
        }
    }
}

@MainActor
final class RadioConnectivity: ObservableObject {
    @Published private(set) var isOnline: Bool
    private var observer: NSObjectProtocol?

    init() {
        isOnline = !RecommendationNetworkConditions.current.isUnavailable
        let weakSelf = WeakReference(self)
        observer = NotificationCenter.default.addObserver(
            forName: .shaudiNetworkConditionsDidChange,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                weakSelf.value?.isOnline = !RecommendationNetworkConditions.current.isUnavailable
            }
        }
    }

    deinit {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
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
    @State private var launched = 0
    @FocusState private var searchFocused: Bool

    init(store: RadioStationStore? = nil) {
        _store = ObservedObject(wrappedValue: store ?? .shared)
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    header
                    searchField
                    if !connectivity.isOnline { offlineNote }
                    if let startError { errorNote(startError) }
                    content
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 28)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(ShaudiTheme.dashboardBackground)
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: UUID.self) { id in
                RadioStationView(stationID: id, store: store)
            }
        }
        .tint(appearanceSettings.primaryColor)
        .sheet(isPresented: $showsDefaults) {
            RadioDefaultsView(store: store)
        }
        .sheet(isPresented: $showsPlaylistPicker) {
            RadioPlaylistPicker { playlist in
                guard let station = RadioActions.station(for: playlist, store: store) else {
                    store.notice = "That playlist has no songs Radio can use yet"
                    return
                }
                launched += 1
                RadioLauncher.play(station, resume: false, store: store, playback: playbackManager)
                path = [station.id]
            }
        }
        .sheet(item: $renaming) { station in
            RadioRenameSheet(station: station, store: store)
        }
        .confirmationDialog("Delete this station?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { station in
            Button("Delete \(station.displayName)", role: .destructive) { withAnimation { store.delete(station.id) } }
        } message: { _ in
            Text("Its settings and listening trail go with it. Your library and history are untouched.")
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
        .onChange(of: search.query) { _, _ in search.queryChanged() }
        .task {
            // The song graph unpacks once, in the background, and only while playback is not busy.
            _ = await RecommendationGraphManager.shared.installBundledGraphIfNeeded()
        }
    }

    // MARK: Header and search

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Radio")
                .font(ShaudiTheme.scriptFont(size: 34, relativeTo: .title))
                .foregroundStyle(ShaudiTheme.accent)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Menu {
                Button { searchFocused = true } label: { Label("From a Song", systemImage: "music.note") }
                Button { showsPlaylistPicker = true } label: { Label("From a Playlist", systemImage: "music.note.list") }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(ShaudiTheme.accent)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("New station")
            Button { showsDefaults = true } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(ShaudiTheme.accent)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Radio defaults")
        }
    }

    private var searchField: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                RadioSignalMark(size: 22, tint: ShaudiTheme.accent.opacity(0.9))
                TextField("Start a station from a song", text: $search.query)
                    .font(ShaudiTheme.bodyFont(size: 17, relativeTo: .body))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .focused($searchFocused)
                if !search.query.isEmpty {
                    Button { search.query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary).frame(width: 36, height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear")
                }
            }
            .padding(.leading, 14).padding(.trailing, 6)
            .frame(minHeight: 52)
            .background(ShaudiTheme.dashboardCard, in: Capsule())
            .overlay(Capsule().strokeBorder(searchFocused ? ShaudiTheme.accent.opacity(0.65) : .white.opacity(0.06), lineWidth: 1))
            .animation(.easeOut(duration: 0.2), value: searchFocused)
        }
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if !search.trimmed.isEmpty {
            searchContent
        } else if store.stations.isEmpty {
            emptyState
        } else {
            stationsGrid
        }
    }

    private var stationsGrid: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Your stations")
                .font(ShaudiTheme.scriptFont(size: 24, relativeTo: .title2))
                .foregroundStyle(ShaudiTheme.accent)
                .accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 14, alignment: .top), GridItem(.flexible(), spacing: 14, alignment: .top)], spacing: 22) {
                ForEach(Array(store.sorted.enumerated()), id: \.element.id) { index, station in
                    Button { path.append(station.id) } label: {
                        RadioStationTile(station: station, tuning: store.tuning(for: station),
                                         isOnAir: playbackManager.activeRadioStationID == station.id,
                                         isPlaying: playbackManager.state == .playing)
                    }
                    .buttonStyle(RadioPressStyle())
                    // Only stations that were played have a resume song worth resolving.
                    .preResolvesWhileVisible(station.lastPlayedAt == nil ? "" : (station.resumePoint?.videoID ?? ""), order: index, in: stationViewport)
                    .contextMenu {
                        Button { play(station) } label: { Label(station.resumePoint == nil ? "Play" : "Resume", systemImage: "play.fill") }
                        Button { withAnimation { store.setPinned(!station.isPinned, for: station.id) } } label: {
                            Label(station.isPinned ? "Unpin" : "Pin to Top", systemImage: station.isPinned ? "pin.slash" : "pin")
                        }
                        Button { renaming = station } label: { Label("Rename", systemImage: "pencil") }
                        Button { withAnimation { _ = store.duplicate(station.id) } } label: { Label("Duplicate", systemImage: "plus.square.on.square") }
                        Button(role: .destructive) { deleting = station } label: { Label("Delete Station", systemImage: "trash") }
                    }
                }
            }
        }
    }

    private func play(_ station: RadioStation) {
        launched += 1
        RadioLauncher.play(station, resume: true, store: store, playback: playbackManager)
    }

    // MARK: Search results

    @ViewBuilder
    private var searchContent: some View {
        switch search.phase {
        case .idle, .tooShort:
            note("Keep typing", "Three letters is enough to start looking.", symbol: "text.cursor")
        case .loading:
            HStack(spacing: 10) { ProgressView(); Text("Looking…").font(ShaudiTheme.bodyFont(size: 16)).foregroundStyle(.secondary) }
                .frame(maxWidth: .infinity).padding(.top, 40)
        case .empty:
            note("Nothing by that name", "Try the song title with the artist’s name.", symbol: "magnifyingglass")
        case .failed:
            note(connectivity.isOnline ? "Search is unavailable" : "You’re offline",
                 connectivity.isOnline ? "Give it a moment and try again." : "Stations you’ve saved still open. New ones need a connection.",
                 symbol: "wifi.exclamationmark")
        case .results:
            VStack(alignment: .leading, spacing: 8) {
                if let correction = search.correction { SearchCorrectionNotice(correction: correction, searchOriginal: search.searchOriginal) }
                Text("Pick the song to start from")
                    .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                ForEach(search.results) { result in resultRow(result) }
                if search.results.isEmpty { Text("Nothing close was found.").font(ShaudiTheme.bodyFont(size: 15)).foregroundStyle(ShaudiTheme.dashboardSecondaryText) }
                FilteredVideosControl(filtered: search.filtered, isShowing: $search.showsFiltered)
                if search.showsFiltered {
                    ForEach(search.filtered) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            FilteredReasonLabel(reason: item.reason)
                            resultRow(item.result)
                        }
                    }
                }
            }
        }
    }

    private func resultRow(_ result: YouTubeSearchResult) -> some View {
        let starting = startingID == result.youtubeVideoID
        return Button { start(result) } label: {
            HStack(spacing: 12) {
                RadioArtwork(
                    artist: result.channelTitle,
                    title: result.title,
                    videoID: result.youtubeVideoID,
                    url: result.thumbnailURL,
                    cornerRadius: 12,
                    tier: .thumbnail
                )
                    .frame(width: 60, height: 60)
                VStack(alignment: .leading, spacing: 3) {
                    Text(result.cleanedTitle)
                        .font(ShaudiTheme.bodyFont(size: 17, relativeTo: .headline))
                        .foregroundStyle(ShaudiTheme.dashboardPrimaryText).lineLimit(2)
                    Text(result.cleanedArtist)
                        .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                        .foregroundStyle(ShaudiTheme.dashboardSecondaryText).lineLimit(1)
                }
                Spacer(minLength: 0)
                if starting { ProgressView() } else { RadioSignalMark(size: 26) }
            }
            .padding(10)
            .background(ShaudiTheme.dashboardCard, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(RadioPressStyle())
        .disabled(startingID != nil)
        .accessibilityLabel("Start a station from \(result.cleanedTitle)")
    }

    private func start(_ result: YouTubeSearchResult) {
        guard startingID == nil else { return }
        startingID = result.youtubeVideoID
        startError = nil
        let query = search.trimmed
        Task {
            let identity = await RadioLauncher.identity(for: result, query: query)
            guard !identity.artist.isEmpty, !identity.title.isEmpty else {
                startingID = nil
                startError = "That one didn’t look like a song. Try another result."
                return
            }
            let station = store.station(seededBy: identity, videoID: result.youtubeVideoID, artworkURL: result.thumbnailURL)
            launched += 1
            RadioLauncher.play(station, resume: false, store: store, playback: playbackManager)
            startingID = nil
            searchFocused = false
            search.query = ""
            path.append(station.id)
        }
    }

    // MARK: Empty and notices

    private var emptyState: some View {
        VStack(spacing: 18) {
            ZStack {
                Circle().fill(ShaudiTheme.accent.opacity(0.10)).frame(width: 132, height: 132)
                Circle().strokeBorder(ShaudiTheme.accent.opacity(0.18), lineWidth: 1).frame(width: 132, height: 132)
                RadioSignalMark(size: 64, tint: ShaudiTheme.accent)
            }
            .padding(.top, 36)
            Text("Nothing on the dial yet")
                .font(ShaudiTheme.scriptFont(size: 26, relativeTo: .title2))
                .foregroundStyle(ShaudiTheme.accent)
            Text("Search for a song you love and Radio will build a station around it. It remembers where you left off.")
                .font(ShaudiTheme.bodyFont(size: 17, relativeTo: .body))
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 18)
            Button { searchFocused = true } label: {
                Text("Choose a song")
                    .font(ShaudiTheme.bodyFont(size: 17, relativeTo: .headline).weight(.semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 26).frame(minHeight: 50)
                    .background(ShaudiTheme.accent, in: Capsule())
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func note(_ title: String, _ message: String, symbol: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 28, weight: .light)).foregroundStyle(ShaudiTheme.accent.opacity(0.8))
            Text(title).font(ShaudiTheme.bodyFont(size: 19, relativeTo: .headline)).foregroundStyle(ShaudiTheme.dashboardPrimaryText)
            Text(message).font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline)).foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(.top, 44).padding(.horizontal, 20)
    }

    private var offlineNote: some View {
        Label("You’re offline. Saved stations still open; new ones need a connection.", systemImage: "wifi.slash")
            .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote))
            .foregroundStyle(ShaudiTheme.lavender)
    }

    private func errorNote(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.circle")
            .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote))
            .foregroundStyle(ShaudiTheme.lavender)
    }
}

struct RadioPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.9 : 1)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

// MARK: - Station tile

struct RadioStationTile: View {
    let station: RadioStation
    let tuning: RadioTuning
    let isOnAir: Bool
    let isPlaying: Bool
    @State private var glow: Color = ShaudiTheme.accent

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ZStack(alignment: .topLeading) {
                RadioStationArtwork(station: station, cornerRadius: 22)
                    .shadow(color: glow.opacity(0.38), radius: 14, y: 8)
                badge.padding(8)
                if station.isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .shaudiGlassSurface(in: Circle())
                        .padding(8)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(station.displayName)
                    .font(ShaudiTheme.scriptFont(size: 21, relativeTo: .title3))
                    .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                    .lineLimit(2).minimumScaleFactor(0.8)
                Text(subtitle)
                    .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                    .lineLimit(1)
            }
        }
        .task(id: "\(station.seedVideoID)|\(station.artworkID?.uuidString ?? "")") {
            if let color = await RadioPalette.shared.color(for: station) { glow = color }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(station.displayName) Radio, \(subtitle)")
        .accessibilityValue("\(tuning.preset.title)\(isOnAir ? ", on air" : "")\(station.isPinned ? ", pinned" : "")")
        .accessibilityAddTraits(.isButton)
    }

    private var subtitle: String {
        var parts = [station.seeds.count > 1 ? "\(station.seeds.count) songs" : station.seedArtist]
        if station.override != nil { parts.append("Customised") }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var badge: some View {
        Group {
            if isOnAir {
                RadioOnAirBars(isPlaying: isPlaying, tint: .black).padding(.horizontal, 9).frame(height: 28)
                    .background(ShaudiTheme.accent, in: Capsule())
            } else {
                RadioSignalMark(size: 20, tint: .white).padding(.horizontal, 9).frame(height: 28)
                    .shaudiGlassSurface(in: Capsule())
            }
        }
    }
}

// MARK: - Renaming and choosing a playlist

struct RadioRenameSheet: View {
    let station: RadioStation
    @ObservedObject var store: RadioStationStore

    var body: some View {
        PlaylistNameEditor(title: "Rename Station", actionTitle: "Save", initialName: station.name ?? station.displayName, placeholder: "Station Name") { name in
            store.rename(station.id, to: name)
        }
        .presentationDetents([.medium])
    }
}

struct RadioPlaylistPicker: View {
    let onPick: (Playlist) -> Void
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \Playlist.name) private var playlists: [Playlist]

    var body: some View {
        NavigationStack {
            List(playlists.filter { !$0.tracks.isEmpty }) { playlist in
                Button {
                    dismiss()
                    onPick(playlist)
                } label: {
                    HStack(spacing: 12) {
                        PlaylistArtworkView(playlist: playlist)
                            .frame(width: 48, height: 48)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(playlist.name).font(ShaudiTheme.bodyFont(size: 17, relativeTo: .body)).foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                            Text("\(playlist.tracks.count) songs").font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote)).foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                        }
                        Spacer()
                        RadioSignalMark(size: 22)
                    }
                    .frame(minHeight: 52)
                }
                .listRowBackground(ShaudiTheme.dashboardCard)
            }
            .overlay { if playlists.isEmpty { Text("No playlists yet").foregroundStyle(ShaudiTheme.dashboardSecondaryText) } }
            .scrollContentBackground(.hidden)
            .background(ShaudiTheme.dashboardBackground)
            .navigationTitle("Radio from a playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .presentationBackground(ShaudiTheme.dashboardBackground)
    }
}

// MARK: - Radio defaults

struct RadioDefaultsView: View {
    @ObservedObject var store: RadioStationStore
    @Environment(\.dismiss) private var dismiss
    @State private var availability = RadioAvailability()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    Text("Every station follows these until you customise it. Changing them here never touches a station you’ve set yourself.")
                        .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .body))
                        .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                    RadioDial(position: store.defaults.dialPosition)
                    RadioTuningControls(
                        tuning: Binding(get: { store.defaults }, set: { store.setDefaults($0) }),
                        availability: availability
                    )
                }
                .padding(16)
            }
            .background(ShaudiTheme.dashboardBackground)
            .navigationTitle("Radio defaults")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .task { availability = await RadioAvailability.current() }
        .presentationBackground(ShaudiTheme.dashboardBackground)
    }
}

/// "Show Filtered Videos (3)": reveals what the search filter set aside, from what was already fetched.
/// Shared by Search and Radio so both read and behave the same.
struct FilteredVideosControl: View {
    let filtered: [FilteredSearchResult]
    @Binding var isShowing: Bool

    var body: some View {
        if !filtered.isEmpty {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { isShowing.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isShowing ? "eye.slash" : "eye").font(.system(size: 14, weight: .semibold))
                    Text("\(isShowing ? "Hide" : "Show") Filtered Videos (\(filtered.count))")
                        .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline).weight(.semibold))
                }
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(isShowing ? "Hides results the filter set aside" : "Shows results the filter set aside, such as clean versions and non-music")
        }
    }
}

/// A filtered result's reason, shown above its row once revealed.
struct FilteredReasonLabel: View {
    let reason: SearchFilterReason
    var body: some View {
        Text(reason.label)
            .font(ShaudiTheme.bodyFont(size: 12, relativeTo: .caption).weight(.medium))
            .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            .padding(.horizontal, 6)
    }
}
