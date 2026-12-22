import Foundation

// MARK: - Shared value types

nonisolated struct RecommendationChannelItem: Hashable, Codable, Sendable {
    let artist: String
    let title: String
    var recordingMBID: UUID? = nil
    var tags: [String] = []
    var country: String? = nil
    var beginYear: Int? = nil
}

// What the engine knows about a candidate beyond its name. It travels with the candidate
// through the Radio reservoir so skips and feedback can re-rank it without another request.
nonisolated struct RecommendationCandidateFeatures: Hashable, Codable, Sendable {
    var tags: [String] = []
    var country: String? = nil
    var beginYear: Int? = nil
    var channels: [String] = []
    var relevance: Double = 0
    /// Radio stations with several songs: which of them this candidate is close to. Absent for everything else.
    var supportedBy: [String]? = nil

    // Coarse labels shared by candidates, used for similarity and session steering.
    var keys: [String] {
        var result = tags.prefix(6).map { "tag:\($0)" }
        if let country { result.append("country:\(SongNormalization.text(country))") }
        if let beginYear { result.append("era:\(beginYear / 10 * 10)") }
        return result
    }
}

nonisolated struct RecommendationPoolEntry: Hashable, Codable, Sendable {
    let artist: String
    let title: String
    var recordingMBID: UUID? = nil
    var features: RecommendationCandidateFeatures
    // Normalising text is the costly part of ranking, so it happens once per candidate.
    let artistKey: String
    let songKey: String

    init(artist: String, title: String, recordingMBID: UUID? = nil, features: RecommendationCandidateFeatures) {
        self.artist = artist
        self.title = title
        self.recordingMBID = recordingMBID
        self.features = features
        (artistKey, songKey) = Self.cooldownKeys(artist: artist, title: title)
    }

    static func cooldownKeys(artist: String, title: String) -> (artist: String, song: String) {
        let artistKey = SongNormalization.text(artist)
        return (artistKey, artistKey + "\u{1F}" + SongNormalization.baseTitle(title))
    }
}

// MARK: - Session steering

// Short-term taste for the current Radio session. Every outcome nudges the labels
// (genre tags, country, decade) and artist of the song it concerns; the reservoir is then
// re-ranked with the result. Only clean outcomes reach it: callers never pass playback
// faults, interruptions or rapid navigation.
nonisolated struct RecommendationSessionSteering: Equatable, Sendable {
    enum Outcome: Sendable {
        case genuineEarlySkip, softSkip, meaningfulListen, strongListen, moreLikeThis, lessLikeThis

        // (reward, confidence)
        var evidence: (Double, Double) {
            switch self {
            case .genuineEarlySkip: (-0.75, 0.85)
            case .softSkip: (-0.25, 0.50)
            case .meaningfulListen: (0.40, 0.70)
            case .strongListen: (0.85, 0.90)
            case .moreLikeThis: (1.0, 1.0)
            case .lessLikeThis: (-1.0, 1.0)
            }
        }
    }

    private var labelWeights: [String: Double] = [:]
    private var artistWeights: [String: Double] = [:]
    private(set) var consecutiveGenuineSkips = 0
    private(set) var coherence = 0.5

    var isNeutral: Bool { labelWeights.isEmpty && artistWeights.isEmpty }

    // How long Radio keeps its current anchor. A session that keeps landing re-anchors
    // later; one that keeps missing re-anchors on what the listener just kept.
    var epochLength: Int {
        coherence < 0.3 ? 10 : coherence > 0.7 ? 36 : RecommendationRadioPolicy.epochLength
    }
    var needsMicroRefresh: Bool { consecutiveGenuineSkips >= 2 }

    mutating func acknowledgeRefresh() { consecutiveGenuineSkips = 0 }

    mutating func record(_ outcome: Outcome, features: RecommendationCandidateFeatures?, artistKey: String) {
        let (reward, confidence) = outcome.evidence
        let step = reward * confidence * 0.5
        for key in labelWeights.keys { labelWeights[key]! *= 0.93 }
        for key in artistWeights.keys { artistWeights[key]! *= 0.93 }
        for key in features?.keys ?? [] {
            labelWeights[key] = min(1.5, max(-1.5, (labelWeights[key] ?? 0) + step))
        }
        if !artistKey.isEmpty {
            artistWeights[artistKey] = min(1.5, max(-1.5, (artistWeights[artistKey] ?? 0) + step * 1.4))
        }
        switch outcome {
        case .genuineEarlySkip, .lessLikeThis: consecutiveGenuineSkips += 1
        case .meaningfulListen, .strongListen, .moreLikeThis: consecutiveGenuineSkips = 0
        case .softSkip: break
        }
        coherence = 0.8 * coherence + 0.2 * (reward > 0 ? 1 : 0)
    }

    // Added to a candidate's relevance. Bounded so one reaction can redirect Radio but
    // cannot push a relevant song out of reach for the rest of the session.
    func adjustment(for features: RecommendationCandidateFeatures?, artistKey: String) -> Double {
        guard !isNeutral else { return 0 }
        let keys = features?.keys ?? []
        let labels = keys.isEmpty ? 0 : keys.map { labelWeights[$0] ?? 0 }.reduce(0, +) / Double(keys.count)
        return min(0.45, max(-0.45, labels * 0.55 + (artistWeights[artistKey] ?? 0) * 0.30))
    }
}

/// Radio's acoustic signal. Its own weights keep it independent of the artist and taste signals.
nonisolated struct RecommendationAcousticProvider: Sendable {
    var mode: @Sendable () -> RecommendationAcousticMode = { .current }
    var allowsWork: @Sendable () -> Bool = {
        RecommendationResourcePolicy.current.allowsOptionalChannels
    }
    var service: AcousticFeatureService = .shared
    var weights = AcousticWeights.standard

    static let live = RecommendationAcousticProvider()
}

// MARK: - Selection

nonisolated enum RecommendationSelector {
    static let lambda = 0.72
    static let artistWindow = 6

    struct Context: Sendable {
        var seedArtistKeys: Set<String>
        var seedFeatures: RecommendationCandidateFeatures
        var steering: RecommendationSessionSteering = .init()
        var songFatigue: [String: Double] = [:]
        var artistFatigue: [String: Double] = [:]
        /// Radio stations tune these; everything else keeps the defaults.
        var lambda = RecommendationSelector.lambda
        var artistWindow = RecommendationSelector.artistWindow
        var repetitionScale = 1.0
        var semanticScale = 1.0
        var seedArtistPenalty = 0.12
        // Extension point for later signals (embedding similarity, acoustic similarity).
        // Each returns a small additive relevance; absent signals cost nothing.
        var extraSignals: [@Sendable (RecommendationPoolEntry) -> Double] = []
    }

    // Relevance before diversity: fused rank, semantic closeness to the seed, session taste,
    // minus how recently the song and artist were already played.
    static func relevance(_ entry: RecommendationPoolEntry, context: Context) -> Double {
        var value = entry.features.relevance + context.semanticScale * semanticBoost(entry.features, seed: context.seedFeatures)
        value += context.steering.adjustment(for: entry.features, artistKey: entry.artistKey)
        value -= 0.35 * context.repetitionScale * (context.songFatigue[entry.songKey] ?? 0)
        value -= 0.25 * context.repetitionScale * (context.artistFatigue[entry.artistKey] ?? 0)
        if context.seedArtistKeys.contains(entry.artistKey) { value -= context.seedArtistPenalty }
        for signal in context.extraSignals { value += signal(entry) }
        return value
    }

    // Closeness is a boost, never a penalty: candidates from Deezer carry no tags, and an
    // unknown label must not look worse than a known mismatch.
    static func semanticBoost(_ features: RecommendationCandidateFeatures, seed: RecommendationCandidateFeatures) -> Double {
        var boost = 0.0
        let seedTags = Set(seed.tags.prefix(8)), tags = Set(features.tags.prefix(8))
        if !seedTags.isEmpty, !tags.isEmpty {
            boost += 0.20 * Double(seedTags.intersection(tags).count) / Double(seedTags.union(tags).count)
        }
        if let country = features.country, let seedCountry = seed.country,
           SongNormalization.text(country) == SongNormalization.text(seedCountry) {
            boost += 0.08
        }
        if let year = features.beginYear, let seedYear = seed.beginYear, abs(year - seedYear) <= 12 {
            boost += 0.05
        }
        return boost
    }

    private struct Item {
        let entry: RecommendationPoolEntry
        let relevance: Double
        let labels: Set<String>
        var redundancy = 0.0
    }

    private static func similarity(_ lhs: Item, _ rhs: Item) -> Double {
        if lhs.entry.artistKey == rhs.entry.artistKey { return 1 }
        guard !lhs.labels.isEmpty, !rhs.labels.isEmpty else { return 0.1 }
        var shared = 0
        for label in lhs.labels where rhs.labels.contains(label) { shared += 1 }
        return 0.6 * Double(shared) / Double(lhs.labels.count + rhs.labels.count - shared)
    }

    // Maximal Marginal Relevance with two hard rules that are about listening, not quotas:
    // never the same artist back to back, and an artist at most once per six songs.
    // Rules relax only when nothing else is left. Redundancy is tracked incrementally so
    // the work is linear in the pool for each pick.
    static func select(_ pool: [RecommendationPoolEntry], context: Context, limit: Int) -> [RecommendationPoolEntry] {
        var remaining = pool.map {
            Item(entry: $0, relevance: relevance($0, context: context), labels: Set($0.features.keys))
        }.sorted { $0.relevance > $1.relevance }.prefix(150).map { $0 }
        var selected: [RecommendationPoolEntry] = []
        while selected.count < limit, !remaining.isEmpty {
            let recent = Set(selected.suffix(context.artistWindow - 1).map(\.artistKey))
            var best = -1
            var bestScore = -Double.infinity
            var bestRelaxed = -1
            var bestRelaxedScore = -Double.infinity
            for index in remaining.indices {
                let item = remaining[index]
                let value = context.lambda * item.relevance - (1 - context.lambda) * item.redundancy
                if value > bestRelaxedScore { bestRelaxed = index; bestRelaxedScore = value }
                if !recent.contains(item.entry.artistKey), value > bestScore { best = index; bestScore = value }
            }
            // Past ten songs a clean list beats a longer one: Radio asks again before it runs dry.
            guard best >= 0 || selected.count < 10 else { break }
            let pick = remaining.remove(at: best >= 0 ? best : bestRelaxed)
            selected.append(pick.entry)
            for index in remaining.indices {
                remaining[index].redundancy = max(remaining[index].redundancy, similarity(remaining[index], pick))
            }
        }
        return selected
    }

    // Candidates in Radio's existing currency, strongest first.
    static func tracks(from selected: [RecommendationPoolEntry]) -> [LastFMSimilarTrack] {
        selected.enumerated().map { index, entry in
            LastFMSimilarTrack(
                artist: entry.artist, title: entry.title,
                match: max(0.3, 0.95 - Double(index) * 0.008), url: nil,
                features: entry.features
            )
        }
    }
}

// MARK: - Engine

nonisolated struct RecommendationEngineServices: Sendable {
    typealias DeezerArtist = DeezerRecommendationClient.Artist

    var artistProfile: @Sendable (String) async throws -> MusicBrainzArtistProfile?
    var recordingSearch: @Sendable (String) async throws -> [ListenBrainzSimilarRecording]
    var recordingLookup: @Sendable (String, String) async throws -> MusicBrainzRecordingIdentity?
    var similarRecordings: @Sendable (UUID, String) async throws -> [ListenBrainzSimilarRecording]
    var artistRadio: @Sendable (UUID) async throws -> [ListenBrainzRadioRecording]
    var recordingMetadata: @Sendable ([UUID]) async throws -> [UUID: ListenBrainzRecordingMetadata]
    var deezerArtist: @Sendable ([String], String) async throws -> DeezerArtist?
    var deezerRadio: @Sendable (DeezerArtist, Set<String>) async throws -> [RecommendationChannelItem]
    var deezerRelated: @Sendable (DeezerArtist) async throws -> [RecommendationChannelItem]
    var fatigue: @Sendable (_ keys: [(artist: String, song: String)]) async -> [(song: Double, artist: Double)]
    var resourcePolicy: @Sendable () -> RecommendationResourcePolicy
    var deezerTop: @Sendable (DeezerArtist) async throws -> [RecommendationChannelItem] = { _ in [] }

    static func live() -> RecommendationEngineServices {
        let listenBrainz = ListenBrainzRecommendationService(session: RecommendationNetwork.speculativeSession)
        let musicBrainz = MusicBrainzRecommendationService(session: RecommendationNetwork.speculativeSession)
        let deezer = DeezerRecommendationClient()
        return RecommendationEngineServices(
            artistProfile: { try await musicBrainz.artistProfile(named: $0) },
            recordingSearch: { try await listenBrainz.searchRecordings($0) },
            recordingLookup: { try await musicBrainz.recording(artist: $0, title: $1) },
            similarRecordings: { try await listenBrainz.similarRecordings(to: $0, algorithm: $1) },
            artistRadio: { try await listenBrainz.artistRadio(artistMBID: $0) },
            recordingMetadata: { try await listenBrainz.recordingMetadata($0) },
            deezerArtist: { try await deezer.resolveArtist(names: $0, title: $1) },
            deezerRadio: { try await deezer.radio(for: $0, excluding: $1) },
            deezerRelated: { try await deezer.relatedTracks(for: $0) },
            fatigue: { await RecommendationCooldownStore.shared.fatigues($0) },
            resourcePolicy: { .current },
            deezerTop: { try await deezer.topTracks(for: $0) }
        )
    }
}

nonisolated struct RecommendationEngine: Sendable {
    static let rrfK = 25.0
    // Weights follow the measured usefulness of each channel for the seeds in the benchmark.
    static let weights: [String: Double] = [
        "lb_rec_180": 1.35, "lb_rec_7500": 1.15, "lb_rec_9000": 1.15, "lb_rec_mlhd": 1.15,
        "lb_radio_artist": 1.00, "lb_radio_collab": 0.85,
        "deezer_radio": 0.95, "deezer_radio_collab": 0.80, "deezer_related": 0.90
    ]

    struct ParsedArtistCredit: Equatable, Sendable {
        let original: String
        /// Unambiguous collaboration split (`w/`, `feat.`, `ft.`, `featuring`, ` x `, ` × `).
        /// Contains > 1 entries only when an explicit collaboration separator was present.
        let explicitArtists: [String]
        /// Conservative fallback split that also separates ambiguous joiners (`&`, `+`, `,`, `and`, `with`, `vs.`, `/`, `،`)
        /// when they do not resemble a single band/group name (e.g. "X & The Y", "Tyler, The Creator", "Mumford & Sons").
        /// Used only when full-name resolution finds no match, so legitimate bands resolve intact with zero extra requests.
        let fallbackArtists: [String]

        var isExplicitCollaboration: Bool { explicitArtists.count > 1 }
        var hasFallbackSplit: Bool { fallbackArtists.count > 1 }
    }

    private struct Channel {
        let name: String
        let items: [RecommendationChannelItem]
    }

    private struct Identity {
        var aliases: [String]
        var artistMBIDs: [UUID]
        var recordingMBIDs: [UUID]
        var features: RecommendationCandidateFeatures
    }

    let services: RecommendationEngineServices
    let cache: RecommendationChannelCache
    let budget: TimeInterval
    let hybrid: RecommendationHybridProvider
    /// Radio only: playlists and Search never use acoustic signals. Off by default.
    let acoustic: RecommendationAcousticProvider?
    /// Radio only, like the acoustic signal. Off by default.
    let graph: RecommendationGraphProvider?

    init(
        services: RecommendationEngineServices = .live(),
        cache: RecommendationChannelCache = .shared,
        budget: TimeInterval = 6,
        hybrid: RecommendationHybridProvider = .live,
        acoustic: RecommendationAcousticProvider? = .live,
        graph: RecommendationGraphProvider? = .live
    ) {
        self.services = services
        self.cache = cache
        self.budget = budget
        self.hybrid = hybrid
        self.acoustic = acoustic
        self.graph = graph
    }

    // Runs off the main actor and below playback in priority.
    @concurrent
    func candidates(
        artist: String,
        title: String,
        steering: RecommendationSessionSteering = .init(),
        limit: Int = RecommendationRadioPolicy.candidatePoolSize,
        tuning: RadioTuning? = nil
    ) async throws -> [LastFMSimilarTrack] {
        // A station's own tuning decides which intelligence sources run and how much each counts. Without one
        // (Search, playlists, plain Radio) the global settings and validated weights apply exactly as before.
        let profile = tuning.map(RadioRankingProfile.init)
        var hybrid = self.hybrid
        var graph = self.graph
        var acoustic = self.acoustic
        var steering = steering
        if let profile {
            hybrid.mode = { profile.useArtistModel ? .hybrid : .off }
            hybrid.weights = profile.hybrid
            graph?.mode = { profile.useGraph ? .on : .off }
            graph?.weights = profile.graph
            acoustic?.mode = { profile.useAcoustic ? .on : .off }
            acoustic?.weights = profile.acoustic
            if tuning?.adaptiveSteering == false { steering = .init() }
        }
        let seedKey = SongNormalization.text(artist) + "\u{1F}" + SongNormalization.baseTitle(title)
        let cacheKey = "pool2|" + seedKey
        var pool: [RecommendationPoolEntry]
        var seedFeatures = RecommendationCandidateFeatures()
        var seedArtistKeys: Set<String> = [SongNormalization.text(artist)]

        func cachedPool(allowStale: Bool) async -> CachedPool? {
            guard let data = await cache.value(for: cacheKey, allowStale: allowStale) else { return nil }
            return try? JSONDecoder().decode(CachedPool.self, from: data)
        }
        var cached = await cachedPool(allowStale: false)
        if cached == nil {
            var built: (pool: [RecommendationPoolEntry], seed: Identity)?
            do {
                built = try await buildPool(artist: artist, title: title)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Offline or throttled: an older pool is still better than silence.
                guard let stale = await cachedPool(allowStale: true) else { throw error }
                cached = stale
            }
            if let built, !built.pool.isEmpty {
                let fresh = CachedPool(
                    pool: built.pool, seedFeatures: built.seed.features,
                    seedArtistKeys: built.seed.aliases.map(SongNormalization.text)
                )
                // A pool cut short by the time budget is used now but not remembered.
                if built.pool.count >= 15, let data = try? JSONEncoder().encode(fresh) {
                    await cache.store(data, for: cacheKey)
                }
                cached = fresh
            } else if cached == nil {
                // Every channel came back empty, which is what a dead connection looks like.
                cached = await cachedPool(allowStale: true)
            }
        }
        if let cached {
            pool = cached.pool
            seedFeatures = cached.seedFeatures
            seedArtistKeys.formUnion(cached.seedArtistKeys)
        } else {
            pool = []
        }
        try Task.checkCancellation()

        // Song-level neighbours from the on-device graph join the live pool as one more calibrated channel.
        // Off by default; a seed the graph does not know, or no installed graph, leaves the pool as it was.
        if let graph, !pool.isEmpty {
            pool = await graph.merged(pool: pool, artist: artist, title: title, aliases: Array(seedArtistKeys))
        }
        try Task.checkCancellation()

        if let profile, profile.liveScale != 1 {
            for index in pool.indices { pool[index].features.relevance *= profile.liveScale }
        }
        var context = RecommendationSelector.Context(
            seedArtistKeys: seedArtistKeys, seedFeatures: seedFeatures, steering: steering
        )
        if let profile {
            context.lambda = profile.lambda
            context.artistWindow = profile.artistWindow
            context.repetitionScale = profile.repetitionAvoidance
            context.semanticScale = profile.semanticScale
            context.seedArtistPenalty = profile.seedArtistPenalty
        }
        // Off by default and a no-op without an installed model: the Phase 2 pool and ranking
        // are used exactly as they are. No network request is made on this path.
        if let hybrid = await RecommendationHybrid.adjustments(
            pool: pool, artist: artist, seedFeatures: seedFeatures,
            seedArtistKeys: seedArtistKeys, steering: steering, provider: hybrid
        ) {
            let adjustments = hybrid.adjustments
            context.extraSignals.append { adjustments[$0.artistKey] ?? 0 }
            // Discovery: above the midpoint, lesser-known artists (within this pool) gain; below it, the well known do.
            if let profile, abs(profile.novelty) > 0.001 {
                let popularity = hybrid.popularity, novelty = profile.novelty
                context.extraSignals.append { entry in popularity[entry.artistKey].map { novelty * (0.5 - $0) } ?? 0 }
            }
        }
        // Acoustic closeness from what is already cached; the lookups for what is not run later in the
        // background. Nothing here waits for the network, and with the setting off it is skipped entirely.
        if let acoustic, acoustic.mode() == .on, !pool.isEmpty {
            let seed = AcousticCandidate(key: seedKey, artist: artist, title: title)
            let shortlist = pool.prefix(60).map { AcousticCandidate(key: $0.songKey, artist: $0.artist, title: $0.title) }
            let scores = await acoustic.service.scores(seed: seed, candidates: shortlist, weights: acoustic.weights)
            if !scores.isEmpty { context.extraSignals.append { scores[$0.songKey] ?? 0 } }
            if acoustic.allowsWork() { acoustic.service.scheduleEnrichment(seed: seed, candidates: shortlist) }
        }
        try Task.checkCancellation()
        // One read of the cooldown store for the whole shortlist.
        let shortlist = Array(pool.prefix(120))
        let fatigues = await services.fatigue(shortlist.map { (artist: $0.artistKey, song: $0.songKey) })
        for (entry, fatigue) in zip(shortlist, fatigues) {
            if fatigue.song > 0.01 { context.songFatigue[entry.songKey] = fatigue.song }
            if fatigue.artist > 0.01 { context.artistFatigue[entry.artistKey] = fatigue.artist }
        }
        return RecommendationSelector.tracks(from: RecommendationSelector.select(pool, context: context, limit: limit))
    }

    struct CachedPool: Codable {
        let pool: [RecommendationPoolEntry]
        var seedFeatures: RecommendationCandidateFeatures
        var seedArtistKeys: [String]
    }

    // MARK: Pool construction

    private enum Part: Sendable {
        case listenBrainz([Channel], RecommendationCandidateFeatures?)
        case deezer([Channel])
        case timer
        case grace
    }

    // How long the slower source gets once the faster one has delivered.
    private static let graceSeconds = 0.8

    private func buildPool(artist: String, title: String) async throws -> (pool: [RecommendationPoolEntry], seed: Identity) {
        let parsed = Self.parseArtistCredit(artist)
        let initialAliases = parsed.isExplicitCollaboration ? ([artist] + parsed.explicitArtists) : [artist]
        // Identity resolution can be slow for seeds ListenBrainz cannot place (it falls back to
        // MusicBrainz at one request a second), and Deezer needs none of it, so both start now.
        let identityTask = Task(priority: .utility) { try await self.resolveIdentity(artist: artist, title: title, parsed: parsed) }
        var identity = Identity(aliases: initialAliases, artistMBIDs: [], recordingMBIDs: [], features: .init())
        var channels: [Channel] = []
        var arrived = 0

        await withTaskCancellationHandler {
            await withTaskGroup(of: Part.self) { group in
                group.addTask(priority: .utility) {
                    guard let resolved = try? await identityTask.value else { return .listenBrainz([], nil) }
                    let (found, seedFeatures) = await self.listenBrainz(resolved)
                    return .listenBrainz(found, seedFeatures)
                }
                group.addTask(priority: .utility) {
                    .deezer(await self.deezer(artist: artist, title: title, parsed: parsed, aliases: {
                        (try? await identityTask.value.aliases) ?? []
                    }))
                }
                group.addTask(priority: .utility) {
                    try? await Task.sleep(nanoseconds: UInt64(self.budget * 1_000_000_000))
                    return .timer
                }
                for await part in group {
                    switch part {
                    case .timer, .grace:
                        // Children waiting on identity resolution are not woken by cancelAll.
                        identityTask.cancel()
                        group.cancelAll()
                    case .listenBrainz(let found, let seedFeatures):
                        channels += found
                        if let seedFeatures { identity.features = Self.merged(identity.features, seedFeatures) }
                        arrived += 1
                    case .deezer(let found):
                        channels += found
                        arrived += 1
                    }
                    if arrived == 2 { group.cancelAll() }
                    else if arrived == 1, !channels.isEmpty {
                        group.addTask(priority: .utility) {
                            try? await Task.sleep(nanoseconds: UInt64(Self.graceSeconds * 1_000_000_000))
                            return .grace
                        }
                    }
                }
            }
        } onCancel: {
            identityTask.cancel()
        }
        try Task.checkCancellation()
        // Identity resolution that is still queued behind a rate limit when the budget ends is
        // abandoned, not waited for; one that already finished is unaffected.
        identityTask.cancel()
        if let resolved = try? await identityTask.value {
            identity = Identity(
                aliases: resolved.aliases, artistMBIDs: resolved.artistMBIDs,
                recordingMBIDs: resolved.recordingMBIDs, features: Self.merged(identity.features, resolved.features)
            )
        }

        let pool = fuse(channels, seedKeys: Set(identity.aliases.map(SongNormalization.text)), seedTitle: SongNormalization.baseTitle(title))
        return (pool, identity)
    }

    private static func merged(_ lhs: RecommendationCandidateFeatures, _ rhs: RecommendationCandidateFeatures) -> RecommendationCandidateFeatures {
        var result = lhs
        if result.tags.isEmpty { result.tags = rhs.tags }
        result.country = result.country ?? rhs.country
        result.beginYear = result.beginYear ?? rhs.beginYear
        return result
    }

    private static func isLatin(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { $0.value < 0x250 }
    }

    // Finds the seed recording (and so its artist) with one search. MusicBrainz, which is
    // limited to a request a second, joins only when it is needed: a native-script name
    // that needs its Latin alias, or a seed the search could not place.
    // For explicit collaborations ("Lil Peep w/ Yung Bruh"), resolves the individual artists directly;
    // for ambiguous joiners ("Simon & Garfunkel" vs "Lil Peep & Yung Bruh"), tries the full name first
    // so legitimate band names resolve intact with zero extra requests, falling back to individual artists only on miss.
    private func resolveIdentity(artist: String, title: String, parsed: ParsedArtistCredit) async throws -> Identity {
        let initialSearchNames = parsed.isExplicitCollaboration ? parsed.explicitArtists : [artist]
        let acceptNames = parsed.isExplicitCollaboration
            ? ([artist] + parsed.explicitArtists)
            : (parsed.hasFallbackSplit ? ([artist] + parsed.fallbackArtists) : [artist])

        var recordings = (try? await findRecordings(queryNames: initialSearchNames, acceptNames: acceptNames, title: title)) ?? []
        var profiles: [MusicBrainzArtistProfile] = []
        var resolvedCollaborators = parsed.isExplicitCollaboration ? parsed.explicitArtists : [artist]

        if parsed.isExplicitCollaboration {
            // Check how many distinct collaborator MBIDs the matched recording already gave us for free.
            let recordingArtistMBIDs = Self.uniqueMBIDs(from: recordings)
            if recordings.isEmpty || recordingArtistMBIDs.isEmpty {
                for name in parsed.explicitArtists.prefix(2) {
                    if let profile = try? await services.artistProfile(name) {
                        profiles.append(profile)
                    }
                    try Task.checkCancellation()
                }
            } else if recordingArtistMBIDs.count < 2, let second = parsed.explicitArtists.dropFirst().first {
                if let profile = try? await services.artistProfile(second) {
                    profiles.append(profile)
                }
                try Task.checkCancellation()
            }
        } else {
            if recordings.isEmpty || !Self.isLatin(artist) {
                if let profile = try? await services.artistProfile(artist) {
                    profiles.append(profile)
                }
            }
            try Task.checkCancellation()

            // Ambiguous joiner ("Lil Peep & Yung Bruh") missed as a single artist: fall back to individual collaborators.
            if recordings.isEmpty, profiles.isEmpty, parsed.hasFallbackSplit {
                resolvedCollaborators = parsed.fallbackArtists
                recordings = (try? await findRecordings(
                    queryNames: parsed.fallbackArtists,
                    acceptNames: acceptNames,
                    title: title
                )) ?? []
                let recMBIDs = Self.uniqueMBIDs(from: recordings)
                if recordings.isEmpty || recMBIDs.isEmpty {
                    for name in parsed.fallbackArtists.prefix(2) {
                        if let profile = try? await services.artistProfile(name) {
                            profiles.append(profile)
                        }
                        try Task.checkCancellation()
                    }
                } else if recMBIDs.count < 2, let second = parsed.fallbackArtists.dropFirst().first {
                    if let profile = try? await services.artistProfile(second) {
                        profiles.append(profile)
                    }
                    try Task.checkCancellation()
                }
            }
        }

        var aliases = [artist] + resolvedCollaborators
        for profile in profiles { aliases += profile.aliases }
        var seenAliases = Set<String>()
        aliases = aliases.filter { seenAliases.insert(SongNormalization.text($0)).inserted }

        // A native-script title or artist often only resolves under its Latin alias.
        if recordings.isEmpty {
            let existingKeys = Set(resolvedCollaborators.map(SongNormalization.text))
            let latin = aliases.filter { Self.isLatin($0) && !existingKeys.contains(SongNormalization.text($0)) }
            if !latin.isEmpty {
                recordings = (try? await findRecordings(queryNames: Array(latin.prefix(2)), acceptNames: aliases, title: title)) ?? []
            }
        }
        // The recording lookup costs a second or two at MusicBrainz's rate. When an artist is
        // already known, ListenBrainz artist radio works without it, so it is kept only for
        // seeds nothing else could place.
        let lookupArtist = resolvedCollaborators.first ?? artist
        if recordings.isEmpty, profiles.isEmpty, let found = try? await services.recordingLookup(lookupArtist, title) {
            recordings = [ListenBrainzSimilarRecording(recordingMBID: found.recordingMBID, title: title, artist: lookupArtist, artistMBIDs: [found.artistMBID], score: nil)]
        }
        try Task.checkCancellation()

        var artistMBIDs: [UUID] = []
        var seenMBIDs = Set<UUID>()
        for mbid in Self.uniqueMBIDs(from: recordings) + profiles.map(\.mbid) {
            if seenMBIDs.insert(mbid).inserted { artistMBIDs.append(mbid) }
        }

        var features = RecommendationCandidateFeatures()
        var tagSet = Set<String>()
        for profile in profiles {
            for tag in profile.tags {
                let norm = SongNormalization.text(tag)
                if !norm.isEmpty, tagSet.insert(norm).inserted, features.tags.count < 8 {
                    features.tags.append(norm)
                }
            }
            features.country = features.country ?? profile.country
        }
        return Identity(
            aliases: aliases,
            artistMBIDs: Array(artistMBIDs.prefix(2)),
            recordingMBIDs: recordings.compactMap(\.recordingMBID),
            features: features
        )
    }

    private static func uniqueMBIDs(from recordings: [ListenBrainzSimilarRecording]) -> [UUID] {
        var seen = Set<UUID>()
        var result: [UUID] = []
        for rec in recordings {
            for mbid in rec.artistMBIDs ?? [] where seen.insert(mbid).inserted {
                result.append(mbid)
            }
        }
        return result
    }

    private func findRecordings(
        queryNames: [String],
        acceptNames: [String],
        title: String
    ) async throws -> [ListenBrainzSimilarRecording] {
        var matches: [ListenBrainzSimilarRecording] = []
        for name in queryNames.prefix(2) {
            matches = Self.matching(try await services.recordingSearch("\(name) \(title)"), artists: acceptNames, title: title)
            if !matches.isEmpty { break }
        }
        return matches
    }

    /// Search rows that really are this song by this artist (or any individual collaborator), deduplicated by recording.
    static func matching(_ rows: [ListenBrainzSimilarRecording], artists names: [String], title: String) -> [ListenBrainzSimilarRecording] {
        let titleKey = SongNormalization.text(SongNormalization.displayTitle(title))
        let artistKeys = Set(names.flatMap { name -> [String] in
            let parsed = parseArtistCredit(name)
            return ([name] + parsed.explicitArtists).map(SongNormalization.text)
        }.filter { !$0.isEmpty })
        var seen = Set<UUID>()
        return rows.filter { row in
            guard SongNormalization.text(SongNormalization.displayTitle(row.title ?? "")) == titleKey else { return false }
            let rowArtist = row.artist ?? ""
            let rowParsed = parseArtistCredit(rowArtist)
            let rowKeys = ([rowArtist, leadArtist(rowArtist)] + rowParsed.explicitArtists + rowParsed.fallbackArtists)
                .map(SongNormalization.text)
            return rowKeys.contains { !($0.isEmpty) && artistKeys.contains($0) }
        }
        .filter { $0.recordingMBID.map { seen.insert($0).inserted } ?? false }
        .prefix(3).map { $0 }
    }

    // MARK: Channels (failures degrade to an empty channel, never to an error)

    // ListenBrainz: recent and long listening windows plus artist radio together, then one
    // metadata request that names the radio rows and labels the strongest candidates.
    private func listenBrainz(_ identity: Identity) async -> ([Channel], RecommendationCandidateFeatures?) {
        let windows = ListenBrainzRecommendationService.recordingWindows
        let seedMBID = identity.recordingMBIDs.first

        func similar(_ indices: [Int]) async -> [Channel] {
            guard let seedMBID else { return [] }
            return await withTaskGroup(of: Channel?.self) { group in
                for index in indices {
                    group.addTask(priority: .utility) {
                        guard let rows = try? await self.services.similarRecordings(seedMBID, windows[index].algorithm), !rows.isEmpty else { return nil }
                        let items = rows.compactMap { row -> RecommendationChannelItem? in
                            guard let artist = row.artist, let title = row.title, !artist.isEmpty, !title.isEmpty else { return nil }
                            return RecommendationChannelItem(artist: artist, title: title, recordingMBID: row.recordingMBID)
                        }
                        return Channel(name: windows[index].label, items: items)
                    }
                }
                var result: [Channel] = []
                for await channel in group { if let channel { result.append(channel) } }
                return result
            }
        }

        async let radioBatches: [(Int, [ListenBrainzRadioRecording])] = {
            let mbids = Array(identity.artistMBIDs.prefix(2))
            guard !mbids.isEmpty else { return [] }
            return await withTaskGroup(of: (Int, [ListenBrainzRadioRecording]).self) { group in
                for (index, mbid) in mbids.enumerated() {
                    group.addTask(priority: .utility) {
                        (index, (try? await self.services.artistRadio(mbid)) ?? [])
                    }
                }
                var collected: [(Int, [ListenBrainzRadioRecording])] = []
                for await batch in group { collected.append(batch) }
                return collected.sorted { $0.0 < $1.0 }
            }
        }()
        // The recent window knows new releases; the long one has depth. Wider datasets are
        // only worth their requests when those two leave the pool thin.
        var channels = await similar([0, 2])
        if Set(channels.flatMap(\.items).map { $0.artist + $0.title }).count < 25 {
            channels += await similar([1, 3])
        }
        let radios = await radioBatches
        let isCollaborativeRadio = radios.count > 1
        let radioSlices: [(channelName: String, rows: [ListenBrainzRadioRecording])] = radios.map { index, rows in
            let cap = isCollaborativeRadio ? (index == 0 ? 22 : 16) : 36
            let name = index == 0 ? "lb_radio_artist" : "lb_radio_collab"
            return (name, Array(rows.prefix(cap)))
        }

        var wanted: [UUID] = []
        if let seedMBID { wanted.append(seedMBID) }
        for slice in radioSlices { wanted += slice.rows.map(\.recordingMBID) }
        if services.resourcePolicy().allowsOptionalChannels {
            wanted += channels.flatMap(\.items).prefix(30).compactMap(\.recordingMBID)
        }
        var seen = Set<UUID>()
        wanted = wanted.filter { seen.insert($0).inserted }
        // Labels improve ranking but are not worth stalling Radio for.
        let metadata: [UUID: ListenBrainzRecordingMetadata] = wanted.isEmpty ? [:]
            : (await Self.timeboxed(0.8) { try? await self.services.recordingMetadata(wanted) }) ?? [:]

        func labelled(_ item: RecommendationChannelItem) -> RecommendationChannelItem {
            guard let mbid = item.recordingMBID, let found = metadata[mbid] else { return item }
            var item = item
            item.tags = found.tags.prefix(8).map(SongNormalization.text)
            item.country = found.country
            item.beginYear = found.beginYear
            return item
        }
        channels = channels.map { Channel(name: $0.name, items: $0.items.map(labelled)) }
        for slice in radioSlices {
            let radioItems = slice.rows.compactMap { row -> RecommendationChannelItem? in
                guard let found = metadata[row.recordingMBID] else { return nil }
                return labelled(RecommendationChannelItem(artist: found.artist, title: found.title, recordingMBID: row.recordingMBID))
            }
            if !radioItems.isEmpty { channels.append(Channel(name: slice.channelName, items: radioItems)) }
        }

        var seedFeatures: RecommendationCandidateFeatures?
        if let seedMBID, let found = metadata[seedMBID] {
            seedFeatures = RecommendationCandidateFeatures(
                tags: found.tags.prefix(8).map(SongNormalization.text), country: found.country, beginYear: found.beginYear
            )
        }
        return (channels, seedFeatures)
    }

    // The artist name is tried first; a native-script seed that Deezer does not know by that
    // name waits for the aliases identity resolution finds and tries those.
    // Explicit collaborations resolve up to two individual artists in parallel; ambiguous joiners
    // try the full name first (protecting bands like "Simon & Garfunkel") and split only on miss.
    private func deezer(
        artist: String,
        title: String,
        parsed: ParsedArtistCredit,
        aliases: @Sendable () async -> [String]
    ) async -> [Channel] {
        func resolveCollaborators(_ collaborators: [String]) async -> [DeezerRecommendationClient.Artist] {
            let targets = Array(collaborators.prefix(2))
            let resolved: [(Int, DeezerRecommendationClient.Artist?)] = await withTaskGroup(
                of: (Int, DeezerRecommendationClient.Artist?).self
            ) { group in
                for (index, name) in targets.enumerated() {
                    group.addTask(priority: .utility) {
                        (index, try? await self.services.deezerArtist([name], title))
                    }
                }
                var out: [(Int, DeezerRecommendationClient.Artist?)] = []
                for await pair in group { out.append(pair) }
                return out.sorted { $0.0 < $1.0 }
            }
            var seenIDs = Set<Int>()
            return resolved.compactMap(\.1).filter { seenIDs.insert($0.id).inserted }
        }

        var names = [artist]
        var resolvedArtists: [DeezerRecommendationClient.Artist] = []

        if parsed.isExplicitCollaboration {
            names += parsed.explicitArtists
            resolvedArtists = await resolveCollaborators(parsed.explicitArtists)
        } else {
            if let found = try? await services.deezerArtist([artist], title) {
                resolvedArtists = [found]
            } else {
                let extra = await aliases().filter { SongNormalization.text($0) != SongNormalization.text(artist) }
                if !extra.isEmpty {
                    names += extra
                    if let found = try? await services.deezerArtist(names, title) {
                        resolvedArtists = [found]
                    }
                }
                if resolvedArtists.isEmpty, parsed.hasFallbackSplit {
                    names += parsed.fallbackArtists
                    resolvedArtists = await resolveCollaborators(parsed.fallbackArtists)
                }
            }
        }

        guard let primaryArtist = resolvedArtists.first else { return [] }
        let secondaryArtist = resolvedArtists.dropFirst().first
        let seedKeys = Set((names + resolvedArtists.map(\.name)).map(SongNormalization.text))
        let allowsRelated = services.resourcePolicy().allowsOptionalChannels
        async let primaryRadio = try? services.deezerRadio(primaryArtist, seedKeys)
        async let secondaryRadio: [RecommendationChannelItem]? = secondaryArtist == nil
            ? nil
            : (try? await services.deezerRadio(secondaryArtist!, seedKeys))
        // Related-artist fan-out is the slowest and least essential source: it returns
        // what it has at its own deadline, and is skipped on a device that is hot or in
        // Low Power Mode.
        async let related: [RecommendationChannelItem]? = allowsRelated
            ? await Self.timeboxed(0.9) { try? await self.services.deezerRelated(primaryArtist) } : nil
        var channels: [Channel] = []
        if let items = await primaryRadio, !items.isEmpty { channels.append(Channel(name: "deezer_radio", items: items)) }
        if let items = await secondaryRadio, !items.isEmpty { channels.append(Channel(name: "deezer_radio_collab", items: items)) }
        if let items = await related, !items.isEmpty { channels.append(Channel(name: "deezer_related", items: items)) }
        return channels
    }

    private static func timeboxed<T: Sendable>(_ seconds: Double, _ operation: @escaping @Sendable () async -> T?) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask(priority: .utility) { await operation() }
            group.addTask(priority: .utility) {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    // MARK: Fusion

    private func fuse(_ channels: [Channel], seedKeys: Set<String>, seedTitle: String) -> [RecommendationPoolEntry] {
        var scores: [String: Double] = [:]
        var entries: [String: RecommendationPoolEntry] = [:]
        for channel in channels {
            let weight = Self.weights[channel.name] ?? 0.8
            var seenInChannel = Set<String>()
            var rank = 0
            for item in channel.items {
                let artistKey = SongNormalization.text(item.artist)
                let titleKey = SongNormalization.baseTitle(item.title)
                guard !artistKey.isEmpty, !titleKey.isEmpty else { continue }
                if seedKeys.contains(artistKey), titleKey == seedTitle { continue }
                let key = artistKey + "\u{1F}" + titleKey
                guard seenInChannel.insert(key).inserted else { continue }
                rank += 1
                scores[key, default: 0] += weight / (Self.rrfK + Double(rank))
                if var existing = entries[key] {
                    existing.features.channels.append(channel.name)
                    existing.recordingMBID = existing.recordingMBID ?? item.recordingMBID
                    if existing.features.tags.isEmpty { existing.features.tags = item.tags }
                    existing.features.country = existing.features.country ?? item.country
                    existing.features.beginYear = existing.features.beginYear ?? item.beginYear
                    entries[key] = existing
                } else {
                    entries[key] = RecommendationPoolEntry(
                        artist: item.artist, title: item.title, recordingMBID: item.recordingMBID,
                        features: RecommendationCandidateFeatures(
                            tags: item.tags, country: item.country, beginYear: item.beginYear, channels: [channel.name]
                        )
                    )
                }
            }
        }
        guard let top = scores.values.max(), top > 0 else { return [] }
        return scores.sorted { $0.value > $1.value }.compactMap { key, score in
            guard var entry = entries[key] else { return nil }
            entry.features.relevance = score / top
            return entry
        }
    }

    /// The best-known songs of a station's own artists, fetched only when the listener asks for more of them. Time-boxed,
    /// a few artists at once, and empty on any failure: the station then simply plays what it already had.
    func seedArtistTracks(for seeds: [(artist: String, title: String)], perArtist: Int = 100, timebox: Double = 1.5) async -> [LastFMSimilarTrack] {
        // One remembered list per artist, so dragging the slider or replanning costs no further requests.
        struct Stored: Codable { var songs: [[String]] }
        let found = await withTaskGroup(of: (Int, [[String]]).self) { group in
            for (index, seed) in seeds.enumerated() {
                group.addTask(priority: .utility) {
                    let key = "seedtop|" + RecommendationEngine.leadArtistKey(seed.artist)
                    if let data = await cache.value(for: key, allowStale: false), let stored = try? JSONDecoder().decode(Stored.self, from: data) {
                        return (index, stored.songs)
                    }
                    let parsed = RecommendationEngine.parseArtistCredit(seed.artist)
                    let lookupNames = parsed.isExplicitCollaboration
                        ? parsed.explicitArtists
                        : ([seed.artist] + (parsed.hasFallbackSplit ? parsed.fallbackArtists : []))
                    guard services.resourcePolicy().allowsMicroRefresh,
                          let artist = try? await services.deezerArtist(lookupNames, seed.title),
                          let top = try? await services.deezerTop(artist) else { return (index, []) }
                    let songs = top.prefix(perArtist).map { [$0.artist, $0.title] }
                    if songs.count >= 3, let data = try? JSONEncoder().encode(Stored(songs: songs)) { await cache.store(data, for: key) }
                    return (index, songs)
                }
            }
            group.addTask(priority: .utility) {
                try? await Task.sleep(nanoseconds: UInt64(timebox * 1_000_000_000))
                return (-1, [])
            }
            var byIndex: [Int: [[String]]] = [:]
            for await (index, songs) in group {
                if index < 0 { group.cancelAll(); break }
                byIndex[index] = songs
                if byIndex.count == seeds.count { group.cancelAll() }
            }
            return byIndex
        }
        return found.sorted { $0.key < $1.key }.flatMap { _, songs in
            songs.enumerated().map { rank, song in
                LastFMSimilarTrack(artist: song[0], title: song[1], match: 0.6 - 0.01 * Double(rank), url: nil,
                                   features: RecommendationCandidateFeatures(channels: ["seed_artist"]))
            }
        }
    }

    /// "X feat. Y", "X w/ Y", and "X & Y" map to the lead artist for cooldown and deduplication,
    /// while preserving legitimate band names such as "Tyler, The Creator" or "Florence + The Machine".
    static func leadArtistKey(_ artist: String) -> String {
        SongNormalization.text(leadArtist(artist))
    }

    static func leadArtist(_ artist: String) -> String {
        let parsed = parseArtistCredit(artist)
        if parsed.isExplicitCollaboration, let first = parsed.explicitArtists.first {
            return first
        }
        // This name is a key (exclusions, variety, taste), not a lookup with a full-name retry, so only the joiners that
        // nearly always separate credits count: "Sleeping with Sirens" and "Iron and Wine" are whole names.
        guard parsed.hasFallbackSplit, let lead = parsed.fallbackArtists.first, let range = artist.range(of: lead),
              let joiner = artist[range.upperBound...].first(where: { !$0.isWhitespace }), "&,،".contains(joiner)
        else { return artist }
        return lead
    }

    /// Parses collaborative artist credits without mutating display metadata.
    /// - Explicit separators (`w/`, `w.`, `feat.`, `ft.`, `featuring`, ` x `, ` × `) always split into individual artists.
    /// - Ambiguous joiners (`&`, `+`, `,`, `and`, `with`, `vs.`, `/`, `،`) are returned in `fallbackArtists` only when they
    ///   do not match collective band patterns (e.g. "X & The Y", "Tyler, The Creator", "Mumford & Sons"), and callers
    ///   still try the full artist name first so bands like "Simon & Garfunkel" resolve intact with zero extra requests.
    static func parseArtistCredit(_ rawArtist: String) -> ParsedArtistCredit {
        let trimmed = rawArtist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ParsedArtistCredit(original: rawArtist, explicitArtists: [], fallbackArtists: [])
        }

        // Remove trailing production credits ("(prod. Smokeasac)", "prod. by Bighead") before splitting performers.
        let withoutProd = trimmed
            .replacingOccurrences(
                of: #"(?i)\s*[\(\[]\s*(?:prod\.?(?:\s+by)?|produced\s+by)\b[^\)\]]*[\)\]]"#,
                with: "",
                options: .regularExpression
            )
            .replacingOccurrences(
                of: #"(?i)\s+(?:prod\.?(?:\s+by)?|produced\s+by)\s+.+$"#,
                with: "",
                options: .regularExpression
            )
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let working = withoutProd.isEmpty ? trimmed : withoutProd

        // Extract parenthesized/bracketed feature credits inside the artist field: "Lil Peep (w/ Yung Bruh)", "A (feat. B)"
        var bracketedGuests: [String] = []
        let bracketPattern = #"(?i)\s*[\(\[]\s*(?:feat\.?|ft\.?|featuring|w/|w\.\s+)\s*([^\)\]]+)[\)\]]"#
        var base = working
        if let regex = try? NSRegularExpression(pattern: bracketPattern) {
            let range = NSRange(base.startIndex..., in: base)
            let matches = regex.matches(in: base, range: range)
            for match in matches.reversed() {
                if let guestRange = Range(match.range(at: 1), in: base) {
                    bracketedGuests.insert(String(base[guestRange]), at: 0)
                }
                if let fullRange = Range(match.range, in: base) {
                    base.removeSubrange(fullRange)
                }
            }
        }
        base = base.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Explicit collaboration separators (never a single band name).
        let explicitSeparator = #"(?i)(?:\s+(?:feat\.?|ft\.?|featuring)\s+|\s+w/\s*|\s+w\.\s+|\s+[x×]\s+)"#
        let explicitParts = splitAndClean(base, pattern: explicitSeparator)
        var explicitArtists: [String] = []
        if explicitParts.count > 1 || !bracketedGuests.isEmpty {
            if let lead = explicitParts.first {
                explicitArtists.append(lead)
            }
            for guestChunk in explicitParts.dropFirst() + bracketedGuests {
                let splitGuests = splitAmbiguous(guestChunk)
                explicitArtists.append(contentsOf: splitGuests.isEmpty ? [guestChunk] : splitGuests)
            }
            explicitArtists = deduplicateArtists(explicitArtists, limit: 3)
        } else {
            explicitArtists = [working]
        }

        // 2. Conservative fallback split for ambiguous joiners (used only when full-name lookup misses).
        let fallbackArtists: [String]
        if explicitArtists.count > 1 {
            fallbackArtists = explicitArtists
        } else {
            let split = splitAmbiguous(working)
            fallbackArtists = split.count > 1 ? deduplicateArtists(split, limit: 3) : [working]
        }

        return ParsedArtistCredit(
            original: rawArtist,
            explicitArtists: explicitArtists,
            fallbackArtists: fallbackArtists
        )
    }

    private static let bandSuffixWords: Set<String> = [
        "sons", "friends", "co", "company", "machine", "orchestra", "choir",
        "ensemble", "band", "family", "crew", "gang", "men", "roses", "pistol"
    ]

    private static func splitAmbiguous(_ text: String) -> [String] {
        let pattern = #"(?i)(?:\s+(?:and|with|vs\.?|/)\s+|\s*[&+،]\s*|,\s+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [text] }
        let nsRange = NSRange(text.startIndex..., in: text)
        let matches = regex.matches(in: text, range: nsRange)
        guard !matches.isEmpty else { return [text] }

        // Check whether any split boundary clearly belongs to a single band/artist name:
        // e.g. "Tyler, The Creator", "Florence + The Machine", "Nick Cave & The Bad Seeds",
        // "Mumford & Sons", "Of Monsters and Men".
        var parts: [String] = []
        var cursor = text.startIndex
        for match in matches {
            guard let sepRange = Range(match.range, in: text) else { continue }
            let left = String(text[cursor..<sepRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let right = String(text[sepRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            let rightLower = right.lowercased()
            let rightFirstWord = rightLower.split(separator: " ").first.map {
                String($0).trimmingCharacters(in: .punctuationCharacters)
            } ?? ""
            if rightLower.hasPrefix("the ") || bandSuffixWords.contains(rightFirstWord) {
                continue
            }
            if !left.isEmpty {
                parts.append(left)
                cursor = sepRange.upperBound
            }
        }
        let tail = String(text[cursor...]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { parts.append(tail) }
        return parts.count > 1 ? parts : [text]
    }

    private static func splitAndClean(_ text: String, pattern: String) -> [String] {
        text.replacingOccurrences(of: pattern, with: "\u{1F}", options: .regularExpression)
            .split(separator: "\u{1F}")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func deduplicateArtists(_ artists: [String], limit: Int) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for artist in artists {
            let trimmed = artist.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = SongNormalization.text(trimmed)
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            result.append(trimmed)
            if result.count >= limit { break }
        }
        return result
    }
}
