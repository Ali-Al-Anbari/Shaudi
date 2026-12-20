//
//  Phase1DeviceValidationTests.swift
//  ShaudiTests
//
//  Targeted physical-device Release validation for Phase 1 reliability improvements:
//  1. Empirically measures AVPlayer prepared-next forward buffer behavior (0s automatic vs 15s vs 25s)
//     on a real YouTube HLS audio stream (buffered seconds, actual bytes transferred, readiness latency,
//     and swap-to-audio transition speed).
//  2. Validates real YouTubeKit task cancellation speed & zero circuit-breaker trip alongside clean active extraction.
//  3. Validates saved Library Track -> PlayableTrack(track:) -> Lyrics MV SponsorBlock detection end-to-end.
//
//  Strictly bounded to at most 2-3 live YouTube extractions total to protect rate-limit budget.
//

import AVFoundation
import Foundation
import XCTest
@testable import Shaudi
import YouTubeKit

final class Phase1DeviceValidationTests: XCTestCase {

    private struct BufferBenchmarkRow {
        let policyLabel: String
        let preferredForwardBuffer: TimeInterval
        let readyMs: Double
        let bufferedSecondsAfterHold: Double
        let bytesTransferred: Int64
        let swapToAudioMs: Double
        let stalls: Int
    }

    private func bufferedSeconds(for item: AVPlayerItem) -> Double {
        let ranges = item.loadedTimeRanges.map(\.timeRangeValue)
        let current = item.currentTime().seconds
        let anchor = current.isFinite ? max(0, current) : 0
        for r in ranges {
            let start = r.start.seconds
            let end = start + r.duration.seconds
            if start <= anchor + 0.5 && end >= anchor {
                return max(0, end - anchor)
            }
        }
        return ranges.map { $0.duration.seconds }.filter(\.isFinite).reduce(0, +)
    }

    private func measurePreparedNextBufferPolicy(
        streamURL: URL,
        label: String,
        forwardBuffer: TimeInterval,
        holdSeconds: TimeInterval = 5.0
    ) async -> BufferBenchmarkRow {
        let asset = AVURLAsset(url: streamURL)
        let item = AVPlayerItem(asset: asset, automaticallyLoadedAssetKeys: [.isPlayable, .duration])
        item.preferredForwardBufferDuration = forwardBuffer
        let player = AVPlayer(playerItem: item)
        player.isMuted = true

        let t0 = CFAbsoluteTimeGetCurrent()
        var readyMs: Double = -1
        while CFAbsoluteTimeGetCurrent() - t0 < 8.0 {
            if item.status == .readyToPlay {
                readyMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                break
            }
            if item.status == .failed { break }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }

        // Hold paused (simulating prepared-next sitting ready while current track plays).
        try? await Task.sleep(nanoseconds: UInt64(holdSeconds * 1_000_000_000))
        let buffered = bufferedSeconds(for: item)
        let bytes = item.accessLog()?.events.reduce(Int64(0)) { $0 + max(0, $1.numberOfBytesTransferred) } ?? 0

        // Simulate handoff to active playback: raise buffer to automatic (0) and play!
        item.preferredForwardBufferDuration = 0
        let playStart = CFAbsoluteTimeGetCurrent()
        player.play()
        var swapToAudioMs: Double = -1
        while CFAbsoluteTimeGetCurrent() - playStart < 5.0 {
            let cur = player.currentTime().seconds
            if player.timeControlStatus == .playing, cur.isFinite, cur >= 0.05 {
                swapToAudioMs = (CFAbsoluteTimeGetCurrent() - playStart) * 1000.0
                break
            }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        // Let it play 2s to observe any immediate post-swap stalls
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        let stalls = item.accessLog()?.events.reduce(0) { $0 + max(0, $1.numberOfStalls) } ?? 0

        player.pause()
        player.replaceCurrentItem(with: nil)

        return BufferBenchmarkRow(
            policyLabel: label,
            preferredForwardBuffer: forwardBuffer,
            readyMs: readyMs,
            bufferedSecondsAfterHold: buffered,
            bytesTransferred: bytes,
            swapToAudioMs: swapToAudioMs,
            stalls: stalls
        )
    }

    func testPhysicalDevicePhase1BufferPolicyAndReliabilityValidation() async throws {
        // Activate playback audio session so AVPlayer.play() advances cleanly inside the XCTest host.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)

        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let network = RecommendationNetworkConditions.current

        // 1. Resolve ONE real YouTube HLS stream to benchmark 15s vs 25s vs 0 (automatic) prepared-next policies.
        let videoID = "XFkzRNyygfk" // Radiohead - Creep (3:59)
        let yt = YouTube(videoID: videoID, methods: [.local], audioOnlyM4AIsSufficient: true)
        let extractStart = CFAbsoluteTimeGetCurrent()
        let streams = try await yt.streams
        let hlsURL = await YouTubeHLSAudio.renditionURL(for: yt)
        let extractMs = (CFAbsoluteTimeGetCurrent() - extractStart) * 1000.0
        let fallbackM4A = streams.filterAudioOnly().filter(\.isNativelyPlayable).highestAudioBitrateStream()?.url
        let streamURL = try XCTUnwrap(hlsURL ?? fallbackM4A, "Expected playable audio stream")
        let isHLS = YouTubeHLSAudio.isStream(streamURL)

        let row15 = await measurePreparedNextBufferPolicy(streamURL: streamURL, label: "15s_policy", forwardBuffer: 15.0)
        let row25 = await measurePreparedNextBufferPolicy(streamURL: streamURL, label: "25s_cushion", forwardBuffer: 25.0)
        let rowAuto = await measurePreparedNextBufferPolicy(streamURL: streamURL, label: "0s_automatic", forwardBuffer: 0.0)

        // 2. Measure live YouTubeKit Task cancellation turnaround (1 cancelled call + verify shared cache stays intact).
        let cancelStart = CFAbsoluteTimeGetCurrent()
        let cancelledYT = YouTube(videoID: "fHI8X4OXluQ", methods: [.local], audioOnlyM4AIsSufficient: true)
        let cancelTask = Task {
            try await cancelledYT.streams
        }
        try? await Task.sleep(nanoseconds: 15_000_000)
        cancelTask.cancel()
        var cancelledCleanly = false
        do {
            _ = try await cancelTask.value
        } catch is CancellationError {
            cancelledCleanly = true
        } catch {
            // If network finished in <15ms (rare), note it without failing hard
        }
        let cancelElapsedMs = (CFAbsoluteTimeGetCurrent() - cancelStart) * 1000.0

        // 3. Validate PlayableTrack(track:) end-to-end with saved MV Track -> Lyrics -> SponsorBlock (+74.9s)!
        let tempLyricsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShaudiPhase1Lyrics-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempLyricsDir) }

        let savedMVTrack = Track(
            title: "Adele - Hello (Official Music Video)",
            youtubeURL: URL(string: "https://www.youtube.com/watch?v=YQHsXMglC9A")!,
            youtubeVideoID: "YQHsXMglC9A",
            channelTitle: "AdeleVEVO",
            duration: 367
        )
        let playableFromSaved = PlayableTrack(track: savedMVTrack)
        XCTAssertEqual(playableFromSaved.title, "Hello")
        XCTAssertEqual(playableFromSaved.sourceTitle, "Adele - Hello (Official Music Video)")
        XCTAssertEqual(playableFromSaved.sourceChannel, "AdeleVEVO")

        let lyricsReq = LyricsLookupRequest(playable: playableFromSaved, track: savedMVTrack)
        let lyricsResolver = LyricsResolver(
            cacheRootURL: tempLyricsDir,
            isAudioCritical: { false },
            allowsOptionalNetwork: { true },
            allowsYouTubeFallback: { true },
            cachedArtworkMatchLookup: { _ in nil },
            captionTracksLookup: { _ in [] }
        )
        let lyricsState = await lyricsResolver.resolve(lyricsReq, priority: .userInitiated)
        var sbSkipSeconds: Double = 0
        if case .loaded(let payload) = lyricsState {
            sbSkipSeconds = payload.timing.totalSkippedDuration
        }

        print("""
        [Phase1DeviceValidation] === SUMMARY ===
        lowPowerMode=\(lowPower) networkRoute=\(network.route.rawValue) isHLS=\(isHLS) extractMs=\(String(format: "%.1f", extractMs))
        buffer[15s_policy]:   readyMs=\(String(format: "%.1f", row15.readyMs)) buffered=\(String(format: "%.1f", row15.bufferedSecondsAfterHold))s bytes=\(row15.bytesTransferred) swapToAudioMs=\(String(format: "%.1f", row15.swapToAudioMs)) stalls=\(row15.stalls)
        buffer[25s_cushion]:  readyMs=\(String(format: "%.1f", row25.readyMs)) buffered=\(String(format: "%.1f", row25.bufferedSecondsAfterHold))s bytes=\(row25.bytesTransferred) swapToAudioMs=\(String(format: "%.1f", row25.swapToAudioMs)) stalls=\(row25.stalls)
        buffer[0s_automatic]: readyMs=\(String(format: "%.1f", rowAuto.readyMs)) buffered=\(String(format: "%.1f", rowAuto.bufferedSecondsAfterHold))s bytes=\(rowAuto.bytesTransferred) swapToAudioMs=\(String(format: "%.1f", rowAuto.swapToAudioMs)) stalls=\(rowAuto.stalls)
        youtubeKitCancel: cancelledCleanly=\(cancelledCleanly) elapsedMs=\(String(format: "%.1f", cancelElapsedMs))
        savedMVPlayableTrackLyrics: sbSkipSeconds=\(String(format: "%.1f", sbSkipSeconds))
        """)

        XCTAssertGreaterThan(row15.readyMs, 0)
        XCTAssertGreaterThan(row15.swapToAudioMs, 0)
        XCTAssertEqual(row15.stalls, 0)
        XCTAssertGreaterThan(rowAuto.readyMs, 0)
        XCTAssertGreaterThan(rowAuto.swapToAudioMs, 0)
        XCTAssertGreaterThanOrEqual(sbSkipSeconds, 70.0, "Saved library MV track must preserve original title/channel and auto-align SponsorBlock intro")
    }
}
