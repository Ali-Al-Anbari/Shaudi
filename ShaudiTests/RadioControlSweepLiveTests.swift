//
//  RadioControlSweepLiveTests.swift
//  ShaudiTests
//
//  Opt-in, on a physical device, over the network:
//   TEST_RUNNER_SHAUDI_LIVE_BENCH=1 xcodebuild test -only-testing:ShaudiTests/RadioControlSweepLiveTests ...
//
//  Moves each Radio control from 0 to 1 with everything else at Balanced, over the 30 benchmark seeds and the
//  shipped model and graph, and measures what the top 10 does. A control that changes nothing fails.
//

import XCTest
@testable import Shaudi

private func cpuSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000 }
    return seconds(usage.ru_utime) + seconds(usage.ru_stime)
}

private func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
}

private func percentile(_ values: [Double], _ p: Double) -> Double {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    return sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p))]
}

@MainActor
final class RadioControlSweepLiveTests: XCTestCase {
    private struct Measure {
        var providerRank = 0.0, seedSimilarity = 0.0, tasteSimilarity = 0.0, popularity = 0.0, uniqueArtists = 0.0
        var graphShare = 0.0, acoustic = 0.0, overlapWithBalanced = 0.0, milliseconds = 0.0
        var semantic = 0.0, sameArtist = 0.0
        var seeds = 0
    }

    private func attach(_ object: Any, name: String) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        print("[radio-sweep] \(name) \(String(decoding: data, as: UTF8.self))")
    }

    func testEveryControlMovesTheRanking() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHAUDI_LIVE_BENCH"] == "1", "Opt-in live benchmark; set SHAUDI_LIVE_BENCH=1")
        let only = ProcessInfo.processInfo.environment["SHAUDI_LIVE_BENCH_ONLY"].map { Set($0.split(separator: ",").compactMap { Int($0) }) }
        let acousticSeeds = Int(ProcessInfo.processInfo.environment["SHAUDI_SWEEP_ACOUSTIC_SEEDS"] ?? "") ?? 8

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("radio-sweep-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // The shipped artist model and recording graph.
        let manager = RecommendationBundleManager(root: root.appendingPathComponent("model"), environment: .init(allowsHeavyWork: { true }, bundledResources: Bundle.main.resourceURL))
        guard case .installed = await manager.installBundledModelIfNeeded() else { return XCTFail("model not installed") }
        let modelOptional = await manager.activeBundle()
        let model = try XCTUnwrap(modelOptional)
        let graphManager = RecommendationGraphManager(root: root.appendingPathComponent("graph"), environment: .init(allowsHeavyWork: { true }, bundledResources: Bundle.main.resourceURL))
        guard case .installed = await graphManager.installBundledGraphIfNeeded() else { return XCTFail("graph not installed") }
        let graphOptional = await graphManager.activeGraph()
        let graphValue = try XCTUnwrap(graphOptional)

        // A fixed, synthetic listener.
        let persona = ["Fairuz", "Kendrick Lamar", "Radiohead", "Khruangbin", "Wegz", "Frank Ocean", "Queen", "Burna Boy"]
        let taste = RecommendationTasteStore(fileURL: root.appendingPathComponent("taste.json"), bundle: { model })
        await taste.rebuild(from: persona.enumerated().map { index, artist in
            RecommendationListeningEvent(identity: SongIdentity(artist: artist, title: "S\(index)"), listenedDuration: 200, authoritativeDuration: 210,
                startedAt: .now.addingTimeInterval(-Double(index) * 86_400), completionOutcome: .naturalCompletion, confirmedPlay: true, source: .recommendations)
        })
        func unit(_ name: String) -> [Float]? { model.artist(name: name).map { model.unitVector(row: $0.row) } }
        func cosine(_ a: [Float], _ b: [Float]) -> Double { Double(zip(a, b).reduce(0) { $0 + $1.0 * $1.1 }) }
        let personaVectors = persona.compactMap(unit)
        func tasteSimilarity(_ v: [Float]) -> Double { personaVectors.isEmpty ? 0 : personaVectors.map { cosine($0, v) }.reduce(0, +) / Double(personaVectors.count) }

        var hybrid = RecommendationHybridProvider()
        hybrid.mode = { .hybrid }; hybrid.bundle = { model }; hybrid.taste = { await taste.vectors() }; hybrid.allowsWork = { true }
        var graph = RecommendationGraphProvider()
        graph.mode = { .on }; graph.allowsWork = { true }; graph.graph = { graphValue }; graph.artistBundle = { model }

        // ReccoBeats, through the shipped service, for the acoustic control.
        var cfg = AcousticFeatureService.Configuration()
        cfg.lookupsPerPass = 13; cfg.requestsPerHour = 100_000
        let acousticService = AcousticFeatureService(
            fileURL: root.appendingPathComponent("acoustic.json"),
            resolver: DeezerAcousticIdentityResolver(client: DeezerRecommendationClient(guardrail: DeezerRequestGuard())),
            provider: ReccoBeatsAcousticProvider(), gate: { true }, configuration: cfg
        )
        let acoustic = RecommendationAcousticProvider(mode: { .on }, allowsWork: { false }, service: acousticService, weights: .standard)

        var services = RecommendationEngineServices.live()
        services.fatigue = { $0.map { _ in (0, 0) } }
        let key = { (a: String, t: String) in SongNormalization.text(a) + "\u{1F}" + SongNormalization.baseTitle(t) }

        // Warm one live pool per seed so every setting ranks the same candidates.
        struct Prepared { let index: Int; let artist: String; let title: String; let engine: RecommendationEngine; let seedVector: [Float]?; let seedFeatures: RecommendationCandidateFeatures; let poolSize: Int }
        var prepared: [Prepared] = []
        var pureOrder: [Int: [String: Int]] = [:]
        for (index, seed) in RecommendationAcousticLiveTests.seeds.enumerated() where only?.contains(index) ?? true {
            let cache = RecommendationChannelCache(fileURL: root.appendingPathComponent("pool-\(index).json"))
            var hybridOff = RecommendationHybridProvider(); hybridOff.mode = { .off }
            let plain = RecommendationEngine(services: services, cache: cache, budget: 6, hybrid: hybridOff, acoustic: nil, graph: nil)
            guard let pool = try? await plain.candidates(artist: seed.artist, title: seed.title, limit: 40), pool.count >= 10 else { continue }
            pureOrder[index] = Dictionary(pool.enumerated().map { (key($1.artist, $1.title), $0) }, uniquingKeysWith: { a, _ in a })
            if index < acousticSeeds {
                let items = pool.map { AcousticCandidate(key: key($0.artist, $0.title), artist: $0.artist, title: $0.title) }
                let seedItem = AcousticCandidate(key: key(seed.artist, seed.title), artist: seed.artist, title: seed.title)
                for _ in 0..<3 { _ = await acousticService.enrich(seed: seedItem, candidates: items) }
            }
            let cachedData = await cache.value(for: "pool2|" + key(seed.artist, seed.title), allowStale: true)
            let cachedPool = cachedData.flatMap { try? JSONDecoder().decode(RecommendationEngine.CachedPool.self, from: $0) }
            prepared.append(Prepared(
                index: index, artist: seed.artist, title: seed.title,
                engine: RecommendationEngine(services: services, cache: cache, budget: 6, hybrid: hybrid, acoustic: acoustic, graph: graph),
                seedVector: unit(seed.artist), seedFeatures: cachedPool?.seedFeatures ?? .init(), poolSize: cachedPool?.pool.count ?? 0
            ))
            print("[radio-sweep] warmed \(index + 1)/\(RecommendationAcousticLiveTests.seeds.count) \(seed.artist)")
        }
        XCTAssertGreaterThanOrEqual(prepared.count, 10, "too few seeds produced a pool")

        func top(_ engine: RecommendationEngine, _ p: Prepared, _ tuning: RadioTuning, limit: Int = 10) async -> (tracks: [LastFMSimilarTrack], ms: Double) {
            let started = Date()
            let tracks = (try? await engine.candidates(artist: p.artist, title: p.title, limit: limit, tuning: tuning)) ?? []
            return (tracks, Date().timeIntervalSince(started) * 1000)
        }
        let id = { (t: LastFMSimilarTrack) in SongNormalization.text(t.artist) + "\u{1F}" + SongNormalization.baseTitle(t.title) }

        // Balanced reference and the no-graph universe, per seed.
        var balanced: [Int: [String]] = [:]
        var noGraphUniverse: [Int: Set<String>] = [:]
        for p in prepared {
            balanced[p.index] = await top(p.engine, p, .standard).tracks.map(id)
            var off = RadioTuning.standard; off.songInfluence = 0
            noGraphUniverse[p.index] = Set(await top(p.engine, p, off, limit: 200).tracks.map(id))
        }

        func measure(_ keyPath: WritableKeyPath<RadioTuning, Double>, _ value: Double) async -> Measure {
            var tuning = RadioTuning.standard
            tuning[keyPath: keyPath] = value
            var m = Measure()
            for p in prepared {
                let (tracks, ms) = await top(p.engine, p, tuning)
                guard !tracks.isEmpty else { continue }
                let order = pureOrder[p.index] ?? [:]
                m.providerRank += tracks.map { Double(order[id($0)] ?? 40) }.reduce(0, +) / Double(tracks.count)
                let artists = tracks.map { model.artist(name: $0.artist) }
                let sims = zip(tracks, artists).compactMap { _, a in a.map { model.unitVector(row: $0.row) } }
                if let seedVector = p.seedVector, !sims.isEmpty { m.seedSimilarity += sims.map { cosine(seedVector, $0) }.reduce(0, +) / Double(sims.count) }
                if !sims.isEmpty { m.tasteSimilarity += sims.map(tasteSimilarity).reduce(0, +) / Double(sims.count) }
                let listens = artists.compactMap { $0?.listenUsers }.filter { $0 > 0 }.map { log10(Double($0)) }
                if !listens.isEmpty { m.popularity += listens.reduce(0, +) / Double(listens.count) }
                m.uniqueArtists += Double(Set(tracks.map { SongNormalization.text($0.artist) }).count)
                let universe = noGraphUniverse[p.index] ?? []
                m.graphShare += Double(tracks.filter { !universe.contains(id($0)) }.count) / Double(tracks.count)
                let ref = Set((balanced[p.index] ?? []).prefix(10))
                m.overlapWithBalanced += ref.isEmpty ? 1 : Double(Set(tracks.map(id)).intersection(ref).count) / Double(min(10, ref.count))
                m.milliseconds += ms
                // How much the picks share the seed's tags, country and era, and how many are the seed's own artist.
                m.semantic += tracks.map { RecommendationSelector.semanticBoost($0.features ?? .init(), seed: p.seedFeatures) }.reduce(0, +) / Double(tracks.count)
                let seedArtist = SongNormalization.text(p.artist)
                m.sameArtist += Double(tracks.filter { SongNormalization.text($0.artist) == seedArtist }.count) / Double(tracks.count)
                m.seeds += 1
            }
            let n = Double(max(m.seeds, 1))
            m.semantic /= n; m.sameArtist /= n
            m.providerRank /= n; m.seedSimilarity /= n; m.tasteSimilarity /= n; m.popularity /= n; m.uniqueArtists /= n
            m.graphShare /= n; m.overlapWithBalanced /= n; m.milliseconds /= n
            return m
        }

        var controls: [(String, WritableKeyPath<RadioTuning, Double>)] = [
            ("closeness", \.closeness), ("personalTaste", \.personalTaste), ("discovery", \.discovery), ("variety", \.variety),
            ("songInfluence", \.songInfluence), ("artistInfluence", \.artistInfluence)
        ]
        // SHAUDI_SWEEP_CLOSENESS=0,0.25,0.5,0.75,1 measures only closeness, at those points.
        if let reaches = ProcessInfo.processInfo.environment["SHAUDI_SWEEP_CLOSENESS"] {
            controls = [("closeness", \.closeness)]
            var rows: [String: [String: Double]] = [:]
            for value in reaches.split(separator: ",").compactMap({ Double($0) }) {
                let m = await measure(\.closeness, value)
                rows["\(value)"] = [
                    "mean_rank_in_provider_order": m.providerRank, "seed_similarity": m.seedSimilarity, "tag_country_era_agreement": m.semantic,
                    "share_by_seed_artist": m.sameArtist, "overlap_with_balanced": m.overlapWithBalanced,
                    "unique_artists_top10": m.uniqueArtists, "ms": m.milliseconds
                ]
            }
            let pools = prepared.map(\.poolSize).filter { $0 > 0 }
            try attach(["closeness": rows, "seeds_measured": prepared.count, "mean_pool_size": Double(pools.reduce(0, +)) / Double(max(pools.count, 1))], name: "radio-closeness.json")
            return
        }
        let cpuStart = cpuSeconds(), memoryStart = footprintMB()
        var sweep: [String: [String: [String: Double]]] = [:]
        var results: [String: [Double: Measure]] = [:]
        var latencies: [Double] = []
        for (name, path) in controls {
            for value in [0.0, 0.5, 1.0] {
                let m = await measure(path, value)
                results[name, default: [:]][value] = m
                latencies.append(m.milliseconds)
                sweep[name, default: [:]]["\(value)"] = [
                    "mean_rank_in_provider_order": m.providerRank, "seed_similarity": m.seedSimilarity, "taste_similarity": m.tasteSimilarity, "popularity_log10": m.popularity,
                    "unique_artists_top10": m.uniqueArtists, "graph_share": m.graphShare, "overlap_with_balanced": m.overlapWithBalanced, "ms": m.milliseconds
                ]
            }
        }

        // Acoustic: the same 40 candidates under both settings; unscored songs count as 0.
        var acousticRows: [String: Double] = [:]
        do {
            var low = 0.0, high = 0.0, lowOverlap = 0.0, highOverlap = 0.0, n = 0.0, scoredTotal = 0.0
            for p in prepared where p.index < acousticSeeds {
                var zero = RadioTuning.standard; zero.acousticInfluence = 0
                var one = RadioTuning.standard; one.acousticInfluence = 1
                let seedItem = AcousticCandidate(key: key(p.artist, p.title), artist: p.artist, title: p.title)
                let universe = await top(p.engine, p, .standard, limit: 40).tracks
                let scores = await acousticService.scores(seed: seedItem, candidates: universe.map { AcousticCandidate(key: key($0.artist, $0.title), artist: $0.artist, title: $0.title) }, weights: .standard)
                guard scores.count >= 5 else { continue }
                let a = await top(p.engine, p, zero).tracks, b = await top(p.engine, p, one).tracks
                low += a.map { scores[key($0.artist, $0.title)] ?? 0 }.reduce(0, +) / Double(max(a.count, 1))
                high += b.map { scores[key($0.artist, $0.title)] ?? 0 }.reduce(0, +) / Double(max(b.count, 1))
                scoredTotal += Double(scores.count); n += 1
                let ref = Set(balanced[p.index] ?? [])
                lowOverlap += ref.isEmpty ? 1 : Double(Set(a.map(id)).intersection(ref).count) / Double(min(10, ref.count))
                highOverlap += ref.isEmpty ? 1 : Double(Set(b.map(id)).intersection(ref).count) / Double(min(10, ref.count))
            }
            if n > 0 { acousticRows = ["seeds_scored": n, "mean_score_of_top10_at_0": low / n, "mean_score_of_top10_at_1": high / n,
                                       "overlap_balanced_at_0": lowOverlap / n, "overlap_balanced_at_1": highOverlap / n, "scored_of_40_mean": scoredTotal / n] }
        }

        // Presets, end to end.
        var presetRows: [String: [String: Double]] = [:]
        for preset in RadioPreset.allCases {
            var m = Measure()
            for p in prepared {
                let (tracks, ms) = await top(p.engine, p, preset.tuning)
                guard !tracks.isEmpty else { continue }
                let artists = tracks.map { model.artist(name: $0.artist) }
                let vectors = artists.compactMap { $0.map { model.unitVector(row: $0.row) } }
                if let seedVector = p.seedVector, !vectors.isEmpty { m.seedSimilarity += vectors.map { cosine(seedVector, $0) }.reduce(0, +) / Double(vectors.count) }
                if !vectors.isEmpty { m.tasteSimilarity += vectors.map(tasteSimilarity).reduce(0, +) / Double(vectors.count) }
                let listens = artists.compactMap { $0?.listenUsers }.filter { $0 > 0 }.map { log10(Double($0)) }
                if !listens.isEmpty { m.popularity += listens.reduce(0, +) / Double(listens.count) }
                m.uniqueArtists += Double(Set(tracks.map { SongNormalization.text($0.artist) }).count)
                m.milliseconds += ms; m.seeds += 1
            }
            let n = Double(max(m.seeds, 1))
            presetRows[preset.title] = ["seed_similarity": m.seedSimilarity / n, "taste_similarity": m.tasteSimilarity / n, "popularity_log10": m.popularity / n,
                                        "unique_artists_top10": m.uniqueArtists / n, "ms": m.milliseconds / n]
        }

        var report: [String: Any] = [:]
        report["seeds_measured"] = prepared.count
        report["sweep"] = sweep
        report["acoustic"] = acousticRows
        report["presets"] = presetRows
        report["ranking_ms"] = ["median": percentile(latencies, 0.5), "p95": percentile(latencies, 0.95)]
        report["cpu_seconds"] = cpuSeconds() - cpuStart
        report["memory_mb"] = ["start": memoryStart, "end": footprintMB()]
        try attach(report, name: "radio-sweep.json")

        // Every control has to move the ranking, and in the direction its label promises.
        func r(_ c: String, _ v: Double) -> Measure { results[c]![v]! }
        for (name, _) in controls {
            XCTAssertLessThan(r(name, 0).overlapWithBalanced + r(name, 1).overlapWithBalanced, 2.0 - 0.02, "\(name) did not change the top 10")
        }
        XCTAssertLessThan(r("closeness", 1).providerRank, r("closeness", 0).providerRank, "closeness should keep picks nearer the top of the provider's own similarity order")
        XCTAssertGreaterThan(r("personalTaste", 1).tasteSimilarity, r("personalTaste", 0).tasteSimilarity, "personal taste should raise alignment with the listener")
        XCTAssertLessThan(r("discovery", 1).popularity, r("discovery", 0).popularity, "discovery should lower how well known the picks are")
        XCTAssertGreaterThan(r("variety", 1).uniqueArtists, r("variety", 0).uniqueArtists - 0.0001, "variety should not reduce distinct artists")
        if let low = acousticRows["mean_score_of_top10_at_0"], let high = acousticRows["mean_score_of_top10_at_1"] {
            XCTAssertGreaterThan(high, low, "sound influence should favour acoustically closer songs")
            XCTAssertLessThan((acousticRows["overlap_balanced_at_0"] ?? 1) + (acousticRows["overlap_balanced_at_1"] ?? 1), 2.0 - 0.02, "sound influence did not change the top 10")
        } else { XCTFail("no seed had enough acoustic coverage to measure the sound control") }
        XCTAssertGreaterThan(r("songInfluence", 1).graphShare, r("songInfluence", 0).graphShare, "song influence should bring in graph candidates")
    }
}
