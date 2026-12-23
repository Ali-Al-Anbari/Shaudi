//
//  RadioSongSearch.swift
//  Shaudi
//

import Combine
import SwiftUI

@MainActor
final class RadioSearchModel: ObservableObject {
    enum Phase: Equatable { case idle, tooShort, loading, results, empty, failed(String) }

    /// Notices its own changes: a page that watched it would miss some when letters arrive faster than the screen is drawn,
    /// and the search would then wait forever.
    @Published var query = "" {
        didSet { if query != oldValue { queryChanged() } }
    }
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

    /// The keyboard's Search key. Answers come by themselves, so there is only something to do when one did not.
    func retryIfFailed() {
        if case .failed = phase { queryChanged() }
    }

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
                let page = try await client.searchWithFallback(query: sent)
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
    private var cancellable: AnyCancellable?

    init() {
        isOnline = !RecommendationNetworkConditions.current.isUnavailable
        cancellable = NotificationCenter.default
            .publisher(for: .shaudiNetworkConditionsDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.isOnline = !RecommendationNetworkConditions.current.isUnavailable
            }
    }
}

// MARK: - Results

/// What YouTube answers when a song is looked up for a station: the same on the Radio page and in the window that adds a song.
struct RadioSongResults: View {
    @ObservedObject var search: RadioSearchModel
    var isOnline = true
    /// The song being looked up right now; the others wait for it.
    let busyID: String?
    let choose: (YouTubeSearchResult) -> Void

    var body: some View {
        switch search.phase {
        case .idle:
            EmptyView()
        case .tooShort:
            QuietNote(systemImage: "text.cursor", title: "Keep typing", message: "Three letters are enough to start looking.")
        case .loading:
            VStack(spacing: 14) {
                ProgressView()
                Text("Looking…")
                    .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .body))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 56)
        case .empty:
            QuietNote(systemImage: "magnifyingglass", title: "Nothing by that name", message: "Try the song’s title with the artist’s name.")
        case .failed:
            QuietNote(
                systemImage: "wifi.exclamationmark", title: isOnline ? "Search didn’t answer" : "You’re offline",
                message: isOnline ? "Give it a moment, then try again." : "Saved stations still open. A new one needs a connection.",
                actionTitle: "Try Again", action: search.queryChanged
            )
        case .results:
            answer
        }
    }

    private var answer: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let correction = search.correction {
                SearchCorrectionNotice(correction: correction, searchOriginal: search.searchOriginal)
            }
            if search.results.isEmpty || !search.filtered.isEmpty {
                HStack {
                    if search.results.isEmpty {
                        Text("Nothing close was found.")
                            .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .subheadline))
                            .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                    }
                    Spacer(minLength: 12)
                    if !search.filtered.isEmpty {
                        SearchFilterToggle(isOn: !search.showsFiltered, hidden: search.filtered.count) {
                            withAnimation(.snappy(duration: 0.22)) { search.showsFiltered.toggle() }
                        }
                    }
                }
                .frame(minHeight: 44)
            }
            ForEach(search.results) { row($0) }
            if search.showsFiltered {
                ForEach(search.filtered) { row($0.result, note: $0.reason.label) }
            }
        }
    }

    private func row(_ result: YouTubeSearchResult, note: String? = nil) -> some View {
        Button { choose(result) } label: {
            HStack(spacing: 8) {
                SongRowLabel(
                    title: result.cleanedTitle, artist: result.cleanedArtist, note: note, request: ArtworkLookupRequest(searchResult: result)
                )
                Group {
                    if busyID == result.youtubeVideoID { ProgressView() } else { RadioSignalMark(size: 24, tint: ShaudiTheme.accentText) }
                }
                .frame(width: 36, height: 44)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(RadioPressStyle())
        .disabled(busyID != nil)
    }
}

// MARK: - Choosing a song for a station

/// Searches for a song and adds it to a station, or swaps it for one the station already has.
struct RadioSeedPicker: View {
    enum Mode: Identifiable, Hashable {
        case add
        case replace(String)
        var id: String { if case .replace(let key) = self { "replace-\(key)" } else { "add" } }
    }

    let mode: Mode
    let stationID: UUID
    @ObservedObject var store: RadioStationStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var search = RadioSearchModel()
    @State private var busyID: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    SearchField(text: $search.query, prompt: "Search for a song", startsFocused: true, onSubmit: search.retryIfFailed)
                    RadioSongResults(search: search, busyID: busyID, choose: pick)
                }
                .padding(ShaudiTheme.margin)
            }
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .shaudiTitle(mode == .add ? "Add a song" : "Replace the song")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .shaudiSheet()
        }
    }

    private func pick(_ result: YouTubeSearchResult) {
        busyID = result.youtubeVideoID
        let query = search.trimmed
        Task {
            let identity = await RadioLauncher.identity(for: result, query: query)
            busyID = nil
            guard !identity.artist.isEmpty, !identity.title.isEmpty else {
                store.notice = "That one didn’t look like a song"
                return
            }
            let song = RadioSongRef(identity: identity, videoID: result.youtubeVideoID, artworkURL: result.thumbnailURL)
            switch mode {
            case .add:
                if let station = store.station(stationID) { RadioActions.add(song, to: station, store: store) }
            case .replace(let key):
                store.notice = store.replaceSeed(key: key, with: song.radioSeed, in: stationID) ? "Song replaced" : "The station already has that song"
            }
            dismiss()
        }
    }
}
