//
//  ShaudiBackupService.swift
//  Shaudi
//
//  Complete Phase 3 backup, verification, merge/replace restoration, automatic pre-restore safety backup,
//  weekly automatic backups (retaining 3 recent), change fingerprinting, and persistent folder bookmarks.
//

import CryptoKit
import Foundation
import SwiftData
import SwiftUI
import UIKit

enum ShaudiUnifiedImportPreview: Sendable {
    case archive(ShaudiBackupArchivePreview)
    case legacyCSV(ShaudiBackupImportPreview, sourceURL: URL)
}

/// Injectable environment so tests exercise the complete backup/restore pipeline against isolated
/// temporary directories, UserDefaults suites, and in-memory stores without ever touching live user data.
@MainActor
struct ShaudiBackupEnvironment {
    let userDefaults: UserDefaults
    let artworkDirectory: URL
    let localAutomaticBackupsDirectory: URL
    let safetyBackupsDirectory: URL
    let temporaryDirectory: URL
    let radioStationStore: RadioStationStore
    let recommendationFeedbackStore: RecommendationFeedbackStore
    let appearanceSettings: AppearanceSettings
    let playlistRejectionStore: PlaylistRejectionStore
    let readLearnedTaste: @Sendable () async -> TasteState
    let restoreLearnedTaste: @Sendable (TasteState, Bool) async -> Void
    let readLyricsOffsets: @Sendable () async -> [String: TimeInterval]
    let restoreLyricsOffsets: @Sendable ([String: TimeInterval], Bool) async -> Void
    let isAudioCritical: @Sendable () -> Bool
    let now: @Sendable () -> Date
    let appVersion: String
    let deviceName: String
    let supportsAppIconRestore: Bool

    static var live: ShaudiBackupEnvironment {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        return ShaudiBackupEnvironment(
            userDefaults: .standard,
            artworkDirectory: ArtworkStorage.storageDirectoryURL,
            localAutomaticBackupsDirectory: docs
                .appendingPathComponent("Shaudi Backups", isDirectory: true)
                .appendingPathComponent("Automatic", isDirectory: true),
            safetyBackupsDirectory: appSupport
                .appendingPathComponent("Shaudi/Backups/Safety", isDirectory: true),
            temporaryDirectory: fm.temporaryDirectory,
            radioStationStore: .shared,
            recommendationFeedbackStore: .shared,
            appearanceSettings: .shared,
            playlistRejectionStore: .shared,
            readLearnedTaste: { await RecommendationTasteStore.shared.snapshot() },
            restoreLearnedTaste: { state, merge in await RecommendationTasteStore.shared.restoreState(state, merge: merge) },
            readLyricsOffsets: { await LyricsResolver.shared.allManualOffsets() },
            restoreLyricsOffsets: { offsets, merge in await LyricsResolver.shared.restoreManualOffsets(offsets, merge: merge) },
            isAudioCritical: { RecommendationPlaybackActivity.isAudioCritical },
            now: { Date() },
            appVersion: version,
            deviceName: UIDevice.current.name,
            supportsAppIconRestore: true
        )
    }
}

@MainActor @Observable
final class ShaudiBackupService {
    static let shared = ShaudiBackupService(environment: .live)

    nonisolated static let weeklyInterval: TimeInterval = 7 * 86_400
    nonisolated static let retainedAutomaticBackups = 3
    nonisolated static let retainedSafetyBackups = 3
    nonisolated static let automaticBackupPrefix = "Shaudi Auto Backup "
    nonisolated static let safetyBackupPrefix = "Shaudi Safety Backup "
    nonisolated static let fileExtension = "shaudibackup"

    private(set) var status: ShaudiBackupStatusSnapshot
    private(set) var automaticBackups: [ShaudiStoredBackupFile] = []
    private(set) var safetyBackups: [ShaudiStoredBackupFile] = []

    /// Test hook to inject a SwiftData save failure and verify transactional rollback.
    var restoreSaveOverrideForTesting: ((ModelContext) throws -> Void)?

    private let env: ShaudiBackupEnvironment
    private var lastAutoCheckUptime: TimeInterval = -.greatestFiniteMagnitude
    private static let minimumAutoCheckThrottleSeconds: TimeInterval = 6 * 3_600

    private enum Keys {
        static let autoEnabled = "shaudi.backup.auto.enabled"
        static let folderBookmark = "shaudi.backup.auto.folderBookmark"
        static let folderDisplayName = "shaudi.backup.auto.folderDisplayName"
        static let folderIsICloudDrive = "shaudi.backup.auto.folderIsICloudDrive"
        static let destinationWarning = "shaudi.backup.auto.destinationWarning"
        static let lastManualAt = "shaudi.backup.lastManualAt"
        static let lastAutoAt = "shaudi.backup.auto.lastSuccessAt"
        static let lastAutoOutcome = "shaudi.backup.auto.lastOutcome"
        static let lastAutoFingerprint = "shaudi.backup.auto.lastFingerprint"

        // User preferences keys captured in backup snapshot
        static let primaryFont = "shaudi.appearance.primaryFont"
        static let secondaryFont = "shaudi.appearance.secondaryFont"
        static let primaryColor = "shaudi.appearance.primaryColor"
        static let secondaryColor = "shaudi.appearance.secondaryColor"
        static let loveLettersEnabled = "shaudi.appearance.loveLettersEnabled"
        static let shuffleEnabled = "shaudi.playback.shuffleEnabled"
        static let repeatMode = "shaudi.playback.repeatMode"
        static let collectionSortOption = "shaudi.collection.sortOption"
    }

    init(environment: ShaudiBackupEnvironment) {
        self.env = environment
        self.status = Self.loadInitialStatus(from: environment.userDefaults)
    }

    // MARK: - 1. Manual Export (.shaudibackup)

    func createManualBackup(
        modelContext: ModelContext,
        destinationURL: URL? = nil
    ) async throws -> ShaudiBackupArchivePreview {
        guard !status.isBusy else {
            throw ShaudiBackupArchiveError.restoreFailed("Another backup is still running. Try again when it is done.")
        }
        beginOperation("Backing up…")
        defer { endOperation() }

        let now = env.now()
        let targetURL: URL
        if let destinationURL {
            targetURL = destinationURL
        } else {
            let folder = env.temporaryDirectory
                .appendingPathComponent("ShaudiBackupExport-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            targetURL = folder.appendingPathComponent(Self.manualFilename(date: now))
        }

        let preview = try await exportSnapshotToArchive(
            modelContext: modelContext,
            kind: .manual,
            date: now,
            to: targetURL
        )

        env.userDefaults.set(now.timeIntervalSince1970, forKey: Keys.lastManualAt)
        refreshStatusMetadata()
        return preview
    }

    func cleanupTemporaryExport(at url: URL?) {
        guard let url else { return }
        let parent = url.deletingLastPathComponent()
        if parent.lastPathComponent.hasPrefix("ShaudiBackupExport-") {
            try? FileManager.default.removeItem(at: parent)
        }
    }

    // MARK: - 2. Unified Preview & Integrity Verification

    func inspectImportFile(at url: URL) async throws -> ShaudiUnifiedImportPreview {
        let ext = url.pathExtension.lowercased()
        if ext == Self.fileExtension {
            let preview = try await withCoordinatedRead(at: url) { readableURL in
                try ShaudiBackupArchive.readPreview(at: readableURL)
            }
            // Return preview referencing original URL so subsequent restore opens the user's selected file.
            let mapped = ShaudiBackupArchivePreview(
                fileURL: url,
                fileSizeBytes: preview.fileSizeBytes,
                formatVersion: preview.formatVersion,
                createdAt: preview.createdAt,
                kind: preview.kind,
                appVersion: preview.appVersion,
                deviceName: preview.deviceName,
                summary: preview.summary,
                contentFingerprint: preview.contentFingerprint
            )
            return .archive(mapped)
        } else if ["csv", "txt"].contains(ext) {
            let data = try await withCoordinatedRead(at: url) { readableURL -> Data in
                let size = (try? readableURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                guard size <= 32 * 1024 * 1024 else {
                    throw ShaudiBackupArchiveError.sizeLimitExceeded("CSV file exceeds 32 MB limit")
                }
                return try Data(contentsOf: readableURL)
            }
            let csvPreview = try ShaudiBackupImporter.preview(data: data)
            return .legacyCSV(csvPreview, sourceURL: url)
        } else {
            throw ShaudiBackupArchiveError.unreadableFile("Choose a Shaudi backup or a CSV file.")
        }
    }

    func verifyArchive(at url: URL) async throws -> ShaudiBackupArchivePreview {
        try await withCoordinatedRead(at: url) { readableURL in
            try ShaudiBackupArchive.verifyArchive(at: readableURL)
        }
    }

    // MARK: - 3. Safe Merge & Replace Restoration (with Safety Backup & Rollback)

    func restoreArchive(
        at url: URL,
        mode: ShaudiBackupRestoreMode,
        modelContext: ModelContext,
        createSafetyBackup: Bool = true
    ) async throws -> ShaudiBackupRestoreResult {
        guard !status.isBusy else {
            throw ShaudiBackupArchiveError.restoreFailed("Another backup is still running. Try again when it is done.")
        }
        beginOperation("Checking the backup…")
        defer { endOperation() }

        let fm = FileManager.default
        let stagingDir = env.temporaryDirectory
            .appendingPathComponent("ShaudiBackupRestore-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: stagingDir) }

        // 1. Stream-verify every entry SHA-256 and extract snapshot + verified artwork into staging BEFORE touching live data.
        let extracted: ShaudiBackupArchive.ExtractedArchive = try await withCoordinatedRead(at: url) { readableURL in
            try ShaudiBackupArchive.verifyAndExtract(at: readableURL, into: stagingDir)
        }

        // 2. Automatic pre-restore safety backup (unless live store is completely empty).
        var safetyURL: URL?
        if createSafetyBackup, try await hasLiveUserDataToProtect(in: modelContext) {
            status.activeOperationLabel = "Keeping a copy of what you have…"
            do {
                safetyURL = try await createPreRestoreSafetyBackup(modelContext: modelContext)
            } catch {
                throw ShaudiBackupArchiveError.safetyBackupFailed(error.localizedDescription)
            }
        }

        // 3. Apply merge or replace with full artwork & SwiftData rollback protection.
        status.activeOperationLabel = mode == .replace ? "Putting the backup in place…" : "Adding what is missing…"
        let result = try await applyExtractedSnapshot(
            extracted,
            mode: mode,
            modelContext: modelContext,
            safetyBackupURL: safetyURL
        )

        // 4. Refresh inventory & metadata.
        await refreshBackupInventory()
        return result
    }

    @discardableResult
    func restoreLegacyCSV(
        _ preview: ShaudiBackupImportPreview,
        modelContext: ModelContext
    ) throws -> ShaudiBackupImportResult {
        try ShaudiBackupImporter.apply(preview, in: modelContext)
    }

    // MARK: - 4. Weekly Automatic Backups & Persistent Folder Bookmarks

    func setAutomaticBackupEnabled(_ enabled: Bool) {
        env.userDefaults.set(enabled, forKey: Keys.autoEnabled)
        refreshStatusMetadata()
    }

    func setAutomaticBackupFolder(_ folderURL: URL) throws {
        let accessed = folderURL.startAccessingSecurityScopedResource()
        defer { if accessed { folderURL.stopAccessingSecurityScopedResource() } }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folderURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw ShaudiBackupArchiveError.destinationUnavailable("Selected item is not a folder.")
        }

        // On iOS, bookmarkData(options: .minimalBookmark) on a security-scoped URL creates a persistent
        // security-scoped bookmark that survives app relaunches even under free Apple Personal Team signing.
        let bookmark = try folderURL.bookmarkData(
            options: .minimalBookmark,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        let isICloudDrive = Self.isICloudDriveURL(folderURL)
        env.userDefaults.set(bookmark, forKey: Keys.folderBookmark)
        env.userDefaults.set(folderURL.lastPathComponent, forKey: Keys.folderDisplayName)
        env.userDefaults.set(isICloudDrive, forKey: Keys.folderIsICloudDrive)
        env.userDefaults.removeObject(forKey: Keys.destinationWarning)
        refreshStatusMetadata()
    }

    func clearAutomaticBackupFolder() {
        env.userDefaults.removeObject(forKey: Keys.folderBookmark)
        env.userDefaults.removeObject(forKey: Keys.folderDisplayName)
        env.userDefaults.removeObject(forKey: Keys.folderIsICloudDrive)
        env.userDefaults.removeObject(forKey: Keys.destinationWarning)
        refreshStatusMetadata()
    }

    nonisolated static func isICloudDriveURL(_ url: URL) -> Bool {
        if let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey]),
           values.isUbiquitousItem == true
        {
            return true
        }
        let path = url.path
        return path.contains("com~apple~CloudDocs") || path.contains("Mobile Documents")
    }

    /// Lightweight weekly check called on launch/foreground. Zero background timers, zero network requests.
    /// Skips immediately when disabled, not due, audio is starting/buffering, or nothing meaningful changed.
    @discardableResult
    func runAutomaticBackupIfDue(
        modelContext: ModelContext,
        force: Bool = false
    ) async -> ShaudiAutoBackupRunOutcome {
        guard !status.isBusy else { return .skippedPlaybackBusy }
        if !force {
            guard status.automaticBackupEnabled else { return .skippedDisabled }
            let uptime = ProcessInfo.processInfo.systemUptime
            if uptime - lastAutoCheckUptime < Self.minimumAutoCheckThrottleSeconds {
                return .skippedNotDue
            }
            if env.isAudioCritical() {
                return .skippedPlaybackBusy
            }
            let now = env.now()
            if let last = status.lastAutomaticBackupAt, now.timeIntervalSince(last) < Self.weeklyInterval {
                lastAutoCheckUptime = uptime
                return .skippedNotDue
            }
            lastAutoCheckUptime = uptime
        }

        beginOperation("Backing up…")
        defer { endOperation() }

        do {
            let now = env.now()
            let inputs = try await extractLiveSnapshotInputs(modelContext: modelContext)
            let lastFingerprint = env.userDefaults.string(forKey: Keys.lastAutoFingerprint)
            let filename = Self.automaticFilename(date: now)
            let tempFolder = env.temporaryDirectory
                .appendingPathComponent("ShaudiAutoStage-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempFolder) }
            let stagedArchiveURL = tempFolder.appendingPathComponent(filename)
            let appVersion = env.appVersion
            let deviceName = env.deviceName

            // Hash artwork, compute content fingerprint, and write + verify archive completely off @MainActor
            // so starting playback during a backup stays responsive.
            status.activeOperationLabel = "Backing up…"
            let builtFingerprint: String? = try await Task.detached(priority: .utility) {
                let captured = try Self.finalizeCapturedLiveData(inputs)
                if !force, let lastFingerprint, lastFingerprint == captured.fingerprint {
                    return nil
                }
                _ = try ShaudiBackupArchive.writeArchive(
                    snapshot: captured.snapshot,
                    artworkFiles: captured.artworkFiles,
                    kind: .automatic,
                    appVersion: appVersion,
                    deviceName: deviceName,
                    contentFingerprint: captured.fingerprint,
                    summary: captured.summary,
                    createdAt: now,
                    to: stagedArchiveURL
                )
                // Self-verify written archive before moving to destination & pruning old automatic backups!
                _ = try ShaudiBackupArchive.verifyArchive(at: stagedArchiveURL)
                return captured.fingerprint
            }.value

            guard let fingerprint = builtFingerprint else {
                env.userDefaults.set(ShaudiAutoBackupRunOutcome.skippedNoChanges.rawValue, forKey: Keys.lastAutoOutcome)
                refreshStatusMetadata()
                return .skippedNoChanges
            }

            // Deliver to custom bookmarked folder (e.g. iCloud Drive) if configured; fall back cleanly to local Documents folder if unreachable.
            var outcome: ShaudiAutoBackupRunOutcome = .created
            if let bookmarkData = env.userDefaults.data(forKey: Keys.folderBookmark) {
                do {
                    try await deliverArchiveToBookmarkedFolder(
                        stagedArchiveURL: stagedArchiveURL,
                        filename: filename,
                        bookmarkData: bookmarkData
                    )
                    env.userDefaults.removeObject(forKey: Keys.destinationWarning)
                } catch {
                    env.userDefaults.set(
                        "Saved locally because your chosen backup folder couldn't be reached. Re-select it in Settings to resume syncing there.",
                        forKey: Keys.destinationWarning
                    )
                    try await deliverArchiveToLocalFolder(
                        stagedArchiveURL: stagedArchiveURL,
                        filename: filename,
                        directory: env.localAutomaticBackupsDirectory,
                        retainCount: Self.retainedAutomaticBackups,
                        prefix: Self.automaticBackupPrefix,
                        excludeFromDeviceBackup: false
                    )
                    outcome = .fellBackToLocal
                }
            } else {
                try await deliverArchiveToLocalFolder(
                    stagedArchiveURL: stagedArchiveURL,
                    filename: filename,
                    directory: env.localAutomaticBackupsDirectory,
                    retainCount: Self.retainedAutomaticBackups,
                    prefix: Self.automaticBackupPrefix,
                    excludeFromDeviceBackup: false
                )
            }

            env.userDefaults.set(now.timeIntervalSince1970, forKey: Keys.lastAutoAt)
            env.userDefaults.set(fingerprint, forKey: Keys.lastAutoFingerprint)
            env.userDefaults.set(outcome.rawValue, forKey: Keys.lastAutoOutcome)
            await refreshBackupInventory()
            return outcome
        } catch {
            env.userDefaults.set(ShaudiAutoBackupRunOutcome.failed.rawValue, forKey: Keys.lastAutoOutcome)
            refreshStatusMetadata()
            return .failed
        }
    }

    func refreshBackupInventory() async {
        let localAutoDir = env.localAutomaticBackupsDirectory
        let safetyDir = env.safetyBackupsDirectory
        let bookmarkData = env.userDefaults.data(forKey: Keys.folderBookmark)

        let localAuto = await Task.detached(priority: .utility) {
            Self.scanBackupDirectory(localAutoDir, prefix: Self.automaticBackupPrefix, kind: .automatic, isCustom: false)
        }.value

        var customAuto: [ShaudiStoredBackupFile] = []
        if let bookmarkData {
            customAuto = await Task.detached(priority: .utility) {
                Self.scanBookmarkedDirectory(bookmarkData: bookmarkData, prefix: Self.automaticBackupPrefix)
            }.value
        }

        let safety = await Task.detached(priority: .utility) {
            Self.scanBackupDirectory(safetyDir, prefix: Self.safetyBackupPrefix, kind: .preRestoreSafety, isCustom: false)
        }.value

        // Deduplicate by filename preferring custom folder copy, sorted newest first.
        var combinedAuto: [ShaudiStoredBackupFile] = customAuto
        let seenNames = Set(customAuto.map(\.filename))
        for item in localAuto where !seenNames.contains(item.filename) {
            combinedAuto.append(item)
        }
        combinedAuto.sort { $0.createdAt > $1.createdAt }

        automaticBackups = combinedAuto
        safetyBackups = safety
        refreshStatusMetadata()
    }

    // MARK: - Snapshot Capture & Fingerprinting

    private struct ArtworkCandidate: Sendable {
        let url: URL
        let ext: String
        let isGIF: Bool
        let cropURL: URL?
    }

    private struct RawTrackSnapshotInput: Sendable {
        let record: ShaudiBackupTrackRecord
        let customCover: ArtworkCandidate?
    }

    private struct RawPlaylistSnapshotInput: Sendable {
        let record: ShaudiBackupPlaylistRecord
        let artwork: ArtworkCandidate?
    }

    private struct RawLiveSnapshotInputs: Sendable {
        let tracks: [RawTrackSnapshotInput]
        let playlists: [RawPlaylistSnapshotInput]
        let listeningHistory: [ShaudiBackupHistoryRecord]
        let radioStations: [RadioStation]
        let radioArtworkByStationID: [String: ArtworkCandidate]
        let radioDefaults: RadioTuning
        let recommendationFeedback: RecommendationFeedbackSnapshot
        let learnedTaste: TasteState
        let lyricsManualOffsets: [String: TimeInterval]
        let preferences: ShaudiBackupPreferencesRecord
        let bannerArtwork: ArtworkCandidate?
    }

    private struct CapturedLiveData: Sendable {
        let snapshot: ShaudiBackupSnapshot
        let artworkFiles: [ShaudiBackupArchive.ArtworkSourceFile]
        let summary: ShaudiBackupSummary
        let fingerprint: String
    }

    /// Stage 1 (@MainActor): Lightweight memory-only snapshot of SwiftData models and file paths.
    /// Zero file hashing, zero crop disk reads, and zero JSON encoding on the main thread.
    private func extractLiveSnapshotInputs(modelContext: ModelContext) async throws -> RawLiveSnapshotInputs {
        // Ensure pending debounced writes are flushed before reading.
        env.radioStationStore.flushIfDirty()

        let tracks = try modelContext.fetch(FetchDescriptor<Track>())
        let playlists = try modelContext.fetch(FetchDescriptor<Playlist>())
        let history = try modelContext.fetch(FetchDescriptor<ListeningHistoryEntry>())

        // Ensure every playlist has a stable backupID (persisted lazily only if newly assigned).
        var assignedNewBackupID = false
        for playlist in playlists where playlist.backupID == nil {
            _ = playlist.ensureBackupID()
            assignedNewBackupID = true
        }
        if assignedNewBackupID {
            try? modelContext.save()
        }

        let artworkDir = env.artworkDirectory

        // 1. Tracks (deterministic order)
        let sortedTracks = tracks.sorted {
            if $0.youtubeVideoID != $1.youtubeVideoID { return $0.youtubeVideoID < $1.youtubeVideoID }
            return $0.dateAdded < $1.dateAdded
        }
        var rawTracks: [RawTrackSnapshotInput] = []
        rawTracks.reserveCapacity(sortedTracks.count)
        for track in sortedTracks {
            let candidate = track.customCoverID.flatMap { coverID -> ArtworkCandidate? in
                guard let info = ArtworkStorage.existingTrackCoverFileURL(for: coverID, in: artworkDir) else { return nil }
                return ArtworkCandidate(url: info.url, ext: info.ext, isGIF: info.isGIF, cropURL: nil)
            }
            let record = ShaudiBackupTrackRecord(
                youtubeVideoID: track.youtubeVideoID,
                youtubeURL: track.youtubeURL,
                title: track.title,
                dateAdded: track.dateAdded,
                channelTitle: track.channelTitle,
                userArtistOverride: track.userArtistOverride,
                thumbnailURL: track.thumbnailURL,
                duration: track.duration,
                metadataLastRefreshed: track.metadataLastRefreshed,
                playCount: track.playCount,
                totalListenedDuration: track.totalListenedDuration,
                lastPlayedAt: track.lastPlayedAt,
                genreTagsStorage: track.genreTagsStorage,
                genreTagsFetchedAt: track.genreTagsFetchedAt,
                playbackStartTime: track.playbackStartTime,
                playbackEndTime: track.playbackEndTime,
                customCoverID: track.customCoverID,
                customCoverAsset: nil,
                officialArtworkURL: track.officialArtworkURL,
                officialArtworkSource: track.officialArtworkSource,
                officialArtworkISRC: track.officialArtworkISRC,
                officialArtworkResolvedAt: track.officialArtworkResolvedAt,
                authoritativeRecommendationTitle: track.authoritativeRecommendationTitle,
                authoritativeRecommendationArtist: track.authoritativeRecommendationArtist
            )
            rawTracks.append(RawTrackSnapshotInput(record: record, customCover: candidate))
        }

        // 2. Playlists (with exact tracksInPlaybackOrder and per-playlist rejections)
        let sortedPlaylists = playlists.sorted {
            if $0.dateCreated != $1.dateCreated { return $0.dateCreated < $1.dateCreated }
            return $0.name < $1.name
        }
        var rawPlaylists: [RawPlaylistSnapshotInput] = []
        rawPlaylists.reserveCapacity(sortedPlaylists.count)
        for playlist in sortedPlaylists {
            let candidate: ArtworkCandidate? = playlist.artworkID.flatMap { artworkID in
                guard let info = ArtworkStorage.existingPlaylistArtworkFileURL(for: artworkID, in: artworkDir) else { return nil }
                let cropURL = info.isGIF ? ArtworkStorage.targetPlaylistCropURL(for: artworkID, in: artworkDir) : nil
                return ArtworkCandidate(url: info.url, ext: info.ext, isGIF: info.isGIF, cropURL: cropURL)
            }
            let orderedVideoIDs = playlist.tracksInPlaybackOrder.map(\.youtubeVideoID)
            let rejections = env.playlistRejectionStore.allRejections(
                for: PlaylistRejectionStore.playlistKey(playlist)
            )
            let record = ShaudiBackupPlaylistRecord(
                backupID: playlist.ensureBackupID(),
                name: playlist.name,
                dateCreated: playlist.dateCreated,
                lastPlayedAt: playlist.lastPlayedAt,
                artworkID: playlist.artworkID,
                artworkAsset: nil,
                trackVideoIDs: orderedVideoIDs,
                keepsOrder: playlist.songOrder.isEmpty ? nil : true,
                albumID: playlist.catalogAlbumID,
                rejectedKeys: rejections
            )
            rawPlaylists.append(RawPlaylistSnapshotInput(record: record, artwork: candidate))
        }

        // 3. Listening History (deterministic order)
        let historyRecords: [ShaudiBackupHistoryRecord] = history
            .sorted {
                if $0.startedAt != $1.startedAt { return $0.startedAt < $1.startedAt }
                return $0.id.uuidString < $1.id.uuidString
            }
            .map { entry in
                ShaudiBackupHistoryRecord(
                    id: entry.id,
                    youtubeVideoID: entry.youtubeVideoID,
                    canonicalArtist: entry.canonicalArtist,
                    canonicalTitle: entry.canonicalTitle,
                    canonicalIdentityKey: entry.canonicalIdentityKey,
                    artworkURL: entry.artworkURL,
                    playbackSourceRawValue: entry.playbackSourceRawValue,
                    startedAt: entry.startedAt,
                    endedAt: entry.endedAt,
                    lastUpdatedAt: entry.lastUpdatedAt,
                    listenedDuration: entry.listenedDuration,
                    confirmedPlay: entry.confirmedPlay,
                    genreTagsStorage: entry.genreTagsStorage,
                    authoritativeDuration: entry.authoritativeDuration,
                    completionOutcomeRawValue: entry.completionOutcomeRawValue,
                    signalHygieneFlagsRawValue: entry.signalHygieneFlagsRawValue
                )
            }

        // 4. Radio Stations & Defaults
        let radioStations = env.radioStationStore.stations.sorted { $0.id.uuidString < $1.id.uuidString }
        var radioArtwork: [String: ArtworkCandidate] = [:]
        for station in radioStations {
            guard let artworkID = station.artworkID,
                  let info = ArtworkStorage.existingPlaylistArtworkFileURL(for: artworkID, in: artworkDir)
            else { continue }
            let cropURL = info.isGIF ? ArtworkStorage.targetPlaylistCropURL(for: artworkID, in: artworkDir) : nil
            radioArtwork[station.id.uuidString.lowercased()] = ArtworkCandidate(
                url: info.url,
                ext: info.ext,
                isGIF: info.isGIF,
                cropURL: cropURL
            )
        }
        let radioDefaults = env.radioStationStore.defaults

        // 5. Recommendation Feedback, Learned Taste, Lyrics Offsets
        let feedbackSnapshot = env.recommendationFeedbackStore.snapshot
        let tasteState = await env.readLearnedTaste()
        let lyricsOffsets = await env.readLyricsOffsets()

        // 6. Preferences & Library Banner
        let defaults = env.userDefaults
        let bannerCandidate: ArtworkCandidate? = ArtworkStorage.existingBannerFileURL(in: artworkDir).map { info in
            let cropURL = info.isGIF ? ArtworkStorage.targetBannerCropURL(in: artworkDir) : nil
            return ArtworkCandidate(url: info.url, ext: info.ext, isGIF: info.isGIF, cropURL: cropURL)
        }

        let preferences = ShaudiBackupPreferencesRecord(
            primaryFontRaw: defaults.string(forKey: Keys.primaryFont),
            secondaryFontRaw: defaults.string(forKey: Keys.secondaryFont),
            primaryColorData: defaults.data(forKey: Keys.primaryColor),
            secondaryColorData: defaults.data(forKey: Keys.secondaryColor),
            loveLettersEnabled: defaults.object(forKey: Keys.loveLettersEnabled) as? Bool,
            shuffleEnabled: defaults.object(forKey: Keys.shuffleEnabled) as? Bool,
            repeatMode: defaults.string(forKey: Keys.repeatMode),
            collectionSortOption: defaults.string(forKey: Keys.collectionSortOption),
            recommendationHybridMode: defaults.string(forKey: RecommendationHybridMode.defaultsKey),
            recommendationAcousticMode: defaults.string(forKey: RecommendationAcousticMode.defaultsKey),
            recommendationGraphMode: defaults.string(forKey: RecommendationGraphMode.defaultsKey),
            alternateAppIconName: env.supportsAppIconRestore ? UIApplication.shared.alternateIconName : nil,
            bannerAsset: nil
        )

        return RawLiveSnapshotInputs(
            tracks: rawTracks,
            playlists: rawPlaylists,
            listeningHistory: historyRecords,
            radioStations: radioStations,
            radioArtworkByStationID: radioArtwork,
            radioDefaults: radioDefaults,
            recommendationFeedback: feedbackSnapshot,
            learnedTaste: tasteState,
            lyricsManualOffsets: lyricsOffsets,
            preferences: preferences,
            bannerArtwork: bannerCandidate
        )
    }

    /// Stage 2 (background thread): Hashes artwork files, loads crops, builds final snapshot, summary, and content fingerprint.
    private nonisolated static func finalizeCapturedLiveData(_ inputs: RawLiveSnapshotInputs) throws -> CapturedLiveData {
        var artworkSourcesByPath: [String: ShaudiBackupArchive.ArtworkSourceFile] = [:]
        var hashCacheByFilePath: [String: (sha256: String, byteSize: Int64)] = [:]
        var gifCount = 0

        func registerArtwork(_ candidate: ArtworkCandidate?) throws -> ShaudiBackupArtworkRef? {
            guard let candidate else { return nil }
            let hashed: (sha256: String, byteSize: Int64)
            if let cached = hashCacheByFilePath[candidate.url.path] {
                hashed = cached
            } else {
                hashed = try ShaudiBackupArchive.sha256OfFile(at: candidate.url)
                hashCacheByFilePath[candidate.url.path] = hashed
            }
            let crop = candidate.cropURL.flatMap(Self.loadCrop(at:))
            let ref = ShaudiBackupArtworkRef(sha256: hashed.sha256, ext: candidate.ext, isGIF: candidate.isGIF, crop: crop)
            if artworkSourcesByPath[ref.archivePath] == nil {
                artworkSourcesByPath[ref.archivePath] = ShaudiBackupArchive.ArtworkSourceFile(
                    archivePath: ref.archivePath,
                    sourceURL: candidate.url,
                    sha256: hashed.sha256,
                    byteSize: hashed.byteSize
                )
                if candidate.isGIF { gifCount += 1 }
            }
            return ref
        }

        let trackRecords: [ShaudiBackupTrackRecord] = try inputs.tracks.map { item in
            let r = item.record
            let artRef = try registerArtwork(item.customCover)
            return ShaudiBackupTrackRecord(
                youtubeVideoID: r.youtubeVideoID,
                youtubeURL: r.youtubeURL,
                title: r.title,
                dateAdded: r.dateAdded,
                channelTitle: r.channelTitle,
                userArtistOverride: r.userArtistOverride,
                thumbnailURL: r.thumbnailURL,
                duration: r.duration,
                metadataLastRefreshed: r.metadataLastRefreshed,
                playCount: r.playCount,
                totalListenedDuration: r.totalListenedDuration,
                lastPlayedAt: r.lastPlayedAt,
                genreTagsStorage: r.genreTagsStorage,
                genreTagsFetchedAt: r.genreTagsFetchedAt,
                playbackStartTime: r.playbackStartTime,
                playbackEndTime: r.playbackEndTime,
                customCoverID: r.customCoverID,
                customCoverAsset: artRef,
                officialArtworkURL: r.officialArtworkURL,
                officialArtworkSource: r.officialArtworkSource,
                officialArtworkISRC: r.officialArtworkISRC,
                officialArtworkResolvedAt: r.officialArtworkResolvedAt,
                authoritativeRecommendationTitle: r.authoritativeRecommendationTitle,
                authoritativeRecommendationArtist: r.authoritativeRecommendationArtist
            )
        }

        let playlistRecords: [ShaudiBackupPlaylistRecord] = try inputs.playlists.map { item in
            let r = item.record
            let artRef = try registerArtwork(item.artwork)
            return ShaudiBackupPlaylistRecord(
                backupID: r.backupID,
                name: r.name,
                dateCreated: r.dateCreated,
                lastPlayedAt: r.lastPlayedAt,
                artworkID: r.artworkID,
                artworkAsset: artRef,
                trackVideoIDs: r.trackVideoIDs,
                keepsOrder: r.keepsOrder,
                albumID: r.albumID,
                rejectedKeys: r.rejectedKeys
            )
        }

        var radioArtwork: [String: ShaudiBackupArtworkRef] = [:]
        for (stationID, candidate) in inputs.radioArtworkByStationID {
            if let ref = try registerArtwork(candidate) {
                radioArtwork[stationID] = ref
            }
        }

        let bannerRef = try registerArtwork(inputs.bannerArtwork)
        let p = inputs.preferences
        let preferences = ShaudiBackupPreferencesRecord(
            primaryFontRaw: p.primaryFontRaw,
            secondaryFontRaw: p.secondaryFontRaw,
            primaryColorData: p.primaryColorData,
            secondaryColorData: p.secondaryColorData,
            loveLettersEnabled: p.loveLettersEnabled,
            shuffleEnabled: p.shuffleEnabled,
            repeatMode: p.repeatMode,
            collectionSortOption: p.collectionSortOption,
            recommendationHybridMode: p.recommendationHybridMode,
            recommendationAcousticMode: p.recommendationAcousticMode,
            recommendationGraphMode: p.recommendationGraphMode,
            alternateAppIconName: p.alternateAppIconName,
            bannerAsset: bannerRef
        )

        let snapshot = ShaudiBackupSnapshot(
            schemaVersion: ShaudiBackupManifest.currentSchemaVersion,
            tracks: trackRecords,
            playlists: playlistRecords,
            listeningHistory: inputs.listeningHistory,
            radioStations: inputs.radioStations,
            radioStationArtwork: radioArtwork,
            radioDefaults: inputs.radioDefaults,
            recommendationFeedback: inputs.recommendationFeedback,
            learnedTaste: inputs.learnedTaste,
            lyricsManualOffsets: inputs.lyricsManualOffsets,
            preferences: preferences
        )

        let fingerprint = Self.computeContentFingerprint(snapshot)
        let artworkList = Array(artworkSourcesByPath.values)
        let summary = ShaudiBackupSummary(
            trackCount: trackRecords.count,
            playlistCount: playlistRecords.count,
            listeningHistoryCount: inputs.listeningHistory.count,
            radioStationCount: inputs.radioStations.count,
            artworkFileCount: artworkList.count,
            animatedGIFCount: gifCount,
            lyricsOffsetCount: inputs.lyricsManualOffsets.count,
            hasLibraryBanner: bannerRef != nil,
            hasLearnedTaste: !inputs.learnedTaste.artists.isEmpty,
            hasRecommendationFeedback: !inputs.recommendationFeedback.isEmpty,
            hasPreferences: true,
            totalPayloadBytes: artworkList.reduce(Int64(0)) { $0 + $1.byteSize }
        )

        return CapturedLiveData(
            snapshot: snapshot,
            artworkFiles: artworkList,
            summary: summary,
            fingerprint: fingerprint
        )
    }

    /// Deterministic SHA-256 of meaningful personalized state (ignores transient playback position jitter
    /// and regenerable caches so weekly automatic backups skip cleanly when nothing meaningful changed).
    nonisolated static func computeContentFingerprint(_ snapshot: ShaudiBackupSnapshot) -> String {
        // Strip volatile Radio resume positions before hashing so listening position seconds alone don't force weekly backups.
        var normalizedStations = snapshot.radioStations
        for idx in normalizedStations.indices {
            normalizedStations[idx].position = nil
        }
        // Normalize tracks without volatile metadataLastRefreshed / officialArtworkResolvedAt timestamps.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]

        var hasher = SHA256()
        func feed<T: Encodable>(_ value: T) {
            if let data = try? encoder.encode(value) {
                hasher.update(data: data)
            }
        }
        feed(snapshot.tracks.map { t in
            [
                t.youtubeVideoID, t.title, t.channelTitle ?? "", t.userArtistOverride ?? "",
                "\(t.playbackStartTime ?? -1)", "\(t.playbackEndTime ?? -1)",
                t.customCoverAsset?.sha256 ?? "", "\(Int(t.dateAdded.timeIntervalSince1970))",
                "\(t.playCount)"
            ]
        })
        feed(snapshot.playlists)
        feed(snapshot.listeningHistory.count)
        feed(snapshot.listeningHistory.last?.id.uuidString ?? "")
        feed(normalizedStations)
        feed(snapshot.radioStationArtwork)
        feed(snapshot.radioDefaults)
        feed(snapshot.recommendationFeedback)
        feed(snapshot.learnedTaste)
        feed(snapshot.lyricsManualOffsets)
        feed(snapshot.preferences)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func exportSnapshotToArchive(
        modelContext: ModelContext,
        kind: ShaudiBackupKind,
        date: Date,
        to destinationURL: URL
    ) async throws -> ShaudiBackupArchivePreview {
        let inputs = try await extractLiveSnapshotInputs(modelContext: modelContext)
        let appVersion = env.appVersion
        let deviceName = env.deviceName
        return try await Task.detached(priority: .userInitiated) {
            let captured = try Self.finalizeCapturedLiveData(inputs)
            return try ShaudiBackupArchive.writeArchive(
                snapshot: captured.snapshot,
                artworkFiles: captured.artworkFiles,
                kind: kind,
                appVersion: appVersion,
                deviceName: deviceName,
                contentFingerprint: captured.fingerprint,
                summary: captured.summary,
                createdAt: date,
                to: destinationURL
            )
        }.value
    }

    // MARK: - Pre-Restore Safety Backup

    private func hasLiveUserDataToProtect(in modelContext: ModelContext) async throws -> Bool {
        let trackCount = (try? modelContext.fetchCount(FetchDescriptor<Track>())) ?? 0
        if trackCount > 0 { return true }
        let playlistCount = (try? modelContext.fetchCount(FetchDescriptor<Playlist>())) ?? 0
        if playlistCount > 0 { return true }
        let historyCount = (try? modelContext.fetchCount(FetchDescriptor<ListeningHistoryEntry>())) ?? 0
        if historyCount > 0 { return true }
        if !env.radioStationStore.stations.isEmpty { return true }
        if !env.recommendationFeedbackStore.snapshot.isEmpty { return true }
        if !(await env.readLyricsOffsets()).isEmpty { return true }
        if ArtworkStorage.existingBannerFileURL(in: env.artworkDirectory) != nil { return true }
        return false
    }

    private func createPreRestoreSafetyBackup(modelContext: ModelContext) async throws -> URL {
        let now = env.now()
        let filename = Self.safetyFilename(date: now)
        let tempFolder = env.temporaryDirectory
            .appendingPathComponent("ShaudiSafetyStage-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempFolder) }
        let stagedURL = tempFolder.appendingPathComponent(filename)

        _ = try await exportSnapshotToArchive(
            modelContext: modelContext,
            kind: .preRestoreSafety,
            date: now,
            to: stagedURL
        )

        let destinationURL = try await deliverArchiveToLocalFolder(
            stagedArchiveURL: stagedURL,
            filename: filename,
            directory: env.safetyBackupsDirectory,
            retainCount: Self.retainedSafetyBackups,
            prefix: Self.safetyBackupPrefix,
            excludeFromDeviceBackup: true
        )
        return destinationURL
    }

    // MARK: - Transactional Apply (Merge / Replace) with Rollback Protection

    private func applyExtractedSnapshot(
        _ extracted: ShaudiBackupArchive.ExtractedArchive,
        mode: ShaudiBackupRestoreMode,
        modelContext: ModelContext,
        safetyBackupURL: URL?
    ) async throws -> ShaudiBackupRestoreResult {
        let fm = FileManager.default
        let snapshot = extracted.snapshot
        let artworkStageDir = extracted.extractedArtworkDirectory
        let liveArtworkDir = env.artworkDirectory
        try fm.createDirectory(at: liveArtworkDir, withIntermediateDirectories: true)

        // Prepare filesystem rollback log so ANY SwiftData save error cleanly undoes artwork writes.
        let rollbackDir = env.temporaryDirectory
            .appendingPathComponent("ShaudiArtworkRollback-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: rollbackDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: rollbackDir) }

        var newlyCreatedArtworkFiles: [URL] = []
        var displacedArtworkFiles: [(original: URL, backup: URL)] = []
        var restoredArtworkCount = 0
        var warnings: [String] = []

        func stageRemoveForRollback(_ url: URL) throws {
            guard fm.fileExists(atPath: url.path) else { return }
            let backup = rollbackDir.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
            try fm.moveItem(at: url, to: backup)
            displacedArtworkFiles.append((original: url, backup: backup))
        }

        func installArtworkAsset(
            _ asset: ShaudiBackupArtworkRef,
            to targetURL: URL,
            obsoleteURL: URL? = nil,
            cropURL: URL? = nil
        ) throws {
            let sourceFile = artworkStageDir.appendingPathComponent("\(asset.sha256).\(asset.ext)")
            guard fm.fileExists(atPath: sourceFile.path) else {
                let warning = "Some pictures were missing in the backup"
                if !warnings.contains(warning) { warnings.append(warning) }
                return
            }
            if let obsoleteURL, obsoleteURL != targetURL {
                try stageRemoveForRollback(obsoleteURL)
            }
            try stageRemoveForRollback(targetURL)
            try fm.copyItem(at: sourceFile, to: targetURL)
            newlyCreatedArtworkFiles.append(targetURL)
            restoredArtworkCount += 1

            if let cropURL {
                try stageRemoveForRollback(cropURL)
                if let crop = asset.crop, let cropData = try? JSONEncoder().encode(crop) {
                    try cropData.write(to: cropURL, options: .atomic)
                    newlyCreatedArtworkFiles.append(cropURL)
                }
            }
        }

        func rollbackFilesystemChanges() {
            for created in newlyCreatedArtworkFiles.reversed() {
                try? fm.removeItem(at: created)
            }
            for item in displacedArtworkFiles.reversed() {
                try? fm.removeItem(at: item.original)
                try? fm.moveItem(at: item.backup, to: item.original)
            }
            ArtworkStorage.clearMemoryCaches()
        }

        // In Replace mode, move all existing custom artwork files to rollback staging first.
        if mode == .replace {
            if let existingFiles = try? fm.contentsOfDirectory(at: liveArtworkDir, includingPropertiesForKeys: nil) {
                for file in existingFiles {
                    try stageRemoveForRollback(file)
                }
            }
        }

        var tracksImported = 0
        var tracksReused = 0
        var playlistsImported = 0
        var playlistsReused = 0
        var historyImported = 0
        var playlistRejectionUpdates: [(playlist: Playlist, keys: [String])] = []

        do {
            // 1. SwiftData mutation inside one transaction.
            if mode == .replace {
                for existing in try modelContext.fetch(FetchDescriptor<Playlist>()) {
                    modelContext.delete(existing)
                }
                for existing in try modelContext.fetch(FetchDescriptor<Track>()) {
                    modelContext.delete(existing)
                }
                for existing in try modelContext.fetch(FetchDescriptor<ListeningHistoryEntry>()) {
                    modelContext.delete(existing)
                }
            }

            let existingTracks = mode == .replace ? [] : (try modelContext.fetch(FetchDescriptor<Track>()))
            var trackByVideoID: [String: Track] = [:]
            for t in existingTracks {
                let id = t.youtubeVideoID.trimmingCharacters(in: .whitespacesAndNewlines)
                if !id.isEmpty && trackByVideoID[id] == nil {
                    trackByVideoID[id] = t
                }
            }

            // Tracks
            for rec in snapshot.tracks {
                let videoID = rec.youtubeVideoID.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !videoID.isEmpty else { continue }
                if let existing = trackByVideoID[videoID] {
                    tracksReused += 1
                    // Merge conservatively: fill missing metadata/trims/customCover without overwriting local edits.
                    if existing.userArtistOverride == nil, let override = rec.userArtistOverride {
                        existing.userArtistOverride = override
                    }
                    if existing.channelTitle == nil, let ch = rec.channelTitle {
                        existing.channelTitle = ch
                    }
                    if existing.duration == nil, let dur = rec.duration {
                        existing.duration = dur
                    }
                    if existing.thumbnailURL == nil, let thumb = rec.thumbnailURL {
                        existing.thumbnailURL = thumb
                    }
                    if existing.playbackStartTime == nil, let start = rec.playbackStartTime {
                        existing.playbackStartTime = start
                    }
                    if existing.playbackEndTime == nil, let end = rec.playbackEndTime {
                        existing.playbackEndTime = end
                    }
                    if existing.genreTagsStorage.isEmpty, !rec.genreTagsStorage.isEmpty {
                        existing.genreTagsStorage = rec.genreTagsStorage
                        existing.genreTagsFetchedAt = rec.genreTagsFetchedAt
                    }
                    if existing.officialArtworkURL == nil, let offURL = rec.officialArtworkURL {
                        existing.officialArtworkURL = offURL
                        existing.officialArtworkSource = rec.officialArtworkSource
                        existing.officialArtworkISRC = rec.officialArtworkISRC
                        existing.officialArtworkResolvedAt = rec.officialArtworkResolvedAt
                    }
                    if existing.authoritativeRecommendationTitle == nil {
                        existing.authoritativeRecommendationTitle = rec.authoritativeRecommendationTitle
                        existing.authoritativeRecommendationArtist = rec.authoritativeRecommendationArtist
                    }
                    existing.playCount = max(existing.playCount, rec.playCount)
                    existing.totalListenedDuration = max(existing.totalListenedDuration, rec.totalListenedDuration)
                    if let recLast = rec.lastPlayedAt {
                        existing.lastPlayedAt = existing.lastPlayedAt.map { max($0, recLast) } ?? recLast
                    }
                    existing.dateAdded = min(existing.dateAdded, rec.dateAdded)
                    if existing.customCoverID == nil, let asset = rec.customCoverAsset {
                        let newCoverID = UUID()
                        try installArtworkAsset(
                            asset,
                            to: ArtworkStorage.targetTrackCoverFileURL(for: newCoverID, isGIF: asset.isGIF, in: liveArtworkDir)
                        )
                        existing.customCoverID = newCoverID
                    }
                    existing.refreshNormalizedMetadata()
                } else {
                    var restoredCoverID: UUID? = nil
                    if let asset = rec.customCoverAsset {
                        let coverID = mode == .replace ? (rec.customCoverID ?? UUID()) : UUID()
                        try installArtworkAsset(
                            asset,
                            to: ArtworkStorage.targetTrackCoverFileURL(for: coverID, isGIF: asset.isGIF, in: liveArtworkDir)
                        )
                        restoredCoverID = coverID
                    }
                    let track = Track(
                        title: rec.title,
                        youtubeURL: rec.youtubeURL,
                        youtubeVideoID: videoID,
                        dateAdded: rec.dateAdded,
                        channelTitle: rec.channelTitle,
                        userArtistOverride: rec.userArtistOverride,
                        thumbnailURL: rec.thumbnailURL,
                        duration: rec.duration,
                        metadataLastRefreshed: rec.metadataLastRefreshed,
                        playCount: rec.playCount,
                        totalListenedDuration: rec.totalListenedDuration,
                        lastPlayedAt: rec.lastPlayedAt,
                        playbackStartTime: rec.playbackStartTime,
                        playbackEndTime: rec.playbackEndTime,
                        customCoverID: restoredCoverID,
                        authoritativeRecommendationTitle: rec.authoritativeRecommendationTitle,
                        authoritativeRecommendationArtist: rec.authoritativeRecommendationArtist
                    )
                    track.genreTagsStorage = rec.genreTagsStorage
                    track.genreTagsFetchedAt = rec.genreTagsFetchedAt
                    track.officialArtworkURL = rec.officialArtworkURL
                    track.officialArtworkSource = rec.officialArtworkSource
                    track.officialArtworkISRC = rec.officialArtworkISRC
                    track.officialArtworkResolvedAt = rec.officialArtworkResolvedAt
                    track.refreshNormalizedMetadata()
                    modelContext.insert(track)
                    trackByVideoID[videoID] = track
                    tracksImported += 1
                }
            }

            // Playlists (match by backupID first, then exact name on merge)
            let existingPlaylists = mode == .replace ? [] : (try modelContext.fetch(FetchDescriptor<Playlist>()))
            var playlistByBackupID: [UUID: Playlist] = [:]
            var playlistByName: [String: Playlist] = [:]
            // An album is not the listener's own playlist of the same name, nor another album of that name.
            func key(_ name: String, _ isAlbum: Bool, _ albumID: String?) -> String { isAlbum ? "\(name)\u{1F}\(albumID ?? "")" : name }
            for p in existingPlaylists {
                if let bid = p.backupID { playlistByBackupID[bid] = p }
                let key = key(p.name, !p.songOrder.isEmpty, p.catalogAlbumID)
                if playlistByName[key] == nil { playlistByName[key] = p }
            }

            for rec in snapshot.playlists {
                let targetPlaylist: Playlist
                let recKey = key(rec.name, rec.keepsOrder == true, rec.albumID)
                if let existing = playlistByBackupID[rec.backupID] ?? playlistByName[recKey] {
                    targetPlaylist = existing
                    playlistsReused += 1
                    if existing.backupID == nil { existing.backupID = rec.backupID }
                    if let recLast = rec.lastPlayedAt {
                        existing.lastPlayedAt = existing.lastPlayedAt.map { max($0, recLast) } ?? recLast
                    }
                    if existing.artworkID == nil, let asset = rec.artworkAsset {
                        let newArtID = UUID()
                        try installArtworkAsset(
                            asset,
                            to: ArtworkStorage.targetPlaylistArtworkFileURL(for: newArtID, isGIF: asset.isGIF, in: liveArtworkDir),
                            cropURL: ArtworkStorage.targetPlaylistCropURL(for: newArtID, in: liveArtworkDir)
                        )
                        existing.artworkID = newArtID
                    }
                } else {
                    var artID: UUID? = nil
                    if let asset = rec.artworkAsset {
                        let chosenID = mode == .replace ? (rec.artworkID ?? UUID()) : UUID()
                        try installArtworkAsset(
                            asset,
                            to: ArtworkStorage.targetPlaylistArtworkFileURL(for: chosenID, isGIF: asset.isGIF, in: liveArtworkDir),
                            cropURL: ArtworkStorage.targetPlaylistCropURL(for: chosenID, in: liveArtworkDir)
                        )
                        artID = chosenID
                    }
                    let created = Playlist(
                        name: rec.name,
                        dateCreated: rec.dateCreated,
                        lastPlayedAt: rec.lastPlayedAt,
                        artworkID: artID,
                        backupID: rec.backupID
                    )
                    if rec.keepsOrder == true { created.songOrder = rec.trackVideoIDs.joined(separator: "|") }
                    created.catalogAlbumID = rec.albumID
                    modelContext.insert(created)
                    playlistByBackupID[rec.backupID] = created
                    if playlistByName[recKey] == nil { playlistByName[recKey] = created }
                    targetPlaylist = created
                    playlistsImported += 1
                }

                var memberIDs = Set(targetPlaylist.tracks.map { $0.youtubeVideoID.trimmingCharacters(in: .whitespacesAndNewlines) })
                for rawVID in rec.trackVideoIDs {
                    let vid = rawVID.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !vid.isEmpty, !memberIDs.contains(vid), let track = trackByVideoID[vid] else { continue }
                    targetPlaylist.tracks.append(track)
                    memberIDs.insert(vid)
                }

                if !rec.rejectedKeys.isEmpty {
                    playlistRejectionUpdates.append((playlist: targetPlaylist, keys: rec.rejectedKeys))
                }
            }

            // Listening History (deduped by entry UUID)
            let existingHistoryIDs: Set<UUID> = mode == .replace
                ? []
                : Set((try modelContext.fetch(FetchDescriptor<ListeningHistoryEntry>())).map(\.id))
            var insertedHistoryIDs = existingHistoryIDs
            for rec in snapshot.listeningHistory where insertedHistoryIDs.insert(rec.id).inserted {
                let entry = ListeningHistoryEntry(
                    id: rec.id,
                    youtubeVideoID: rec.youtubeVideoID,
                    canonicalArtist: rec.canonicalArtist,
                    canonicalTitle: rec.canonicalTitle,
                    canonicalIdentityKey: rec.canonicalIdentityKey,
                    artworkURL: rec.artworkURL,
                    playbackSourceRawValue: rec.playbackSourceRawValue,
                    startedAt: rec.startedAt,
                    endedAt: rec.endedAt,
                    lastUpdatedAt: rec.lastUpdatedAt,
                    listenedDuration: rec.listenedDuration,
                    confirmedPlay: rec.confirmedPlay,
                    genreTagsStorage: rec.genreTagsStorage,
                    authoritativeDuration: rec.authoritativeDuration,
                    completionOutcomeRawValue: rec.completionOutcomeRawValue
                )
                entry.signalHygieneFlagsRawValue = rec.signalHygieneFlagsRawValue
                modelContext.insert(entry)
                historyImported += 1
            }

            // Install Radio Station artwork & Library Banner BEFORE final SwiftData commit so failures roll back cleanly.
            var remappedStations: [RadioStation] = []
            let existingStationIDs = Set(env.radioStationStore.stations.map(\.id))
            for var station in snapshot.radioStations {
                let willInstallStation = (mode == .replace) || !existingStationIDs.contains(station.id)
                if willInstallStation,
                   let asset = snapshot.radioStationArtwork[station.id.uuidString.lowercased()]
                {
                    let newArtID = (mode == .replace ? station.artworkID : nil) ?? UUID()
                    try installArtworkAsset(
                        asset,
                        to: ArtworkStorage.targetPlaylistArtworkFileURL(for: newArtID, isGIF: asset.isGIF, in: liveArtworkDir),
                        cropURL: ArtworkStorage.targetPlaylistCropURL(for: newArtID, in: liveArtworkDir)
                    )
                    station.artworkID = newArtID
                } else if willInstallStation {
                    station.artworkID = nil
                }
                remappedStations.append(station)
            }

            let shouldInstallBanner = (mode == .replace)
                || ArtworkStorage.existingBannerFileURL(in: liveArtworkDir) == nil
            if shouldInstallBanner, let bannerAsset = snapshot.preferences.bannerAsset {
                try installArtworkAsset(
                    bannerAsset,
                    to: ArtworkStorage.targetBannerFileURL(isGIF: bannerAsset.isGIF, in: liveArtworkDir),
                    obsoleteURL: ArtworkStorage.targetBannerFileURL(isGIF: !bannerAsset.isGIF, in: liveArtworkDir),
                    cropURL: ArtworkStorage.targetBannerCropURL(in: liveArtworkDir)
                )
            }

            // Commit SwiftData transaction (if this throws, BOTH SwiftData and artwork filesystem roll back!).
            try restoreSaveOverrideForTesting?(modelContext)
            try modelContext.save()

            // 2. SwiftData succeeded! Now apply secondary stores & reload live singletons.
            if mode == .replace {
                env.playlistRejectionStore.pruneOrphanedRejections(keeping: [])
            }
            for (playlist, keys) in playlistRejectionUpdates {
                let pKey = PlaylistRejectionStore.playlistKey(playlist)
                if mode == .replace {
                    env.playlistRejectionStore.replaceRejections(keys, for: pKey)
                } else {
                    let existing = env.playlistRejectionStore.allRejections(for: pKey)
                    let merged = existing + keys.filter { !existing.contains($0) }
                    env.playlistRejectionStore.replaceRejections(merged, for: pKey)
                }
            }

            let radioStationsImported: Int
            if mode == .replace {
                env.radioStationStore.replaceAll(stations: remappedStations, defaults: snapshot.radioDefaults)
                radioStationsImported = remappedStations.count
            } else {
                radioStationsImported = env.radioStationStore.mergeFromBackup(
                    stations: remappedStations,
                    defaults: snapshot.radioDefaults
                )
            }

            if mode == .replace {
                env.recommendationFeedbackStore.replace(with: snapshot.recommendationFeedback)
            } else {
                env.recommendationFeedbackStore.merge(with: snapshot.recommendationFeedback)
            }

            await env.restoreLearnedTaste(snapshot.learnedTaste, mode == .merge)
            await env.restoreLyricsOffsets(snapshot.lyricsManualOffsets, mode == .merge)

            let prefsRestored = applyPreferences(snapshot.preferences, mode: mode)
            ArtworkStorage.clearMemoryCaches()
            env.appearanceSettings.reloadFromDefaults()

            return ShaudiBackupRestoreResult(
                mode: mode,
                tracksImported: tracksImported,
                tracksReused: tracksReused,
                playlistsImported: playlistsImported,
                playlistsReused: playlistsReused,
                historyEntriesImported: historyImported,
                radioStationsImported: radioStationsImported,
                artworkFilesRestored: restoredArtworkCount,
                lyricsOffsetsRestored: snapshot.lyricsManualOffsets.count,
                preferencesRestored: prefsRestored,
                safetyBackupURL: safetyBackupURL,
                warnings: warnings
            )
        } catch {
            modelContext.rollback()
            rollbackFilesystemChanges()
            throw ShaudiBackupArchiveError.restoreFailed(error.localizedDescription)
        }
    }

    private func applyPreferences(_ prefs: ShaudiBackupPreferencesRecord, mode: ShaudiBackupRestoreMode) -> Bool {
        let d = env.userDefaults
        let isReplace = (mode == .replace)

        func setOrFill<T>(_ value: T?, key: String) {
            if isReplace {
                if let value { d.set(value, forKey: key) } else { d.removeObject(forKey: key) }
            } else if d.object(forKey: key) == nil, let value {
                d.set(value, forKey: key)
            }
        }

        setOrFill(prefs.primaryFontRaw, key: Keys.primaryFont)
        setOrFill(prefs.secondaryFontRaw, key: Keys.secondaryFont)
        setOrFill(prefs.primaryColorData, key: Keys.primaryColor)
        setOrFill(prefs.secondaryColorData, key: Keys.secondaryColor)
        setOrFill(prefs.loveLettersEnabled, key: Keys.loveLettersEnabled)
        setOrFill(prefs.shuffleEnabled, key: Keys.shuffleEnabled)
        setOrFill(prefs.repeatMode, key: Keys.repeatMode)
        setOrFill(prefs.collectionSortOption, key: Keys.collectionSortOption)
        setOrFill(prefs.recommendationHybridMode, key: RecommendationHybridMode.defaultsKey)
        setOrFill(prefs.recommendationAcousticMode, key: RecommendationAcousticMode.defaultsKey)
        setOrFill(prefs.recommendationGraphMode, key: RecommendationGraphMode.defaultsKey)

        if isReplace, env.supportsAppIconRestore,
           UIApplication.shared.supportsAlternateIcons,
           UIApplication.shared.alternateIconName != prefs.alternateAppIconName
        {
            UIApplication.shared.setAlternateIconName(prefs.alternateAppIconName) { _ in }
        }
        return true
    }

    // MARK: - Coordinated Destination Delivery & Retention (Keep 3 Most Recent)

    @discardableResult
    private func deliverArchiveToLocalFolder(
        stagedArchiveURL: URL,
        filename: String,
        directory: URL,
        retainCount: Int,
        prefix: String,
        excludeFromDeviceBackup: Bool
    ) async throws -> URL {
        try await Task.detached(priority: .utility) {
            let fm = FileManager.default
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            if excludeFromDeviceBackup {
                DeviceBackupExclusion.exclude(directory)
            }
            let targetURL = directory.appendingPathComponent(filename)
            if fm.fileExists(atPath: targetURL.path) {
                try fm.removeItem(at: targetURL)
            }
            try fm.moveItem(at: stagedArchiveURL, to: targetURL)
            if excludeFromDeviceBackup {
                DeviceBackupExclusion.exclude(targetURL)
            }
            Self.pruneOldBackups(in: directory, prefix: prefix, keeping: retainCount)
            return targetURL
        }.value
    }

    private func deliverArchiveToBookmarkedFolder(
        stagedArchiveURL: URL,
        filename: String,
        bookmarkData: Data
    ) async throws {
        let refreshedBookmark: Data? = try await Task.detached(priority: .utility) {
            var isStale = false
            let folderURL = try URL(
                resolvingBookmarkData: bookmarkData,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            let accessed = folderURL.startAccessingSecurityScopedResource()
            defer { if accessed { folderURL.stopAccessingSecurityScopedResource() } }

            var refreshed: Data?
            if isStale {
                refreshed = try? folderURL.bookmarkData(
                    options: .minimalBookmark,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
            }

            let targetURL = folderURL.appendingPathComponent(filename)
            var coordinationError: NSError?
            var writeError: Error?
            let coordinator = NSFileCoordinator()
            coordinator.coordinate(writingItemAt: targetURL, options: .forReplacing, error: &coordinationError) { coordinatedURL in
                do {
                    let fm = FileManager.default
                    if fm.fileExists(atPath: coordinatedURL.path) {
                        try fm.removeItem(at: coordinatedURL)
                    }
                    try fm.copyItem(at: stagedArchiveURL, to: coordinatedURL)
                } catch {
                    writeError = error
                }
            }
            if let coordinationError { throw coordinationError }
            if let writeError { throw writeError }

            Self.pruneOldBackups(
                in: folderURL,
                prefix: Self.automaticBackupPrefix,
                keeping: Self.retainedAutomaticBackups,
                useCoordinator: true
            )
            return refreshed
        }.value

        if let refreshedBookmark {
            env.userDefaults.set(refreshedBookmark, forKey: Keys.folderBookmark)
        }
    }

    private nonisolated static func pruneOldBackups(
        in directory: URL,
        prefix: String,
        keeping retainCount: Int,
        useCoordinator: Bool = false
    ) {
        let items = scanBackupDirectory(directory, prefix: prefix, kind: .automatic, isCustom: useCoordinator)
        guard items.count > retainCount else { return }
        let fm = FileManager.default
        for obsolete in items.dropFirst(retainCount) {
            if useCoordinator {
                var coordErr: NSError?
                NSFileCoordinator().coordinate(writingItemAt: obsolete.url, options: .forDeleting, error: &coordErr) { url in
                    try? fm.removeItem(at: url)
                }
            } else {
                try? fm.removeItem(at: obsolete.url)
            }
        }
    }

    private nonisolated static func scanBackupDirectory(
        _ directory: URL,
        prefix: String,
        kind: ShaudiBackupKind,
        isCustom: Bool
    ) -> [ShaudiStoredBackupFile] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey]
        ) else { return [] }

        return urls.compactMap { url -> ShaudiStoredBackupFile? in
            let name = url.lastPathComponent
            guard name.hasPrefix(prefix), url.pathExtension.lowercased() == fileExtension else { return nil }
            let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey])
            let created = vals?.contentModificationDate ?? vals?.creationDate ?? .distantPast
            let size = Int64(vals?.fileSize ?? 0)
            return ShaudiStoredBackupFile(
                id: "\(isCustom ? "custom" : "local"):\(name)",
                url: url,
                filename: name,
                createdAt: created,
                fileSizeBytes: size,
                kind: kind,
                isInCustomFolder: isCustom
            )
        }.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
            return lhs.filename > rhs.filename
        }
    }

    private nonisolated static func scanBookmarkedDirectory(
        bookmarkData: Data,
        prefix: String
    ) -> [ShaudiStoredBackupFile] {
        var isStale = false
        guard let folderURL = try? URL(
            resolvingBookmarkData: bookmarkData,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else { return [] }
        let accessed = folderURL.startAccessingSecurityScopedResource()
        defer { if accessed { folderURL.stopAccessingSecurityScopedResource() } }
        return scanBackupDirectory(folderURL, prefix: prefix, kind: .automatic, isCustom: true)
    }

    private func withCoordinatedRead<T: Sendable>(
        at url: URL,
        operation: @escaping @Sendable (URL) throws -> T
    ) async throws -> T {
        let folderBookmark = env.userDefaults.data(forKey: Keys.folderBookmark)
        return try await Task.detached(priority: .userInitiated) {
            let accessedFile = url.startAccessingSecurityScopedResource()
            defer { if accessedFile { url.stopAccessingSecurityScopedResource() } }

            // If reading a child file from Backup History inside the user's bookmarked folder,
            // iOS requires security-scoped access on the parent folder bookmark.
            var accessedParentFolder: URL?
            if !accessedFile, let folderBookmark {
                var isStale = false
                if let folderURL = try? URL(
                    resolvingBookmarkData: folderBookmark,
                    options: [],
                    relativeTo: nil,
                    bookmarkDataIsStale: &isStale
                ) {
                    let filePath = url.standardizedFileURL.path
                    let folderPath = folderURL.standardizedFileURL.path
                    if filePath == folderPath || filePath.hasPrefix(folderPath + "/") {
                        if folderURL.startAccessingSecurityScopedResource() {
                            accessedParentFolder = folderURL
                        }
                    }
                }
            }
            defer { accessedParentFolder?.stopAccessingSecurityScopedResource() }

            var coordinationError: NSError?
            var result: Result<T, Error>?
            let coordinator = NSFileCoordinator()
            coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError) { readableURL in
                result = Result { try operation(readableURL) }
            }
            if let coordinationError {
                throw ShaudiBackupArchiveError.unreadableFile(coordinationError.localizedDescription)
            }
            guard let result else {
                throw ShaudiBackupArchiveError.unreadableFile("Save it to Files, then choose it again.")
            }
            return try result.get()
        }.value
    }

    // MARK: - Helpers & Status

    private nonisolated static func loadCrop(at url: URL) -> ArtworkCrop? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(ArtworkCrop.self, from: data)
    }

    private static func manualFilename(date: Date) -> String {
        "Shaudi Backup \(filenameTimestamp(date)).\(fileExtension)"
    }

    private static func automaticFilename(date: Date) -> String {
        "\(automaticBackupPrefix)\(filenameTimestamp(date)).\(fileExtension)"
    }

    private static func safetyFilename(date: Date) -> String {
        "\(safetyBackupPrefix)\(filenameTimestamp(date)).\(fileExtension)"
    }

    private static func filenameTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return formatter.string(from: date)
    }

    private func beginOperation(_ label: String) {
        status.isBusy = true
        status.activeOperationLabel = label
    }

    private func endOperation() {
        status.isBusy = false
        status.activeOperationLabel = nil
    }

    private func refreshStatusMetadata() {
        var next = Self.loadInitialStatus(from: env.userDefaults)
        next.automaticBackupCount = automaticBackups.count
        next.safetyBackupCount = safetyBackups.count
        next.isBusy = status.isBusy
        next.activeOperationLabel = status.activeOperationLabel
        status = next
    }

    private static func loadInitialStatus(from defaults: UserDefaults) -> ShaudiBackupStatusSnapshot {
        let enabled = defaults.object(forKey: Keys.autoEnabled) as? Bool ?? true
        let hasBookmark = defaults.data(forKey: Keys.folderBookmark) != nil
        let folderName = defaults.string(forKey: Keys.folderDisplayName)
        let isICloudDrive = hasBookmark ? defaults.bool(forKey: Keys.folderIsICloudDrive) : false
        let warning = defaults.string(forKey: Keys.destinationWarning)
        let lastManual = defaults.double(forKey: Keys.lastManualAt)
        let lastAuto = defaults.double(forKey: Keys.lastAutoAt)
        let lastOutcome = defaults.string(forKey: Keys.lastAutoOutcome).flatMap(ShaudiAutoBackupRunOutcome.init(rawValue:))

        let lastAutoDate: Date? = lastAuto > 0 ? Date(timeIntervalSince1970: lastAuto) : nil
        let nextDue: Date? = enabled
            ? (lastAutoDate?.addingTimeInterval(weeklyInterval) ?? Date())
            : nil

        return ShaudiBackupStatusSnapshot(
            automaticBackupEnabled: enabled,
            destinationKind: hasBookmark ? .bookmarkedFolder : .localDocumentsFolder,
            customFolderDisplayName: hasBookmark ? folderName : nil,
            customFolderIsICloudDrive: isICloudDrive,
            destinationWarning: warning,
            lastManualBackupAt: lastManual > 0 ? Date(timeIntervalSince1970: lastManual) : nil,
            lastAutomaticBackupAt: lastAutoDate,
            lastAutomaticOutcome: lastOutcome,
            nextAutomaticBackupDueAt: nextDue,
            automaticBackupCount: 0,
            safetyBackupCount: 0,
            isBusy: false,
            activeOperationLabel: nil
        )
    }
}
