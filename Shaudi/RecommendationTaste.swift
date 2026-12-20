//
//  RecommendationTaste.swift
//  Shaudi
//

import Foundation

// The listener's long-term taste, learned and kept entirely on this device.
//
// Evidence per artist (what was played through, replayed, skipped or explicitly liked) is folded
// into the model's 64-d space as a handful of taste vectors, one per interest, so a listener who
// likes both oud music and punk is not averaged into neither. The fold-in is the exact ALS solve:
// it already generalises from the artists heard to artists never heard, so there is no second
// learner on top of it. What changes within one Radio session is session steering's job.
//
// Only clean outcomes count. Callers never pass playback faults, stalls, interruptions or rapid
// tapping; this file additionally ignores anything flagged.

nonisolated struct TasteEvidence: Codable, Equatable, Sendable {
    var name: String
    var history = 0.0        // rebuilt from listening history
    var explicit = 0.0       // more / less like this, added as it happens
    var negative = 0.0       // genuine early skips, rebuilt from history
    var updated = Date.distantPast
}

nonisolated struct TasteVectors: Sendable {
    struct Interest: Sendable {
        let vector: [Float]
        let weight: Double
    }
    let global: [Float]
    let interests: [Interest]
    /// Unit vectors of artists the listener keeps skipping.
    let avoid: [[Float]]
    let familiarRows: Set<Int>
}

nonisolated struct TasteState: Codable, Equatable, Sendable {
    var version = 1
    var artists: [String: TasteEvidence] = [:]
    var eventsSeen = 0
}

actor RecommendationTasteStore {
    static let shared = RecommendationTasteStore()
    static let maximumArtists = 1500
    /// Evidence from history loses half its weight every 120 days.
    static let halfLifeDays = 120.0

    private let fileURL: URL
    private let bundle: @Sendable () async -> RecommendationBundle?
    private var state: TasteState
    private var cachedVectors: (revision: Int, model: String, vectors: TasteVectors?)?
    private var revision = 0
    private var pendingSave: Task<Void, Never>?

    init(
        fileURL: URL = RecommendationBundleManager.defaultRoot.appendingPathComponent("taste.json"),
        bundle: @escaping @Sendable () async -> RecommendationBundle? = { await RecommendationBundleManager.shared.activeBundle() }
    ) {
        self.fileURL = fileURL
        self.bundle = bundle
        if let data = try? Data(contentsOf: fileURL), let loaded = try? JSONDecoder().decode(TasteState.self, from: data),
           loaded.version == 1 {
            state = loaded
        } else {
            state = TasteState()
        }
    }

    var eventCount: Int { state.eventsSeen }
    var artistCount: Int { state.artists.count }

    // MARK: Learning

    /// An explicit reaction to a song, as it happens. Plays and skips reach the profile through
    /// `rebuild(from:)` instead, from the listening history. Flagged signals are ignored here as a second guard.
    func record(
        _ outcome: RecommendationSessionSteering.Outcome,
        artist: String,
        hygiene: ListeningHistorySignalHygiene = []
    ) {
        guard hygiene.isEmpty, outcome == .moreLikeThis || outcome == .lessLikeThis else { return }
        let key = RecommendationEngine.leadArtistKey(artist)
        guard !key.isEmpty else { return }
        var evidence = state.artists[key] ?? TasteEvidence(name: artist)
        evidence.explicit = max(-3, min(3, evidence.explicit + outcome.evidence.0 * 1.5))
        evidence.updated = .now
        state.artists[key] = evidence
        state.eventsSeen += 1
        trim()
        touch()
    }

    /// Recomputes history-derived evidence from the listening log. Idempotent: replaying the same
    /// history gives the same profile.
    func rebuild(from events: [RecommendationListeningEvent], now: Date = .now) {
        var history: [String: (name: String, positive: Double, negative: Double, last: Date)] = [:]
        for event in events where event.confirmedPlay && event.signalHygiene.isEmpty {
            let key = RecommendationEngine.leadArtistKey(event.identity.artist)
            guard !key.isEmpty, event.listenedDuration.isFinite else { continue }
            guard let outcome = Self.outcome(for: event) else { continue }
            let (reward, confidence) = outcome.evidence
            let age = max(0, now.timeIntervalSince(event.startedAt)) / 86_400
            let decay = pow(0.5, age / Self.halfLifeDays)
            // Skipping inside the library or a playlist is mood or order, not dislike.
            let isRadio = event.source == nil || event.source == .recommendations
            var entry = history[key] ?? (event.identity.artist, 0, 0, .distantPast)
            if reward > 0 { entry.positive += reward * confidence * decay } else if isRadio {
                entry.negative += -reward * confidence * decay
            }
            entry.last = max(entry.last, event.startedAt)
            history[key] = entry
        }
        var updatedArtists = state.artists
        for key in updatedArtists.keys { updatedArtists[key]?.history = 0; updatedArtists[key]?.negative = 0 }
        for (key, entry) in history {
            var evidence = updatedArtists[key] ?? TasteEvidence(name: entry.name)
            evidence.history = entry.positive
            evidence.negative = entry.negative
            evidence.updated = max(evidence.updated, entry.last)
            updatedArtists[key] = evidence
        }
        if updatedArtists.count > Self.maximumArtists {
            let keep = updatedArtists.sorted {
                ($0.value.history + abs($0.value.explicit) + $0.value.negative) > ($1.value.history + abs($1.value.explicit) + $1.value.negative)
            }.prefix(Self.maximumArtists)
            updatedArtists = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        guard !Self.areEquivalent(state.artists, updatedArtists) else { return }
        state.artists = updatedArtists
        touch()
    }

    private static func areEquivalent(_ lhs: [String: TasteEvidence], _ rhs: [String: TasteEvidence]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (key, a) in lhs {
            guard let b = rhs[key],
                  abs(a.history - b.history) < 1e-4,
                  abs(a.negative - b.negative) < 1e-4,
                  abs(a.explicit - b.explicit) < 1e-4
            else { return false }
        }
        return true
    }

    private static func outcome(for event: RecommendationListeningEvent) -> RecommendationSessionSteering.Outcome? {
        switch RecommendationPersonalizationProfile.engagementBucket(
            listenedDuration: event.listenedDuration, authoritativeDuration: event.authoritativeDuration,
            completionOutcome: event.completionOutcome
        ) {
        case .neutral: nil
        case .earlySkip: event.listenedDuration < 3 ? nil : .genuineEarlySkip
        case .meaningful: .meaningfulListen
        case .strong, .nearCompletion: .strongListen
        }
    }

    private func trim() {
        guard state.artists.count > Self.maximumArtists else { return }
        let keep = state.artists.sorted {
            ($0.value.history + abs($0.value.explicit) + $0.value.negative) > ($1.value.history + abs($1.value.explicit) + $1.value.negative)
        }.prefix(Self.maximumArtists)
        state.artists = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
    }

    func reset() {
        state = TasteState()
        touch()
    }

    // MARK: Reading

    /// Taste vectors for the current evidence, or nil when there is nothing to go on yet.
    func vectors() async -> TasteVectors? {
        guard let model = await bundle() else { return nil }
        // Evidence is kept by artist name, so it survives a model update; only the vectors are rebuilt.
        if let cachedVectors, cachedVectors.revision == revision, cachedVectors.model == model.manifest.version { return cachedVectors.vectors }
        let built = Self.buildVectors(from: state.artists, in: model)
        cachedVectors = (revision, model.manifest.version, built)
        return built
    }

    func snapshot() -> TasteState { state }

    // MARK: Vector building

    nonisolated static func synthesized(_ features: RecommendationCandidateFeatures, in model: RecommendationBundle) -> [Float]? {
        model.synthesize(
            genres: features.tags, country: features.country.flatMap(CountryCodes.iso),
            decade: features.beginYear.map { $0 / 10 * 10 }
        )
    }

    nonisolated static func buildVectors(from artists: [String: TasteEvidence], in model: RecommendationBundle, now: Date = .now) -> TasteVectors? {
        struct Resolved { let row: Int; let listenUsers: Int; let weight: Double; let unit: [Float] }
        var positives: [Resolved] = []
        var avoid: [(weight: Double, unit: [Float])] = []
        for (_, evidence) in artists {
            guard let found = model.artist(name: evidence.name) else { continue }
            let weight = evidence.history + evidence.explicit * 2
            if weight > 0.05 {
                positives.append(Resolved(row: found.row, listenUsers: found.listenUsers, weight: weight, unit: model.unitVector(row: found.row)))
            } else if evidence.negative - evidence.history > 0.8 || evidence.explicit < -0.5 {
                avoid.append((evidence.negative + abs(evidence.explicit), model.unitVector(row: found.row)))
            }
        }
        guard !positives.isEmpty else { return nil }
        positives.sort { $0.weight > $1.weight }
        let top = Array(positives.prefix(300))
        func fold(_ group: [Resolved]) -> [Float]? {
            model.foldIn(group.map { .init(row: $0.row, plays: max(0.5, $0.weight * 3), listenUsers: $0.listenUsers) })
        }
        guard let global = fold(top) else { return nil }

        var interests: [TasteVectors.Interest] = []
        let k = min(3, top.count / 8)
        if k >= 2 {
            for (group, share) in kMeans(top.map(\.unit), weights: top.map(\.weight), k: k) {
                let members = group.map { top[$0] }
                if members.count >= 3, let vector = fold(members) { interests.append(.init(vector: vector, weight: share)) }
            }
        }
        if interests.isEmpty { interests = [.init(vector: global, weight: 1)] }
        return TasteVectors(
            global: global, interests: interests,
            avoid: avoid.sorted { $0.weight > $1.weight }.prefix(8).map(\.unit),
            familiarRows: Set(positives.map(\.row))
        )
    }

    /// Weighted spherical k-means, deterministic: seeds are the heaviest artist and then the
    /// artist farthest from those chosen. Returns member indices and weight share per cluster.
    nonisolated static func kMeans(_ points: [[Float]], weights: [Double], k: Int) -> [([Int], Double)] {
        guard points.count >= k, k > 1 else { return [(Array(points.indices), 1)] }
        func cosine(_ a: [Float], _ b: [Float]) -> Float { zip(a, b).reduce(0) { $0 + $1.0 * $1.1 } }
        var centroids = [points[0]]
        while centroids.count < k {
            let farthest = points.indices.min { lhs, rhs in
                centroids.map { cosine(points[lhs], $0) }.max()! < centroids.map { cosine(points[rhs], $0) }.max()!
            }!
            centroids.append(points[farthest])
        }
        var assignment = [Int](repeating: 0, count: points.count)
        for _ in 0..<8 {
            for (index, point) in points.enumerated() {
                assignment[index] = centroids.indices.max { cosine(point, centroids[$0]) < cosine(point, centroids[$1]) }!
            }
            for c in centroids.indices {
                var sum = [Float](repeating: 0, count: points[0].count)
                for (index, point) in points.enumerated() where assignment[index] == c {
                    for i in sum.indices { sum[i] += point[i] * Float(weights[index]) }
                }
                let norm = sum.reduce(0) { $0 + $1 * $1 }.squareRoot()
                if norm > 0 { centroids[c] = sum.map { $0 / norm } }
            }
        }
        let total = weights.reduce(0, +)
        return centroids.indices.compactMap { c in
            let members = points.indices.filter { assignment[$0] == c }
            guard !members.isEmpty else { return nil }
            return (members, members.reduce(0) { $0 + weights[$1] } / max(total, 1e-9))
        }
    }

    // MARK: Persistence

    private func touch() {
        revision += 1
        cachedVectors = nil
        pendingSave?.cancel()
        let snapshot = state
        let url = fileURL
        pendingSave = Task(priority: .utility) {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            Self.write(snapshot, to: url)
        }
    }

    /// Writes immediately; used when the app is leaving the foreground and by tests.
    func flush() {
        pendingSave?.cancel()
        Self.write(state, to: fileURL)
    }

    func restoreState(_ incoming: TasteState, merge: Bool) {
        pendingSave?.cancel()
        if merge {
            var merged = state.artists
            for (key, incomingEvidence) in incoming.artists {
                if var existing = merged[key] {
                    existing.history = max(existing.history, incomingEvidence.history)
                    existing.negative = max(existing.negative, incomingEvidence.negative)
                    if abs(incomingEvidence.explicit) > abs(existing.explicit) {
                        existing.explicit = incomingEvidence.explicit
                    }
                    existing.updated = max(existing.updated, incomingEvidence.updated)
                    merged[key] = existing
                } else {
                    merged[key] = incomingEvidence
                }
            }
            state.artists = merged
            state.eventsSeen = max(state.eventsSeen, incoming.eventsSeen)
            trim()
        } else {
            state = incoming
            trim()
        }
        revision += 1
        cachedVectors = nil
        Self.write(state, to: fileURL)
    }

    private nonisolated static func write(_ state: TasteState, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
