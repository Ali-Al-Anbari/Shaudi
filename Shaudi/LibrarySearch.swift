//
//  LibrarySearch.swift
//  Shaudi
//

import Combine
import SwiftData
import SwiftUI

/// Builds the on-device search index once and keeps it until the library actually changes. Nothing here runs at launch:
/// the first search bar that is used asks for it. Artist aliases come from the offline catalog bundle, only for the
/// artists in this library, and never from the network.
@MainActor
final class LocalSearchIndexCache: ObservableObject {
    static let shared = LocalSearchIndexCache()

    /// Bumped whenever the index is replaced (a library change, or aliases arriving), so an open search re-runs.
    @Published private(set) var revision = 0
    private(set) var fullRebuildCount = 0
    private(set) var index = LocalSearchIndex(tracks: [], playlists: [], stations: [])
    private var signature: Int?
    private var playCountSignature: Int?
    private var aliases: [String: [String]] = [:]
    private var aliasedNames: Set<String> = []
    private var latest: (tracks: [SearchTrackInput], playlists: [SearchPlaylistInput], stations: [SearchStationInput])?
    private var building: Task<Void, Never>?

    func update(tracks: [Track], playlists: [Playlist], stations: [RadioStation]) {
        var membership: [PersistentIdentifier: [String]] = [:]
        for playlist in playlists { for track in playlist.tracks { membership[track.persistentModelID, default: []].append(playlist.name) } }
        let trackInputs = tracks.map {
            SearchTrackInput(id: $0.persistentModelID, title: $0.displayTitle, artist: $0.displayArtist,
                             playlistNames: membership[$0.persistentModelID] ?? [], playCount: $0.playCount)
        }
        let playlistInputs = playlists.map { SearchPlaylistInput(id: $0.persistentModelID, name: $0.name, songCount: $0.tracks.count) }
        let stationInputs = stations.map { station in
            SearchStationInput(
                id: station.id, name: station.displayName,
                seedTitles: station.seeds.flatMap { [$0.title, $0.artist] }, songCount: station.seeds.count
            )
        }
        var hasher = Hasher()
        // Exclude playCount from the structural signature so finishing a song does not trigger a full index rebuild.
        for track in trackInputs { hasher.combine(track.id); hasher.combine(track.title); hasher.combine(track.artist); hasher.combine(track.playlistNames) }
        for playlist in playlistInputs { hasher.combine(playlist.id); hasher.combine(playlist.name); hasher.combine(playlist.songCount) }
        for station in stationInputs { hasher.combine(station.id); hasher.combine(station.name); hasher.combine(station.seedTitles) }
        let newSignature = hasher.finalize()

        var popularityHasher = Hasher()
        for track in trackInputs { popularityHasher.combine(track.id); popularityHasher.combine(track.playCount) }
        let newPlayCountSignature = popularityHasher.finalize()

        if newSignature == signature {
            guard newPlayCountSignature != playCountSignature else { return }
            playCountSignature = newPlayCountSignature
            latest = (trackInputs, playlistInputs, stationInputs)
            var trackPlays: [PersistentIdentifier: Int] = [:]
            trackPlays.reserveCapacity(trackInputs.count)
            var artistPlays: [String: Int] = [:]
            for track in trackInputs {
                trackPlays[track.id] = track.playCount
                if let artist = track.artist, !artist.isEmpty {
                    for name in LocalSearchIndex.artistNames(in: artist) {
                        let key = SearchFold.fold(name)
                        if !key.isEmpty { artistPlays[key, default: 0] += track.playCount }
                    }
                }
            }
            index.updatePopularity(trackPlayCounts: trackPlays, artistPlayCounts: artistPlays)
            revision += 1
            return
        }

        signature = newSignature
        playCountSignature = newPlayCountSignature
        latest = (trackInputs, playlistInputs, stationInputs)
        rebuild()
    }

    private func rebuild() {
        guard let latest else { return }
        let aliases = aliases, signature = signature ?? 0
        building?.cancel()
        building = Task { [weak self] in
            let built = await Task.detached(priority: .userInitiated) {
                LocalSearchIndex(tracks: latest.tracks, playlists: latest.playlists, stations: latest.stations, aliases: aliases, signature: signature)
            }.value
            guard let self, !Task.isCancelled else { return }
            index = built
            fullRebuildCount += 1
            revision += 1
            await loadAliases(for: latest.tracks)
        }
    }

    private func loadAliases(for tracks: [SearchTrackInput]) async {
        var names = Set<String>()
        for track in tracks { if let artist = track.artist { for name in LocalSearchIndex.artistNames(in: artist) { names.insert(name) } } }
        let fresh = names.filter { !aliasedNames.contains(SearchFold.fold($0)) }
        guard !fresh.isEmpty, let bundle = await RecommendationBundleManager.shared.activeBundle() else { return }
        let found = await Task.detached(priority: .utility) { bundle.aliases(forNames: Array(fresh)) }.value
        guard !Task.isCancelled else { return }
        for name in fresh { aliasedNames.insert(SearchFold.fold(name)) }
        var changed = false
        for (name, list) in found where !list.isEmpty {
            aliases[SearchFold.fold(name), default: []] = list
            changed = true
        }
        if changed { rebuild() }
    }
}

/// One search bar's state: the text, and the ranked results for it. Several bars can share the cached index.
@MainActor
final class LocalSearchModel: ObservableObject {
    @Published var query = ""
    @Published private(set) var results: [SearchRef.Kind: [SearchHit]] = [:]
    @Published private(set) var resultsQuery = ""
    private var generation = 0
    private var searchTask: Task<Void, Never>?
    private var cancellable: AnyCancellable?
    private let cache = LocalSearchIndexCache.shared

    init() {
        cancellable = cache.$revision.dropFirst().sink { [weak self] _ in self?.run() }
    }

    deinit {
        searchTask?.cancel()
    }

    var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    var isActive: Bool { !trimmed.isEmpty }
    var isEmpty: Bool { results.values.allSatisfy(\.isEmpty) }

    /// Runs off the main thread; cancels any obsolete in-flight search on newer keystrokes.
    func run() {
        searchTask?.cancel()
        searchTask = nil
        let text = trimmed
        generation += 1
        guard !text.isEmpty else { results = [:]; resultsQuery = ""; return }
        let current = generation, index = cache.index
        searchTask = Task { [weak self] in
            let found = await Task.detached(priority: .userInitiated) {
                guard !Task.isCancelled else { return [SearchRef.Kind: [SearchHit]]() }
                return index.search(text)
            }.value
            guard let self, !Task.isCancelled, current == generation else { return }
            results = found
            resultsQuery = text
        }
    }

    /// The songs that match the current text: exact and prefix matches first, otherwise in the order given. Until there is
    /// an answer, all of them.
    func matching(_ tracks: [Track]) -> [Track] {
        guard isActive, !resultsQuery.isEmpty else { return tracks }
        let scores = songScores
        let matches = tracks.filter { scores[$0.persistentModelID] != nil }
        let isStrong = { (track: Track) in (scores[track.persistentModelID] ?? 0) >= 85 }
        return matches.filter(isStrong) + matches.filter { !isStrong($0) }
    }

    /// Song ids with their scores for the current text.
    private var songScores: [PersistentIdentifier: Int] {
        var scores: [PersistentIdentifier: Int] = [:]
        for hit in results[.song] ?? [] { if case let .song(id) = hit.ref { scores[id] = hit.score } }
        return scores
    }
}

// MARK: - Views

/// The app's one search field.
struct SearchField: View {
    @Binding var text: String
    let prompt: String
    var startsFocused = false
    var onFocus: () -> Void = {}
    var onSubmit: () -> Void = {}
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.body.weight(.semibold))
                .foregroundStyle(focused || !text.isEmpty ? ShaudiTheme.accentText : ShaudiTheme.dashboardSecondaryText)
                .accessibilityHidden(true)
            TextField(prompt, text: $text, prompt: Text(prompt).foregroundStyle(ShaudiTheme.dashboardSecondaryText))
                .font(ShaudiTheme.bodyFont(size: 17, relativeTo: .body))
                .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                .accessibilityLabel("Search")
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($focused)
                .onSubmit(onSubmit)
            if !text.isEmpty {
                Button("Clear search", systemImage: "xmark.circle.fill") { text = "" }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .padding(.trailing, -12)
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 50)
        .background(.white.opacity(0.08), in: Capsule())
        .overlay(Capsule().strokeBorder(ShaudiTheme.accentText.opacity(focused ? 0.7 : 0), lineWidth: 1))
        .contentShape(Capsule())
        .onTapGesture { focused = true }
        .onAppear { if startsFocused { focused = true } }
        .animation(.easeOut(duration: 0.15), value: focused)
        .onChange(of: focused) { _, isFocused in if isFocused { onFocus() } }
    }
}

/// The field over the listener's own songs. It answers with every letter and never leaves the phone.
struct LibrarySearchField: View {
    @ObservedObject var model: LocalSearchModel
    var prompt = "Songs, artists, playlists, stations"
    var startsFocused = false
    var onFocus: () -> Void = {}

    var body: some View {
        SearchField(text: $model.query, prompt: prompt, startsFocused: startsFocused, onFocus: onFocus)
            .onChange(of: model.query) { model.run() }
    }
}

struct LibrarySearchResults: View {
    @ObservedObject var model: LocalSearchModel
    let tracks: [Track]
    let playlists: [Playlist]
    /// Only the best few, under one heading: how they appear above YouTube's answers.
    var isSummary = false
    @Environment(\.modelContext) private var modelContext
    @Environment(AppNavigator.self) private var navigator: AppNavigator?
    @EnvironmentObject private var playbackManager: PlaybackManager
    @ObservedObject private var radio = RadioStationStore.shared
    @State private var router = SongRouter()
    @State private var expanded: Set<String> = []

    private var orderedKinds: [SearchRef.Kind] {
        SearchRef.Kind.allCases
            .filter { !(model.results[$0] ?? []).isEmpty }
            .sorted { (model.results[$0]?.first?.score ?? 0, -$0.rawValue) > (model.results[$1]?.first?.score ?? 0, -$1.rawValue) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 26) {
            if isSummary {
                let best = orderedKinds.flatMap { model.results[$0] ?? [] }.sorted { $0.score > $1.score }
                if !best.isEmpty { section("In your Library", best, preview: 3) }
            } else {
                if model.isEmpty, model.resultsQuery == model.trimmed {
                    QuietNote(
                        systemImage: "magnifyingglass",
                        title: "“\(model.trimmed)” isn’t in your Library",
                        message: "You can look for it on YouTube and save it from there.",
                        actionTitle: navigator == nil ? nil : "Search YouTube"
                    ) { navigator?.searchYouTube(for: model.trimmed) }
                }
                ForEach(orderedKinds, id: \.rawValue) { kind in
                    section(Self.title(kind), model.results[kind] ?? [], preview: 4)
                }
            }
        }
        .animation(.easeOut(duration: 0.18), value: model.resultsQuery)
        .songRoutes(router, origin: .library) { tracks }
    }

    private func section(_ title: String, _ hits: [SearchHit], preview: Int) -> some View {
        let isExpanded = expanded.contains(title)
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                SectionTitle(title)
                Spacer()
                if hits.count > preview {
                    Button(isExpanded ? "Show less" : "Show all \(hits.count)") {
                        withAnimation(.easeOut(duration: 0.2)) {
                            if isExpanded { expanded.remove(title) } else { expanded.insert(title) }
                        }
                    }
                    .buttonStyle(HeadingButtonStyle())
                }
            }
            ForEach(isExpanded ? hits : Array(hits.prefix(preview)), id: \.ref) { row($0) }
        }
    }

    static func title(_ kind: SearchRef.Kind) -> String {
        switch kind {
        case .artist: "Artists"
        case .song: "Songs"
        case .playlist: "Playlists"
        case .station: "Radio"
        }
    }

    @ViewBuilder
    private func row(_ hit: SearchHit) -> some View {
        switch hit.ref {
        case let .song(id):
            if let track = modelContext.model(for: id) as? Track {
                SongRow(track: track, router: router, origin: .library, queue: { tracks })
            }
        case .artist:
            NavigationLink {
                CollectionView(initialSearch: hit.title)
            } label: {
                resultRow(hit) {
                    if let track = hit.artworkTrack.flatMap({ modelContext.model(for: $0) as? Track }) {
                        SongArtworkView(
                            request: ArtworkLookupRequest(track: track), customCoverID: track.customCoverID,
                            persistedTrack: track, tier: .thumbnail, priority: .normal
                        ) { placeholder }
                    } else {
                        placeholder
                    }
                }
            }
            .buttonStyle(.plain)
        case let .playlist(id):
            if let playlist = modelContext.model(for: id) as? Playlist {
                NavigationLink { PlaylistDetailView(playlist: playlist) } label: {
                    resultRow(hit) { PlaylistArtworkView(playlist: playlist) }
                }
                .buttonStyle(.plain)
            }
        case let .station(id):
            if let station = radio.station(id) {
                Button {
                    RadioLauncher.play(station, resume: true, store: radio, playback: playbackManager)
                } label: {
                    resultRow(hit) { RadioStationArtwork(station: station, cornerRadius: 0) }
                }
                .buttonStyle(.plain)
                .accessibilityHint("Plays the station")
            }
        }
    }

    /// Artists are round, everything with a cover is square; a station plays at once, the others open.
    private func resultRow(_ hit: SearchHit, @ViewBuilder artwork: () -> some View) -> some View {
        var isArtist = false, isStation = false
        switch hit.ref {
        case .artist: isArtist = true
        case .station: isStation = true
        default: break
        }
        return HStack(spacing: 14) {
            artwork()
                .frame(width: 50, height: 50)
                .clipShape(isArtist ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: 8, style: .continuous)))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(hit.title)
                    .font(
                        isArtist
                            ? ShaudiTheme.bodyFont(size: 17, relativeTo: .headline)
                            : ShaudiTheme.scriptFont(size: 23, relativeTo: .title3, for: hit.title)
                    )
                    .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                    .lineLimit(2)
                if !hit.subtitle.isEmpty {
                    Text(hit.subtitle)
                        .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                        .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Image(systemName: isStation ? "play.fill" : "chevron.forward")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var placeholder: some View {
        Image(systemName: "person.fill")
            .foregroundStyle(ShaudiTheme.lavenderText)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ShaudiTheme.dashboardPlaceholder)
    }
}
