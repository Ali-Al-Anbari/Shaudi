import XCTest
@testable import Shaudi

@MainActor
private final class FakeBackend {
    var ready: Set<String> = []
    var conditions = PreResolutionConditions()
    private(set) var started: [String] = []
    private(set) var cancelled: [String] = []
    private var waiting: [String: CheckedContinuation<Void, Error>] = [:]
    var failures: [String: Error] = [:]

    func makeBackend() -> PreResolutionScheduler.Backend {
        PreResolutionScheduler.Backend(
            isReady: { [self] in ready.contains($0) },
            resolve: { [self] id in
                started.append(id)
                try await withCheckedThrowingContinuation { waiting[id] = $0 }
                if let error = failures[id] { throw error }
                ready.insert(id)
            },
            cancel: { [self] id in
                cancelled.append(id)
                waiting.removeValue(forKey: id)?.resume(throwing: CancellationError())
            },
            conditions: { [self] in conditions }
        )
    }

    func complete(_ id: String) { waiting.removeValue(forKey: id)?.resume() }
    var inFlight: Set<String> { Set(waiting.keys) }
}

@MainActor
final class PreResolutionSchedulerTests: XCTestCase {
    private func settle() async { for _ in 0..<20 { await Task.yield() } }

    /// The scheduler works at low priority and can be slow to get a turn, so wait for the state itself.
    private func settle(until condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(2)) }
        await settle()
    }

    private func make(_ configure: (FakeBackend) -> Void = { _ in }, now: @escaping () -> Date = Date.init)
        -> (PreResolutionScheduler, FakeBackend)
    {
        let fake = FakeBackend()
        configure(fake)
        return (PreResolutionScheduler(backend: fake.makeBackend(), now: now), fake)
    }

    func testHigherPriorityRunsFirstWhenOnlyOneSlotIsFree() async {
        let (scheduler, fake) = make { $0.conditions.route = .cellular }   // limit 1
        scheduler.submit(owner: "a", context: .recents, ids: ["low"], priority: .background)
        await settle { fake.inFlight == ["low"] }
        fake.complete("low"); await settle { scheduler.runningIDs.isEmpty }
        scheduler.submit(owner: "a", context: .recents, ids: ["low2", "q"], priority: .background)
        scheduler.submit(owner: "b", context: .search, ids: ["hot"], priority: .visibleTarget)
        await settle { !fake.inFlight.isEmpty }
        XCTAssertEqual(fake.started.last, "low2", "the first slot was already taken before the better request arrived")
        fake.complete("low2"); await settle { !fake.inFlight.isEmpty }
        XCTAssertEqual(fake.started.last, "hot", "visible search outranks the older background request")
    }

    func testTwoOwnersWantingTheSameSongResolveItOnce() async {
        let (scheduler, fake) = make()
        scheduler.submit(owner: "search", context: .search, ids: ["x"], priority: .visibleTarget)
        scheduler.submit(owner: "detail", context: .trackDetail, ids: ["x"], priority: .immediate)
        await settle { !fake.inFlight.isEmpty }
        XCTAssertEqual(fake.started, ["x"])
        scheduler.release(owner: "search")
        XCTAssertTrue(fake.cancelled.isEmpty, "the other owner still wants it")
        scheduler.release(owner: "detail")
        XCTAssertEqual(fake.cancelled, ["x"])
    }

    func testAlreadyCachedSongsAreNeverRequested() async {
        let (scheduler, fake) = make { $0.ready = ["x"] }
        scheduler.submit(owner: "o", context: .library, ids: ["x"], priority: .background)
        await settle()
        XCTAssertTrue(fake.started.isEmpty)
        XCTAssertEqual(scheduler.counters[.library]?.cacheHits, 1)
    }

    func testNothingStartsWhileAudioIsCriticalAndResumesAfterwards() async {
        let (scheduler, fake) = make { $0.conditions.audioCritical = true }
        scheduler.submit(owner: "o", context: .search, ids: ["x"], priority: .visibleTarget)
        await settle()
        XCTAssertTrue(fake.started.isEmpty)
        fake.conditions.audioCritical = false
        scheduler.conditionsChanged()
        await settle { !fake.started.isEmpty }
        XCTAssertEqual(fake.started, ["x"])
    }

    func testConcurrencyAdaptsToNetworkPowerAndHeat() {
        XCTAssertEqual(PreResolutionConditions().maxConcurrent, 2)
        XCTAssertEqual(PreResolutionConditions(route: .cellular).maxConcurrent, 1)
        XCTAssertEqual(PreResolutionConditions(isConstrained: true).maxConcurrent, 1)
        XCTAssertEqual(PreResolutionConditions(lowPowerMode: true).maxConcurrent, 1)
        XCTAssertEqual(PreResolutionConditions(thermal: .fair).maxConcurrent, 1)
        XCTAssertEqual(PreResolutionConditions(thermal: .serious).maxConcurrent, 0)
        XCTAssertEqual(PreResolutionConditions(route: .unavailable).maxConcurrent, 0)
        XCTAssertEqual(PreResolutionConditions(memoryPressure: true).maxConcurrent, 0)
        XCTAssertEqual(PreResolutionConditions(foregroundBusy: true).maxConcurrent, 0)
        XCTAssertEqual(PreResolutionConditions().queueLookahead, 3)
        XCTAssertEqual(PreResolutionConditions(route: .cellular).queueLookahead, 2)
    }

    func testReplacingAnOwnersListCancelsWhatIsNoLongerWanted() async {
        let (scheduler, fake) = make()
        scheduler.submit(owner: "search", context: .search, ids: ["a", "b"], priority: .visibleTarget)
        await settle { fake.inFlight.count == 2 }
        scheduler.submit(owner: "search", context: .search, ids: ["b", "c"], priority: .visibleTarget)
        await settle { fake.inFlight == ["b", "c"] }
        XCTAssertEqual(fake.cancelled, ["a"])
        XCTAssertEqual(fake.started, ["a", "b", "c"])
        XCTAssertFalse(scheduler.runningIDs.contains("a"))
    }

    func testPromotedSongKeepsResolvingAndIsCountedAsUseful() async {
        let (scheduler, fake) = make()
        scheduler.submit(owner: "search", context: .search, ids: ["x"], priority: .visibleTarget)
        await settle { !fake.inFlight.isEmpty }
        scheduler.promote("x")
        scheduler.release(owner: "search")
        XCTAssertTrue(fake.cancelled.isEmpty, "a tapped song must keep resolving for the foreground path to join")
        fake.complete("x"); await settle { scheduler.counters[.search]?.completed == 1 }
        XCTAssertEqual(scheduler.counters[.search]?.useful, 1)
        XCTAssertEqual(scheduler.counters[.search]?.completed, 1)
    }

    func testYieldingToPlaybackRequeuesAndResumes() async {
        let (scheduler, fake) = make()
        scheduler.submit(owner: "o", context: .radio, ids: ["a", "b"], priority: .upcoming)
        await settle { fake.inFlight.count == 2 }
        scheduler.yieldToPlayback(keeping: ["a"])
        await settle()
        XCTAssertEqual(fake.cancelled, ["b"])
        XCTAssertEqual(scheduler.queuedIDs, ["b"], "cancelled work is requeued, not dropped")
        XCTAssertEqual(scheduler.runningIDs, ["a"])
    }

    func testUsefulAndWastedAreCountedByContext() async {
        let (scheduler, fake) = make()
        scheduler.submit(owner: "o", context: .history, ids: ["a", "b"], priority: .background)
        await settle { fake.inFlight.count == 2 }
        fake.complete("a"); fake.complete("b"); await settle { scheduler.counters[.history]?.completed == 2 }
        scheduler.promote("a")
        XCTAssertEqual(scheduler.counters[.history]?.completed, 2)
        XCTAssertEqual(scheduler.counters[.history]?.useful, 1)
        XCTAssertEqual(scheduler.counters[.history]?.wasted, 1)
    }

    func testOnlyTheLastDebouncedListLands() async throws {
        let (scheduler, fake) = make()
        scheduler.submit(owner: "search", context: .search, ids: ["old"], priority: .visibleTarget, debounce: .milliseconds(80))
        scheduler.submit(owner: "search", context: .search, ids: ["new"], priority: .visibleTarget, debounce: .milliseconds(80))
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(fake.started, ["new"])
    }

    func testFailuresOpenTheBreakerAndPausePumping() async {
        var clock = Date(timeIntervalSince1970: 1_000)
        let (scheduler, fake) = make({ _ in }, now: { clock })
        for id in ["a", "b", "c"] { fake.failures[id] = URLError(.badServerResponse) }
        scheduler.submit(owner: "o", context: .search, ids: ["a", "b", "c", "d"], priority: .visibleTarget)
        for id in ["a", "b", "c"] {
            await settle { fake.inFlight.contains(id) }
            fake.complete(id)
            await settle { !scheduler.runningIDs.contains(id) }
        }
        XCTAssertTrue(scheduler.breaker.isOpen(now: clock))
        scheduler.submit(owner: "p", context: .search, ids: ["e"], priority: .explicit)
        await settle()
        XCTAssertFalse(fake.started.contains("e"), "an open breaker starts nothing, whatever the priority")
        clock = clock.addingTimeInterval(PreResolutionCircuitBreaker.baseBackoff + 1)
        XCTAssertTrue(scheduler.breaker.isHalfOpen(now: clock))
    }

    func testBreakerBackoffAndRateLimit() {
        var breaker = PreResolutionCircuitBreaker()
        let t0 = Date(timeIntervalSince1970: 0)
        breaker.recordFailure(rateLimited: false, now: t0)
        breaker.recordFailure(rateLimited: false, now: t0)
        XCTAssertFalse(breaker.isOpen(now: t0), "two ordinary failures are not enough")
        breaker.recordFailure(rateLimited: true, now: t0)
        XCTAssertTrue(breaker.isOpen(now: t0))
        XCTAssertFalse(breaker.isOpen(now: t0.addingTimeInterval(16)))
        breaker.recordFailure(rateLimited: false, now: t0.addingTimeInterval(16))   // failed probe
        XCTAssertTrue(breaker.isOpen(now: t0.addingTimeInterval(16 + 29)), "second trip backs off twice as long")
        breaker.recordSuccess()
        XCTAssertFalse(breaker.isOpen(now: t0.addingTimeInterval(16)))
        var single = PreResolutionCircuitBreaker()
        single.recordFailure(rateLimited: true, now: t0)
        XCTAssertTrue(single.isOpen(now: t0), "a rate-limit signal opens it at once")
        XCTAssertTrue(PreResolutionCircuitBreaker.isRateLimit(URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "HTTP 429"])))
        XCTAssertFalse(PreResolutionCircuitBreaker.isRateLimit(URLError(.timedOut)))
    }

    func testMemoryPressureDropsQueuedWorkAndPausesStarts() async {
        var clock = Date(timeIntervalSince1970: 5_000)
        let (scheduler, fake) = make({ $0.conditions.route = .cellular }, now: { clock })
        scheduler.submit(owner: "o", context: .library, ids: ["a", "b"], priority: .background)
        await settle { !fake.inFlight.isEmpty }
        scheduler.noteMemoryPressure()
        XCTAssertEqual(fake.cancelled, ["a"])
        XCTAssertTrue(scheduler.queuedIDs.isEmpty)
        scheduler.submit(owner: "o2", context: .library, ids: ["c"], priority: .background)
        await settle()
        XCTAssertFalse(fake.started.contains("c"))
        clock = clock.addingTimeInterval(PreResolutionScheduler.memoryPressureCooldown + 1)
        scheduler.conditionsChanged()
        await settle { fake.started.contains("c") }
        XCTAssertTrue(fake.started.contains("c"))
    }
}
