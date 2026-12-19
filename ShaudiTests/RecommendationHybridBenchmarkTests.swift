import Darwin
import Foundation
import XCTest
@testable import Shaudi

// Opt-in measurements of the on-device model on the real 150,000-artist bundle, and the hybrid
// engine against the Phase 2 engine on the same live pools. Never runs by default:
//
//   TEST_RUNNER_SHAUDI_LIVE_BENCH=1 xcodebuild test -only-testing:ShaudiTests/RecommendationHybridBenchmarkTests ...
//
// The bundle archive and manifest are copied into the app container's Documents/qa-bundle by
// the person running the benchmark (`devicectl device copy to`). It is installed into a temporary
// folder, so the app's own installed model and taste profile are never touched.

private func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}

private func cpuSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
    return seconds(usage.ru_utime) + seconds(usage.ru_stime)
}

private func percentile(_ values: [Double], _ p: Double) -> Double {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    return sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p))]
}

private func thermalName(_ state: ProcessInfo.ThermalState) -> String {
    ["nominal", "fair", "serious", "critical"][state.rawValue]
}

@MainActor
final class RecommendationHybridBenchmarkTests: XCTestCase {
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

    // A fixed, invented listener (nobody's real history) for measuring how the personal term behaves.
    private static let persona = [
        "Fairuz", "Mashrou' Leila", "Saint Levant", "Shabjdeed", "Cairokee", "Wegz", "Kendrick Lamar", "Playboi Carti",
        "Travis Scott", "Tyler, The Creator", "Amr Diab", "Umm Kulthum", "Khruangbin", "Frank Ocean"
    ]

    private func installRealBundle() async throws -> (RecommendationBundleManager, URL) {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("qa-bundle")
        let manifestURL = documents.appendingPathComponent("manifest.json")
        guard let manifestData = try? Data(contentsOf: manifestURL) else {
            throw XCTSkip("Copy manifest.json and the archive into Documents/qa-bundle first")
        }
        let manifest = try RecommendationBundleManifest.decode(manifestData)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rec-bundle-bench-\(UUID())")
        let manager = RecommendationBundleManager(root: root, environment: .init(isNetworkUnmetered: { true }, allowsHeavyWork: { true }, session: { URLSession(configuration: .ephemeral) }))
        try await manager.install(archive: documents.appendingPathComponent(manifest.archive.filename), manifest: manifest, manifestData: manifestData)
        return (manager, root)
    }

    private func requireOptIn() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHAUDI_LIVE_BENCH"] == "1", "Opt-in live benchmark; set SHAUDI_LIVE_BENCH=1")
    }

    private func attach(_ object: Any, name: String) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // MARK: Device performance

    func testModelPerformanceOnDevice() async throws {
        try requireOptIn()
        var report: [String: Any] = ["thermal_before": thermalName(ProcessInfo.processInfo.thermalState)]
        let memoryBefore = footprintMB()
        let cpuBefore = cpuSeconds()

        let installStart = Date()
        let (manager, root) = try await installRealBundle()
        defer { try? FileManager.default.removeItem(at: root) }
        report["install_seconds"] = Date().timeIntervalSince(installStart)
        let memoryAfterInstall = footprintMB()
        report["install_cpu_seconds"] = cpuSeconds() - cpuBefore

        let openStart = Date()
        let optionalBundle = await manager.activeBundle()
        let model = try XCTUnwrap(optionalBundle)
        report["open_ms"] = Date().timeIntervalSince(openStart) * 1000
        report["artists"] = model.count
        report["disk_mb"] = Double(await manager.diskUsage()) / 1_048_576
        let memoryOpen = footprintMB()
        try await Task.sleep(nanoseconds: 3_000_000_000)
        let memorySettled = footprintMB()

        // Catalog resolution.
        let names = ["Radiohead", "Kendrick Lamar", "Altın Gün", "Fairuz", "Hikaru Utada", "فيروز", "Burna Boy", "Mk.gee", "Shabjdeed", "Oklou"]
        var resolution: [String: Any] = [:]
        for name in names { resolution[name] = model.artist(name: name)?.name ?? "not found" }
        report["resolution"] = resolution
        let lookupStart = Date()
        for _ in 0..<20 { for name in names { _ = model.artist(name: name) } }
        report["lookup_ms_each"] = Date().timeIntervalSince(lookupStart) * 1000 / 200

        // Exact scan over all artists.
        let radiohead = try XCTUnwrap(model.artist(name: "Radiohead"))
        let query = model.unitVector(row: radiohead.row)
        var scan: [Double] = []
        for _ in 0..<60 {
            let t = Date()
            _ = model.nearest(to: query, count: 60, excluding: [radiohead.row])
            scan.append(Date().timeIntervalSince(t) * 1000)
        }
        report["scan_ms"] = ["median": percentile(scan, 0.5), "p95": percentile(scan, 0.95), "max": scan.max() ?? 0]
        let neighbours = model.nearest(to: query, count: 20, excluding: [radiohead.row]).compactMap { model.artist(row: $0.row)?.name }
        report["radiohead_neighbours"] = neighbours
        let kendrick = try XCTUnwrap(model.artist(name: "Kendrick Lamar"))
        report["kendrick_neighbours"] = model.nearest(to: model.unitVector(row: kendrick.row), count: 15, excluding: [kendrick.row]).compactMap { model.artist(row: $0.row)?.name }
        let expected: Set<String> = ["Thom Yorke", "Atoms for Peace", "Muse", "Coldplay", "Portishead", "Arcade Fire", "Björk", "The Smile", "Massive Attack", "Blur", "Oasis", "Pink Floyd", "Nick Cave", "Elbow", "Sigur Rós", "Joy Division", "The National", "Beck", "Elliott Smith", "Bon Iver", "Interpol", "Pixies", "Tame Impala", "Nirvana", "The Verve", "Placebo", "Gorillaz", "David Bowie", "Damon Albarn", "Sufjan Stevens", "Fleet Foxes", "Wilco", "R.E.M.", "Depeche Mode", "Talk Talk", "Warpaint"]
        XCTAssertGreaterThanOrEqual(Set(neighbours).intersection(expected).count, 3, "Radiohead's neighbourhood looks wrong: \(neighbours)")

        // Fold-in at several history sizes.
        var foldIn: [String: Any] = [:]
        for size in [20, 100, 300] {
            let history = (0..<size).map { RecommendationBundle.HistoryItem(row: ($0 * 487 + 13) % model.count, plays: Double($0 % 7 + 1), listenUsers: 500 + $0) }
            var times: [Double] = []
            for _ in 0..<20 { let t = Date(); _ = model.foldIn(history); times.append(Date().timeIntervalSince(t) * 1000) }
            foldIn["\(size)_items_median_ms"] = percentile(times, 0.5)
            foldIn["\(size)_items_p95_ms"] = percentile(times, 0.95)
        }
        report["fold_in"] = foldIn

        // Taste profile, as the app uses it.
        let tasteURL = root.appendingPathComponent("taste-bench.json")
        let taste = RecommendationTasteStore(fileURL: tasteURL, bundle: { model })
        let now = Date()
        let events = Self.persona.enumerated().map { index, artist in
            RecommendationListeningEvent(identity: SongIdentity(artist: artist, title: "Song \(index)"), listenedDuration: 200, authoritativeDuration: 210,
                startedAt: now.addingTimeInterval(-Double(index) * 86_400), completionOutcome: .naturalCompletion, confirmedPlay: true, source: .recommendations)
        }
        let rebuildStart = Date()
        await taste.rebuild(from: events, now: now)
        let vectorStart = Date()
        let vectors = await taste.vectors()
        report["taste_rebuild_ms"] = vectorStart.timeIntervalSince(rebuildStart) * 1000
        report["taste_vectors_ms"] = Date().timeIntervalSince(vectorStart) * 1000
        report["taste_interests"] = vectors?.interests.count ?? 0
        // End-to-end augment on a 120-artist pool, with the main thread watched for stalls.
        let pool = (0..<120).map { RecommendationPoolEntry(artist: model.artist(row: ($0 * 1237 + 5) % model.count)?.name ?? "x", title: "Song \($0)", features: .init(relevance: 1 - Double($0) / 150)) }
        var provider = RecommendationHybridProvider()
        provider.mode = { .hybrid }
        provider.bundle = { model }
        provider.taste = { await taste.vectors() }
        provider.allowsWork = { true }

        var stalls: [Double] = []
        let watcher = Task { @MainActor in
            while !Task.isCancelled {
                let t = Date()
                try? await Task.sleep(nanoseconds: 10_000_000)
                stalls.append(max(0, Date().timeIntervalSince(t) * 1000 - 10))
            }
        }
        let cpuStart = cpuSeconds(), wallStart = Date()
        var augmentTimes: [Double] = []
        for _ in 0..<12 {
            let t = Date()
            let result = await Task.detached(priority: .utility) {
                await RecommendationHybrid.adjustments(pool: pool, artist: "Radiohead", seedFeatures: .init(), seedArtistKeys: ["radiohead"],
                                                       steering: .init(), provider: provider)
            }.value
            XCTAssertNotNil(result)
            augmentTimes.append(Date().timeIntervalSince(t) * 1000)
        }
        let wall = Date().timeIntervalSince(wallStart), cpu = cpuSeconds() - cpuStart
        watcher.cancel()
        report["augment_ms"] = ["median": percentile(augmentTimes, 0.5), "p95": percentile(augmentTimes, 0.95), "max": augmentTimes.max() ?? 0]
        report["augment_cpu_fraction_of_one_core"] = wall > 0 ? cpu / wall : 0
        report["main_thread_stall_ms"] = ["p99": percentile(stalls, 0.99), "max": stalls.max() ?? 0, "samples": stalls.count]
        report["memory_mb"] = ["before": memoryBefore, "after_install": memoryAfterInstall, "after_open": memoryOpen, "after_open_3s_later": memorySettled, "after_everything": footprintMB()]
        report["thermal_after"] = thermalName(ProcessInfo.processInfo.thermalState)
        report["low_power_mode"] = ProcessInfo.processInfo.isLowPowerModeEnabled
        print("[model-bench] \(report)")
        try attach(report, name: "model-performance.json")
    }

    // MARK: Hybrid vs Phase 2

    func testHybridAgainstPhase2OnLivePools() async throws {
        try requireOptIn()
        let (manager, root) = try await installRealBundle()
        defer { try? FileManager.default.removeItem(at: root) }
        let optionalBundle = await manager.activeBundle()
        let model = try XCTUnwrap(optionalBundle)

        let taste = RecommendationTasteStore(fileURL: root.appendingPathComponent("taste.json"), bundle: { model })
        let now = Date()
        await taste.rebuild(from: Self.persona.enumerated().map { index, artist in
            RecommendationListeningEvent(identity: SongIdentity(artist: artist, title: "Song \(index)"), listenedDuration: 200, authoritativeDuration: 210,
                startedAt: now.addingTimeInterval(-Double(index) * 86_400), completionOutcome: .naturalCompletion, confirmedPlay: true, source: .recommendations)
        }, now: now)
        let personaVector = await taste.vectors()?.global

        func provider(personal: Bool, mode: RecommendationHybridMode, log: ReportBox) -> RecommendationHybridProvider {
            var p = RecommendationHybridProvider(personal: personal)
            p.mode = { mode }
            p.bundle = { model }
            p.taste = { await taste.vectors() }
            p.allowsWork = { true }
            p.report = { log.value = $0 }
            return p
        }
        func cosine(_ a: [Float], _ b: [Float]) -> Double { Double(zip(a, b).reduce(0) { $0 + $1.0 * $1.1 }) }
        func vector(_ artist: String) -> [Float]? { model.artist(name: artist).map { model.unitVector(row: $0.row) } }

        let only = ProcessInfo.processInfo.environment["SHAUDI_LIVE_BENCH_ONLY"].map { Set($0.split(separator: ",").compactMap { Int($0) }) }
        var rows: [[String: Any]] = []
        for (index, seed) in Self.seeds.enumerated() where only?.contains(index) ?? true {
            var services = RecommendationEngineServices.live()
            services.fatigue = { $0.map { _ in (0, 0) } }
            // One cache per seed: all three variants rank the very same live pool.
            let cache = RecommendationChannelCache(fileURL: root.appendingPathComponent("cache-\(index).json"))
            let boxes = (ReportBox(), ReportBox(), ReportBox())
            let engines: [(String, RecommendationEngine)] = [
                ("phase2", RecommendationEngine(services: services, cache: cache, budget: 6, hybrid: provider(personal: true, mode: .off, log: boxes.0))),
                ("hybrid_seed_only", RecommendationEngine(services: services, cache: cache, budget: 6, hybrid: provider(personal: false, mode: .hybrid, log: boxes.1))),
                ("hybrid_personal", RecommendationEngine(services: services, cache: cache, budget: 6, hybrid: provider(personal: true, mode: .hybrid, log: boxes.2)))
            ]
            var row: [String: Any] = ["cohort": seed.cohort, "artist": seed.artist, "title": seed.title]
            let seedVector = vector(seed.artist)
            row["seed_in_catalog"] = seedVector != nil
            // The first call builds the live pool (and is timed on its own) so that all three variants
            // below rank the same cached pool and their times are comparable.
            let coldStart = Date()
            _ = try? await engines[0].1.candidates(artist: seed.artist, title: seed.title)
            row["cold_pool_ms"] = Int(Date().timeIntervalSince(coldStart) * 1000)
            var phase2Artists: Set<String> = []
            for (name, engine) in engines {
                let start = Date()
                var tracks: [LastFMSimilarTrack] = []
                var failure: String?
                do { tracks = try await engine.candidates(artist: seed.artist, title: seed.title) } catch { failure = error.localizedDescription }
                let ms = Date().timeIntervalSince(start) * 1000
                let top = Array(tracks.prefix(20))
                let artists = top.map { SongNormalization.text($0.artist) }
                if name == "phase2" { phase2Artists = Set(artists) }
                let vectors = top.compactMap { vector($0.artist) }
                var variant: [String: Any] = [
                    "ms": Int(ms), "count": tracks.count, "unique_artists_top20": Set(artists).count,
                    "catalog_coverage": top.isEmpty ? 0 : Double(vectors.count) / Double(top.count),
                    "new_artists_vs_phase2": Set(artists).subtracting(phase2Artists).count,
                    "list": top.map { "\($0.artist) - \($0.title)" }
                ]
                if let failure { variant["error"] = failure }
                if let seedVector, !vectors.isEmpty { variant["mean_seed_cosine"] = vectors.map { cosine(seedVector, $0) }.reduce(0, +) / Double(vectors.count) }
                if let personaVector, !vectors.isEmpty { variant["mean_persona_cosine"] = vectors.map { cosine(personaVector, $0) }.reduce(0, +) / Double(vectors.count) }
                if vectors.count >= 3 {
                    var total = 0.0, pairs = 0.0
                    for i in 0..<vectors.count { for j in (i + 1)..<vectors.count { total += 1 - cosine(vectors[i], vectors[j]); pairs += 1 } }
                    variant["mean_pairwise_distance"] = total / pairs
                }
                row[name] = variant
                if name != "phase2", let first = (name == "hybrid_seed_only" ? boxes.1 : boxes.2).value {
                    variant["model_ms"] = Int(first.milliseconds)
                    variant["seed_source"] = first.seedSource
                    row[name] = variant
                }
            }
            if let a = row["phase2"] as? [String: Any], let b = row["hybrid_personal"] as? [String: Any],
               let first = a["list"] as? [String], let second = b["list"] as? [String] {
                row["top10_overlap_phase2_vs_personal"] = Set(first.prefix(10)).intersection(second.prefix(10)).count
            }
            rows.append(row)
            print("[hybrid-bench] \(index + 1)/\(Self.seeds.count) \(seed.artist) catalog=\(seedVector != nil)")
        }
        try attach(["generated": ISO8601DateFormatter().string(from: .now), "thermal": thermalName(ProcessInfo.processInfo.thermalState), "results": rows], name: "hybrid-bench.json")
    }
}

private final class ReportBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: RecommendationHybridReport?
    var value: RecommendationHybridReport? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
