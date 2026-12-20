//
//  PreResolutionScheduler.swift
//  Shaudi
//
//  The one place that decides which stream URLs get resolved ahead of a tap.
//  It owns no cache and no resolver: PlaybackManager supplies both through `Backend`, so
//  `resolvedStreamCache`, `inFlightResolutions` and `resolutionTask(for:)` stay the only copies.
//  Contract for other systems (artwork, recommendations): docs/playback/unified-preresolution.md.
//

import Foundation

/// Lower raw value runs first. Foreground playback and prepared-next never queue here: they call
/// PlaybackManager directly and the scheduler yields to them (see `PreResolutionConditions`).
nonisolated enum PreResolutionPriority: Int, Comparable, Sendable {
    case explicit = 0        // the user asked for it: promoted from a queued/in-flight speculative entry
    case preparedNext = 1    // reserved: handled by beginPreResolvingNextTrack, listed for the contract
    case immediate = 2       // high-confidence next target (Track detail, resume song of the open station)
    case visibleTarget = 3   // visible Search results, playlist Play / Shuffle heads
    case upcoming = 4        // Radio and queue candidates
    case background = 5      // other visible or recently used songs

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

nonisolated enum PreResolutionContext: String, CaseIterable, Sendable {
    case search, searchRecommendations, queue, radio, radioStation, savedStations
    case playlist, playlistShuffle, playlistRecommendations, library, recents, history
    case topTracks, trackDetail, artist
}

/// What the device is doing right now. Pure, so the policy is testable.
nonisolated struct PreResolutionConditions: Equatable, Sendable {
    var route: PlaybackNetworkRoute = .wifi
    var isExpensive = false
    var isConstrained = false
    var lowPowerMode = false
    var thermal: ProcessInfo.ThermalState = .nominal
    var memoryPressure = false
    /// RecommendationPlaybackActivity.isAudioCritical: starting, buffering, seeking, retrying, recovering.
    var audioCritical = false
    /// A foreground or prepared-next resolution is in flight.
    var foregroundBusy = false
    /// App is backgrounded: keep playing queue/Radio lookahead running, pause UI-screen speculation.
    var isAppBackgrounded = false

    /// 0 means "start nothing now". Speculative work yields completely to playback.
    var maxConcurrent: Int {
        if route == .unavailable || audioCritical || foregroundBusy || memoryPressure { return 0 }
        if thermal == .serious || thermal == .critical { return 0 }
        if lowPowerMode || isConstrained || isExpensive || route == .cellular || thermal == .fair { return 1 }
        return 2
    }

    /// Starting target counts (adaptive, not quotas): keep high-intent preparation (playlists, search,
    /// radio, queue) responsive on Wi-Fi and cellular, while keeping passive cold-launch browsing modest
    /// so repeated launches never trigger YouTube IP rate limits.
    var generous: Bool { maxConcurrent >= 2 }
    var searchTargets: Int {
        if isConstrained { return 1 }
        return generous ? 4 : 3
    }
    var listTargets: Int {
        if isConstrained { return 0 }
        return 2
    }
    var dashboardTargets: Int {
        0
    }
    var queueLookahead: Int {
        if isConstrained { return 1 }
        return generous ? 3 : 2
    }

    /// Whether a queued entry should be dispatched right now.
    func allowsDispatch(priority: PreResolutionPriority, context: PreResolutionContext) -> Bool {
        if isAppBackgrounded {
            switch context {
            case .queue, .radio:
                return true
            default:
                return priority <= .preparedNext
            }
        }
        if isConstrained && priority == .background {
            return false
        }
        return true
    }

    static func current(route: PlaybackNetworkRoute, isExpensive: Bool, isConstrained: Bool,
                        audioCritical: Bool, foregroundBusy: Bool, memoryPressure: Bool,
                        isAppBackgrounded: Bool = false) -> Self {
        let info = ProcessInfo.processInfo
        return Self(route: route, isExpensive: isExpensive, isConstrained: isConstrained,
                    lowPowerMode: info.isLowPowerModeEnabled, thermal: info.thermalState,
                    memoryPressure: memoryPressure, audioCritical: audioCritical,
                    foregroundBusy: foregroundBusy, isAppBackgrounded: isAppBackgrounded)
    }
}

/// Opens on repeated failures or at once on a rate-limit signal; one probe after the back-off; doubles on a failed probe.
nonisolated struct PreResolutionCircuitBreaker: Codable, Equatable, Sendable {
    static let failureThreshold = 3
    static let baseBackoff: TimeInterval = 15
    static let maxBackoff: TimeInterval = 600

    private(set) var consecutiveFailures = 0
    private(set) var trips = 0
    private(set) var openUntil: Date?

    func isOpen(now: Date) -> Bool { openUntil.map { now < $0 } ?? false }
    /// Back-off elapsed, but no success has closed the breaker yet: only one request may probe.
    func isHalfOpen(now: Date) -> Bool { openUntil.map { now >= $0 } ?? false }

    mutating func recordSuccess() { consecutiveFailures = 0; trips = 0; openUntil = nil }

    mutating func recordFailure(rateLimited: Bool, now: Date) {
        consecutiveFailures += 1
        guard rateLimited || consecutiveFailures >= Self.failureThreshold else { return }
        trips += 1
        let backoff = min(Self.maxBackoff, Self.baseBackoff * pow(2, Double(trips - 1)))
        openUntil = now.addingTimeInterval(backoff)
    }

    static func isRateLimit(_ error: Error) -> Bool {
        let text = String(describing: error).lowercased()
        // Detect explicit HTTP 429 / YouTubeKitError.rateLimited as well as legacy /sorry/index
        // HTML parse failures (regexMatchError / htmlParseError).
        return [
            "429", "too many requests", "rate limit", "ratelimit", "rate limited",
            "unusual traffic", "sign in to confirm", "not a bot",
            "regexmatcherror", "htmlparseerror"
        ].contains { text.contains($0) }
    }
}

@MainActor
final class PreResolutionScheduler {
    struct Backend {
        /// A valid cached URL already exists (unexpired, per SignedStreamURLPolicy).
        var isReady: (String) -> Bool
        /// Resolve through PlaybackManager.resolutionTask (joins any in-flight resolution of the same video).
        var resolve: (String) async throws -> Void
        /// Cancel the in-flight resolution unless playback needs it.
        var cancel: (String) -> Void
        var conditions: () -> PreResolutionConditions
    }

    struct Counters: Codable, Equatable {
        var submitted = 0, cacheHits = 0, started = 0, completed = 0, failed = 0, cancelled = 0, useful = 0
        /// Resolved ahead of time but never used for a tap.
        var wasted: Int { max(0, completed - useful) }
    }

    private struct Entry {
        var id: String
        var priority: PreResolutionPriority
        var context: PreResolutionContext
        var rank: Int
        var owners: Set<String>
        var task: Task<Void, Never>?
        var run = 0
        var promoted = false
    }

    private let backend: Backend
    private let now: () -> Date
    private let breakerFileURL: URL?
    private let backgroundSpacing: TimeInterval
    private var entries: [String: Entry] = [:]
    private var ownerIDs: [String: [String]] = [:]
    private var debounces: [String: Task<Void, Never>] = [:]
    private var nextRank = 0
    private var recheck: Task<Void, Never>?
    private var failedAt: [String: Date] = [:]
    private var resolvedBy: [String: PreResolutionContext] = [:]
    private var memoryPressureUntil: Date?
    private var lastBackgroundDispatchAt: Date?
    private(set) var breaker = PreResolutionCircuitBreaker()
    private(set) var counters: [PreResolutionContext: Counters] = [:]

    static let failureCooldown: TimeInterval = 60
    static let memoryPressureCooldown: TimeInterval = 60
    private static let resolvedMemory = 96

    static func defaultBreakerFileURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Shaudi/Playback/preresolution-breaker.json")
    }

    init(
        backend: Backend,
        now: @escaping () -> Date = Date.init,
        breakerFileURL: URL? = nil,
        backgroundSpacing: TimeInterval = 0
    ) {
        self.backend = backend
        self.now = now
        self.breakerFileURL = breakerFileURL
        self.backgroundSpacing = max(0, backgroundSpacing)
        if let loaded = Self.loadBreaker(from: breakerFileURL) {
            self.breaker = loaded
        }
    }

    private static func loadBreaker(from url: URL?) -> PreResolutionCircuitBreaker? {
        guard let url,
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(PreResolutionCircuitBreaker.self, from: data),
              decoded.openUntil != nil || decoded.consecutiveFailures > 0 else {
            return nil
        }
        return decoded
    }

    private func persistBreaker() {
        guard let url = breakerFileURL else { return }
        if breaker.openUntil == nil && breaker.consecutiveFailures == 0 && breaker.trips == 0 {
            try? FileManager.default.removeItem(at: url)
            return
        }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(breaker)
            try data.write(to: url, options: .atomic)
            DeviceBackupExclusion.exclude(url)
        } catch {
            // Persistence is best-effort.
        }
    }

    // MARK: Submitting

    /// Replaces everything `owner` asked for before. `ids` is in priority order. A new call for the same owner cancels a
    /// pending debounce, so typing or scrolling only ever lands the last list.
    func submit(owner: String, context: PreResolutionContext, ids: [String],
                priority: PreResolutionPriority, debounce: Duration = .zero) {
        debounces.removeValue(forKey: owner)?.cancel()
        guard debounce > .zero else {
            apply(owner: owner, context: context, ids: ids, priority: priority)
            return
        }
        debounces[owner] = Task { [weak self] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled, let self else { return }
            debounces[owner] = nil
            apply(owner: owner, context: context, ids: ids, priority: priority)
        }
    }

    func release(owner: String) {
        debounces.removeValue(forKey: owner)?.cancel()
        apply(owner: owner, context: .search, ids: [], priority: .background)
    }

    private func apply(owner: String, context: PreResolutionContext, ids: [String], priority: PreResolutionPriority) {
        var seen = Set<String>()
        let wanted = ids.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }

        for id in ownerIDs[owner] ?? [] where !seen.contains(id) {
            guard var entry = entries[id] else { continue }
            entry.owners.remove(owner)
            if entry.owners.isEmpty && !entry.promoted {
                if entry.task != nil { backend.cancel(id); bump(entry.context, \.cancelled) }
                entry.task?.cancel()
                entries.removeValue(forKey: id)
            } else {
                entries[id] = entry
            }
        }
        ownerIDs[owner] = wanted.isEmpty ? nil : wanted

        let t = now()
        for id in wanted {
            bump(context, \.submitted)
            if backend.isReady(id) { bump(context, \.cacheHits); continue }
            if let failed = failedAt[id], t.timeIntervalSince(failed) < Self.failureCooldown { continue }
            if var entry = entries[id] {
                entry.owners.insert(owner)
                if priority < entry.priority { entry.priority = priority; entry.context = context }
                entries[id] = entry
            } else {
                nextRank += 1
                entries[id] = Entry(id: id, priority: priority, context: context, rank: nextRank, owners: [owner])
            }
        }
        pump()
    }

    // MARK: Playback hooks

    /// The user asked to play `id`: the foreground path joins the in-flight task itself, so keep it running and just
    /// take it out of the speculative queue. Also counts as a useful speculative resolution when one was ready or running.
    func promote(_ id: String) {
        if var entry = entries[id] {
            entry.promoted = true
            entry.priority = .explicit
            if entry.task == nil { entries.removeValue(forKey: id) } else { entries[id] = entry }
            bump(entry.context, \.useful)
        } else if let context = resolvedBy.removeValue(forKey: id) {
            bump(context, \.useful)
        }
    }

    /// Foreground playback is starting: give it the network. Running speculative work (other than `keeping`) is cancelled
    /// and goes back to the queue, to resume once playback is steady.
    func yieldToPlayback(keeping: Set<String> = []) {
        for (id, var entry) in entries where entry.task != nil && !keeping.contains(id) && !entry.promoted {
            backend.cancel(id)
            entry.task?.cancel()
            entry.task = nil
            entry.run += 1 // the cancelled task's late completion must not remove the requeued entry
            entries[id] = entry
            bump(entry.context, \.cancelled)
        }
        // No pump here: the audio-critical lease only begins a moment after this call, so a restart now would undo the yield.
        armRecheck()
    }

    func noteMemoryPressure() {
        memoryPressureUntil = now().addingTimeInterval(Self.memoryPressureCooldown)
        for (id, entry) in entries where !entry.promoted {
            if entry.task != nil { backend.cancel(id); bump(entry.context, \.cancelled) }
            entry.task?.cancel()
            entries.removeValue(forKey: id)
        }
        ownerIDs.removeAll()
    }

    /// Called when foreground or prepared-next extraction succeeds so the speculative breaker can close.
    func noteExternalSuccess() {
        let hadState = breaker.openUntil != nil || breaker.consecutiveFailures > 0 || breaker.trips > 0
        breaker.recordSuccess()
        if hadState { persistBreaker() }
        pump()
    }

    /// Called when foreground or prepared-next extraction fails (for example YouTube HTTP 429 or /sorry/index)
    /// so speculative pre-resolution immediately backs off and persists cooldown across crashes/relaunches.
    func noteExternalFailure(_ error: Error) {
        guard !(error is CancellationError) else { return }
        let t = now()
        let rateLimited = PreResolutionCircuitBreaker.isRateLimit(error)
        guard rateLimited else { return }
        breaker.recordFailure(rateLimited: true, now: t)
        persistBreaker()
        if breaker.isOpen(now: t) {
            for (id, var entry) in entries where entry.task != nil && !entry.promoted {
                backend.cancel(id)
                entry.task?.cancel()
                entry.task = nil
                entry.run += 1
                entries[id] = entry
                bump(entry.context, \.cancelled)
            }
            if let delay = recheckDelay(conditions: backend.conditions(), now: t) {
                armRecheck(after: delay)
            }
        }
    }

    /// Call when the route, thermal state, Low Power Mode, app background state or playback activity changes.
    func conditionsChanged() {
        let conditions = backend.conditions()
        if conditions.isAppBackgrounded {
            for (id, var entry) in entries where entry.task != nil && !entry.promoted
                && !conditions.allowsDispatch(priority: entry.priority, context: entry.context)
            {
                backend.cancel(id)
                entry.task?.cancel()
                entry.task = nil
                entry.run += 1
                entries[id] = entry
                bump(entry.context, \.cancelled)
            }
        }
        pump()
    }

    // MARK: Introspection (tests, benchmarks)

    var queuedIDs: [String] { entries.values.filter { $0.task == nil }.sorted(by: Self.order).map(\.id) }
    var runningIDs: Set<String> { Set(entries.values.filter { $0.task != nil }.map(\.id)) }
    var isRecheckArmed: Bool { recheck != nil }
    func ids(for owner: String) -> [String] { ownerIDs[owner] ?? [] }

    func statsSnapshot() -> [String: Counters] {
        Dictionary(uniqueKeysWithValues: counters.map { ($0.key.rawValue, $0.value) })
    }

    func resetStats() { counters = [:] }

    // MARK: Scheduling

    private static func order(_ a: Entry, _ b: Entry) -> Bool {
        (a.priority, a.rank) < (b.priority, b.rank)
    }

    private func pump() {
        recheck?.cancel()
        recheck = nil
        let pending = entries.values.filter { $0.task == nil }
        guard !pending.isEmpty else { return }

        let t = now()
        let conditions = backend.conditions()
        let eligible = pending.filter { conditions.allowsDispatch(priority: $0.priority, context: $0.context) }
        guard !eligible.isEmpty else { return }

        var limit = conditions.maxConcurrent
        if memoryPressureUntil.map({ t < $0 }) == true { limit = 0 }
        if breaker.isOpen(now: t) { limit = 0 } else if breaker.isHalfOpen(now: t) { limit = min(limit, 1) }

        var running = entries.values.filter { $0.task != nil }.count
        for entry in eligible.sorted(by: Self.order) where running < limit {
            if entry.priority == .background,
               backgroundSpacing > 0,
               let last = lastBackgroundDispatchAt,
               t.timeIntervalSince(last) < backgroundSpacing {
                continue
            }
            start(entry.id)
            if entry.priority == .background {
                lastBackgroundDispatchAt = t
            }
            running += 1
        }

        if let delay = recheckDelay(conditions: conditions, now: t) {
            armRecheck(after: delay)
        }
    }

    /// Computes when to re-check stalled entries, or `nil` when resumption is fully event-driven
    /// (offline, serious/critical thermal, memoryPressure flag) so idle wakeups stay at zero.
    private func recheckDelay(conditions: PreResolutionConditions, now t: Date) -> Duration? {
        let eligiblePending = entries.values.filter {
            $0.task == nil && conditions.allowsDispatch(priority: $0.priority, context: $0.context)
        }
        guard !eligiblePending.isEmpty else {
            return nil
        }
        // Event-driven pauses wake via NWPathMonitor / thermalStateDidChangeNotification / foreground observers.
        if conditions.route == .unavailable || conditions.memoryPressure
            || conditions.thermal == .serious || conditions.thermal == .critical
        {
            return nil
        }
        // Timed cooldowns sleep once until their exact expiry instead of polling every second.
        var deadline: Date?
        if let until = memoryPressureUntil, t < until {
            deadline = until
        }
        if breaker.isOpen(now: t), let until = breaker.openUntil {
            deadline = deadline.map { max($0, until) } ?? until
        }
        if backgroundSpacing > 0,
           let last = lastBackgroundDispatchAt,
           eligiblePending.contains(where: { $0.priority == .background }) {
            let nextBG = last.addingTimeInterval(backgroundSpacing)
            if t < nextBG {
                deadline = deadline.map { max($0, nextBG) } ?? nextBG
            }
        }
        if let deadline {
            let seconds = max(0.25, deadline.timeIntervalSince(t))
            return .milliseconds(Int((seconds * 1000).rounded(.up)))
        }
        // If already running up to concurrency limit, `finish(...)` calls `pump()` when a slot frees.
        let running = entries.values.filter { $0.task != nil }.count
        if running > 0 { return nil }
        // Only audio-critical leases / foregroundBusy lack a direct completion notification in every path.
        if conditions.audioCritical || conditions.foregroundBusy {
            return .seconds(1)
        }
        return nil
    }

    private func armRecheck(after delay: Duration = .seconds(1)) {
        recheck?.cancel()
        recheck = nil
        guard entries.values.contains(where: { $0.task == nil }) else { return }
        recheck = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.pump()
        }
    }

    private func start(_ id: String) {
        guard var entry = entries[id] else { return }
        entry.run += 1
        let run = entry.run
        bump(entry.context, \.started)
        entry.task = Task(priority: .utility) { [weak self, backend] in
            do {
                try await backend.resolve(id)
                self?.finish(id, run: run, error: nil)
            } catch {
                self?.finish(id, run: run, error: error)
            }
        }
        entries[id] = entry
    }

    private func finish(_ id: String, run: Int, error: Error?) {
        guard let entry = entries[id], entry.run == run else { return }
        entries.removeValue(forKey: id)
        let t = now()
        if error == nil {
            let hadBreakerState = breaker.openUntil != nil || breaker.consecutiveFailures > 0 || breaker.trips > 0
            breaker.recordSuccess()
            if hadBreakerState { persistBreaker() }
            failedAt.removeValue(forKey: id)
            bump(entry.context, \.completed)
            if !entry.promoted {
                resolvedBy[id] = entry.context
                if resolvedBy.count > Self.resolvedMemory { resolvedBy.removeValue(forKey: resolvedBy.keys.first!) }
            }
        } else if error is CancellationError {
            bump(entry.context, \.cancelled)
        } else if let error {
            breaker.recordFailure(rateLimited: PreResolutionCircuitBreaker.isRateLimit(error), now: t)
            persistBreaker()
            failedAt[id] = t
            bump(entry.context, \.failed)
        }
        pump()
    }

    private func bump(_ context: PreResolutionContext, _ keyPath: WritableKeyPath<Counters, Int>) {
        counters[context, default: Counters()][keyPath: keyPath] += 1
    }
}
