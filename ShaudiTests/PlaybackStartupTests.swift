import AVFoundation
import MediaPlayer
import Network
import XCTest
@testable import Shaudi

/// Accepts connections and never answers, so an AVPlayerItem stays `.unknown`.
private final class SilentServer {
    private let listener: NWListener
    private var connections: [NWConnection] = []

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
    }

    func start() async throws -> URL {
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated {
                self?.connections.append(connection)
                connection.start(queue: .main)
            }
        }
        listener.start(queue: .main)
        for _ in 0..<200 {
            if let port = listener.port?.rawValue, port != 0 {
                return URL(string: "http://127.0.0.1:\(port)/audio.m4a")!
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw URLError(.cannotConnectToHost)
    }

    func stop() {
        listener.cancel()
        connections.forEach { $0.cancel() }
    }
}

/// An extraction that ignores cancellation, as YouTubeKit's requests do.
private final class Gate {
    private(set) var calls: [String] = []
    private var waiting: [String: [CheckedContinuation<URL, Never>]] = [:]

    func wait(_ videoID: String) async -> URL {
        calls.append(videoID)
        return await withCheckedContinuation { waiting[videoID, default: []].append($0) }
    }

    func open(_ videoID: String, with url: URL) {
        waiting.removeValue(forKey: videoID)?.forEach { $0.resume(returning: url) }
    }

    func openAll(with url: URL) {
        Array(waiting.keys).forEach { open($0, with: url) }
    }
}

@MainActor
final class PlaybackStartupTests: XCTestCase {
    private var server: SilentServer!
    private var hangingURL: URL!

    override func setUp() async throws {
        server = try SilentServer()
        hangingURL = try await server.start()
    }

    override func tearDown() async throws {
        server.stop()
    }

    private func track(
        _ id: String = "video000001",
        duration: TimeInterval = 215,
        start: TimeInterval? = nil,
        end: TimeInterval? = nil
    ) -> Track {
        Track(
            title: "silence",
            youtubeURL: URL(string: "https://www.youtube.com/watch?v=\(id)")!,
            youtubeVideoID: id,
            duration: duration,
            playbackStartTime: start,
            playbackEndTime: end
        )
    }

    private func waitUntil(
        seconds: TimeInterval = 5,
        _ condition: @MainActor () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let deadline = Date.now.addingTimeInterval(seconds)
        while Date.now < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Condition was not reached", file: file, line: line)
    }

    private func pause(_ milliseconds: Int = 100) async {
        try? await Task.sleep(for: .milliseconds(milliseconds))
    }

    private func assertTimedOut(_ manager: PlaybackManager, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(manager.state.hasFailed, "state=\(manager.state)", file: file, line: line)
        XCTAssertNil(manager.currentPlayerForTesting, file: file, line: line)
        XCTAssertFalse(manager.hasStartupDeadlineForTesting, file: file, line: line)
    }

    // MARK: - Every startup path ends

    func testFreshURLThatNeverBecomesReadyFailsAtTheDeadline() async {
        let manager = PlaybackManager()
        let song = track()
        manager.testStartupDeadline = 0.5
        manager.testStreamURLProvider = { _ in self.hangingURL }

        manager.play(song)
        await waitUntil { manager.currentPlayerForTesting != nil }
        XCTAssertEqual(manager.currentPlayerForTesting?.currentItem?.status, .unknown)
        await waitUntil { manager.state.hasFailed }

        assertTimedOut(manager)
        XCTAssertNil(manager.cachedStreamURLForTesting(song.youtubeVideoID))
        XCTAssertTrue(manager.currentTrack === song)
        XCTAssertEqual(manager.currentIndex, 0)
    }

    func testCachedURLThatNeverBecomesReadyFailsAndIsEvicted() async {
        let manager = PlaybackManager()
        let song = track()
        manager.testStartupDeadline = 0.5
        manager.seedSignedStreamForTesting(videoID: song.youtubeVideoID, url: hangingURL)

        manager.play(song)
        await waitUntil { manager.state.hasFailed }

        assertTimedOut(manager)
        XCTAssertNil(manager.cachedStreamURLForTesting(song.youtubeVideoID))
    }

    func testPreparedItemThatNeverBecomesReadyFails() async {
        let manager = PlaybackManager()
        let first = track()
        let next = track("video000002")
        manager.testStartupDeadline = 0.5
        manager.seedQueueForTesting(tracks: [first, next], currentIndex: 0)
        let (preparedPlayer, _) = manager.seedPreparedNextForTesting(track: next, queueIndex: 1, url: hangingURL)

        manager.nextTrack()
        XCTAssertTrue(manager.currentPlayerForTesting === preparedPlayer)
        await waitUntil { manager.state.hasFailed }

        assertTimedOut(manager)
        XCTAssertEqual(manager.currentIndex, 1)
    }

    func testJoinedExtractionThatNeverReturnsFailsAtTheDeadline() async {
        let manager = PlaybackManager()
        let song = track()
        let gate = Gate()
        defer { gate.openAll(with: hangingURL) }
        manager.testStartupDeadline = 0.5
        manager.testStreamURLProvider = { await gate.wait($0) }

        manager.play(song)
        manager.play(song) // Joins the extraction the first tap started.
        await waitUntil { manager.state.hasFailed }

        assertTimedOut(manager)
        XCTAssertEqual(gate.calls.count, 1)
    }

    func testRecoveryThatNeverResolvesFailsAtTheDeadline() async {
        let manager = PlaybackManager()
        let song = track()
        let gate = Gate()
        defer { gate.openAll(with: hangingURL) }
        let item = AVPlayerItem(url: hangingURL)
        let requestID = UUID()
        manager.testStartupDeadline = 0.5
        manager.testStreamURLProvider = { await gate.wait($0) }
        manager.seedQueueForTesting(tracks: [song], currentIndex: 0)
        manager.seedInterruptionStateForTesting(state: .playing, requestID: requestID, player: AVPlayer(playerItem: item))

        XCTAssertTrue(manager.beginRecoveryForTesting(item: item, requestID: requestID, midTrack: true, currentPosition: 80))
        await waitUntil { manager.state.hasFailed }

        assertTimedOut(manager)
        XCTAssertEqual(manager.currentIndex, 0)
    }

    func testResumeThatNeverPlaysFailsAtTheDeadline() async {
        let manager = PlaybackManager()
        let item = AVPlayerItem(url: hangingURL)
        manager.testStartupDeadline = 0.5
        manager.seedQueueForTesting(tracks: [track()], currentIndex: 0)
        manager.seedInterruptionStateForTesting(state: .paused, player: AVPlayer(playerItem: item))

        manager.togglePlayback()
        XCTAssertEqual(manager.state, .loading)
        await waitUntil { manager.state.hasFailed }

        assertTimedOut(manager)
    }

    // MARK: - The deadline leaves healthy attempts alone

    func testSlowStartupIsNotRestartedAtSevenSeconds() async {
        let manager = PlaybackManager()
        let song = track()
        var extractions = 0
        manager.testStreamURLProvider = { _ in extractions += 1; return self.hangingURL }
        manager.seedSignedStreamForTesting(videoID: song.youtubeVideoID, url: hangingURL)

        manager.play(song)
        let item = manager.currentPlayerForTesting?.currentItem
        await pause(8_000)

        XCTAssertEqual(manager.state, .loading)
        XCTAssertTrue(manager.currentPlayerForTesting?.currentItem === item)
        XCTAssertNotNil(manager.cachedStreamURLForTesting(song.youtubeVideoID))
        XCTAssertEqual(extractions, 0)
        manager.stop()
    }

    func testSuccessfulPlaybackCancelsTheStartupDeadline() async throws {
        let file = try silentAudioFile(seconds: 20)
        defer { try? FileManager.default.removeItem(at: file) }
        let manager = PlaybackManager()
        manager.testStartupDeadline = 3
        manager.testStreamURLProvider = { _ in file }

        manager.play(track(duration: 20))
        await waitUntil { manager.state == .playing }
        XCTAssertFalse(manager.hasStartupDeadlineForTesting)
        await pause(3_500)

        XCTAssertEqual(manager.state, .playing)
        manager.stop()
    }

    func testStaleDeadlineCannotAffectANewerTrack() async {
        let manager = PlaybackManager()
        let first = track()
        let second = track("video000002")
        manager.testStreamURLProvider = { _ in self.hangingURL }

        manager.testStartupDeadline = 0.5
        manager.play(first)
        await pause(300)
        manager.testStartupDeadline = 30
        manager.play(second)
        await pause(600)

        XCTAssertEqual(manager.state, .loading)
        XCTAssertTrue(manager.currentTrack === second)
        manager.stop()
        XCTAssertFalse(manager.hasStartupDeadlineForTesting)
    }

    // MARK: - Bounded extraction

    func testExtractionTimeoutEndsTheWaitAndLateResultIsDiscarded() async {
        let manager = PlaybackManager()
        let song = track()
        let gate = Gate()
        manager.testExtractionTimeout = 0.2
        manager.testStreamURLProvider = { await gate.wait($0) }

        manager.play(song)
        await waitUntil { manager.state.hasFailed }
        XCTAssertEqual(manager.state, .failed("YouTube took too long to answer. Try again."))

        gate.openAll(with: hangingURL)
        await pause()

        XCTAssertTrue(manager.state.hasFailed)
        XCTAssertNil(manager.currentPlayerForTesting)
        XCTAssertNil(manager.cachedStreamURLForTesting(song.youtubeVideoID))
    }

    func testJoinedExtractionTimeoutStartsOneFreshExtractionThenFails() async {
        let manager = PlaybackManager()
        let song = track()
        let gate = Gate()
        defer { gate.openAll(with: hangingURL) }
        manager.testExtractionTimeout = 0.2
        manager.testStreamURLProvider = { await gate.wait($0) }

        manager.play(song)
        manager.play(song)
        await waitUntil { manager.state.hasFailed }

        XCTAssertEqual(gate.calls.count, 2)
    }

    func testResultForASkippedTrackDoesNotTouchCurrentPlayback() async {
        let manager = PlaybackManager()
        let first = track()
        let second = track("video000002")
        let gate = Gate()
        defer { gate.openAll(with: hangingURL) }
        manager.testStreamURLProvider = { await gate.wait($0) }

        manager.play(first)
        await pause()
        manager.play(second)
        await pause()
        gate.open(first.youtubeVideoID, with: hangingURL)
        await pause()

        XCTAssertEqual(manager.state, .resolving)
        XCTAssertTrue(manager.currentTrack === second)
        XCTAssertNil(manager.currentPlayerForTesting)
        manager.stop()
    }

    func testReturningToATrackJoinsItsExtractionInsteadOfStartingAnother() async {
        let manager = PlaybackManager()
        let first = track()
        let second = track("video000002")
        let gate = Gate()
        defer { gate.openAll(with: hangingURL) }
        manager.testStreamURLProvider = { await gate.wait($0) }

        manager.play(first)
        await pause()
        manager.play(second)
        await pause()
        manager.play(first)
        gate.open(first.youtubeVideoID, with: hangingURL)
        await waitUntil { manager.currentPlayerForTesting != nil }

        XCTAssertEqual(gate.calls.filter { $0 == first.youtubeVideoID }.count, 1)
        manager.stop()
    }

    // MARK: - Primary player control

    func testRetryFromTheFailedStateKeepsQueueTrimAndOrigin() async {
        let manager = PlaybackManager()
        let song = track(start: 37, end: 180)
        let next = track("video000002")
        var extractions = 0
        manager.testStreamURLProvider = { _ in
            extractions += 1
            throw URLError(.cannotConnectToHost)
        }

        manager.play(song, in: [song, next], origin: .library)
        await waitUntil { manager.state.hasFailed }
        manager.togglePlayback()
        XCTAssertEqual(manager.state, .resolving)
        await waitUntil { manager.state.hasFailed }

        XCTAssertEqual(extractions, 2)
        XCTAssertEqual(manager.currentIndex, 0)
        XCTAssertEqual(manager.queue.map(\.youtubeVideoID), [song.youtubeVideoID, next.youtubeVideoID])
        XCTAssertTrue(manager.currentTrack === song)
        XCTAssertEqual(manager.currentPlayableTrack?.playbackStartTime, 37)
        XCTAssertEqual(manager.currentPlayableTrack?.playbackEndTime, 180)
        XCTAssertEqual(manager.playbackOriginForTesting, .library)
    }

    func testCancelWhileLoadingKeepsTheTrackAndPlayRestartsIt() async {
        let manager = PlaybackManager()
        let song = track()
        let next = track("video000002")
        let gate = Gate()
        defer { gate.openAll(with: hangingURL) }
        manager.testStreamURLProvider = { await gate.wait($0) }

        manager.play(song, in: [song, next], origin: .library)
        await pause()
        manager.togglePlayback()

        XCTAssertEqual(manager.state, .paused)
        XCTAssertFalse(manager.hasStartupDeadlineForTesting)
        gate.openAll(with: hangingURL)
        await pause()
        XCTAssertEqual(manager.state, .paused)
        XCTAssertNil(manager.currentPlayerForTesting)
        XCTAssertNil(manager.cachedStreamURLForTesting(song.youtubeVideoID))
        XCTAssertEqual(manager.currentIndex, 0)
        XCTAssertTrue(manager.currentTrack === song)

        manager.togglePlayback()
        XCTAssertEqual(manager.state, .resolving)
        await pause()
        XCTAssertEqual(gate.calls.count, 2)
        manager.stop()
    }

    // MARK: - Output device removal

    private func playingManager() -> (PlaybackManager, AVPlayer) {
        let manager = PlaybackManager()
        let player = AVPlayer(playerItem: AVPlayerItem(url: hangingURL))
        manager.seedQueueForTesting(tracks: [track()], currentIndex: 0)
        manager.seedInterruptionStateForTesting(state: .playing, player: player)
        player.play()
        return (manager, player)
    }

    func testHeadphoneRemovalPausesStateAndPlayerAndRemotePlayResumes() {
        let (manager, player) = playingManager()

        manager.handleAudioRouteChange(reason: .oldDeviceUnavailable)
        XCTAssertEqual(manager.state, .paused)
        XCTAssertEqual(player.rate, 0)

        XCTAssertEqual(manager.remotePlayForTesting(), .success)
        XCTAssertEqual(manager.state, .loading)
        XCTAssertEqual(player.rate, 1)
        manager.stop()
    }

    func testOtherRouteChangesKeepPlaying() {
        let (manager, player) = playingManager()

        for reason: AVAudioSession.RouteChangeReason in [.newDeviceAvailable, .categoryChange, .override] {
            manager.handleAudioRouteChange(reason: reason)
        }

        XCTAssertEqual(manager.state, .playing)
        XCTAssertEqual(player.rate, 1)
        manager.stop()
    }

    func testHeadphoneRemovalWhileResolvingDoesNotStartOnTheSpeaker() async {
        let manager = PlaybackManager()
        let gate = Gate()
        manager.testStreamURLProvider = { await gate.wait($0) }

        manager.play(track())
        await pause()
        manager.handleAudioRouteChange(reason: .oldDeviceUnavailable)
        gate.openAll(with: hangingURL)
        await waitUntil { manager.currentPlayerForTesting != nil }

        XCTAssertEqual(manager.state, .paused)
        XCTAssertEqual(manager.currentPlayerForTesting?.rate, 0)
        manager.stop()
    }

    func testHeadphoneRemovalDuringInterruptionCancelsAutoResume() {
        let (manager, player) = playingManager()
        manager.handleAudioSessionInterruption(type: .began)
        player.pause()

        manager.handleAudioRouteChange(reason: .oldDeviceUnavailable)
        manager.handleAudioSessionInterruption(type: .ended, options: .shouldResume)

        XCTAssertEqual(manager.state, .paused)
        XCTAssertEqual(player.rate, 0)
    }

    private func silentAudioFile(seconds: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("shaudi-silence-\(UUID()).caf")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(8_000 * seconds)))
        buffer.frameLength = buffer.frameCapacity // Zero-filled on allocation.
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }
}
