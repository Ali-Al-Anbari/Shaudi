//
//  RecommendationHybrid.swift
//  Shaudi
//

import Foundation

// The hybrid layer between the offline model and the shared Radio/playlist engine.
//
// It never replaces or extends the Phase 2 pool, and it makes no network request: it only adds small,
// bounded adjustments to the relevance of candidates the live providers already returned.
// Each adjustment is an independent signal with its own weight (so later phases can add
// song-level or acoustic signals, or tune these per surface, without touching the others):
//
//   seed   how close the candidate's artist is to the seed's, in the model's unit-direction space
//   taste  the listener's long-term interests, scored in the ALS factor space they were solved in
//   avoid  neighbourhoods the listener keeps skipping, unless the candidate is close to the seed
//
// Every signal is centred inside the pool, so candidates the model cannot place stay where the
// live providers put them. The seed and the session's own steering outweigh long-term taste.
// Playlists use the seed signal only.

nonisolated enum RecommendationHybridMode: String, CaseIterable, Sendable {
    case off, hybrid

    static let defaultsKey = "shaudi.recommendation.hybridMode"

    static var current: Self {
        UserDefaults.standard.string(forKey: defaultsKey).flatMap(Self.init(rawValue:)) ?? .off
    }
}

nonisolated struct RecommendationHybridReport: Sendable {
    var seedSource = "none"
    var candidatesWithVectors = 0
    var candidates = 0
    var personalized = false
    var milliseconds = 0.0
}

nonisolated struct RecommendationHybridWeights: Sendable, Equatable {
    var seed = 0.14
    var taste = 0.08
    var avoid = 0.06
    static let standard = RecommendationHybridWeights()
}

nonisolated struct RecommendationHybridProvider: Sendable {
    var mode: @Sendable () -> RecommendationHybridMode = { .current }
    var bundle: @Sendable () async -> RecommendationBundle? = { await RecommendationBundleManager.shared.activeBundle() }
    var taste: @Sendable () async -> TasteVectors? = { await RecommendationTasteStore.shared.vectors() }
    /// Optional work stands down whenever playback needs the device: starting, buffering, seeking,
    /// retrying, Low Power Mode or high thermal state.
    var allowsWork: @Sendable () -> Bool = {
        RecommendationResourcePolicy.current.allowsOptionalChannels && !RecommendationPlaybackActivity.isAudioCritical
    }
    var report: (@Sendable (RecommendationHybridReport) -> Void)?
    /// Playlists are about their own vibe, not the listener's general taste.
    var personal = true
    var weights = RecommendationHybridWeights.standard

    static let live = RecommendationHybridProvider()
    static let playlist = RecommendationHybridProvider(personal: false)
}

nonisolated enum RecommendationHybrid {
    struct Result: Sendable {
        /// Additive relevance by artist key: the weighted sum of the signals.
        let adjustments: [String: Double]
        /// The signals before weighting, each in [-1, 1], for diagnostics and tests.
        let seed: [String: Double]
        let taste: [String: Double]
        let avoid: [String: Double]
        /// Rank of each artist's listener count within the pool, 0 (least known) to 1 (best known). Artists
        /// the model does not know are absent, so they stay neutral.
        let popularity: [String: Double]
    }

    /// Computes adjustments for the artists in `pool`. Returns nil whenever the model, the seed or the
    /// device state does not allow it, in which case the Phase 2 ranking is used untouched.
    static func adjustments(
        pool: [RecommendationPoolEntry],
        artist: String,
        seedFeatures: RecommendationCandidateFeatures,
        seedArtistKeys: Set<String>,
        steering: RecommendationSessionSteering,
        provider: RecommendationHybridProvider
    ) async -> Result? {
        guard provider.mode() == .hybrid, !pool.isEmpty, provider.allowsWork(), let model = await provider.bundle() else { return nil }
        let started = Date()
        var report = RecommendationHybridReport()

        // The seed: the catalog when it knows the artist, else its tags, country and era projected.
        var seedVector: [Float]?
        for name in [artist] + seedArtistKeys.sorted() {
            if let found = model.artist(name: name) { seedVector = model.unitVector(row: found.row); report.seedSource = "catalog"; break }
        }
        if seedVector == nil, let projected = RecommendationTasteStore.synthesized(seedFeatures, in: model) {
            seedVector = projected
            report.seedSource = "projected"
        }
        guard let seedVector else { provider.report?(report); return nil }

        // One lookup per distinct artist in the pool.
        struct Candidate { let unit: [Float]; let row: Int?; let listenUsers: Int? }
        var candidates: [String: Candidate] = [:]
        for entry in pool where candidates[entry.artistKey] == nil {
            if let found = model.artist(name: entry.artist) {
                candidates[entry.artistKey] = Candidate(unit: model.unitVector(row: found.row), row: found.row, listenUsers: found.listenUsers)
            } else if let projected = RecommendationTasteStore.synthesized(entry.features, in: model) {
                candidates[entry.artistKey] = Candidate(unit: projected, row: nil, listenUsers: nil)
            }
        }
        report.candidates = Set(pool.map(\.artistKey)).count
        report.candidatesWithVectors = candidates.count
        guard candidates.count >= 5 else { provider.report?(report); return nil }
        guard !Task.isCancelled else { return nil }

        func dot(_ a: [Float], _ b: [Float]) -> Double { Double(zip(a, b).reduce(0) { $0 + $1.0 * $1.1 }) }
        /// Outlier-tolerant [-1, 1] score relative to the rest of the pool.
        func centred(_ raw: [String: Double]) -> [String: Double] {
            let values = Array(raw.values)
            guard !values.isEmpty else { return [:] }
            let mean = values.reduce(0, +) / Double(values.count)
            let variance = values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)
            let spread = max(variance.squareRoot(), 0.05)
            return raw.mapValues { tanh(($0 - mean) / spread / 1.5) }
        }
        // Projected vectors are a weaker guess than catalog rows.
        let confidence: (String) -> Double = { candidates[$0]?.row != nil ? 1 : 0.6 }

        let seedSignal = centred(candidates.mapValues { dot(seedVector, $0.unit) })
        var tasteSignal: [String: Double] = [:]
        var avoidSignal: [String: Double] = [:]

        if provider.personal, let taste = await provider.taste() {
            report.personalized = true
            // Interest vectors come from the exact ALS solve, so they are scored against the stored
            // factor (direction times norm). Projected artists have no norm and stay neutral.
            var raw: [String: Double] = [:]
            for (key, candidate) in candidates {
                guard let row = candidate.row else { continue }
                let factor = model.scaledVector(row: row)
                raw[key] = taste.interests.map { dot($0.vector, factor) }.max() ?? 0
            }
            tasteSignal = centred(raw)
            if !taste.avoid.isEmpty {
                for (key, candidate) in candidates where (seedSignal[key] ?? 0) < 0.5 {
                    let worst = taste.avoid.map { dot($0, candidate.unit) }.max() ?? 0
                    avoidSignal[key] = -min(1, max(0, (worst - 0.55) / 0.35))
                }
            }
        }

        // Taste matters less once the session has said what it wants.
        let gate = steering.isNeutral ? 1.0 : 0.4
        let weights = provider.weights
        var adjustments: [String: Double] = [:]
        for key in candidates.keys {
            var total = weights.seed * (seedSignal[key] ?? 0) * confidence(key)
            total += weights.taste * gate * (tasteSignal[key] ?? 0)
            total += weights.avoid * gate * (avoidSignal[key] ?? 0)
            adjustments[key] = total
        }
        report.milliseconds = Date().timeIntervalSince(started) * 1000
        provider.report?(report)
        let known = candidates.compactMap { key, value in value.listenUsers.map { (key, $0) } }.sorted { $0.1 < $1.1 }
        var popularity: [String: Double] = [:]
        for (rank, item) in known.enumerated() { popularity[item.0] = known.count > 1 ? Double(rank) / Double(known.count - 1) : 0.5 }
        return Result(adjustments: adjustments, seed: seedSignal, taste: tasteSignal, avoid: avoidSignal, popularity: popularity)
    }
}
