//
//  Phase1ReliabilityTests.swift
//  ShaudiTests
//

import AVFoundation
import Foundation
import XCTest
@testable import Shaudi

final class Phase1ReliabilityTests: XCTestCase {
    private func signedURL(id: String, hostSuffix: String = "wifi") -> URL {
        let expiry = Int(Date.now.addingTimeInterval(5 * 3600).timeIntervalSince1970)
        return URL(string: "https://manifest-\(hostSuffix).googlevideo.com/api/manifest/hls_playlist/expire/\(expiry)/id/\(id)/itag/234/file/index.m3u8")!
    }

    private func makeTrack(
        videoID: String,
        title: String = "Test Song",
        channel: String? = "Test Artist",
        duration: TimeInterval? = 210
    ) -> Track {
        Track(
            title: title,
            youtubeURL: URL(string: "https://www.youtube.com/watch?v=\(videoID)")!,
            youtubeVideoID: videoID,
            channelTitle: channel,
            duration: duration
        )
    }

    // MARK: 1. Prepared-next forward buffer policy is not overwritten by activeForwardBuffer

    func testPreparedNextHonorsPreparedForwardBufferPolicyInsteadOfActiveBuffer() {
        let current = makeTrack(videoID: "curr0000001")
        let next = makeTrack(videoID: "next0000002")
        let manager = PlaybackManager(streamCacheFileURL: nil)
        manager.changeNetworkRouteForTesting(to: .wifi)
        manager.testPreResolutionConditions = PreResolutionConditions(route: .wifi)
        manager.seedQueueForTesting(tracks: [current, next], currentIndex: 0)
        manager.seedCachedStreamForTesting(
            videoID: next.youtubeVideoID,
            url: signedURL(id: next.youtubeVideoID),
            route: .wifi
        )

        manager.beginPreResolvingNextTrackForTesting()

        let expected = PlaybackBufferPolicy.preparedNextForwardBuffer(
            for: PreResolutionConditions(route: .wifi)
        )
        XCTAssertEqual(manager.preparedNextVideoIDForTesting, next.youtubeVideoID)
        XCTAssertEqual(
            manager.preparedNextBufferDurationForTesting ?? -1,
            expected,
            accuracy: 0.001,
            "Prepared-next AVPlayerItem must retain preparedNextForwardBuffer instead of being overwritten with activeForwardBuffer (0)"
        )
        XCTAssertEqual(manager.preparedNextRouteForTesting, .wifi)
    }

    // MARK: 2. Wi-Fi <-> Cellular route switch invalidates stale IP-bound prepared-next and re-prepares cleanly

    func testWiFiToCellularRouteSwitchInvalidatesStalePreparedNextAndRepreparesOnCellular() async throws {
        let current = makeTrack(videoID: "currRoute01")
        let next = makeTrack(videoID: "nextRoute02")
        let manager = PlaybackManager(streamCacheFileURL: nil)
        manager.changeNetworkRouteForTesting(to: .wifi)

        let wifiURL = signedURL(id: next.youtubeVideoID, hostSuffix: "wifi")
        let cellularURL = signedURL(id: next.youtubeVideoID, hostSuffix: "cell")

        var resolvedOnCellular = false
        manager.testStreamURLProvider = { videoID in
            if videoID == next.youtubeVideoID {
                resolvedOnCellular = true
                return cellularURL
            }
            return self.signedURL(id: videoID, hostSuffix: "cell")
        }

        manager.seedQueueForTesting(tracks: [current, next], currentIndex: 0)
        manager.seedInterruptionStateForTesting(state: .playing, player: AVPlayer())
        let activePlayerBefore = manager.currentPlayerForTesting
        manager.seedCachedStreamForTesting(videoID: current.youtubeVideoID, url: signedURL(id: current.youtubeVideoID, hostSuffix: "wifi"), route: .wifi)
        manager.seedCachedStreamForTesting(videoID: next.youtubeVideoID, url: wifiURL, route: .wifi)
        let (stalePreparedPlayer, _) = manager.seedPreparedNextForTesting(
            track: next,
            queueIndex: 1,
            url: wifiURL,
            route: .wifi
        )
        XCTAssertEqual(manager.preparedNextRouteForTesting, .wifi)

        // Switch Wi-Fi -> Cellular while song 1 is playing.
        manager.changeNetworkRouteForTesting(to: .cellular)

        // Wait briefly for the new cellular pre-resolution task to finish preparing the replacement item.
        for _ in 0..<25 where manager.preparedNextRouteForTesting != .cellular {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }

        XCTAssertTrue(manager.currentPlayerForTesting === activePlayerBefore, "Active playback must never be disrupted by route switch")
        XCTAssertTrue(manager.hasRawCachedStreamForTesting(current.youtubeVideoID), "Route change must not eagerly evict active track cache")
        XCTAssertNil(manager.cachedStreamURLForTesting(current.youtubeVideoID), "Reusing a Wi-Fi-bound URL on cellular must still be rejected if recovery runs")
        XCTAssertTrue(resolvedOnCellular, "Stale Wi-Fi prepared-next must trigger a fresh resolution on cellular")
        XCTAssertEqual(manager.preparedNextRouteForTesting, .cellular, "Re-prepared next item must carry the new cellular route")
        XCTAssertEqual(manager.cachedStreamURLForTesting(next.youtubeVideoID), cellularURL)
        let taken = manager.takePreparedNextForTesting(queueIndex: 1, track: next)
        XCTAssertNotNil(taken)
        XCTAssertFalse(taken?.0 === stalePreparedPlayer, "Must hand off fresh cellular prepared player, not stale Wi-Fi player")
    }

    func testInitialNetworkPathMismatchEvictsPersistedPreparedNext() {
        let current = makeTrack(videoID: "initCurr001")
        let next = makeTrack(videoID: "initNext002")
        let manager = PlaybackManager(streamCacheFileURL: nil)
        let wifiURL = signedURL(id: next.youtubeVideoID, hostSuffix: "wifi")

        manager.seedQueueForTesting(tracks: [current, next], currentIndex: 0)
        manager.seedCachedStreamForTesting(videoID: next.youtubeVideoID, url: wifiURL, route: .wifi)
        _ = manager.seedPreparedNextForTesting(track: next, queueIndex: 1, url: wifiURL, route: .wifi)

        // First NWPathMonitor callback reveals device is on cellular (previous == nil).
        manager.changeNetworkRouteForTesting(to: .cellular)

        XCTAssertNil(manager.cachedStreamURLForTesting(next.youtubeVideoID))
        XCTAssertNil(manager.preparedNextRouteForTesting)
    }

    // MARK: 3. Shared resolution protection vs unshared speculative cancellation

    func testCancellingSpeculativeResolutionNeverCancelsPromotedForegroundRequest() async throws {
        let manager = PlaybackManager(streamCacheFileURL: nil)
        let sharedVideoID = "sharedVid01"
        let disposableVideoID = "dispVid0002"
        let sharedURL = signedURL(id: sharedVideoID)

        var sharedContinuation: CheckedContinuation<URL, Error>?
        let cancelLock = NSLock()
        var disposableContinuation: CheckedContinuation<URL, Error>?
        var disposableCancelled = false
        let sharedStarted = expectation(description: "shared started")
        let disposableStarted = expectation(description: "disposable started")

        manager.testStreamURLProvider = { videoID in
            if videoID == sharedVideoID {
                return try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { cont in
                        sharedContinuation = cont
                        sharedStarted.fulfill()
                    }
                } onCancel: {
                    // Should NEVER fire once foreground joins!
                }
            } else {
                return try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
                        cancelLock.lock()
                        if disposableCancelled {
                            cancelLock.unlock()
                            cont.resume(throwing: CancellationError())
                        } else {
                            disposableContinuation = cont
                            cancelLock.unlock()
                            disposableStarted.fulfill()
                        }
                    }
                } onCancel: {
                    cancelLock.lock()
                    disposableCancelled = true
                    let pending = disposableContinuation
                    disposableContinuation = nil
                    cancelLock.unlock()
                    pending?.resume(throwing: CancellationError())
                }
            }
        }

        // 1. Start speculative resolution for sharedVideoID, then have foreground join it.
        let specTask = Task {
            try await manager.resolveStreamURLForTesting(sharedVideoID, speculative: true)
        }
        await fulfillment(of: [sharedStarted], timeout: 2.0)
        XCTAssertFalse(manager.isForegroundResolutionBusyForTesting)

        let fgTask = Task {
            try await manager.resolveStreamURLForTesting(sharedVideoID, speculative: false)
        }
        try? await Task.sleep(nanoseconds: 25_000_000)
        XCTAssertTrue(manager.isForegroundResolutionBusyForTesting, "Joining speculative task from foreground must promote source")

        // Attempting to cancel the speculative resolution must NOT cancel the promoted shared task!
        manager.cancelSpeculativeResolutionForTesting(sharedVideoID)
        try? await Task.sleep(nanoseconds: 25_000_000)

        sharedContinuation?.resume(returning: sharedURL)
        let fgResult = try await fgTask.value
        let specResult = try await specTask.value
        XCTAssertEqual(fgResult, sharedURL)
        XCTAssertEqual(specResult, sharedURL)

        // 2. Start an unshared speculative resolution and cancel it: must cancel immediately without tripping breaker!
        let dispTask = Task {
            try await manager.resolveStreamURLForTesting(disposableVideoID, speculative: true)
        }
        await fulfillment(of: [disposableStarted], timeout: 2.0)
        manager.cancelSpeculativeResolutionForTesting(disposableVideoID)

        do {
            _ = try await dispTask.value
            XCTFail("Expected unshared speculative resolution to cancel")
        } catch is CancellationError {
            // Expected
        }
        try? await Task.sleep(nanoseconds: 25_000_000)
        XCTAssertTrue(disposableCancelled, "Unshared speculative task must propagate cancellation immediately")
        XCTAssertFalse(manager.isPreResolutionBreakerOpenForTesting, "Cancellation must never trip the rate-limit circuit breaker")
    }

    // MARK: 4. PlayableTrack(track:) preserves originalTitle & originalChannel while keeping cleaned UI display

    func testPlayableTrackFromSavedTrackPreservesOriginalsAndRespectsArtistOverride() {
        let mvTrack = Track(
            title: "Adele - Hello (Official Music Video)",
            youtubeURL: URL(string: "https://www.youtube.com/watch?v=YQHsXMglC9A")!,
            youtubeVideoID: "YQHsXMglC9A",
            channelTitle: "AdeleVEVO",
            duration: 367
        )

        let playable = PlayableTrack(track: mvTrack)
        // Cleaned presentation preserved for UI
        XCTAssertEqual(playable.title, mvTrack.displayTitle)
        XCTAssertEqual(playable.channelTitle, mvTrack.displayArtist)
        // Original YouTube metadata preserved for identification, artwork, and lyrics MV detection!
        XCTAssertEqual(playable.originalTitle, "Adele - Hello (Official Music Video)")
        XCTAssertEqual(playable.originalChannel, "AdeleVEVO")
        XCTAssertEqual(playable.sourceTitle, "Adele - Hello (Official Music Video)")
        XCTAssertEqual(playable.sourceChannel, "AdeleVEVO")

        let lyricsReq = LyricsLookupRequest(playable: playable, track: mvTrack)
        XCTAssertEqual(lyricsReq.title, "Adele - Hello (Official Music Video)")
        XCTAssertEqual(lyricsReq.artist, "AdeleVEVO")
        XCTAssertTrue(
            LRCLIBLyricsProvider.looksLikeMusicVideo(rawTitle: lyricsReq.title, rawChannel: lyricsReq.artist),
            "Saved library music videos must retain MV cues for SponsorBlock and relaxed duration matching"
        )

        // Verify userArtistOverride still takes precedence for display AND lyrics artist while raw channel stays intact
        mvTrack.userArtistOverride = "Adele Adkins"
        let overriddenPlayable = PlayableTrack(track: mvTrack)
        XCTAssertEqual(overriddenPlayable.channelTitle, "Adele Adkins")
        XCTAssertEqual(overriddenPlayable.originalChannel, "AdeleVEVO")
        let overriddenLyricsReq = LyricsLookupRequest(playable: overriddenPlayable, track: mvTrack)
        XCTAssertEqual(overriddenLyricsReq.artist, "Adele Adkins")
    }
}
