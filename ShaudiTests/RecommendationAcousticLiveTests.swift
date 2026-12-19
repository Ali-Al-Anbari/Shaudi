import Darwin
import Foundation
import XCTest
@testable import Shaudi

// Opt-in physical-device validation of acoustic enrichment against the live services:
//
//   TEST_RUNNER_SHAUDI_LIVE_BENCH=1 xcodebuild test -only-testing:ShaudiTests/RecommendationAcousticLiveTests ...
//
// For the 30 benchmark seeds it builds the real Radio shortlist, enriches it through the real
// Deezer and ReccoBeats services, then measures coverage per cohort, identity accuracy (the recording
// Deezer identified is checked against ReccoBeats' own catalogue entry for that ISRC, an independent source),
// cache behaviour, request and byte counts, CPU and memory, and what the signal does to Radio ranking time.

private func cpuSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
    return seconds(usage.ru_utime) + seconds(usage.ru_stime)
}

private func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
    return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : .nan
}

private func percentile(_ values: [Double], _ p: Double) -> Double {
    guard !values.isEmpty else { return .nan }
    let sorted = values.sorted()
    return sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p))]
}

/// Counts what the services send and receive.
private final class WireTap: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var requests = 0
    nonisolated(unsafe) static var bytes = 0
    nonisolated(unsafe) static var paths: [String: Int] = [:]
    nonisolated(unsafe) static var latencies: [Double] = []
    private var inFlight: URLSessionDataTask?
    private static let lock = NSLock()
    static let inner: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.allowsConstrainedNetworkAccess = false
        configuration.timeoutIntervalForRequest = 8
        return URLSession(configuration: configuration)
    }()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let started = Date()
        inFlight = Self.inner.dataTask(with: request) { data, response, error in
            Self.lock.lock()
            Self.requests += 1
            Self.bytes += data?.count ?? 0
            Self.paths[(self.request.url?.host ?? "?") + (self.request.url?.path ?? ""), default: 0] += 1
            Self.latencies.append(Date().timeIntervalSince(started) * 1000)
            Self.lock.unlock()
            if let response { self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
            if let data { self.client?.urlProtocol(self, didLoad: data) }
            if let error { self.client?.urlProtocol(self, didFailWithError: error) } else { self.client?.urlProtocolDidFinishLoading(self) }
        }
        inFlight?.resume()
    }
    override func stopLoading() { inFlight?.cancel() }
    static func reset() { lock.lock(); requests = 0; bytes = 0; paths = [:]; latencies = []; lock.unlock() }
}

@MainActor
final class RecommendationAcousticLiveTests: XCTestCase {
    private static let seeds: [(cohort: String, artist: String, title: String)] = [
        ("mainstream_western", "Lil Uzi Vert", "Silly Watch"), ("mainstream_western", "Playboi Carti", "R.I.P."),
        ("mainstream_western", "Queen", "Bohemian Rhapsody"), ("mainstream_western", "Radiohead", "True Love Waits"),
        ("mainstream_western", "Frank Ocean", "Nights"), ("mainstream_western", "The Weeknd", "After Hours"),
        ("arabic_mena", "Fairuz", "Kifak Inta"), ("arabic_mena", "فيروز", "سألوني الناس"),
        ("arabic_mena", "Amr Diab", "Tamally Maak"), ("arabic_mena", "Mashrou' Leila", "Shim El Yasmine"),
        ("arabic_mena", "Cairokee", "Ya El Midan"), ("arabic_mena", "Wegz", "El Bakht"),
        ("international", "Hikaru Utada", "First Love"), ("international", "Lamp", "Yume Utsutsu"),
        ("international", "Burna Boy", "Last Last"), ("international", "Bad Bunny", "Tití Me Preguntó"),
        ("international", "Altın Gün", "Goca Dünya"), ("international", "Stromae", "Alors on danse"),
        ("recent_2024_2026", "Kendrick Lamar", "Not Like Us"), ("recent_2024_2026", "Charli XCX", "360"),
        ("recent_2024_2026", "Billie Eilish", "BIRDS OF A FEATHER"), ("recent_2024_2026", "Chappell Roan", "Good Luck, Babe!"),
        ("recent_2024_2026", "Bad Bunny", "DtMF"), ("recent_2024_2026", "Playboi Carti", "EVILJ0RDAN"),
        ("niche_underground", "Shabjdeed", "Inn Ann"), ("niche_underground", "Saint Levant", "Very Few Friends"),
        ("niche_underground", "Oklou", "family and friends"), ("niche_underground", "Mk.gee", "Alesis"),
        ("niche_underground", "Khruangbin", "Time (You and I)"), ("niche_underground", "Omar Souleyman", "Warni Warni")
    ]

    private func attach(_ object: Any, name: String) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        print("[acoustic-live] \(name) \(String(decoding: data, as: UTF8.self))")
    }

    /// ReccoBeats' own catalogue entry for an ISRC, used only to audit identity.
    private func catalogueEntries(_ isrcs: [String]) async -> [String: [(title: String, artists: [String])]] {
        var out: [String: [(String, [String])]] = [:]
        for chunk in stride(from: 0, to: isrcs.count, by: 40).map({ Array(isrcs[$0..<min($0 + 40, isrcs.count)]) }) {
            var components = URLComponents(string: "https://api.reccobeats.com/v1/track")!
            components.queryItems = [URLQueryItem(name: "ids", value: chunk.joined(separator: ","))]
            guard let (data, _) = try? await WireTap.inner.data(from: components.url!),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let content = object["content"] as? [[String: Any]] else { continue }
            for row in content {
                guard let code = (row["isrc"] as? String)?.uppercased(), let title = row["trackTitle"] as? String else { continue }
                let artists = (row["artists"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
                out[code, default: []].append((title, artists))
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return out
    }

    func testLiveCoverageIdentityAndRankingEffect() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHAUDI_LIVE_BENCH"] == "1", "Opt-in live benchmark; set SHAUDI_LIVE_BENCH=1")
        let only = ProcessInfo.processInfo.environment["SHAUDI_LIVE_BENCH_ONLY"].map { Set($0.split(separator: ",").compactMap { Int($0) }) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("acoustic-live-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Both services go through the same counting session.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WireTap.self]
        configuration.allowsConstrainedNetworkAccess = false
        let session = URLSession(configuration: configuration)
        var cfg = AcousticFeatureService.Configuration()
        cfg.lookupsPerPass = 13; cfg.requestsPerHour = 100_000
        let cacheFile = root.appendingPathComponent("acoustic.json")
        let service = AcousticFeatureService(
            fileURL: cacheFile,
            resolver: DeezerAcousticIdentityResolver(client: DeezerRecommendationClient(session: session, guardrail: DeezerRequestGuard())),
            provider: ReccoBeatsAcousticProvider(session: session),
            gate: { true }, configuration: cfg
        )

        var services = RecommendationEngineServices.live()
        services.fatigue = { $0.map { _ in (0, 0) } }
        var rows: [[String: Any]] = []
        var cohorts: [String: (candidates: Int, identified: Int, withFeatures: Int, seedHit: Int, seeds: Int)] = [:]
        let cpuStart = cpuSeconds(), memoryStart = footprintMB(), wallStart = Date()
        WireTap.reset()
        var passMilliseconds: [Double] = []

        for (index, seed) in Self.seeds.enumerated() where only?.contains(index) ?? true {
            let cache = RecommendationChannelCache(fileURL: root.appendingPathComponent("pool-\(index).json"))
            var hybridOff = RecommendationHybridProvider(); hybridOff.mode = { .off }
            let plain = RecommendationEngine(services: services, cache: cache, budget: 6, hybrid: hybridOff, acoustic: nil)
            let tracks = (try? await plain.candidates(artist: seed.artist, title: seed.title, limit: 24)) ?? []
            let key = { (a: String, t: String) in SongNormalization.text(a) + "\u{1F}" + SongNormalization.baseTitle(t) }
            let seedItem = AcousticCandidate(key: key(seed.artist, seed.title), artist: seed.artist, title: seed.title)
            let items = tracks.map { AcousticCandidate(key: key($0.artist, $0.title), artist: $0.artist, title: $0.title) }

            var reports: [AcousticEnrichmentReport] = []
            for _ in 0..<3 {
                let started = Date()
                let report = await service.enrich(seed: seedItem, candidates: items)
                reports.append(report)
                if report.requested > 0 { passMilliseconds.append(Date().timeIntervalSince(started) * 1000) }
                if report.skipped == "nothing to look up" || report.skipped == "circuit open" { break }
            }
            let scores = await service.scores(seed: seedItem, candidates: items, weights: .standard)
            let known = scores.count
            var entry = cohorts[seed.cohort] ?? (0, 0, 0, 0, 0)
            entry.candidates += items.count
            entry.withFeatures += known
            entry.identified += reports.reduce(0) { $0 + $1.identitiesResolved }
            entry.seeds += 1
            if known > 0 { entry.seedHit += 1 }
            cohorts[seed.cohort] = entry
            rows.append(["cohort": seed.cohort, "seed": "\(seed.artist) — \(seed.title)", "candidates": items.count, "scored": known,
                         "identified": reports.reduce(0) { $0 + $1.identitiesResolved }, "rejected": reports.reduce(0) { $0 + $1.rejected },
                         "skipped": reports.compactMap(\.skipped)])
            print("[acoustic-live] \(index + 1)/\(Self.seeds.count) \(seed.artist): candidates=\(items.count) scored=\(known)")
        }

        let enrichCPU = cpuSeconds() - cpuStart, enrichWall = Date().timeIntervalSince(wallStart)
        let wire = (requests: WireTap.requests, bytes: WireTap.bytes, paths: WireTap.paths, latencies: WireTap.latencies)

        // Identity audit: what ReccoBeats calls each ISRC we cached, against what we asked for.
        let data = (try? Data(contentsOf: cacheFile)) ?? Data()
        let cache = AcousticFeatureCache.load(from: data)
        let isrcs = Array(Set(cache.entries.values.compactMap { $0.features == nil ? nil : $0.isrc }))
        // Names for each cached key come from the key itself: "artistkey\u{1F}basetitle".
        let catalogue = await catalogueEntries(isrcs)
        var agree = 0, disagree = 0, unauditable = 0
        var mismatches: [String] = []
        for (key, entry) in cache.entries where entry.features != nil {
            guard let code = entry.isrc, let found = catalogue[code] else { unauditable += 1; continue }
            let parts = key.components(separatedBy: "\u{1F}")
            guard parts.count == 2 else { unauditable += 1; continue }
            let match = found.contains { row in
                SongNormalization.baseTitle(row.title) == parts[1] && row.artists.contains { SongNormalization.text($0) == parts[0] }
            }
            if match { agree += 1 } else { disagree += 1; mismatches.append("\(key) → \(code) = \(found.map { "\($0.artists.joined(separator: ", ")) — \($0.title)" }.joined(separator: " | "))") }
        }

        // Ranking: what the signal does to Radio's ranking time, with the cache warm.
        var offMs: [Double] = [], onMs: [Double] = [], overlap: [Double] = [], covered: [Double] = []
        for (index, seed) in Self.seeds.enumerated() where only?.contains(index) ?? true {
            let cache = RecommendationChannelCache(fileURL: root.appendingPathComponent("pool-\(index).json"))
            var hybridOff = RecommendationHybridProvider(); hybridOff.mode = { .off }
            let off = RecommendationEngine(services: services, cache: cache, budget: 6, hybrid: hybridOff, acoustic: nil)
            let acousticProvider = RecommendationAcousticProvider(mode: { .on }, allowsWork: { false }, service: service, weights: .standard)
            let on = RecommendationEngine(services: services, cache: cache, budget: 6, hybrid: hybridOff, acoustic: acousticProvider)
            var t = Date(); let a = (try? await off.candidates(artist: seed.artist, title: seed.title)) ?? []; offMs.append(Date().timeIntervalSince(t) * 1000)
            t = Date(); let b = (try? await on.candidates(artist: seed.artist, title: seed.title)) ?? []; onMs.append(Date().timeIntervalSince(t) * 1000)
            let topA = Set(a.prefix(10).map { SongNormalization.text($0.artist) + $0.title }), topB = Set(b.prefix(10).map { SongNormalization.text($0.artist) + $0.title })
            if !topA.isEmpty { overlap.append(Double(topA.intersection(topB).count)) }
            covered.append(Double(b.count))
        }

        var report: [String: Any] = [:]
        report["cohorts"] = cohorts.mapValues { v -> [String: Any] in
            ["seeds": v.seeds, "seeds_with_signal": v.seedHit, "candidates": v.candidates, "with_features": v.withFeatures,
             "coverage": v.candidates == 0 ? 0 : Double(v.withFeatures) / Double(v.candidates)]
        }
        let totalCandidates = cohorts.values.reduce(0) { $0 + $1.candidates }, totalFeatures = cohorts.values.reduce(0) { $0 + $1.withFeatures }
        report["overall_coverage"] = totalCandidates == 0 ? 0 : Double(totalFeatures) / Double(totalCandidates)
        report["identity_audit"] = ["agree": agree, "disagree": disagree, "unauditable": unauditable,
                                    "accuracy": (agree + disagree) == 0 ? 0 : Double(agree) / Double(agree + disagree), "mismatches": mismatches]
        report["wire"] = ["requests": wire.requests, "bytes": wire.bytes, "by_endpoint": wire.paths,
                          "latency_ms": ["median": percentile(wire.latencies, 0.5), "p95": percentile(wire.latencies, 0.95)]]
        report["pass_ms"] = ["median": percentile(passMilliseconds, 0.5), "p95": percentile(passMilliseconds, 0.95), "passes": passMilliseconds.count]
        report["cpu"] = ["seconds": enrichCPU, "wall_seconds": enrichWall, "avg_cores": enrichCPU / max(enrichWall, 0.001)]
        report["memory_mb"] = ["start": memoryStart, "end": footprintMB()]
        report["cache"] = ["entries": cache.entries.count, "with_features": cache.entries.values.filter { $0.features != nil }.count, "file_bytes": data.count]
        report["ranking_ms"] = ["off_median": percentile(offMs, 0.5), "off_p95": percentile(offMs, 0.95), "on_median": percentile(onMs, 0.5), "on_p95": percentile(onMs, 0.95),
                                "top10_overlap_mean": overlap.isEmpty ? 0 : overlap.reduce(0, +) / Double(overlap.count)]
        report["forbidden_endpoints_called"] = wire.paths.keys.filter { $0.contains("recommendation") || $0.contains("analysis") }
        report["seeds"] = rows
        try attach(report, name: "acoustic-live.json")
    }
}
