//
//  Phase2EfficiencyTests.swift
//  ShaudiTests
//
//  Deterministic, zero-YouTube-request verification and measurements for Phase 2 efficiency improvements.
//

import Foundation
import SwiftData
import UIKit
import XCTest
@testable import Shaudi

final class Phase2EfficiencyTests: XCTestCase {

    // MARK: 1. Track cover downscaling & memory-warning cache safety

    func testTrackCoverDownscalingReducesLargePhotoMemoryAndPreservesSmallImages() {
        // Synthesize a 3600x2700 (~10MP) photo (~38.9 MB RGBA decoded) and verify downsampling to <=1200px (~4.3 MB RGBA).
        let rendererFormat = UIGraphicsImageRendererFormat()
        rendererFormat.scale = 1
        rendererFormat.opaque = true
        let largeImage = UIGraphicsImageRenderer(size: CGSize(width: 3600, height: 2700), format: rendererFormat).image { ctx in
            UIColor.systemIndigo.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 3600, height: 2700))
        }
        guard let largeJPEG = largeImage.jpegData(compressionQuality: 0.9) else {
            return XCTFail("Failed to encode test JPEG")
        }

        let downsampled = ArtworkStorage.downsampledImage(
            from: largeJPEG,
            maxPixelSize: ArtworkStorage.trackCoverMaxPixelSize
        )
        XCTAssertNotNil(downsampled)
        let w = downsampled?.cgImage?.width ?? 0
        let h = downsampled?.cgImage?.height ?? 0
        XCTAssertEqual(max(w, h), ArtworkStorage.trackCoverMaxPixelSize)
        XCTAssertEqual(w, 1200)
        XCTAssertEqual(h, 900)

        let originalPixels = 3600 * 2700
        let downsampledPixels = w * h
        let reductionFactor = Double(originalPixels) / Double(max(1, downsampledPixels))
        XCTAssertGreaterThanOrEqual(reductionFactor, 8.9)

        // Verify smaller covers are NOT upscaled.
        let smallImage = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 600), format: rendererFormat).image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 600, height: 600))
        }
        guard let smallJPEG = smallImage.jpegData(compressionQuality: 0.9) else {
            return XCTFail("Failed to encode small test JPEG")
        }
        let preserved = ArtworkStorage.downsampledImage(
            from: smallJPEG,
            maxPixelSize: ArtworkStorage.trackCoverMaxPixelSize
        )
        XCTAssertEqual(preserved?.cgImage?.width, 600)
        XCTAssertEqual(preserved?.cgImage?.height, 600)

        print(String(
            format: "[Phase2Bench] trackCoverDownscale: 3600x2700 -> %dx%d (%.1fx fewer RGBA bytes)",
            w, h, reductionFactor
        ))
    }

    func testArtworkStorageClearMemoryCachesPreservesSavedFilesOnDisk() async throws {
        let coverID = UUID()
        defer { ArtworkStorage.deleteTrackCover(for: coverID) }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: CGSize(width: 800, height: 800), format: format).image { ctx in
            UIColor.systemOrange.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 800, height: 800))
        }
        let jpeg = try XCTUnwrap(image.jpegData(compressionQuality: 0.85))
        try ArtworkStorage.saveTrackCover(data: jpeg, for: coverID)
        XCTAssertNotNil(ArtworkStorage.cachedTrackCover(for: coverID))

        // Memory warning clears RAM cache ONLY — saved custom artwork on disk remains intact.
        ArtworkStorage.clearMemoryCaches()
        XCTAssertNil(ArtworkStorage.cachedTrackCover(for: coverID))

        let reloaded = await ArtworkStorage.loadTrackCover(for: coverID)
        XCTAssertNotNil(reloaded, "Saved custom track cover must survive clearMemoryCaches() and reload off main thread")
        XCTAssertNotNil(ArtworkStorage.cachedTrackCover(for: coverID))
    }

    // MARK: 2. O(N) playlist lead track vs O(N log N) full sort

    func testPlaylistLeadTrackInPlaybackOrderMatchesFullSortAndAvoidsSorting() {
        let playlist = Playlist(name: "Large Playlist")
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        var tracks: [Track] = []
        tracks.reserveCapacity(1_500)
        for i in 0..<1_500 {
            let offset = Double((i * 7919) % 1_500)
            tracks.append(Track(
                title: "Song \(i)",
                youtubeURL: URL(string: "https://www.youtube.com/watch?v=vid\(String(format: "%08d", i))")!,
                youtubeVideoID: "vid\(String(format: "%08d", i))",
                dateAdded: baseDate.addingTimeInterval(offset),
                channelTitle: "Artist \(i % 40)"
            ))
        }
        playlist.tracks = tracks

        XCTAssertTrue(playlist.leadTrackInPlaybackOrder === playlist.tracksInPlaybackOrder.first)

        let iterations = 60
        let t0 = CFAbsoluteTimeGetCurrent()
        for _ in 0..<iterations { _ = playlist.tracksInPlaybackOrder.first }
        let fullSortMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

        let t1 = CFAbsoluteTimeGetCurrent()
        for _ in 0..<iterations { _ = playlist.leadTrackInPlaybackOrder }
        let linearMinMs = (CFAbsoluteTimeGetCurrent() - t1) * 1000.0

        print(String(
            format: "[Phase2Bench] playlistLeadTrack(1500x%d): fullSort=%.2fms linearMin=%.2fms (%.1fx faster)",
            iterations, fullSortMs, linearMinMs, fullSortMs / max(0.001, linearMinMs)
        ))
        XCTAssertLessThan(linearMinMs, fullSortMs)
    }

    // MARK: 3. Intelligent search refreshes popularity ranking live WITHOUT full index rebuild

    func testLocalSearchIndexRefreshesPopularityWithoutFullRebuild() async throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: Track.self, Playlist.self, ListeningHistoryEntry.self, configurations: config)
        let context = ModelContext(container)

        let trackA = Track(
            title: "Starlight",
            youtubeURL: URL(string: "https://www.youtube.com/watch?v=starA000001")!,
            youtubeVideoID: "starA000001",
            channelTitle: "Alpha"
        )
        let trackB = Track(
            title: "Starlight",
            youtubeURL: URL(string: "https://www.youtube.com/watch?v=starB000002")!,
            youtubeVideoID: "starB000002",
            channelTitle: "Beta"
        )
        context.insert(trackA)
        context.insert(trackB)
        try context.save()

        let cache = LocalSearchIndexCache.shared
        let rebuildsBefore = cache.fullRebuildCount
        cache.update(tracks: [trackA, trackB], playlists: [], stations: [])
        for _ in 0..<40 where cache.fullRebuildCount == rebuildsBefore {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let rebuildsAfterInitial = cache.fullRebuildCount
        XCTAssertGreaterThan(rebuildsAfterInitial, rebuildsBefore)

        // Initially tied on title/length -> alphabetical ("Alpha" before "Beta").
        let initialHits = cache.index.search("Starlight")[.song] ?? []
        XCTAssertEqual(initialHits.first?.ref, .song(trackA.persistentModelID))

        // Playing trackB must refresh search popularity tie-breaking immediately WITHOUT a full index rebuild.
        trackB.playCount += 12
        cache.update(tracks: [trackA, trackB], playlists: [], stations: [])
        XCTAssertEqual(cache.fullRebuildCount, rebuildsAfterInitial, "Play count changes must update popularity in-place without a full rebuild")
        let updatedHits = cache.index.search("Starlight")[.song] ?? []
        XCTAssertEqual(updatedHits.first?.ref, .song(trackB.persistentModelID), "Higher playCount must immediately lift ranking on tied matches")

        // Real metadata edits (renaming title) MUST still trigger a full rebuild.
        trackA.title = "Starlight (Live)"
        cache.update(tracks: [trackA, trackB], playlists: [], stations: [])
        for _ in 0..<40 where cache.fullRebuildCount == rebuildsAfterInitial {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertGreaterThan(cache.fullRebuildCount, rebuildsAfterInitial)
    }

    // MARK: 4. Lyrics disk cache enforces budget across timing/ + preserves manual offsets + excludes caches from backup

    func testLyricsDiskCacheBoundsTimingDirectoryPreservesManualOffsetsAndExcludesFromBackup() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShaudiPhase2Lyrics-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let budget = 64 * 1024
        let cache = LyricsDiskCache(rootURL: tempRoot, maxBytes: budget)
        let now = Date()

        // Permanent manual offset must survive eviction and remain eligible for device backup.
        cache.setManualOffset(4.5, forVideoID: "manualVid01")
        XCTAssertEqual(cache.manualOffset(forVideoID: "manualVid01"), 4.5, accuracy: 0.001)

        // Write > 100 KB of SponsorBlock timing entries (previously completely unbounded!).
        let bigSegments = (0..<60).map { i in
            LyricsTimingSegment(startTime: Double(i * 3), endTime: Double(i * 3 + 1), category: "music_offtopic")
        }
        for i in 0..<45 {
            cache.storeTiming(bigSegments, forVideoID: "timingVid\(String(format: "%02d", i))", now: now.addingTimeInterval(Double(i)))
        }

        let offsetsURL = tempRoot.appendingPathComponent("manual_offsets.json")
        let offsetsSize = (try? offsetsURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let cachedBytesWithoutOffsets = cache.totalDiskBytes() - offsetsSize
        XCTAssertLessThanOrEqual(cachedBytesWithoutOffsets, budget, "Timing directory must be enforced under LyricsDiskCache byte budget")
        XCTAssertEqual(cache.manualOffset(forVideoID: "manualVid01"), 4.5, accuracy: 0.001, "Manual lyrics offsets must never be evicted")

        // Verify regenerable timingDir is excluded from backup while manual_offsets.json is NOT excluded.
        let timingDir = tempRoot.appendingPathComponent("timing", isDirectory: true)
        XCTAssertEqual(try timingDir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertNotEqual(try offsetsURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    // MARK: 5. Device backup exclusion covers all regenerable files and NEVER excludes user data

    func testDeviceBackupExclusionExcludesOnlyRegenerableFiles() throws {
        let fm = FileManager.default
        let tempBase = fm.temporaryDirectory
            .appendingPathComponent("ShaudiPhase2BackupExcl-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempBase) }

        let shaudi = tempBase.appendingPathComponent("Shaudi", isDirectory: true)
        let regenerableDirs = [
            shaudi.appendingPathComponent("Recommendations/active", isDirectory: true),
            shaudi.appendingPathComponent("Recommendations/staging", isDirectory: true),
            shaudi.appendingPathComponent("Recommendations/graph", isDirectory: true),
            shaudi.appendingPathComponent("Lyrics/documents", isDirectory: true),
            shaudi.appendingPathComponent("Lyrics/timing", isDirectory: true)
        ]
        let regenerableFiles = [
            shaudi.appendingPathComponent("Recommendations/channel-cache.json"),
            shaudi.appendingPathComponent("Recommendations/acoustic-cache.json"),
            shaudi.appendingPathComponent("Recommendations/web-circuit.json"),
            shaudi.appendingPathComponent("Artwork/official-artwork-cache.json"),
            shaudi.appendingPathComponent("Playback/preresolution-breaker.json"),
            shaudi.appendingPathComponent("youtube-resolution-cache.json"),
            shaudi.appendingPathComponent("musicbrainz-recording-cache.json"),
            shaudi.appendingPathComponent("resolved-stream-cache.json")
        ]
        let userDataFiles = [
            tempBase.appendingPathComponent("Artwork/track-cover-user.jpg"),
            shaudi.appendingPathComponent("Radio/stations.json"),
            shaudi.appendingPathComponent("Recommendations/taste.json"),
            shaudi.appendingPathComponent("Lyrics/manual_offsets.json")
        ]

        for dir in regenerableDirs {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        for file in regenerableFiles + userDataFiles {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: file)
        }

        DeviceBackupExclusion.excludeExistingRegenerableFiles(baseURL: tempBase)

        for url in regenerableDirs + regenerableFiles {
            let excluded = try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
            XCTAssertEqual(excluded, true, "Expected regenerable path excluded from backup: \(url.lastPathComponent)")
        }
        for url in userDataFiles {
            let excluded = try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
            XCTAssertNotEqual(excluded, true, "User data must NOT be excluded from backup: \(url.lastPathComponent)")
        }
    }

    // MARK: 6. PlaylistRejectionStore cleanup preserves RecommendationFeedbackStore

    func testPlaylistRejectionPruningRemovesDeletedPlaylistsWithoutTouchingFeedback() throws {
        let suiteName = "shaudi.phase2.rejections.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = PlaylistRejectionStore(defaults: defaults)
        let song = SongIdentity(artist: "Test Artist", title: "Test Song")
        store.reject(song, videoID: "vid12345678", for: "playlist-active")
        store.reject(song, videoID: "vid12345678", for: "playlist-deleted")
        defaults.set(Data("feedback-preserved".utf8), forKey: "shaudi.recommendations.feedback.v1")

        store.pruneOrphanedRejections(keeping: ["playlist-active"])

        XCTAssertTrue(store.isRejected(song, videoID: "vid12345678", for: "playlist-active"))
        XCTAssertFalse(store.isRejected(song, videoID: "vid12345678", for: "playlist-deleted"))
        XCTAssertEqual(
            defaults.data(forKey: "shaudi.recommendations.feedback.v1"),
            Data("feedback-preserved".utf8),
            "Recommendation feedback must never be modified or cleared"
        )
    }

    // MARK: 7. YouTubeResolutionCache removes legacy Caches copy after migration & excludes cache from backup

    func testYouTubeResolutionCacheCleansLegacyFileAfterMigrationAndExcludesFromBackup() async throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ShaudiPhase2YTCache-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempDir) }
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let legacyURL = tempDir.appendingPathComponent("legacy-cache.json")
        let activeURL = tempDir.appendingPathComponent("active-cache.json")

        // Seed legacy cache file using an initial store pointed at legacyURL.
        let legacyStore = PersistentYouTubeResolutionCache(fileURL: legacyURL, legacyFileURL: nil, persistDebounce: .zero)
        let seedIdentity = SongIdentity(artist: "Radiohead", title: "Creep")
        _ = await legacyStore.learn(
            seedIdentity,
            videoID: "XFkzRNyygfk",
            metadata: YouTubeResolutionMetadata(title: "Creep", channel: "Radiohead", thumbnailURL: nil, duration: 237),
            source: .library
        )
        XCTAssertTrue(fm.fileExists(atPath: legacyURL.path))

        // Open migrated store with activeURL + legacyURL -> reads legacy, writes active, deletes legacy!
        let migrated = PersistentYouTubeResolutionCache(fileURL: activeURL, legacyFileURL: legacyURL, persistDebounce: .zero)
        let found = await migrated.result(for: seedIdentity)?.youtubeVideoID
        XCTAssertEqual(found, "XFkzRNyygfk")
        XCTAssertTrue(fm.fileExists(atPath: activeURL.path))
        XCTAssertFalse(fm.fileExists(atPath: legacyURL.path), "Stale legacy Caches copy must be removed after migration")
        XCTAssertEqual(try activeURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    // MARK: 8. Shared network monitor drives RadioConnectivity cleanly without duplicate NWPathMonitor

    func testRadioConnectivityTracksSharedRecommendationNetworkConditions() async {
        RecommendationNetworkConditions.reset()
        let connectivity = RadioConnectivity()
        XCTAssertTrue(connectivity.isOnline)

        RecommendationNetworkConditions.update(route: .unavailable, isExpensive: false, isConstrained: false)
        for _ in 0..<25 where connectivity.isOnline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(connectivity.isOnline)

        RecommendationNetworkConditions.update(route: .cellular, isExpensive: true, isConstrained: false)
        for _ in 0..<25 where !connectivity.isOnline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(connectivity.isOnline)
        RecommendationNetworkConditions.reset()
    }
}
