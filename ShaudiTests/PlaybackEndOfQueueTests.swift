import AVFoundation
import XCTest
@testable import Shaudi

/// The end of the queue keeps the queue; Radio may carry on within a bounded wait;
/// a stream that fails during an interruption recovers once it ends.
@MainActor
final class PlaybackEndOfQueueTests: XCTestCase {
    private func track(_ id: String) -> Track {
        Track(
            title: id,
            youtubeURL: URL(string: "https://www.youtube.com/watch?v=\(id)")!,
            youtubeVideoID: id,
            duration: 215
        )
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        let deadline = Date.now.addingTimeInterval(5)
        while Date.now < deadline, !condition() {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(condition(), "Condition was not reached")
    }

    private var resolved: [String] = []

    /// Plays the last of `ids`, then completes it naturally.
    private func completeLast(_ ids: [String], radio: Bool = false) -> (PlaybackManager, [Track]) {
        let tracks = ids.map(track)
        let manager = PlaybackManager()
        manager.testStreamURLProvider = { [weak self] videoID in
            self?.resolved.append(videoID)
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        }
        if radio {
            manager.testRadioRefill = {}
            manager.startRecommendationSessionForTesting(anchor: RecommendationSeed(
                youtubeVideoID: ids[0], rawTitle: "Song", displayedArtist: "Artist",
                sourceChannel: "Artist", userArtistOverride: nil
            ))
            manager.seedRecommendationQueueForTesting(
                tracks: tracks, currentIndex: tracks.count - 1, identitiesByVideoID: [:]
            )
        } else {
            manager.seedQueueForTesting(tracks: tracks, currentIndex: tracks.count - 1)
        }
        let item = AVPlayerItem(url: URL(string: "https://example.com/a.m4a")!)
        let requestID = UUID()
        manager.seedInterruptionStateForTesting(
            state: .playing, requestID: requestID, player: AVPlayer(playerItem: item)
        )
        manager.triggerPlaybackCompletionForTesting(for: item, requestID: requestID, source: .normalEnd)
        return (manager, tracks)
    }

    private func recommendation(_ videoID: String) -> ResolvedRecommendation {
        ResolvedRecommendation(
            artist: "Other", title: videoID, match: 0.9,
            youtubeResult: YouTubeSearchResult(
                youtubeVideoID: videoID, title: "Other - \(videoID)",
                channelTitle: "Other", thumbnailURL: nil, duration: 180
            )
        )
    }

    func testNaturalEndKeepsQueueAndPlayRestartsTheLastSong() async {
        let (manager, tracks) = completeLast(["a", "b"])

        XCTAssertEqual(manager.state, .paused)
        XCTAssertEqual(manager.queue.map(\.youtubeVideoID), ["a", "b"])
        XCTAssertEqual(manager.currentIndex, 1)
        XCTAssertTrue(manager.currentTrack === tracks[1])
        XCTAssertNil(manager.currentPlayerForTesting)
        XCTAssertFalse(manager.isWaitingForRadioForTesting)

        manager.togglePlayback()
        XCTAssertEqual(manager.currentIndex, 1)
        await waitUntil { resolved == ["b"] }

        manager.stop()  // Stop remains the one action that clears the queue.
        XCTAssertTrue(manager.queue.isEmpty)
    }

    func testRadioThatRefillsInTimeCarriesOn() async {
        let (manager, _) = completeLast(["s", "r1"], radio: true)
        XCTAssertTrue(manager.isWaitingForRadioForTesting)
        XCTAssertEqual(manager.state, .paused)

        manager.appendRecommendationsForTesting(
            [recommendation("r2")], seed: PlayableTrack(track: track("r1"))
        )

        XCTAssertEqual(manager.queue.map(\.youtubeVideoID), ["s", "r1", "r2"])
        XCTAssertEqual(manager.currentIndex, 2)
        XCTAssertFalse(manager.isWaitingForRadioForTesting)
        await waitUntil { resolved == ["r2"] }
        manager.stop()
    }

    func testRadioWaitIsBoundedAndLateSongsDoNotStartPlayback() async {
        let tracks = ["s", "r1"].map(track)
        let manager = PlaybackManager()
        var refills = 0
        manager.testRadioRefill = { refills += 1 }
        manager.testRadioContinuationLimit = 0.2
        manager.testStreamURLProvider = { _ in
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        }
        manager.startRecommendationSessionForTesting(anchor: RecommendationSeed(
            youtubeVideoID: "s", rawTitle: "Song", displayedArtist: "Artist",
            sourceChannel: "Artist", userArtistOverride: nil
        ))
        manager.seedRecommendationQueueForTesting(tracks: tracks, currentIndex: 1, identitiesByVideoID: [:])
        let item = AVPlayerItem(url: URL(string: "https://example.com/a.m4a")!)
        let requestID = UUID()
        manager.seedInterruptionStateForTesting(
            state: .playing, requestID: requestID, player: AVPlayer(playerItem: item)
        )
        manager.triggerPlaybackCompletionForTesting(for: item, requestID: requestID, source: .normalEnd)
        XCTAssertEqual(refills, 1, "One refill attempt")

        await waitUntil { !manager.isWaitingForRadioForTesting }
        manager.appendRecommendationsForTesting(
            [recommendation("r2")], seed: PlayableTrack(track: tracks[1])
        )

        XCTAssertEqual(manager.state, .paused, "Late songs are queued, not played")
        XCTAssertEqual(manager.currentIndex, 1)
        XCTAssertEqual(manager.queue.map(\.youtubeVideoID), ["s", "r1", "r2"])
    }

    func testStreamFailingDuringInterruptionRecoversWhenItEnds() async {
        let tracks = ["a", "b"].map(track)
        let manager = PlaybackManager()
        manager.testStreamURLProvider = { [weak self] videoID in
            self?.resolved.append(videoID)
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        }
        manager.seedQueueForTesting(tracks: tracks, currentIndex: 0)
        let item = AVPlayerItem(url: URL(string: "https://example.com/a.m4a")!)
        let requestID = UUID()
        manager.seedInterruptionStateForTesting(
            state: .paused, requestID: requestID,
            wasPlayingBeforeInterruption: true, player: AVPlayer(playerItem: item)
        )

        manager.failPlayerItemForTesting(item, requestID: requestID)
        XCTAssertEqual(manager.state, .paused, "No permanent error while interrupted")
        XCTAssertNil(manager.currentPlayerForTesting)

        manager.handleAudioSessionInterruption(type: .ended, options: .shouldResume)
        await waitUntil { resolved == ["a"] }
        XCTAssertFalse(manager.state.hasFailed)
        XCTAssertEqual(manager.currentIndex, 0)
        XCTAssertEqual(manager.queue.map(\.youtubeVideoID), ["a", "b"])
        manager.stop()
    }

    func testStreamFailingDuringInterruptionWithoutResumeWaitsForPlay() async {
        let manager = PlaybackManager()
        manager.testStreamURLProvider = { [weak self] videoID in
            self?.resolved.append(videoID)
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        }
        manager.seedQueueForTesting(tracks: [track("a")], currentIndex: 0)
        let item = AVPlayerItem(url: URL(string: "https://example.com/a.m4a")!)
        let requestID = UUID()
        manager.seedInterruptionStateForTesting(
            state: .paused, requestID: requestID,
            wasPlayingBeforeInterruption: true, player: AVPlayer(playerItem: item)
        )
        manager.failPlayerItemForTesting(item, requestID: requestID)
        manager.handleAudioSessionInterruption(type: .ended, options: [])

        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(resolved.isEmpty, "No automatic restart without shouldResume")
        XCTAssertEqual(manager.state, .paused)

        manager.togglePlayback()
        await waitUntil { resolved == ["a"] }
        manager.stop()
    }
}
