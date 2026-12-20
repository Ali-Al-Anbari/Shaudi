import Foundation

nonisolated enum DeviceBackupExclusion {
    static func exclude(_ url: URL) {
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? target.setResourceValues(values)
    }

    /// Excludes unpacked models and regenerable caches in Application Support from iCloud device backups
    /// while preserving user data (custom artwork, Radio stations, taste, feedback, manual lyrics offsets).
    static func excludeExistingRegenerableFiles(
        baseURL: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    ) {
        guard let baseURL else { return }
        let shaudi = baseURL.appendingPathComponent("Shaudi", isDirectory: true)
        let regenerablePaths: [URL] = [
            shaudi.appendingPathComponent("Recommendations/active", isDirectory: true),
            shaudi.appendingPathComponent("Recommendations/staging", isDirectory: true),
            shaudi.appendingPathComponent("Recommendations/graph", isDirectory: true),
            shaudi.appendingPathComponent("Recommendations/channel-cache.json"),
            shaudi.appendingPathComponent("Recommendations/acoustic-cache.json"),
            shaudi.appendingPathComponent("Recommendations/web-circuit.json"),
            shaudi.appendingPathComponent("Artwork/official-artwork-cache.json"),
            shaudi.appendingPathComponent("Lyrics/documents", isDirectory: true),
            shaudi.appendingPathComponent("Lyrics/timing", isDirectory: true),
            shaudi.appendingPathComponent("Backups/Safety", isDirectory: true),
            shaudi.appendingPathComponent("Playback/preresolution-breaker.json"),
            shaudi.appendingPathComponent("youtube-resolution-cache.json"),
            shaudi.appendingPathComponent("musicbrainz-recording-cache.json"),
            shaudi.appendingPathComponent("resolved-stream-cache.json")
        ]
        let fm = FileManager.default
        for url in regenerablePaths where fm.fileExists(atPath: url.path) {
            exclude(url)
        }
    }
}

// Recommendation lookups are speculative: they must never compete with the track the user
// is hearing. They get their own small connection pool, never use Low Data Mode, and run
// at utility priority.
nonisolated enum RecommendationNetwork {
    static let speculativeSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 2
        configuration.allowsConstrainedNetworkAccess = false
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 20
        return URLSession(configuration: configuration)
    }()
}

// Shared live network state fed by PlaybackManager's single NWPathMonitor so background
// subsystems (artwork, acoustic enrichment, genre backfill) respect cellular and Low Data Mode
// without spawning extra monitors or tripping provider circuit breakers on doomed requests.
nonisolated struct RecommendationNetworkSnapshot: Equatable, Sendable {
    var route: PlaybackNetworkRoute = .wifi
    var isExpensive = false
    var isConstrained = false

    var isUnavailable: Bool { route == .unavailable }
    var isCellularOrExpensive: Bool { route == .cellular || isExpensive }
    var allowsOptionalNetwork: Bool { !isUnavailable && !isConstrained }
    var allowsGenerousPrefetch: Bool { !isUnavailable && !isConstrained && !isCellularOrExpensive }
}

extension Notification.Name {
    nonisolated static let shaudiNetworkConditionsDidChange = Notification.Name("shaudi.networkConditionsDidChange")
}

nonisolated enum RecommendationNetworkConditions {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var snapshot = RecommendationNetworkSnapshot()

    static var current: RecommendationNetworkSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return snapshot
    }

    static func update(route: PlaybackNetworkRoute, isExpensive: Bool, isConstrained: Bool) {
        let updated = RecommendationNetworkSnapshot(
            route: route,
            isExpensive: isExpensive,
            isConstrained: isConstrained
        )
        lock.lock()
        let changed = snapshot != updated
        snapshot = updated
        lock.unlock()
        if changed {
            NotificationCenter.default.post(name: .shaudiNetworkConditionsDidChange, object: nil)
        }
    }

    static func reset() {
        update(route: .wifi, isExpensive: false, isConstrained: false)
    }
}

// One place decides how much optional work a device may do right now. Radio uses it to trim
// optional channels; the later embedding and acoustic stages must pass the same gate and
// additionally stay off cellular and off live playback.
nonisolated struct RecommendationResourcePolicy: Equatable, Sendable {
    var isLowPowerMode: Bool
    var thermalState: ProcessInfo.ThermalState

    static var current: RecommendationResourcePolicy {
        RecommendationResourcePolicy(
            isLowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            thermalState: ProcessInfo.processInfo.thermalState
        )
    }

    var isConstrained: Bool {
        isLowPowerMode || thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    }

    // Core channels always run: they are a few small requests. Optional ones (related-artist
    // fan-out, metadata enrichment) wait until the device is comfortable.
    var allowsOptionalChannels: Bool { !isConstrained }
    var allowsMicroRefresh: Bool { thermalState.rawValue < ProcessInfo.ThermalState.critical.rawValue }

    // For future on-device models: heavy work needs a comfortable device and an unmetered
    // connection if it fetches anything.
    func allowsHeavyAnalysis(onUnmeteredNetwork: Bool, isPlaying: Bool) -> Bool {
        !isConstrained && onUnmeteredNetwork && !isPlaying
    }
}

// Cross-session memory of what Radio already served, so the same ten songs do not return
// every morning. Song fatigue fades over about ten days, artist fatigue over a day.
actor RecommendationCooldownStore {
    static let shared = RecommendationCooldownStore()

    private struct Snapshot: Codable {
        var songs: [String: Date] = [:]
        var artists: [String: Date] = [:]
    }

    private let fileURL: URL
    private let songTimeConstant: TimeInterval
    private let artistTimeConstant: TimeInterval
    private let persistDebounce: Duration
    private let entryLimit = 2_000
    private var snapshot: Snapshot?
    private var dirty = false
    private var persistTask: Task<Void, Never>?

    init(
        fileURL: URL? = nil,
        songTimeConstant: TimeInterval = 10 * 86_400,
        artistTimeConstant: TimeInterval = 86_400,
        persistDebounce: Duration? = nil
    ) {
        if let fileURL {
            self.fileURL = fileURL
            self.persistDebounce = persistDebounce ?? .zero
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.fileURL = base.appendingPathComponent("Shaudi/Recommendations/cooldown.json")
            self.persistDebounce = persistDebounce ?? .milliseconds(800)
        }
        self.songTimeConstant = songTimeConstant
        self.artistTimeConstant = artistTimeConstant
    }

    // 0 means no recent exposure; values approach 1 right after a song or artist was played.
    func fatigue(artistKey: String, songKey: String, now: Date = .now) -> (song: Double, artist: Double) {
        load()
        func decay(_ date: Date?, _ constant: TimeInterval) -> Double {
            guard let date else { return 0 }
            return exp(-max(0, now.timeIntervalSince(date)) / constant)
        }
        return (decay(snapshot?.songs[songKey], songTimeConstant), decay(snapshot?.artists[artistKey], artistTimeConstant))
    }

    /// Fatigue for many candidates in one actor call, in the order given.
    func fatigues(_ keys: [(artist: String, song: String)], now: Date = .now) -> [(song: Double, artist: Double)] {
        keys.map { fatigue(artistKey: $0.artist, songKey: $0.song, now: now) }
    }

    func record(artistKey: String, songKey: String, now: Date = .now) {
        load()
        snapshot?.songs[songKey] = now
        snapshot?.artists[artistKey] = now
        prune(now: now)
        schedulePersist()
    }

    func flush() {
        persistTask?.cancel()
        persistTask = nil
        guard dirty else { return }
        dirty = false
        persist()
    }

    private func schedulePersist() {
        dirty = true
        guard persistDebounce > .zero else {
            dirty = false
            persist()
            return
        }
        guard persistTask == nil else { return }
        let delay = persistDebounce
        persistTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.flush()
        }
    }

    private func prune(now: Date) {
        guard var current = snapshot else { return }
        let horizon = now.addingTimeInterval(-30 * 86_400)
        current.songs = current.songs.filter { $0.value > horizon }
        current.artists = current.artists.filter { $0.value > horizon }
        if current.songs.count > entryLimit {
            let keep = current.songs.sorted { $0.value > $1.value }.prefix(entryLimit)
            current.songs = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        snapshot = current
    }

    private func load() {
        guard snapshot == nil else { return }
        snapshot = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode(Snapshot.self, from: $0) } ?? Snapshot()
    }

    private func persist() {
        guard let snapshot else { return }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(snapshot).write(to: fileURL, options: .atomic)
        } catch {
#if DEBUG
            print("[Recommendations] cooldown write failed reason=\(error.localizedDescription)")
#endif
        }
    }
}

// Channel results for a seed are small and stable for hours. Keeping them lets a repeated
// seed, a micro-refresh after skips, and a flaky connection all answer without the network.
actor RecommendationChannelCache {
    static let shared = RecommendationChannelCache()

    private struct Entry: Codable {
        var storedAt: Date
        var payload: Data
    }

    private let fileURL: URL
    private let timeToLive: TimeInterval
    private let persistDebounce: Duration
    private let entryLimit = 120
    private var entries: [String: Entry]?
    private var dirty = false
    private var persistTask: Task<Void, Never>?

    init(
        fileURL: URL? = nil,
        timeToLive: TimeInterval = 6 * 3_600,
        persistDebounce: Duration? = nil
    ) {
        if let fileURL {
            self.fileURL = fileURL
            self.persistDebounce = persistDebounce ?? .zero
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.fileURL = base.appendingPathComponent("Shaudi/Recommendations/channel-cache.json")
            self.persistDebounce = persistDebounce ?? .milliseconds(800)
        }
        self.timeToLive = timeToLive
    }

    func value(for key: String, now: Date = .now, allowStale: Bool = false) -> Data? {
        load()
        guard let entry = entries?[key] else { return nil }
        return allowStale || now.timeIntervalSince(entry.storedAt) < timeToLive ? entry.payload : nil
    }

    func store(_ payload: Data, for key: String, now: Date = .now) {
        load()
        entries?[key] = Entry(storedAt: now, payload: payload)
        if let count = entries?.count, count > entryLimit,
           let oldest = entries?.min(by: { $0.value.storedAt < $1.value.storedAt })?.key {
            entries?.removeValue(forKey: oldest)
        }
        schedulePersist()
    }

    func flush() {
        persistTask?.cancel()
        persistTask = nil
        guard dirty, let entries else { return }
        dirty = false
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(entries).write(to: fileURL, options: .atomic)
            DeviceBackupExclusion.exclude(fileURL)
        } catch {
#if DEBUG
            print("[Recommendations] channel cache write failed reason=\(error.localizedDescription)")
#endif
        }
    }

    private func schedulePersist() {
        dirty = true
        guard persistDebounce > .zero else {
            flush()
            return
        }
        guard persistTask == nil else { return }
        let delay = persistDebounce
        persistTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.flush()
        }
    }

    private func load() {
        guard entries == nil else { return }
        entries = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
    }
}
