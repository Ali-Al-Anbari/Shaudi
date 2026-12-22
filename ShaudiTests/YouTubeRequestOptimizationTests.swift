import Foundation
import SwiftData
import XCTest
import YouTubeKit
@testable import Shaudi

private final class ShaudiMockHTTPProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    nonisolated(unsafe) static var requests: [URLRequest] = []

    static func reset(handler: @escaping (URLRequest) throws -> (HTTPURLResponse, Data)) {
        lock.lock()
        requests = []
        self.handler = handler
        lock.unlock()
    }

    static func snapshot() -> [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    static func bodyData(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let n = stream.read(buffer, maxLength: 4096)
            if n > 0 { data.append(buffer, count: n) } else { break }
        }
        return data
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.requests.append(request)
        let current = Self.handler
        Self.lock.unlock()

        guard let current else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (resp, data) = try current(request)
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@MainActor
private final class RequestOptFakeBackend {
    var ready: Set<String> = []
    var conditions = PreResolutionConditions()
    private(set) var started: [String] = []
    private var waiting: [String: CheckedContinuation<Void, Error>] = [:]
    var failures: [String: Error] = [:]

    func makeBackend() -> PreResolutionScheduler.Backend {
        PreResolutionScheduler.Backend(
            isReady: { [weak self] in self?.ready.contains($0) ?? false },
            resolve: { [weak self] id in
                guard let self else { throw CancellationError() }
                self.started.append(id)
                try await withCheckedThrowingContinuation { self.waiting[id] = $0 }
                if let error = self.failures[id] { throw error }
                self.ready.insert(id)
            },
            cancel: { [weak self] id in
                self?.waiting.removeValue(forKey: id)?.resume(throwing: CancellationError())
            },
            conditions: { [weak self] in self?.conditions ?? PreResolutionConditions(route: .unavailable) }
        )
    }

    func complete(_ id: String) { waiting.removeValue(forKey: id)?.resume() }

    func cancelAll() {
        let pending = waiting
        waiting.removeAll()
        for continuation in pending.values {
            continuation.resume(throwing: CancellationError())
        }
    }
}

@MainActor
final class YouTubeRequestOptimizationTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShaudiReqOpt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    private func settle() async {
        for _ in 0..<25 { await Task.yield() }
    }

    /// Waits for work that must happen, however busy the machine is; the assertion after it reports a timeout.
    private func settle(until condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(2)) }
        await settle()
    }

    private func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [ShaudiMockHTTPProtocol.self]
        return URLSession(configuration: cfg)
    }

    // MARK: 1. Circuit breaker persistence across crash/relaunch

    func testPreResolutionBreakerPersistsRateLimitAcrossCrashAndRelaunch() async {
        let breakerFile = tempDir.appendingPathComponent("breaker.json")
        var clock = Date(timeIntervalSince1970: 1_800_000_000)

        let fake1 = RequestOptFakeBackend()
        let scheduler1 = PreResolutionScheduler(
            backend: fake1.makeBackend(),
            now: { clock },
            breakerFileURL: breakerFile
        )
        scheduler1.noteExternalFailure(YouTubeKitError.rateLimited)
        XCTAssertTrue(scheduler1.breaker.isOpen(now: clock))
        XCTAssertTrue(FileManager.default.fileExists(atPath: breakerFile.path))

        // Simulate crash & relaunch with brand-new scheduler instance
        let fake2 = RequestOptFakeBackend()
        let scheduler2 = PreResolutionScheduler(
            backend: fake2.makeBackend(),
            now: { clock },
            breakerFileURL: breakerFile
        )
        XCTAssertTrue(scheduler2.breaker.isOpen(now: clock), "Persisted open breaker must survive crash/relaunch")
        scheduler2.submit(owner: "search", context: .search, ids: ["vid1", "vid2"], priority: .visibleTarget)
        await settle()
        XCTAssertTrue(fake2.started.isEmpty, "Relaunched scheduler must block speculation while cooldown is active")

        // Advance past backoff -> half-open allows exactly 1 probe
        clock = clock.addingTimeInterval(PreResolutionCircuitBreaker.baseBackoff + 1)
        scheduler2.conditionsChanged()
        await settle { !fake2.started.isEmpty }
        XCTAssertEqual(fake2.started, ["vid1"], "Half-open state must permit only a single probe")

        // Probe succeeds -> closes breaker and clears persisted cooldown
        fake2.complete("vid1")
        await settle { fake2.started.contains("vid2") }
        fake2.complete("vid2")
        await settle { scheduler2.breaker.trips == 0 }
        XCTAssertFalse(scheduler2.breaker.isOpen(now: clock))
        XCTAssertEqual(scheduler2.breaker.trips, 0)

        let scheduler3 = PreResolutionScheduler(
            backend: RequestOptFakeBackend().makeBackend(),
            now: { clock },
            breakerFileURL: breakerFile
        )
        XCTAssertFalse(scheduler3.breaker.isOpen(now: clock))
        XCTAssertFalse(scheduler3.breaker.isHalfOpen(now: clock))
    }

    func testRecommendationWebCircuitPersistsAcrossCrashAndRelaunch() async throws {
        let circuitFile = tempDir.appendingPathComponent("web-circuit.json")
        var clock = Date(timeIntervalSince1970: 1_800_000_000)

        let resolver1 = YouTubeRecommendationResolver(
            primarySearch: { _ in throw YouTubeStructuredSearchClient.ClientError.httpStatus(429) },
            dataAPISearch: { _ in [] },
            now: { clock },
            circuitStateFileURL: circuitFile
        )
        let firstOutcome = try await resolver1.primaryOutcome(query: "radiohead creep")
        if case .blocked = firstOutcome {
            // Expected
        } else {
            XCTFail("Expected .blocked, got \(firstOutcome)")
        }
        XCTAssertTrue(resolver1.isWebSearchCircuitOpen)

        // Simulate crash & relaunch
        var relaunchedCalls = 0
        let resolver2 = YouTubeRecommendationResolver(
            primarySearch: { _ in
                relaunchedCalls += 1
                return [YouTubeSearchResult(youtubeVideoID: "XFkzRNyygfk", title: "Creep", channelTitle: "Radiohead", thumbnailURL: nil, duration: 238)]
            },
            dataAPISearch: { _ in [] },
            now: { clock },
            circuitStateFileURL: circuitFile
        )
        XCTAssertTrue(resolver2.isWebSearchCircuitOpen, "Persisted web circuit must stay open after crash/relaunch")
        let blockedOutcome = try await resolver2.primaryOutcome(query: "radiohead creep")
        if case .circuitOpen = blockedOutcome {
            // Expected
        } else {
            XCTFail("Expected .circuitOpen, got \(blockedOutcome)")
        }
        XCTAssertEqual(relaunchedCalls, 0)

        // Advance past 15-min cooldown -> relaunched resolver probes once and recovers
        clock = clock.addingTimeInterval(RecommendationRadioPolicy.webCircuitCooldown + 1)
        let recoveredOutcome = try await resolver2.primaryOutcome(query: "radiohead creep")
        if case .results(let results) = recoveredOutcome {
            XCTAssertEqual(results.count, 1)
        } else {
            XCTFail("Expected recovered results after cooldown elapsed, got \(recoveredOutcome)")
        }
        XCTAssertEqual(relaunchedCalls, 1)
        XCTAssertFalse(resolver2.isWebSearchCircuitOpen)
    }

    // MARK: 2. Background pacing preserves high-intent immediacy

    func testBackgroundSpacingPacesBackgroundWithoutDelayingHighIntentTargets() async {
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let fake = RequestOptFakeBackend()
        let scheduler = PreResolutionScheduler(
            backend: fake.makeBackend(),
            now: { clock },
            backgroundSpacing: 0.75
        )

        // Two background items submitted at t=0: only 1 starts immediately despite maxConcurrent == 2
        scheduler.submit(owner: "stats", context: .topTracks, ids: ["bg1", "bg2"], priority: .background)
        await settle { !fake.started.isEmpty }
        XCTAssertEqual(fake.started, ["bg1"], "Second background item must be paced")

        // High-intent visible target (Search / Playlist head) still starts immediately in slot #2!
        scheduler.submit(owner: "search", context: .search, ids: ["hot1"], priority: .visibleTarget)
        await settle { fake.started.contains("hot1") }
        XCTAssertEqual(fake.started, ["bg1", "hot1"], "High-intent targets must never be delayed by background pacing")

        fake.complete("bg1")
        fake.complete("hot1")
        await settle()
        XCTAssertEqual(fake.started, ["bg1", "hot1"], "bg2 still held until spacing window elapses")

        clock = clock.addingTimeInterval(0.8)
        scheduler.conditionsChanged()
        await settle { fake.started.contains("bg2") }
        XCTAssertEqual(fake.started, ["bg1", "hot1", "bg2"])
        fake.cancelAll()
    }

    // MARK: 3. Route-keyed persisted stream URL cache & expiration validity

    func testPersistedStreamCacheReusesSameRouteRejectsMismatchedRouteAndExpiry() async throws {
        let cacheFile = tempDir.appendingPathComponent("stream-cache.json")
        let futureExpiry = Int(Date.now.addingTimeInterval(5 * 3600).timeIntervalSince1970)
        let nearExpiry = Int(Date.now.addingTimeInterval(5 * 60).timeIntervalSince1970) // within 15-min safety margin!

        let manager1 = PlaybackManager(streamCacheFileURL: cacheFile)
        manager1.changeNetworkRouteForTesting(to: .wifi)
        let validURL = URL(string: "https://manifest.googlevideo.com/api/manifest/hls_playlist/expire/\(futureExpiry)/itag/234/file/index.m3u8")!
        let nearExpiryURL = URL(string: "https://manifest.googlevideo.com/api/manifest/hls_playlist/expire/\(nearExpiry)/itag/234/file/index.m3u8")!
        manager1.seedCachedStreamForTesting(videoID: "vidValid0001", url: validURL, route: .wifi)
        manager1.seedCachedStreamForTesting(videoID: "vidNearExp01", url: nearExpiryURL, route: .wifi)
        manager1.flushPersistedStreamCacheForTesting()

        // Relaunch on SAME route (.wifi): valid URL is reused, near-expiry URL is rejected!
        let managerSameRoute = PlaybackManager(streamCacheFileURL: cacheFile)
        managerSameRoute.changeNetworkRouteForTesting(to: .wifi)
        XCTAssertEqual(managerSameRoute.cachedStreamURLForTesting("vidValid0001"), validURL)
        XCTAssertNil(managerSameRoute.cachedStreamURLForTesting("vidNearExp01"), "Near-expiry URL must be rejected per SignedStreamURLPolicy")

        // Relaunch on DIFFERENT route (.cellular): IP-bound Wi-Fi URL MUST NOT be reused!
        let managerCellular = PlaybackManager(streamCacheFileURL: cacheFile)
        managerCellular.changeNetworkRouteForTesting(to: .cellular)
        XCTAssertNil(managerCellular.cachedStreamURLForTesting("vidValid0001"), "Wi-Fi signed URL must not be reused on cellular")
    }

    // MARK: 4. End-to-end ACTUAL HTTP request count verification through PlaybackManager + YouTubeKit

    func testEndToEndActualHTTPRequestCountsAndZeroRedirects() async throws {
        let cacheFile = tempDir.appendingPathComponent("e2e-stream-cache.json")
        let breakerFile = tempDir.appendingPathComponent("e2e-breaker.json")
        let mockSession = makeMockSession()
        let futureExpiry = Int(Date.now.addingTimeInterval(5 * 3600).timeIntervalSince1970)

        let masterPlaylist = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="234",NAME="English original",URI="https://manifest.googlevideo.com/api/manifest/hls_playlist/expire/\(futureExpiry)/itag/234/file/index.m3u8"
        """

        ShaudiMockHTTPProtocol.reset { request in
            let url = request.url!
            XCTAssertNotEqual(url.host, "youtube.com", "Must never hit bare youtube.com (301 redirect)")
            if url.path.contains("/youtubei/v1/visitor_id") {
                let data = try! JSONSerialization.data(withJSONObject: ["responseContext": ["visitorData": "CgtFMkVWSVNJVE9S"]])
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/2", headerFields: nil)!, data)
            }
            if url.path.contains("/youtubei/v1/player") {
                let obj = (try? JSONSerialization.jsonObject(with: ShaudiMockHTTPProtocol.bodyData(of: request)) as? [String: Any]) ?? [:]
                let vid = obj["videoId"] as? String ?? "unknown"
                let payload: [String: Any] = [
                    "responseContext": ["visitorData": "CgtFMkVWSVNJVE9S"],
                    "playabilityStatus": ["status": "OK"],
                    "videoDetails": ["videoId": vid, "title": "Song \(vid)", "thumbnail": ["thumbnails": []]],
                    "streamingData": [
                        "expiresInSeconds": "21540",
                        "hlsManifestUrl": "https://manifest.googlevideo.com/api/manifest/hls_variant/expire/\(futureExpiry)/file/index.m3u8",
                        "adaptiveFormats": [[
                            "itag": 140,
                            "url": "https://rr1---sn.googlevideo.com/videoplayback?expire=\(futureExpiry)&itag=140&sig=ok",
                            "mimeType": "audio/mp4; codecs=\"mp4a.40.2\"",
                            "bitrate": 129000,
                            "averageBitrate": 128000
                        ]]
                    ]
                ]
                let data = try! JSONSerialization.data(withJSONObject: payload)
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/2", headerFields: nil)!, data)
            }
            if url.host == "manifest.googlevideo.com" {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/2", headerFields: nil)!, Data(masterPlaylist.utf8))
            }
            XCTFail("Unexpected HTTP request: \(url.absoluteString)")
            throw URLError(.unsupportedURL)
        }

        let manager = PlaybackManager(
            streamCacheFileURL: cacheFile,
            breakerFileURL: breakerFile,
            streamResolutionSession: mockSession
        )
        manager.changeNetworkRouteForTesting(to: .wifi)

        // Track 1 (cold): at most 1 visitor_id (if not already cached) + 1 /player + 1 manifest = 2-3 total HTTP requests
        let url1 = try await manager.resolveStreamURLForTesting("e2eTrack001")
        XCTAssertTrue(url1.absoluteString.contains("/itag/234/"))
        let reqsAfterFirst = ShaudiMockHTTPProtocol.snapshot()
        let ytReqsFirst = reqsAfterFirst.filter { $0.url?.host == "www.youtube.com" }
        XCTAssertLessThanOrEqual(ytReqsFirst.count, 2, "Cold resolution must make <= 2 www.youtube.com requests")
        XCTAssertFalse(reqsAfterFirst.contains { $0.url!.path.contains("/watch") }, "Zero /watch HTML scrapes")
        XCTAssertFalse(reqsAfterFirst.contains { $0.url!.path.contains("base.js") }, "Zero base.js downloads on HLS")

        // Track 2 (warm): EXACTLY 2 HTTP requests total (1 www.youtube.com /player + 1 manifest.googlevideo.com)
        let countBeforeSecond = reqsAfterFirst.count
        _ = try await manager.resolveStreamURLForTesting("e2eTrack002")
        let deltaSecond = Array(ShaudiMockHTTPProtocol.snapshot().dropFirst(countBeforeSecond))
        XCTAssertEqual(deltaSecond.count, 2, "Warm resolution must make exactly 2 HTTP requests (1 /player + 1 HLS manifest)")
        XCTAssertEqual(deltaSecond.filter { $0.url?.host == "www.youtube.com" }.count, 1)
        XCTAssertEqual(deltaSecond.filter { $0.url?.host == "manifest.googlevideo.com" }.count, 1)

        // Relaunch replay of Track 1 on same route: ZERO HTTP requests!
        manager.flushPersistedStreamCacheForTesting()
        let relaunched = PlaybackManager(
            streamCacheFileURL: cacheFile,
            breakerFileURL: breakerFile,
            streamResolutionSession: mockSession
        )
        relaunched.changeNetworkRouteForTesting(to: .wifi)
        let countBeforeRelaunch = ShaudiMockHTTPProtocol.snapshot().count
        XCTAssertEqual(relaunched.cachedStreamURLForTesting("e2eTrack001"), url1)
        XCTAssertEqual(ShaudiMockHTTPProtocol.snapshot().count, countBeforeRelaunch, "Persisted stream cache hit must issue 0 HTTP requests")
        await YouTube.clearSharedResourceCache()
    }

    // MARK: 5. Preservation of 2+2 playlist heads, search, queue lookahead, and zero cold-launch dashboard waste

    func testPolicyPreservesHighIntentTargetsAndEliminatesColdLaunchDashboardWaste() async throws {
        let wifi = PreResolutionConditions(route: .wifi)
        let cellular = PreResolutionConditions(route: .cellular, isExpensive: true)

        XCTAssertEqual(wifi.dashboardTargets, 0, "Cold-launch dashboard must not auto-scrape playlists before user opens them")
        XCTAssertEqual(cellular.dashboardTargets, 0)
        XCTAssertEqual(wifi.searchTargets, 4)
        XCTAssertEqual(cellular.searchTargets, 3)
        XCTAssertEqual(wifi.queueLookahead, 3)
        XCTAssertEqual(cellular.queueLookahead, 2)

        // Verify 2+2 playlist preparation preserved on cellular!
        let container = try ModelContainer(for: Track.self, Playlist.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let playlist = Playlist(name: "Cellular Check")
        container.mainContext.insert(playlist)
        let tracks = (0..<10).map { i in
            Track(title: "Track \(i)", youtubeURL: URL(string: "https://www.youtube.com/watch?v=cellvid000\(i)")!, youtubeVideoID: "cellvid000\(i)")
        }

        let manager = PlaybackManager()
        manager.testPreResolutionConditions = PreResolutionConditions(route: .cellular, isExpensive: true, audioCritical: true)
        manager.preResolvePlaylistHeads(tracks, playlistID: playlist.persistentModelID)
        let reg = manager.preResolutionIDsForTesting(owner: "playlist.regular")
        let shuf = manager.preResolutionIDsForTesting(owner: "playlist.shuffle")
        XCTAssertEqual(reg.count, 2, "Must preserve 2 regular playlist heads on cellular")
        XCTAssertEqual(shuf.count, 2, "Must preserve 2 predetermined shuffle playlist heads on cellular")
    }

    // MARK: 6. YouTube Data API v3 videos.list 50-ID batching

    func testMetadataClientBatchesUpTo50IDsPerRequest() async throws {
        let mockSession = makeMockSession()
        ShaudiMockHTTPProtocol.reset { request in
            let url = request.url!
            let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let idsParam = comps?.queryItems?.first(where: { $0.name == "id" })?.value ?? ""
            let ids = idsParam.split(separator: ",").map(String.init)
            XCTAssertLessThanOrEqual(ids.count, 50)
            let items: [[String: Any]] = ids.map { id in
                [
                    "id": id,
                    "snippet": ["title": "Title \(id)", "channelTitle": "Artist \(id)"],
                    "contentDetails": ["duration": "PT3M20S"]
                ]
            }
            let data = try! JSONSerialization.data(withJSONObject: ["items": items])
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/2", headerFields: nil)!, data)
        }

        let client = YouTubeMetadataClient(session: mockSession)
        // 65 unique IDs + 5 duplicates -> must batch into EXACTLY 2 HTTP requests (50 + 15), not 70!
        let uniqueIDs = (0..<65).map { String(format: "vid%08d", $0) }
        let inputIDs = uniqueIDs + Array(uniqueIDs.prefix(5))
        let result = try await client.metadata(for: inputIDs)

        XCTAssertEqual(result.count, 65)
        XCTAssertEqual(result["vid00000000"]?.duration, 200)
        XCTAssertEqual(ShaudiMockHTTPProtocol.snapshot().count, 2, "65 unique IDs must batch into exactly 2 videos.list requests")
        XCTAssertTrue(ShaudiMockHTTPProtocol.snapshot().allSatisfy {
            $0.value(forHTTPHeaderField: "X-Ios-Bundle-Identifier") == Bundle.main.bundleIdentifier
        }, "A key restricted to the app is refused without this header")
    }

    // MARK: 6b. Integrated metadata display consistency, isolated bulk cleanup safety & Search long-video filter toggle

    func testCombinedMetadataDisplayCleanupSafetyAndSearchFilterToggle() async throws {
        // 1. Isolated in-memory 220-track catalog cleanup (NEVER touches user's real SwiftData store!)
        let container = try ModelContainer(
            for: Track.self, Playlist.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = ModelContext(container)
        let playlist = Playlist(name: "Isolated Cleanup Safety")
        context.insert(playlist)

        var legacyTracks: [Track] = []
        for i in 0..<220 {
            let vid = String(format: "cln%08d", i)
            let rawTitle = i % 2 == 0
                ? "Tame Impala - Track \(i) (Official Video)"
                : "Ice Cube - Song \(i) [Official Audio]"
            let channel = i % 2 == 0 ? "Tame Impala" : "IceCubeVEVO"
            let t = Track(
                title: rawTitle,
                youtubeURL: URL(string: "https://www.youtube.com/watch?v=\(vid)")!,
                youtubeVideoID: vid,
                channelTitle: channel
            )
            // Simulate legacy rows saved before normalization existed
            t.normalizedTitle = nil
            t.normalizedArtist = nil
            t.normalizedSourceTitle = nil
            t.normalizedSourceChannel = nil
            t.metadataNormalizationVersion = 0
            if i == 0 {
                t.userArtistOverride = "Custom Artist"
                t.customCoverID = UUID()
                t.playCount = 12
                playlist.tracks.append(t)
            }
            context.insert(t)
            legacyTracks.append(t)
        }
        // Track edited after normalization -> cleanup must leave edit intact
        let editedTrack = Track(
            title: "Dracula (Official Video)",
            youtubeURL: URL(string: "https://www.youtube.com/watch?v=edited00001")!,
            youtubeVideoID: "edited00001",
            channelTitle: "Tame Impala"
        )
        editedTrack.title = "My Custom Mix (Official Video)"
        context.insert(editedTrack)
        try context.save()

        let cleanupModel = MetadataCleanupModel()
        await cleanupModel.run(in: context)
        if case .finished(let summary) = cleanupModel.phase {
            XCTAssertEqual(summary.total, 221)
            XCTAssertEqual(summary.updated, 220)
            XCTAssertEqual(summary.keptEdits, 1)
        } else {
            XCTFail("Expected finished cleanup phase, got \(cleanupModel.phase)")
        }

        // Verify original titles, custom artist override, artwork ID, play count, and playlist membership preserved
        let first = legacyTracks[0]
        XCTAssertEqual(first.displayTitle, "Track 0")
        XCTAssertEqual(first.displayArtist, "Custom Artist", "Manual artist override must always win")
        XCTAssertEqual(first.title, "Tame Impala - Track 0 (Official Video)", "Original title retained for identity/artwork")
        XCTAssertEqual(first.playCount, 12)
        XCTAssertNotNil(first.customCoverID)
        XCTAssertEqual(playlist.tracks.count, 1)
        XCTAssertEqual(editedTrack.displayTitle, "My Custom Mix (Official Video)")

        // Running cleanup a second time is strictly idempotent
        await cleanupModel.run(in: context)
        if case .finished(let second) = cleanupModel.phase {
            XCTAssertEqual(second.updated, 0)
            XCTAssertEqual(second.alreadyClean + second.keptEdits, 221)
        } else {
            XCTFail("Expected finished second cleanup phase")
        }

        // 2. Search duration-batching + >10-min long-video hiding + filter toggle with ZERO extra API requests
        let mockSession = makeMockSession()
        ShaudiMockHTTPProtocol.reset { request in
            let url = request.url!
            if url.path.contains("/youtube/v3/search") {
                let payload: [String: Any] = [
                    "items": [
                        [
                            "id": ["videoId": "shortSong01"],
                            "snippet": [
                                "title": "Tame Impala - Dracula (Official Video)",
                                "channelTitle": "Tame Impala",
                                "description": "",
                                "liveBroadcastContent": "none"
                            ]
                        ],
                        [
                            "id": ["videoId": "longHour001"],
                            "snippet": [
                                "title": "Tame Impala - Full Album Compilation",
                                "channelTitle": "Tame Impala",
                                "description": "",
                                "liveBroadcastContent": "none"
                            ]
                        ]
                    ]
                ]
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/2", headerFields: nil)!, try! JSONSerialization.data(withJSONObject: payload))
            }
            if url.path.contains("/youtube/v3/videos") {
                let payload: [String: Any] = [
                    "items": [
                        ["id": "shortSong01", "contentDetails": ["duration": "PT3M45S"]],
                        ["id": "longHour001", "contentDetails": ["duration": "PT48M10S"]]
                    ]
                ]
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/2", headerFields: nil)!, try! JSONSerialization.data(withJSONObject: payload))
            }
            throw URLError(.unsupportedURL)
        }

        let searchClient = YouTubeMetadataClient(session: mockSession)
        let vm = SearchViewModel(
            metadataClient: searchClient,
            searchOperation: { query, token in try await searchClient.search(query: query, pageToken: token) },
            knowledgeProvider: { SearchLocalKnowledge(isKnownArtist: { _ in false }, isKnownRecording: { _, _ in false }) }
        )
        vm.query = "Tame Impala Dracula"
        await vm.searchNow()
        let reqsAfterSearch = ShaudiMockHTTPProtocol.snapshot().count
        XCTAssertEqual(reqsAfterSearch, 2, "Search must make 1 search.list + 1 batched videos.list for durations")
        XCTAssertTrue(ShaudiMockHTTPProtocol.snapshot().allSatisfy {
            $0.value(forHTTPHeaderField: "X-Ios-Bundle-Identifier") == Bundle.main.bundleIdentifier
        }, "A key restricted to the app is refused without this header")
        XCTAssertTrue(vm.isFilteringEnabled)
        XCTAssertEqual(vm.activeResults.map(\.youtubeVideoID), ["shortSong01"])
        XCTAssertEqual(vm.activeResults.first?.cleanedTitle, "Dracula")
        XCTAssertEqual(vm.activeResults.first?.cleanedArtist, "Tame Impala")
        XCTAssertEqual(vm.filteredResults.first?.result.youtubeVideoID, "longHour001")
        XCTAssertEqual(vm.filteredResults.first?.reason, .longVideo)

        // Toggling filter off reveals the >10-min video with ZERO extra network calls!
        vm.toggleFiltering()
        XCTAssertFalse(vm.isFilteringEnabled)
        XCTAssertEqual(vm.activeResults.count, 2)
        XCTAssertEqual(ShaudiMockHTTPProtocol.snapshot().count, reqsAfterSearch, "Toggling filter must issue 0 network requests")

        // 3. PlayableTrack display consistency vs original identity retention
        let fromSearch = PlayableTrack(
            youtubeVideoID: "shortSong01",
            youtubeTitle: "Tame Impala - Dracula (Official Video)",
            youtubeChannel: "Tame Impala",
            thumbnailURL: nil,
            duration: 225
        )
        XCTAssertEqual(fromSearch.title, "Dracula")
        XCTAssertEqual(fromSearch.channelTitle, "Tame Impala")
        XCTAssertEqual(fromSearch.sourceTitle, "Tame Impala - Dracula (Official Video)")
        XCTAssertEqual(fromSearch.sourceChannel, "Tame Impala")
    }

    // MARK: 6c. Search outlives a refused Data API key

    func testSearchFallsBackToKeylessSearchAndPlaysWithoutAnotherRequestWhenTheKeyIsRefused() async throws {
        ShaudiMockHTTPProtocol.reset { request in
            let url = request.url!
            if url.host == "music.youtube.com" {
                func column(_ text: String) -> [String: Any] {
                    ["musicResponsiveListItemFlexColumnRenderer": ["text": ["runs": [["text": text]]]]]
                }
                let row: [String: Any] = ["musicResponsiveListItemRenderer": [
                    "playlistItemData": ["videoId": "YN3OdAJpmvQ"],
                    "flexColumns": [column("white tee (feat. Lil Tracy)"), column("Lil Peep • crybaby • 2:13")]
                ]]
                let body: [String: Any] = ["contents": ["sectionListRenderer": ["contents": [["musicShelfRenderer": ["contents": [row]]]]]]]
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, try JSONSerialization.data(withJSONObject: body))
            }
            let body: [String: Any] = ["error": ["code": 403, "message": "Permission denied on the service.",
                                                  "errors": [["reason": "forbidden"]], "details": [["reason": "ACCESS_DENIED"], [:]]]]
            return (HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil)!, try JSONSerialization.data(withJSONObject: body))
        }
        let client = YouTubeMetadataClient(session: makeMockSession())
        let vm = SearchViewModel(
            metadataClient: client,
            knowledgeProvider: { SearchLocalKnowledge(isKnownArtist: { _ in false }, isKnownRecording: { _, _ in false }) },
            correctionProvider: { _ in nil }
        )
        vm.query = "White Tee Lil Peep"
        await vm.searchNow()
        let result = try XCTUnwrap(vm.activeResults.first)
        XCTAssertNil(vm.errorMessage)
        XCTAssertEqual(result.youtubeVideoID, "YN3OdAJpmvQ")
        XCTAssertEqual(result.channelTitle, "Lil Peep - Topic", "Must read as the artist's own channel, as the Data API reports it")
        XCTAssertEqual(result.cleanedArtist, "Lil Peep")

        let sent = ShaudiMockHTTPProtocol.snapshot().count
        let metadata = try await vm.detailedMetadata(for: result)
        XCTAssertEqual(metadata.duration, 133)
        XCTAssertEqual(ShaudiMockHTTPProtocol.snapshot().count, sent, "A tap must not wait for what the search already returned")

        let bare = YouTubeSearchResult(youtubeVideoID: "abcdefghijk", title: "Song", channelTitle: "Artist", thumbnailURL: nil)
        let fallback = try await vm.detailedMetadata(for: bare)
        XCTAssertEqual(fallback.title, "Song", "A refused key must not stop playback")
    }

    func testSearchNeverGoesAroundAYouTubeLimit() async throws {
        for (status, reason, detail) in [
            (403, "quotaExceeded", "RATE_LIMIT_EXCEEDED"), (429, "rateLimitExceeded", "RATE_LIMIT_EXCEEDED"),
            (403, "userRateLimitExceeded", ""), (403, "forbidden", "CONSUMER_SUSPENDED"), (503, "backendError", "")
        ] {
            ShaudiMockHTTPProtocol.reset { request in
                let body: [String: Any] = ["error": ["code": status, "message": "Refused.", "errors": [["reason": reason]], "details": [["reason": detail]]]]
                return (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, try JSONSerialization.data(withJSONObject: body))
            }
            do {
                _ = try await YouTubeMetadataClient(session: makeMockSession()).searchWithFallback(query: "White Tee")
                XCTFail("\(reason) must be reported, not hidden")
            } catch {}
            XCTAssertEqual(ShaudiMockHTTPProtocol.snapshot().count, 1, "\(status) \(reason) \(detail) must end the search with the one request that was refused")
        }
    }

    func testABlockFoundBySearchStopsRecommendationsToo() async throws {
        let circuitFile = tempDir.appendingPathComponent("shared-circuit.json")
        var calls = 0
        let recommendations = YouTubeRecommendationResolver(
            primarySearch: { _ in calls += 1; return [] }, dataAPISearch: { _ in [] }, circuitStateFileURL: circuitFile
        )
        let search = YouTubeRecommendationResolver(
            primarySearch: { _ in throw YouTubeStructuredSearchClient.ClientError.httpStatus(429) },
            dataAPISearch: { _ in [] }, circuitStateFileURL: circuitFile
        )
        _ = try await search.primaryResults(query: "white tee")

        guard case .circuitOpen = try await recommendations.primaryOutcome(query: "creep") else {
            return XCTFail("The resolver that was already running must see the block")
        }
        XCTAssertEqual(calls, 0)
    }

    // MARK: 7. Bounded opt-in live device HTTP-metrics & playback verification (<= 5 real videos total)

    private final class LiveMetricsDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        struct Tx {
            let url: String
            let host: String
            let path: String
            let status: Int
            let proto: String
            let reused: Bool
            let rxBytes: Int64
            let durationMs: Double
        }

        private let lock = NSLock()
        private var items: [Tx] = []

        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            lock.lock()
            defer { lock.unlock() }
            for tx in metrics.transactionMetrics where tx.resourceFetchType == .networkLoad {
                let url = tx.request.url
                let dur: Double = if let s = tx.fetchStartDate, let e = tx.responseEndDate {
                    e.timeIntervalSince(s) * 1000
                } else { 0 }
                items.append(Tx(
                    url: url?.absoluteString ?? "",
                    host: url?.host ?? "",
                    path: url?.path ?? "",
                    status: (tx.response as? HTTPURLResponse)?.statusCode ?? -1,
                    proto: tx.networkProtocolName ?? "none",
                    reused: tx.isReusedConnection,
                    rxBytes: tx.countOfResponseBodyBytesReceived,
                    durationMs: dur
                ))
            }
        }

        func drain() -> [Tx] {
            lock.lock()
            defer { lock.unlock() }
            let copy = items
            items.removeAll()
            return copy
        }
    }

    private func waitPlaying(_ manager: PlaybackManager, videoID: String, timeout: TimeInterval = 20) async -> Double? {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if let player = manager.currentPlayerForTesting {
                player.isMuted = true
                if (manager.currentTrack?.youtubeVideoID == videoID || manager.currentPlayableTrack?.youtubeVideoID == videoID),
                   player.timeControlStatus == .playing {
                    return Date().timeIntervalSince(start) * 1000
                }
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return nil
    }

    func testLiveHTTPMetricsAndPlaybackVerification() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["SHAUDI_LIVE_HTTP_VERIFY"] == "1",
            "Opt-in low-volume live verification; set SHAUDI_LIVE_HTTP_VERIFY=1"
        )

        // Enable ALL intelligence systems for validation (and restore user's original settings on exit!)
        let defaults = UserDefaults.standard
        let prevHybrid = defaults.object(forKey: RecommendationHybridMode.defaultsKey)
        let prevGraph = defaults.object(forKey: RecommendationGraphMode.defaultsKey)
        let prevAcoustic = defaults.object(forKey: RecommendationAcousticMode.defaultsKey)
        defaults.set(RecommendationHybridMode.hybrid.rawValue, forKey: RecommendationHybridMode.defaultsKey)
        defaults.set(RecommendationGraphMode.on.rawValue, forKey: RecommendationGraphMode.defaultsKey)
        defaults.set(RecommendationAcousticMode.on.rawValue, forKey: RecommendationAcousticMode.defaultsKey)
        defer {
            if let prevHybrid { defaults.set(prevHybrid, forKey: RecommendationHybridMode.defaultsKey) } else { defaults.removeObject(forKey: RecommendationHybridMode.defaultsKey) }
            if let prevGraph { defaults.set(prevGraph, forKey: RecommendationGraphMode.defaultsKey) } else { defaults.removeObject(forKey: RecommendationGraphMode.defaultsKey) }
            if let prevAcoustic { defaults.set(prevAcoustic, forKey: RecommendationAcousticMode.defaultsKey) } else { defaults.removeObject(forKey: RecommendationAcousticMode.defaultsKey) }
        }
        await YouTube.clearSharedResourceCache()

        let cacheFile = tempDir.appendingPathComponent("live-stream-cache.json")
        let breakerFile = tempDir.appendingPathComponent("live-breaker.json")
        let delegate = LiveMetricsDelegate()
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)

        let manager = PlaybackManager(
            streamCacheFileURL: cacheFile,
            breakerFileURL: breakerFile,
            streamResolutionSession: session
        )
        // Wait briefly for NWPathMonitor to publish actual interface (wifi or cellular)
        try? await Task.sleep(for: .milliseconds(400))
        let conditions = manager.preResolutionConditions
        print("[LIVE-VERIFY] route=\(conditions.route) expensive=\(conditions.isExpensive) lowPower=\(conditions.lowPowerMode) thermal=\(conditions.thermal.rawValue) hybrid=\(RecommendationHybridMode.current.rawValue) graph=\(RecommendationGraphMode.current.rawValue) acoustic=\(RecommendationAcousticMode.current.rawValue)")
        XCTAssertFalse(conditions.lowPowerMode, "Low Power Mode must be disabled during Release validation")

        // 1. Cold song #1: measure exact HTTP transactions (visitor_id + .visionOS player + HLS manifest)
        _ = delegate.drain()
        let t1Start = Date()
        let url1 = try await manager.resolveStreamURLForTesting("fJ9rUzIMcZQ")
        let t1ResolveMs = Date().timeIntervalSince(t1Start) * 1000
        try? await Task.sleep(for: .milliseconds(100))
        let tx1 = delegate.drain()
        print("[LIVE-VERIFY] Track1(cold) resolveMs=\(Int(t1ResolveMs)) ext=\(url1.pathExtension) txCount=\(tx1.count) ytCount=\(tx1.filter { $0.host.contains("youtube.com") }.count) redirects=\(tx1.filter { (300..<400).contains($0.status) }.count) newConns=\(tx1.filter { !$0.reused }.count) rxBytes=\(tx1.reduce(0) { $0 + $1.rxBytes })")
        for tx in tx1 {
            print("[LIVE-VERIFY]   tx1: \(tx.host)\(tx.path.prefix(45)) status=\(tx.status) proto=\(tx.proto) reused=\(tx.reused) rx=\(tx.rxBytes)B dur=\(Int(tx.durationMs))ms")
        }
        XCTAssertEqual(tx1.filter { $0.host == "youtube.com" }.count, 0, "Zero bare youtube.com 301 redirects")
        XCTAssertEqual(tx1.filter { $0.path.contains("/watch") }.count, 0, "Zero /watch HTML scrapes")
        XCTAssertEqual(tx1.filter { $0.path.contains("base.js") }.count, 0, "Zero base.js fetches")
        XCTAssertLessThanOrEqual(tx1.filter { $0.host == "www.youtube.com" }.count, 2, "Cold first song must make at most 2 www.youtube.com requests (visitor_id + player)")

        // 2. Warm song #2 (un-pre-resolved cold tap!) + prepared-next Song #3
        try? await Task.sleep(for: .milliseconds(350))
        _ = delegate.drain()
        let t2Start = Date()
        let track2 = Track(title: "Creep", youtubeURL: URL(string: "https://www.youtube.com/watch?v=XFkzRNyygfk")!, youtubeVideoID: "XFkzRNyygfk", duration: 238)
        let track3 = Track(title: "Not Like Us", youtubeURL: URL(string: "https://www.youtube.com/watch?v=T6eK-2OQtew")!, youtubeVideoID: "T6eK-2OQtew", duration: 274)
        manager.play(track2, in: [track2, track3], origin: .library)
        let t2PlayMs = await waitPlaying(manager, videoID: "XFkzRNyygfk")
        let t2TotalMs = Date().timeIntervalSince(t2Start) * 1000
        XCTAssertNotNil(t2PlayMs, "Track 2 must reach AVPlayer .playing cleanly")
        try? await Task.sleep(for: .milliseconds(500))
        let tx2 = delegate.drain()
        let ytTx2 = tx2.filter { $0.host.contains("youtube.com") }
        print("[LIVE-VERIFY] Track2(warm+play+prepNext) tapToPlayMs=\(Int(t2PlayMs ?? -1)) totalMs=\(Int(t2TotalMs)) totalTx=\(tx2.count) ytTx=\(ytTx2.count) redirects=\(tx2.filter { (300..<400).contains($0.status) }.count) newConns=\(tx2.filter { !$0.reused }.count) rxBytes=\(tx2.reduce(0) { $0 + $1.rxBytes })")
        for tx in tx2 {
            print("[LIVE-VERIFY]   tx2: \(tx.host)\(tx.path.prefix(45)) status=\(tx.status) proto=\(tx.proto) reused=\(tx.reused) rx=\(tx.rxBytes)B dur=\(Int(tx.durationMs))ms")
        }
        XCTAssertEqual(tx2.filter { $0.path.contains("/watch") }.count, 0)
        XCTAssertEqual(tx2.filter { $0.host == "youtube.com" }.count, 0)

        // Verify prepared-next handoff to Track 3
        try? await Task.sleep(for: .seconds(2))
        let nextStart = Date()
        manager.nextTrack()
        let t3PlayMs = await waitPlaying(manager, videoID: "T6eK-2OQtew")
        print("[LIVE-VERIFY] Track3(prepared-next handoff) tapToPlayMs=\(Int(t3PlayMs ?? -1)) elapsed=\(Int(Date().timeIntervalSince(nextStart)*1000))ms")
        XCTAssertNotNil(t3PlayMs, "Prepared-next handoff must succeed")

        // 3. Verify 2+2 playlist head pre-resolution + warm tap playback (only 2 new songs: gpyRI1j9t6c, kt0g4dWxEBo + 2 already cached!)
        let container = try ModelContainer(for: Track.self, Playlist.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let playlist = Playlist(name: "Live Check")
        container.mainContext.insert(playlist)
        let track4 = Track(title: "Send the Pain Below", youtubeURL: URL(string: "https://www.youtube.com/watch?v=gpyRI1j9t6c")!, youtubeVideoID: "gpyRI1j9t6c", duration: 252)
        let track5 = Track(title: "FourFiveSeconds", youtubeURL: URL(string: "https://www.youtube.com/watch?v=kt0g4dWxEBo")!, youtubeVideoID: "kt0g4dWxEBo", duration: 188)
        let playlistTracks = [track4, track5, track2, track3]
        manager.stop()
        try? await Task.sleep(for: .milliseconds(350))
        _ = delegate.drain()

        manager.preResolvePlaylistHeads(playlistTracks, playlistID: playlist.persistentModelID)
        let regHeads = manager.preResolutionIDsForTesting(owner: "playlist.regular")
        let shufHeads = manager.preResolutionIDsForTesting(owner: "playlist.shuffle")
        XCTAssertEqual(regHeads.count, 2, "Must submit 2 regular heads")
        XCTAssertEqual(shufHeads.count, 2, "Must submit 2 predetermined shuffle heads")

        // Wait up to 8s for regular head #1 (track4) to warm, then tap Play!
        for _ in 0..<400 where manager.cachedStreamURLForTesting("gpyRI1j9t6c") == nil {
            try? await Task.sleep(for: .milliseconds(20))
        }
        let pStart = Date()
        manager.restartPlaylist(playlistTracks, playlistID: playlist.persistentModelID)
        let pPlayMs = await waitPlaying(manager, videoID: "gpyRI1j9t6c")
        let txPlaylist = delegate.drain()
        print("[LIVE-VERIFY] Playlist(2+2 heads->warm tap) tapToPlayMs=\(Int(pPlayMs ?? -1)) elapsed=\(Int(Date().timeIntervalSince(pStart)*1000))ms newSongsTx=\(txPlaylist.count) ytTx=\(txPlaylist.filter { $0.host.contains("youtube.com") }.count) redirects=\(txPlaylist.filter { (300..<400).contains($0.status) }.count)")
        XCTAssertNotNil(pPlayMs, "Pre-resolved playlist Play must start cleanly")
        XCTAssertEqual(txPlaylist.filter { $0.path.contains("/watch") }.count, 0)

        // 4. Exercise ALL intelligence systems (Artist ALS + Recording Graph + Acoustic Enrichment + Official Artwork) alongside Radio resume!
        let radioResume = PlayableTrack(youtubeVideoID: "fJ9rUzIMcZQ", title: "Bohemian Rhapsody", channelTitle: "Queen", thumbnailURL: nil, duration: 354)
        let recService = RecommendationService()
        let recStart = Date()
        let seed = RecommendationSeed(
            youtubeVideoID: "fJ9rUzIMcZQ",
            canonicalIdentity: SongIdentity(artist: "Queen", title: "Bohemian Rhapsody"),
            youtubeTitle: "Queen - Bohemian Rhapsody",
            youtubeChannel: "Queen Official"
        )
        let recContext = RecommendationResolutionContext(
            sessionID: UUID(),
            epochID: UUID(),
            upcomingCount: 0
        )
        let batch = try await recService.recommendations(
            for: seed,
            excludingVideoIDs: [],
            excludingSongIdentities: [],
            context: recContext
        )
        let recMs = Date().timeIntervalSince(recStart) * 1000
        let art = await OfficialArtworkService.shared.resolveImage(
            for: ArtworkLookupRequest(
                artist: "Queen",
                title: "Bohemian Rhapsody",
                isrc: nil,
                videoID: "fJ9rUzIMcZQ",
                fallbackThumbnailURL: nil,
                persistedOfficialURL: nil
            ),
            tier: .thumbnail,
            priority: .high
        )
        print("[LIVE-VERIFY] AllIntelligence(ALS+Graph+Acoustic+Artwork) recCount=\(batch.recommendations.count) reservoir=\(batch.reservoirCandidates.count) recMs=\(Int(recMs)) officialArt=\(art != nil)")
        XCTAssertFalse(batch.recommendations.isEmpty, "Radio recommendation engine with all intelligence enabled must return candidates")

        // 5. Simulated relaunch replay of Track 1 (Radio resume) from persisted route-keyed cache -> ZERO HTTP requests!
        manager.flushPersistedStreamCacheForTesting()
        manager.stop()
        try? await Task.sleep(for: .milliseconds(300))

        let relaunchDelegate = LiveMetricsDelegate()
        let relaunchSession = URLSession(configuration: .default, delegate: relaunchDelegate, delegateQueue: nil)
        let relaunched = PlaybackManager(
            streamCacheFileURL: cacheFile,
            breakerFileURL: breakerFile,
            streamResolutionSession: relaunchSession
        )
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertNotNil(relaunched.cachedStreamURLForTesting("fJ9rUzIMcZQ"), "Persisted stream URL must be reused on relaunch on same route")
        let t4Start = Date()
        let track1 = Track(title: "Bohemian Rhapsody", youtubeURL: URL(string: "https://www.youtube.com/watch?v=fJ9rUzIMcZQ")!, youtubeVideoID: "fJ9rUzIMcZQ", duration: 354)
        relaunched.play(track1, in: [track1], origin: .library)
        let t4PlayMs = await waitPlaying(relaunched, videoID: "fJ9rUzIMcZQ")
        let tx4 = relaunchDelegate.drain()
        print("[LIVE-VERIFY] RadioResume(relaunch-cached) tapToPlayMs=\(Int(t4PlayMs ?? -1)) elapsed=\(Int(Date().timeIntervalSince(t4Start)*1000))ms httpTx=\(tx4.count)")
        XCTAssertNotNil(t4PlayMs, "Persisted cached stream must play cleanly on relaunch")
        XCTAssertEqual(tx4.count, 0, "Relaunch replay of persisted cached stream must issue 0 HTTP resolution requests")
        relaunched.stop()
    }
}
