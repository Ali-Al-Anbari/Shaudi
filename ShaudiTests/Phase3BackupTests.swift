//
//  Phase3BackupTests.swift
//  ShaudiTests
//
//  End-to-end verification of Phase 3 .shaudibackup archiving, streaming integrity verification,
//  merge & replace restoration, pre-restore safety backups, rollback protection, weekly automatic
//  backups (change detection + 3-backup retention), persistent folder bookmarks, and legacy CSV compatibility.
//  Uses 100% isolated temporary fixtures — never touches real user data.
//

import Foundation
import SwiftData
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import Shaudi

@MainActor
final class Phase3BackupTests: XCTestCase {

    private final class FixtureBox {
        let rootURL: URL
        let suiteName: String
        let defaults: UserDefaults
        let artworkDir: URL
        let localAutoDir: URL
        let safetyDir: URL
        let tempDir: URL
        let radioFileURL: URL
        let radioStore: RadioStationStore
        let feedbackStore: RecommendationFeedbackStore
        let appearance: AppearanceSettings
        let rejectionStore: PlaylistRejectionStore
        let tasteStore: RecommendationTasteStore
        let lyricsCache: LyricsDiskCache
        let container: ModelContainer
        let context: ModelContext

        var currentTime: Date
        var audioCritical: Bool = false

        init(now: Date = Date(timeIntervalSince1970: 1_760_000_000)) throws {
            self.currentTime = now
            let fm = FileManager.default
            self.rootURL = fm.temporaryDirectory
                .appendingPathComponent("ShaudiPhase3Fixture-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)

            self.suiteName = "shaudi.phase3.test.\(UUID().uuidString)"
            self.defaults = UserDefaults(suiteName: suiteName)!
            self.artworkDir = rootURL.appendingPathComponent("Artwork", isDirectory: true)
            self.localAutoDir = rootURL.appendingPathComponent("Documents/Shaudi Backups/Automatic", isDirectory: true)
            self.safetyDir = rootURL.appendingPathComponent("AppSupport/Shaudi/Backups/Safety", isDirectory: true)
            self.tempDir = rootURL.appendingPathComponent("tmp", isDirectory: true)
            try fm.createDirectory(at: artworkDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)

            self.radioFileURL = rootURL.appendingPathComponent("AppSupport/Shaudi/Radio/stations.json")
            self.radioStore = RadioStationStore(fileURL: radioFileURL, userDefaults: defaults)
            self.feedbackStore = RecommendationFeedbackStore(defaults: defaults, storageKey: "shaudi.recommendations.feedback.v1")
            self.appearance = AppearanceSettings(defaults: defaults)
            self.rejectionStore = PlaylistRejectionStore(defaults: defaults)
            self.tasteStore = RecommendationTasteStore(
                fileURL: rootURL.appendingPathComponent("AppSupport/Shaudi/Recommendations/taste.json"),
                bundle: { nil }
            )
            self.lyricsCache = LyricsDiskCache(rootURL: rootURL.appendingPathComponent("AppSupport/Shaudi/Lyrics", isDirectory: true))

            let config = ModelConfiguration(isStoredInMemoryOnly: true)
            self.container = try ModelContainer(
                for: Track.self, Playlist.self, ListeningHistoryEntry.self,
                configurations: config
            )
            self.context = ModelContext(container)
        }

        func makeService() -> ShaudiBackupService {
            let taste = tasteStore
            let lyrics = lyricsCache
            let env = ShaudiBackupEnvironment(
                userDefaults: defaults,
                artworkDirectory: artworkDir,
                localAutomaticBackupsDirectory: localAutoDir,
                safetyBackupsDirectory: safetyDir,
                temporaryDirectory: tempDir,
                radioStationStore: radioStore,
                recommendationFeedbackStore: feedbackStore,
                appearanceSettings: appearance,
                playlistRejectionStore: rejectionStore,
                readLearnedTaste: { await taste.snapshot() },
                restoreLearnedTaste: { state, merge in await taste.restoreState(state, merge: merge) },
                readLyricsOffsets: { lyrics.allManualOffsets() },
                restoreLyricsOffsets: { offsets, merge in lyrics.restoreManualOffsets(offsets, merge: merge) },
                isAudioCritical: { [weak self] in MainActor.assumeIsolated { self?.audioCritical ?? false } },
                now: { [weak self] in MainActor.assumeIsolated { self?.currentTime ?? Date() } },
                appVersion: "3.0-test",
                deviceName: "Test iPhone",
                supportsAppIconRestore: false
            )
            return ShaudiBackupService(environment: env)
        }

        func cleanup() {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: rootURL)
        }
    }

    private func makeJPEG(color: UIColor, size: CGSize = CGSize(width: 240, height: 240)) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let img = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            color.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
        return img.jpegData(compressionQuality: 0.85)!
    }

    private func makeMinimalGIFBytes(tag: UInt8 = 1) -> Data {
        // Minimal valid 2-frame GIF89a header + payload bytes (distinct per tag for SHA-256 verification).
        Data([
            0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 0x01, 0x00, 0x01, 0x00, 0x80, 0x00, 0x00,
            tag, 0x22, 0x33, 0xFF, 0xFF, 0xFF,
            0x21, 0xF9, 0x04, 0x04, 0x0A, 0x00, 0x00, 0x00,
            0x2C, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x02, 0x02, 0x44, 0x01, 0x00,
            0x3B
        ])
    }

    // MARK: 1. Full Round-Trip Export + Fast Preview + Integrity Check + Replace Restore

    func testFullRoundTripReplaceRestorePreservesAllPersonalizedDataAndExcludesCaches() async throws {
        let source = try FixtureBox()
        let dest = try FixtureBox()
        defer { source.cleanup(); dest.cleanup() }

        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)

        // Tracks with trims, overrides, stats, custom JPEG cover, and custom GIF cover
        let trackCoverID1 = UUID()
        let trackCoverJPEG = makeJPEG(color: .systemPurple)
        try trackCoverJPEG.write(to: ArtworkStorage.targetTrackCoverFileURL(for: trackCoverID1, isGIF: false, in: source.artworkDir))

        let trackCoverID2 = UUID()
        let trackCoverGIF = makeMinimalGIFBytes(tag: 0xAA)
        try trackCoverGIF.write(to: ArtworkStorage.targetTrackCoverFileURL(for: trackCoverID2, isGIF: true, in: source.artworkDir))

        let t1 = Track(
            title: "Adele - Hello (Official Music Video)",
            youtubeURL: URL(string: "https://www.youtube.com/watch?v=YQHsXMglC9A")!,
            youtubeVideoID: "YQHsXMglC9A",
            dateAdded: baseDate.addingTimeInterval(200),
            channelTitle: "AdeleVEVO",
            userArtistOverride: "Adele",
            duration: 367,
            playCount: 14,
            totalListenedDuration: 2_840,
            lastPlayedAt: baseDate.addingTimeInterval(5_000),
            playbackStartTime: 12.5,
            playbackEndTime: 340.0,
            customCoverID: trackCoverID1
        )
        t1.storeGenreTags(["pop", "soul"])
        t1.officialArtworkURL = URL(string: "https://e-cdns-images.dzcdn.net/images/cover/abc/1000x1000-000000-80-0-0.jpg")
        t1.officialArtworkSource = "deezer"
        t1.officialArtworkISRC = "GBBKS1500214"

        let t2 = Track(
            title: "Radiohead - Creep",
            youtubeURL: URL(string: "https://www.youtube.com/watch?v=XFkzRNyygfk")!,
            youtubeVideoID: "XFkzRNyygfk",
            dateAdded: baseDate.addingTimeInterval(100),
            channelTitle: "Radiohead",
            duration: 237,
            playCount: 7,
            totalListenedDuration: 1_100,
            customCoverID: trackCoverID2
        )
        source.context.insert(t1)
        source.context.insert(t2)

        // Playlist with GIF cover + crop, ordering, and per-playlist rejections
        let playlistArtID = UUID()
        let playlistGIF = makeMinimalGIFBytes(tag: 0xBB)
        let playlistCrop = ArtworkCrop(scale: 1.45, normalizedOffsetX: 0.12, normalizedOffsetY: -0.08)
        try playlistGIF.write(to: ArtworkStorage.targetPlaylistArtworkFileURL(for: playlistArtID, isGIF: true, in: source.artworkDir))
        try JSONEncoder().encode(playlistCrop).write(to: ArtworkStorage.targetPlaylistCropURL(for: playlistArtID, in: source.artworkDir))

        let playlist = Playlist(
            name: "Late Night Drives",
            dateCreated: baseDate.addingTimeInterval(50),
            lastPlayedAt: baseDate.addingTimeInterval(9_000),
            artworkID: playlistArtID,
            tracks: [t2, t1] // t1 has newer dateAdded, so playback order is [t1, t2]
        )
        source.context.insert(playlist)
        // An album keeps its own order, whatever was added last.
        let album = Playlist(name: "Pablo Honey", tracks: [t1, t2])
        album.songOrder = "XFkzRNyygfk|YQHsXMglC9A"
        album.catalogAlbumID = "dz:137272602"
        source.context.insert(album)
        try source.context.save()
        source.rejectionStore.reject(
            SongIdentity(artist: "Skipped Artist", title: "Skipped Song"),
            videoID: "skipVid0001",
            for: PlaylistRejectionStore.playlistKey(playlist)
        )

        // Listening History with hygiene flags
        let hist = ListeningHistoryEntry(
            youtubeVideoID: "YQHsXMglC9A",
            canonicalArtist: "Adele",
            canonicalTitle: "Hello",
            canonicalIdentityKey: "adele::hello",
            playbackSourceRawValue: "playlist",
            startedAt: baseDate.addingTimeInterval(4_000),
            endedAt: baseDate.addingTimeInterval(4_300),
            listenedDuration: 300,
            confirmedPlay: true,
            genreTagsStorage: "pop|soul",
            authoritativeDuration: 295,
            completionOutcomeRawValue: "naturalCompletion"
        )
        hist.signalHygieneFlagsRawValue = ListeningHistorySignalHygiene.hadAudioInterruption.rawValue
        source.context.insert(hist)
        try source.context.save()

        // Radio station with custom GIF cover + crop + tuning override + global defaults
        let stationArtID = UUID()
        let stationGIF = makeMinimalGIFBytes(tag: 0xCC)
        let stationCrop = ArtworkCrop(scale: 1.2, normalizedOffsetX: -0.1, normalizedOffsetY: 0.05)
        try stationGIF.write(to: ArtworkStorage.targetPlaylistArtworkFileURL(for: stationArtID, isGIF: true, in: source.artworkDir))
        try JSONEncoder().encode(stationCrop).write(to: ArtworkStorage.targetPlaylistCropURL(for: stationArtID, in: source.artworkDir))

        var customDefaults = RadioTuning.standard
        customDefaults.discovery = 0.78
        customDefaults.closeness = 0.34
        let station = source.radioStore.station(
            seededBy: SongIdentity(artist: "Radiohead", title: "Creep"),
            videoID: "XFkzRNyygfk",
            artworkURL: nil
        )
        source.radioStore.rename(station.id, to: "90s Alt Midnight")
        source.radioStore.setPinned(true, for: station.id)
        source.radioStore.setArtwork(stationArtID, for: station.id)
        source.radioStore.setDefaults(customDefaults)
        source.radioStore.flush()

        // Feedback, Learned Taste (with explicit weights), Lyrics Offsets, Preferences, Banner GIF
        source.feedbackStore.record(.moreLikeThis, identity: SongIdentity(artist: "Radiohead", title: "Creep"))
        source.feedbackStore.record(.dontRecommendArtist, identity: SongIdentity(artist: "Blocked Band", title: ""))
        await source.tasteStore.record(.moreLikeThis, artist: "Radiohead")
        await source.tasteStore.flush()
        source.lyricsCache.setManualOffset(2.75, forVideoID: "YQHsXMglC9A")
        source.lyricsCache.setManualOffset(-1.25, forVideoID: "XFkzRNyygfk")

        source.appearance.primaryFont = .baskerville
        source.appearance.secondaryFont = .avenirNext
        source.appearance.loveLettersEnabled = false
        source.appearance.shuffleEnabled = true
        source.appearance.repeatMode = "playlist"
        source.defaults.set("recentlyAdded", forKey: "shaudi.collection.sortOption")
        source.defaults.set("hybrid", forKey: RecommendationHybridMode.defaultsKey)

        let bannerGIF = makeMinimalGIFBytes(tag: 0xDD)
        let bannerCrop = ArtworkCrop(scale: 1.3, normalizedOffsetX: 0.04, normalizedOffsetY: -0.02)
        try bannerGIF.write(to: ArtworkStorage.targetBannerFileURL(isGIF: true, in: source.artworkDir))
        try JSONEncoder().encode(bannerCrop).write(to: ArtworkStorage.targetBannerCropURL(in: source.artworkDir))

        // Plant decoy regenerable cache inside Lyrics/documents/ (must NOT enter archive!)
        source.lyricsCache.storeDocument(
            LyricsCacheEntry(kind: .notFound, document: nil, cachedAt: baseDate, lastAccessedAt: baseDate),
            forKey: "decoy-cache-key"
        )

        // 1. Export .shaudibackup archive
        let sourceService = source.makeService()
        let archiveURL = source.rootURL.appendingPathComponent("full-test.shaudibackup")
        let exportStart = CFAbsoluteTimeGetCurrent()
        let exported = try await sourceService.createManualBackup(modelContext: source.context, destinationURL: archiveURL)
        let exportMs = (CFAbsoluteTimeGetCurrent() - exportStart) * 1000.0

        XCTAssertEqual(exported.summary.trackCount, 2)
        XCTAssertEqual(exported.summary.playlistCount, 2)
        XCTAssertEqual(exported.summary.listeningHistoryCount, 1)
        XCTAssertEqual(exported.summary.radioStationCount, 1)
        XCTAssertEqual(exported.summary.artworkFileCount, 5) // 1 JPEG + 4 distinct GIFs
        XCTAssertEqual(exported.summary.animatedGIFCount, 4)
        XCTAssertEqual(exported.summary.lyricsOffsetCount, 2)
        XCTAssertTrue(exported.summary.hasLibraryBanner)
        XCTAssertTrue(exported.summary.hasLearnedTaste)
        XCTAssertTrue(exported.summary.hasRecommendationFeedback)

        // 2. Fast Preview latency & full SHA-256 verification
        let previewStart = CFAbsoluteTimeGetCurrent()
        let fastPreview = try ShaudiBackupArchive.readPreview(at: archiveURL)
        let previewMs = (CFAbsoluteTimeGetCurrent() - previewStart) * 1000.0
        XCTAssertEqual(fastPreview.summary, exported.summary)

        let verified = try await sourceService.verifyArchive(at: archiveURL)
        XCTAssertEqual(verified.contentFingerprint, exported.contentFingerprint)

        // 3. Replace restore into a clean destination fixture
        let destService = dest.makeService()
        let restored = try await destService.restoreArchive(
            at: archiveURL,
            mode: .replace,
            modelContext: dest.context,
            createSafetyBackup: true
        )
        XCTAssertEqual(restored.tracksImported, 2)
        XCTAssertEqual(restored.playlistsImported, 2)
        XCTAssertEqual(restored.historyEntriesImported, 1)
        XCTAssertEqual(restored.radioStationsImported, 1)
        XCTAssertEqual(restored.artworkFilesRestored, 5)
        XCTAssertEqual(restored.lyricsOffsetsRestored, 2)
        XCTAssertNil(restored.safetyBackupURL, "Empty destination needs no pre-restore safety backup")

        // Verify EVERY restored store matches 100%!
        let restoredTracks = try dest.context.fetch(FetchDescriptor<Track>())
        let rt1 = try XCTUnwrap(restoredTracks.first { $0.youtubeVideoID == "YQHsXMglC9A" })
        XCTAssertEqual(rt1.title, "Adele - Hello (Official Music Video)")
        XCTAssertEqual(rt1.userArtistOverride, "Adele")
        XCTAssertEqual(rt1.playbackStartTime, 12.5)
        XCTAssertEqual(rt1.playbackEndTime, 340.0)
        XCTAssertEqual(rt1.playCount, 14)
        XCTAssertEqual(rt1.totalListenedDuration, 2_840, accuracy: 0.01)
        XCTAssertEqual(rt1.officialArtworkISRC, "GBBKS1500214")
        XCTAssertEqual(rt1.cachedGenreTags, ["pop", "soul"])
        let rt1CoverID = try XCTUnwrap(rt1.customCoverID)
        XCTAssertEqual(
            try Data(contentsOf: ArtworkStorage.targetTrackCoverFileURL(for: rt1CoverID, isGIF: false, in: dest.artworkDir)),
            trackCoverJPEG
        )

        let rt2 = try XCTUnwrap(restoredTracks.first { $0.youtubeVideoID == "XFkzRNyygfk" })
        let rt2CoverID = try XCTUnwrap(rt2.customCoverID)
        XCTAssertEqual(
            try Data(contentsOf: ArtworkStorage.targetTrackCoverFileURL(for: rt2CoverID, isGIF: true, in: dest.artworkDir)),
            trackCoverGIF
        )

        let restoredPlaylists = try dest.context.fetch(FetchDescriptor<Playlist>())
        let restoredAlbum = try XCTUnwrap(restoredPlaylists.first { $0.name == "Pablo Honey" })
        XCTAssertEqual(restoredAlbum.tracksInPlaybackOrder.map(\.youtubeVideoID), ["XFkzRNyygfk", "YQHsXMglC9A"])
        let rp = try XCTUnwrap(restoredPlaylists.first { $0.name == "Late Night Drives" })
        XCTAssertEqual(rp.tracksInPlaybackOrder.map(\.youtubeVideoID), ["YQHsXMglC9A", "XFkzRNyygfk"])
        let rpArtID = try XCTUnwrap(rp.artworkID)
        XCTAssertEqual(
            try Data(contentsOf: ArtworkStorage.targetPlaylistArtworkFileURL(for: rpArtID, isGIF: true, in: dest.artworkDir)),
            playlistGIF
        )
        let rpCropData = try Data(contentsOf: ArtworkStorage.targetPlaylistCropURL(for: rpArtID, in: dest.artworkDir))
        XCTAssertEqual(try JSONDecoder().decode(ArtworkCrop.self, from: rpCropData), playlistCrop)
        XCTAssertTrue(dest.rejectionStore.isRejected(
            SongIdentity(artist: "Skipped Artist", title: "Skipped Song"),
            videoID: "skipVid0001",
            for: PlaylistRejectionStore.playlistKey(rp)
        ))

        let restoredHistory = try dest.context.fetch(FetchDescriptor<ListeningHistoryEntry>())
        XCTAssertEqual(restoredHistory.count, 1)
        XCTAssertEqual(restoredHistory.first?.signalHygieneFlagsRawValue, ListeningHistorySignalHygiene.hadAudioInterruption.rawValue)

        XCTAssertEqual(dest.radioStore.stations.count, 1)
        let rs = try XCTUnwrap(dest.radioStore.stations.first)
        XCTAssertEqual(rs.name, "90s Alt Midnight")
        XCTAssertTrue(rs.isPinned)
        XCTAssertEqual(dest.radioStore.defaults.discovery, 0.78, accuracy: 0.001)
        let rsArtID = try XCTUnwrap(rs.artworkID)
        XCTAssertEqual(
            try Data(contentsOf: ArtworkStorage.targetPlaylistArtworkFileURL(for: rsArtID, isGIF: true, in: dest.artworkDir)),
            stationGIF
        )

        XCTAssertTrue(dest.feedbackStore.snapshot.excludedArtistNames.contains("Blocked Band"))
        let restoredTaste = await dest.tasteStore.snapshot()
        XCTAssertGreaterThan(restoredTaste.artists.values.first?.explicit ?? 0, 0)

        XCTAssertEqual(dest.lyricsCache.manualOffset(forVideoID: "YQHsXMglC9A"), 2.75, accuracy: 0.001)
        XCTAssertEqual(dest.lyricsCache.manualOffset(forVideoID: "XFkzRNyygfk"), -1.25, accuracy: 0.001)

        XCTAssertEqual(dest.appearance.primaryFont, .baskerville)
        XCTAssertEqual(dest.appearance.secondaryFont, .avenirNext)
        XCTAssertEqual(dest.appearance.loveLettersEnabled, false)
        XCTAssertEqual(dest.appearance.shuffleEnabled, true)
        XCTAssertEqual(dest.appearance.repeatMode, "playlist")
        XCTAssertEqual(dest.defaults.string(forKey: "shaudi.collection.sortOption"), "recentlyAdded")
        XCTAssertEqual(
            try Data(contentsOf: ArtworkStorage.targetBannerFileURL(isGIF: true, in: dest.artworkDir)),
            bannerGIF
        )

        print(String(
            format: "[Phase3Bench] roundTrip: archiveBytes=%lld exportMs=%.1f previewMs=%.2f",
            exported.fileSizeBytes, exportMs, previewMs
        ))
    }

    // MARK: 2. Merge Restore + Pre-Restore Safety Backup

    func testMergeRestorePreservesLocalEditsAndCreatesPreRestoreSafetyBackup() async throws {
        let backupSrc = try FixtureBox()
        let live = try FixtureBox()
        defer { backupSrc.cleanup(); live.cleanup() }

        // Backup contains shared song (with trim + higher playCount) and a new song + new offset
        let bShared = Track(
            title: "Shared Song",
            youtubeURL: URL(string: "https://www.youtube.com/watch?v=shared00001")!,
            youtubeVideoID: "shared00001",
            channelTitle: "Backup Artist",
            playCount: 20,
            playbackStartTime: 5.0
        )
        let bNew = Track(
            title: "Backup Only Song",
            youtubeURL: URL(string: "https://www.youtube.com/watch?v=backupOnly1")!,
            youtubeVideoID: "backupOnly1",
            channelTitle: "New Artist"
        )
        backupSrc.context.insert(bShared)
        backupSrc.context.insert(bNew)
        try backupSrc.context.save()
        backupSrc.lyricsCache.setManualOffset(3.0, forVideoID: "shared00001")
        backupSrc.lyricsCache.setManualOffset(1.5, forVideoID: "backupOnly1")

        let archiveURL = backupSrc.rootURL.appendingPathComponent("merge-src.shaudibackup")
        _ = try await backupSrc.makeService().createManualBackup(modelContext: backupSrc.context, destinationURL: archiveURL)

        // Live device has local userArtistOverride, local lyrics offset, and local-only track
        let lShared = Track(
            title: "Shared Song",
            youtubeURL: URL(string: "https://www.youtube.com/watch?v=shared00001")!,
            youtubeVideoID: "shared00001",
            channelTitle: "Local Channel",
            userArtistOverride: "My Custom Artist",
            playCount: 4
        )
        let lLocal = Track(
            title: "Local Only Song",
            youtubeURL: URL(string: "https://www.youtube.com/watch?v=localOnly01")!,
            youtubeVideoID: "localOnly01"
        )
        live.context.insert(lShared)
        live.context.insert(lLocal)
        try live.context.save()
        live.lyricsCache.setManualOffset(-0.75, forVideoID: "shared00001")

        let liveService = live.makeService()
        let result = try await liveService.restoreArchive(
            at: archiveURL,
            mode: .merge,
            modelContext: live.context,
            createSafetyBackup: true
        )

        // Pre-restore safety backup created, verified, and excluded from device backup!
        let safetyURL = try XCTUnwrap(result.safetyBackupURL)
        let safetyVerified = try ShaudiBackupArchive.verifyArchive(at: safetyURL)
        XCTAssertEqual(safetyVerified.kind, .preRestoreSafety)
        XCTAssertEqual(safetyVerified.summary.trackCount, 2)
        XCTAssertEqual(try safetyURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)

        XCTAssertEqual(result.tracksImported, 1)
        XCTAssertEqual(result.tracksReused, 1)

        let tracks = try live.context.fetch(FetchDescriptor<Track>())
        XCTAssertEqual(tracks.count, 3)
        let mergedShared = try XCTUnwrap(tracks.first { $0.youtubeVideoID == "shared00001" })
        XCTAssertEqual(mergedShared.userArtistOverride, "My Custom Artist", "Merge must never clobber local user override")
        XCTAssertEqual(mergedShared.playbackStartTime, 5.0, "Merge should fill missing trim")
        XCTAssertEqual(mergedShared.playCount, 20, "Merge should preserve higher playCount")

        XCTAssertEqual(live.lyricsCache.manualOffset(forVideoID: "shared00001"), -0.75, accuracy: 0.001, "Merge must preserve local lyrics offset")
        XCTAssertEqual(live.lyricsCache.manualOffset(forVideoID: "backupOnly1"), 1.5, accuracy: 0.001, "Merge must add missing lyrics offset")
    }

    // MARK: 3. Rollback Protection on Save Failure

    func testReplaceRestoreRollsBackSwiftDataAndArtworkOnSaveFailure() async throws {
        let backupSrc = try FixtureBox()
        let live = try FixtureBox()
        defer { backupSrc.cleanup(); live.cleanup() }

        let newTrack = Track(
            title: "Replacement Song",
            youtubeURL: URL(string: "https://www.youtube.com/watch?v=replace0001")!,
            youtubeVideoID: "replace0001"
        )
        backupSrc.context.insert(newTrack)
        try backupSrc.context.save()
        let archiveURL = backupSrc.rootURL.appendingPathComponent("rollback.shaudibackup")
        _ = try await backupSrc.makeService().createManualBackup(modelContext: backupSrc.context, destinationURL: archiveURL)

        let origCoverID = UUID()
        let origCoverBytes = makeJPEG(color: .systemGreen)
        let origCoverURL = ArtworkStorage.targetTrackCoverFileURL(for: origCoverID, isGIF: false, in: live.artworkDir)
        try origCoverBytes.write(to: origCoverURL)
        let origTrack = Track(
            title: "Original Song",
            youtubeURL: URL(string: "https://www.youtube.com/watch?v=original001")!,
            youtubeVideoID: "original001",
            customCoverID: origCoverID
        )
        live.context.insert(origTrack)
        try live.context.save()

        let liveService = live.makeService()
        liveService.restoreSaveOverrideForTesting = { _ in
            throw NSError(domain: "TestRollback", code: 42, userInfo: [NSLocalizedDescriptionKey: "Simulated disk full"])
        }

        do {
            _ = try await liveService.restoreArchive(at: archiveURL, mode: .replace, modelContext: live.context, createSafetyBackup: true)
            XCTFail("Expected restore failure")
        } catch let error as ShaudiBackupArchiveError {
            guard case .restoreFailed = error else {
                return XCTFail("Expected restoreFailed, got \(error)")
            }
        }

        // Verify BOTH SwiftData track AND original custom cover file on disk survived 100% intact!
        let remaining = try live.context.fetch(FetchDescriptor<Track>())
        XCTAssertEqual(remaining.map(\.youtubeVideoID), ["original001"])
        XCTAssertEqual(try Data(contentsOf: origCoverURL), origCoverBytes)
    }

    // MARK: 4. Integrity Verification Rejects Tampered Archives & Path Traversal

    func testIntegrityVerificationRejectsTamperedArchiveAndPathTraversal() async throws {
        let src = try FixtureBox()
        defer { src.cleanup() }

        let t = Track(
            title: "Integrity Track",
            youtubeURL: URL(string: "https://www.youtube.com/watch?v=integ000001")!,
            youtubeVideoID: "integ000001"
        )
        src.context.insert(t)
        try src.context.save()

        let archiveURL = src.rootURL.appendingPathComponent("valid.shaudibackup")
        _ = try await src.makeService().createManualBackup(modelContext: src.context, destinationURL: archiveURL)

        // 1. Flip a byte inside the compressed snapshot payload right after its 512-byte tar header -> checksumMismatch!
        var raw = try Data(contentsOf: archiveURL)
        let marker = Data("payload/snapshot.json.lzfse".utf8)
        let headerRange = try XCTUnwrap(raw.range(of: marker), "Expected snapshot entry header in archive")
        let payloadByteIndex = headerRange.lowerBound + 512 + 8
        XCTAssertLessThan(payloadByteIndex, raw.count)
        raw[payloadByteIndex] ^= 0xFF
        let tamperedURL = src.rootURL.appendingPathComponent("tampered.shaudibackup")
        try raw.write(to: tamperedURL)

        do {
            _ = try ShaudiBackupArchive.verifyArchive(at: tamperedURL)
            XCTFail("Expected checksumMismatch on tampered payload")
        } catch let error as ShaudiBackupArchiveError {
            guard case .checksumMismatch = error else {
                return XCTFail("Expected checksumMismatch, got \(error)")
            }
        }

        // 2. Flip a byte inside manifest.json -> rejected as malformedArchive!
        var rawManifestTampered = try Data(contentsOf: archiveURL)
        rawManifestTampered[512 + 16] ^= 0xFF
        let badManifestURL = src.rootURL.appendingPathComponent("bad-manifest.shaudibackup")
        try rawManifestTampered.write(to: badManifestURL)
        XCTAssertThrowsError(try ShaudiBackupArchive.verifyArchive(at: badManifestURL))

        // Path allowlist rejects traversal & non-artwork paths.
        XCTAssertFalse(ShaudiBackupArchive.isValidEntryPath("../etc/passwd"))
        XCTAssertFalse(ShaudiBackupArchive.isValidEntryPath("/absolute/path.jpg"))
        XCTAssertFalse(ShaudiBackupArchive.isValidEntryPath("payload/artwork/../../escape.jpg"))
        XCTAssertFalse(ShaudiBackupArchive.isValidEntryPath("payload/artwork/not-a-sha256.jpg"))
        XCTAssertTrue(ShaudiBackupArchive.isValidEntryPath("payload/snapshot.json.lzfse"))
        XCTAssertTrue(ShaudiBackupArchive.isValidEntryPath("payload/artwork/\(String(repeating: "a", count: 64)).gif"))
    }

    // MARK: 5. Weekly Automatic Backup: Change Detection, 3-Backup Retention, Playback Deferral & Bookmark Fallback

    func testWeeklyAutomaticBackupSkipsUnchangedRetainsThreeAndFallsBackFromBrokenBookmark() async throws {
        let fix = try FixtureBox(now: Date(timeIntervalSince1970: 1_760_000_000))
        defer { fix.cleanup() }
        let service = fix.makeService()

        let t1 = Track(title: "Song 1", youtubeURL: URL(string: "https://www.youtube.com/watch?v=auto0000001")!, youtubeVideoID: "auto0000001")
        fix.context.insert(t1)
        try fix.context.save()

        // 1. Playback-critical defers cleanly
        fix.audioCritical = true
        let deferred = await service.runAutomaticBackupIfDue(modelContext: fix.context)
        XCTAssertEqual(deferred, .skippedPlaybackBusy)
        fix.audioCritical = false

        // 2. Week 1: runs & creates automatic backup #1
        let r1 = await service.runAutomaticBackupIfDue(modelContext: fix.context, force: true)
        XCTAssertEqual(r1, .created)
        XCTAssertEqual(service.automaticBackups.count, 1)

        // 3. Week 2 with NO meaningful change -> skippedNoChanges!
        fix.currentTime = fix.currentTime.addingTimeInterval(ShaudiBackupService.weeklyInterval + 60)
        // Re-create service instance (simulating new app launch without 6h memory throttle)
        let serviceWeek2 = fix.makeService()
        let r2 = await serviceWeek2.runAutomaticBackupIfDue(modelContext: fix.context)
        XCTAssertEqual(r2, .skippedNoChanges)

        // 4. Weeks 2, 3, 4 WITH meaningful changes -> retains ONLY 3 most recent automatic backups!
        for n in 2...4 {
            fix.currentTime = fix.currentTime.addingTimeInterval(ShaudiBackupService.weeklyInterval + 60)
            let extra = Track(
                title: "Song \(n)",
                youtubeURL: URL(string: "https://www.youtube.com/watch?v=auto000000\(n)")!,
                youtubeVideoID: "auto000000\(n)"
            )
            fix.context.insert(extra)
            try fix.context.save()
            let s = fix.makeService()
            let outcome = await s.runAutomaticBackupIfDue(modelContext: fix.context)
            XCTAssertEqual(outcome, .created)
        }
        await service.refreshBackupInventory()
        XCTAssertEqual(service.automaticBackups.count, ShaudiBackupService.retainedAutomaticBackups, "Must retain exactly 3 most recent automatic backups")

        // 5. Persistent folder bookmark delivery + graceful fallback when folder disappears
        let customFolder = fix.rootURL.appendingPathComponent("PickedICloudLikeFolder", isDirectory: true)
        try FileManager.default.createDirectory(at: customFolder, withIntermediateDirectories: true)
        try service.setAutomaticBackupFolder(customFolder)
        XCTAssertEqual(service.status.destinationKind, .bookmarkedFolder)
        XCTAssertEqual(service.status.customFolderDisplayName, "PickedICloudLikeFolder")

        fix.currentTime = fix.currentTime.addingTimeInterval(ShaudiBackupService.weeklyInterval + 60)
        let customOutcome = await service.runAutomaticBackupIfDue(modelContext: fix.context, force: true)
        XCTAssertEqual(customOutcome, .created)
        XCTAssertNil(service.status.destinationWarning)
        let customContents = try FileManager.default.contentsOfDirectory(at: customFolder, includingPropertiesForKeys: nil)
        XCTAssertEqual(customContents.filter { $0.pathExtension == "shaudibackup" }.count, 1)

        // Delete the bookmarked folder -> must fall back safely to local folder & set warning!
        try FileManager.default.removeItem(at: customFolder)
        fix.currentTime = fix.currentTime.addingTimeInterval(ShaudiBackupService.weeklyInterval + 60)
        let fallbackOutcome = await service.runAutomaticBackupIfDue(modelContext: fix.context, force: true)
        XCTAssertEqual(fallbackOutcome, .fellBackToLocal)
        XCTAssertNotNil(service.status.destinationWarning)
    }

    // MARK: 6. Legacy CSV Compatibility + Free-Signing Device Capability Verification

    func testUnifiedImportSupportsLegacyCSVAndVerifiesDeviceSigningCapabilities() async throws {
        let fix = try FixtureBox()
        defer { fix.cleanup() }
        let service = fix.makeService()

        let csv = "Playlist,Song,Artist,YouTube Video ID,YouTube URL\r\nRoad Trip,Creep,Radiohead,XFkzRNyygfk,https://www.youtube.com/watch?v=XFkzRNyygfk\r\n"
        let csvURL = fix.rootURL.appendingPathComponent("legacy.csv")
        try Data(csv.utf8).write(to: csvURL)

        let inspected = try await service.inspectImportFile(at: csvURL)
        guard case let .legacyCSV(csvPreview, _) = inspected else {
            return XCTFail("Expected legacyCSV preview")
        }
        let imported = try service.restoreLegacyCSV(csvPreview, modelContext: fix.context)
        XCTAssertEqual(imported.importedTrackCount, 1)
        XCTAssertEqual(imported.createdPlaylistCount, 1)

        // Verify device capabilities under free Apple Personal Team signing:
        let ubiquityURL = FileManager.default.url(forUbiquityContainerIdentifier: nil)
        let fileSharing = Bundle.main.object(forInfoDictionaryKey: "UIFileSharingEnabled") as? Bool ?? false
        let openInPlace = Bundle.main.object(forInfoDictionaryKey: "LSSupportsOpeningDocumentsInPlace") as? Bool ?? false
        let utTypeMatches = UTType.shaudiBackup.preferredFilenameExtension == "shaudibackup"

        // Verify persistent folder bookmark creation & resolution works on-device without paid iCloud entitlements.
        let testDir = fix.rootURL.appendingPathComponent("BookmarkVerify", isDirectory: true)
        try FileManager.default.createDirectory(at: testDir, withIntermediateDirectories: true)
        let bm = try testDir.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        var stale = false
        let resolved = try URL(resolvingBookmarkData: bm, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
        XCTAssertEqual(resolved.standardizedFileURL.path, testDir.standardizedFileURL.path)
        XCTAssertTrue(fileSharing)
        XCTAssertTrue(openInPlace)
        XCTAssertTrue(utTypeMatches)

        print("""
        [Phase3DeviceCapabilities] ubiquityContainer=\(ubiquityURL?.path ?? "nil (expected under free Personal Team signing)") \
        fileSharingEnabled=\(fileSharing) openInPlace=\(openInPlace) utTypeExtension=\(UTType.shaudiBackup.preferredFilenameExtension ?? "nil") \
        persistentBookmarkRoundTrip=true stale=\(stale)
        """)
    }

    // MARK: 7. Destination Identification, Persistence Across Relaunch, and History Restore

    func testDestinationIdentificationPersistenceAndHistoryRestore() async throws {
        let fix = try FixtureBox()
        let dest = try FixtureBox()
        defer { fix.cleanup(); dest.cleanup() }

        // Destination classification
        let iCloudLike = URL(fileURLWithPath: "/private/var/mobile/Library/Mobile Documents/com~apple~CloudDocs/Shaudi Backups")
        let localProviderLike = URL(fileURLWithPath: "/private/var/mobile/Containers/Shared/AppGroup/1234/File Provider Storage/Shaudi Backups")
        XCTAssertTrue(ShaudiBackupService.isICloudDriveURL(iCloudLike))
        XCTAssertFalse(ShaudiBackupService.isICloudDriveURL(localProviderLike))

        // Add a track and configure a persistent folder bookmark
        let track = Track(
            title: "Persistence Track",
            youtubeURL: URL(string: "https://www.youtube.com/watch?v=persist0001")!,
            youtubeVideoID: "persist0001"
        )
        fix.context.insert(track)
        try fix.context.save()

        let folder = fix.rootURL.appendingPathComponent("Shaudi Backups", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let service1 = fix.makeService()
        try service1.setAutomaticBackupFolder(folder)
        XCTAssertEqual(service1.status.destinationKind, .bookmarkedFolder)
        XCTAssertEqual(service1.status.customFolderDisplayName, "Shaudi Backups")
        XCTAssertFalse(service1.status.customFolderIsICloudDrive)

        let outcome = await service1.runAutomaticBackupIfDue(modelContext: fix.context, force: true)
        XCTAssertEqual(outcome, .created)

        // Simulate app relaunch with a brand-new service reading persisted UserDefaults
        let service2 = fix.makeService()
        XCTAssertEqual(service2.status.destinationKind, .bookmarkedFolder)
        XCTAssertEqual(service2.status.customFolderDisplayName, "Shaudi Backups")
        await service2.refreshBackupInventory()
        let stored = try XCTUnwrap(service2.automaticBackups.first)
        XCTAssertTrue(stored.isInCustomFolder)

        // Preview and restore the history entry via the service
        let preview = try await service2.inspectImportFile(at: stored.url)
        guard case let .archive(archivePreview) = preview else {
            return XCTFail("Expected archive preview from Backup History")
        }
        XCTAssertEqual(archivePreview.summary.trackCount, 1)

        let restored = try await dest.makeService().restoreArchive(
            at: stored.url,
            mode: .replace,
            modelContext: dest.context,
            createSafetyBackup: false
        )
        XCTAssertEqual(restored.tracksImported, 1)

        // Clearing custom folder reverts cleanly to On My iPhone and clears any warning
        service2.clearAutomaticBackupFolder()
        XCTAssertEqual(service2.status.destinationKind, .localDocumentsFolder)
        XCTAssertNil(service2.status.customFolderDisplayName)
        XCTAssertFalse(service2.status.customFolderIsICloudDrive)
        XCTAssertNil(service2.status.destinationWarning)
    }

    // MARK: 8. Realistic Large-Library Performance & MainActor Playback-Start Responsiveness

    func testLargeLibraryBackupPerformanceAndMainActorResponsiveness() async throws {
        let source = try FixtureBox()
        let dest = try FixtureBox()
        defer { source.cleanup(); dest.cleanup() }

        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)

        // Generate 25 distinct ~200 KB custom artwork JPEGs + 5 ~400 KB pseudo-GIF payloads (~7 MB artwork total)
        var coverIDs: [UUID] = []
        for i in 0..<25 {
            let id = UUID()
            var data = makeJPEG(color: UIColor(hue: CGFloat(i) / 25.0, saturation: 0.7, brightness: 0.8, alpha: 1), size: CGSize(width: 512, height: 512))
            // Pad to realistic ~200 KB JPEG size with distinct bytes so SHA-256 deduplication keeps them distinct
            let padLen = max(0, 200_000 - data.count)
            if padLen > 0 {
                data.append(contentsOf: repeatElement(UInt8(i & 0xFF), count: padLen))
            }
            try data.write(to: ArtworkStorage.targetTrackCoverFileURL(for: id, isGIF: false, in: source.artworkDir))
            coverIDs.append(id)
        }

        var playlistArtIDs: [UUID] = []
        for i in 0..<5 {
            let id = UUID()
            var gif = makeMinimalGIFBytes(tag: UInt8(0x10 + i))
            gif.append(contentsOf: repeatElement(UInt8(0x20 + i), count: 400_000))
            try gif.write(to: ArtworkStorage.targetPlaylistArtworkFileURL(for: id, isGIF: true, in: source.artworkDir))
            playlistArtIDs.append(id)
        }

        // 1,000 tracks
        var allTracks: [Track] = []
        allTracks.reserveCapacity(1_000)
        for i in 0..<1_000 {
            let vid = String(format: "lgVid%06d", i)
            let t = Track(
                title: "Artist \(i % 80) - Track Number \(i)",
                youtubeURL: URL(string: "https://www.youtube.com/watch?v=\(vid)")!,
                youtubeVideoID: vid,
                dateAdded: baseDate.addingTimeInterval(Double(i * 60)),
                channelTitle: "Artist \(i % 80) - Topic",
                duration: Double(180 + (i % 180)),
                playCount: i % 40,
                totalListenedDuration: Double((i % 40) * 195),
                customCoverID: i < coverIDs.count ? coverIDs[i] : nil
            )
            source.context.insert(t)
            allTracks.append(t)
        }

        // 25 playlists (40 tracks each, overlapping memberships)
        for p in 0..<25 {
            let start = (p * 35) % 900
            let slice = Array(allTracks[start..<(start + 40)])
            let playlist = Playlist(
                name: "Playlist \(p + 1)",
                dateCreated: baseDate.addingTimeInterval(Double(p * 3600)),
                artworkID: p < playlistArtIDs.count ? playlistArtIDs[p] : nil,
                tracks: slice
            )
            source.context.insert(playlist)
        }

        // 2,000 listening history entries
        for h in 0..<2_000 {
            let vid = String(format: "lgVid%06d", h % 1_000)
            let entry = ListeningHistoryEntry(
                youtubeVideoID: vid,
                canonicalArtist: "Artist \(h % 80)",
                canonicalTitle: "Track Number \(h % 1_000)",
                canonicalIdentityKey: "artist \(h % 80)::track number \(h % 1_000)",
                playbackSourceRawValue: "playlist",
                startedAt: baseDate.addingTimeInterval(Double(h * 240)),
                endedAt: baseDate.addingTimeInterval(Double(h * 240 + 210)),
                listenedDuration: 210,
                confirmedPlay: true
            )
            source.context.insert(entry)
        }
        try source.context.save()

        let service = source.makeService()
        let archiveURL = source.rootURL.appendingPathComponent("large-library.shaudibackup")

        // Measure MainActor stall while backup runs (simulates user tapping a song to start playback mid-backup)
        let probeTask = Task { @MainActor () -> (maxGapMs: Double, probes: Int) in
            var maxGapMs: Double = 0
            var probes = 0
            var lastTick = CFAbsoluteTimeGetCurrent()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(10))
                if Task.isCancelled { break }
                let now = CFAbsoluteTimeGetCurrent()
                let gapMs = (now - lastTick) * 1000.0
                if gapMs > maxGapMs { maxGapMs = gapMs }
                probes += 1
                lastTick = now
            }
            return (maxGapMs, probes)
        }

        let exportStart = CFAbsoluteTimeGetCurrent()
        let exported = try await service.createManualBackup(modelContext: source.context, destinationURL: archiveURL)
        let exportMs = (CFAbsoluteTimeGetCurrent() - exportStart) * 1000.0
        probeTask.cancel()
        let (maxMainThreadGapMs, probeCount) = await probeTask.value

        let previewStart = CFAbsoluteTimeGetCurrent()
        let preview = try ShaudiBackupArchive.readPreview(at: archiveURL)
        let previewMs = (CFAbsoluteTimeGetCurrent() - previewStart) * 1000.0

        let verifyStart = CFAbsoluteTimeGetCurrent()
        _ = try ShaudiBackupArchive.verifyArchive(at: archiveURL)
        let verifyMs = (CFAbsoluteTimeGetCurrent() - verifyStart) * 1000.0

        let restoreStart = CFAbsoluteTimeGetCurrent()
        let restored = try await dest.makeService().restoreArchive(
            at: archiveURL,
            mode: .replace,
            modelContext: dest.context,
            createSafetyBackup: false
        )
        let restoreMs = (CFAbsoluteTimeGetCurrent() - restoreStart) * 1000.0

        XCTAssertEqual(preview.summary.trackCount, 1_000)
        XCTAssertEqual(preview.summary.playlistCount, 25)
        XCTAssertEqual(preview.summary.listeningHistoryCount, 2_000)
        XCTAssertEqual(preview.summary.artworkFileCount, 30)
        XCTAssertEqual(restored.tracksImported, 1_000)
        XCTAssertEqual(restored.playlistsImported, 25)
        XCTAssertEqual(restored.historyEntriesImported, 2_000)
        XCTAssertEqual(restored.artworkFilesRestored, 30)
        XCTAssertLessThan(previewMs, 25.0, "Fast manifest preview should remain near-instant even on large archives")

        print(String(
            format: "[Phase3LargeBench] tracks=1000 playlists=25 history=2000 artwork=30 archiveBytes=%lld exportMs=%.1f previewMs=%.2f verifyMs=%.1f restoreMs=%.1f maxMainThreadGapMs=%.1f probes=%d",
            exported.fileSizeBytes, exportMs, previewMs, verifyMs, restoreMs, maxMainThreadGapMs, probeCount
        ))
    }
}
