import AVFoundation
import Darwin
import Foundation
import Network
import XCTest
@testable import Shaudi

// Opt-in physical-device benchmark: does the on-device recommendation model slow playback?
//
//   TEST_RUNNER_SHAUDI_LIVE_BENCH=1 xcodebuild test -only-testing:ShaudiTests/PlaybackRegressionBenchmarkTests ...
//
// It plays real YouTube audio through the real PlaybackManager (muted). Every trial plays a pair of
// songs and measures time to audible playback for a fresh start, a seek, a seek to an unbuffered
// position (buffering recovery), prepared-next, and a replay with the stream already known.
// Trials alternate between "AI off" and "AI under load" in a balanced order (ABBA).
//
// "AI under load" is deliberately harsher than real use: the model is installed, the hybrid mode is on,
// and a background loop runs the model's whole workload (hybrid scoring on a 120-artist pool, fold-in,
// a 150,000-artist scan, taste rebuilds) back to back for the entire trial, with the playback gate
// bypassed. In the app the same work runs in short bursts and stands down while audio is delicate.
// Nothing here touches the app's own taste profile or listening history.

private func cpuSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
    return seconds(usage.ru_utime) + seconds(usage.ru_stime)
}

nonisolated private func percentile(_ values: [Double], _ p: Double) -> Double {
    guard !values.isEmpty else { return .nan }
    let sorted = values.sorted()
    return sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p))]
}

@MainActor private final class GapBox { var values: [Double] = [] }

nonisolated private final class LoadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func bump() { lock.lock(); value += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
}

@MainActor
final class PlaybackRegressionBenchmarkTests: XCTestCase {
    // Well-known music videos; any that fail to play are counted and skipped.
    private static let videoIDs = [
        "9bZkp7q19f0", "kJQP7kiw5Fk", "JGwWNGJdvx8", "dQw4w9WgXcQ", "fJ9rUzIMcZQ", "60ItHLz5WEA", "RgKAFK5djSk", "OPf0YbXqDm0",
        "CevxZvSJLk8", "hT_nvWreIhg", "YQHsXMglC9A", "09R8_2nJtjg", "lp-EO5I60KA", "pRpeEdMmmQ0", "450p7goxZqg", "7wtfhZwyrcc",
        "kXYiU_JCYtU", "2vjPBrBU-TM", "e-ORhEE9VVg", "fRh_vgS2dFE", "IcrbM1l_BoI", "3AtDnEC4zak", "YR5ApYxkU-U", "LjhCEhWiKXk",
        "ZbZSe6N_BXs", "uelHwf8o7_U", "PIh2xe4jnpk", "NUsoVlDFqZg", "iy4mXZN1Zzk", "SlPhMPnQ58k", "gdZLi9oWNZg", "k2qgadSvNyU"
    ]

    fileprivate struct Sample { var fresh, cached, seek, bufferingRecovery, preparedNext: Double? }

    private func track(_ id: String) -> Track {
        Track(title: id, youtubeURL: URL(string: "https://www.youtube.com/watch?v=\(id)")!, youtubeVideoID: id, duration: 200)
    }

    /// Milliseconds until `manager` is audibly playing `id` (muted), or nil on timeout.
    private func timeToPlaying(_ manager: PlaybackManager, id: String, after start: Date, timeout: TimeInterval = 25, minimumAdvance: Double? = nil) async -> Double? {
        while Date().timeIntervalSince(start) < timeout {
            if let player = manager.currentPlayerForTesting {
                player.isMuted = true
                let moved = minimumAdvance.map { player.currentTime().seconds >= $0 } ?? true
                if manager.currentTrack?.youtubeVideoID == id, player.timeControlStatus == .playing, moved {
                    return Date().timeIntervalSince(start) * 1000
                }
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    private var acousticOnly: Bool { ProcessInfo.processInfo.environment["SHAUDI_ACOUSTIC"] == "1" }

    private static let acousticSeeds: [(String, String)] = [
        ("Queen", "Bohemian Rhapsody"), ("Radiohead", "Weird Fishes / Arpeggi"), ("Frank Ocean", "Nights"), ("The Weeknd", "After Hours"),
        ("Fairuz", "Kifak Inta"), ("Amr Diab", "Tamally Maak"), ("Hikaru Utada", "First Love"), ("Burna Boy", "Last Last"),
        ("Stromae", "Alors on danse"), ("Kendrick Lamar", "Not Like Us"), ("Billie Eilish", "BIRDS OF A FEATHER"), ("Chappell Roan", "Good Luck, Babe!"),
        ("Khruangbin", "Time (You and I)"), ("Mk.gee", "Alesis"), ("Charli XCX", "360"), ("Tame Impala", "The Less I Know the Better"),
        ("Daft Punk", "Get Lucky"), ("Adele", "Hello"), ("Coldplay", "Yellow"), ("Dua Lipa", "Levitating"), ("Bruno Mars", "Locked out of Heaven"),
        ("Arctic Monkeys", "Do I Wanna Know?"), ("Rihanna", "Diamonds"), ("Nirvana", "Smells Like Teen Spirit"), ("Pink Floyd", "Time"),
        ("Daft Punk", "One More Time"), ("Lorde", "Royals"), ("Imagine Dragons", "Believer"), ("Post Malone", "Circles"), ("Travis Scott", "SICKO MODE")
    ]

    private var graphOnly: Bool { ProcessInfo.processInfo.environment["SHAUDI_GRAPH"] == "1" }

    private var rebufferOnly: Bool { ProcessInfo.processInfo.environment["SHAUDI_REBUFFER_ONLY"] == "1" }

    private func runTrial(ids: (String, String)) async -> Sample {
        var sample = Sample()
        let (x, y) = (track(ids.0), track(ids.1))
        let manager = PlaybackManager()

        var start = Date()
        manager.play(x, in: [x, y], origin: .library)
        sample.fresh = await timeToPlaying(manager, id: ids.0, after: start)
        guard sample.fresh != nil else { manager.stop(); return sample }

        try? await Task.sleep(for: .seconds(4))
        let length = manager.currentPlayerForTesting?.currentItem?.duration.seconds ?? 0
        if length.isFinite, length > 120 {
            // A seek inside what is probably buffered, then one far past it, which must rebuffer.
            let nearTarget = 40.0
            start = Date()
            manager.seek(to: nearTarget)
            sample.seek = await timeToPlaying(manager, id: ids.0, after: start, minimumAdvance: nearTarget)
            try? await Task.sleep(for: .seconds(2))
            let farTarget = length * 0.8
            start = Date()
            manager.seek(to: farTarget)
            sample.bufferingRecovery = await timeToPlaying(manager, id: ids.0, after: start, minimumAdvance: farTarget)
        }

        if rebufferOnly { manager.stop(); return sample }
        // Give the prepared-next item time to be ready, then skip.
        try? await Task.sleep(for: .seconds(10))
        start = Date()
        manager.nextTrack()
        sample.preparedNext = await timeToPlaying(manager, id: ids.1, after: start)

        // Replay of a song the manager has already resolved.
        try? await Task.sleep(for: .seconds(2))
        start = Date()
        manager.play(y, in: [y], origin: .library)
        sample.cached = await timeToPlaying(manager, id: ids.1, after: start)
        manager.stop()
        return sample
    }

    /// NSJSONSerialization raises an uncaught ObjC NSInvalidArgumentException on NaN/Infinity,
    /// bypassing Swift's `try`/`catch` and unwinding past async `swift_task_dealloc` calls
    /// ("freed pointer was not the last allocation"). Sanitize every numeric value to JSON-safe form.
    nonisolated private static func jsonNumber(_ value: Double) -> Any {
        value.isFinite ? value : NSNull()
    }

    /// Plain, synchronous and free of key paths: nothing here shares a frame with the async benchmark loop.
    nonisolated fileprivate static func buildReport(
        networkKind: String, rounds: Int, failures: Int, loadIterations: Int,
        results: [String: [Sample]], cpu: [String: [Double]], stalls: [String: [Double]]
    ) -> [String: Any] {
        let metrics: [(String, (Sample) -> Double?)] = [
            ("fresh_start", { $0.fresh }), ("cached_replay", { $0.cached }), ("seek", { $0.seek }),
            ("buffering_recovery_far_seek", { $0.bufferingRecovery }), ("prepared_next", { $0.preparedNext })
        ]
        var report: [String: Any] = ["network": networkKind, "rounds": rounds, "failed_trials": failures, "load_iterations_total": loadIterations,
                                      "thermal": ["nominal", "fair", "serious", "critical"][ProcessInfo.processInfo.thermalState.rawValue],
                                      "low_power_mode": ProcessInfo.processInfo.isLowPowerModeEnabled]
        let offSamples = results["off"] ?? [], onSamples = results["on"] ?? []
        var summary: [String: Any] = [:]
        for (name, value) in metrics {
            let off = offSamples.compactMap(value), on = onSamples.compactMap(value)
            // Pair trial k of each condition (the ABBA order spreads drift evenly).
            var paired: [Double] = []
            for (a, b) in zip(offSamples, onSamples) { if let x = value(a), let y = value(b) { paired.append(y - x) } }
            let offP50 = percentile(off, 0.5), offP95 = percentile(off, 0.95)
            let onP50 = percentile(on, 0.5), onP95 = percentile(on, 0.95)
            summary[name] = [
                "off_ms": ["n": off.count, "median": jsonNumber(offP50), "p95": jsonNumber(offP95)],
                "on_ms": ["n": on.count, "median": jsonNumber(onP50), "p95": jsonNumber(onP95)],
                "median_of_paired_delta_ms": jsonNumber(percentile(paired, 0.5)), "paired_n": paired.count,
                "median_delta_ms": jsonNumber(onP50 - offP50), "p95_delta_ms": jsonNumber(onP95 - offP95)
            ] as [String: Any]
        }
        report["metrics"] = summary
        report["main_thread_stall_ms"] = [
            "off": ["p99": jsonNumber(percentile(stalls["off"] ?? [], 0.99)), "max": jsonNumber((stalls["off"] ?? []).max() ?? 0)],
            "on": ["p99": jsonNumber(percentile(stalls["on"] ?? [], 0.99)), "max": jsonNumber((stalls["on"] ?? []).max() ?? 0)]
        ]
        report["cpu_cores_while_playing_median"] = [
            "off": jsonNumber(percentile(cpu["off"] ?? [], 0.5)),
            "on": jsonNumber(percentile(cpu["on"] ?? [], 0.5))
        ]
        report["raw"] = results.mapValues {
            $0.map { [jsonNumber($0.fresh ?? -1), jsonNumber($0.cached ?? -1), jsonNumber($0.seek ?? -1), jsonNumber($0.bufferingRecovery ?? -1), jsonNumber($0.preparedNext ?? -1)] }
        }
        return report
    }

    func testBuildReportProducesValidJSONWithEmptyAndPartialArms() throws {
        let report = Self.buildReport(
            networkKind: "wifi",
            rounds: 2,
            failures: 1,
            loadIterations: 0,
            results: [
                "off": [Sample(fresh: 1200, cached: nil, seek: 300, bufferingRecovery: nil, preparedNext: nil)],
                "on": [Sample(fresh: nil, cached: nil, seek: nil, bufferingRecovery: nil, preparedNext: nil)]
            ],
            cpu: ["off": [0.25], "on": []],
            stalls: ["off": [], "on": [4.2]]
        )
        XCTAssertTrue(JSONSerialization.isValidJSONObject(report), "Report must never contain NaN/Infinity that trigger ObjC NSInvalidArgumentException")
        let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        XCTAssertGreaterThan(data.count, 50)
    }

    func testPlaybackWithAndWithoutTheModel() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHAUDI_LIVE_BENCH"] == "1", "Opt-in live benchmark; set SHAUDI_LIVE_BENCH=1")
        let rounds = Int(ProcessInfo.processInfo.environment["SHAUDI_PLAYBACK_ROUNDS"] ?? "") ?? 6

        // The shipped model, installed into a temporary folder.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("playback-bench-\(UUID())")
        // Teardown blocks, not `defer`: defers in this long async function aborted the process on return (swift_task_dealloc_specific).
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let manager = RecommendationBundleManager(root: root, environment: .init(allowsHeavyWork: { true }, bundledResources: Bundle.main.resourceURL))
        let installed = await manager.installBundledModelIfNeeded()
        guard case .installed = installed else { return XCTFail("model not installed: \(installed)") }
        let optionalModel = await manager.activeBundle()
        let model = try XCTUnwrap(optionalModel)

        let taste = RecommendationTasteStore(fileURL: root.appendingPathComponent("taste.json"), bundle: { model })
        let persona = ["Fairuz", "Kendrick Lamar", "Radiohead", "Khruangbin", "Wegz", "Frank Ocean", "Queen", "Burna Boy"]
        let events = persona.enumerated().map { index, artist in
            RecommendationListeningEvent(identity: SongIdentity(artist: artist, title: "S\(index)"), listenedDuration: 200, authoritativeDuration: 210,
                startedAt: .now.addingTimeInterval(-Double(index) * 86_400), completionOutcome: .naturalCompletion, confirmedPlay: true, source: .recommendations)
        }
        await taste.rebuild(from: events)

        var provider = RecommendationHybridProvider()
        provider.mode = { .hybrid }
        provider.bundle = { model }
        provider.taste = { await taste.vectors() }
        // SHAUDI_STRESS=1 ignores the playback gate (worst case); otherwise the load obeys the same gate as the app.
        let stress = ProcessInfo.processInfo.environment["SHAUDI_STRESS"] == "1"
        let gate: @Sendable () -> Bool = { stress || RecommendationBundleManager.Environment.live.allowsHeavyWork() }
        provider.allowsWork = gate
        // SHAUDI_GRAPH=1: the recording graph is the load. Lookups and merges back to back, plus a forced
        // reinstall (decompress, verify, atomic swap) every few seconds, under the same playback gate.
        let graphManager = RecommendationGraphManager(root: root.appendingPathComponent("graph"), environment: .init(allowsHeavyWork: gate, bundledResources: Bundle.main.resourceURL))
        if graphOnly {
            let outcome = await RecommendationGraphManager(root: root.appendingPathComponent("graph"), environment: .init(allowsHeavyWork: { true }, bundledResources: Bundle.main.resourceURL)).installBundledGraphIfNeeded()
            guard case .installed = outcome else { return XCTFail("graph not installed: \(outcome)") }
        }
        let pool = (0..<120).map { RecommendationPoolEntry(artist: model.artist(row: ($0 * 1237 + 5) % model.count)?.name ?? "x", title: "S\($0)", features: .init(relevance: 1 - Double($0) / 150)) }
        let query = model.unitVector(row: model.artist(name: "Radiohead")?.row ?? 1)
        let history = (0..<100).map { RecommendationBundle.HistoryItem(row: ($0 * 487 + 13) % model.count, plays: Double($0 % 7 + 1), listenUsers: 500 + $0) }

        let defaults = UserDefaults.standard
        let originalMode = defaults.string(forKey: RecommendationHybridMode.defaultsKey)
        addTeardownBlock { UserDefaults.standard.set(originalMode, forKey: RecommendationHybridMode.defaultsKey) }

        let networkKind = await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in
                monitor.cancel()
                continuation.resume(returning: path.usesInterfaceType(.wifi) ? "wifi" : path.usesInterfaceType(.cellular) ? "cellular" : "other(\(path.status))")
            }
            monitor.start(queue: DispatchQueue(label: "shaudi.bench.path"))
        }

        var results: [String: [Sample]] = ["off": [], "on": []]
        var cpu: [String: [Double]] = ["off": [], "on": []]
        var stalls: [String: [Double]] = ["off": [], "on": []]
        var loadIterations = 0
        var failures = 0
        var idIndex = 0
        for round in 0..<rounds {
            let order = round % 2 == 0 ? ["off", "on"] : ["on", "off"]
            for condition in order {
                let ids: (String, String)
                if rebufferOnly {
                    // Same video under both conditions, so a video that cannot be far-seeked does not skew the comparison.
                    let seekable = ["RgKAFK5djSk", "kXYiU_JCYtU", "ZbZSe6N_BXs", "gdZLi9oWNZg", "PIh2xe4jnpk"]
                    ids = (seekable[(round / 2) % seekable.count], "")
                } else {
                    guard idIndex + 1 < Self.videoIDs.count else { break }
                    ids = (Self.videoIDs[idIndex], Self.videoIDs[idIndex + 1])
                    idIndex += 2
                }
                defaults.set(condition == "on" ? RecommendationHybridMode.hybrid.rawValue : RecommendationHybridMode.off.rawValue, forKey: RecommendationHybridMode.defaultsKey)

                let counter = LoadCounter()
                var load: Task<Void, Never>?
                if condition == "on" {
                    if graphOnly {
                        let seeds = Self.acousticSeeds
                        let offset = idIndex
                        load = Task.detached(priority: .utility) { [gate] in
                            var n = offset
                            var lastInstall = Date()
                            while !Task.isCancelled {
                                if !gate() { try? await Task.sleep(for: .milliseconds(20)); continue }
                                if Date().timeIntervalSince(lastInstall) > 3 {
                                    _ = await graphManager.installBundledGraphIfNeeded(force: true)
                                    lastInstall = Date()
                                }
                                if let graph = await graphManager.activeGraph() {
                                    let seed = seeds[n % seeds.count]
                                    if let expansion = RecommendationGraphSelector.expand(graph: graph, artistNames: [seed.0], title: seed.1) {
                                        _ = RecommendationGraphSelector.merge(pool: pool, expansion: expansion, weights: .standard)
                                    }
                                }
                                counter.bump(); n += 1
                            }
                        }
                    } else if acousticOnly {
                        // Real acoustic enrichment against Deezer and ReccoBeats with an empty cache, back to back,
                        // under the production playback gate (waits for quiet playback like the app does).
                        let service = AcousticFeatureService(fileURL: nil, configuration: .init(requestsPerHour: 100_000, quietWait: 60))
                        let pairs = Self.acousticSeeds
                        let offset = idIndex
                        load = Task.detached(priority: .utility) {
                            var n = offset
                            while !Task.isCancelled {
                                let items = (0..<13).map { pairs[(n + $0) % pairs.count] }.map {
                                    AcousticCandidate(key: SongNormalization.text($0.0) + "\u{1F}" + SongNormalization.baseTitle($0.1), artist: $0.0, title: $0.1)
                                }
                                _ = await service.enrich(seed: items[0], candidates: Array(items.dropFirst()))
                                counter.bump(); n += 13
                            }
                        }
                    } else {
                    load = Task.detached(priority: .utility) { [provider] in
                        while !Task.isCancelled {
                            if !gate() { try? await Task.sleep(for: .milliseconds(20)); continue }
                            _ = await RecommendationHybrid.adjustments(pool: pool, artist: "Radiohead", seedFeatures: .init(), seedArtistKeys: ["radiohead"], steering: .init(), provider: provider)
                            _ = model.foldIn(history)
                            _ = model.nearest(to: query, count: 60)
                            await taste.rebuild(from: events)
                            counter.bump()
                        }
                    }
                    }
                }
                let gapBox = GapBox()
                let ticker = Task { @MainActor in
                    while !Task.isCancelled {
                        let t = Date()
                        try? await Task.sleep(nanoseconds: 10_000_000)
                        gapBox.values.append(max(0, Date().timeIntervalSince(t) * 1000 - 10))
                    }
                }
                let cpuStart = cpuSeconds(), wallStart = Date()
                let sample = await runTrial(ids: ids)
                if sample.fresh == nil { failures += 1 }
                let elapsed = max(0.001, Date().timeIntervalSince(wallStart))
                cpu[condition, default: []].append((cpuSeconds() - cpuStart) / elapsed)
                ticker.cancel(); load?.cancel()
                await ticker.value
                await load?.value
                loadIterations += counter.count
                stalls[condition, default: []].append(contentsOf: gapBox.values)
                results[condition, default: []].append(sample)
                print("[playback-bench] round \(round + 1) \(condition) fresh=\(sample.fresh.map { Int($0) } ?? -1) seek=\(sample.seek.map { Int($0) } ?? -1) rebuffer=\(sample.bufferingRecovery.map { Int($0) } ?? -1) next=\(sample.preparedNext.map { Int($0) } ?? -1) cached=\(sample.cached.map { Int($0) } ?? -1)")
            }
        }

        let report = Self.buildReport(
            networkKind: networkKind, rounds: rounds, failures: failures, loadIterations: loadIterations,
            results: results, cpu: cpu, stalls: stalls
        )
        XCTAssertTrue(JSONSerialization.isValidJSONObject(report), "Sanitized benchmark report must be valid JSON")

        let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "playback-regression-\(networkKind).json"
        attachment.lifetime = .keepAlways
        add(attachment)
        print("[playback-bench] \(String(decoding: data, as: UTF8.self))")
    }
}
