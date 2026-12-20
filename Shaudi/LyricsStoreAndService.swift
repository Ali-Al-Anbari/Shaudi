//
//  LyricsStoreAndService.swift
//  Shaudi
//
//  Persistent LRU disk cache + permanent per-video manual offsets, deduplicated LyricsResolver actor,
//  and @MainActor LyricsController forming the clean UI integration contract for Claude.
//

import Combine
import CryptoKit
import Foundation
import YouTubeKit

// MARK: - Metrics & Cache Storage

nonisolated struct LyricsBackendMetrics: Equatable, Sendable {
    var memoryCacheHits = 0
    var diskCacheHits = 0
    var negativeCacheHits = 0
    var deduplicatedRequests = 0
    var cancelledRequests = 0
    var playbackCriticalYields = 0
    var providerHits: [LyricsProviderID: Int] = [:]
    var providerMisses = 0
    var instrumentalHits = 0
    var sponsorBlockLookups = 0
    var sponsorBlockHits = 0
    var sponsorBlockCacheHits = 0
}

nonisolated struct LyricsCacheEntry: Codable, Sendable {
    enum Kind: String, Codable, Sendable {
        case document
        case instrumental
        case notFound
    }

    let kind: Kind
    let document: LyricsDocument?
    let cachedAt: Date
    var lastAccessedAt: Date
}

nonisolated struct LyricsTimingCacheEntry: Codable, Sendable {
    let segments: [LyricsTimingSegment]
    let cachedAt: Date
}

/// Persistent LRU disk cache for lyrics documents + SponsorBlock timing + permanent per-video manual offsets.
nonisolated final class LyricsDiskCache {
    static let defaultMaxBytes = 25 * 1024 * 1024 // 25 MB (~2,500–4,000 tracks)
    static let positiveTTL: TimeInterval = 90 * 86_400
    static let negativeTTL: TimeInterval = 7 * 86_400
    static let timingTTL: TimeInterval = 30 * 86_400

    private let rootURL: URL
    private let documentsDir: URL
    private let timingDir: URL
    private let offsetsFileURL: URL
    private let maxBytes: Int
    private let fileManager: FileManager

    private var offsetsLoaded = false
    private var manualOffsets: [String: TimeInterval] = [:]
    private var approximateCachedBytes: Int?
    private var writesSinceBudgetScan = 0
    private static let budgetScanWriteInterval = 25

    init(rootURL: URL? = nil, maxBytes: Int = LyricsDiskCache.defaultMaxBytes, fileManager: FileManager = .default) {
        let base = rootURL ?? (
            fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
                .appendingPathComponent("Shaudi/Lyrics", isDirectory: true)
                ?? fileManager.temporaryDirectory.appendingPathComponent("ShaudiLyrics", isDirectory: true)
        )
        self.rootURL = base
        self.documentsDir = base.appendingPathComponent("documents", isDirectory: true)
        self.timingDir = base.appendingPathComponent("timing", isDirectory: true)
        self.offsetsFileURL = base.appendingPathComponent("manual_offsets.json")
        self.maxBytes = max(64 * 1024, maxBytes)
        self.fileManager = fileManager
    }

    func loadDocument(forKey key: String, now: Date) -> LyricsCacheEntry? {
        let url = documentFileURL(forKey: key)
        guard let data = try? Data(contentsOf: url),
              var entry = try? JSONDecoder().decode(LyricsCacheEntry.self, from: data)
        else { return nil }

        let ttl = entry.kind == .notFound ? Self.negativeTTL : Self.positiveTTL
        guard now.timeIntervalSince(entry.cachedAt) < ttl else {
            try? fileManager.removeItem(at: url)
            return nil
        }

        // Touch access date in file attributes so LRU eviction stays accurate without rewriting full JSON every hit.
        entry.lastAccessedAt = now
        try? fileManager.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
        return entry
    }

    func storeDocument(_ entry: LyricsCacheEntry, forKey key: String) {
        try? fileManager.createDirectory(at: documentsDir, withIntermediateDirectories: true)
        DeviceBackupExclusion.exclude(documentsDir)
        let url = documentFileURL(forKey: key)
        if let data = try? JSONEncoder().encode(entry) {
            try? data.write(to: url, options: .atomic)
            noteWrittenBytes(data.count)
        }
    }

    func removeDocument(forKey key: String) {
        let url = documentFileURL(forKey: key)
        let removedSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        try? fileManager.removeItem(at: url)
        if let current = approximateCachedBytes, removedSize > 0 {
            approximateCachedBytes = max(0, current - removedSize)
        }
    }

    func loadTiming(forVideoID videoID: String, now: Date) -> [LyricsTimingSegment]? {
        let url = timingFileURL(forVideoID: videoID)
        guard let data = try? Data(contentsOf: url),
              let entry = try? JSONDecoder().decode(LyricsTimingCacheEntry.self, from: data)
        else { return nil }
        guard now.timeIntervalSince(entry.cachedAt) < Self.timingTTL else {
            try? fileManager.removeItem(at: url)
            return nil
        }
        try? fileManager.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
        return entry.segments
    }

    func storeTiming(_ segments: [LyricsTimingSegment], forVideoID videoID: String, now: Date) {
        try? fileManager.createDirectory(at: timingDir, withIntermediateDirectories: true)
        DeviceBackupExclusion.exclude(timingDir)
        let url = timingFileURL(forVideoID: videoID)
        if let data = try? JSONEncoder().encode(LyricsTimingCacheEntry(segments: segments, cachedAt: now)) {
            try? data.write(to: url, options: .atomic)
            noteWrittenBytes(data.count)
        }
    }

    // MARK: Permanent Per-Video Manual Offsets (Never Evicted by LRU)

    func manualOffset(forVideoID videoID: String) -> TimeInterval {
        loadOffsetsIfNeeded()
        return manualOffsets[videoID] ?? 0
    }

    func setManualOffset(_ seconds: TimeInterval, forVideoID videoID: String) {
        loadOffsetsIfNeeded()
        let clamped = min(180, max(-180, seconds.isFinite ? seconds : 0))
        if abs(clamped) < 0.005 {
            manualOffsets.removeValue(forKey: videoID)
        } else {
            manualOffsets[videoID] = (clamped * 1000).rounded() / 1000
        }
        persistOffsets()
    }

    func allManualOffsets() -> [String: TimeInterval] {
        loadOffsetsIfNeeded()
        return manualOffsets
    }

    func restoreManualOffsets(_ incoming: [String: TimeInterval], merge: Bool) {
        loadOffsetsIfNeeded()
        if merge {
            for (videoID, seconds) in incoming where manualOffsets[videoID] == nil {
                let clamped = min(180, max(-180, seconds.isFinite ? seconds : 0))
                if abs(clamped) >= 0.005 {
                    manualOffsets[videoID] = (clamped * 1000).rounded() / 1000
                }
            }
        } else {
            var cleaned: [String: TimeInterval] = [:]
            for (videoID, seconds) in incoming {
                let clamped = min(180, max(-180, seconds.isFinite ? seconds : 0))
                if abs(clamped) >= 0.005 {
                    cleaned[videoID] = (clamped * 1000).rounded() / 1000
                }
            }
            manualOffsets = cleaned
        }
        persistOffsets()
    }

    func totalDiskBytes() -> Int {
        var total = 0
        for dir in [documentsDir, timingDir] {
            guard let urls = try? fileManager.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey]
            ) else { continue }
            for url in urls {
                total += (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            }
        }
        if let size = try? offsetsFileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
            total += size
        }
        return total
    }

    func clearAll(preserveManualOffsets: Bool = true) {
        try? fileManager.removeItem(at: documentsDir)
        try? fileManager.removeItem(at: timingDir)
        approximateCachedBytes = 0
        writesSinceBudgetScan = 0
        if !preserveManualOffsets {
            manualOffsets.removeAll()
            offsetsLoaded = true
            try? fileManager.removeItem(at: offsetsFileURL)
        }
    }

    private func loadOffsetsIfNeeded() {
        guard !offsetsLoaded else { return }
        offsetsLoaded = true
        guard let data = try? Data(contentsOf: offsetsFileURL),
              let decoded = try? JSONDecoder().decode([String: TimeInterval].self, from: data)
        else { return }
        manualOffsets = decoded
    }

    private func persistOffsets() {
        try? fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(manualOffsets) {
            try? data.write(to: offsetsFileURL, options: .atomic)
        }
    }

    private func noteWrittenBytes(_ byteCount: Int) {
        writesSinceBudgetScan += 1
        if let current = approximateCachedBytes {
            approximateCachedBytes = current + byteCount
        }
        let shouldScan = approximateCachedBytes == nil
            || (approximateCachedBytes ?? 0) > maxBytes
            || writesSinceBudgetScan >= Self.budgetScanWriteInterval
        if shouldScan {
            enforceByteBudget()
        }
    }

    /// Enforces the combined byte budget across regenerable lyrics documents and SponsorBlock timing caches,
    /// never touching permanent per-video manual offsets.
    private func enforceByteBudget() {
        writesSinceBudgetScan = 0
        struct FileInfo {
            let url: URL
            let size: Int
            let modified: Date
        }
        var infos: [FileInfo] = []
        var total = 0
        for dir in [documentsDir, timingDir] {
            guard let urls = try? fileManager.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
            ) else { continue }
            for url in urls {
                let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let size = vals?.fileSize ?? 0
                let mod = vals?.contentModificationDate ?? .distantPast
                total += size
                infos.append(FileInfo(url: url, size: size, modified: mod))
            }
        }
        if total > maxBytes {
            let target = Int(Double(maxBytes) * 0.8)
            for item in infos.sorted(by: { $0.modified < $1.modified }) {
                guard total > target else { break }
                try? fileManager.removeItem(at: item.url)
                total -= item.size
            }
        }
        approximateCachedBytes = total
    }

    private func documentFileURL(forKey key: String) -> URL {
        documentsDir.appendingPathComponent("\(Self.sha256Hex(key)).json")
    }

    private func timingFileURL(forVideoID videoID: String) -> URL {
        timingDir.appendingPathComponent("\(Self.sha256Hex(videoID)).json")
    }

    private static func sha256Hex(_ input: String) -> String {
        SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - LyricsResolver Actor (Deduplication, Bounded Concurrency, Playback Protection)

actor LyricsResolver {
    static let shared = LyricsResolver()

    private struct InFlightEntry {
        let task: Task<LyricsResolutionState, Never>
        var waiters: Set<UUID>
    }

    private let providers: [any LyricsProvider]
    private let timingProvider: any LyricsTimingProvider
    private let diskCache: LyricsDiskCache
    private let maxConcurrent: Int
    private let isAudioCritical: @Sendable () -> Bool
    private let allowsOptionalNetwork: @Sendable () -> Bool
    private let allowsYouTubeFallback: @Sendable () -> Bool
    private let cachedArtworkMatchLookup: @Sendable (ArtworkLookupRequest) async -> OfficialArtworkMatch?
    private let captionTracksLookup: @Sendable (String) async -> [YouTubeCaptionTrack]
    private let now: @Sendable () -> Date

    private var memoryCache: [String: LyricsCacheEntry] = [:]
    private var memoryOrder: [String] = []
    private let maxMemoryEntries = 32
    private var inFlight: [String: InFlightEntry] = [:]
    private var activeSlots = 0
    private var slotWaiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    private(set) var metrics = LyricsBackendMetrics()

    init(
        providers: [any LyricsProvider] = [
            LRCLIBLyricsProvider(),
            YouTubeCaptionLyricsProvider()
        ],
        timingProvider: any LyricsTimingProvider = SponsorBlockTimingProvider(),
        cacheRootURL: URL? = nil,
        maxCacheBytes: Int = LyricsDiskCache.defaultMaxBytes,
        maxConcurrent: Int = 2,
        isAudioCritical: @escaping @Sendable () -> Bool = { RecommendationPlaybackActivity.isAudioCritical },
        allowsOptionalNetwork: @escaping @Sendable () -> Bool = { RecommendationNetworkConditions.current.allowsOptionalNetwork },
        allowsYouTubeFallback: @escaping @Sendable () -> Bool = { !LyricsResolver.isPersistedYouTubeBreakerOpen() },
        cachedArtworkMatchLookup: @escaping @Sendable (ArtworkLookupRequest) async -> OfficialArtworkMatch? = { req in
            await OfficialArtworkResolver.shared.cachedEntry(for: req.canonicalKey)?.match
        },
        captionTracksLookup: @escaping @Sendable (String) async -> [YouTubeCaptionTrack] = { videoID in
            await LyricsCaptionTrackStore.shared.tracks(forVideoID: videoID)
        },
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.providers = providers
        self.timingProvider = timingProvider
        self.diskCache = LyricsDiskCache(rootURL: cacheRootURL, maxBytes: maxCacheBytes)
        self.maxConcurrent = max(1, maxConcurrent)
        self.isAudioCritical = isAudioCritical
        self.allowsOptionalNetwork = allowsOptionalNetwork
        self.allowsYouTubeFallback = allowsYouTubeFallback
        self.cachedArtworkMatchLookup = cachedArtworkMatchLookup
        self.captionTracksLookup = captionTracksLookup
        self.now = now
    }

    static nonisolated func isPersistedYouTubeBreakerOpen(now: Date = .now) -> Bool {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let url = base.appendingPathComponent("Shaudi/Playback/preresolution-breaker.json")
        guard let data = try? Data(contentsOf: url),
              let breaker = try? JSONDecoder().decode(PreResolutionCircuitBreaker.self, from: data)
        else { return false }
        return breaker.isOpen(now: now)
    }

    func resolve(
        _ request: LyricsLookupRequest,
        priority: LyricsPriority = .userInitiated,
        forceRefresh: Bool = false
    ) async -> LyricsResolutionState {
        guard request.canAttemptLookup else {
            return .unavailable(videoID: request.videoID, reason: .insufficientMetadata)
        }

        let cacheKey = Self.cacheKey(for: request)
        let currentDate = now()

        if !forceRefresh {
            if let memHit = memoryCache[cacheKey], isCacheEntryValid(memHit, now: currentDate) {
                if memHit.kind == .notFound {
                    metrics.negativeCacheHits += 1
                    return .unavailable(videoID: request.videoID, reason: .notFound)
                }
                metrics.memoryCacheHits += 1
                return await stateFromCachedEntry(memHit, request: request, fromCache: true)
            }
            if let diskHit = diskCache.loadDocument(forKey: cacheKey, now: currentDate) {
                storeInMemory(diskHit, forKey: cacheKey)
                if diskHit.kind == .notFound {
                    metrics.negativeCacheHits += 1
                    return .unavailable(videoID: request.videoID, reason: .notFound)
                }
                metrics.diskCacheHits += 1
                return await stateFromCachedEntry(diskHit, request: request, fromCache: true)
            }
        } else {
            memoryCache.removeValue(forKey: cacheKey)
            diskCache.removeDocument(forKey: cacheKey)
        }

        // Global in-flight deduplication with waiter-counted cancellation.
        let waiterID = UUID()
        let task: Task<LyricsResolutionState, Never>
        if var existing = inFlight[cacheKey] {
            metrics.deduplicatedRequests += 1
            existing.waiters.insert(waiterID)
            inFlight[cacheKey] = existing
            task = existing.task
        } else {
            let created = Task<LyricsResolutionState, Never>(priority: priority == .userInitiated ? .userInitiated : .utility) {
                await self.performResolution(request: request, cacheKey: cacheKey, priority: priority)
            }
            inFlight[cacheKey] = InFlightEntry(task: created, waiters: [waiterID])
            task = created
        }

        let state = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { await self.releaseWaiter(forKey: cacheKey, waiterID: waiterID, cancelled: true) }
        }
        releaseWaiter(forKey: cacheKey, waiterID: waiterID, cancelled: false)
        return state
    }

    func manualOffset(forVideoID videoID: String) -> TimeInterval {
        diskCache.manualOffset(forVideoID: videoID)
    }

    func setManualOffset(_ seconds: TimeInterval, forVideoID videoID: String) -> TimeInterval {
        diskCache.setManualOffset(seconds, forVideoID: videoID)
        return diskCache.manualOffset(forVideoID: videoID)
    }

    func allManualOffsets() -> [String: TimeInterval] {
        diskCache.allManualOffsets()
    }

    func restoreManualOffsets(_ incoming: [String: TimeInterval], merge: Bool) {
        diskCache.restoreManualOffsets(incoming, merge: merge)
    }

    func diskCacheBytes() -> Int {
        diskCache.totalDiskBytes()
    }

    func clearCache(preserveManualOffsets: Bool = true) {
        memoryCache.removeAll()
        memoryOrder.removeAll()
        diskCache.clearAll(preserveManualOffsets: preserveManualOffsets)
        metrics = LyricsBackendMetrics()
    }

    // MARK: - Private Resolution Pipeline

    private func performResolution(
        request: LyricsLookupRequest,
        cacheKey: String,
        priority: LyricsPriority
    ) async -> LyricsResolutionState {
        // 1. Respect playback-critical protection: never steal startup/buffering bandwidth.
        if isAudioCritical() {
            metrics.playbackCriticalYields += 1
            let maxWait: TimeInterval = priority == .userInitiated ? 1.5 : 3.0
            let cleared = await waitForPlaybackCalm(maxWait: maxWait)
            if !cleared && priority != .userInitiated {
                return .unavailable(videoID: request.videoID, reason: .cancelled)
            }
        }
        if Task.isCancelled {
            return .unavailable(videoID: request.videoID, reason: .cancelled)
        }

        // Background prefetches obey optional network and Low Power Mode / thermal policies strictly.
        if priority == .background {
            if !allowsOptionalNetwork() || !RecommendationResourcePolicy.current.allowsOptionalChannels {
                return .unavailable(videoID: request.videoID, reason: .offline)
            }
        }

        guard await acquireSlot() else {
            return .unavailable(videoID: request.videoID, reason: .cancelled)
        }
        defer { releaseSlot() }
        if Task.isCancelled {
            return .unavailable(videoID: request.videoID, reason: .cancelled)
        }

        // 2. Assemble recording identity reusing Shaudi's existing metadata & artwork cache (0 extra artwork calls).
        let cleaned = ArtworkIdentityMatcher.cleanedIdentity(
            artist: request.artist ?? request.displayArtist,
            title: request.title
        )
        let artworkRequest = ArtworkLookupRequest(
            artist: request.artist ?? request.displayArtist,
            title: request.title,
            isrc: request.isrc,
            videoID: request.videoID
        )
        let canonicalArtwork = await cachedArtworkMatchLookup(artworkRequest)
        let cachedCaptions = await captionTracksLookup(request.videoID)

        let context = LyricsProviderContext(
            request: request,
            cleaned: cleaned,
            canonicalArtworkMatch: canonicalArtwork,
            cachedCaptionTracks: cachedCaptions,
            allowsYouTubeNetworkFallback: allowsYouTubeFallback() && !isAudioCritical(),
            allowsOptionalNetwork: allowsOptionalNetwork(),
            priority: priority
        )

        var sawOffline = false
        var sawRateLimit: TimeInterval? = nil
        var sawTransientFailure = false

        for provider in providers {
            if Task.isCancelled {
                return .unavailable(videoID: request.videoID, reason: .cancelled)
            }
            if priority == .background && isAudioCritical() {
                metrics.playbackCriticalYields += 1
                return .unavailable(videoID: request.videoID, reason: .cancelled)
            }

            do {
                let result = try await provider.fetchLyrics(for: context)
                switch result {
                case .instrumental(let doc):
                    metrics.providerHits[provider.id, default: 0] += 1
                    metrics.instrumentalHits += 1
                    let entry = LyricsCacheEntry(kind: .instrumental, document: doc, cachedAt: now(), lastAccessedAt: now())
                    storeInMemory(entry, forKey: cacheKey)
                    diskCache.storeDocument(entry, forKey: cacheKey)
                    return .instrumental(doc)

                case .matched(let doc):
                    metrics.providerHits[provider.id, default: 0] += 1
                    let entry = LyricsCacheEntry(kind: .document, document: doc, cachedAt: now(), lastAccessedAt: now())
                    storeInMemory(entry, forKey: cacheKey)
                    diskCache.storeDocument(entry, forKey: cacheKey)
                    let timing = await resolveTiming(for: doc, request: request, priority: priority)
                    return .loaded(LyricsResolvedPayload(document: doc, timing: timing, fromCache: false))

                case .notFound:
                    continue
                }
            } catch is CancellationError {
                return .unavailable(videoID: request.videoID, reason: .cancelled)
            } catch LyricsProviderError.networkUnavailable {
                sawOffline = true
            } catch LyricsProviderError.rateLimited(let retryAfter) {
                sawRateLimit = retryAfter
            } catch {
                sawTransientFailure = true
            }
        }

        metrics.providerMisses += 1

        if sawOffline {
            return .unavailable(videoID: request.videoID, reason: .offline)
        }
        if let retryAfter = sawRateLimit {
            return .unavailable(videoID: request.videoID, reason: .rateLimited(retryAfter: retryAfter))
        }
        // Negative-cache definitive misses only (never cache offline/429/transient errors).
        if !sawTransientFailure {
            let miss = LyricsCacheEntry(kind: .notFound, document: nil, cachedAt: now(), lastAccessedAt: now())
            storeInMemory(miss, forKey: cacheKey)
            diskCache.storeDocument(miss, forKey: cacheKey)
        }
        return .unavailable(videoID: request.videoID, reason: .notFound)
    }

    private func stateFromCachedEntry(
        _ entry: LyricsCacheEntry,
        request: LyricsLookupRequest,
        fromCache: Bool
    ) async -> LyricsResolutionState {
        guard let doc = entry.document else {
            return .unavailable(videoID: request.videoID, reason: .notFound)
        }
        // Rebind cached studio document's videoID if served across two uploads of the same studio track.
        let boundDoc: LyricsDocument
        if doc.videoID == request.videoID {
            boundDoc = doc
        } else {
            boundDoc = LyricsDocument(
                videoID: request.videoID,
                canonicalKey: doc.canonicalKey,
                provider: doc.provider,
                syncKind: doc.syncKind,
                lines: doc.lines,
                matchedArtist: doc.matchedArtist,
                matchedTitle: doc.matchedTitle,
                matchedAlbum: doc.matchedAlbum,
                lyricsDuration: doc.lyricsDuration,
                languageCode: doc.languageCode,
                isRTL: doc.isRTL,
                isNativeVideoTimeline: doc.isNativeVideoTimeline,
                isStudioFallbackForAlternateVersion: doc.isStudioFallbackForAlternateVersion,
                lrcOffsetSeconds: doc.lrcOffsetSeconds,
                fetchedAt: doc.fetchedAt,
                attributionText: doc.attributionText
            )
        }
        if entry.kind == .instrumental || boundDoc.isInstrumental {
            return .instrumental(boundDoc)
        }
        let timing = await resolveTiming(for: boundDoc, request: request, priority: .normal)
        return .loaded(LyricsResolvedPayload(document: boundDoc, timing: timing, fromCache: fromCache))
    }

    // MARK: - SponsorBlock Timing Reconciliation

    private func resolveTiming(
        for document: LyricsDocument,
        request: LyricsLookupRequest,
        priority: LyricsPriority
    ) async -> LyricsTimingAdjustment {
        let manual = diskCache.manualOffset(forVideoID: request.videoID)

        if document.isNativeVideoTimeline {
            return LyricsTimingAdjustment(
                source: .nativeVideoTimeline,
                skippedSegments: [],
                staticOffsetSeconds: 0,
                manualOffsetSeconds: manual,
                autoSyncConfidence: .exact
            )
        }

        let baseSource: LyricsTimingSource = abs(document.lrcOffsetSeconds) >= 0.005 ? .lrcOffsetTag : .none
        guard document.syncKind.isSynced else {
            return LyricsTimingAdjustment(
                source: baseSource,
                skippedSegments: [],
                staticOffsetSeconds: document.lrcOffsetSeconds,
                manualOffsetSeconds: manual,
                autoSyncConfidence: .exact
            )
        }

        let videoDuration = request.duration
        let lyricsDuration = document.lyricsDuration
        let durationDelta: TimeInterval? = {
            guard let vd = videoDuration, let ld = lyricsDuration, vd > 10, ld > 10 else { return nil }
            return vd - ld
        }()

        let needsSponsorBlock: Bool = {
            if let delta = durationDelta, abs(delta) > 3.0 { return true }
            return LRCLIBLyricsProvider.looksLikeMusicVideo(rawTitle: request.title, rawChannel: request.artist)
        }()

        guard needsSponsorBlock else {
            return LyricsTimingAdjustment(
                source: baseSource,
                skippedSegments: [],
                staticOffsetSeconds: document.lrcOffsetSeconds,
                manualOffsetSeconds: manual,
                autoSyncConfidence: .exact
            )
        }

        // Load cached SponsorBlock segments or fetch lazily.
        let segments: [LyricsTimingSegment]
        if let cached = diskCache.loadTiming(forVideoID: request.videoID, now: now()) {
            metrics.sponsorBlockCacheHits += 1
            segments = cached
        } else if priority != .background || allowsOptionalNetwork() {
            metrics.sponsorBlockLookups += 1
            do {
                let fetched = try await timingProvider.fetchOffTopicSegments(
                    videoID: request.videoID,
                    videoDuration: videoDuration
                )
                diskCache.storeTiming(fetched, forVideoID: request.videoID, now: now())
                segments = fetched
            } catch {
                segments = []
            }
        } else {
            segments = []
        }

        guard !segments.isEmpty else {
            let confidence: LyricsAutoSyncConfidence = (durationDelta.map { abs($0) > 6.0 } ?? false) ? .uncertain : .exact
            return LyricsTimingAdjustment(
                source: baseSource,
                skippedSegments: [],
                staticOffsetSeconds: document.lrcOffsetSeconds,
                manualOffsetSeconds: manual,
                autoSyncConfidence: confidence
            )
        }

        metrics.sponsorBlockHits += 1
        let totalSkipped = segments.reduce(0) { $0 + $1.duration }
        let leadingIntro = segments.first(where: { $0.startTime <= 2.5 && $0.duration >= 1.5 })
        let firstLyricStart = document.lines.compactMap(\.startTime).first

        // Duration residual sanity check: confirm SponsorBlock accounts for the MV-vs-studio gap,
        // and distinguish already MV-timed LRCLIB records from studio-timed lyrics tagged with MV duration.
        if let vd = videoDuration, let ld = lyricsDuration, vd > 10, ld > 10 {
            let rawDelta = abs(vd - ld)
            let residual = abs((vd - totalSkipped) - ld)

            // Case A vs Case B when LRCLIB duration already matches the MV duration (within 6s):
            // - If first lyric begins well inside SponsorBlock's leading non-music intro (e.g., Adele Hello:
            //   lyrics start at 5.8s while intro runs to 74.9s), the record is studio-timed despite its MV duration tag.
            // - Otherwise (e.g., Drake Hotline Bling: lyrics start at 22.3s after 20.1s intro), the LRCLIB record
            //   is ALREADY timed to the music video; applying SponsorBlock would double-shift it!
            if rawDelta <= 6.0 {
                if let leading = leadingIntro,
                   let firstStart = firstLyricStart,
                   leading.endTime >= 10.0,
                   firstStart < leading.endTime * 0.50,
                   (leading.endTime - firstStart) >= 12.0 {
                    return LyricsTimingAdjustment(
                        source: .sponsorBlock,
                        skippedSegments: [leading],
                        staticOffsetSeconds: document.lrcOffsetSeconds,
                        manualOffsetSeconds: manual,
                        autoSyncConfidence: .high
                    )
                }
                return LyricsTimingAdjustment(
                    source: baseSource,
                    skippedSegments: [],
                    staticOffsetSeconds: document.lrcOffsetSeconds,
                    manualOffsetSeconds: manual,
                    autoSyncConfidence: .exact
                )
            }

            // Case C: Classic studio LRCLIB duration vs longer YouTube MV — SponsorBlock explains the full delta.
            if residual <= 6.0 {
                return LyricsTimingAdjustment(
                    source: .sponsorBlock,
                    skippedSegments: segments,
                    staticOffsetSeconds: document.lrcOffsetSeconds,
                    manualOffsetSeconds: manual,
                    autoSyncConfidence: .high
                )
            }
            // Residual > 6s (e.g., extended dance break or alternate MV arrangement):
            // Apply only a verified leading intro segment [0...X] if video is longer than studio, and flag `.uncertain`.
            if vd > ld + 3.0, let leading = leadingIntro {
                return LyricsTimingAdjustment(
                    source: .sponsorBlock,
                    skippedSegments: [leading],
                    staticOffsetSeconds: document.lrcOffsetSeconds,
                    manualOffsetSeconds: manual,
                    autoSyncConfidence: .uncertain
                )
            }
            return LyricsTimingAdjustment(
                source: baseSource,
                skippedSegments: [],
                staticOffsetSeconds: document.lrcOffsetSeconds,
                manualOffsetSeconds: manual,
                autoSyncConfidence: .uncertain
            )
        }

        // Video or studio duration unavailable: trust leading intro segment with high confidence.
        let safeSegments = segments.filter { $0.startTime <= 2.5 }
        return LyricsTimingAdjustment(
            source: safeSegments.isEmpty ? baseSource : .sponsorBlock,
            skippedSegments: safeSegments,
            staticOffsetSeconds: document.lrcOffsetSeconds,
            manualOffsetSeconds: manual,
            autoSyncConfidence: safeSegments.isEmpty ? .uncertain : .high
        )
    }

    // MARK: - Concurrency, Cancellation & Memory Cache Helpers

    private func waitForPlaybackCalm(maxWait: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(maxWait)
        while isAudioCritical() {
            if Task.isCancelled || Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return !Task.isCancelled
    }

    private func acquireSlot() async -> Bool {
        if Task.isCancelled { return false }
        if activeSlots < maxConcurrent {
            activeSlots += 1
            return true
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    slotWaiters.append((waiterID, continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelSlotWaiter(waiterID) }
        }
    }

    private func cancelSlotWaiter(_ id: UUID) {
        guard let idx = slotWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = slotWaiters.remove(at: idx)
        waiter.continuation.resume(returning: false)
    }

    private func releaseSlot() {
        if !slotWaiters.isEmpty {
            let next = slotWaiters.removeFirst()
            next.continuation.resume(returning: true)
            return
        }
        activeSlots = max(0, activeSlots - 1)
    }

    private func releaseWaiter(forKey key: String, waiterID: UUID, cancelled: Bool) {
        guard var entry = inFlight[key], entry.waiters.remove(waiterID) != nil else { return }
        if entry.waiters.isEmpty {
            if cancelled {
                entry.task.cancel()
                metrics.cancelledRequests += 1
            }
            inFlight.removeValue(forKey: key)
        } else {
            inFlight[key] = entry
        }
    }

    private func storeInMemory(_ entry: LyricsCacheEntry, forKey key: String) {
        memoryCache[key] = entry
        memoryOrder.removeAll { $0 == key }
        memoryOrder.append(key)
        while memoryOrder.count > maxMemoryEntries {
            let evicted = memoryOrder.removeFirst()
            memoryCache.removeValue(forKey: evicted)
        }
    }

    private func isCacheEntryValid(_ entry: LyricsCacheEntry, now: Date) -> Bool {
        let ttl = entry.kind == .notFound ? LyricsDiskCache.negativeTTL : LyricsDiskCache.positiveTTL
        return now.timeIntervalSince(entry.cachedAt) < ttl
    }

    /// Video-ID scoped cache key so different YouTube uploads (e.g. MV vs live vs Topic) never collide,
    /// while YouTube captions (native video timeline) remain isolated per upload.
    static nonisolated func cacheKey(for request: LyricsLookupRequest) -> String {
        "vid:\(request.videoID)|\(request.canonicalKey)"
    }
}

// MARK: - MainActor UI Contract: LyricsController

/// The single UI-facing entry point for Claude's Lyrics views.
/// Guarantees stale responses never overwrite a newly selected song, handles per-video manual offsets
/// reactively, and provides O(log N) timeline snapshots plus inverse tap-to-seek calculations.
@MainActor
final class LyricsController: ObservableObject {
    @Published private(set) var state: LyricsResolutionState = .idle
    @Published private(set) var activeVideoID: String?

    private let resolver: LyricsResolver
    private var loadTask: Task<Void, Never>?
    private var generation: UInt64 = 0

    init(resolver: LyricsResolver = .shared) {
        self.resolver = resolver
    }

    deinit {
        loadTask?.cancel()
    }

    /// Loads lyrics for a track (cache-first, deduplicated, cancels any previous in-flight track load).
    func loadLyrics(
        for request: LyricsLookupRequest,
        priority: LyricsPriority = .userInitiated
    ) {
        // Avoid resetting UI if already loaded or loading for the exact same videoID.
        if activeVideoID == request.videoID {
            switch state {
            case .loaded, .instrumental, .loading:
                return
            case .idle, .unavailable:
                break
            }
        }
        startLoad(for: request, priority: priority, forceRefresh: false)
    }

    /// Explicitly retries lyrics resolution, bypassing any cached negative or stale result.
    func refreshLyrics(for request: LyricsLookupRequest) {
        startLoad(for: request, priority: .userInitiated, forceRefresh: true)
    }

    /// Cancels any active lookup and resets state to `.idle`.
    func cancelActiveLoad() {
        generation &+= 1
        loadTask?.cancel()
        loadTask = nil
        activeVideoID = nil
        state = .idle
    }

    /// Sets an absolute per-video manual offset in seconds (`+` shifts lyrics earlier, `-` shifts later).
    func setManualOffset(_ seconds: TimeInterval, forVideoID videoID: String) {
        guard !videoID.isEmpty else { return }
        let clamped = min(180, max(-180, seconds.isFinite ? seconds : 0))
        let rounded = abs(clamped) < 0.005 ? 0 : (clamped * 1000).rounded() / 1000
        applyManualOffsetLocally(rounded, forVideoID: videoID)
        Task(priority: .utility) { [resolver] in
            _ = await resolver.setManualOffset(rounded, forVideoID: videoID)
        }
    }

    /// Nudges the current manual offset by `delta` seconds (e.g., `+0.25` or `-0.25`).
    func nudgeManualOffset(by delta: TimeInterval, forVideoID videoID: String) {
        let current = currentManualOffset(forVideoID: videoID)
        setManualOffset(current + delta, forVideoID: videoID)
    }

    /// One-tap sync: aligns `line.startTime` to the exact raw `videoTime` playing right now.
    func syncLine(_ line: LyricsLine, toVideoTime videoTime: TimeInterval, forVideoID videoID: String) {
        guard case .loaded(let payload) = state,
              payload.document.videoID == videoID,
              let needed = payload.mapper.manualOffsetNeeded(toAlignLine: line, toVideoTime: videoTime)
        else { return }
        setManualOffset(needed, forVideoID: videoID)
    }

    /// Resets any per-video manual offset back to `0` (preserving automatic SponsorBlock alignment).
    func resetManualOffset(forVideoID videoID: String) {
        setManualOffset(0, forVideoID: videoID)
    }

    /// O(log N) playback snapshot for driving active line and word-level highlights.
    /// Pass `playbackManager.currentPlaybackTime` (raw YouTube video time, NOT trim-shifted progress time).
    func timelineSnapshot(atVideoTime videoTime: TimeInterval) -> LyricsPlaybackSnapshot? {
        guard case .loaded(let payload) = state else { return nil }
        return payload.mapper.snapshot(atVideoTime: videoTime, in: payload.document)
    }

    /// Inverse timeline calculation for tap-any-line-to-seek.
    /// Pass the returned time directly to `playbackManager.seek(to:)`.
    func videoSeekTime(for line: LyricsLine) -> TimeInterval? {
        guard case .loaded(let payload) = state,
              let start = line.startTime else { return nil }
        return payload.mapper.videoTime(forLyricTime: start)
    }

    // MARK: - Private

    private func startLoad(
        for request: LyricsLookupRequest,
        priority: LyricsPriority,
        forceRefresh: Bool
    ) {
        loadTask?.cancel()
        generation &+= 1
        let expectedGeneration = generation
        let expectedVideoID = request.videoID
        activeVideoID = expectedVideoID
        state = .loading(videoID: expectedVideoID)

        loadTask = Task { @MainActor [weak self, resolver] in
            let resolved = await resolver.resolve(
                request,
                priority: priority,
                forceRefresh: forceRefresh
            )
            guard let self,
                  !Task.isCancelled,
                  self.generation == expectedGeneration,
                  self.activeVideoID == expectedVideoID
            else { return }
            self.state = resolved
        }
    }

    private func currentManualOffset(forVideoID videoID: String) -> TimeInterval {
        if case .loaded(let payload) = state, payload.document.videoID == videoID {
            return payload.timing.manualOffsetSeconds
        }
        return 0
    }

    private func applyManualOffsetLocally(_ offset: TimeInterval, forVideoID videoID: String) {
        guard case .loaded(let payload) = state,
              payload.document.videoID == videoID else { return }
        state = .loaded(payload.withManualOffset(offset))
    }
}
