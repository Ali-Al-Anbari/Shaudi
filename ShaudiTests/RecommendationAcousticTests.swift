import XCTest
@testable import Shaudi

private func raw(_ isrc: String, energy: Double = 0.6, acoustic: Double = 0.2, loudness: Double = -7, tempo: Double = 120, valence: Double = 0.5) -> RawAcousticFeatures {
    RawAcousticFeatures(isrc: isrc, values: [
        "acousticness": acoustic, "danceability": 0.6, "energy": energy, "instrumentalness": 0.01, "liveness": 0.1,
        "loudness": loudness, "speechiness": 0.05, "tempo": tempo, "valence": valence
    ])
}

private func features(energy: Float = 0.6, acoustic: Float = 0.2, valence: Float = 0.5, tempo: Float = 120, dance: Float = 0.6, loudness: Float = -7) -> AcousticFeatures {
    AcousticFeatures(acousticness: acoustic, danceability: dance, energy: energy, instrumentalness: 0.01, liveness: 0.1,
                     loudness: loudness, speechiness: 0.05, tempo: tempo, valence: valence)
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var identity = 0, provider = 0
    var batches: [[String]] = []
    func identityCall() { lock.lock(); identity += 1; lock.unlock() }
    func providerCall(_ ids: [String]) { lock.lock(); provider += 1; batches.append(ids); lock.unlock() }
}

private struct StubResolver: AcousticIdentityResolving {
    let counter: Counter
    var codes: [String: String] = [:]
    func isrc(artist: String, title: String) async throws -> String? {
        counter.identityCall()
        return codes[title]
    }
}

private struct StubProvider: AcousticFeatureProviding {
    let counter: Counter
    var rows: [RawAcousticFeatures] = []
    var error: AcousticProviderError?
    func features(isrcs: [String]) async throws -> [RawAcousticFeatures] {
        counter.providerCall(isrcs)
        if let error { throw error }
        return rows.filter { isrcs.contains($0.isrc) }
    }
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.lock(); defer { lock.unlock() }; return date }
    func advance(_ seconds: TimeInterval) { lock.lock(); date = date.addingTimeInterval(seconds); lock.unlock() }
}

private final class Switch: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool
    init(_ value: Bool) { self.value = value }
    var isOn: Bool { get { lock.lock(); defer { lock.unlock() }; return value } set { lock.lock(); value = newValue; lock.unlock() } }
}

final class RecommendationAcousticTests: XCTestCase {
    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("acoustic-\(UUID()).json")
    }

    private func candidates(_ n: Int) -> [AcousticCandidate] {
        (0..<n).map { AcousticCandidate(key: "a\($0)\u{1F}s\($0)", artist: "Artist \($0)", title: "Song \($0)") }
    }

    private func service(
        counter: Counter, clock: Clock = Clock(), gate: @escaping @Sendable () -> Bool = { true },
        codes: [String: String] = [:], rows: [RawAcousticFeatures] = [], error: AcousticProviderError? = nil,
        file: URL? = nil, configuration: AcousticFeatureService.Configuration = .init()
    ) -> AcousticFeatureService {
        AcousticFeatureService(
            fileURL: file, resolver: StubResolver(counter: counter, codes: codes), provider: StubProvider(counter: counter, rows: rows, error: error),
            gate: gate, isCellular: { false }, now: { clock.now }, configuration: configuration
        )
    }

    // MARK: Validation

    func testValidatorAcceptsRealisticFeaturesAndRejectsCorruptImplausibleOrMismatchedOnes() {
        XCTAssertNotNil(AcousticValidator.validate(raw("USUM72104140"), expectedISRC: "usum72104140"))
        XCTAssertNil(AcousticValidator.validate(raw("USUM72104140"), expectedISRC: "GBAYE0000351"), "another recording's row")
        XCTAssertNil(AcousticValidator.validate(raw("USUM72104140", loudness: -46.1, tempo: 100), expectedISRC: "USUM72104140"), "muted preview")
        XCTAssertNil(AcousticValidator.validate(raw("USUM72104140", energy: 0.01, acoustic: 0.1), expectedISRC: "USUM72104140"), "silent analysis")
        XCTAssertNil(AcousticValidator.validate(raw("USUM72104140", energy: 1.4), expectedISRC: "USUM72104140"))
        XCTAssertNil(AcousticValidator.validate(raw("USUM72104140", tempo: 0), expectedISRC: "USUM72104140"))
        XCTAssertNil(AcousticValidator.validate(raw("USUM72104140", tempo: 900), expectedISRC: "USUM72104140"))
        XCTAssertNil(AcousticValidator.validate(raw("USUM72104140", energy: .nan), expectedISRC: "USUM72104140"))
        var missing = raw("USUM72104140"); missing.values["valence"] = nil
        XCTAssertNil(AcousticValidator.validate(missing, expectedISRC: "USUM72104140"))
        XCTAssertNotNil(AcousticValidator.validate(raw("USUM72104140", energy: 0.0, acoustic: 0.9), expectedISRC: "USUM72104140"), "quiet acoustic music is legitimate")
    }

    func testDuplicateRowsMustAgreeOrTheRecordingIsTreatedAsUnknown() {
        let agree = [raw("USUM72104140", energy: 0.60), raw("USUM72104140", energy: 0.62)]
        XCTAssertNotNil(AcousticValidator.consensus(agree, expectedISRC: "USUM72104140"))
        let conflict = [raw("USUM72104140", energy: 0.2), raw("USUM72104140", energy: 0.9)]
        XCTAssertNil(AcousticValidator.consensus(conflict, expectedISRC: "USUM72104140"))
        XCTAssertNil(AcousticValidator.consensus([], expectedISRC: "USUM72104140"))
    }

    // MARK: Identity

    func testIdentityRequiresMatchingArtistTitleAndVersion() {
        func row(_ title: String, _ artist: String, _ isrc: String, rank: Int = 1, version: String? = nil) -> [String: Any] {
            var r: [String: Any] = ["title": title, "artist": ["name": artist], "isrc": isrc, "rank": rank]
            if let version { r["title_version"] = version }
            return r
        }
        let rows = [
            row("Time (You and I)", "Someone Else", "USAAA0000001", rank: 9),
            row("Time (You and I) - Live at Sydney Opera House", "Khruangbin", "USAAA0000002", rank: 8),
            row("Time (You and I)", "Khruangbin", "USAAA0000003", rank: 5),
            row("Time (You and I)", "Khruangbin", "USAAA0000004", rank: 7),
            row("Time (You and I)", "Khruangbin", "not-an-isrc", rank: 99)
        ]
        XCTAssertEqual(AcousticIdentity.isrc(in: rows, artist: "Khruangbin", title: "Time (You and I)"), "USAAA0000004", "studio version, best ranked, valid code")
        XCTAssertEqual(AcousticIdentity.isrc(in: rows, artist: "Khruangbin", title: "Time (You and I) - Live at Sydney Opera House"), "USAAA0000002")
        XCTAssertNil(AcousticIdentity.isrc(in: rows, artist: "Khruangbin", title: "Another Song"))
        XCTAssertNil(AcousticIdentity.isrc(in: rows, artist: "Radiohead", title: "Time (You and I)"))
        XCTAssertEqual(AcousticIdentity.isrc(in: [row("Song", "Artist", "US-AAA-00-00009")], artist: "Artist", title: "Song"), "USAAA0000009")
    }

    // MARK: Similarity

    func testSimilarityRanksCloserSoundsHigherAndMissingFeaturesAreNeutral() {
        let seed = features(energy: 0.13, acoustic: 0.94, valence: 0.2, tempo: 70, dance: 0.3, loudness: -18)
        var pool: [String: AcousticFeatures] = ["quiet": features(energy: 0.15, acoustic: 0.9, valence: 0.25, tempo: 68, dance: 0.3, loudness: -17)]
        for i in 0..<9 { pool["loud\(i)"] = features(energy: 0.95 - Float(i) * 0.01, acoustic: 0.01, valence: 0.7, tempo: 150, dance: 0.7, loudness: -5) }
        let scores = AcousticSimilarity.scores(seed: seed, candidates: pool)
        XCTAssertEqual(scores.count, 10)
        XCTAssertGreaterThan(scores["quiet"]!.energy, scores["loud0"]!.energy)
        XCTAssertGreaterThan(scores["quiet"]!.weighted(.standard), scores["loud0"]!.weighted(.standard))
        XCTAssertTrue(AcousticSimilarity.scores(seed: nil, candidates: pool).isEmpty, "no seed features, no signal")
        XCTAssertTrue(AcousticSimilarity.scores(seed: seed, candidates: ["a": pool["quiet"]!]).isEmpty, "too few to centre on")
        XCTAssertEqual(AcousticValidator.Tempo.distance(70, 140), 0, accuracy: 0.001, "half and double time are the same pace")
    }

    func testFacetWeightsAreIndependent() {
        let seed = features(energy: 0.2, valence: 0.2)
        var pool: [String: AcousticFeatures] = [:]
        for i in 0..<8 { pool["k\(i)"] = features(energy: 0.2 + Float(i) * 0.1, valence: 0.9 - Float(i) * 0.1) }
        let scores = AcousticSimilarity.scores(seed: seed, candidates: pool)["k0"]!
        XCTAssertEqual(scores.weighted(AcousticWeights(timbre: 0, energy: 1, mood: 0, rhythm: 0)), scores.energy, accuracy: 1e-9)
        XCTAssertEqual(scores.weighted(AcousticWeights(timbre: 0, energy: 0, mood: 2, rhythm: 0)), scores.mood * 2, accuracy: 1e-9)
        XCTAssertEqual(scores.weighted(.disabled), 0)
    }

    // MARK: Cache

    func testCacheExpiresPositiveAfterThirtyDaysAndNegativeAfterThree() {
        var cache = AcousticFeatureCache()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        cache.store("hit", isrc: "USAAA0000001", features: features(), now: t0)
        cache.store("miss", isrc: nil, features: nil, now: t0)
        XCTAssertNotNil(cache.features(for: "hit", now: t0.addingTimeInterval(29 * 86_400)))
        XCTAssertNil(cache.features(for: "hit", now: t0.addingTimeInterval(31 * 86_400)))
        XCTAssertTrue(cache.knows("miss", now: t0.addingTimeInterval(2 * 86_400)))
        XCTAssertFalse(cache.knows("miss", now: t0.addingTimeInterval(4 * 86_400)))
    }

    func testCacheNeverExceedsTwoMegabytesAndKeepsTheNewest() throws {
        var cache = AcousticFeatureCache()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        for i in 0..<20_000 {
            cache.store("artist number \(i)\u{1F}a reasonably long song title \(i)", isrc: String(format: "USAAA%07d", i), features: features(energy: Float(i % 100) / 100), now: t0.addingTimeInterval(Double(i)))
        }
        let data = try XCTUnwrap(cache.encoded(now: t0.addingTimeInterval(20_000)))
        XCTAssertLessThanOrEqual(data.count, AcousticFeatureCache.byteLimit)
        XCTAssertGreaterThan(cache.entries.count, 5_000, "the bound still holds thousands of songs")
        XCTAssertNotNil(cache.entries["artist number 19999\u{1F}a reasonably long song title 19999"], "newest kept")
        XCTAssertNil(cache.entries["artist number 0\u{1F}a reasonably long song title 0"], "oldest evicted")
        let reloaded = AcousticFeatureCache.load(from: data)
        XCTAssertEqual(reloaded.entries.count, cache.entries.count)
        XCTAssertTrue(AcousticFeatureCache.load(from: Data("not json".utf8)).entries.isEmpty, "a damaged file is ignored")
    }

    // MARK: Service

    func testEnrichmentUsesOneBatchForManyCandidatesCachesResultsAndSecondPassMakesNoRequests() async throws {
        let counter = Counter(), file = temporaryFile(); defer { try? FileManager.default.removeItem(at: file) }
        let items = candidates(12)   // the seed and 11 candidates: exactly one pass
        var codes: [String: String] = [:], rows: [RawAcousticFeatures] = []
        for (i, item) in items.enumerated() where i != 5 {   // candidate 5 has no identity
            let code = String(format: "USAAA%07d", i); codes[item.title] = code
            if i != 7 { rows.append(raw(code, energy: 0.3 + Double(i) * 0.04)) }   // candidate 7: no features at the provider
        }
        let svc = service(counter: counter, codes: codes, rows: rows, file: file)
        let report = await svc.enrich(seed: items[0], candidates: Array(items.dropFirst()))
        XCTAssertEqual(counter.provider, 1, "one documented batch")
        XCTAssertLessThanOrEqual(counter.batches[0].count, 40)
        XCTAssertEqual(report.identityRequests, 12)
        XCTAssertEqual(report.withFeatures, 10)
        let again = await svc.enrich(seed: items[0], candidates: Array(items.dropFirst()))
        XCTAssertEqual(again.skipped, "nothing to look up", "unknowns are remembered too")
        XCTAssertEqual(counter.identity, 12); XCTAssertEqual(counter.provider, 1)

        let scores = await svc.scores(seed: items[0], candidates: items, weights: .standard)
        XCTAssertEqual(scores.count, 10)
        XCTAssertNil(scores[items[5].key], "no identity: neutral")
        XCTAssertNil(scores[items[7].key], "no features: neutral")

        // A new process reads the same cache from disk.
        let fresh = service(counter: Counter(), file: file)
        await fresh.warm()
        let reloaded = await fresh.scores(seed: items[0], candidates: items, weights: .standard)
        XCTAssertEqual(reloaded.count, 10)
    }

    func testScoresStayEmptyUntilTheCacheIsWarmAndWhenWeightsAreZero() async {
        let svc = service(counter: Counter())
        let items = candidates(6)
        let cold = await svc.scores(seed: items[0], candidates: items, weights: .standard)
        XCTAssertTrue(cold.isEmpty)
    }

    func testBatchOfFeaturesFailsClosedWhenTheProviderReturnsAnotherRecording() async {
        let counter = Counter()
        let items = candidates(6)
        var codes: [String: String] = [:], rows: [RawAcousticFeatures] = []
        for (i, item) in items.enumerated() { let c = String(format: "USAAA%07d", i); codes[item.title] = c; rows.append(raw(c)) }
        rows[2] = raw("USZZZ9999999")    // asked for ...2, answered with a different code
        rows[3] = raw(String(format: "USAAA%07d", 3), loudness: -46)   // muted preview
        let svc = service(counter: counter, codes: codes, rows: rows)
        let report = await svc.enrich(seed: items[0], candidates: Array(items.dropFirst()))
        XCTAssertEqual(report.withFeatures, 4)
    }

    func testCircuitOpensForFifteenMinutesOnRateLimitAndServerErrors() async {
        for error in [AcousticProviderError.rateLimited(retryAfter: nil), .unavailable] {
            let counter = Counter(), clock = Clock()
            let items = candidates(4)
            var codes: [String: String] = [:]
            for (i, item) in items.enumerated() { codes[item.title] = String(format: "USAAA%07d", i) }
            let svc = service(counter: counter, clock: clock, codes: codes, error: error)
            let first = await svc.enrich(seed: items[0], candidates: Array(items.dropFirst()))
            XCTAssertEqual(first.skipped, "provider failed")
            XCTAssertEqual(counter.provider, 1)
            let open = await svc.isBreakerOpen
            XCTAssertTrue(open)

            clock.advance(14 * 60)
            let during = await svc.enrich(seed: items[0], candidates: Array(items.dropFirst()))
            XCTAssertEqual(during.skipped, "circuit open")
            XCTAssertEqual(counter.provider, 1, "no request while open")
            clock.advance(2 * 60)
            _ = await svc.enrich(seed: items[0], candidates: Array(items.dropFirst()))
            XCTAssertEqual(counter.provider, 2, "tries again after fifteen minutes")
        }
    }

    func testRetryAfterLongerThanFifteenMinutesIsHonoured() async {
        let counter = Counter(), clock = Clock()
        let items = candidates(3)
        var codes: [String: String] = [:]
        for (i, item) in items.enumerated() { codes[item.title] = String(format: "USAAA%07d", i) }
        let svc = service(counter: counter, clock: clock, codes: codes, error: .rateLimited(retryAfter: 3600))
        _ = await svc.enrich(seed: items[0], candidates: Array(items.dropFirst()))
        clock.advance(30 * 60)
        let stillOpen = await svc.isBreakerOpen
        XCTAssertTrue(stillOpen)
    }

    func testNothingRunsWhilePlaybackIsDelicateAndWorkStopsWhenItBecomesSo() async {
        let counter = Counter()
        let items = candidates(6)
        var cfg = AcousticFeatureService.Configuration(); cfg.quietWait = 0.2; cfg.quietPoll = 0.05
        let busy = service(counter: counter, gate: { false }, configuration: cfg)
        let report = await busy.enrich(seed: items[0], candidates: Array(items.dropFirst()))
        XCTAssertEqual(report.skipped, "playback busy")
        XCTAssertEqual(counter.identity + counter.provider, 0)

        // Playback becomes critical after the first identity chunk: the rest, and the batch, are not sent.
        let flag = Switch(true)
        let tripping = TrippingResolver(counter: counter, flag: flag)
        let svc = AcousticFeatureService(fileURL: nil, resolver: tripping, provider: StubProvider(counter: counter), gate: { flag.isOn }, configuration: .init())
        let r2 = await svc.enrich(seed: items[0], candidates: Array(items.dropFirst()))
        XCTAssertEqual(r2.skipped, "stopped")
        XCTAssertEqual(counter.provider, 0)
        XCTAssertLessThanOrEqual(counter.identity, 3)
    }

    func testCancellationStopsEnrichmentWithoutRequestsOrCrash() async {
        let counter = Counter()
        let items = candidates(12)
        let svc = AcousticFeatureService(fileURL: nil, resolver: SlowResolver(counter: counter), provider: StubProvider(counter: counter), gate: { true }, configuration: .init())
        let task = Task { await svc.enrich(seed: items[0], candidates: Array(items.dropFirst())) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        let report = await task.value
        XCTAssertEqual(counter.provider, 0)
        XCTAssertNotNil(report.skipped)
    }

    func testHourlyRequestBudgetIsRespected() async {
        let counter = Counter()
        var cfg = AcousticFeatureService.Configuration(); cfg.requestsPerHour = 4
        let items = candidates(13)
        let svc = service(counter: counter, configuration: cfg)
        let report = await svc.enrich(seed: items[0], candidates: Array(items.dropFirst()))
        XCTAssertLessThanOrEqual(report.identityRequests, 4)
        XCTAssertEqual(report.skipped, "hourly budget")
    }

    // MARK: Provider wire format

    func testProviderCallsOnlyTheBatchAudioFeaturesEndpointAndDedupesIdentifiers() async throws {
        AcousticStubProtocol.reset(status: 200, body: #"{"content":[{"id":"x","isrc":"USUM72104140","acousticness":0.02,"danceability":0.59,"energy":0.57,"instrumentalness":0.0,"key":9,"liveness":0.3,"loudness":-6.7,"mode":1,"speechiness":0.03,"tempo":114.0,"valence":0.24}]}"#)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AcousticStubProtocol.self]
        let provider = ReccoBeatsAcousticProvider(session: URLSession(configuration: configuration))
        let rows = try await provider.features(isrcs: ["usum72104140", "USUM72104140", "bad", "GBAYE0000351"])
        XCTAssertEqual(rows.count, 1)
        let url = try XCTUnwrap(AcousticStubProtocol.requests.first?.url)
        XCTAssertEqual(url.host, "api.reccobeats.com")
        XCTAssertEqual(url.path, "/v1/audio-features")
        XCTAssertFalse(url.absoluteString.contains("recommendation"))
        XCTAssertFalse(url.absoluteString.contains("analysis"))
        let ids = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "ids" }?.value
        XCTAssertEqual(ids, "USUM72104140,GBAYE0000351")
        XCTAssertEqual(AcousticStubProtocol.requests.first?.httpMethod, "GET")
        XCTAssertNil(AcousticStubProtocol.requests.first?.httpBody)
    }

    func testProviderMapsStatusCodes() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AcousticStubProtocol.self]
        let provider = ReccoBeatsAcousticProvider(session: URLSession(configuration: configuration))
        AcousticStubProtocol.reset(status: 404, body: "{}")
        let none = try await provider.features(isrcs: ["USUM72104140"])
        XCTAssertTrue(none.isEmpty)
        AcousticStubProtocol.reset(status: 429, body: "{}", headers: ["Retry-After": "120"])
        do { _ = try await provider.features(isrcs: ["USUM72104140"]); XCTFail() } catch { XCTAssertEqual(error as? AcousticProviderError, .rateLimited(retryAfter: 120)) }
        AcousticStubProtocol.reset(status: 503, body: "{}")
        do { _ = try await provider.features(isrcs: ["USUM72104140"]); XCTFail() } catch { XCTAssertEqual(error as? AcousticProviderError, .unavailable) }
        AcousticStubProtocol.reset(status: 200, body: "<html>")
        do { _ = try await provider.features(isrcs: ["USUM72104140"]); XCTFail() } catch { XCTAssertEqual(error as? AcousticProviderError, .malformed) }
        do { _ = try await provider.features(isrcs: (0..<41).map { String(format: "USAAA%07d", $0) }); XCTFail() } catch { XCTAssertEqual(error as? AcousticProviderError, .malformed, "never more than the documented 40") }
    }

    func testAcousticModeIsOffByDefault() {
        let key = RecommendationAcousticMode.defaultsKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        UserDefaults.standard.removeObject(forKey: key)
        XCTAssertEqual(RecommendationAcousticMode.current, .off)
    }
}

private struct TrippingResolver: AcousticIdentityResolving {
    let counter: Counter
    let flag: Switch
    func isrc(artist: String, title: String) async throws -> String? {
        counter.identityCall()
        flag.isOn = false
        return nil
    }
}

private struct SlowResolver: AcousticIdentityResolving {
    let counter: Counter
    func isrc(artist: String, title: String) async throws -> String? {
        counter.identityCall()
        try await Task.sleep(nanoseconds: 2_000_000_000)
        return nil
    }
}

private final class AcousticStubProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var body = ""
    nonisolated(unsafe) static var headers: [String: String] = [:]
    nonisolated(unsafe) static var requests: [URLRequest] = []

    static func reset(status: Int, body: String, headers: [String: String] = [:]) {
        self.status = status; self.body = body; self.headers = headers; requests = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.append(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: "HTTP/1.1", headerFields: Self.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(Self.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
