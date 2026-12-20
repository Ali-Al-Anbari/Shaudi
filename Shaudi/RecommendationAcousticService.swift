//
//  RecommendationAcousticService.swift
//  Shaudi
//

import Foundation

// Identity, the ReccoBeats provider, the bounded cache, the circuit breaker and the background service.
// See RecommendationAcoustic.swift for what acoustic intelligence is allowed to do.

// MARK: - Identity

/// Turns a candidate's name into an ISRC, the identifier ReccoBeats accepts. Deezer's track search returns
/// the ISRC with each hit; a hit only counts if both the artist and the title agree and neither side is a
/// live, remix or otherwise different version. Anything doubtful stays unresolved, because a feature
/// vector for the wrong recording is worse than none.
nonisolated enum AcousticIdentity {
    static func normalizedISRC(_ value: String?) -> String? {
        guard let value else { return nil }
        let code = value.uppercased().replacingOccurrences(of: "-", with: "")
        guard code.range(of: "^[A-Z]{2}[A-Z0-9]{3}[0-9]{7}$", options: .regularExpression) != nil else { return nil }
        return code
    }

    static func isrc(in rows: [[String: Any]], artist: String, title: String) -> String? {
        let artistKey = SongNormalization.text(artist)
        let titleKey = SongNormalization.text(title)
        let baseKey = SongNormalization.baseTitle(title)
        guard !artistKey.isEmpty, !baseKey.isEmpty else { return nil }
        let wantsVersion = SongNormalization.containsVersionMarker(titleKey)
        var best: (code: String, rank: Int)?
        for row in rows {
            guard let rowTitle = row["title"] as? String,
                  let rowArtist = (row["artist"] as? [String: Any])?["name"] as? String,
                  let code = normalizedISRC(row["isrc"] as? String),
                  SongNormalization.text(rowArtist) == artistKey,
                  SongNormalization.baseTitle(rowTitle) == baseKey else { continue }
            let rowFull = SongNormalization.text([rowTitle, row["title_version"] as? String].compactMap { $0 }.joined(separator: " "))
            let hasVersion = SongNormalization.containsVersionMarker(rowFull)
            guard hasVersion == wantsVersion, !wantsVersion || rowFull == titleKey else { continue }
            let rank = row["rank"] as? Int ?? 0
            if best == nil || rank > best!.rank { best = (code, rank) }
        }
        return best?.code
    }
}

nonisolated protocol AcousticIdentityResolving: Sendable {
    /// The ISRC of the recording, or nil when it cannot be established with confidence.
    func isrc(artist: String, title: String) async throws -> String?
}

nonisolated struct DeezerAcousticIdentityResolver: AcousticIdentityResolving {
    var client = DeezerRecommendationClient()
    func isrc(artist: String, title: String) async throws -> String? {
        try await client.isrc(artist: artist, title: title)
    }
}

// MARK: - Provider

nonisolated enum AcousticProviderError: Error, Equatable {
    case rateLimited(retryAfter: TimeInterval?)
    case unavailable
    case malformed
}

nonisolated protocol AcousticFeatureProviding: Sendable {
    /// At most `AcousticFeatureService.maxBatch` distinct ISRCs per call. Rows come back unvalidated.
    func features(isrcs: [String]) async throws -> [RawAcousticFeatures]
}

/// `GET https://api.reccobeats.com/v1/audio-features?ids=<ISRC,ISRC,...>` and nothing else: no
/// recommendation endpoint (it returns unrelated music) and no analysis endpoint (it uploads audio).
nonisolated struct ReccoBeatsAcousticProvider: AcousticFeatureProviding {
    static let endpoint = "https://api.reccobeats.com/v1/audio-features"
    static let maxBatch = 40
    private static let maxResponseBytes = 1_000_000

    var session: URLSession = RecommendationNetwork.speculativeSession
    var timeout: TimeInterval = 3.5

    func features(isrcs: [String]) async throws -> [RawAcousticFeatures] {
        let ids = Array(NSOrderedSet(array: isrcs.compactMap(AcousticIdentity.normalizedISRC))) as! [String]
        guard !ids.isEmpty, ids.count <= Self.maxBatch else { throw AcousticProviderError.malformed }
        var components = URLComponents(string: Self.endpoint)!
        components.queryItems = [URLQueryItem(name: "ids", value: ids.joined(separator: ","))]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = timeout
        request.setValue(RecommendationProviderUserAgent.value, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            throw AcousticProviderError.unavailable
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw AcousticProviderError.malformed }
        switch http.statusCode {
        case 200: break
        case 400, 404: return []     // none of these recordings are known: not a service failure
        case 429: throw AcousticProviderError.rateLimited(retryAfter: http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init))
        default: throw AcousticProviderError.unavailable
        }
        guard data.count <= Self.maxResponseBytes,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = object["content"] as? [[String: Any]] else { throw AcousticProviderError.malformed }
        return content.compactMap { row in
            guard let isrc = AcousticIdentity.normalizedISRC(row["isrc"] as? String) else { return nil }
            var values: [String: Double] = [:]
            for field in AcousticValidator.fields { if let number = row[field] as? NSNumber { values[field] = number.doubleValue } }
            return RawAcousticFeatures(isrc: isrc, values: values)
        }
    }
}

// MARK: - Cache

/// Thirty days for a recording with features, three for one that has none (new releases appear later),
/// and never more than 2 MB on disk: the oldest entries go first.
nonisolated struct AcousticFeatureCache: Sendable {
    struct Entry: Codable, Sendable, Equatable {
        var isrc: String?
        var features: AcousticFeatures?
        var at: TimeInterval
        enum CodingKeys: String, CodingKey { case isrc = "i", features = "f", at }
    }

    static let timeToLive: TimeInterval = 30 * 86_400
    static let negativeTimeToLive: TimeInterval = 3 * 86_400
    static let byteLimit = 2_000_000

    var entries: [String: Entry] = [:]

    func isFresh(_ entry: Entry, now: Date) -> Bool {
        now.timeIntervalSince1970 - entry.at < (entry.features == nil ? Self.negativeTimeToLive : Self.timeToLive)
    }

    func features(for key: String, now: Date) -> AcousticFeatures? {
        guard let entry = entries[key], isFresh(entry, now: now) else { return nil }
        return entry.features
    }

    func knows(_ key: String, now: Date) -> Bool {
        entries[key].map { isFresh($0, now: now) } ?? false
    }

    mutating func store(_ key: String, isrc: String?, features: AcousticFeatures?, now: Date) {
        entries[key] = Entry(isrc: isrc, features: features, at: now.timeIntervalSince1970)
    }

    /// Drops expired entries, then the oldest ones until the encoded file fits.
    mutating func encoded(now: Date) -> Data? {
        entries = entries.filter { isFresh($0.value, now: now) }
        let encoder = JSONEncoder()
        while true {
            guard let data = try? encoder.encode(entries) else { return nil }
            if data.count <= Self.byteLimit { return data }
            let drop = max(entries.count / 10, 1)
            for key in entries.sorted(by: { $0.value.at < $1.value.at }).prefix(drop).map(\.key) { entries[key] = nil }
        }
    }

    /// A damaged or oversized file is ignored: the cache is only ever a convenience.
    static func load(from data: Data) -> AcousticFeatureCache {
        guard data.count <= byteLimit * 2, let entries = try? JSONDecoder().decode([String: Entry].self, from: data) else { return .init() }
        return AcousticFeatureCache(entries: entries)
    }
}

// MARK: - Circuit breaker

nonisolated struct AcousticCircuitBreaker: Sendable {
    static let cooldown: TimeInterval = 15 * 60
    private(set) var openUntil = Date.distantPast

    func isOpen(now: Date) -> Bool { now < openUntil }

    /// Rate limits, server errors and timeouts all stop acoustic requests for fifteen minutes
    /// (longer if the service asks for longer).
    mutating func trip(now: Date, retryAfter: TimeInterval? = nil) {
        openUntil = now.addingTimeInterval(max(Self.cooldown, retryAfter ?? 0))
    }
}

// MARK: - Service

nonisolated struct AcousticCandidate: Sendable, Equatable {
    let key: String       // RecommendationPoolEntry.songKey
    let artist: String
    let title: String
}

nonisolated struct AcousticEnrichmentReport: Sendable, Equatable {
    var requested = 0
    var identitiesResolved = 0
    var identityRequests = 0
    var featureRequests = 0
    var withFeatures = 0
    var rejected = 0
    var skipped: String?
}

actor AcousticFeatureService {
    static let shared = AcousticFeatureService()
    static let maxBatch = ReccoBeatsAcousticProvider.maxBatch

    struct Configuration: Sendable {
        /// Unknown recordings looked up per pass on Wi-Fi; the rest wait for the next one.
        var lookupsPerPass = 12
        /// Reduced lookup budget per pass on cellular/expensive networks to save data without disabling acoustic intelligence.
        var cellularLookupsPerPass = 4
        /// Concurrent identity lookups (Deezer is also spaced by its own guard).
        var identityConcurrency = 3
        /// Requests of every kind allowed per rolling hour.
        var requestsPerHour = 90
        /// How long a pass waits for playback to leave a delicate moment before giving up.
        var quietWait: TimeInterval = 30
        var quietPoll: TimeInterval = 0.5
    }

    private let fileURL: URL?
    private let resolver: any AcousticIdentityResolving
    private let provider: any AcousticFeatureProviding
    private let gate: @Sendable () -> Bool
    private let isCellular: @Sendable () -> Bool
    private let now: @Sendable () -> Date
    private let configuration: Configuration
    private var cache = AcousticFeatureCache()
    private var loaded = false
    private var breaker = AcousticCircuitBreaker()
    private var requestTimes: [Date] = []
    private var running = false

    init(
        fileURL: URL? = AcousticFeatureService.defaultFileURL,
        resolver: any AcousticIdentityResolving = DeezerAcousticIdentityResolver(),
        provider: any AcousticFeatureProviding = ReccoBeatsAcousticProvider(),
        gate: @escaping @Sendable () -> Bool = {
            RecommendationResourcePolicy.current.allowsOptionalChannels
                && !RecommendationPlaybackActivity.isAudioCritical
                && RecommendationNetworkConditions.current.allowsOptionalNetwork
        },
        isCellular: @escaping @Sendable () -> Bool = {
            RecommendationNetworkConditions.current.isCellularOrExpensive
        },
        now: @escaping @Sendable () -> Date = { Date() },
        configuration: Configuration = .init()
    ) {
        self.fileURL = fileURL
        self.resolver = resolver
        self.provider = provider
        self.gate = gate
        self.isCellular = isCellular
        self.now = now
        self.configuration = configuration
    }

    nonisolated static let defaultFileURL: URL? = {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Shaudi/Recommendations/acoustic-cache.json")
    }()

    // MARK: Reading (memory only, never the network)

    /// Reads the cache from disk once. Called from launch so the first Radio pass does not pay for it.
    func warm() {
        guard !loaded else { return }
        loaded = true
        if let fileURL, let data = try? Data(contentsOf: fileURL) { cache = .load(from: data) }
    }

    /// Scores for the candidates that already have features. Empty (neutral) until the cache is warm.
    func scores(seed: AcousticCandidate, candidates: [AcousticCandidate], weights: AcousticWeights) -> [String: Double] {
        guard loaded, weights != .disabled else { return [:] }
        let date = now()
        var known: [String: AcousticFeatures] = [:]
        for candidate in candidates { if let f = cache.features(for: candidate.key, now: date) { known[candidate.key] = f } }
        let result = AcousticSimilarity.scores(seed: cache.features(for: seed.key, now: date), candidates: known)
        return result.mapValues { $0.weighted(weights) }
    }

    func cachedISRC(for key: String) -> String? {
        guard loaded, let entry = cache.entries[key], cache.isFresh(entry, now: now()) else { return nil }
        return entry.isrc
    }

    var cachedCount: Int { cache.entries.count }
    var isBreakerOpen: Bool { breaker.isOpen(now: now()) }

    func clear() {
        cache = .init()
        if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
    }

    // MARK: Enrichment

    /// Fire-and-forget: returns at once and does its work at utility priority, after playback has settled.
    nonisolated func scheduleEnrichment(seed: AcousticCandidate, candidates: [AcousticCandidate]) {
        Task.detached(priority: .utility) { [self] in
            _ = await enrich(seed: seed, candidates: candidates)
        }
    }

    /// Finds features for the seed and the first unknown candidates: one identity lookup each, then a
    /// single batched feature request. Stops quietly at the first sign that it should not be running.
    @discardableResult
    func enrich(seed: AcousticCandidate, candidates: [AcousticCandidate]) async -> AcousticEnrichmentReport {
        var report = AcousticEnrichmentReport()
        warm()
        guard !running else { report.skipped = "already running"; return report }
        running = true
        defer { running = false }
        guard !breaker.isOpen(now: now()) else { report.skipped = "circuit open"; return report }

        let date = now()
        var seen = Set<String>()
        let wanted = ([seed] + candidates).filter { seen.insert($0.key).inserted && !cache.knows($0.key, now: date) }
        let passLimit = isCellular()
            ? min(configuration.lookupsPerPass, configuration.cellularLookupsPerPass)
            : configuration.lookupsPerPass
        let pass = Array(wanted.prefix(passLimit))
        report.requested = pass.count
        guard !pass.isEmpty else { report.skipped = "nothing to look up"; return report }

        guard await waitForQuiet() else { report.skipped = "playback busy"; return report }

        // 1. Identities.
        var isrcByKey: [String: String] = [:]
        var index = 0
        while index < pass.count {
            guard stillAllowed(), !Task.isCancelled else { report.skipped = "stopped"; break }
            guard spendRequests(min(configuration.identityConcurrency, pass.count - index)) else { report.skipped = "hourly budget"; break }
            let chunk = Array(pass[index..<min(index + configuration.identityConcurrency, pass.count)])
            index += chunk.count
            report.identityRequests += chunk.count
            let results = await Self.resolveIdentityChunk(chunk, using: resolver)
            for item in results {
                switch item.outcome {
                case .resolved(let code): isrcByKey[item.key] = code; report.identitiesResolved += 1
                case .missing: cache.store(item.key, isrc: nil, features: nil, now: now())
                case .failed: break      // transient: try again on a later pass
                }
            }
        }
        if Task.isCancelled { persist(); report.skipped = "cancelled"; return report }

        // 2. One batch of features.
        let codes = Array(NSOrderedSet(array: Array(isrcByKey.values))) as! [String]
        if !codes.isEmpty, stillAllowed(), !breaker.isOpen(now: now()) {
            if spendRequests(1) {
                report.featureRequests = 1
                do {
                    let rows = try await provider.features(isrcs: Array(codes.prefix(Self.maxBatch)))
                    let grouped = Dictionary(grouping: rows, by: { $0.isrc })
                    for (key, code) in isrcByKey {
                        if let f = AcousticValidator.consensus(grouped[code] ?? [], expectedISRC: code) {
                            cache.store(key, isrc: code, features: f, now: now()); report.withFeatures += 1
                        } else {
                            if grouped[code] != nil { report.rejected += 1 }
                            cache.store(key, isrc: code, features: nil, now: now())
                        }
                    }
                } catch let error as AcousticProviderError {
                    if case .rateLimited(let after) = error { breaker.trip(now: now(), retryAfter: after) } else { breaker.trip(now: now()) }
                    report.skipped = "provider failed"
                } catch {
                    report.skipped = "cancelled"
                }
            } else { report.skipped = "hourly budget" }
        }
        persist()
        return report
    }

    // MARK: Internals

    private enum IdentityLookupOutcome: Sendable {
        case resolved(String)
        case missing
        case failed
    }

    private struct IdentityLookupResult: Sendable {
        let key: String
        let outcome: IdentityLookupOutcome
    }

    /// Runs outside actor isolation with a concrete Sendable result type so Swift 6.3 Release (-O WMO)
    /// does not miscompile TaskGroup completion inside actor-isolated methods.
    private nonisolated static func resolveIdentityChunk(
        _ chunk: [AcousticCandidate],
        using resolver: any AcousticIdentityResolving
    ) async -> [IdentityLookupResult] {
        await withTaskGroup(of: IdentityLookupResult.self) { group in
            for candidate in chunk {
                group.addTask(priority: .utility) {
                    do {
                        if let code = try await resolver.isrc(artist: candidate.artist, title: candidate.title) {
                            return IdentityLookupResult(key: candidate.key, outcome: .resolved(code))
                        }
                        return IdentityLookupResult(key: candidate.key, outcome: .missing)
                    } catch {
                        return IdentityLookupResult(key: candidate.key, outcome: .failed)
                    }
                }
            }
            var out: [IdentityLookupResult] = []
            out.reserveCapacity(chunk.count)
            for await result in group { out.append(result) }
            return out
        }
    }

    private func stillAllowed() -> Bool { gate() }

    /// Waits (bounded) for playback to leave starting, buffering, seeking and retrying.
    private func waitForQuiet() async -> Bool {
        let deadline = Date().addingTimeInterval(configuration.quietWait)
        while !gate() {
            if Task.isCancelled || Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: UInt64(configuration.quietPoll * 1_000_000_000))
        }
        return true
    }

    private func spendRequests(_ count: Int) -> Bool {
        let date = now()
        requestTimes.removeAll { date.timeIntervalSince($0) > 3600 }
        guard requestTimes.count + count <= configuration.requestsPerHour else { return false }
        requestTimes.append(contentsOf: Array(repeating: date, count: count))
        return true
    }

    private func persist() {
        guard let fileURL, let data = cache.encoded(now: now()) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
        DeviceBackupExclusion.exclude(fileURL)
    }
}
