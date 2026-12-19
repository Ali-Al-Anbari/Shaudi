//
//  RecommendationRadioState.swift
//  Shaudi
//

import Foundation

nonisolated enum RecommendationRadioPolicy {
    nonisolated static let epochLength = 24
    nonisolated static let candidatePoolSize = 50
    nonisolated static let targetUpcomingCount = 3
    nonisolated static let upcomingQueueLimit = 6
    nonisolated static let historyQueueLimit = 6
    nonisolated static let sessionIdentityLimit = 512
    nonisolated static let criticalUpcomingCount = 1
    nonisolated static let maxDataAPIFallbacksPerEpoch = 2
    nonisolated static let maxDataAPIFallbacksPerRadioSession = 6
    nonisolated static let maxDataAPIFallbacksPerDay = 10
    nonisolated static let webCircuitCooldown: TimeInterval = 15 * 60
    nonisolated static let transientWebCooldown: TimeInterval = 30
    nonisolated static let resolverSliceSize = 8
}

struct RecommendationResolutionContext {
    let sessionID: UUID
    let epochID: UUID
    private let fallbackUpcomingCount: Int
    private let currentUpcomingCountProvider: () -> Int
    private let activeProvider: () -> Bool

    init(
        sessionID: UUID,
        epochID: UUID,
        upcomingCount: Int,
        currentUpcomingCount: (() -> Int)? = nil,
        isActive: @escaping () -> Bool = { true }
    ) {
        self.sessionID = sessionID
        self.epochID = epochID
        fallbackUpcomingCount = upcomingCount
        currentUpcomingCountProvider = currentUpcomingCount ?? { upcomingCount }
        activeProvider = isActive
    }

    var isActive: Bool {
        activeProvider()
    }

    func currentUpcomingCount(addingResolved count: Int = 0) -> Int {
        max(0, currentUpcomingCountProvider()) + count
    }

    func addingResolved(_ count: Int) -> RecommendationResolutionContext {
        RecommendationResolutionContext(
            sessionID: sessionID,
            epochID: epochID,
            upcomingCount: fallbackUpcomingCount + count,
            currentUpcomingCount: { currentUpcomingCountProvider() + count },
            isActive: activeProvider
        )
    }
}

struct RecommendationRadioEpoch {
    let id: UUID
    let anchor: RecommendationSeed
    var candidateReservoir: RecommendationCandidateReservoir
    private(set) var consumedRecommendationCount: Int
    private(set) var hasRequestedCandidates: Bool

    init(
        id: UUID = UUID(),
        anchor: RecommendationSeed,
        candidateReservoir: RecommendationCandidateReservoir = .init(),
        consumedRecommendationCount: Int = 0,
        hasRequestedCandidates: Bool = false
    ) {
        self.id = id
        self.anchor = anchor
        self.candidateReservoir = candidateReservoir
        self.consumedRecommendationCount = consumedRecommendationCount
        self.hasRequestedCandidates = hasRequestedCandidates
    }

    mutating func consumeRecommendation() {
        consumedRecommendationCount += 1
    }

    mutating func markCandidateRequestStarted() -> Bool {
        guard !hasRequestedCandidates else {
            return false
        }
        hasRequestedCandidates = true
        return true
    }
}

/// Present only while a Radio station is playing; Search-started Radio never has one.
struct RadioSessionContext {
    let stationID: UUID
    var tuning: RadioTuning
    /// The station's own song. With high closeness every epoch is anchored here instead of on the last song played.
    var seed: RecommendationSeed
    /// Every song the station is built on, the anchor first. One element for an ordinary station.
    var seeds: [RecommendationSeed] = []
    var exclusions = RadioExclusions()
    /// Counts epochs, so a station of many songs looks at a different few each time.
    var epochRotation = 0

    var allSeeds: [RecommendationSeed] { seeds.isEmpty ? [seed] : seeds }
}

struct RecommendationRadioSession {
    enum PlaybackAction {
        case replenish(epochID: UUID)
        case startNewEpoch(epochID: UUID, anchor: RecommendationSeed)
        case ignore
    }

    let id: UUID
    private(set) var epoch: RecommendationRadioEpoch
    private(set) var globalPlayedSongIdentities: Set<SongIdentity>
    private(set) var steering = RecommendationSessionSteering()
    private(set) var station: RadioSessionContext?
    private var featuresByIdentity: [SongIdentity: RecommendationCandidateFeatures] = [:]
    /// The song each pick was found around: epochs anchor on the last song played unless the station pins its own.
    private var anchorTitleByIdentity: [SongIdentity: String] = [:]
    private var playedIdentityOrder: [SongIdentity]
    private var consumedVideoIDs: Set<String>
    private var consumedVideoIDOrder: [String]

    init(id: UUID = UUID(), anchor: RecommendationSeed) {
        self.id = id
        epoch = RecommendationRadioEpoch(anchor: anchor)
        globalPlayedSongIdentities = [anchor.songIdentity]
        playedIdentityOrder = [anchor.songIdentity]
        let videoID = Self.normalizedVideoID(anchor.youtubeVideoID)
        consumedVideoIDs = videoID.isEmpty ? [] : [videoID]
        consumedVideoIDOrder = videoID.isEmpty ? [] : [videoID]
    }

    mutating func confirmedRecommendationPlayback(
        seed: RecommendationSeed
    ) -> PlaybackAction {
        let videoID = Self.normalizedVideoID(seed.youtubeVideoID)
        guard !videoID.isEmpty, consumedVideoIDs.insert(videoID).inserted else {
            return .ignore
        }
        consumedVideoIDOrder.append(videoID)
        trimConsumedVideoIDsIfNeeded()
        recordPlayed(seed.songIdentity)

        epoch.consumeRecommendation()
        guard epoch.consumedRecommendationCount >= steering.epochLength else {
            return .replenish(epochID: epoch.id)
        }

        let anchor = pinnedAnchor(or: seed)
        epoch = RecommendationRadioEpoch(anchor: anchor)
        return .startNewEpoch(epochID: epoch.id, anchor: anchor)
    }

    private func pinnedAnchor(or seed: RecommendationSeed) -> RecommendationSeed {
        guard let station, station.tuning.pinsAnchorToSeed else { return seed }
        return station.seed
    }

    /// Ties the session to a station. Its recent songs count as already played, so a resumed station moves on.
    mutating func attach(station context: RadioSessionContext, recentlyPlayed: [SongIdentity]) {
        station = context
        for identity in recentlyPlayed { recordPlayed(identity) }
        if context.tuning.pinsAnchorToSeed, epoch.consumedRecommendationCount == 0 {
            epoch = RecommendationRadioEpoch(anchor: context.seed)
        }
    }

    mutating func forget(_ identities: [SongIdentity]) {
        for identity in identities {
            globalPlayedSongIdentities.remove(identity)
            playedIdentityOrder.removeAll { $0 == identity }
        }
    }

    mutating func updateTuning(_ tuning: RadioTuning) {
        station?.tuning = tuning
    }

    /// The station's songs or exclusions changed while it plays.
    mutating func updateStation(seeds: [RecommendationSeed], exclusions: RadioExclusions) {
        guard var context = station, let first = seeds.first else { return }
        context.seeds = seeds
        context.seed = first
        context.exclusions = exclusions
        station = context
    }

    /// What the next epoch's candidates are built from; moves the rotation on so the next epoch looks at other seeds.
    mutating func takeMix() -> RadioSeedMix? {
        guard var context = station else { return nil }
        let mix = RadioSeedMix(seeds: context.allSeeds, rotation: context.epochRotation, exclusions: context.exclusions)
        context.epochRotation += 1
        station = context
        return mix
    }

    /// Remembers what the engine knew about songs it chose, for "Why this song?".
    mutating func remember(_ features: [SongIdentity: RecommendationCandidateFeatures]) {
        for (identity, value) in features {
            featuresByIdentity[identity] = value
            anchorTitleByIdentity[identity] = epoch.anchor.cleanedTitle
        }
    }

    /// A fresh epoch for the same session: used when the listener changes a station's settings.
    mutating func restartEpoch(anchor: RecommendationSeed) -> UUID {
        epoch = RecommendationRadioEpoch(anchor: pinnedAnchor(or: anchor))
        return epoch.id
    }

    mutating func startEarlyEpochIfPossible(
        anchor: RecommendationSeed
    ) -> PlaybackAction? {
        guard epoch.consumedRecommendationCount > 0 else {
            return nil
        }
        let anchor = pinnedAnchor(or: anchor)
        epoch = RecommendationRadioEpoch(anchor: anchor)
        return .startNewEpoch(epochID: epoch.id, anchor: anchor)
    }

    mutating func recordSeen(_ identity: SongIdentity) {
        recordPlayed(identity)
    }

    mutating func replaceReservoir(
        _ candidates: [LastFMSimilarTrack],
        epochID: UUID
    ) -> Bool {
        guard epoch.id == epochID else {
            return false
        }
        rememberFeatures(of: candidates)
        epoch.candidateReservoir.reset()
        epoch.candidateReservoir.store(
            candidates,
            excluding: globalPlayedSongIdentities,
            limit: RecommendationRadioPolicy.candidatePoolSize
        )
        epoch.candidateReservoir.rerank(by: steering)
        return true
    }

    /// Records how the user reacted to a Radio song and re-ranks what has not played yet.
    /// Returns true when two clear early skips in a row mean the queue should be revisited.
    mutating func recordSteering(_ outcome: RecommendationSessionSteering.Outcome, for identity: SongIdentity) -> Bool {
        // A station can opt out of adapting to the session.
        guard station?.tuning.adaptiveSteering != false else { return false }
        steering.record(
            outcome,
            features: featuresByIdentity[identity],
            artistKey: SongNormalization.text(identity.artist)
        )
        epoch.candidateReservoir.rerank(by: steering)
        return steering.needsMicroRefresh
    }

    func features(for identity: SongIdentity) -> RecommendationCandidateFeatures? { featuresByIdentity[identity] }
    func anchorTitle(for identity: SongIdentity) -> String? { anchorTitleByIdentity[identity] }

    /// Steering weight of a song already in the queue, for pruning after a change of taste.
    func steeringAdjustment(for identity: SongIdentity) -> Double {
        steering.adjustment(
            for: featuresByIdentity[identity],
            artistKey: SongNormalization.text(identity.artist)
        )
    }

    mutating func acknowledgeMicroRefresh() {
        steering.acknowledgeRefresh()
    }

    private mutating func rememberFeatures(of candidates: [LastFMSimilarTrack]) {
        for candidate in candidates {
            guard let features = candidate.features else { continue }
            let identity = SongIdentity(artist: candidate.artist, title: candidate.title)
            featuresByIdentity[identity] = features
            anchorTitleByIdentity[identity] = epoch.anchor.cleanedTitle
        }
        if featuresByIdentity.count > 2 * RecommendationRadioPolicy.sessionIdentityLimit {
            featuresByIdentity.removeAll(keepingCapacity: true)
            anchorTitleByIdentity.removeAll(keepingCapacity: true)
            for candidate in epoch.candidateReservoir.candidates + candidates {
                guard let features = candidate.features else { continue }
                let identity = SongIdentity(artist: candidate.artist, title: candidate.title)
                featuresByIdentity[identity] = features
                anchorTitleByIdentity[identity] = epoch.anchor.cleanedTitle
            }
        }
    }

    mutating func markEpochCandidateRequestStarted(epochID: UUID) -> Bool {
        guard epoch.id == epochID else {
            return false
        }
        return epoch.markCandidateRequestStarted()
    }

    mutating func takeReservoirCandidates(
        upTo limit: Int,
        epochID: UUID
    ) -> [LastFMSimilarTrack] {
        guard epoch.id == epochID else {
            return []
        }
        return epoch.candidateReservoir.take(upTo: limit)
    }

    mutating func returnUnusedReservoirCandidates(
        _ candidates: [LastFMSimilarTrack],
        epochID: UUID
    ) -> Bool {
        guard epoch.id == epochID else {
            return false
        }
        epoch.candidateReservoir.store(
            candidates,
            excluding: globalPlayedSongIdentities,
            limit: RecommendationRadioPolicy.candidatePoolSize
        )
        return true
    }

    var reservoirCount: Int {
        epoch.candidateReservoir.count
    }

    private mutating func recordPlayed(_ identity: SongIdentity) {
        guard globalPlayedSongIdentities.insert(identity).inserted else {
            return
        }
        playedIdentityOrder.append(identity)
        while playedIdentityOrder.count > RecommendationRadioPolicy.sessionIdentityLimit {
            globalPlayedSongIdentities.remove(playedIdentityOrder.removeFirst())
        }
    }

    private mutating func trimConsumedVideoIDsIfNeeded() {
        while consumedVideoIDOrder.count > RecommendationRadioPolicy.sessionIdentityLimit {
            consumedVideoIDs.remove(consumedVideoIDOrder.removeFirst())
        }
    }

    private static func normalizedVideoID(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
