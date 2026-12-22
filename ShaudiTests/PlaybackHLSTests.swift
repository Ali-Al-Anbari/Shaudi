import AVFoundation
import Network
import XCTest
@testable import Shaudi

/// 30 packed-audio AAC segments of 2 s, the shape of YouTube's HLS audio.
private enum HLSFixture {
    static let segmentCount = 30
    static let segmentSeconds = 2.0
    private static var cached: [Data]?

    static func segments() throws -> [Data] {
        if let cached { return cached }
        let segments = try (0..<segmentCount).map { index in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("shaudi-hls-\(UUID()).aac")
            defer { try? FileManager.default.removeItem(at: url) }
            do { // The file is finished when `file` is released.
                let file = try AVAudioFile(forWriting: url, settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 44_100,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: 128_000
                ])
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 88_200))
                buffer.frameLength = 88_200
                for channel in 0..<2 {
                    for frame in 0..<88_200 { buffer.floatChannelData![channel][frame] = .random(in: -0.01...0.01) }
                }
                try file.write(from: buffer)
            }
            return timestampTag(seconds: Double(index) * segmentSeconds) + (try Data(contentsOf: url))
        }
        cached = segments
        return segments
    }

    /// The ID3 tag that places a packed-audio segment on the timeline.
    private static func timestampTag(seconds: Double) -> Data {
        var body = Data("com.apple.streaming.transportStreamTimestamp\0".utf8)
        withUnsafeBytes(of: UInt64(seconds * 90_000).bigEndian) { body.append(contentsOf: $0) }
        let frame = Data("PRIV".utf8) + Data([0, 0, 0, UInt8(body.count), 0, 0]) + body
        return Data("ID3".utf8) + Data([4, 0, 0, 0, 0, 0, UInt8(frame.count)]) + frame
    }

    static var playlist: Data {
        var text = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:3\n#EXT-X-PLAYLIST-TYPE:VOD\n"
        for index in 0..<segmentCount { text += "#EXTINF:\(segmentSeconds),\nseg\(index).aac\n" }
        return Data((text + "#EXT-X-ENDLIST\n").utf8)
    }
}

/// Serves the HLS fixture. `refuses` answers 403, `hangs` never answers, and
/// segments from `releasedSegments` on are held back.
private final class HLSServer {
    private let listener: NWListener
    private var connections: [NWConnection] = []
    private var tasks: [Task<Void, Never>] = []
    private let segments: [Data]
    var releasedSegments = HLSFixture.segmentCount
    var refuses = false
    var hangs = false

    init() throws {
        segments = try HLSFixture.segments()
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
        for _ in 0..<200 {
            if let port = listener.port?.rawValue, port != 0 {
                return URL(string: "http://127.0.0.1:\(port)/index.m3u8")!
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
        if hangs { return }
        let path = request.components(separatedBy: " ").dropFirst().first ?? ""
        let index = Int(path.dropFirst(4).prefix { $0.isNumber })
        while let index, index >= releasedSegments, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(50))
        }
        let body: Data?
        let type: String
        if let index, segments.indices.contains(index) {
            body = segments[index]
            type = "audio/aac"
        } else {
            body = path == "/index.m3u8" ? HLSFixture.playlist : nil
            type = "application/vnd.apple.mpegurl"
        }
        let status = refuses ? "403 Forbidden" : body == nil ? "404 Not Found" : "200 OK"
        let payload = refuses ? Data() : body ?? Data()
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(header.utf8) + payload, completion: .contentProcessed { _ in })
    }
}

@MainActor
final class PlaybackHLSTests: XCTestCase {
    private var servers: [HLSServer] = []
    private var files: [URL] = []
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
        files.forEach { try? FileManager.default.removeItem(at: $0) }
        servers = []
        files = []
    }

    private func track(start: TimeInterval? = nil, end: TimeInterval? = nil) -> Track {
        Track(
            title: "noise",
            youtubeURL: URL(string: "https://www.youtube.com/watch?v=video000001")!,
            youtubeVideoID: "video000001",
            duration: 60,
            playbackStartTime: start,
            playbackEndTime: end
        )
    }

    private func server(_ configure: (HLSServer) -> Void = { _ in }) async throws -> (HLSServer, URL) {
        let server = try HLSServer()
        configure(server)
        servers.append(server)
        return (server, try await server.start())
    }

    /// A playable M4A stand-in for the fallback stream.
    private func audioFile() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("shaudi-fallback-\(UUID()).m4a")
        files.append(url)
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2
        ])
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 44_100))
        buffer.frameLength = 44_100
        for _ in 0..<60 { try file.write(from: buffer) }
        return url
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
    private var playingURL: URL? { (item?.asset as? AVURLAsset)?.url }
    private var isPlaying: Bool {
        manager.state == .playing && manager.currentPlayerForTesting?.timeControlStatus == .playing
    }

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

    // MARK: - Choosing the rendition

    private func rendition(_ group: String, _ name: String, _ path: String, contentID: String? = nil) -> String {
        let tag = contentID.map { ",YT-EXT-AUDIO-CONTENT-ID=\"\($0)\"" } ?? ""
        return "#EXT-X-MEDIA:URI=\"https://manifest.example/\(path)/index.m3u8\",TYPE=AUDIO,GROUP-ID=\"\(group)\",NAME=\"\(name)\"\(tag),AUTOSELECT=YES"
    }

    private func chosen(_ renditions: [String]) -> String? {
        let master = (["#EXTM3U"] + renditions).joined(separator: "\r\n")
        return YouTubeHLSAudio.renditionURL(inMaster: master)?.pathComponents.dropFirst().first
    }

    func testChoosesTheHigherBitrateOfAPlainVideo() {
        XCTAssertEqual(chosen([rendition("233", "Default", "low"), rendition("234", "Default", "high")]), "high")
    }

    func testChoosesTheOriginalLanguageOfADubbedVideo() {
        XCTAssertEqual(chosen([
            rendition("234", "Deutsch - dubbed", "de", contentID: "de.3"),
            rendition("234", "English, US - original", "en", contentID: "en-US.4"),
            rendition("233", "English, US - original", "low", contentID: "en-US.4")
        ]), "en")
    }

    func testKeepsTheM4AWheneverTheChoiceIsNotCertain() {
        XCTAssertNil(chosen([]))
        XCTAssertNil(chosen([rendition("233", "Default", "low")]))
        XCTAssertNil(chosen([rendition("234", "Deutsch - dubbed", "de", contentID: "de.3")]))
        XCTAssertNil(chosen([rendition("234", "Default", "one"), rendition("234", "Stable", "two")]))
        XCTAssertNil(YouTubeHLSAudio.renditionURL(
            inMaster: "#EXT-X-MEDIA:URI=\"http://manifest.example/index.m3u8\",TYPE=AUDIO,GROUP-ID=\"234\""
        ))
    }

    func testReadsTheExpiryFromAnHLSPath() {
        let url = URL(string: "https://manifest.example/api/manifest/hls_playlist/expire/1800000000/itag/234/playlist/index.m3u8")!
        XCTAssertEqual(SignedStreamURLPolicy.expirationDate(in: url)?.timeIntervalSince1970, 1_800_000_000)
        XCTAssertNil(SignedStreamURLPolicy.expirationDate(in: URL(string: "https://manifest.example/expire")!))
    }

    // MARK: - The HLS path itself

    func testHLSPlaysSeeksAndKeepsTheTrim() async throws {
        let (_, url) = try await server()
        provide([url])
        manager.play(track(start: 10, end: 40))
        try await waitUntil("playback") { isPlaying && position > 10 }
        XCTAssertEqual(item?.forwardPlaybackEndTime.seconds ?? 0, 40, accuracy: 0.01)

        manager.seek(to: 30)
        try await waitUntil("playback after the seek") { isPlaying && position > 30.2 }
        XCTAssertEqual(extractions, 1)
    }

    func testRepeatOneContinuesOnTheCopyPreparedWhileTheSongPlayed() async throws {
        let (_, url) = try await server()
        provide([url])
        manager.setRepeatModeForTesting(.one)
        manager.play(track(start: 10, end: 13))

        for round in 1...2 {
            try await waitUntil("round \(round) to near its end") { isPlaying && position > 12 }
            let prepared = try XCTUnwrap(manager.preparedNextPlayerForTesting, "The song is ready again before it ends")
            try await waitUntil("repeat \(round) to start at the trim") { isPlaying && position >= 10 && position < 12 }
            XCTAssertTrue(manager.currentPlayerForTesting === prepared)
        }
        XCTAssertEqual(extractions, 1)
    }

    func testATrimEditedWhileTheSongRepeatsAppliesFromTheNextRepeat() async throws {
        let (_, url) = try await server()
        provide([url])
        manager.setRepeatModeForTesting(.one)
        let song = track(start: 10, end: 13)
        manager.play(song)
        try await waitUntil("the end to come near") { isPlaying && position > 12 }
        XCTAssertNotNil(manager.preparedNextPlayerForTesting)

        song.playbackStartTime = 20
        song.playbackEndTime = 40

        try await waitUntil("the repeat to start at the new trim") { isPlaying && position >= 20 }
        XCTAssertEqual(item?.forwardPlaybackEndTime.seconds ?? 0, 40, accuracy: 0.01)
    }

    func testLeavingRepeatOnePreparesTheNextSongOfARadioToo() async throws {
        let (_, url) = try await server()
        var resolved: [String] = []
        manager.testStreamURLProvider = { resolved.append($0); return url }
        let next = Track(
            title: "next", youtubeURL: URL(string: "https://www.youtube.com/watch?v=video000002")!,
            youtubeVideoID: "video000002", duration: 60
        )
        manager.seedRecommendationQueueForTesting(tracks: [track(), next], currentIndex: 0, identitiesByVideoID: [:])
        manager.seedInterruptionStateForTesting(state: .playing)
        manager.setRepeatModeForTesting(.one)

        manager.toggleRepeatMode()

        XCTAssertEqual(manager.repeatMode, .off)
        try await waitUntil("the next song to be prepared", seconds: 5) { resolved == ["video000002"] }
    }

    // MARK: - Falling back to the M4A

    func testRefusedHLSFallsBackToTheOtherStreamAtTheTrimStart() async throws {
        let (_, refused) = try await server { $0.refuses = true }
        let m4a = try audioFile()
        provide([refused, m4a])
        let song = track(start: 12, end: 50)
        manager.play(song)

        try await waitUntil("the fallback to play") { isPlaying && position > 12 }

        XCTAssertEqual(playingURL, m4a)
        XCTAssertEqual(extractions, 2)
        XCTAssertEqual(manager.resolutionAllowedHLSForTesting, [true, false])
        XCTAssertLessThan(position, 15)
        XCTAssertEqual(item?.forwardPlaybackEndTime.seconds ?? 0, 50, accuracy: 0.01)
        XCTAssertTrue(manager.currentTrack === song)
    }

    func testHLSThatNeverDeliversFallsBack() async throws {
        let (_, silent) = try await server { $0.hangs = true }
        let m4a = try audioFile()
        manager.testHLSStartupLimit = 1.5
        provide([silent, m4a])
        manager.play(track())

        try await waitUntil("the fallback to play") { isPlaying }

        XCTAssertEqual(playingURL, m4a)
        XCTAssertEqual(manager.resolutionAllowedHLSForTesting, [true, false])
        XCTAssertNil(manager.cachedStreamURLForTesting("video000001"), "A later play tries HLS again")
    }

    func testRemovingHeadphonesWhileHLSHangsDoesNotRebuild() async throws {
        let (_, silent) = try await server { $0.hangs = true }
        manager.testHLSStartupLimit = 1
        provide([silent])
        manager.play(track())
        try await waitUntil("the item to be loading") { manager.state == .loading }

        manager.handleAudioRouteChange(reason: .oldDeviceUnavailable)
        try await sleep(2.5)

        XCTAssertEqual(extractions, 1)
        XCTAssertEqual(manager.state, .paused)
    }

    func testRefusedFreshStreamIsRetriedOnce() async throws {
        let missing = URL(fileURLWithPath: "/nonexistent/refused.m4a")
        let m4a = try audioFile()
        provide([missing, m4a])
        manager.play(track())

        try await waitUntil("the retry to play") { isPlaying }

        XCTAssertEqual(playingURL, m4a)
        XCTAssertEqual(extractions, 2)
    }

    func testWhenEveryStreamFailsPlaybackStopsAfterThreeAttempts() async throws {
        let (_, refused) = try await server { $0.refuses = true }
        provide([refused, URL(fileURLWithPath: "/nonexistent/refused.m4a")])
        manager.play(track())

        try await waitUntil("a visible failure") { manager.state.hasFailed }
        try await sleep(3)

        XCTAssertEqual(extractions, 3)
        XCTAssertNil(manager.cachedStreamURLForTesting("video000001"))
    }

    // MARK: - Stalls

    /// Whole segments arrive at once, so the buffer can sit still for longer
    /// than a progressive stream's while data is still coming in.
    func testHLSStallIsGivenLongerBeforeRebuilding() async throws {
        let (first, url) = try await server { $0.releasedSegments = 3 }
        let (_, healthy) = try await server()
        provide([url, healthy])
        manager.play(track())
        try await waitUntil("playback") { isPlaying }
        try await waitUntil("the buffer to run out") {
            manager.currentPlayerForTesting?.timeControlStatus == .waitingToPlayAtSpecifiedRate
        }

        try await sleep(4.5) // Past the progressive limit of 15 ticks.
        XCTAssertEqual(extractions, 1)

        try await waitUntil("a rebuilt item to play") { extractions == 2 && isPlaying }
        XCTAssertEqual(first.releasedSegments, 3)
    }

    func testHLSThatKeepsStallingMovesToTheM4AAtTheSamePosition() async throws {
        let (_, first) = try await server { $0.releasedSegments = 3 }
        let (_, second) = try await server { $0.releasedSegments = 6 }
        let m4a = try audioFile()
        provide([first, second, m4a])
        manager.play(track())

        try await waitUntil("the second stall", seconds: 40) {
            extractions == 2 && manager.currentPlayerForTesting?.timeControlStatus == .waitingToPlayAtSpecifiedRate
                && position > 8
        }
        let stalledAt = position
        try await waitUntil("the M4A to play", seconds: 30) { extractions == 3 && isPlaying }

        XCTAssertEqual(playingURL, m4a)
        XCTAssertEqual(manager.resolutionAllowedHLSForTesting, [true, true, false])
        XCTAssertGreaterThanOrEqual(position, stalledAt - 0.1)
        XCTAssertLessThan(position, stalledAt + 3)
    }
}
