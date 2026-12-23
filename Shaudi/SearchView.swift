//
//  SearchView.swift
//  Shaudi
//

import Combine
import SwiftData
import SwiftUI

@MainActor
final class SearchViewModel: ObservableObject {
    typealias SearchOperation = @Sendable (String, String?) async throws -> YouTubeSearchPage

    private struct CachedSearch {
        let rawResults: [YouTubeSearchResult]
        let results: [YouTubeSearchResult]
        let filteredResults: [FilteredSearchResult]
        let nextPageToken: String?
        let searchedDeeper: Bool
        let correction: QueryCorrection?
        let requestQuery: String
    }

    @Published var query = ""
    @Published private(set) var results: [YouTubeSearchResult] = []
    @Published private(set) var filteredResults: [FilteredSearchResult] = []
    /// On for every new search. Off shows the original results for this search only; never persisted.
    @Published private(set) var isFilteringEnabled = true
    @Published private(set) var visibleCount = 0
    @Published private(set) var isLoading = false
    @Published private(set) var isLoadingDeeper = false
    @Published private(set) var errorMessage: String?
    /// Set when the words sent to YouTube are a correction of what was typed; the listener can search the original instead.
    @Published private(set) var correction: QueryCorrection?

    private let metadataClient: YouTubeMetadataClient
    private let searchOperation: SearchOperation
    private let knowledgeProvider: @Sendable () async -> SearchLocalKnowledge
    private let correctionProvider: @Sendable (String) async -> QueryCorrection?
    private var uncorrectedQueries: Set<String> = []
    private let maximumCachedQueries = 20
    private var cache: [String: CachedSearch] = [:]
    private var cacheOrder: [String] = []
    private var metadataCache: [String: YouTubeMetadata] = [:]
    private var rawResults: [YouTubeSearchResult] = []
    private var normalizedQuery = ""
    private var requestQuery = ""
    private var nextPageToken: String?
    private var searchedDeeper = false
    private var activeRequestID = UUID()
    /// The request that is on its way, so Return does not send it a second time.
    private var sentRequestID: UUID?
    private var searchTask: Task<Void, Never>?

    init(
        metadataClient: YouTubeMetadataClient = YouTubeMetadataClient(),
        searchOperation: SearchOperation? = nil,
        knowledgeProvider: @escaping @Sendable () async -> SearchLocalKnowledge = { await SearchLocalKnowledge.live() },
        correctionProvider: @escaping @Sendable (String) async -> QueryCorrection? = { await QueryLexiconStore.shared.correction(for: $0) }
    ) {
        self.metadataClient = metadataClient
        self.searchOperation = searchOperation ?? { query, pageToken in
            try await metadataClient.searchWithFallback(query: query, pageToken: pageToken)
        }
        self.knowledgeProvider = knowledgeProvider
        self.correctionProvider = correctionProvider
    }

    var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isQueryTooShort: Bool {
        !trimmedQuery.isEmpty && trimmedQuery.count < 3
    }

    /// What the list shows right now: the filtered ranking, or everything the search returned.
    var activeResults: [YouTubeSearchResult] {
        isFilteringEnabled ? results : rawResults
    }

    /// How many of this search's results the filter is setting aside (long videos, non-music, clean versions).
    var hiddenCount: Int { filteredResults.count }

    func reason(for result: YouTubeSearchResult) -> SearchFilterReason? {
        filteredResults.first { $0.id == result.id }?.reason
    }

    var hasFilteredResults: Bool {
        !filteredResults.isEmpty
    }

    var nonMusicFilteredCount: Int {
        filteredResults.reduce(0) { $0 + ($1.reason == .nonMusic ? 1 : 0) }
    }

    var cleanVersionFilteredCount: Int {
        filteredResults.reduce(0) { $0 + ($1.reason == .cleanVersion ? 1 : 0) }
    }

    var hasAnyResults: Bool {
        !results.isEmpty || !filteredResults.isEmpty
    }

    var canShowMore: Bool {
        visibleCount < activeResults.count
    }

    var canSearchDeeper: Bool {
        hasAnyResults
            && visibleCount >= activeResults.count
            && nextPageToken != nil
            && !searchedDeeper
            && !isLoadingDeeper
    }

    var visibleResults: ArraySlice<YouTubeSearchResult> {
        activeResults.prefix(visibleCount)
    }

    /// Instant and local: both lists were built when the results arrived, so this never searches again.
    func setFilteringEnabled(_ enabled: Bool) {
        guard enabled != isFilteringEnabled else { return }
        isFilteringEnabled = enabled
        visibleCount = min(max(visibleCount, 5), activeResults.count)
    }

    func toggleFiltering() {
        setFilteringEnabled(!isFilteringEnabled)
    }

    func queryDidChange() {
        let newNormalizedQuery = Self.normalize(query)
        guard newNormalizedQuery != normalizedQuery else {
            return
        }

        normalizedQuery = newNormalizedQuery
        requestQuery = trimmedQuery
        activeRequestID = UUID()
        searchTask?.cancel()
        searchTask = nil
        rawResults = []
        results = []
        filteredResults = []
        isFilteringEnabled = true
        visibleCount = 0
        nextPageToken = nil
        searchedDeeper = false
        errorMessage = nil
        correction = nil
        isLoading = false
        isLoadingDeeper = false

        guard !newNormalizedQuery.isEmpty, trimmedQuery.count >= 3 else {
            return
        }

        if let cachedSearch = cache[newNormalizedQuery] {
            searchLog("Query cache hit: \(newNormalizedQuery)")
            apply(cachedSearch)
            return
        }

        let requestID = activeRequestID
        let requestQuery = self.requestQuery
        isLoading = true
        searchTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(700))
                guard let self, !Task.isCancelled else {
                    return
                }

                await self.performSearch(
                    requestQuery: requestQuery,
                    normalizedQuery: newNormalizedQuery,
                    requestID: requestID
                )
            } catch is CancellationError {
                return
            } catch {
                return
            }
        }
    }

    /// Runs search immediately without debounce (useful for explicit submit or deterministic tests).
    func searchNow() async {
        let newNormalizedQuery = Self.normalize(query)
        guard !newNormalizedQuery.isEmpty, trimmedQuery.count >= 3 else {
            return
        }
        if newNormalizedQuery == normalizedQuery, hasAnyResults || sentRequestID == activeRequestID {
            return
        }
        normalizedQuery = newNormalizedQuery
        requestQuery = trimmedQuery
        activeRequestID = UUID()
        searchTask?.cancel()
        searchTask = nil
        rawResults = []
        results = []
        filteredResults = []
        isFilteringEnabled = true
        visibleCount = 0
        nextPageToken = nil
        searchedDeeper = false
        errorMessage = nil
        correction = nil
        if let cachedSearch = cache[newNormalizedQuery] {
            apply(cachedSearch)
            return
        }
        isLoading = true
        await performSearch(
            requestQuery: requestQuery,
            normalizedQuery: newNormalizedQuery,
            requestID: activeRequestID
        )
    }

    /// "Search instead for what I typed": one deliberate extra request, never made on its own.
    func searchOriginal() {
        guard correction != nil, !normalizedQuery.isEmpty else { return }
        uncorrectedQueries.insert(normalizedQuery)
        cache.removeValue(forKey: normalizedQuery)
        cacheOrder.removeAll { $0 == normalizedQuery }
        normalizedQuery = ""
        Task { await searchNow() }
    }

    func showMore() {
        visibleCount = min(visibleCount + 5, activeResults.count)
    }

    func searchDeeper() {
        guard let pageToken = nextPageToken, canSearchDeeper else {
            return
        }

        let requestID = activeRequestID
        let normalizedQuery = self.normalizedQuery
        let requestQuery = self.requestQuery
        isLoadingDeeper = true
        errorMessage = nil
        searchLog("Loading next search page")

        searchTask = Task { [weak self] in
            guard let self else {
                return
            }

            do {
                let page = try await searchOperation(requestQuery, pageToken)
                guard isCurrent(requestID: requestID, normalizedQuery: normalizedQuery) else {
                    searchLog("Stale query response discarded")
                    return
                }

                let existingVideoIDs = Set(rawResults.map(\.youtubeVideoID))
                let uniqueResults = page.results.filter {
                    !existingVideoIDs.contains($0.youtubeVideoID)
                }
                rawResults.append(contentsOf: uniqueResults)
                let knowledge = await knowledgeProvider()
                guard isCurrent(requestID: requestID, normalizedQuery: normalizedQuery) else {
                    return
                }
                let outcome = SearchRelevanceFilter.process(
                    query: requestQuery,
                    results: rawResults,
                    knowledge: knowledge
                )
                results = outcome.rankedResults
                filteredResults = outcome.filteredResults
                visibleCount = min(max(visibleCount, 5), activeResults.count)
                searchedDeeper = true
                nextPageToken = nil
                isLoadingDeeper = false
                searchTask = nil
                cacheSearch(for: normalizedQuery)
                searchLog("Query completed with \(results.count) ranked and \(filteredResults.count) filtered results")
            } catch is CancellationError {
                return
            } catch {
                guard isCurrent(requestID: requestID, normalizedQuery: normalizedQuery) else {
                    searchLog("Stale query response discarded")
                    return
                }

                searchedDeeper = true
                nextPageToken = nil
                isLoadingDeeper = false
                searchTask = nil
                errorMessage = error.localizedDescription
                cacheSearch(for: normalizedQuery)
            }
        }
    }

    func detailedMetadata(for result: YouTubeSearchResult) async throws -> YouTubeMetadata {
        if let metadata = metadataCache[result.youtubeVideoID] {
            return metadata
        }

        // The search page already carries everything but, sometimes, the length. Only a missing length is worth making
        // a tap wait for a request, and a failed one is no reason not to play.
        let known = YouTubeMetadata(
            title: result.title, channelTitle: result.channelTitle, thumbnailURL: result.thumbnailURL, duration: result.duration
        )
        guard result.duration == nil else { return known }

        searchLog("Metadata fetch started for \(result.youtubeVideoID)")
        do {
            let metadata = try await metadataClient.metadata(for: result.youtubeVideoID)
            metadataCache[result.youtubeVideoID] = metadata
            return metadata
        } catch let error as YouTubeMetadataClient.ClientError where error.isRefusal {
            return known
        }
    }

    private func performSearch(
        requestQuery: String,
        normalizedQuery: String,
        requestID: UUID
    ) async {
        searchLog("Query started: \(normalizedQuery)")
        sentRequestID = requestID
        defer { if sentRequestID == requestID { sentRequestID = nil } }

        do {
            // A confident spelling correction replaces the words of this one request; it never adds a request.
            var requestQuery = requestQuery
            var applied: QueryCorrection?
            if !uncorrectedQueries.contains(normalizedQuery), let found = await correctionProvider(requestQuery) {
                guard isCurrent(requestID: requestID, normalizedQuery: normalizedQuery) else { return }
                applied = found
                requestQuery = found.corrected
                self.requestQuery = requestQuery
                searchLog("Query corrected before sending")
            }
            let page = try await searchOperation(requestQuery, nil)
            guard isCurrent(requestID: requestID, normalizedQuery: normalizedQuery) else {
                searchLog("Stale query response discarded")
                return
            }
            correction = applied

            let knowledge = await knowledgeProvider()
            guard isCurrent(requestID: requestID, normalizedQuery: normalizedQuery) else {
                return
            }

            rawResults = page.results
            let outcome = SearchRelevanceFilter.process(
                query: requestQuery,
                results: page.results,
                knowledge: knowledge
            )
            results = outcome.rankedResults
            filteredResults = outcome.filteredResults
            visibleCount = min(5, activeResults.count)
            nextPageToken = page.nextPageToken
            searchedDeeper = false
            isLoading = false
            searchTask = nil
            cacheSearch(for: normalizedQuery)
            searchLog("Query completed with \(results.count) ranked and \(filteredResults.count) filtered results")
        } catch is CancellationError {
            return
        } catch {
            guard isCurrent(requestID: requestID, normalizedQuery: normalizedQuery) else {
                searchLog("Stale query response discarded")
                return
            }

            isLoading = false
            searchTask = nil
            errorMessage = error.localizedDescription
        }
    }

    private func isCurrent(requestID: UUID, normalizedQuery: String) -> Bool {
        activeRequestID == requestID && self.normalizedQuery == normalizedQuery
    }

    private func apply(_ cachedSearch: CachedSearch) {
        rawResults = cachedSearch.rawResults
        results = cachedSearch.results
        filteredResults = cachedSearch.filteredResults
        isFilteringEnabled = true
        visibleCount = min(5, activeResults.count)
        nextPageToken = cachedSearch.nextPageToken
        searchedDeeper = cachedSearch.searchedDeeper
        correction = cachedSearch.correction
        requestQuery = cachedSearch.requestQuery
    }

    private func cacheSearch(for normalizedQuery: String) {
        cache[normalizedQuery] = CachedSearch(
            rawResults: rawResults,
            results: results,
            filteredResults: filteredResults,
            nextPageToken: nextPageToken,
            searchedDeeper: searchedDeeper,
            correction: correction,
            requestQuery: requestQuery
        )
        cacheOrder.removeAll { $0 == normalizedQuery }
        cacheOrder.append(normalizedQuery)

        if cacheOrder.count > maximumCachedQueries {
            let expiredQuery = cacheOrder.removeFirst()
            cache.removeValue(forKey: expiredQuery)
        }
    }

    private static func normalize(_ query: String) -> String {
        query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }
}

/// Finding new music on YouTube. What the listener already has is searched from the Library.
struct SearchView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var playbackManager: PlaybackManager
    @EnvironmentObject private var appearanceSettings: AppearanceSettings

    @Query(sort: \Track.dateAdded, order: .reverse)
    private var libraryTracks: [Track]

    @StateObject private var viewModel = SearchViewModel()
    @StateObject private var viewport = PreResolutionViewport(owner: "search", context: .search, limit: { $0.searchTargets })
    /// The answer to the words before these. It stays, dimmed, until the next one arrives, so typing does not empty the page.
    @State private var previousResults: [YouTubeSearchResult] = []
    @State private var activeActions: Set<String> = []
    @State private var playRequestID: UUID?
    @State private var errorMessage: String?
    @State private var isShowingManualTrackAdd = false
    @State private var isShowingYouTubePlaylistImport = false
    @State private var playlistResult: YouTubeSearchResult?
    /// Whoever was searched for, or sings most of what was found.
    @State private var artist: ArtistRef?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    PageTitle(title: "Search") {
                        Menu {
                            Button("Add a Song by Link", systemImage: "link") { isShowingManualTrackAdd = true }
                            Button("Import YouTube Playlist", systemImage: "square.and.arrow.down") { isShowingYouTubePlaylistImport = true }
                        } label: {
                            PageAction(title: "Add by Link or Import", systemImage: "plus")
                        }
                        .padding(.trailing, -10)
                    }
                    SearchField(
                        text: $viewModel.query, prompt: "Search YouTube",
                        onSubmit: { Task { await viewModel.searchNow() } }
                    )
                    .padding(.top, 6)

                    if viewModel.trimmedQuery.isEmpty {
                        QuietNote(
                            systemImage: "music.note",
                            title: "What would you like to hear?"
                        )
                        .padding(.top, 40)
                    } else {
                        VStack(alignment: .leading, spacing: 0) { youTubeSection }
                            .padding(.top, 20)
                    }
                }
                .padding(.horizontal, ShaudiTheme.margin)
                .padding(.bottom, 12)
            }
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.immediately)
            .pageRoom()
            .toolbarVisibility(.hidden, for: .navigationBar)
            .modifier(CatalogRoutes())
        }
        .tint(appearanceSettings.primaryTextColor)
        .sheet(isPresented: $isShowingManualTrackAdd) {
            ManualTrackAdditionView()
        }
        .sheet(isPresented: $isShowingYouTubePlaylistImport) {
            YouTubePlaylistImportView()
        }
        .sheet(item: $playlistResult) { AddToPlaylistSheet(track: trackForPlaylist($0)) }
        .onChange(of: viewModel.query) {
            viewport.reset()
            viewModel.queryDidChange()
            if viewModel.trimmedQuery.isEmpty { previousResults = [] }
        }
        .onChange(of: viewModel.results) { _, results in
            if !results.isEmpty { previousResults = Array(viewModel.visibleResults) }
        }
        .task(id: viewModel.results.prefix(3).map(\.id)) { await findArtist() }
        .onAppear { viewport.attach(playbackManager) }
        .onDisappear { viewport.reset() }
        .alert(
            "Couldn’t Complete Action",
            isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                errorMessage = nil
            }
        } message: {
            Text(errorMessage ?? "Please try again.")
        }
    }

    // MARK: YouTube

    @ViewBuilder
    private var youTubeSection: some View {
        if viewModel.isQueryTooShort {
            QuietNote(systemImage: "text.cursor", title: "Keep typing", message: "YouTube needs three letters or more.")
        } else if viewModel.hasAnyResults {
            if let artist { ArtistResult(artist: artist).padding(.bottom, 14) }
            youTubeHeading
            answer
        } else if viewModel.isLoading {
            if previousResults.isEmpty {
                VStack(spacing: 14) {
                    ProgressView()
                    Text("Searching YouTube…")
                        .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .body))
                        .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 56)
            } else {
                youTubeHeading
                ForEach(previousResults) { resultRow($0) }
                    .opacity(0.35)
                    .disabled(true)
                    .accessibilityHidden(true)
            }
        } else if let searchError = viewModel.errorMessage {
            QuietNote(
                systemImage: "wifi.exclamationmark", title: "YouTube didn’t answer", message: searchError,
                actionTitle: "Try Again"
            ) { Task { await viewModel.searchNow() } }
        } else {
            QuietNote(
                systemImage: "magnifyingglass", title: "Nothing on YouTube for “\(viewModel.trimmedQuery)”",
                message: "Fewer words often find more. The artist’s name alone works too."
            )
        }
    }

    /// The device says whether an artist is meant; one kept request then finds their page and photograph.
    private func findArtist() async {
        guard viewModel.hasAnyResults else { return }
        let singers = viewModel.results.prefix(3).map(\.cleanedArtist)
        let main = singers.first { name in singers.count { SongNormalization.text($0) == SongNormalization.text(name) } > 1 }
        var found = await ArtistCatalog.shared.wellKnown(viewModel.trimmedQuery)
        if found == nil, let main { found = await ArtistCatalog.shared.wellKnown(main) }
        guard !Task.isCancelled else { return }
        guard let found else { return artist = nil }
        if artist.map({ SongNormalization.text($0.name) }) != SongNormalization.text(found.name) { artist = found }
        guard artist?.deezerID == nil, case .found(let known)? = try? await ArtistCatalog.shared.identify(ArtistCredit(name: found.name)) else { return }
        if artist == found { artist = known }
    }

    private var youTubeHeading: some View {
        HStack {
            SectionTitle("On YouTube")
            Spacer()
            if viewModel.isLoading {
                ProgressView().accessibilityLabel("Searching YouTube")
            } else if viewModel.hiddenCount > 0 {
                SearchFilterToggle(isOn: viewModel.isFilteringEnabled, hidden: viewModel.hiddenCount) {
                    withAnimation(.snappy(duration: 0.22)) { viewModel.toggleFiltering() }
                }
            }
        }
        .frame(minHeight: 44)
    }

    @ViewBuilder
    private var answer: some View {
        if let correction = viewModel.correction {
            SearchCorrectionNotice(correction: correction, searchOriginal: viewModel.searchOriginal)
        }
        if viewModel.isFilteringEnabled, viewModel.results.isEmpty {
            QuietNote(
                systemImage: "line.3.horizontal.decrease.circle", title: "Everything here was set aside",
                message: "All \(viewModel.hiddenCount) results looked like clean versions, long videos, or something other than music."
            )
        }

        ForEach(Array(viewModel.visibleResults.enumerated()), id: \.element.id) { index, result in
            resultRow(result)
                .preResolvesWhileVisible(result.youtubeVideoID, order: index, in: viewport)
        }

        if let searchError = viewModel.errorMessage {
            Text(searchError)
                .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                .padding(.top, 10)
        }
        if viewModel.isLoadingDeeper {
            ProgressView()
                .frame(maxWidth: .infinity, minHeight: 46)
                .padding(.top, 14)
                .accessibilityLabel("Looking for more on YouTube")
        } else if viewModel.canShowMore || viewModel.canSearchDeeper {
            // What is already here comes first; after that one more page is asked of YouTube.
            Button("Show more") {
                withAnimation(.easeInOut(duration: 0.2)) {
                    if viewModel.canShowMore { viewModel.showMore() } else { viewModel.searchDeeper() }
                }
            }
            .buttonStyle(QuietButtonStyle())
            .frame(maxWidth: .infinity)
            .padding(.top, 14)
        }
    }

    private func resultRow(_ result: YouTubeSearchResult) -> some View {
        let isBusy = activeActions.contains(result.youtubeVideoID)
        let state = playbackManager.isCurrentPlayable(result.youtubeVideoID) ? playbackManager.state : .idle
        var isStarting = false, hasFailed = false
        switch state {
        case .resolving, .loading: isStarting = true
        case .failed: hasFailed = true
        default: break
        }
        let note = hasFailed ? "Couldn’t play this. Tap to try again."
            : viewModel.isFilteringEnabled ? nil : viewModel.reason(for: result)?.label

        return HStack(spacing: 0) {
            Button {
                play(result)
            } label: {
                SongRowLabel(
                    title: result.cleanedTitle, artist: result.cleanedArtist, note: note,
                    request: ArtworkLookupRequest(searchResult: result),
                    isPlaying: state == .idle || hasFailed ? nil : state == .playing
                )
            }
            .buttonStyle(.plain)
            .disabled(isBusy)

            Group {
                if isBusy || isStarting {
                    ProgressView()
                } else if isInLibrary(result) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(ShaudiTheme.accentText)
                        .accessibilityLabel("In your Library")
                } else {
                    Button { addToLibrary(result) } label: {
                        Image(systemName: "plus.circle")
                            .font(.title3)
                            .foregroundStyle(ShaudiTheme.accentText)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Add “\(result.cleanedTitle)” to Library")
                }
            }
            .frame(width: 44, height: 44)

            resultMenu(result)
                .padding(.trailing, -12)
        }
    }

    private func resultMenu(_ result: YouTubeSearchResult) -> some View {
        Menu {
            Button {
                addToLibrary(result)
            } label: {
                Label(
                    isInLibrary(result) ? "Already in Library" : "Add to Library",
                    systemImage: isInLibrary(result) ? "checkmark" : "plus"
                )
            }
            .disabled(isInLibrary(result))

            Button("Add to Playlist", systemImage: "text.badge.plus") { playlistResult = result }

            QueueMenuItems { existingTrack(for: result.youtubeVideoID) ?? trackForPlaylist(result) }

            Divider()

            RadioSongMenuItems(
                resolve: {
                    let query = viewModel.trimmedQuery
                    let identity = await RadioLauncher.identity(for: result, query: query)
                    guard !identity.artist.isEmpty, !identity.title.isEmpty else { return nil }
                    return RadioSongRef(identity: identity, videoID: result.youtubeVideoID, artworkURL: result.thumbnailURL)
                },
                identity: { SongIdentity(artist: result.cleanedArtist, title: result.cleanedTitle) }
            )
        } label: {
            SongMenuDots(song: result.cleanedTitle)
        }
        .disabled(activeActions.contains(result.youtubeVideoID))
    }

    private func play(_ result: YouTubeSearchResult) {
        let searchQuery = viewModel.trimmedQuery
        playbackManager.prepareForManualSearchPlayback()
        playbackManager.promotePreResolution(for: result.youtubeVideoID)
        let requestID = UUID()
        playRequestID = requestID
        beginAction(for: result)

        Task {
            defer { endAction(for: result) }

            do {
                let metadata = try await viewModel.detailedMetadata(for: result)
                guard playRequestID == requestID else {
                    return
                }

                let playableTrack = PlayableTrack(
                    youtubeVideoID: result.youtubeVideoID,
                    youtubeTitle: metadata.title,
                    youtubeChannel: metadata.channelTitle,
                    thumbnailURL: metadata.thumbnailURL ?? result.thumbnailURL,
                    duration: metadata.duration
                )
                let learnedIdentity = await PersistentYouTubeResolutionCache.shared
                    .learnedIdentity(forVideoID: result.youtubeVideoID)
                searchLog("Playing transient result \(result.youtubeVideoID)")
                playbackManager.play(
                    playableTrack,
                    canonicalIdentity: learnedIdentity,
                    searchQuery: searchQuery
                )
                teachResolution(
                    result: result,
                    metadata: metadata,
                    source: .manualSearch,
                    searchQuery: searchQuery
                )
            } catch is CancellationError {
                return
            } catch {
                guard playRequestID == requestID else {
                    return
                }

                errorMessage = error.localizedDescription
            }
        }
    }

    private func addToLibrary(_ result: YouTubeSearchResult) {
        guard existingTrack(for: result.youtubeVideoID) == nil else {
            return
        }

        beginAction(for: result)
        Task {
            defer { endAction(for: result) }

            do {
                let metadata = try await viewModel.detailedMetadata(for: result)
                guard existingTrack(for: result.youtubeVideoID) == nil else {
                    RadioStationStore.shared.notice = "Already in Library"
                    return
                }

                let track = makeTrack(for: result, metadata: metadata)
                let persistedTrack = try TrackPersistence.promoteOrReuse(
                    track: track,
                    in: modelContext,
                    targetPlaylist: nil,
                    existingLibraryTracks: libraryTracks
                )
                teachResolution(result: result, metadata: metadata, source: .library)
                RadioStationStore.shared.notice = "Added “\(persistedTrack.displayTitle)” to Library"
                searchLog("Saved Library track \(result.youtubeVideoID)")
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func beginAction(for result: YouTubeSearchResult) {
        errorMessage = nil
        activeActions.insert(result.youtubeVideoID)
    }

    private func endAction(for result: YouTubeSearchResult) {
        activeActions.remove(result.youtubeVideoID)
    }

    private func existingTrack(for videoID: String) -> Track? {
        libraryTracks.first { $0.youtubeVideoID == videoID }
    }

    private func isInLibrary(_ result: YouTubeSearchResult) -> Bool {
        existingTrack(for: result.youtubeVideoID) != nil
    }

    private func trackForPlaylist(_ result: YouTubeSearchResult) -> Track {
        var components = URLComponents(string: "https://www.youtube.com/watch")!
        components.queryItems = [URLQueryItem(name: "v", value: result.youtubeVideoID)]
        return Track(
            title: result.title,
            youtubeURL: components.url!,
            youtubeVideoID: result.youtubeVideoID,
            channelTitle: result.channelTitle,
            thumbnailURL: result.thumbnailURL,
            duration: result.duration,
            metadataLastRefreshed: .now
        )
    }

    private func makeTrack(
        for result: YouTubeSearchResult,
        metadata: YouTubeMetadata
    ) -> Track {
        var components = URLComponents(string: "https://www.youtube.com/watch")!
        components.queryItems = [URLQueryItem(name: "v", value: result.youtubeVideoID)]

        return Track(
            title: metadata.title,
            youtubeURL: components.url!,
            youtubeVideoID: result.youtubeVideoID,
            channelTitle: metadata.channelTitle,
            thumbnailURL: metadata.thumbnailURL ?? result.thumbnailURL,
            duration: metadata.duration,
            metadataLastRefreshed: .now
        )
    }

    private func teachResolution(
        result: YouTubeSearchResult,
        metadata: YouTubeMetadata,
        source: YouTubeResolutionKnowledgeSource,
        searchQuery: String? = nil
    ) {
        Task {
            await YouTubeResolutionKnowledgeTeacher.learnIfConfident(
                videoID: result.youtubeVideoID,
                rawTitle: metadata.title,
                displayedArtist: metadata.channelTitle,
                sourceChannel: metadata.channelTitle,
                userArtistOverride: nil,
                metadata: YouTubeResolutionMetadata(
                    title: metadata.title,
                    channel: metadata.channelTitle,
                    thumbnailURL: metadata.thumbnailURL ?? result.thumbnailURL,
                    duration: metadata.duration
                ),
                source: source,
                searchQuery: searchQuery
            )
        }
    }
}

private struct ArtistResult: View {
    let artist: ArtistRef
    @Environment(CatalogRoute.self) private var route: CatalogRoute?
    @ScaledMetric(relativeTo: .title2) private var side = 64.0

    var body: some View {
        Button { route?.artist = ArtistCredit(artist) } label: {
            HStack(spacing: 16) {
                ArtistPortrait(name: artist.name, photo: artist.photo, letterSize: 28)
                    .frame(width: min(side, 96), height: min(side, 96))
                Text(artist.name)
                    .font(ShaudiTheme.scriptFont(size: 30, relativeTo: .title2, for: artist.name))
                    .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                    .lineLimit(2)
                Spacer(minLength: 4)
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(RadioPressStyle())
        .accessibilityHint("Opens the artist’s page")
    }
}

private func searchLog(_ message: String) {
#if DEBUG
    print("[Search] \(message)")
#endif
}

/// Search sets clean versions, long videos and everything that is not music aside. This says how many, and brings them back.
struct SearchFilterToggle: View {
    let isOn: Bool
    let hidden: Int
    let action: () -> Void

    var body: some View {
        Button(isOn ? "Show \(hidden) hidden" : "Hide \(hidden) again", action: action)
            .buttonStyle(HeadingButtonStyle())
            .sensoryFeedback(.selection, trigger: isOn)
            .accessibilityLabel("Result filter")
            .accessibilityValue(isOn ? "On, \(hidden) hidden" : "Off, showing all results")
            .accessibilityHint("Hides clean versions, non-music and videos over ten minutes for this search")
    }
}
