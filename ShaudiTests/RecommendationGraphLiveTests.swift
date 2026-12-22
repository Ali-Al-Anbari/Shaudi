import Darwin
import Foundation
import XCTest
@testable import Shaudi

// Opt-in physical-device comparison of the four Radio engines on the 30 benchmark seeds:
//
//   TEST_RUNNER_SHAUDI_LIVE_BENCH=1 xcodebuild test -only-testing:ShaudiTests/RecommendationGraphLiveTests ...
//
//   A  existing engine        live providers only
//   B  artist-only hybrid     A + artist ALS signal
//   C  graph-enhanced hybrid  B + recording graph candidates
//   D  combined               C + acoustic similarity (features pre-fetched through the real services)
//
// Live pools are fetched once per seed and cached, so every engine ranks the same candidates and the
// comparison isolates what each signal does. Everything printed here is objective (coverage, diversity,
// duplicates, identity checks, latency, CPU, memory); whether the lists sound better is not measured.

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

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    // Works around the Swift 6.3 optimiser crash also seen in PlaybackManager's WeakReference.
    @inline(never) deinit {}
    func add(_ item: T) { lock.lock(); items.append(item); lock.unlock() }
    var all: [T] { lock.lock(); defer { lock.unlock() }; return items }
    func clear() { lock.lock(); items = []; lock.unlock() }
}

@MainActor
final class RecommendationGraphLiveTests: XCTestCase {
    private struct Metrics {
        var lists = 0, items = 0, graphItems = 0, graphOnlyItems = 0
        var uniqueArtists = 0.0, topArtistShare = 0.0, seedArtistItems = 0, duplicateSongs = 0, seedEditions = 0
        var sameArtistBackToBack = 0, short = 0, overlapWithA = 0.0, overlapLists = 0
        var seedTop5SameArtist = 0
    }

    func testFourEngineComparison() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHAUDI_LIVE_BENCH"] == "1", "Opt-in live benchmark; set SHAUDI_LIVE_BENCH=1")
        let only = ProcessInfo.processInfo.environment["SHAUDI_LIVE_BENCH_ONLY"].map { Set($0.split(separator: ",").compactMap { Int($0) }) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("graph-live-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var report: [String: Any] = [:]

        // Install both models from the app bundle, as a user's device does.
        let memoryBefore = footprintMB(), cpuBeforeInstall = cpuSeconds()
        let resources = Bundle.main.resourceURL
        let artistManager = RecommendationBundleManager(root: root.appendingPathComponent("artist"), environment: .init(allowsHeavyWork: { true }, bundledResources: resources))
        _ = await artistManager.installBundledModelIfNeeded()
        let graphManager = RecommendationGraphManager(root: root.appendingPathComponent("graph"), environment: .init(allowsHeavyWork: { true }, bundledResources: resources))
        let installStart = Date()
        let installOutcome = await graphManager.installBundledGraphIfNeeded()
        report["graph_install"] = ["outcome": "\(installOutcome)", "seconds": Date().timeIntervalSince(installStart), "cpu_seconds": cpuSeconds() - cpuBeforeInstall]
        let artistBundle = await artistManager.activeBundle()
        let artistModel = try XCTUnwrap(artistBundle)
        let openStart = Date()
        let activeGraph = await graphManager.activeGraph()
        let graph = try XCTUnwrap(activeGraph)
        report["graph_open_ms"] = Date().timeIntervalSince(openStart) * 1000
        report["graph_disk_mb"] = Double(await graphManager.diskUsage()) / 1_048_576
        report["memory_mb"] = ["before_models": memoryBefore, "after_open": footprintMB()]

        // Providers.
        var services = RecommendationEngineServices.live()
        services.fatigue = { $0.map { _ in (0, 0) } }
        var hybrid = RecommendationHybridProvider()
        hybrid.mode = { .hybrid }; hybrid.bundle = { artistModel }; hybrid.taste = { nil }; hybrid.allowsWork = { true }; hybrid.personal = false
        var off = RecommendationHybridProvider(); off.mode = { .off }
        let graphReports = Box<RecommendationGraphReport>()
        var graphProvider = RecommendationGraphProvider()
        graphProvider.mode = { .on }; graphProvider.allowsWork = { true }; graphProvider.graph = { graph }; graphProvider.artistBundle = { artistModel }
        graphProvider.report = { graphReports.add($0) }

        let acousticFile = root.appendingPathComponent("acoustic.json")
        var cfg = AcousticFeatureService.Configuration(); cfg.lookupsPerPass = 13; cfg.requestsPerHour = 100_000
        let acousticService = AcousticFeatureService(
            fileURL: acousticFile,
            resolver: DeezerAcousticIdentityResolver(client: DeezerRecommendationClient(session: .shared, guardrail: DeezerRequestGuard())),
            provider: ReccoBeatsAcousticProvider(session: .shared), gate: { true }, configuration: cfg
        )
        let acousticProvider = RecommendationAcousticProvider(mode: { .on }, allowsWork: { false }, service: acousticService, weights: .standard)

        let names = ["A_existing", "B_artist_hybrid", "C_graph_hybrid", "D_combined"]
        func engine(_ name: String, cache: RecommendationChannelCache) -> RecommendationEngine {
            switch name {
            case "A_existing": return RecommendationEngine(services: services, cache: cache, budget: 6, hybrid: off, acoustic: nil, graph: nil)
            case "B_artist_hybrid": return RecommendationEngine(services: services, cache: cache, budget: 6, hybrid: hybrid, acoustic: nil, graph: nil)
            case "C_graph_hybrid": return RecommendationEngine(services: services, cache: cache, budget: 6, hybrid: hybrid, acoustic: nil, graph: graphProvider)
            default: return RecommendationEngine(services: services, cache: cache, budget: 6, hybrid: hybrid, acoustic: acousticProvider, graph: graphProvider)
            }
        }

        var metrics = Dictionary(uniqueKeysWithValues: names.map { ($0, Metrics()) })
        var latency: [String: [Double]] = Dictionary(uniqueKeysWithValues: names.map { ($0, []) })
        var cpu: [String: Double] = Dictionary(uniqueKeysWithValues: names.map { ($0, 0) })
        var graphSeedFound: [String: (seeds: Int, found: Int, identityOK: Int)] = [:]
        var seedRows: [[String: Any]] = []
        var examples: [String: [String]] = [:]

        for (index, seed) in RecommendationAcousticLiveTests.seeds.enumerated() where only?.contains(index) ?? true {
            let cache = RecommendationChannelCache(fileURL: root.appendingPathComponent("pool-\(index).json"))
            // Warm the live pool once (network), then rank from the cache.
            let warm = (try? await engine("A_existing", cache: cache).candidates(artist: seed.artist, title: seed.title, limit: 24)) ?? []
            guard !warm.isEmpty else { print("[graph-live] \(index + 1) \(seed.artist): empty live pool"); continue }

            // Acoustic features for the candidates the graph engine would show, fetched through the real services.
            let graphList = (try? await engine("C_graph_hybrid", cache: cache).candidates(artist: seed.artist, title: seed.title, limit: 24)) ?? []
            let key = { (a: String, t: String) in SongNormalization.text(a) + "\u{1F}" + SongNormalization.baseTitle(t) }
            let items = (graphList + warm).map { AcousticCandidate(key: key($0.artist, $0.title), artist: $0.artist, title: $0.title) }
            for _ in 0..<2 { _ = await acousticService.enrich(seed: AcousticCandidate(key: key(seed.artist, seed.title), artist: seed.artist, title: seed.title), candidates: items) }

            // Graph seed resolution and identity: the recording found must be by the artist that was asked for.
            let names2 = [seed.artist, RecommendationEngine.leadArtist(seed.artist)]
            var cohortStat = graphSeedFound[seed.cohort] ?? (0, 0, 0)
            cohortStat.seeds += 1
            if let row = graph.row(artistNames: names2, title: seed.title), let recording = graph.hydrate(rows: [row]).first {
                cohortStat.found += 1
                if SongNormalization.text(recording.artist) == SongNormalization.text(seed.artist)
                    || SongNormalization.text(recording.artist) == SongNormalization.text(RecommendationEngine.leadArtist(seed.artist)),
                   GraphTitle.key(recording.title) == GraphTitle.key(seed.title) { cohortStat.identityOK += 1 }
            }
            graphSeedFound[seed.cohort] = cohortStat

            var topA = Set<String>()
            var row: [String: Any] = ["cohort": seed.cohort, "seed": "\(seed.artist) — \(seed.title)"]
            for name in names {
                let target = engine(name, cache: cache)
                var list: [LastFMSimilarTrack] = []
                graphReports.clear()
                let cpuStart = cpuSeconds()
                for repeatIndex in 0..<5 {
                    let t = Date()
                    let result = (try? await target.candidates(artist: seed.artist, title: seed.title, limit: 24)) ?? []
                    latency[name]!.append(Date().timeIntervalSince(t) * 1000)
                    if repeatIndex == 0 { list = result }
                }
                cpu[name]! += cpuSeconds() - cpuStart

                var m = metrics[name]!
                m.lists += 1
                m.items += list.count
                if list.count < 15 { m.short += 1 }
                let artistKeys = list.map { RecommendationEngine.leadArtistKey($0.artist) }
                m.uniqueArtists += Double(Set(artistKeys).count)
                m.topArtistShare += Double(Dictionary(grouping: artistKeys, by: { $0 }).values.map(\.count).max() ?? 0) / Double(max(list.count, 1))
                let seedKeys = [SongNormalization.text(seed.artist), RecommendationEngine.leadArtistKey(seed.artist)]
                func ofSeed(_ track: LastFMSimilarTrack) -> Bool { RecommendationGraphSelector.isSeedCredit(track.artist, seedKeys: seedKeys) }
                m.seedArtistItems += list.filter(ofSeed).count
                m.seedTop5SameArtist += list.prefix(5).filter(ofSeed).count
                var seen = Set<String>()
                for track in list where !seen.insert(GraphTitle.songKey(artist: track.artist, title: track.title)).inserted {
                    m.duplicateSongs += 1
                    let twins = list.filter { GraphTitle.songKey(artist: $0.artist, title: $0.title) == GraphTitle.songKey(artist: track.artist, title: track.title) }
                    row["\(name)_duplicate"] = twins.map { "\($0.artist) — \($0.title) \($0.features?.channels ?? [])" }
                }
                for (a, b) in zip(list, list.dropFirst()) where RecommendationEngine.leadArtistKey(a.artist) == RecommendationEngine.leadArtistKey(b.artist) {
                    row["\(name)_adjacent"] = ["\(a.artist) — \(a.title)", "\(b.artist) — \(b.title)"]
                }
                m.seedEditions += list.filter { ofSeed($0) && GraphTitle.key($0.title) == GraphTitle.key(seed.title) }.count
                for pair in zip(artistKeys, artistKeys.dropFirst()) where pair.0 == pair.1 { m.sameArtistBackToBack += 1 }
                let graphTagged = list.filter { $0.features?.channels.contains("rec_graph") == true }
                m.graphItems += graphTagged.count
                m.graphOnlyItems += graphTagged.filter { $0.features?.channels == ["rec_graph"] }.count
                let top = Set(list.prefix(10).map { SongNormalization.text($0.artist) + "|" + GraphTitle.key($0.title) })
                if name == "A_existing" { topA = top } else if !topA.isEmpty { m.overlapWithA += Double(topA.intersection(top).count); m.overlapLists += 1 }
                metrics[name] = m
                row[name] = ["count": list.count, "graph": graphTagged.count, "top5": list.prefix(5).map { "\($0.artist) — \($0.title)" }]
                if index % 5 == 0 { examples["\(seed.artist) — \(seed.title) [\(name)]", default: []] = list.prefix(8).map { "\($0.artist) — \($0.title)" } }
            }
            seedRows.append(row)
            print("[graph-live] \(index + 1)/\(RecommendationAcousticLiveTests.seeds.count) \(seed.artist): " + names.map { "\($0.prefix(1))=\((row[$0] as? [String: Any])?["count"] ?? 0)/g\((row[$0] as? [String: Any])?["graph"] ?? 0)" }.joined(separator: " "))
        }

        var variants: [String: Any] = [:]
        for name in names {
            let m = metrics[name]!, n = Double(max(m.lists, 1))
            variants[name] = [
                "lists": m.lists, "avg_items": Double(m.items) / n, "lists_under_15": m.short,
                "avg_unique_artists": m.uniqueArtists / n, "avg_top_artist_share": m.topArtistShare / n,
                "seed_artist_items": m.seedArtistItems, "seed_artist_items_in_top5": m.seedTop5SameArtist,
                "duplicate_songs": m.duplicateSongs, "seed_editions": m.seedEditions, "back_to_back_same_artist": m.sameArtistBackToBack,
                "graph_items": m.graphItems, "graph_only_items": m.graphOnlyItems,
                "avg_top10_overlap_with_A": m.overlapLists == 0 ? 0 : m.overlapWithA / Double(m.overlapLists),
                "ranking_ms": ["median": percentile(latency[name]!, 0.5), "p95": percentile(latency[name]!, 0.95), "runs": latency[name]!.count],
                "cpu_seconds_total": cpu[name]!
            ]
        }
        report["variants"] = variants
        report["graph_seed_resolution"] = graphSeedFound.mapValues { ["seeds": $0.seeds, "found": $0.found, "identity_ok": $0.identityOK] }
        let graphMs = graphReports.all.map(\.milliseconds)
        report["graph_provider_ms_last_seed"] = ["median": percentile(graphMs, 0.5), "max": graphMs.max() ?? 0]
        report["memory_end_mb"] = footprintMB()
        report["examples"] = examples
        report["seeds"] = seedRows
        let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "graph-live.json"; attachment.lifetime = .keepAlways; add(attachment)
        print("[graph-live] report \(String(decoding: data, as: UTF8.self))")
    }
}
