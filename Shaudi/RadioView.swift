//
//  RadioView.swift
//  Shaudi
//

import Combine
import Network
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
        let track = PlayableTrack(youtubeVideoID: videoID, title: identity.title, channelTitle: identity.artist, thumbnailURL: artwork, duration: nil)
        playback.prepareForManualSearchPlayback()
        playback.playRadioStation(
            stationID: station.id, seed: station.seedIdentity, seedVideoID: station.seedVideoID,
            start: track, startIdentity: identity, tuning: store.tuning(for: station),
            recentlyPlayed: station.recent.map(\.identity)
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
    }
}

// MARK: - Search

@MainActor
final class RadioSearchModel: ObservableObject {
    enum Phase: Equatable { case idle, tooShort, loading, results, empty, failed(String) }

    @Published var query = ""
    @Published private(set) var results: [YouTubeSearchResult] = []
    @Published private(set) var phase: Phase = .idle

    private let client = YouTubeMetadataClient()
    private var task: Task<Void, Never>?
    private var cache: [String: [YouTubeSearchResult]] = [:]

    var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    func queryChanged() {
        task?.cancel()
        let text = trimmed
        guard !text.isEmpty else { results = []; phase = .idle; return }
        guard text.count >= 3 else { results = []; phase = .tooShort; return }
        if let cached = cache[text.lowercased()] { results = cached; phase = cached.isEmpty ? .empty : .results; return }
        phase = .loading
        task = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, !Task.isCancelled else { return }
            do {
                let page = try await client.search(query: text)
                guard !Task.isCancelled, trimmed == text else { return }
                let found = Array(page.results.prefix(8))
                cache[text.lowercased()] = found
                results = found
                phase = found.isEmpty ? .empty : .results
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, trimmed == text else { return }
                results = []
                phase = .failed(error.localizedDescription)
            }
        }
    }
}

@MainActor
final class RadioConnectivity: ObservableObject {
    @Published private(set) var isOnline = true
    private let monitor = NWPathMonitor()

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in self?.isOnline = path.status == .satisfied }
        }
        monitor.start(queue: DispatchQueue(label: "shaudi.radio.path"))
    }

    deinit { monitor.cancel() }
}

// MARK: - Radio tab

struct RadioView: View {
    @EnvironmentObject private var playbackManager: PlaybackManager
    @EnvironmentObject private var appearanceSettings: AppearanceSettings
    @ObservedObject private var store: RadioStationStore
    @StateObject private var search = RadioSearchModel()
    @StateObject private var connectivity = RadioConnectivity()
    @State private var path: [UUID] = []
    @State private var startingID: String?
    @State private var startError: String?
    @State private var showsDefaults = false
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
            if let active = activeStation { onAirCard(active) }
            stationsGrid
        }
    }

    private var activeStation: RadioStation? {
        playbackManager.activeRadioStationID.flatMap { store.station($0) }
    }

    private func onAirCard(_ station: RadioStation) -> some View {
        let playing = playbackManager.state == .playing
        let track = playbackManager.currentPlayableTrack
        return Button { path.append(station.id) } label: {
            HStack(spacing: 14) {
                RadioArtwork(videoID: track?.youtubeVideoID ?? station.seedVideoID, url: track?.thumbnailURL ?? station.artworkURL, cornerRadius: 14)
                    .frame(width: 64, height: 64)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        RadioOnAirBars(isPlaying: playing)
                        Text("On air · \(station.seedTitle) Radio")
                            .font(ShaudiTheme.bodyFont(size: 13, relativeTo: .caption).weight(.semibold))
                            .foregroundStyle(ShaudiTheme.accent)
                            .lineLimit(2)
                    }
                    Text(track?.title ?? "Tuning in…")
                        .font(ShaudiTheme.bodyFont(size: 18, relativeTo: .headline))
                        .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                        .lineLimit(1)
                    Text(track?.channelTitle ?? " ")
                        .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                        .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.system(size: 14, weight: .semibold)).foregroundStyle(.secondary)
            }
            .padding(12)
            .background(ShaudiTheme.dashboardCard, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(ShaudiTheme.accent.opacity(0.28), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("On air, \(station.seedTitle) Radio. \(track?.title ?? "Tuning in"). Open station")
    }

    private var stationsGrid: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Your stations")
                .font(ShaudiTheme.scriptFont(size: 24, relativeTo: .title2))
                .foregroundStyle(ShaudiTheme.accent)
                .accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 14, alignment: .top), GridItem(.flexible(), spacing: 14, alignment: .top)], spacing: 22) {
                ForEach(store.sorted) { station in
                    Button { path.append(station.id) } label: {
                        RadioStationTile(station: station, tuning: store.tuning(for: station),
                                         isOnAir: playbackManager.activeRadioStationID == station.id,
                                         isPlaying: playbackManager.state == .playing)
                    }
                    .buttonStyle(RadioPressStyle())
                    .contextMenu {
                        Button { play(station) } label: { Label(station.resumePoint == nil ? "Play" : "Resume", systemImage: "play.fill") }
                        Button(role: .destructive) { withAnimation { store.delete(station.id) } } label: { Label("Delete Station", systemImage: "trash") }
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
                Text("Pick the song to start from")
                    .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                ForEach(search.results) { result in resultRow(result) }
            }
        }
    }

    private func resultRow(_ result: YouTubeSearchResult) -> some View {
        let starting = startingID == result.youtubeVideoID
        return Button { start(result) } label: {
            HStack(spacing: 12) {
                RadioArtwork(videoID: result.youtubeVideoID, url: result.thumbnailURL, cornerRadius: 12)
                    .frame(width: 60, height: 60)
                VStack(alignment: .leading, spacing: 3) {
                    Text(MusicMetadataText.decoded(result.title))
                        .font(ShaudiTheme.bodyFont(size: 17, relativeTo: .headline))
                        .foregroundStyle(ShaudiTheme.dashboardPrimaryText).lineLimit(2)
                    Text(MusicMetadataText.decoded(result.channelTitle))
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
        .accessibilityLabel("Start a station from \(MusicMetadataText.decoded(result.title))")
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
                RadioArtwork(videoID: station.seedVideoID, url: station.artworkURL, cornerRadius: 22)
                    .shadow(color: glow.opacity(0.38), radius: 14, y: 8)
                badge.padding(8)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(station.seedTitle)
                    .font(ShaudiTheme.scriptFont(size: 21, relativeTo: .title3))
                    .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                    .lineLimit(2).minimumScaleFactor(0.8)
                Text(subtitle)
                    .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                    .lineLimit(1)
            }
        }
        .task(id: station.seedVideoID) {
            if let color = await RadioPalette.shared.color(videoID: station.seedVideoID, url: station.artworkURL) { glow = color }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(station.seedTitle) Radio, \(station.seedArtist)")
        .accessibilityValue("\(tuning.preset.title)\(isOnAir ? ", on air" : "")")
        .accessibilityAddTraits(.isButton)
    }

    private var subtitle: String {
        var parts = [station.seedArtist]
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
