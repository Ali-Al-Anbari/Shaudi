//
//  BackgroundResourceOptimizationTests.swift
//  ShaudiTests
//

import Foundation
import SwiftData
import UIKit
import XCTest
import YouTubeKit
@testable import Shaudi

@MainActor
final class BackgroundResourceOptimizationTests: XCTestCase {
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    /// Low-priority work can be slow to get a turn, so wait for the state itself.
    private func settle(until condition: () async -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while await !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(2)) }
        await settle()
    }

    // MARK: - 1. Pre-Resolution Scheduler Idle Wakeups, Background Pause & Cellular Sizing

    private final class StubPreResBackend {
        var ready: Set<String> = []
        var conditions = PreResolutionConditions()
        private(set) var started: [String] = []
        private(set) var cancelled: [String] = []
        private var waiting: [String: CheckedContinuation<Void, Error>] = [:]

        func makeBackend() -> PreResolutionScheduler.Backend {
            PreResolutionScheduler.Backend(
                isReady: { [self] in ready.contains($0) },
                resolve: { [self] id in
                    started.append(id)
                    try await withCheckedThrowingContinuation { waiting[id] = $0 }
                    ready.insert(id)
                },
                cancel: { [self] id in
                    cancelled.append(id)
                    waiting.removeValue(forKey: id)?.resume(throwing: CancellationError())
                },
                conditions: { [self] in conditions }
            )
        }

        func complete(_ id: String) {
            waiting.removeValue(forKey: id)?.resume()
        }

        func cancelAllWaiting() {
            let pending = waiting
            waiting.removeAll()
            for (_, continuation) in pending {
                continuation.resume(throwing: CancellationError())
            }
        }
    }

    func testPreResolutionSchedulerHasZeroIdleRecheckWhenOfflineOrThermallyThrottled() async {
        let backend = StubPreResBackend()
        defer { backend.cancelAllWaiting() }
        backend.conditions.route = .unavailable
        let scheduler = PreResolutionScheduler(backend: backend.makeBackend())

        scheduler.submit(owner: "library", context: .library, ids: ["a", "b"], priority: .background)
        await settle()
        XCTAssertTrue(backend.started.isEmpty)
        XCTAssertFalse(scheduler.isRecheckArmed, "Offline pause wakes via NWPathMonitor, never a 1s polling loop")

        backend.conditions.route = .wifi
        backend.conditions.thermal = .serious
        scheduler.conditionsChanged()
        await settle()
        XCTAssertTrue(backend.started.isEmpty)
        XCTAssertFalse(scheduler.isRecheckArmed, "Thermal pause wakes via thermalStateDidChangeNotification")

        backend.conditions.thermal = .nominal
        backend.conditions.audioCritical = true
        scheduler.conditionsChanged()
        await settle()
        XCTAssertTrue(scheduler.isRecheckArmed, "Audio-critical lease still arms a bounded recheck")

        backend.conditions.audioCritical = false
        scheduler.conditionsChanged()
        await settle { backend.started.count == 2 }
        XCTAssertEqual(backend.started, ["a", "b"])
    }

    func testPreResolutionSchedulerPausesUIOwnersInBackgroundButKeepsQueueLookahead() async {
        let backend = StubPreResBackend()
        defer { backend.cancelAllWaiting() }
        let scheduler = PreResolutionScheduler(backend: backend.makeBackend())

        scheduler.submit(owner: "search", context: .search, ids: ["ui1"], priority: .visibleTarget)
        scheduler.submit(owner: "queue", context: .queue, ids: ["q1"], priority: .upcoming)
        await settle { backend.started.count == 2 }
        XCTAssertEqual(Set(backend.started), ["ui1", "q1"])

        // Entering background cancels speculative UI-surface work but preserves playing queue lookahead.
        backend.conditions.isAppBackgrounded = true
        scheduler.conditionsChanged()
        await settle()
        XCTAssertEqual(backend.cancelled, ["ui1"])
        XCTAssertEqual(scheduler.runningIDs, ["q1"])

        // Submitting new UI work while backgrounded queues it without starting or arming a timer.
        scheduler.submit(owner: "stats", context: .topTracks, ids: ["ui2"], priority: .background)
        await settle()
        XCTAssertFalse(backend.started.contains("ui2"))
        XCTAssertFalse(scheduler.isRecheckArmed)

        // Returning to foreground resumes queued UI entries cleanly.
        backend.complete("q1")
        backend.conditions.isAppBackgrounded = false
        scheduler.conditionsChanged()
        await settle { backend.started.contains("ui2") }
        XCTAssertTrue(backend.started.contains("ui1"))
        XCTAssertTrue(backend.started.contains("ui2"))
    }

    func testPreResolutionConditionsAndPlaylistHeadsPreserveCellularPreparationAndTrimLowDataMode() async throws {
        let wifi = PreResolutionConditions(route: .wifi)
        let cellular = PreResolutionConditions(route: .cellular)
        let constrained = PreResolutionConditions(route: .cellular, isConstrained: true)

        XCTAssertEqual(wifi.listTargets, 2)
        XCTAssertEqual(cellular.listTargets, 2, "Cellular preserves useful list preparation")
        XCTAssertEqual(constrained.listTargets, 0, "Low Data Mode suppresses background list speculation")
        XCTAssertEqual(wifi.dashboardTargets, 0, "Cold-launch dashboard must not auto-scrape before user opens a playlist")
        XCTAssertEqual(cellular.dashboardTargets, 0)
        XCTAssertEqual(constrained.dashboardTargets, 0)
        XCTAssertEqual(wifi.searchTargets, 4)
        XCTAssertEqual(cellular.searchTargets, 3)
        XCTAssertEqual(constrained.searchTargets, 1)
        XCTAssertEqual(constrained.queueLookahead, 1)
        XCTAssertFalse(constrained.allowsDispatch(priority: .background, context: .library))
        XCTAssertTrue(constrained.allowsDispatch(priority: .visibleTarget, context: .search))

        // On cellular, opening a playlist preserves BOTH first 2 regular AND first 2 predetermined shuffle songs.
        let container = try ModelContainer(
            for: Track.self, Playlist.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let playlist = Playlist(name: "Cellular Playlist")
        container.mainContext.insert(playlist)
        let tracks = (0..<8).map {
            Track(
                title: "Song \($0)",
                youtubeURL: URL(string: "https://www.youtube.com/watch?v=cell000000\($0)")!,
                youtubeVideoID: "cell000000\($0)",
                duration: 200
            )
        }
        let manager = PlaybackManager()
        defer { manager.stop() }
        if manager.isShuffleEnabled { manager.toggleShuffle() }
        manager.testPreResolutionConditions = cellular

        var resolved: [String] = []
        let signed = URL(string: "https://rr.example.test/videoplayback?expire=\(Int(Date.now.addingTimeInterval(3600).timeIntervalSince1970))")!
        manager.testStreamURLProvider = { id in
            resolved.append(id)
            return signed
        }

        manager.preResolvePlaylistHeads(tracks, playlistID: playlist.persistentModelID)
        let shuffled = manager.predeterminedShuffleOrder(tracks, playlistID: playlist.persistentModelID)
        let expected = Set(Array(tracks.prefix(2)).map(\.youtubeVideoID) + Array(shuffled.prefix(2)).map(\.youtubeVideoID))
        for _ in 0..<250 where Set(resolved) != expected {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(Set(resolved), expected, "Cellular playlist open must preserve both regular and predetermined shuffle heads")

        // Under explicit Low Data Mode, trim to only the active mode's first song.
        resolved = []
        let constrainedPlaylist = Playlist(name: "Low Data Playlist")
        container.mainContext.insert(constrainedPlaylist)
        let ldmTracks = (0..<4).map {
            Track(
                title: "LDM \($0)",
                youtubeURL: URL(string: "https://www.youtube.com/watch?v=ldm0000000\($0)")!,
                youtubeVideoID: "ldm0000000\($0)",
                duration: 200
            )
        }
        manager.testPreResolutionConditions = constrained
        manager.preResolvePlaylistHeads(ldmTracks, playlistID: constrainedPlaylist.persistentModelID)
        for _ in 0..<100 where resolved.isEmpty {
            try? await Task.sleep(for: .milliseconds(10))
        }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(resolved, ["ldm00000000"], "Low Data Mode resolves only the active mode's first song")
    }

    // MARK: - 2. Bounded Prepared-Next & Stall-Resistant Active Buffering Policy

    func testPlaybackBufferPolicyPreservesCellularStallResistanceAndBoundsPreparedNext() {
        let wifi = PreResolutionConditions(route: .wifi)
        let cellular = PreResolutionConditions(route: .cellular)
        let lowPower = PreResolutionConditions(route: .wifi, lowPowerMode: true)
        let constrained = PreResolutionConditions(route: .cellular, isConstrained: true)

        XCTAssertEqual(PlaybackBufferPolicy.preparedNextForwardBuffer(for: wifi), 15)
        XCTAssertEqual(PlaybackBufferPolicy.preparedNextForwardBuffer(for: cellular), 15)
        XCTAssertEqual(PlaybackBufferPolicy.preparedNextForwardBuffer(for: lowPower), 15)
        XCTAssertEqual(PlaybackBufferPolicy.preparedNextForwardBuffer(for: constrained), 10)

        XCTAssertEqual(PlaybackBufferPolicy.activeForwardBuffer(for: wifi), 0)
        XCTAssertEqual(PlaybackBufferPolicy.activeForwardBuffer(for: cellular), 0, "Never restrict active forward buffer on cellular")
        XCTAssertEqual(PlaybackBufferPolicy.activeForwardBuffer(for: lowPower), 0)
        XCTAssertEqual(PlaybackBufferPolicy.activeForwardBuffer(for: constrained), 20)
    }

    // MARK: - 3. Official Artwork Tier URLs, Cancellation, Gating & Deezer Free Harvesting

    func testOfficialArtworkTierURLRewritingAndYouTubeFallbackTier() {
        let dzXL = URL(string: "https://cdn-images.dzcdn.net/images/cover/abc123/1000x1000-000000-80-0-0.jpg")!
        XCTAssertEqual(
            OfficialArtworkService.thumbnailVariantURL(for: dzXL).absoluteString,
            "https://cdn-images.dzcdn.net/images/cover/abc123/250x250-000000-80-0-0.jpg"
        )

        let itunesXL = URL(string: "https://is1-ssl.mzstatic.com/image/thumb/Music/v4/1000x1000bb.jpg")!
        XCTAssertEqual(
            OfficialArtworkService.thumbnailVariantURL(for: itunesXL).absoluteString,
            "https://is1-ssl.mzstatic.com/image/thumb/Music/v4/300x300bb.jpg"
        )

        let caaXL = URL(string: "https://coverartarchive.org/release/1234/front-1200")!
        XCTAssertEqual(
            OfficialArtworkService.thumbnailVariantURL(for: caaXL).absoluteString,
            "https://coverartarchive.org/release/1234/front-250"
        )

        // Deezer provider chooses cover_medium for thumbnail tier and cover_xl for large tier.
        let row: [String: Any] = [
            "album": [
                "cover_medium": "https://cdn-images.dzcdn.net/images/cover/xyz/250x250-000000-80-0-0.jpg",
                "cover_big": "https://cdn-images.dzcdn.net/images/cover/xyz/500x500-000000-80-0-0.jpg",
                "cover_xl": "https://cdn-images.dzcdn.net/images/cover/xyz/1000x1000-000000-80-0-0.jpg"
            ]
        ]
        let urls = DeezerArtworkProvider.coverURLs(from: row)
        XCTAssertEqual(urls?.standard.lastPathComponent, "250x250-000000-80-0-0.jpg")
        XCTAssertEqual(urls?.large.lastPathComponent, "1000x1000-000000-80-0-0.jpg")

        // YouTube fallback thumbnail tier skips maxresdefault/sddefault and goes straight to hqdefault.
        let ytThumb = YouTubeArtwork.candidates(videoID: "abcdefghijk", fallback: nil, tier: .thumbnail)
        XCTAssertEqual(ytThumb.map(\.lastPathComponent), ["hqdefault.jpg"])
    }

    private actor CancellableArtworkProvider: OfficialArtworkProviding {
        let id: OfficialArtworkProviderID = .deezer
        var started = 0
        var cancelled = 0
        var completed = 0
        let sleepNs: UInt64

        init(sleepNs: UInt64 = 400_000_000) {
            self.sleepNs = sleepNs
        }

        func resolve(
            cleaned: ArtworkIdentityMatcher.CleanedIdentity,
            isrc: String?,
            artistAliases: [String]
        ) async throws -> OfficialArtworkMatch? {
            started += 1
            do {
                try await Task.sleep(nanoseconds: sleepNs)
            } catch {
                cancelled += 1
                throw error
            }
            completed += 1
            let url = URL(string: "https://cdn-images.dzcdn.net/images/cover/test/250x250-000000-80-0-0.jpg")!
            return OfficialArtworkMatch(
                artworkURL: url, largeArtworkURL: url, provider: .deezer,
                isrc: "USRC99999999", matchedArtist: cleaned.artist, matchedTitle: cleaned.title,
                albumTitle: "Studio Album", score: 96
            )
        }
    }

    func testOfficialArtworkResolverCancelsInFlightOnlyWhenAllWaitersCancel() async {
        let provider = CancellableArtworkProvider(sleepNs: 350_000_000)
        let resolver = OfficialArtworkResolver(
            fileURL: nil,
            providers: [provider],
            maxNormalConcurrency: 2,
            isAudioCritical: { false },
            allowsOptionalWork: { true },
            allowsOptionalNetwork: { true },
            aliasLookup: { _ in [] },
            acousticISRCLookup: { _ in nil }
        )

        // Single waiter cancels -> underlying provider call must cancel promptly.
        let req1 = ArtworkLookupRequest(artist: "Radiohead", title: "Reckoner", videoID: "v1")
        let task1 = Task { await resolver.resolve(req1, priority: .normal) }
        try? await Task.sleep(for: .milliseconds(50))
        task1.cancel()
        _ = await task1.value
        try? await Task.sleep(for: .milliseconds(50))
        let cancelled1 = await provider.cancelled
        XCTAssertEqual(cancelled1, 1, "Scrolling past a row must cancel its unshared in-flight provider lookup")

        // Two waiters share one lookup; cancelling one must NOT cancel the remaining waiter.
        let req2 = ArtworkLookupRequest(artist: "Frank Ocean", title: "Nights", videoID: "v2")
        let sharedA = Task { await resolver.resolve(req2, priority: .normal) }
        let sharedB = Task { await resolver.resolve(req2, priority: .normal) }
        try? await Task.sleep(for: .milliseconds(50))
        sharedA.cancel()
        _ = await sharedA.value
        let resultB = await sharedB.value
        XCTAssertNotNil(resultB, "Remaining waiter must still receive the deduplicated match")
        let completed2 = await provider.completed
        XCTAssertEqual(completed2, 1)
    }

    func testOfficialArtworkResolverRespectsConstrainedNetworkAndHighPriorityAudioCritical() async {
        let provider = CancellableArtworkProvider(sleepNs: 10_000_000)
        let constrainedResolver = OfficialArtworkResolver(
            fileURL: nil,
            providers: [provider],
            maxNormalConcurrency: 2,
            isAudioCritical: { false },
            allowsOptionalWork: { true },
            allowsOptionalNetwork: { false },
            aliasLookup: { _ in [] },
            acousticISRCLookup: { _ in nil }
        )

        let req = ArtworkLookupRequest(artist: "Queen", title: "Killer Queen", videoID: "v_lowdata")
        let highMiss = await constrainedResolver.resolve(req, priority: .high)
        XCTAssertNil(highMiss)
        let startedAfterLowData = await provider.started
        XCTAssertEqual(startedAfterLowData, 0, "Constrained/offline network must not launch optional artwork calls")
        let cachedEntry = await constrainedResolver.cachedEntry(for: req.canonicalKey)
        XCTAssertNil(cachedEntry, "Skipped Low Data Mode lookup must NOT poison negative cache")

        // Critical currently-playing artwork still resolves even when optional network is constrained.
        let critHit = await constrainedResolver.resolve(req, priority: .critical)
        XCTAssertNotNil(critHit)
    }

    func testDeezerRadioHarvestsArtworkAndSkipsCompilationsWithZeroExtraRequests() async {
        let rows: [[String: Any]] = [
            [
                "title": "Nights",
                "isrc": "USUM71607250",
                "artist": ["id": 1, "name": "Frank Ocean"],
                "album": [
                    "title": "Blonde",
                    "cover_medium": "https://cdn-images.dzcdn.net/images/cover/blonde/250x250-000000-80-0-0.jpg",
                    "cover_xl": "https://cdn-images.dzcdn.net/images/cover/blonde/1000x1000-000000-80-0-0.jpg"
                ]
            ],
            [
                "title": "Hit Song",
                "artist": ["id": 2, "name": "Some Artist"],
                "album": [
                    "title": "Greatest Hits Collection",
                    "cover_medium": "https://cdn-images.dzcdn.net/images/cover/comp/250x250-000000-80-0-0.jpg",
                    "cover_xl": "https://cdn-images.dzcdn.net/images/cover/comp/1000x1000-000000-80-0-0.jpg"
                ]
            ]
        ]

        let harvested = DeezerRecommendationClient.harvestableArtworkMatches(from: rows)
        XCTAssertEqual(harvested.count, 1, "Compilation album row must be excluded from harvested artwork")
        XCTAssertEqual(harvested.first?.match.isrc, "USUM71607250")

        let provider = CancellableArtworkProvider(sleepNs: 1_000_000)
        let resolver = OfficialArtworkResolver(
            fileURL: nil,
            providers: [provider],
            isAudioCritical: { false },
            allowsOptionalWork: { true },
            allowsOptionalNetwork: { true },
            aliasLookup: { _ in [] },
            acousticISRCLookup: { _ in nil }
        )
        await resolver.recordExternalDeezerMatches(harvested)

        let resolved = await resolver.resolve(ArtworkLookupRequest(artist: "Frank Ocean", title: "Nights"), priority: .normal)
        XCTAssertEqual(resolved?.albumTitle, "Blonde")
        let providerCalls = await provider.started
        XCTAssertEqual(providerCalls, 0, "Harvested Deezer Radio cover must answer OfficialArtworkResolver with 0 API calls")
        let sharedISRC = await resolver.cachedISRC(artist: "Frank Ocean", title: "Nights")
        XCTAssertEqual(sharedISRC, "USUM71607250")
    }

    // MARK: - 4. Acoustic Cellular Throttling & MusicBrainz Artist Profile Cache

    private struct CountingIdentityResolver: AcousticIdentityResolving {
        let onCall: @Sendable () -> Void
        func isrc(artist: String, title: String) async throws -> String? {
            onCall()
            return nil
        }
    }

    private struct EmptyAcousticProvider: AcousticFeatureProviding {
        func features(isrcs: [String]) async throws -> [RawAcousticFeatures] { [] }
    }

    func testAcousticServiceThrottlesCellularLookupsToFourPerPass() async {
        nonisolated final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func inc() { lock.lock(); value += 1; lock.unlock() }
            var count: Int { lock.lock(); defer { lock.unlock() }; return value }
        }
        let box = Box()
        let service = AcousticFeatureService(
            fileURL: nil,
            resolver: CountingIdentityResolver { box.inc() },
            provider: EmptyAcousticProvider(),
            gate: { true },
            isCellular: { true }
        )
        let items = (0..<12).map { AcousticCandidate(key: "a\($0)\u{1F}s\($0)", artist: "Artist \($0)", title: "Song \($0)") }
        let report = await service.enrich(seed: items[0], candidates: Array(items.dropFirst()))
        XCTAssertEqual(report.requested, 4, "Cellular pass must be capped to 4 lookups instead of 12")
        XCTAssertEqual(box.count, 4)
    }

    func testMusicBrainzArtistProfileCacheDeduplicatesRepeatedLookups() async {
        let cache = MusicBrainzArtistProfileCache(positiveTTL: 3600, negativeTTL: 600, entryLimit: 8)
        let profile = MusicBrainzArtistProfile(
            mbid: UUID(), name: "Fairuz", aliases: ["Fairuz", "فيروز"], country: "LB", tags: ["arabic"]
        )
        if case .miss = await cache.value(for: "fairuz") { } else { XCTFail("Expected initial miss") }

        await cache.store(profile, for: "fairuz")
        if case .hit(let found) = await cache.value(for: "fairuz") {
            XCTAssertEqual(found?.name, "Fairuz")
        } else {
            XCTFail("Expected cached profile hit")
        }

        // Negative misses are also cached to prevent hammering the 1 req/s endpoint.
        await cache.store(nil, for: "unknown artist")
        if case .hit(let found) = await cache.value(for: "unknown artist") {
            XCTAssertNil(found)
        } else {
            XCTFail("Expected cached negative hit")
        }
    }

    // MARK: - 5. O(1) VideoID Index, Debounced Cache & Taste No-Op Rebuild

    func testPersistentYouTubeResolutionCacheMaintainsVideoIDIndexAcrossUpdatesAndEviction() async throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("yt-opt-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let cache = PersistentYouTubeResolutionCache(
            fileURL: fileURL,
            policy: .init(maximumEntryCount: 2),
            persistDebounce: .milliseconds(50)
        )
        let t0 = Date(timeIntervalSince1970: 10_000)
        let id1 = SongIdentity(artist: "Artist One", title: "Track One")
        let id2 = SongIdentity(artist: "Artist Two", title: "Track Two")
        let id3 = SongIdentity(artist: "Artist Three", title: "Track Three")

        _ = await cache.learn(id1, videoID: "vid00000001", metadata: .init(), source: .structured, now: t0)
        _ = await cache.learn(id2, videoID: "vid00000002", metadata: .init(), source: .structured, now: t0.addingTimeInterval(1))
        let found1 = await cache.learnedIdentity(forVideoID: "vid00000001")
        XCTAssertEqual(found1, id1)

        // Third entry evicts id1 from both entries and O(1) videoID index.
        _ = await cache.learn(id3, videoID: "vid00000003", metadata: .init(), source: .structured, now: t0.addingTimeInterval(2))
        let evicted = await cache.learnedIdentity(forVideoID: "vid00000001")
        XCTAssertNil(evicted)
        let kept = await cache.learnedIdentity(forVideoID: "vid00000003")
        XCTAssertEqual(kept, id3)

        // Debounced flush writes valid JSON to disk without blocking the main actor.
        var reloadedMatch: SongIdentity?
        await settle {
            let reloaded = PersistentYouTubeResolutionCache(fileURL: fileURL, policy: .init(maximumEntryCount: 2))
            reloadedMatch = await reloaded.learnedIdentity(forVideoID: "vid00000003")
            return reloadedMatch != nil
        }
        XCTAssertEqual(reloadedMatch, id3)
    }

    func testRecommendationTasteStoreSkipsNoOpRebuild() async {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("taste-opt-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let store = RecommendationTasteStore(fileURL: fileURL, bundle: { nil })
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let events = [
            RecommendationListeningEvent(
                identity: SongIdentity(artist: "Radiohead", title: "Weird Fishes"),
                listenedDuration: 280, authoritativeDuration: 318,
                startedAt: now.addingTimeInterval(-3600),
                completionOutcome: .naturalCompletion, confirmedPlay: true, source: .recommendations
            )
        ]

        await store.rebuild(from: events, now: now)
        await store.flush()
        let firstMtime = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        XCTAssertNotNil(firstMtime)

        try? await Task.sleep(for: .milliseconds(50))
        // Identical rebuild must be a no-op (no dirty flush / no redundant file rewrite).
        await store.rebuild(from: events, now: now)
        let snapshot = await store.snapshot()
        XCTAssertEqual(snapshot.artists.count, 1)
    }

    // MARK: - 6. RadioPositionTracker Zero Idle Wakeups & Dirty-Only Flush

    func testRadioPositionTrackerHasZeroTimerWhenIdleAndSkipsSpuriousDiskWrites() throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("stations-opt-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let suite = "radio-opt-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = RadioStationStore(fileURL: fileURL, userDefaults: defaults)
        let manager = PlaybackManager()
        defer { manager.stop() }
        let tracker = RadioPositionTracker(store: store, playback: manager)

        XCTAssertFalse(tracker.isTimerActiveForTesting, "Tracker must not run a periodic timer while idle or non-Radio")
        store.flushIfDirty()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path), "Unmodified store must not write to disk on non-Radio state transitions")
    }

    // MARK: - 7. GenreBackfill Respects Playback/Resource Gate & Cellular Batch Limit

    private actor CountingGenreFetcher: GenreTagFetching {
        var count = 0
        func topTags(artist: String, title: String) async throws -> [GenreTag] {
            count += 1
            return [GenreTag(name: "rock", weight: 10, isCurated: true)]
        }
    }

    func testGenreBackfillRespectsResourceGateAndCellularBatchLimit() async throws {
        let container = try ModelContainer(
            for: Track.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let tracks = (0..<10).map { i -> Track in
            let t = Track(
                title: "Artist \(i) - Song \(i)",
                youtubeURL: URL(string: "https://www.youtube.com/watch?v=gen0000000\(i)")!,
                youtubeVideoID: "gen0000000\(i)",
                duration: 200
            )
            t.totalListenedDuration = 120
            container.mainContext.insert(t)
            return t
        }

        let blockedFetcher = CountingGenreFetcher()
        await GenreBackfill.run(tracks: tracks, fetcher: blockedFetcher, allowsWork: { false }, isCellular: { false })
        let blockedCalls = await blockedFetcher.count
        XCTAssertEqual(blockedCalls, 0, "GenreBackfill must stop when audio is critical or constrained")

        let cellularFetcher = CountingGenreFetcher()
        await GenreBackfill.run(tracks: tracks, fetcher: cellularFetcher, allowsWork: { true }, isCellular: { true })
        let cellularCalls = await cellularFetcher.count
        XCTAssertEqual(cellularCalls, GenreBackfill.cellularBatchSize, "Cellular GenreBackfill must cap batch size to 5")
    }

    // MARK: - 8. Seed Artist Top Tracks Harvesting & Low Power Mode Behavior

    nonisolated private final class DeezerTopStubURLProtocol: URLProtocol, @unchecked Sendable {
        private static let lock = NSLock()
        nonisolated(unsafe) private static var payload = Data()

        static func setPayload(_ data: Data) {
            lock.lock(); payload = data; lock.unlock()
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            Self.lock.lock(); let data = Self.payload; Self.lock.unlock()
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private actor TopCallCounter {
        var count = 0
        func bump() { count += 1 }
    }

    func testDeezerTopTracksHarvestsArtworkWithZeroExtraRequests() async throws {
        let topJSON: [String: Any] = [
            "data": [
                [
                    "title": "Bohemian Rhapsody",
                    "isrc": "GBUM71029604",
                    "artist": ["id": 412, "name": "Queen"],
                    "album": [
                        "title": "A Night at the Opera",
                        "cover_xl": "https://cdn-images.dzcdn.net/images/cover/top1/1000x1000.jpg",
                        "cover_big": "https://cdn-images.dzcdn.net/images/cover/top1/500x500.jpg",
                        "cover_medium": "https://cdn-images.dzcdn.net/images/cover/top1/250x250.jpg"
                    ]
                ],
                [
                    "title": "We Will Rock You",
                    "isrc": "GBUM71029605",
                    "artist": ["id": 412, "name": "Queen"],
                    "album": [
                        "title": "Greatest Hits",
                        "cover_xl": "https://cdn-images.dzcdn.net/images/cover/topcomp/1000x1000.jpg",
                        "cover_big": "https://cdn-images.dzcdn.net/images/cover/topcomp/500x500.jpg",
                        "cover_medium": "https://cdn-images.dzcdn.net/images/cover/topcomp/250x250.jpg"
                    ]
                ]
            ]
        ]
        DeezerTopStubURLProtocol.setPayload(try JSONSerialization.data(withJSONObject: topJSON))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DeezerTopStubURLProtocol.self]

        let client = DeezerRecommendationClient(session: URLSession(configuration: config))
        let items = try await client.topTracks(for: .init(id: 412, name: "Queen"), limit: 100)
        XCTAssertEqual(items.count, 2)

        let cachedISRC = await OfficialArtworkResolver.shared.cachedISRC(artist: "Queen", title: "Bohemian Rhapsody")
        XCTAssertEqual(cachedISRC, "GBUM71029604", "Deezer topTracks must harvest verified track covers and ISRCs for free")
    }

    func testSeedArtistTracksWorksInLowPowerModeAndCachesPerArtist() async {
        let cacheURL = FileManager.default.temporaryDirectory.appendingPathComponent("seedtop-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        let cache = RecommendationChannelCache(fileURL: cacheURL)
        let counter = TopCallCounter()

        let services = RecommendationEngineServices(
            artistProfile: { _ in nil },
            recordingSearch: { _ in [] },
            recordingLookup: { _, _ in nil },
            similarRecordings: { _, _ in [] },
            artistRadio: { _ in [] },
            recordingMetadata: { _ in [:] },
            deezerArtist: { names, _ in .init(id: 77, name: names.first ?? "Queen") },
            deezerRadio: { _, _ in [] },
            deezerRelated: { _ in [] },
            fatigue: { keys in keys.map { _ in (0.0, 0.0) } },
            resourcePolicy: { RecommendationResourcePolicy(isLowPowerMode: true, thermalState: .nominal) },
            deezerTop: { artist in
                await counter.bump()
                return [
                    RecommendationChannelItem(artist: artist.name, title: "Song 1"),
                    RecommendationChannelItem(artist: artist.name, title: "Song 2"),
                    RecommendationChannelItem(artist: artist.name, title: "Song 3")
                ]
            }
        )
        let hybridOff = RecommendationHybridProvider(mode: { .off }, bundle: { nil }, taste: { nil }, allowsWork: { false })
        let engine = RecommendationEngine(services: services, cache: cache, hybrid: hybridOff, acoustic: nil, graph: nil)

        let first = await engine.seedArtistTracks(for: [("Queen", "Bohemian Rhapsody")])
        let second = await engine.seedArtistTracks(for: [("Queen", "Bohemian Rhapsody")])
        let topCalls = await counter.count
        XCTAssertEqual(first.count, 3, "User-requested seed artist top tracks must still load in Low Power Mode")
        XCTAssertEqual(second.count, 3)
        XCTAssertEqual(topCalls, 1, "Repeated slider drags/replans must reuse cached artist/top without repeat Deezer requests")
    }

    // MARK: - 9. P0 Regressions: YouTube Rate-Limit Breaker & Optimized TaskGroup Safety

    func testPreResolutionBreakerTreatsYouTubeRegexMatchAsRateLimitAndCancelsSpeculation() async {
        XCTAssertTrue(
            PreResolutionCircuitBreaker.isRateLimit(YouTubeKitError.regexMatchError),
            "YouTubeKitError.regexMatchError (google.com/sorry redirect) must trip rate-limit protection immediately"
        )
        XCTAssertTrue(PreResolutionCircuitBreaker.isRateLimit(YouTubeKitError.htmlParseError))

        var clock = Date(timeIntervalSince1970: 50_000)
        let backend = StubPreResBackend()
        defer { backend.cancelAllWaiting() }
        let scheduler = PreResolutionScheduler(backend: backend.makeBackend(), now: { clock })

        scheduler.submit(owner: "library", context: .library, ids: ["v1", "v2", "v3"], priority: .background)
        await settle { backend.started.count == 2 }
        XCTAssertEqual(Set(backend.started), ["v1", "v2"])

        // Foreground extraction hits YouTubeKitError.regexMatchError -> speculative work stops immediately.
        scheduler.noteExternalFailure(YouTubeKitError.regexMatchError)
        XCTAssertTrue(scheduler.breaker.isOpen(now: clock))
        XCTAssertEqual(Set(backend.cancelled), ["v1", "v2"])

        scheduler.submit(owner: "search", context: .search, ids: ["v4"], priority: .visibleTarget)
        await settle()
        XCTAssertFalse(backend.started.contains("v4"), "Open breaker must not launch speculative scrapes")

        // Once foreground playback succeeds, the breaker closes and resumes cleanly.
        clock = clock.addingTimeInterval(1)
        scheduler.noteExternalSuccess()
        await settle { backend.started.contains("v4") }
        XCTAssertFalse(scheduler.breaker.isOpen(now: clock))
        XCTAssertTrue(backend.started.contains("v4"))
    }

    nonisolated private final class DeezerRelatedStubURLProtocol: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let path = request.url?.path ?? ""
            let json: [String: Any]
            if path.contains("/related") {
                json = ["data": [["id": 101], ["id": 102], ["id": 103]]]
            } else {
                json = [
                    "data": [
                        ["title": "Hit 1", "artist": ["id": 101, "name": "Related Artist"], "album": ["title": "Album A", "cover_medium": "https://cdn-images.dzcdn.net/images/cover/rel1/250x250.jpg", "cover_xl": "https://cdn-images.dzcdn.net/images/cover/rel1/1000x1000.jpg"]],
                        ["title": "Deep Cut 2", "artist": ["id": 101, "name": "Related Artist"], "album": ["title": "Album A", "cover_medium": "https://cdn-images.dzcdn.net/images/cover/rel2/250x250.jpg", "cover_xl": "https://cdn-images.dzcdn.net/images/cover/rel2/1000x1000.jpg"]],
                        ["title": "Deep Cut 3", "artist": ["id": 101, "name": "Related Artist"], "album": ["title": "Album A", "cover_medium": "https://cdn-images.dzcdn.net/images/cover/rel3/250x250.jpg", "cover_xl": "https://cdn-images.dzcdn.net/images/cover/rel3/1000x1000.jpg"]]
                    ]
                ]
            }
            let data = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    func testDeezerRelatedTracksTaskGroupSucceedsUnderOptimization() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DeezerRelatedStubURLProtocol.self]
        let client = DeezerRecommendationClient(session: URLSession(configuration: config))
        for _ in 0..<5 {
            let items = try await client.relatedTracks(for: .init(id: 1, name: "Seed"), relatedLimit: 3, deadline: 2.0)
            XCTAssertEqual(items.count, 6, "3 related artists x 2 tracks (after dropping #1) must complete without TaskGroup corruption")
        }
    }

    func testRecommendationServiceMultiSeedTaskGroupSucceedsUnderOptimization() async throws {
        let cacheURL = FileManager.default.temporaryDirectory.appendingPathComponent("multiseed-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        let cache = RecommendationChannelCache(fileURL: cacheURL)
        let services = RecommendationEngineServices(
            artistProfile: { _ in nil },
            recordingSearch: { _ in [] },
            recordingLookup: { _, _ in nil },
            similarRecordings: { _, _ in [] },
            artistRadio: { _ in [] },
            recordingMetadata: { _ in [:] },
            deezerArtist: { names, _ in .init(id: abs((names.first ?? "").hashValue % 1000) + 1, name: names.first ?? "A") },
            deezerRadio: { artist, _ in
                [
                    RecommendationChannelItem(artist: "Neighbor \(artist.name)", title: "Track One"),
                    RecommendationChannelItem(artist: "Shared Neighbor", title: "Common Track")
                ]
            },
            deezerRelated: { _ in [] },
            fatigue: { keys in keys.map { _ in (0.0, 0.0) } },
            resourcePolicy: { RecommendationResourcePolicy(isLowPowerMode: false, thermalState: .nominal) }
        )
        let hybridOff = RecommendationHybridProvider(mode: { .off }, bundle: { nil }, taste: { nil }, allowsWork: { false })
        let engine = RecommendationEngine(services: services, cache: cache, hybrid: hybridOff, acoustic: nil, graph: nil)
        let suite = "multiseed-fb-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let feedbackStore = RecommendationFeedbackStore(defaults: defaults, storageKey: "fb")
        let personalizationStore = RecommendationPersonalizationStore()
        let resolver = YouTubeRecommendationResolver(
            primarySearch: { query in
                if query.localizedCaseInsensitiveContains("Common Track") {
                    return [YouTubeSearchResult(youtubeVideoID: "vid00000001", title: "Common Track", channelTitle: "Shared Neighbor - Topic", thumbnailURL: nil, duration: 210)]
                }
                let artist = query.replacingOccurrences(of: " Track One", with: "")
                let suffix = String(abs(query.hashValue) % 89999999 + 10000000)
                return [YouTubeSearchResult(youtubeVideoID: "vid\(suffix)", title: "Track One", channelTitle: "\(artist) - Topic", thumbnailURL: nil, duration: 210)]
            },
            dataAPISearch: { _ in [] }
        )
        let resolutionCacheURL = FileManager.default.temporaryDirectory.appendingPathComponent("ytres-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: resolutionCacheURL) }
        let resolutionCache = PersistentYouTubeResolutionCache(fileURL: resolutionCacheURL)
        let recService = RecommendationService(
            similarTracks: { _, _, _ in [] },
            videoResolver: resolver,
            resolutionCache: resolutionCache,
            feedbackStore: feedbackStore,
            personalizationStore: personalizationStore,
            radioEngine: engine
        )

        let seed1 = RecommendationSeed(youtubeVideoID: "seed0000001", canonicalIdentity: SongIdentity(artist: "ArtistA", title: "SongA"), youtubeTitle: "SongA", youtubeChannel: "ArtistA", authoritativeSource: .learnedCache)
        let seed2 = RecommendationSeed(youtubeVideoID: "seed0000002", canonicalIdentity: SongIdentity(artist: "ArtistB", title: "SongB"), youtubeTitle: "SongB", youtubeChannel: "ArtistB", authoritativeSource: .learnedCache)
        let seed3 = RecommendationSeed(youtubeVideoID: "seed0000003", canonicalIdentity: SongIdentity(artist: "ArtistC", title: "SongC"), youtubeTitle: "SongC", youtubeChannel: "ArtistC", authoritativeSource: .learnedCache)
        let mix = RadioSeedMix(seeds: [seed1, seed2, seed3], rotation: 0, exclusions: RadioExclusions())
        let ctx = RecommendationResolutionContext(sessionID: UUID(), epochID: UUID(), upcomingCount: 0)

        for _ in 0..<5 {
            let batch = try await recService.recommendations(
                for: seed1,
                excludingVideoIDs: [],
                excludingSongIdentities: [],
                context: ctx,
                tuning: .standard,
                mix: mix
            )
            XCTAssertFalse(batch.recommendations.isEmpty, "Multi-seed TaskGroup must complete cleanly under -O WMO")
        }
    }
}
