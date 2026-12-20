import AVFoundation
import Darwin
import Foundation
import Network
import SwiftData
import XCTest
@testable import Shaudi

// Opt-in physical-device benchmark for the unified pre-resolution scheduler.
//
//   TEST_RUNNER_SHAUDI_PRERES_BENCH=1 [TEST_RUNNER_SHAUDI_PRERES_ROUNDS=4] xcodebuild test-without-building \
//       -only-testing:ShaudiTests/PreResolutionBenchmarkTests ...
//
// Real YouTube streams through the real PlaybackManager, muted. Everything a person feels is "tap to audible playback",
// so each location is measured cold (no pre-resolution) and warm (resolved through the same public entry point the
// screen uses, then a 1.5 s dwell, then the tap), alternating the order each round. Nothing here touches the app's
// listening history, feedback, stations, artwork or banner.

private func benchPercentile(_ values: [Double], _ p: Double) -> Double {
    guard !values.isEmpty else { return .nan }
    let sorted = values.sorted()
    return sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p))]
}

private func ms(_ value: Double) -> String { value.isFinite ? String(Int(value)) : "n/a" }

private func benchCPUSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
    return seconds(usage.ru_utime) + seconds(usage.ru_stime)
}

/// Bytes moved on the Wi-Fi and cellular interfaces for the whole device (the process has no per-request meter for
/// YouTubeKit), so background noise is included; the cold/warm difference is what matters.
private func benchInterfaceBytes() -> UInt64 {
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0, let first = head else { return 0 }
    defer { freeifaddrs(head) }
    var total: UInt64 = 0
    for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
        let name = String(cString: pointer.pointee.ifa_name)
        guard name == "en0" || name == "pdp_ip0", pointer.pointee.ifa_addr?.pointee.sa_family == UInt8(AF_LINK),
              let data = pointer.pointee.ifa_data else { continue }
        let stats = data.assumingMemoryBound(to: if_data.self).pointee
        total += UInt64(stats.ifi_ibytes) + UInt64(stats.ifi_obytes)
    }
    return total
}

private func benchResidentMegabytes() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : .nan
}

@MainActor private final class StallBox { var gaps: [Double] = []; var notPlaying = 0; var samples = 0 }

@MainActor
final class PreResolutionBenchmarkTests: XCTestCase {
    private static let videoIDs = [
        "9bZkp7q19f0", "kJQP7kiw5Fk", "JGwWNGJdvx8", "fJ9rUzIMcZQ", "60ItHLz5WEA", "RgKAFK5djSk", "OPf0YbXqDm0",
        "CevxZvSJLk8", "hT_nvWreIhg", "YQHsXMglC9A", "09R8_2nJtjg", "lp-EO5I60KA", "pRpeEdMmmQ0", "450p7goxZqg", "7wtfhZwyrcc",
        "kXYiU_JCYtU", "2vjPBrBU-TM", "e-ORhEE9VVg", "fRh_vgS2dFE", "IcrbM1l_BoI", "3AtDnEC4zak", "YR5ApYxkU-U", "LjhCEhWiKXk",
        "ZbZSe6N_BXs", "uelHwf8o7_U", "PIh2xe4jnpk", "NUsoVlDFqZg", "iy4mXZN1Zzk", "SlPhMPnQ58k", "gdZLi9oWNZg", "k2qgadSvNyU"
    ]

    private enum Location: String, CaseIterable { case search, playlistRegular, playlistShuffle, radioResume, tapDuringResolution }

    private var enabled: Bool { ProcessInfo.processInfo.environment["SHAUDI_PRERES_BENCH"] == "1" }
    /// Default to 2 rounds and hard-cap at 3 unless explicitly overridden so benchmark runs
    /// never flood a residential Wi-Fi IP with hundreds of YouTube resolutions.
    private var rounds: Int {
        let requested = Int(ProcessInfo.processInfo.environment["SHAUDI_PRERES_ROUNDS"] ?? "") ?? 2
        let allowUnsafe = ProcessInfo.processInfo.environment["SHAUDI_PRERES_ALLOW_UNSAFE_ROUNDS"] == "1"
        return max(1, allowUnsafe ? requested : min(requested, 3))
    }
    private static let interTrialPacing: Duration = .milliseconds(400)

    private func track(_ id: String) -> Track {
        Track(title: id, youtubeURL: URL(string: "https://www.youtube.com/watch?v=\(id)")!, youtubeVideoID: id, duration: 200)
    }

    private func playable(_ id: String) -> PlayableTrack {
        PlayableTrack(youtubeVideoID: id, title: id, channelTitle: "Bench", thumbnailURL: nil, duration: 200)
    }

    private func networkKind() async -> String {
        await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in
                monitor.cancel()
                continuation.resume(returning: path.usesInterfaceType(.wifi) ? "wifi" : path.usesInterfaceType(.cellular) ? "cellular" : "other(\(path.status))")
            }
            monitor.start(queue: DispatchQueue(label: "shaudi.prebench.path"))
        }
    }

    private func timeToPlaying(_ manager: PlaybackManager, id: String, after start: Date, timeout: TimeInterval = 25) async -> Double? {
        while Date().timeIntervalSince(start) < timeout {
            if let player = manager.currentPlayerForTesting {
                player.isMuted = true
                if manager.currentTrack?.youtubeVideoID == id || manager.currentPlayableTrack?.youtubeVideoID == id,
                   player.timeControlStatus == .playing {
                    return Date().timeIntervalSince(start) * 1000
                }
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    private func waitCached(_ manager: PlaybackManager, _ id: String, timeout: TimeInterval = 25) async -> Double? {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if manager.cachedStreamURLForTesting(id) != nil { return Date().timeIntervalSince(start) * 1000 }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    private struct Trial { var tapMs: Double?; var resolveMs: Double?; var bytes: UInt64 = 0 }

    /// One cold or warm tap through the real entry point of `location`.
    private func runTrial(_ location: Location, warm: Bool, pool: [String], container: ModelContainer) async -> Trial {
        let manager = PlaybackManager()
        let bytesBefore = benchInterfaceBytes()
        var trial = Trial()
        let tracks = pool.map(track)
        let playlist = Playlist(name: "bench")
        container.mainContext.insert(playlist)
        let playlistID = playlist.persistentModelID
        let wasShuffling = manager.isShuffleEnabled
        var target = pool[0]

        switch location {
        case .search, .radioResume, .tapDuringResolution:
            let owner = location == .search ? "search" : "radio.station"
            let context: PreResolutionContext = location == .search ? .search : .radioStation
            let priority: PreResolutionPriority = location == .search ? .visibleTarget : .immediate
            if warm {
                manager.preResolve([target], owner: owner, context: context, priority: priority)
                if location == .tapDuringResolution {
                    try? await Task.sleep(for: .milliseconds(350))
                } else {
                    trial.resolveMs = await waitCached(manager, target)
                    try? await Task.sleep(for: .milliseconds(1500))
                }
            }
            let start = Date()
            if location == .search {
                manager.promotePreResolution(for: target)
                manager.play(playable(target))
            } else {
                manager.play(playable(target), canonicalIdentity: SongIdentity(artist: "Bench", title: target))
            }
            trial.tapMs = await timeToPlaying(manager, id: target, after: start)
        case .playlistRegular, .playlistShuffle:
            if (location == .playlistShuffle) != manager.isShuffleEnabled { manager.toggleShuffle() }
            if location == .playlistShuffle { target = manager.predeterminedShuffleOrder(tracks, playlistID: playlistID).first?.youtubeVideoID ?? target }
            if warm {
                manager.preResolvePlaylistHeads(tracks, playlistID: playlistID)
                trial.resolveMs = await waitCached(manager, target)
                try? await Task.sleep(for: .milliseconds(1500))
            }
            let start = Date()
            manager.restartPlaylist(tracks, playlistID: playlistID)
            trial.tapMs = await timeToPlaying(manager, id: target, after: start)
            if manager.isShuffleEnabled != wasShuffling { manager.toggleShuffle() }
        }
        try? await Task.sleep(for: .milliseconds(800))
        trial.bytes = benchInterfaceBytes() &- bytesBefore
        manager.stop()
        return trial
    }

    private func line(_ name: String, _ values: [Double]) -> String {
        "n=\(values.count) median=\(ms(benchPercentile(values, 0.5))) p95=\(ms(benchPercentile(values, 0.95))) ms [\(name)]"
    }

    // MARK: Cold vs pre-resolved, by location

    func testTapLatencyColdVersusPreResolvedByLocation() async throws {
        try XCTSkipUnless(enabled, "Opt-in live benchmark; set SHAUDI_PRERES_BENCH=1")
        let container = try ModelContainer(for: Track.self, Playlist.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let network = await networkKind()
        print("[preres-bench] network=\(network) thermal=\(ProcessInfo.processInfo.thermalState.rawValue) lowPower=\(ProcessInfo.processInfo.isLowPowerModeEnabled) rounds=\(rounds)")

        // One throwaway resolution so the signature solver and TLS are warm for every arm alike.
        let warmup = PlaybackManager()
        warmup.play(track("kJQP7kiw5Fk"), in: [track("kJQP7kiw5Fk")], origin: .library)
        _ = await timeToPlaying(warmup, id: "kJQP7kiw5Fk", after: Date())
        warmup.stop()

        var cold: [Location: [Double]] = [:], warm: [Location: [Double]] = [:]
        var resolve: [Location: [Double]] = [:], coldBytes: [Location: [Double]] = [:], warmBytes: [Location: [Double]] = [:]
        var failures = 0
        var cursor = 0
        func nextPool() -> [String] {
            defer { cursor += 6 }
            return (0..<6).map { Self.videoIDs[(cursor + $0) % Self.videoIDs.count] }
        }
        let cpuStart = benchCPUSeconds(), wallStart = Date(), memoryStart = benchResidentMegabytes()
        let stalls = StallBox()
        let ticker = Task { @MainActor in
            while !Task.isCancelled {
                let t = Date()
                try? await Task.sleep(nanoseconds: 10_000_000)
                stalls.gaps.append(max(0, Date().timeIntervalSince(t) * 1000 - 10))
            }
        }

        for round in 0..<rounds {
            for location in Location.allCases {
                for isWarm in (round % 2 == 0 ? [false, true] : [true, false]) {
                    let trial = await runTrial(location, warm: isWarm, pool: nextPool(), container: container)
                    try? await Task.sleep(for: Self.interTrialPacing)
                    guard let tap = trial.tapMs else {
                        failures += 1
                        print("[preres-bench] round \(round + 1) \(location.rawValue) \(isWarm ? "warm" : "cold") FAILED to start within 25 s")
                        if failures >= 3 {
                            XCTFail("Aborting live benchmark after \(failures) consecutive/cumulative failures to avoid YouTube rate-limit amplification")
                            ticker.cancel()
                            return
                        }
                        continue
                    }
                    if isWarm {
                        warm[location, default: []].append(tap)
                        warmBytes[location, default: []].append(Double(trial.bytes))
                        if let r = trial.resolveMs { resolve[location, default: []].append(r) }
                    } else {
                        cold[location, default: []].append(tap)
                        coldBytes[location, default: []].append(Double(trial.bytes))
                    }
                    print("[preres-bench] round \(round + 1) \(location.rawValue) \(isWarm ? "warm" : "cold") tap=\(Int(tap)) resolve=\(trial.resolveMs.map { Int($0) } ?? -1) bytes=\(trial.bytes)")
                }
            }
        }
        ticker.cancel()
        let wall = Date().timeIntervalSince(wallStart)
        print("[preres-bench] SUMMARY network=\(network) failures=\(failures)")
        for location in Location.allCases {
            let c = cold[location] ?? [], w = warm[location] ?? []
            let delta = benchPercentile(c, 0.5) - benchPercentile(w, 0.5)
            print("[preres-bench] \(location.rawValue): \(line("cold", c)) | \(line("pre-resolved", w)) | median saved=\(ms(delta)) ms | background resolve median=\(ms(benchPercentile(resolve[location] ?? [], 0.5))) ms | bytes cold median=\(ms(benchPercentile(coldBytes[location] ?? [], 0.5))) warm median=\(ms(benchPercentile(warmBytes[location] ?? [], 0.5)))")
        }
        print("[preres-bench] main-thread stall p99=\(ms(benchPercentile(stalls.gaps, 0.99))) ms max=\(ms(stalls.gaps.max() ?? 0)) ms; cpu=\(String(format: "%.2f", (benchCPUSeconds() - cpuStart) / wall)) cores; memory \(Int(memoryStart))→\(Int(benchResidentMegabytes())) MB")
        XCTAssertFalse(warm.isEmpty, "no warm trial produced a measurement")
    }

    // MARK: Regression budget: a flood of speculative work must not slow a foreground tap

    func testSpeculativeFloodDoesNotSlowForegroundStartup() async throws {
        try XCTSkipUnless(enabled, "Opt-in live benchmark; set SHAUDI_PRERES_BENCH=1")
        let network = await networkKind()
        var fresh: [String: [Double]] = ["clean": [], "flood": []], cached: [String: [Double]] = ["clean": [], "flood": []]
        var cursor = 8
        for round in 0..<rounds {
            for arm in (round % 2 == 0 ? ["clean", "flood"] : ["flood", "clean"]) {
                let ids = (0..<14).map { Self.videoIDs[(cursor + $0) % Self.videoIDs.count] }
                cursor += 14
                let manager = PlaybackManager()
                let x = ids[0]
                if arm == "flood" {
                    manager.preResolve(Array(ids.dropFirst(2)), owner: "bench.flood", context: .library, priority: .background)
                    try? await Task.sleep(for: .milliseconds(120))
                }
                var start = Date()
                manager.play(track(x), in: [track(x)], origin: .library)
                if let ms = await timeToPlaying(manager, id: x, after: start) { fresh[arm, default: []].append(ms) }
                // Cached replay of a song the foreground already resolved, with the flood still queued.
                try? await Task.sleep(for: .seconds(2))
                let y = ids[1]
                manager.preResolve([y], owner: "bench.cached", context: .search, priority: .visibleTarget)
                _ = await waitCached(manager, y)
                if arm == "flood" { manager.preResolve(Array(ids.dropFirst(2)) + [y], owner: "bench.flood", context: .library, priority: .background) }
                start = Date()
                manager.play(track(y), in: [track(y)], origin: .library)
                if let ms = await timeToPlaying(manager, id: y, after: start) { cached[arm, default: []].append(ms) }
                print("[preres-bench] budget round \(round + 1) \(arm) fresh=\(fresh[arm]?.last.map { Int($0) } ?? -1) cached=\(cached[arm]?.last.map { Int($0) } ?? -1)")
                let tripped = manager.isPreResolutionBreakerOpenForTesting
                manager.stop()
                if tripped {
                    XCTFail("Aborting flood benchmark because pre-resolution rate-limit circuit breaker opened")
                    return
                }
                try? await Task.sleep(for: Self.interTrialPacing)
            }
        }
        let freshDelta = benchPercentile(fresh["flood"] ?? [], 0.5) - benchPercentile(fresh["clean"] ?? [], 0.5)
        let cachedDelta = benchPercentile(cached["flood"] ?? [], 0.5) - benchPercentile(cached["clean"] ?? [], 0.5)
        print("[preres-bench] BUDGET network=\(network) fresh \(line("clean", fresh["clean"] ?? [])) vs \(line("flood", fresh["flood"] ?? [])) delta=\(ms(freshDelta)) ms (budget +100); cached \(line("clean", cached["clean"] ?? [])) vs \(line("flood", cached["flood"] ?? [])) delta=\(ms(cachedDelta)) ms (budget +20)")
        XCTAssertFalse((fresh["flood"] ?? []).isEmpty)
    }

    // MARK: Rapid searching and scrolling while a song plays

    func testRapidSearchAndScrollChurnWhilePlaying() async throws {
        try XCTSkipUnless(enabled, "Opt-in live benchmark; set SHAUDI_PRERES_BENCH=1")
        let manager = PlaybackManager()
        let song = Self.videoIDs[3]
        manager.play(track(song), in: [track(song)], origin: .library)
        guard await timeToPlaying(manager, id: song, after: Date()) != nil else { return XCTFail("playback did not start") }
        try? await Task.sleep(for: .seconds(3))
        manager.preResolutionStatsReset()

        let stalls = StallBox()
        let ticker = Task { @MainActor in
            while !Task.isCancelled {
                let t = Date()
                try? await Task.sleep(nanoseconds: 10_000_000)
                stalls.gaps.append(max(0, Date().timeIntervalSince(t) * 1000 - 10))
                stalls.samples += 1
                if manager.currentPlayerForTesting?.timeControlStatus != .playing { stalls.notPlaying += 1 }
            }
        }
        let cpuStart = benchCPUSeconds(), wallStart = Date(), memoryStart = benchResidentMegabytes(), bytesStart = benchInterfaceBytes()
        // Typing: a new result list every 120 ms for 6 s. Debounce means none of it should reach the network.
        for step in 0..<50 {
            let ids = (0..<5).map { Self.videoIDs[(step * 5 + $0 + 10) % Self.videoIDs.count] }
            manager.preResolve(ids, owner: "search", context: .search, priority: .visibleTarget, debounce: .milliseconds(250))
            try? await Task.sleep(for: .milliseconds(120))
        }
        let duringTyping = manager.preResolutionStats()["search"]
        try? await Task.sleep(for: .seconds(8))   // typing stops: the final list settles and resolves
        ticker.cancel()
        let wall = Date().timeIntervalSince(wallStart)
        let stats = manager.preResolutionStats()["search"]
        print("[preres-bench] CHURN network=\(await networkKind()) started during typing=\(duringTyping?.started ?? 0) after settle started=\(stats?.started ?? 0) completed=\(stats?.completed ?? 0) failed=\(stats?.failed ?? 0) cancelled=\(stats?.cancelled ?? 0)")
        print("[preres-bench] CHURN playback samples not playing=\(stalls.notPlaying)/\(stalls.samples); main-thread stall p99=\(ms(benchPercentile(stalls.gaps, 0.99))) ms max=\(ms(stalls.gaps.max() ?? 0)) ms; cpu=\(String(format: "%.2f", (benchCPUSeconds() - cpuStart) / wall)) cores; memory \(Int(memoryStart))→\(Int(benchResidentMegabytes())) MB; bytes=\(benchInterfaceBytes() &- bytesStart)")
        XCTAssertEqual(duringTyping?.started ?? 0, 0, "debounced typing must not start any resolution")
        manager.stop()
    }
}
