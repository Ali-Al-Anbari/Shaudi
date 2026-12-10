import AVFoundation
import Network
import XCTest
@testable import Shaudi

/// 60 s of AAC noise, the container and codec of the real streams. iOS reports
/// buffered audio for it in half-second steps.
private enum Fixture {
    static var cached: Data?

    static func audio() throws -> Data {
        if let cached { return cached }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("shaudi-stall-\(UUID()).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        do { // The file is finished when `file` is released.
            let file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 128_000
            ])
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 44_100))
            buffer.frameLength = 44_100
            for _ in 0..<60 {
                for channel in 0..<2 {
                    for frame in 0..<44_100 { buffer.floatChannelData![channel][frame] = .random(in: -0.01...0.01) }
                }
                try file.write(from: buffer)
            }
        }
        let data = try Data(contentsOf: url)
        cached = data
        return data
    }
}

/// Serves the fixture, holding back audio past `releasedSeconds`, which grows by
/// `speed` seconds of audio per second.
private final class AudioServer {
    private let listener: NWListener
    private var connections: [NWConnection] = []
    private var tasks: [Task<Void, Never>] = []
    private let audio: Data
    var releasedSeconds: Double
    var speed: Double

    init(releasedSeconds: Double, speed: Double) throws {
        self.releasedSeconds = releasedSeconds
        self.speed = speed
        audio = try Fixture.audio()
        listener = try NWListener(using: .tcp, on: .any)
    }

    func start() async throws -> URL {
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.connections.append(connection)
                self.tasks.append(Task { await self.serve(connection) })
            }
        }
        listener.start(queue: .main)
        tasks.append(Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self else { return }
                releasedSeconds += speed / 10
            }
        })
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
        tasks.forEach { $0.cancel() }
        connections.forEach { $0.cancel() }
    }

    private func serve(_ connection: NWConnection) async {
        connection.start(queue: .main)
        let request: String = await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                continuation.resume(returning: String(decoding: data ?? Data(), as: UTF8.self))
            }
        }
        var lower = 0
        var upper = audio.count - 1
        if let line = request.lowercased().components(separatedBy: "\r\n").first(where: { $0.hasPrefix("range:") }),
           let range = line.components(separatedBy: "bytes=").last {
            let ends = range.split(separator: "-", omittingEmptySubsequences: false)
            lower = Int(ends[0]) ?? 0
            if ends.count > 1, let end = Int(ends[1]) { upper = min(end, upper) }
        }
        let header = "HTTP/1.1 206 Partial Content\r\nContent-Type: audio/mp4\r\nAccept-Ranges: bytes\r\n"
            + "Content-Length: \(upper - lower + 1)\r\nContent-Range: bytes \(lower)-\(upper)/\(audio.count)\r\n"
            + "Connection: close\r\n\r\n"
        guard await send(Data(header.utf8), on: connection) else { return }

        var offset = lower
        while offset <= upper, !Task.isCancelled {
            // The index sits at the end of the file and is read first.
            let available = offset >= audio.count - 65_536
                ? audio.count
                : min(audio.count, Int(releasedSeconds / 60 * Double(audio.count)))
            let end = min(offset + 2_048, upper + 1, available)
            guard end > offset else {
                try? await Task.sleep(for: .milliseconds(50))
                continue
            }
            guard await send(audio.subdata(in: offset..<end), on: connection) else { return }
            offset = end
        }
    }

    private func send(_ data: Data, on connection: NWConnection) async -> Bool {
        await withCheckedContinuation { continuation in
            connection.send(content: data, completion: .contentProcessed { error in
                continuation.resume(returning: error == nil)
            })
        }
    }
}

/// Real playback, real stalls. One tick is 0.2 s, so a stall without progress
/// is acted on after about 3 s online and 12 s offline.
@MainActor
final class PlaybackStallTests: XCTestCase {
    private var servers: [AudioServer] = []
    private var manager: PlaybackManager!
    private var extractions = 0

    override func setUp() async throws {
        manager = PlaybackManager()
        manager.testStallTick = 0.2
        manager.testHealthyPlaybackInterval = 100
        extractions = 0
    }

    override func tearDown() async throws {
        manager.stop()
        servers.forEach { $0.stop() }
        servers = []
    }

    private func track(_ id: String = "video000001", start: TimeInterval? = nil, end: TimeInterval? = nil) -> Track {
        Track(
            title: "silence",
            youtubeURL: URL(string: "https://www.youtube.com/watch?v=\(id)")!,
            youtubeVideoID: id,
            duration: 60,
            playbackStartTime: start,
            playbackEndTime: end
        )
    }

    private func server(releasing seconds: Double = 90, speed: Double = 0) async throws -> (AudioServer, URL) {
        let server = try AudioServer(releasedSeconds: seconds, speed: speed)
        servers.append(server)
        return (server, try await server.start())
    }

    /// Each extraction gets the next URL; the last one repeats.
    private func provide(_ urls: [URL]) {
        manager.testStreamURLProvider = { _ in
            self.extractions += 1
            return urls[min(self.extractions, urls.count) - 1]
        }
    }

    private var position: TimeInterval { manager.currentPlayerForTesting?.currentTime().seconds ?? -1 }
    private var item: AVPlayerItem? { manager.currentPlayerForTesting?.currentItem }
    private var status: AVPlayer.TimeControlStatus? { manager.currentPlayerForTesting?.timeControlStatus }

    private func waitUntil(
        _ what: String,
        seconds: TimeInterval = 20,
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date.now.addingTimeInterval(seconds)
        while Date.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out: \(what); state=\(manager.state) position=\(position) extractions=\(extractions)")
        throw CancellationError()
    }

    private func sleep(_ seconds: Double) async throws {
        try await Task.sleep(for: .seconds(seconds))
    }

    private func waitForPlayback(_ what: String = "playback") async throws {
        try await waitUntil(what) { manager.state == .playing && status == .playing }
    }

    /// AVPlayer starts only while data is still arriving, so cut it off afterwards.
    private func cutOff(_ server: AudioServer) async throws {
        try await waitForPlayback()
        server.speed = 0
    }

    private func waitForStall() async throws {
        try await waitUntil("the buffer to run out") {
            manager.state == .playing && status == .waitingToPlayAtSpecifiedRate
        }
    }

    private func stalledPlayback(_ track: Track? = nil, then replacements: [URL] = []) async throws -> AudioServer {
        let (first, url) = try await server(releasing: 8, speed: 0.3)
        provide([url] + replacements)
        manager.play(track ?? self.track())
        try await cutOff(first)
        try await waitForStall()
        return first
    }

    // MARK: - Waiting is not failure

    func testTemporaryBufferingResumesTheSameItemWithoutRebuilding() async throws {
        let first = try await stalledPlayback()
        let stalledItem = item

        try await sleep(1.5)
        first.releasedSeconds = 60
        try await waitUntil("AVPlayer to resume by itself") { status == .playing }
        try await sleep(4)

        XCTAssertTrue(item === stalledItem)
        XCTAssertEqual(extractions, 1)
        XCTAssertNil(manager.retriedRequestIDForTesting)
        XCTAssertEqual(manager.state, .playing)
    }

    func testSlowButProgressingLoadIsNotRebuilt() async throws {
        let first = try await stalledPlayback()
        let stalledItem = item

        // Slower than real time, for well past the 3 s no-progress limit.
        first.speed = 0.6
        try await sleep(9)

        XCTAssertTrue(item === stalledItem)
        XCTAssertEqual(extractions, 1)
        XCTAssertEqual(manager.state, .playing)
    }

    func testOfflineStallIsGivenLongerBeforeRebuilding() async throws {
        let first = try await stalledPlayback()
        let stalledItem = item

        manager.changeNetworkRouteForTesting(to: .unavailable)
        try await sleep(6)
        XCTAssertEqual(extractions, 1)

        first.releasedSeconds = 60
        try await waitUntil("AVPlayer to resume by itself") { status == .playing }
        XCTAssertTrue(item === stalledItem)
    }

    // MARK: - Genuine stalls

    func testStallWithoutProgressRebuildsOnceAtTheSamePositionAndTrim() async throws {
        let (_, healthy) = try await server()
        let song = track(start: 1, end: 50)
        let (first, url) = try await server(releasing: 8, speed: 0.3)
        provide([url, healthy])
        manager.play(song)
        try await cutOff(first)
        try await waitForStall()
        let stalledItem = item
        let stalledAt = position

        try await waitUntil("a rebuilt item to play") {
            extractions == 2 && manager.state == .playing && status == .playing
        }

        XCTAssertFalse(item === stalledItem)
        XCTAssertGreaterThanOrEqual(position, stalledAt - 0.1)
        XCTAssertLessThan(position, stalledAt + 3)
        XCTAssertEqual(item?.forwardPlaybackEndTime.seconds ?? 0, 50, accuracy: 0.01)
        XCTAssertTrue(manager.currentTrack === song)
    }

    func testSeekIntoAudioThatNeverArrivesIsRecovered() async throws {
        let (_, healthy) = try await server()
        let (first, url) = try await server(releasing: 8, speed: 0.3)
        provide([url, healthy])
        manager.play(track())
        try await cutOff(first)

        manager.seek(to: 30)
        try await waitUntil("a rebuilt item to play") {
            extractions == 2 && manager.state == .playing && status == .playing
        }

        XCTAssertGreaterThanOrEqual(position, 29.9)
    }

    func testSeparateStallsEachRecoverAfterHealthyPlayback() async throws {
        let (second, secondURL) = try await server(releasing: 22, speed: 0.3)
        let (_, healthy) = try await server()
        manager.testHealthyPlaybackInterval = 1.5
        _ = try await stalledPlayback(then: [secondURL, healthy])
        let firstStall = position

        try await waitUntil("the first rebuild") { extractions == 2 }
        try await cutOff(second)
        XCTAssertNotNil(manager.retriedRequestIDForTesting)
        try await waitUntil("the allowance to return") { manager.retriedRequestIDForTesting == nil }

        try await waitUntil("a second rebuild that plays") {
            extractions == 3 && manager.state == .playing && status == .playing
        }
        XCTAssertGreaterThan(position, firstStall + 2)
    }

    func testSecondStallWithoutHealthyPlaybackFailsAndRetryResumesThere() async throws {
        let (second, secondURL) = try await server(releasing: 18, speed: 0.3)
        let (_, healthy) = try await server()
        let song = track()
        _ = try await stalledPlayback(song, then: [secondURL, healthy])

        try await waitUntil("the first rebuild") { extractions == 2 }
        try await cutOff(second)
        try await waitForStall()
        let secondStall = position
        try await waitUntil("a visible failure") { manager.state.hasFailed }
        try await sleep(4)
        XCTAssertEqual(extractions, 2)
        XCTAssertTrue(manager.currentTrack === song)

        manager.togglePlayback()
        try await waitForPlayback("Retry to play")
        XCTAssertGreaterThanOrEqual(position, secondStall - 0.1)
    }

    func testCancellingARecoveryResumesThereButANewPlayStartsOver() async throws {
        let (_, healthy) = try await server()
        let song = track()
        let (first, url) = try await server(releasing: 8, speed: 0.3)
        manager.testStreamURLProvider = { _ in
            self.extractions += 1
            if self.extractions == 2 { try await Task.sleep(for: .seconds(60)) }
            return self.extractions == 1 ? url : healthy
        }
        manager.play(song)
        try await cutOff(first)
        try await waitForStall()
        let stalledAt = position

        try await waitUntil("the rebuild to be resolving") { manager.state == .resolving }
        manager.togglePlayback()
        XCTAssertEqual(manager.state, .paused)
        manager.togglePlayback()
        try await waitUntil("playback to continue") { manager.state == .playing && status == .playing }
        XCTAssertGreaterThanOrEqual(position, stalledAt - 0.1)

        manager.play(song)
        try await waitUntil("a fresh start") { manager.state == .playing && status == .playing }
        XCTAssertLessThan(position, 2)
    }

    // MARK: - The user or the system stops the wait

    private func assertNoRecovery(after action: () -> Void) async throws {
        _ = try await stalledPlayback()
        action()
        try await sleep(4.5)
        XCTAssertEqual(extractions, 1)
        XCTAssertNil(manager.retriedRequestIDForTesting)
    }

    func testPauseDuringAStallCancelsRecovery() async throws {
        try await assertNoRecovery { manager.pause() }
        XCTAssertEqual(manager.state, .paused)
    }

    func testInterruptionDuringAStallCancelsRecovery() async throws {
        try await assertNoRecovery { manager.handleAudioSessionInterruption(type: .began) }
        XCTAssertEqual(manager.state, .paused)
    }

    func testHeadphoneRemovalDuringAStallCancelsRecovery() async throws {
        try await assertNoRecovery { manager.handleAudioRouteChange(reason: .oldDeviceUnavailable) }
        XCTAssertEqual(manager.state, .paused)
    }

    func testStallOnASkippedTrackCannotAffectTheNextOne() async throws {
        let (_, healthy) = try await server()
        let (stalling, url) = try await server(releasing: 8, speed: 0.3)
        provide([url, healthy])
        let first = track()
        let next = track("video000002")
        manager.play(first, in: [first, next], origin: .library)
        try await cutOff(stalling)
        try await waitForStall()

        manager.nextTrack()
        try await waitUntil("the next track") { manager.state == .playing && status == .playing }
        let nextItem = item
        try await sleep(4.5)

        XCTAssertEqual(extractions, 2)
        XCTAssertTrue(item === nextItem)
        XCTAssertTrue(manager.currentTrack === next)
    }
}
