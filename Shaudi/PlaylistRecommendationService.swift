//
//  PlaylistRecommendationService.swift
//  Shaudi
//

import Foundation
import SwiftData

struct PlaylistVibeProfile {
    let representativeAnchors: [RecommendationSeed]
    let existingIdentities: Set<SongIdentity>
    let existingVideoIDs: Set<String>
    /// Songs per normalised artist, to hold back artists the playlist already has plenty of.
    var artistCounts: [String: Int] = [:]
    /// How much of the playlist each anchor stands for: its artist's song count shared among that artist's anchors.
    var anchorWeights: [SongIdentity: Double] = [:]

    static func build(from tracks: [Track], rotation: Int = 0) -> PlaylistVibeProfile {
        var existingIdentities = Set<SongIdentity>()
        var existingVideoIDs = Set<String>()
        var validSeeds: [RecommendationSeed] = []

        for track in tracks {
            let videoID = track.youtubeVideoID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !videoID.isEmpty {
                existingVideoIDs.insert(videoID)
            }

            let seed = RecommendationSeed(persistedTrack: track)

            guard !seed.cleanedArtist.isEmpty, !seed.cleanedTitle.isEmpty else {
                continue
            }

            existingIdentities.insert(seed.songIdentity)
            validSeeds.append(seed)
        }

        var seenIdentities = Set<SongIdentity>()
        var uniqueSeeds: [RecommendationSeed] = []
        for seed in validSeeds {
            if seenIdentities.insert(seed.songIdentity).inserted {
                uniqueSeeds.append(seed)
            }
        }

        let anchors = selectRepresentativeAnchors(from: uniqueSeeds, rotation: rotation)

        var artistCounts: [String: Int] = [:]
        for seed in uniqueSeeds { artistCounts[RecommendationEngine.leadArtistKey(seed.cleanedArtist), default: 0] += 1 }
        var anchorsPerArtist: [String: Int] = [:]
        for anchor in anchors { anchorsPerArtist[RecommendationEngine.leadArtistKey(anchor.cleanedArtist), default: 0] += 1 }
        var anchorWeights: [SongIdentity: Double] = [:]
        for anchor in anchors {
            let artist = RecommendationEngine.leadArtistKey(anchor.cleanedArtist)
            anchorWeights[anchor.songIdentity] = Double(artistCounts[artist] ?? 1) / Double(anchorsPerArtist[artist] ?? 1)
        }

        return PlaylistVibeProfile(
            representativeAnchors: anchors,
            existingIdentities: existingIdentities,
            existingVideoIDs: existingVideoIDs,
            artistCounts: artistCounts,
            anchorWeights: anchorWeights
        )
    }

    static func selectRepresentativeAnchors(
        from seeds: [RecommendationSeed],
        rotation: Int = 0
    ) -> [RecommendationSeed] {
        guard !seeds.isEmpty else { return [] }
        if seeds.count == 1 { return seeds }
        if seeds.count <= 3 { return seeds }

        var artistMap: [String: [RecommendationSeed]] = [:]
        var artistOrder: [String] = []
        for seed in seeds {
            let normArtist = SongNormalization.text(seed.cleanedArtist)
            if artistMap[normArtist] == nil {
                artistOrder.append(normArtist)
            }
            artistMap[normArtist, default: []].append(seed)
        }

        var sortedArtists = artistOrder.sorted { a1, a2 in
            let count1 = artistMap[a1]?.count ?? 0
            let count2 = artistMap[a2]?.count ?? 0
            if count1 != count2 {
                return count1 > count2
            }
            return a1 < a2
        }

        if rotation > 0 && sortedArtists.count > 1 {
            let offset = rotation % sortedArtists.count
            sortedArtists = Array(sortedArtists[offset...] + sortedArtists[..<offset])
        }

        // Enough anchors that every vibe of an eclectic playlist is likely to be represented.
        let targetAnchorCount = min(8, seeds.count)
        var selected: [RecommendationSeed] = []
        var artistPointers: [String: Int] = [:]

        while selected.count < targetAnchorCount {
            var addedInRound = false
            for artist in sortedArtists {
                guard selected.count < targetAnchorCount else { break }
                guard let tracksForArtist = artistMap[artist] else { continue }
                let pointer = artistPointers[artist, default: 0]
                if pointer < tracksForArtist.count {
                    selected.append(tracksForArtist[pointer])
                    artistPointers[artist] = pointer + 1
                    addedInRound = true
                }
            }
            if !addedInRound {
                break
            }
        }

        return selected
    }
}

struct ScoredPlaylistCandidate: Hashable {
    let track: LastFMSimilarTrack
    let identity: SongIdentity
    let score: Double
}

struct PlaylistRecommendationResult {
    var visibleRecommendations: [ResolvedRecommendation]
    var spareResolved: [ResolvedRecommendation]
    var deferredCandidates: [ScoredPlaylistCandidate]
}

private struct SavedPlaylistRecommendation: Codable {
    let artist: String
    let title: String
    let match: Double
    let videoID: String
    let youtubeTitle: String
    let channelTitle: String
    let thumbnailURL: URL?
    let duration: TimeInterval?

    init(_ item: ResolvedRecommendation) {
        artist = item.artist
        title = item.title
        match = item.match.isFinite ? item.match : 0
        videoID = item.youtubeResult.youtubeVideoID
        youtubeTitle = item.youtubeResult.title
        channelTitle = item.youtubeResult.channelTitle
        thumbnailURL = item.youtubeResult.thumbnailURL
        duration = item.youtubeResult.duration
    }

    var recommendation: ResolvedRecommendation? {
        let identity = SongIdentity(artist: artist, title: title)
        guard !videoID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !identity.artist.isEmpty, !identity.title.isEmpty,
              !SongNormalization.text(identity.artist).isEmpty,
              !SongNormalization.baseTitle(identity.title).isEmpty
        else { return nil }
        return ResolvedRecommendation(
            artist: identity.artist,
            title: identity.title,
            match: match,
            youtubeResult: YouTubeSearchResult(
                youtubeVideoID: videoID,
                title: youtubeTitle.isEmpty ? title : youtubeTitle,
                channelTitle: channelTitle.isEmpty ? artist : channelTitle,
                thumbnailURL: thumbnailURL,
                duration: duration
            )
        )
    }
}

@MainActor
final class PlaylistRejectionStore {
    static let shared = PlaylistRejectionStore()

    private static let keyPrefix = "shaudi.playlist.rejections."

    private let defaults: UserDefaults
    private let maxRejections = 100

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    static func playlistKey(_ playlist: Playlist) -> String {
        String(describing: playlist.persistentModelID)
    }

    private func key(for playlistID: String) -> String {
        "\(Self.keyPrefix)\(playlistID)"
    }

    func isRejected(_ identity: SongIdentity, videoID: String? = nil, for playlistID: String) -> Bool {
        let keys = defaults.stringArray(forKey: key(for: playlistID)) ?? []
        let keySet = Set(keys)
        if keySet.contains(identity.cacheKey) {
            return true
        }
        if let videoID, !videoID.isEmpty, keySet.contains("video:\(videoID)") {
            return true
        }
        return false
    }

    func reject(_ identity: SongIdentity, videoID: String? = nil, for playlistID: String) {
        let storageKey = key(for: playlistID)
        var keys = defaults.stringArray(forKey: storageKey) ?? []
        keys.removeAll { $0 == identity.cacheKey || (videoID != nil && $0 == "video:\(videoID!)") }
        keys.insert(identity.cacheKey, at: 0)
        if let videoID, !videoID.isEmpty {
            keys.insert("video:\(videoID)", at: 1)
        }
        if keys.count > maxRejections {
            keys = Array(keys.prefix(maxRejections))
        }
        defaults.set(keys, forKey: storageKey)
    }

    func clearRejections(for playlistID: String) {
        defaults.removeObject(forKey: key(for: playlistID))
    }

    func allRejections(for playlistID: String) -> [String] {
        defaults.stringArray(forKey: key(for: playlistID)) ?? []
    }

    func replaceRejections(_ keys: [String], for playlistID: String) {
        let trimmed = Array(keys.prefix(maxRejections))
        if trimmed.isEmpty {
            defaults.removeObject(forKey: key(for: playlistID))
        } else {
            defaults.set(trimmed, forKey: key(for: playlistID))
        }
    }

    /// Removes leaked per-playlist rejection keys for deleted playlists without touching user recommendation feedback.
    func pruneOrphanedRejections(keeping validPlaylistKeys: Set<String>) {
        let validStorageKeys = Set(validPlaylistKeys.map { key(for: $0) })
        for storageKey in defaults.dictionaryRepresentation().keys
            where storageKey.hasPrefix(Self.keyPrefix) && !validStorageKeys.contains(storageKey)
        {
            defaults.removeObject(forKey: storageKey)
        }
    }
}

@MainActor
final class PlaylistRecommendationCache {
    struct Entry {
        let result: PlaylistRecommendationResult
        let trackSignature: [String]
    }

    private var storage: [String: Entry] = [:]

    func get(playlistID: String, trackSignature: [String]) -> PlaylistRecommendationResult? {
        guard let entry = storage[playlistID] else { return nil }
        guard entry.trackSignature == trackSignature else {
            storage.removeValue(forKey: playlistID)
            return nil
        }
        return entry.result
    }

    func set(playlistID: String, trackSignature: [String], result: PlaylistRecommendationResult) {
        storage[playlistID] = Entry(
            result: result,
            trackSignature: trackSignature
        )
    }

    func updateResult(for playlistID: String, result: PlaylistRecommendationResult) {
        if let existing = storage[playlistID] {
            storage[playlistID] = Entry(
                result: result,
                trackSignature: existing.trackSignature
            )
        }
    }

    func remove(playlistID: String) {
        storage.removeValue(forKey: playlistID)
    }

    func clear() {
        storage.removeAll()
    }
}

@MainActor
final class PlaylistRecommendationService {
    static let shared = PlaylistRecommendationService()

    typealias SimilarTracksOperation = (
        _ artist: String,
        _ title: String,
        _ limit: Int,
        _ isFallback: Bool
    ) async throws -> [LastFMSimilarTrack]

    typealias SafeResolverOperation = (
        _ candidate: LastFMSimilarTrack
    ) async throws -> ResolvedRecommendation?

    typealias OfficialResolverOperation = (
        _ candidate: LastFMSimilarTrack
    ) async throws -> ResolvedRecommendation?

    private let similarTracksOperation: SimilarTracksOperation
    private let safeResolverOperation: SafeResolverOperation
    private let officialResolverOperation: OfficialResolverOperation
    private let feedbackStore: RecommendationFeedbackStore
    private let personalizationStore: RecommendationPersonalizationStore
    let rejectionStore: PlaylistRejectionStore
    let cache: PlaylistRecommendationCache
    private var automaticGenerationTasks: [String: Task<PlaylistRecommendationResult, Error>] = [:]
    private var refreshTasks: [String: Task<PlaylistRecommendationResult, Error>] = [:]
    private var generationTokens: [String: UUID] = [:]
    /// The vibes found by the latest ranking: the anchor artists in each and its share of the playlist.
    private(set) var lastVibes: [(anchors: [String], share: Double)] = []

    convenience init() {
        self.init(
            feedbackStore: .shared,
            personalizationStore: .shared,
            rejectionStore: .shared,
            cache: PlaylistRecommendationCache()
        )
    }

    convenience init(
        similarTracks: @escaping SimilarTracksOperation,
        safeResolve: @escaping SafeResolverOperation,
        officialResolve: @escaping OfficialResolverOperation = { _ in nil }
    ) {
        self.init(
            similarTracks: similarTracks,
            safeResolve: safeResolve,
            officialResolve: officialResolve,
            feedbackStore: .shared,
            personalizationStore: .shared,
            rejectionStore: PlaylistRejectionStore(defaults: UserDefaults(suiteName: UUID().uuidString)!),
            cache: PlaylistRecommendationCache()
        )
    }

    convenience init(
        feedbackStore: RecommendationFeedbackStore,
        personalizationStore: RecommendationPersonalizationStore
    ) {
        self.init(
            feedbackStore: feedbackStore,
            personalizationStore: personalizationStore,
            rejectionStore: .shared,
            cache: PlaylistRecommendationCache()
        )
    }

    convenience init(
        feedbackStore: RecommendationFeedbackStore,
        personalizationStore: RecommendationPersonalizationStore,
        rejectionStore: PlaylistRejectionStore
    ) {
        self.init(
            feedbackStore: feedbackStore,
            personalizationStore: personalizationStore,
            rejectionStore: rejectionStore,
            cache: PlaylistRecommendationCache()
        )
    }

    init(
        feedbackStore: RecommendationFeedbackStore,
        personalizationStore: RecommendationPersonalizationStore,
        rejectionStore: PlaylistRejectionStore,
        cache: PlaylistRecommendationCache
    ) {
        let engine = RecommendationEngine(hybrid: .playlist, acoustic: nil, graph: nil)
        let recService = RecommendationService(
            feedbackStore: feedbackStore,
            personalizationStore: personalizationStore
        )
        self.similarTracksOperation = { artist, title, limit, _ in
            try await engine.candidates(artist: artist, title: title, limit: limit)
        }
        self.safeResolverOperation = { candidate in
            try await recService.resolveOnYouTube(candidate, attempt: .primaryOnly())
        }
        self.officialResolverOperation = { candidate in
            let context = RecommendationResolutionContext(
                sessionID: UUID(),
                epochID: UUID(),
                upcomingCount: 0
            )
            return try await recService.resolveOnYouTube(candidate, attempt: .officialFallback(context))
        }
        self.feedbackStore = feedbackStore
        self.personalizationStore = personalizationStore
        self.rejectionStore = rejectionStore
        self.cache = cache
    }

    init(
        similarTracks: @escaping SimilarTracksOperation,
        safeResolve: @escaping SafeResolverOperation,
        officialResolve: @escaping OfficialResolverOperation,
        feedbackStore: RecommendationFeedbackStore,
        personalizationStore: RecommendationPersonalizationStore,
        rejectionStore: PlaylistRejectionStore,
        cache: PlaylistRecommendationCache
    ) {
        self.similarTracksOperation = similarTracks
        self.safeResolverOperation = safeResolve
        self.officialResolverOperation = officialResolve
        self.feedbackStore = feedbackStore
        self.personalizationStore = personalizationStore
        self.rejectionStore = rejectionStore
        self.cache = cache
    }

    enum PoolError: LocalizedError {
        case playlistUnavailable
        case noNewRecommendations

        var errorDescription: String? {
            switch self {
            case .playlistUnavailable: "This playlist is no longer available."
            case .noNewRecommendations: "Nothing new to suggest just now. Your playlist is unchanged."
            }
        }
    }

    private func playlistKey(_ playlist: Playlist) -> String {
        String(describing: playlist.persistentModelID)
    }

    private func visibleOnly(_ result: PlaylistRecommendationResult) -> PlaylistRecommendationResult {
        PlaylistRecommendationResult(
            visibleRecommendations: result.visibleRecommendations,
            spareResolved: [],
            deferredCandidates: []
        )
    }

    private func persistPool(_ result: PlaylistRecommendationResult, for playlist: Playlist) throws {
        guard let context = playlist.modelContext else { throw PoolError.playlistUnavailable }
        let saved = visibleOnly(result).visibleRecommendations.map(SavedPlaylistRecommendation.init)
        let data = try JSONEncoder().encode(saved)
        let previous = playlist.recommendationPoolData
        playlist.recommendationPoolData = data
        do {
            try context.save()
            cache.remove(playlistID: playlistKey(playlist))
        } catch {
            playlist.recommendationPoolData = previous
            throw error
        }
    }

    private func generateCurrentPoolCandidates(
        for playlist: Playlist,
        key: String,
        token: UUID,
        rotation: Int = 0,
        excluding: [ResolvedRecommendation] = []
    ) async throws -> PlaylistRecommendationResult {
        // The existing generator rejects a changed track signature. A single
        // retry accommodates an edit made mid-request without accepting stale
        // candidates or creating a continuing network loop.
        for attempt in 0..<2 {
            do {
                return try await recommendations(
                    for: playlist.tracksInPlaybackOrder,
                    playlistID: key,
                    rotation: rotation,
                    forceRefresh: true,
                    excluding: excluding,
                    currentTracks: { playlist.tracksInPlaybackOrder },
                    isCurrent: { self.generationTokens[key] == token && playlist.modelContext != nil }
                )
            } catch is CancellationError {
                guard attempt == 0, !Task.isCancelled, generationTokens[key] == token else {
                    throw CancellationError()
                }
            }
        }
        throw CancellationError()
    }

    /// A saved pool is authoritative. Validation removes invalid cards in place;
    /// surviving cards are never topped up from spares or network work.
    func savedPool(for playlist: Playlist) -> PlaylistRecommendationResult {
        guard let data = playlist.recommendationPoolData else {
            return visibleOnly(PlaylistRecommendationResult(
                visibleRecommendations: [], spareResolved: [], deferredCandidates: []
            ))
        }
        let saved = (try? JSONDecoder().decode([SavedPlaylistRecommendation].self, from: data)) ?? []
        let restored = saved.compactMap(\.recommendation)
        let valid = visibleOnly(revalidate(
            PlaylistRecommendationResult(
                visibleRecommendations: restored, spareResolved: [], deferredCandidates: []
            ),
            for: playlist.tracksInPlaybackOrder,
            playlistID: playlistKey(playlist)
        ))
        if valid.visibleRecommendations.count != saved.count {
            try? persistPool(valid, for: playlist)
        }
#if DEBUG
        print("[PlaylistRecommendations] load saved count=\(valid.visibleRecommendations.count)")
#endif
        return valid
    }

    /// Callers share one independent task, so closing and reopening a playlist
    /// cannot start another Last.fm pass while the first pass is running.
    func generateIfPoolEmpty(for playlist: Playlist) async throws -> PlaylistRecommendationResult {
        let existing = savedPool(for: playlist)
        guard existing.visibleRecommendations.isEmpty else {
#if DEBUG
            print("[PlaylistRecommendations] skip generation reason=savedPoolExists")
#endif
            return existing
        }
        let key = playlistKey(playlist)
        if let refreshTask = refreshTasks[key] { return try await refreshTask.value }
        if let task = automaticGenerationTasks[key] { return try await task.value }

        let token = UUID()
        generationTokens[key] = token
#if DEBUG
        print("[PlaylistRecommendations] pool empty -> generating playlistID=\(key)")
#endif
        let task = Task { @MainActor [self, playlist] () throws -> PlaylistRecommendationResult in
            defer {
                if generationTokens[key] == token { automaticGenerationTasks[key] = nil }
            }
            let generated = try await generateCurrentPoolCandidates(
                for: playlist, key: key, token: token
            )
            try Task.checkCancellation()
            guard generationTokens[key] == token else { throw CancellationError() }
            let alreadySaved = savedPool(for: playlist)
            if !alreadySaved.visibleRecommendations.isEmpty { return alreadySaved }
            let valid = visibleOnly(revalidate(
                generated, for: playlist.tracksInPlaybackOrder, playlistID: key
            ))
            try persistPool(valid, for: playlist)
            return valid
        }
        automaticGenerationTasks[key] = task
        return try await task.value
    }

    /// Refresh exclusions live only for this request. The old SwiftData pool is
    /// untouched until a nonempty replacement has passed validation and saves.
    /// With `keepsShown` the new songs join the old ones instead: that is "Find More".
    func refreshPool(
        for playlist: Playlist,
        rotation: Int = 0,
        keepsShown: Bool = false
    ) async throws -> PlaylistRecommendationResult {
        let oldPool = savedPool(for: playlist)
        let key = playlistKey(playlist)
        cancelPendingGeneration(for: playlist)
        let token = generationTokens[key]!
#if DEBUG
        print("[PlaylistRecommendations] refresh requested playlistID=\(key) visible=\(oldPool.visibleRecommendations.count)")
#endif
        let task = Task { @MainActor [self, playlist] () throws -> PlaylistRecommendationResult in
            defer {
                if generationTokens[key] == token { refreshTasks[key] = nil }
            }
            let generated = try await generateCurrentPoolCandidates(
                for: playlist,
                key: key,
                token: token,
                rotation: rotation,
                excluding: oldPool.visibleRecommendations
            )
            try Task.checkCancellation()
            guard generationTokens[key] == token else { throw CancellationError() }
            var valid = visibleOnly(revalidate(
                generated, for: playlist.tracksInPlaybackOrder, playlistID: key
            ))
            if keepsShown, valid.visibleRecommendations.isEmpty {
                // Asked for by hand, so a few of the costly official searches are justified, but not one per candidate.
                var rest = generated
                rest.deferredCandidates = Array(generated.deferredCandidates.prefix(5))
                valid = visibleOnly(try await findMore(
                    for: playlist.tracksInPlaybackOrder, playlistID: key, currentResult: rest,
                    currentTracks: { playlist.tracksInPlaybackOrder },
                    isCurrent: { self.generationTokens[key] == token && playlist.modelContext != nil }
                ))
            }
            guard !valid.visibleRecommendations.isEmpty else {
                cache.remove(playlistID: key)
                throw PoolError.noNewRecommendations
            }
            if keepsShown {
                valid.visibleRecommendations = oldPool.visibleRecommendations + valid.visibleRecommendations
                return try saveExplicitExpansion(valid, for: playlist, expectedCurrent: oldPool)
            }
            try persistPool(valid, for: playlist)
            return valid
        }
        refreshTasks[key] = task
        return try await task.value
    }

    func cancelPendingGeneration(for playlist: Playlist) {
        let key = playlistKey(playlist)
        generationTokens[key] = UUID()
        automaticGenerationTasks.removeValue(forKey: key)?.cancel()
        refreshTasks.removeValue(forKey: key)?.cancel()
    }

    func removeSavedRecommendation(
        _ item: ResolvedRecommendation,
        from playlist: Playlist,
        reason: String,
        reject: Bool = false
    ) throws -> PlaylistRecommendationResult {
        cancelPendingGeneration(for: playlist)
        let key = playlistKey(playlist)
        if reject {
            rejectionStore.reject(
                item.songIdentity,
                videoID: item.youtubeResult.youtubeVideoID,
                for: key
            )
        }
        let videoID = item.youtubeResult.youtubeVideoID
        let current = savedPool(for: playlist)
        let remaining = visibleOnly(PlaylistRecommendationResult(
            visibleRecommendations: current.visibleRecommendations.filter {
                $0.youtubeResult.youtubeVideoID != videoID
            },
            spareResolved: [], deferredCandidates: []
        ))
        try persistPool(remaining, for: playlist)
#if DEBUG
        print("[PlaylistRecommendations] removed recommendation reason=\(reason) remaining=\(remaining.visibleRecommendations.count)")
#endif
        return remaining
    }

    func saveExplicitExpansion(
        _ result: PlaylistRecommendationResult,
        for playlist: Playlist,
        expectedCurrent: PlaylistRecommendationResult
    ) throws -> PlaylistRecommendationResult {
        let persistedIDs = savedPool(for: playlist).visibleRecommendations.map(\.youtubeResult.youtubeVideoID)
        let expectedIDs = expectedCurrent.visibleRecommendations.map(\.youtubeResult.youtubeVideoID)
        guard persistedIDs == expectedIDs else { throw CancellationError() }
        let valid = visibleOnly(revalidate(
            result, for: playlist.tracksInPlaybackOrder, playlistID: playlistKey(playlist)
        ))
        try persistPool(valid, for: playlist)
        return valid
    }

    func recommendations(
        for tracks: [Track],
        playlistID: String? = nil,
        rotation: Int = 0,
        forceRefresh: Bool = false,
        excluding visibleBeforeRefresh: [ResolvedRecommendation] = [],
        currentTracks: (() -> [Track])? = nil,
        isCurrent: () -> Bool = { true }
    ) async throws -> PlaylistRecommendationResult {
        let signature = trackSignature(for: tracks)

        if !forceRefresh, visibleBeforeRefresh.isEmpty, let playlistID {
            if let cached = cache.get(playlistID: playlistID, trackSignature: signature) {
                try validateRequest(signature: signature, currentTracks: currentTracks?() ?? tracks, isCurrent: isCurrent)
                let valid = revalidate(cached, for: currentTracks?() ?? tracks, playlistID: playlistID)
                if !cached.visibleRecommendations.isEmpty
                    && valid.visibleRecommendations.isEmpty
                    && valid.deferredCandidates.isEmpty {
                    cache.remove(playlistID: playlistID)
                } else {
                    cache.updateResult(for: playlistID, result: valid)
#if DEBUG
                    print("[PlaylistRecommendations] cache hit playlistID=\(playlistID)")
                    print("[PlaylistRecommendations] visible result count=\(valid.visibleRecommendations.count)")
#endif
                    return valid
                }
            }
        }

        let profile = PlaylistVibeProfile.build(from: tracks, rotation: rotation)
        guard !profile.representativeAnchors.isEmpty else {
            return PlaylistRecommendationResult(
                visibleRecommendations: [],
                spareResolved: [],
                deferredCandidates: []
            )
        }

        let candidates = try await fetchAndRankCandidates(profile: profile, playlistID: playlistID)
        guard !candidates.isEmpty else {
            return PlaylistRecommendationResult(
                visibleRecommendations: [],
                spareResolved: [],
                deferredCandidates: []
            )
        }

        let excludedVideoIDs = Set(visibleBeforeRefresh.map {
            $0.youtubeResult.youtubeVideoID.trimmingCharacters(in: .whitespacesAndNewlines)
        })
        let excludedIdentities = Set(visibleBeforeRefresh.map(\.songIdentity))
        let diverseCandidates = applyArtistDiversity(to: candidates.filter {
            !excludedIdentities.contains($0.identity)
        })
        let (resolved, deferred) = try await resolveCandidatesSafely(
            diverseCandidates,
            existingVideoIDs: profile.existingVideoIDs.union(excludedVideoIDs),
            existingIdentities: profile.existingIdentities.union(excludedIdentities),
            playlistID: playlistID
        )

        let visible = Array(resolved.prefix(5))
        let spare = Array(resolved.dropFirst(5))
        let result = PlaylistRecommendationResult(
            visibleRecommendations: visible,
            spareResolved: spare,
            deferredCandidates: deferred
        )
        try validateRequest(signature: signature, currentTracks: currentTracks?() ?? tracks, isCurrent: isCurrent)
        let valid = revalidate(result, for: currentTracks?() ?? tracks, playlistID: playlistID)

#if DEBUG
        print("[PlaylistRecommendations] visible result count=\(result.visibleRecommendations.count)")
#endif

        if let playlistID {
            cache.set(playlistID: playlistID, trackSignature: signature, result: valid)
        }

        return valid
    }

    func findMore(
        for tracks: [Track],
        playlistID: String?,
        currentResult: PlaylistRecommendationResult,
        currentTracks: (() -> [Track])? = nil,
        isCurrent: () -> Bool = { true }
    ) async throws -> PlaylistRecommendationResult {
        let signature = trackSignature(for: tracks)
        try validateRequest(signature: signature, currentTracks: currentTracks?() ?? tracks, isCurrent: isCurrent)
        let startingResult = revalidate(currentResult, for: tracks, playlistID: playlistID)
        let neededCount = max(0, 5 - startingResult.visibleRecommendations.count)
        guard neededCount > 0, !startingResult.deferredCandidates.isEmpty else {
            return startingResult
        }

#if DEBUG
        print("[PlaylistRecommendations] officialSearch requestedByUser=true needed=\(neededCount)")
#endif

        var visible = startingResult.visibleRecommendations
        var remainingDeferred = startingResult.deferredCandidates
        let profile = PlaylistVibeProfile.build(from: tracks)
        var seenVideoIDs = profile.existingVideoIDs.union(
            visible.map { $0.youtubeResult.youtubeVideoID.trimmingCharacters(in: .whitespacesAndNewlines) }
        )
        var seenIdentities = profile.existingIdentities.union(visible.map(\.songIdentity))

        while !remainingDeferred.isEmpty && visible.count < 5 {
            try validateRequest(signature: signature, currentTracks: currentTracks?() ?? tracks, isCurrent: isCurrent)
            let candidate = remainingDeferred.removeFirst()

            if !allows(candidate, profile: profile, playlistID: playlistID)
                || seenIdentities.contains(candidate.identity) {
                continue
            }

#if DEBUG
            print("[PlaylistRecommendations] official fallback used target=\(candidate.identity.artist) - \(candidate.identity.title)")
#endif
            guard let recommendation = try await officialResolverOperation(candidate.track) else {
                continue
            }
            try validateRequest(signature: signature, currentTracks: currentTracks?() ?? tracks, isCurrent: isCurrent)

            let videoID = recommendation.youtubeResult.youtubeVideoID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !videoID.isEmpty,
                  !seenVideoIDs.contains(videoID),
                  !seenIdentities.contains(recommendation.songIdentity),
                  allows(recommendation, profile: profile, playlistID: playlistID) else {
                continue
            }
            seenVideoIDs.insert(videoID)
            seenIdentities.insert(recommendation.songIdentity)
            visible.append(recommendation)
        }

        let updated = PlaylistRecommendationResult(
            visibleRecommendations: visible,
            spareResolved: startingResult.spareResolved,
            deferredCandidates: remainingDeferred
        )
        try validateRequest(signature: signature, currentTracks: currentTracks?() ?? tracks, isCurrent: isCurrent)
        let valid = revalidate(updated, for: currentTracks?() ?? tracks, playlistID: playlistID)

#if DEBUG
        print("[PlaylistRecommendations] visible result count=\(updated.visibleRecommendations.count)")
#endif

        if let playlistID {
            cache.set(playlistID: playlistID, trackSignature: signature, result: valid)
        }

        return valid
    }

    func rejectRecommendation(
        _ item: ResolvedRecommendation,
        from currentResult: PlaylistRecommendationResult,
        playlistID: String,
        currentTracks: [Track]? = nil
    ) -> PlaylistRecommendationResult {
        rejectionStore.reject(
            item.songIdentity,
            videoID: item.youtubeResult.youtubeVideoID,
            for: playlistID
        )

        let videoID = item.youtubeResult.youtubeVideoID.trimmingCharacters(in: .whitespacesAndNewlines)
        let updated = revalidate(PlaylistRecommendationResult(
            visibleRecommendations: currentResult.visibleRecommendations.filter {
                $0.youtubeResult.youtubeVideoID.trimmingCharacters(in: .whitespacesAndNewlines) != videoID
            },
            spareResolved: currentResult.spareResolved,
            deferredCandidates: currentResult.deferredCandidates
        ), for: currentTracks ?? [], playlistID: playlistID)

        if let currentTracks {
            cache.set(playlistID: playlistID, trackSignature: trackSignature(for: currentTracks), result: updated)
        } else {
            cache.updateResult(for: playlistID, result: updated)
        }
        return updated
    }

    func consumeVisibleRecommendation(
        _ item: ResolvedRecommendation,
        from currentResult: PlaylistRecommendationResult,
        playlistID: String?,
        currentTracks: [Track]? = nil
    ) -> PlaylistRecommendationResult {
        let videoID = item.youtubeResult.youtubeVideoID.trimmingCharacters(in: .whitespacesAndNewlines)
        let updated = revalidate(PlaylistRecommendationResult(
            visibleRecommendations: currentResult.visibleRecommendations.filter {
                $0.youtubeResult.youtubeVideoID.trimmingCharacters(in: .whitespacesAndNewlines) != videoID
            },
            spareResolved: currentResult.spareResolved,
            deferredCandidates: currentResult.deferredCandidates
        ), for: currentTracks ?? [], playlistID: playlistID)

        if let playlistID {
            if let currentTracks {
                cache.set(playlistID: playlistID, trackSignature: trackSignature(for: currentTracks), result: updated)
            } else {
                cache.updateResult(for: playlistID, result: updated)
            }
        }
        return updated
    }

    func trackSignature(for tracks: [Track]) -> [String] {
        tracks.map { track in
            let id = track.youtubeVideoID.trimmingCharacters(in: .whitespacesAndNewlines)
            let identity = RecommendationSeed(persistedTrack: track).songIdentity.cacheKey
            return "\(id)\u{1F}\(track.persistentModelID)\u{1F}\(identity)"
        }
    }

    private func validateRequest(
        signature: [String], currentTracks: [Track], isCurrent: () -> Bool
    ) throws {
        try Task.checkCancellation()
        guard isCurrent(), trackSignature(for: currentTracks) == signature else {
            throw CancellationError()
        }
    }

    private func allows(
        _ item: ResolvedRecommendation,
        profile: PlaylistVibeProfile,
        playlistID: String?
    ) -> Bool {
        let videoID = item.youtubeResult.youtubeVideoID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !videoID.isEmpty,
              !profile.existingVideoIDs.contains(videoID),
              !profile.existingIdentities.contains(item.songIdentity),
              !isAlternateVersion(item.title, identity: item.songIdentity, existing: profile.existingIdentities),
              feedbackStore.snapshot.allowsAutomaticRecommendation(item.songIdentity)
        else { return false }
        if let playlistID,
           rejectionStore.isRejected(item.songIdentity, videoID: videoID, for: playlistID) {
            return false
        }
        return true
    }

    private func allows(
        _ candidate: ScoredPlaylistCandidate,
        profile: PlaylistVibeProfile,
        playlistID: String?
    ) -> Bool {
        guard !profile.existingIdentities.contains(candidate.identity),
              !isAlternateVersion(candidate.identity.title, identity: candidate.identity, existing: profile.existingIdentities),
              feedbackStore.snapshot.allowsAutomaticRecommendation(candidate.identity)
        else { return false }
        if let playlistID, rejectionStore.isRejected(candidate.identity, for: playlistID) {
            return false
        }
        return true
    }

    /// Keep the existing order while applying current membership, feedback and dedupe rules.
    func revalidate(
        _ result: PlaylistRecommendationResult,
        for tracks: [Track],
        playlistID: String?
    ) -> PlaylistRecommendationResult {
        let profile = PlaylistVibeProfile.build(from: tracks)
        var seenVideoIDs = profile.existingVideoIDs
        var seenIdentities = profile.existingIdentities
        var visible: [ResolvedRecommendation] = []
        var spare: [ResolvedRecommendation] = []
        // Five, or as many as "Find More" has already brought.
        let limit = max(5, result.visibleRecommendations.count)

        for item in result.visibleRecommendations + result.spareResolved {
            let videoID = item.youtubeResult.youtubeVideoID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard allows(item, profile: profile, playlistID: playlistID),
                  !seenVideoIDs.contains(videoID),
                  !seenIdentities.contains(item.songIdentity) else { continue }
            seenVideoIDs.insert(videoID)
            seenIdentities.insert(item.songIdentity)
            if visible.count < limit { visible.append(item) }
            else { spare.append(item) }
        }

        var deferred: [ScoredPlaylistCandidate] = []
        for candidate in result.deferredCandidates {
            guard allows(candidate, profile: profile, playlistID: playlistID),
                  seenIdentities.insert(candidate.identity).inserted else { continue }
            deferred.append(candidate)
        }
        return PlaylistRecommendationResult(
            visibleRecommendations: visible, spareResolved: spare, deferredCandidates: deferred
        )
    }

    func fetchAndRankCandidates(
        profile: PlaylistVibeProfile,
        playlistID: String? = nil
    ) async throws -> [ScoredPlaylistCandidate] {
        let anchors = profile.representativeAnchors
        guard !anchors.isEmpty else { return [] }

        // Every anchor's neighbourhood comes from the shared engine at once: the engine caches
        // per song and its providers rate-limit themselves, so asking together is the fastest
        // way and never exceeds their limits.
        try Task.checkCancellation()
        let tasks = anchors.map { anchor in
            Task { try await self.similarTracksOperation(anchor.cleanedArtist, anchor.cleanedTitle, 30, false) }
        }
        var neighbourhoods: [[LastFMSimilarTrack]] = []
        await withTaskCancellationHandler {
            for task in tasks { neighbourhoods.append((try? await task.value) ?? []) }
        } onCancel: {
            tasks.forEach { $0.cancel() }
        }
        try Task.checkCancellation()

        var candidateTracks: [SongIdentity: LastFMSimilarTrack] = [:]
        var candidateMaxMatch: [SongIdentity: Double] = [:]
        var candidateSupport: [SongIdentity: [Int: Double]] = [:]  // anchor index -> best match
        var anchorVectors = [[String: Double]](repeating: [:], count: anchors.count)

        for (anchorIndex, similar) in neighbourhoods.enumerated() {
            for track in similar {
                let artist = SongNormalization.humanReadable(track.artist)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let title = SongNormalization.humanReadable(track.title)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !artist.isEmpty, !title.isEmpty else {
                    continue
                }

                // What this anchor's neighbourhood looks like, for telling vibes apart. It uses the
                // neighbours the playlist already has too: they are the clearest evidence of a vibe.
                anchorVectors[anchorIndex]["a:" + SongNormalization.text(artist), default: 0] += track.match
                for key in track.features?.keys ?? [] { anchorVectors[anchorIndex][key, default: 0] += track.match * 0.5 }

                let identity = SongIdentity(artist: artist, title: title)

                // Filter songs already in playlist
                guard !profile.existingIdentities.contains(identity) else {
                    continue
                }

                // Filter alternate versions of songs in playlist
                guard !isAlternateVersion(title, identity: identity, existing: profile.existingIdentities) else {
                    continue
                }

                // Filter playlist-specific rejections if playlistID provided
                if let playlistID, rejectionStore.isRejected(identity, for: playlistID) {
                    continue
                }

                // Hard filter on blocked artists
                guard feedbackStore.snapshot.allowsAutomaticRecommendation(identity) else {
                    continue
                }

                candidateSupport[identity, default: [:]][anchorIndex] = max(
                    candidateSupport[identity]?[anchorIndex] ?? 0, track.match
                )
                candidateMaxMatch[identity] = max(candidateMaxMatch[identity, default: 0], track.match)
                if candidateTracks[identity] == nil {
                    candidateTracks[identity] = track
                }
            }
        }

        guard !candidateTracks.isEmpty else { return [] }

        let weights = anchors.map { profile.anchorWeights[$0.songIdentity] ?? 1 }
        let clusterOfAnchor = PlaylistVibeClustering.clusters(of: anchorVectors, weights: weights)
        let clusterCount = (clusterOfAnchor.max() ?? -1) + 1
        var share = [Double](repeating: 0, count: max(clusterCount, 1))
        for (index, cluster) in clusterOfAnchor.enumerated() where cluster >= 0 { share[cluster] += weights[index] }
        let shareTotal = share.reduce(0, +)
        share = shareTotal > 0 ? share.map { $0 / shareTotal } : [1]

        var scoredList: [ScoredPlaylistCandidate] = []
        var items: [PlaylistVibeClustering.Item] = []
        let feedback = feedbackStore.snapshot
        let personalization = personalizationStore.profile

        // A stable order before calibration, so equal scores always resolve the same way.
        let identities = candidateTracks.keys.sorted {
            ($0.artist, $0.title) < ($1.artist, $1.title)
        }
        for identity in identities {
            guard let track = candidateTracks[identity] else { continue }
            let baseMatch = candidateMaxMatch[identity] ?? track.match
            let support = candidateSupport[identity] ?? [:]
            // Bonus for candidates supported by multiple playlist anchors
            let multiAnchorBonus = Double(max(0, support.count - 1)) * 0.25

            let adjustment = RecommendationAdjustment(
                identity: identity,
                feedback: feedback,
                personalization: personalization
            )
            let score = baseMatch + multiAnchorBonus + adjustment.combined

            var affinity = [Double](repeating: 0, count: share.count)
            for (anchorIndex, match) in support where clusterOfAnchor[anchorIndex] >= 0 {
                affinity[clusterOfAnchor[anchorIndex]] += match
            }
            let affinityTotal = affinity.reduce(0, +)
            affinity = affinityTotal > 0 ? affinity.map { $0 / affinityTotal } : share

            scoredList.append(ScoredPlaylistCandidate(track: track, identity: identity, score: score))
            items.append(.init(score: score, affinity: affinity, artistKey: RecommendationEngine.leadArtistKey(identity.artist)))
        }

        lastVibes = share.indices.map { cluster in
            (anchors: anchors.indices.filter { clusterOfAnchor[$0] == cluster }.map { anchors[$0].cleanedArtist }, share: share[cluster])
        }
        let order = PlaylistVibeClustering.order(items, share: share, playlistArtistCounts: profile.artistCounts)
        return order.map { scoredList[$0] }
    }

    func applyArtistDiversity(
        to candidates: [ScoredPlaylistCandidate],
        maxPerArtist: Int = 2
    ) -> [ScoredPlaylistCandidate] {
        var artistCounts: [String: Int] = [:]
        var primary: [ScoredPlaylistCandidate] = []
        var deferred: [ScoredPlaylistCandidate] = []

        for candidate in candidates {
            let normArtist = RecommendationEngine.leadArtistKey(candidate.identity.artist)
            let count = artistCounts[normArtist, default: 0]
            if count < maxPerArtist {
                artistCounts[normArtist] = count + 1
                primary.append(candidate)
            } else {
                deferred.append(candidate)
            }
        }

        return primary + deferred
    }

    func resolveCandidatesSafely(
        _ candidates: [ScoredPlaylistCandidate],
        existingVideoIDs: Set<String>,
        existingIdentities: Set<SongIdentity>,
        playlistID: String? = nil,
        targetCount: Int = 5,
        spareLimit: Int = 2,
        maxAttempts: Int = 15
    ) async throws -> (resolved: [ResolvedRecommendation], deferred: [ScoredPlaylistCandidate]) {
        var resolved: [ResolvedRecommendation] = []
        var deferred: [ScoredPlaylistCandidate] = []
        var seenVideoIDs = Set(existingVideoIDs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        var seenIdentities = existingIdentities
        var attempts = 0

        for (index, candidate) in candidates.enumerated() {
            try Task.checkCancellation()
            if resolved.count >= targetCount + spareLimit {
                deferred.append(contentsOf: candidates[index...])
                break
            }
            if attempts >= maxAttempts {
                deferred.append(contentsOf: candidates[index...])
                break
            }
            attempts += 1

            let outcome = try await safeResolverOperation(candidate.track)
            guard let recommendation = outcome else {
#if DEBUG
                print("[PlaylistRecommendations] candidate deferred because official search would be required target=\(candidate.identity.artist) - \(candidate.identity.title)")
#endif
                deferred.append(candidate)
                continue
            }

            let videoID = recommendation.youtubeResult.youtubeVideoID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !videoID.isEmpty,
                  seenVideoIDs.insert(videoID).inserted,
                  seenIdentities.insert(recommendation.songIdentity).inserted else {
                continue
            }

            if let playlistID, rejectionStore.isRejected(recommendation.songIdentity, videoID: videoID, for: playlistID) {
                continue
            }

#if DEBUG
            print("[PlaylistRecommendations] structured resolver success candidate=\(candidate.identity.artist) - \(candidate.identity.title)")
#endif
            resolved.append(recommendation)
        }

        return (resolved, deferred)
    }

    @discardableResult
    func addRecommendation(
        _ recommendation: ResolvedRecommendation,
        to playlist: Playlist,
        in modelContext: ModelContext,
        existingLibraryTracks: [Track]
    ) -> Track? {
        do {
            return try TrackPersistence.promoteOrReuse(
                recommendation: recommendation,
                in: modelContext,
                targetPlaylist: playlist,
                existingLibraryTracks: existingLibraryTracks
            )
        } catch {
            #if DEBUG
            print("[PlaylistRecommendations] addRecommendation failed: \(error)")
            #endif
            return nil
        }
    }

    private func isAlternateVersion(
        _ title: String,
        identity: SongIdentity,
        existing: Set<SongIdentity>
    ) -> Bool {
        if existing.contains(identity) {
            return true
        }
        let normalizedTitle = SongNormalization.text(title)
        guard SongNormalization.containsVersionMarker(normalizedTitle) else {
            return false
        }
        return existing.contains(identity)
    }
}
