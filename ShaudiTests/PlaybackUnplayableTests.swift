import AVFoundation
import SwiftData
import XCTest
import YouTubeKit
@testable import Shaudi

/// A song proven unplayable is skipped only when natural completion reached it.
@MainActor
final class PlaybackUnplayableTests: XCTestCase {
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

    /// Track at `current` is playing; `unplayable` IDs fail resolution, others never answer.
    private func managerCompleting(
        _ tracks: [Track],
        unplayable: Set<String>,
        error: Error = YouTubeKitError.videoUnavailable
    ) -> (PlaybackManager, [String]) {
        let manager = PlaybackManager()
        var resolved: [String] = []
        manager.testStreamURLProvider = { videoID in
            resolved.append(videoID)
            if unplayable.contains(videoID) { throw error }
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        }
        manager.seedQueueForTesting(tracks: tracks, currentIndex: 0)
        let item = AVPlayerItem(url: URL(string: "https://example.com/a.m4a")!)
        let requestID = UUID()
        manager.seedInterruptionStateForTesting(
            state: .playing, requestID: requestID, player: AVPlayer(playerItem: item)
        )
        manager.triggerPlaybackCompletionForTesting(for: item, requestID: requestID, source: .normalEnd)
        return (manager, resolved)
    }

    func testNaturalCompletionSkipsUnplayableSong() async {
        let tracks = ["a", "b", "c"].map(track)
        let (manager, _) = managerCompleting(tracks, unplayable: ["b"])

        await waitUntil { manager.currentIndex == 2 }
        XCTAssertEqual(manager.state, .resolving)
        manager.stop()
    }

    func testUnplayableLastSongShowsItsReason() async {
        let tracks = ["a", "b"].map(track)
        let (manager, _) = managerCompleting(tracks, unplayable: ["b"])
        await waitUntil { manager.state.hasFailed }
        XCTAssertEqual(manager.currentIndex, 1, "Nothing follows, so the failure is shown")
        XCTAssertEqual(manager.state, .failed("YouTube will not play this video: Video unavailable"))
    }

    func testSkipsAreBounded() async {
        let ids = ["a", "b", "c", "d", "e", "f"]
        let (manager, _) = managerCompleting(ids.map(track), unplayable: Set(ids.dropFirst()))

        await waitUntil { manager.state.hasFailed }
        XCTAssertEqual(manager.currentIndex, 4, "Three skips, then the fourth failure stays visible")
    }

    func testTransientFailureIsNotSkipped() async {
        let tracks = ["a", "b", "c"].map(track)
        let (manager, _) = managerCompleting(
            tracks, unplayable: ["b"], error: URLError(.notConnectedToInternet)
        )

        await waitUntil { manager.state.hasFailed }
        XCTAssertEqual(manager.currentIndex, 1)
        XCTAssertEqual(manager.state, .failed("YouTube can’t be reached. Check your connection, then try again."))
    }

    func testManuallySelectedUnplayableSongIsNotSkipped() async {
        let manager = PlaybackManager()
        manager.testStreamURLProvider = { _ in throw YouTubeKitError.videoAgeRestricted }
        let tracks = ["a", "b"].map(track)
        manager.play(tracks[0], in: tracks, origin: .library)

        await waitUntil { manager.state.hasFailed }
        XCTAssertEqual(manager.currentIndex, 0)
        XCTAssertEqual(
            manager.state,
            .failed("YouTube plays this video only to adults who are signed in.")
        )
    }

    // MARK: - Queue preservation

    private func ids(_ manager: PlaybackManager) -> [String] {
        manager.queue.map(\.youtubeVideoID)
    }

    func testRecoverableFailureRouteChangeAndRetryPreserveQueue() async {
        let tracks = ["a", "m1", "b", "c"].map(track)
        let manager = PlaybackManager()
        manager.testStreamURLProvider = { _ in throw URLError(.networkConnectionLost) }
        manager.seedQueueForTesting(tracks: tracks, currentIndex: 0, manualQueueCount: 1)
        let item = AVPlayerItem(url: URL(string: "https://example.com/a.m3u8")!)
        let requestID = UUID()
        manager.seedInterruptionStateForTesting(
            state: .playing, requestID: requestID, player: AVPlayer(playerItem: item)
        )
        manager.configureRecoveryForTesting(
            requestID: requestID, origin: .library, cachedURLOnly: false, hasStarted: true
        )
        manager.changeNetworkRouteForTesting(to: .wifi)

        XCTAssertTrue(manager.beginRecoveryForTesting(
            item: item, requestID: requestID, midTrack: true, currentPosition: 60
        ))
        manager.changeNetworkRouteForTesting(to: .cellular)
        await waitUntil { manager.state.hasFailed }

        XCTAssertEqual(ids(manager), ["a", "m1", "b", "c"])
        XCTAssertEqual(manager.currentIndex, 0)
        XCTAssertEqual(manager.manualQueueCount, 1)

        manager.togglePlayback()  // Retry, as in the mini player and track detail
        XCTAssertEqual(ids(manager), ["a", "m1", "b", "c"])
        XCTAssertEqual(manager.currentIndex, 0)
        XCTAssertEqual(manager.manualQueueCount, 1)
        XCTAssertTrue(manager.currentTrack === tracks[0])
        manager.stop()
    }

    func testAutomaticSkipKeepsRadioQueueIntact() async {
        let tracks = ["s", "r1", "r2", "r3"].map(track)
        let manager = PlaybackManager()
        manager.testStreamURLProvider = { videoID in
            if videoID == "r1" { throw YouTubeKitError.videoAgeRestricted }
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        }
        manager.seedRecommendationQueueForTesting(
            tracks: tracks, currentIndex: 0, identitiesByVideoID: [:]
        )
        let item = AVPlayerItem(url: URL(string: "https://example.com/s.m4a")!)
        let requestID = UUID()
        manager.seedInterruptionStateForTesting(
            state: .playing, requestID: requestID, player: AVPlayer(playerItem: item)
        )
        manager.triggerPlaybackCompletionForTesting(for: item, requestID: requestID, source: .normalEnd)

        await waitUntil { manager.currentIndex == 2 }
        XCTAssertEqual(ids(manager), ["s", "r1", "r2", "r3"])
        XCTAssertEqual(manager.playbackOriginForTesting, .recommendations)
        XCTAssertFalse(manager.state.hasFailed)
        manager.stop()
    }

    func testPlayNextAdditionIsNeverSkippedAndQueueIsKept() async {
        let tracks = ["a", "m1", "b"].map(track)
        let manager = PlaybackManager()
        manager.testStreamURLProvider = { _ in throw YouTubeKitError.videoUnavailable }
        manager.seedQueueForTesting(tracks: tracks, currentIndex: 0, manualQueueCount: 1)
        let item = AVPlayerItem(url: URL(string: "https://example.com/a.m4a")!)
        let requestID = UUID()
        manager.seedInterruptionStateForTesting(
            state: .playing, requestID: requestID, player: AVPlayer(playerItem: item)
        )
        manager.triggerPlaybackCompletionForTesting(for: item, requestID: requestID, source: .normalEnd)

        await waitUntil { manager.state.hasFailed }
        XCTAssertEqual(manager.currentIndex, 1, "The manual addition shows its failure")
        XCTAssertEqual(ids(manager), ["a", "m1", "b"])
    }

    func testShuffleTogglesKeepPlayNextAdditions() throws {
        let container = try ModelContainer(
            for: Track.self, Playlist.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let playlist = Playlist(name: "P")
        container.mainContext.insert(playlist)
        let tracks = ["a", "b", "c", "d"].map(track)
        let added = track("m1")
        let manager = PlaybackManager()
        manager.testStreamURLProvider = { _ in
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        }
        manager.play(tracks[0], in: tracks, origin: .playlist(playlist.persistentModelID))
        manager.playNext(added)

        manager.toggleShuffle()
        XCTAssertEqual(ids(manager).prefix(2), ["a", "m1"])
        XCTAssertEqual(Set(ids(manager)), ["a", "m1", "b", "c", "d"])
        XCTAssertEqual(manager.manualQueueCount, 1)

        manager.toggleShuffle()
        XCTAssertEqual(ids(manager), ["a", "m1", "b", "c", "d"])
        XCTAssertEqual(manager.currentIndex, 0)
        XCTAssertEqual(manager.manualQueueCount, 1)
        manager.stop()
    }
}
