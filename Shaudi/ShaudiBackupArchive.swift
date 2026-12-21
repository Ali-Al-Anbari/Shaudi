//
//  ShaudiBackupArchive.swift
//  Shaudi
//
//  Versioned, portable, streaming .shaudibackup archive format using built-in Apple frameworks
//  (Foundation, Compression, CryptoKit). Zero third-party dependencies.
//

import Compression
import CryptoKit
import Foundation
import UniformTypeIdentifiers

extension UTType {
    nonisolated static let shaudiBackup = UTType(exportedAs: "com.shaudi.backup", conformingTo: .data)
}

// MARK: - Public Contract Types

nonisolated enum ShaudiBackupKind: String, Codable, Equatable, Sendable {
    case manual
    case automatic
    case preRestoreSafety
}

nonisolated enum ShaudiBackupRestoreMode: String, CaseIterable, Identifiable, Sendable {
    case merge
    case replace

    var id: String { rawValue }
}

nonisolated enum ShaudiBackupDestinationKind: String, Codable, Equatable, Sendable {
    case localDocumentsFolder
    case bookmarkedFolder
}

nonisolated struct ShaudiBackupSummary: Codable, Equatable, Sendable {
    let trackCount: Int
    let playlistCount: Int
    let listeningHistoryCount: Int
    let radioStationCount: Int
    let artworkFileCount: Int
    let animatedGIFCount: Int
    let lyricsOffsetCount: Int
    let hasLibraryBanner: Bool
    let hasLearnedTaste: Bool
    let hasRecommendationFeedback: Bool
    let hasPreferences: Bool
    let totalPayloadBytes: Int64
}

nonisolated struct ShaudiBackupManifestEntry: Codable, Equatable, Sendable {
    let path: String
    let byteSize: Int64
    let sha256: String
    let compression: String // "none" or "lzfse"
}

nonisolated struct ShaudiBackupManifest: Codable, Equatable, Sendable {
    static let currentFormatVersion = 1
    static let currentSchemaVersion = 1

    let formatVersion: Int
    let schemaVersion: Int
    let createdAt: Date
    let kind: ShaudiBackupKind
    let appVersion: String
    let deviceName: String
    let contentFingerprint: String
    let summary: ShaudiBackupSummary
    let entries: [ShaudiBackupManifestEntry]
}

nonisolated struct ShaudiBackupArchivePreview: Equatable, Sendable {
    let fileURL: URL
    let fileSizeBytes: Int64
    let formatVersion: Int
    let createdAt: Date
    let kind: ShaudiBackupKind
    let appVersion: String
    let deviceName: String
    let summary: ShaudiBackupSummary
    let contentFingerprint: String
}

nonisolated struct ShaudiBackupRestoreResult: Equatable, Sendable {
    let mode: ShaudiBackupRestoreMode
    let tracksImported: Int
    let tracksReused: Int
    let playlistsImported: Int
    let playlistsReused: Int
    let historyEntriesImported: Int
    let radioStationsImported: Int
    let artworkFilesRestored: Int
    let lyricsOffsetsRestored: Int
    let preferencesRestored: Bool
    let safetyBackupURL: URL?
    let warnings: [String]
}

nonisolated struct ShaudiStoredBackupFile: Identifiable, Equatable, Sendable {
    let id: String
    let url: URL
    let filename: String
    let createdAt: Date
    let fileSizeBytes: Int64
    let kind: ShaudiBackupKind
    let isInCustomFolder: Bool
}

nonisolated enum ShaudiAutoBackupRunOutcome: String, Codable, Equatable, Sendable {
    case created
    case skippedNotDue
    case skippedNoChanges
    case skippedPlaybackBusy
    case skippedDisabled
    case fellBackToLocal
    case failed
}

nonisolated struct ShaudiBackupStatusSnapshot: Equatable, Sendable {
    var automaticBackupEnabled: Bool
    var destinationKind: ShaudiBackupDestinationKind
    var customFolderDisplayName: String?
    var customFolderIsICloudDrive: Bool
    var destinationWarning: String?
    var lastManualBackupAt: Date?
    var lastAutomaticBackupAt: Date?
    var lastAutomaticOutcome: ShaudiAutoBackupRunOutcome?
    var nextAutomaticBackupDueAt: Date?
    var automaticBackupCount: Int
    var safetyBackupCount: Int
    var isBusy: Bool
    var activeOperationLabel: String?
}

nonisolated enum ShaudiBackupArchiveError: LocalizedError, Equatable, Sendable {
    case unreadableFile(String)
    case unsupportedFormatVersion(Int)
    case unsupportedSchemaVersion(Int)
    case malformedArchive(String)
    case unsafeEntryPath(String)
    case sizeLimitExceeded(String)
    case checksumMismatch(String)
    case missingExpectedEntry(String)
    case unexpectedEntry(String)
    case compressionFailed
    case decompressionFailed
    case safetyBackupFailed(String)
    case restoreFailed(String)
    case destinationUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .unreadableFile(let msg): return "Could not open the backup file: \(msg)"
        case .unsupportedFormatVersion(let v): return "This backup uses format version \(v), which requires a newer version of Shaudi."
        case .unsupportedSchemaVersion(let v): return "This backup uses data schema version \(v), which requires a newer version of Shaudi."
        case .malformedArchive(let msg): return "The backup archive is damaged or incomplete (\(msg))."
        case .unsafeEntryPath(let path): return "The backup archive contains an unsafe path (\(path)) and was rejected."
        case .sizeLimitExceeded(let msg): return "The backup archive exceeds safety size limits (\(msg))."
        case .checksumMismatch(let path): return "Integrity check failed for \(path). The backup file may be corrupted."
        case .missingExpectedEntry(let path): return "The backup archive is missing required data (\(path))."
        case .unexpectedEntry(let path): return "The backup archive contains an unexpected entry (\(path))."
        case .compressionFailed: return "Failed to compress backup data."
        case .decompressionFailed: return "Failed to decompress backup data."
        case .safetyBackupFailed(let msg): return "Could not create a pre-restore safety backup: \(msg)"
        case .restoreFailed(let msg): return "Restore failed and your previous data was kept intact: \(msg)"
        case .destinationUnavailable(let msg): return "Backup folder is unavailable: \(msg)"
        }
    }
}

// MARK: - Complete Snapshot Schema

nonisolated struct ShaudiBackupArtworkRef: Codable, Equatable, Sendable {
    let sha256: String
    let ext: String
    let isGIF: Bool
    let crop: ArtworkCrop?

    var archivePath: String {
        "payload/artwork/\(sha256).\(ext)"
    }
}

nonisolated struct ShaudiBackupTrackRecord: Codable, Equatable, Sendable {
    let youtubeVideoID: String
    let youtubeURL: URL
    let title: String
    let dateAdded: Date
    let channelTitle: String?
    let userArtistOverride: String?
    let thumbnailURL: URL?
    let duration: TimeInterval?
    let metadataLastRefreshed: Date?
    let playCount: Int
    let totalListenedDuration: TimeInterval
    let lastPlayedAt: Date?
    let genreTagsStorage: String
    let genreTagsFetchedAt: Date?
    let playbackStartTime: Double?
    let playbackEndTime: Double?
    let customCoverID: UUID?
    let customCoverAsset: ShaudiBackupArtworkRef?
    let officialArtworkURL: URL?
    let officialArtworkSource: String?
    let officialArtworkISRC: String?
    let officialArtworkResolvedAt: Date?
    let authoritativeRecommendationTitle: String?
    let authoritativeRecommendationArtist: String?
}

nonisolated struct ShaudiBackupPlaylistRecord: Codable, Equatable, Sendable {
    let backupID: UUID
    let name: String
    let dateCreated: Date
    let lastPlayedAt: Date?
    let artworkID: UUID?
    let artworkAsset: ShaudiBackupArtworkRef?
    /// Track video IDs in exact playback order.
    let trackVideoIDs: [String]
    /// Per-playlist recommendation rejection keys.
    let rejectedKeys: [String]
}

nonisolated struct ShaudiBackupHistoryRecord: Codable, Equatable, Sendable {
    let id: UUID
    let youtubeVideoID: String
    let canonicalArtist: String
    let canonicalTitle: String
    let canonicalIdentityKey: String
    let artworkURL: URL?
    let playbackSourceRawValue: String
    let startedAt: Date
    let endedAt: Date?
    let lastUpdatedAt: Date
    let listenedDuration: TimeInterval
    let confirmedPlay: Bool
    let genreTagsStorage: String
    let authoritativeDuration: TimeInterval?
    let completionOutcomeRawValue: String?
    let signalHygieneFlagsRawValue: Int
}

nonisolated struct ShaudiBackupPreferencesRecord: Codable, Equatable, Sendable {
    let primaryFontRaw: String?
    let secondaryFontRaw: String?
    let primaryColorData: Data?
    let secondaryColorData: Data?
    let loveLettersEnabled: Bool?
    let shuffleEnabled: Bool?
    let repeatMode: String?
    let collectionSortOption: String?
    let recommendationHybridMode: String?
    let recommendationAcousticMode: String?
    let recommendationGraphMode: String?
    let alternateAppIconName: String?
    let bannerAsset: ShaudiBackupArtworkRef?
}

nonisolated struct ShaudiBackupSnapshot: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let tracks: [ShaudiBackupTrackRecord]
    let playlists: [ShaudiBackupPlaylistRecord]
    let listeningHistory: [ShaudiBackupHistoryRecord]
    let radioStations: [RadioStation]
    /// Keyed by RadioStation.id UUID string so JSON keys stay standard strings.
    let radioStationArtwork: [String: ShaudiBackupArtworkRef]
    let radioDefaults: RadioTuning
    let recommendationFeedback: RecommendationFeedbackSnapshot
    let learnedTaste: TasteState
    let lyricsManualOffsets: [String: TimeInterval]
    let preferences: ShaudiBackupPreferencesRecord
}

// MARK: - Streaming LZFSE Compression & POSIX USTAR Archive Engine

nonisolated enum ShaudiBackupArchive {
    static let manifestPath = "manifest.json"
    static let snapshotPath = "payload/snapshot.json.lzfse"
    static let artworkPrefix = "payload/artwork/"

    // Hard safety bounds enforced while streaming before allocating memory.
    static let maxManifestBytes: Int64 = 4 * 1024 * 1024
    static let maxCompressedSnapshotBytes: Int64 = 32 * 1024 * 1024
    static let maxDecompressedSnapshotBytes: Int64 = 128 * 1024 * 1024
    static let maxArtworkFileBytes: Int64 = 25 * 1024 * 1024
    static let maxTotalArchiveBytes: Int64 = 512 * 1024 * 1024
    static let maxEntryCount = 10_000

    private static let ioChunkSize = 64 * 1024

    struct ArtworkSourceFile: Sendable {
        let archivePath: String
        let sourceURL: URL
        let sha256: String
        let byteSize: Int64
    }

    struct ExtractedArchive: Sendable {
        let preview: ShaudiBackupArchivePreview
        let manifest: ShaudiBackupManifest
        let snapshot: ShaudiBackupSnapshot
        let extractedArtworkDirectory: URL
    }

    // MARK: Streaming Export

    static func writeArchive(
        snapshot: ShaudiBackupSnapshot,
        artworkFiles: [ArtworkSourceFile],
        kind: ShaudiBackupKind,
        appVersion: String,
        deviceName: String,
        contentFingerprint: String,
        summary: ShaudiBackupSummary,
        createdAt: Date = .now,
        to destinationURL: URL
    ) throws -> ShaudiBackupArchivePreview {
        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory
            .appendingPathComponent("ShaudiBackupWrite-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        // 1. Encode snapshot JSON & stream-compress with LZFSE to temp file.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let rawSnapshotURL = stagingDir.appendingPathComponent("snapshot.json")
        let compressedSnapshotURL = stagingDir.appendingPathComponent("snapshot.json.lzfse")
        let snapshotData = try encoder.encode(snapshot)
        try snapshotData.write(to: rawSnapshotURL, options: .atomic)

        let compressedStats = try compressFileLZFSE(from: rawSnapshotURL, to: compressedSnapshotURL)
        try? fm.removeItem(at: rawSnapshotURL)
        guard compressedStats.byteSize <= maxCompressedSnapshotBytes else {
            throw ShaudiBackupArchiveError.sizeLimitExceeded("snapshot exceeds 32 MB compressed limit")
        }

        // 2. Build manifest with exact SHA-256 checksums and byte sizes.
        var manifestEntries: [ShaudiBackupManifestEntry] = [
            ShaudiBackupManifestEntry(
                path: snapshotPath,
                byteSize: compressedStats.byteSize,
                sha256: compressedStats.sha256,
                compression: "lzfse"
            )
        ]
        var seenArtworkPaths = Set<String>()
        var orderedArtwork: [ArtworkSourceFile] = []
        for art in artworkFiles.sorted(by: { $0.archivePath < $1.archivePath }) {
            guard seenArtworkPaths.insert(art.archivePath).inserted else { continue }
            guard isValidEntryPath(art.archivePath) else {
                throw ShaudiBackupArchiveError.unsafeEntryPath(art.archivePath)
            }
            guard art.byteSize <= maxArtworkFileBytes else {
                throw ShaudiBackupArchiveError.sizeLimitExceeded("\(art.archivePath) exceeds 25 MB limit")
            }
            orderedArtwork.append(art)
            manifestEntries.append(ShaudiBackupManifestEntry(
                path: art.archivePath,
                byteSize: art.byteSize,
                sha256: art.sha256,
                compression: "none"
            ))
        }

        let totalPayloadBytes = manifestEntries.reduce(Int64(0)) { $0 + $1.byteSize }
        let finalSummary = ShaudiBackupSummary(
            trackCount: summary.trackCount,
            playlistCount: summary.playlistCount,
            listeningHistoryCount: summary.listeningHistoryCount,
            radioStationCount: summary.radioStationCount,
            artworkFileCount: orderedArtwork.count,
            animatedGIFCount: summary.animatedGIFCount,
            lyricsOffsetCount: summary.lyricsOffsetCount,
            hasLibraryBanner: summary.hasLibraryBanner,
            hasLearnedTaste: summary.hasLearnedTaste,
            hasRecommendationFeedback: summary.hasRecommendationFeedback,
            hasPreferences: summary.hasPreferences,
            totalPayloadBytes: totalPayloadBytes
        )

        let manifest = ShaudiBackupManifest(
            formatVersion: ShaudiBackupManifest.currentFormatVersion,
            schemaVersion: ShaudiBackupManifest.currentSchemaVersion,
            createdAt: createdAt,
            kind: kind,
            appVersion: appVersion,
            deviceName: deviceName,
            contentFingerprint: contentFingerprint,
            summary: finalSummary,
            entries: manifestEntries
        )
        let manifestData = try encoder.encode(manifest)
        guard Int64(manifestData.count) <= maxManifestBytes else {
            throw ShaudiBackupArchiveError.sizeLimitExceeded("manifest exceeds 4 MB limit")
        }

        // 3. Stream USTAR tar archive (manifest FIRST for <2 ms previews).
        let tempArchiveURL = stagingDir.appendingPathComponent("archive.shaudibackup.tmp")
        fm.createFile(atPath: tempArchiveURL.path, contents: nil)
        let writer = try FileHandle(forWritingTo: tempArchiveURL)
        do {
            try writeTarDataEntry(path: manifestPath, data: manifestData, mtime: createdAt, to: writer)
            try writeTarFileEntry(
                path: snapshotPath,
                sourceURL: compressedSnapshotURL,
                byteSize: compressedStats.byteSize,
                mtime: createdAt,
                to: writer
            )
            for art in orderedArtwork {
                try writeTarFileEntry(
                    path: art.archivePath,
                    sourceURL: art.sourceURL,
                    byteSize: art.byteSize,
                    mtime: createdAt,
                    to: writer
                )
            }
            // POSIX tar EOF marker: two 512-byte zero blocks.
            try writer.write(contentsOf: Data(count: 1024))
            try writer.synchronize()
            try writer.close()
        } catch {
            try? writer.close()
            throw error
        }

        // 4. Move atomically into final destination.
        try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        try fm.moveItem(at: tempArchiveURL, to: destinationURL)

        let fileSize = (try? destinationURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        return ShaudiBackupArchivePreview(
            fileURL: destinationURL,
            fileSizeBytes: fileSize,
            formatVersion: manifest.formatVersion,
            createdAt: manifest.createdAt,
            kind: manifest.kind,
            appVersion: manifest.appVersion,
            deviceName: manifest.deviceName,
            summary: manifest.summary,
            contentFingerprint: manifest.contentFingerprint
        )
    }

    // MARK: Fast Preview (<2 ms — reads ONLY entry #1 manifest.json)

    static func readPreview(at archiveURL: URL) throws -> ShaudiBackupArchivePreview {
        let fileSize = try validatedArchiveSize(at: archiveURL)
        let reader: FileHandle
        do {
            reader = try FileHandle(forReadingFrom: archiveURL)
        } catch {
            throw ShaudiBackupArchiveError.unreadableFile(error.localizedDescription)
        }
        defer { try? reader.close() }

        guard let header = try readNextTarHeader(from: reader) else {
            throw ShaudiBackupArchiveError.malformedArchive("empty archive")
        }
        guard header.path == manifestPath else {
            throw ShaudiBackupArchiveError.malformedArchive("first entry must be \(manifestPath)")
        }
        guard header.size > 0, header.size <= maxManifestBytes else {
            throw ShaudiBackupArchiveError.sizeLimitExceeded("manifest size \(header.size)")
        }
        let manifestData = try readExact(count: Int(header.size), from: reader)
        let manifest = try decodeManifest(manifestData)
        return ShaudiBackupArchivePreview(
            fileURL: archiveURL,
            fileSizeBytes: fileSize,
            formatVersion: manifest.formatVersion,
            createdAt: manifest.createdAt,
            kind: manifest.kind,
            appVersion: manifest.appVersion,
            deviceName: manifest.deviceName,
            summary: manifest.summary,
            contentFingerprint: manifest.contentFingerprint
        )
    }

    // MARK: Full Streaming Verification & Optional Extraction

    static func verifyArchive(at archiveURL: URL) throws -> ShaudiBackupArchivePreview {
        let verified = try verifyOrExtract(at: archiveURL, extractDirectory: nil)
        return verified.preview
    }

    static func verifyAndExtract(at archiveURL: URL, into stagingDirectory: URL) throws -> ExtractedArchive {
        try FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        let result = try verifyOrExtract(at: archiveURL, extractDirectory: stagingDirectory)
        guard let snapshot = result.snapshot, let artworkDir = result.artworkDir else {
            throw ShaudiBackupArchiveError.missingExpectedEntry(snapshotPath)
        }
        return ExtractedArchive(
            preview: result.preview,
            manifest: result.manifest,
            snapshot: snapshot,
            extractedArtworkDirectory: artworkDir
        )
    }

    private static func verifyOrExtract(
        at archiveURL: URL,
        extractDirectory: URL?
    ) throws -> (preview: ShaudiBackupArchivePreview, manifest: ShaudiBackupManifest, snapshot: ShaudiBackupSnapshot?, artworkDir: URL?) {
        let fileSize = try validatedArchiveSize(at: archiveURL)
        let reader: FileHandle
        do {
            reader = try FileHandle(forReadingFrom: archiveURL)
        } catch {
            throw ShaudiBackupArchiveError.unreadableFile(error.localizedDescription)
        }
        defer { try? reader.close() }

        // Entry #1 must be manifest.json
        guard let firstHeader = try readNextTarHeader(from: reader) else {
            throw ShaudiBackupArchiveError.malformedArchive("empty archive")
        }
        guard firstHeader.path == manifestPath else {
            throw ShaudiBackupArchiveError.malformedArchive("first entry must be \(manifestPath)")
        }
        guard firstHeader.size > 0, firstHeader.size <= maxManifestBytes else {
            throw ShaudiBackupArchiveError.sizeLimitExceeded("manifest size \(firstHeader.size)")
        }
        let manifestData = try readExact(count: Int(firstHeader.size), from: reader)
        try skipTarPadding(forSize: firstHeader.size, from: reader)
        let manifest = try decodeManifest(manifestData)

        guard manifest.entries.count <= maxEntryCount else {
            throw ShaudiBackupArchiveError.sizeLimitExceeded("entry count exceeds \(maxEntryCount)")
        }
        var expectedByPath: [String: ShaudiBackupManifestEntry] = [:]
        for entry in manifest.entries {
            guard isValidEntryPath(entry.path) else {
                throw ShaudiBackupArchiveError.unsafeEntryPath(entry.path)
            }
            expectedByPath[entry.path] = entry
        }
        guard expectedByPath[snapshotPath] != nil else {
            throw ShaudiBackupArchiveError.missingExpectedEntry(snapshotPath)
        }

        let fm = FileManager.default
        let artworkOutDir = extractDirectory?.appendingPathComponent("artwork", isDirectory: true)
        if let artworkOutDir {
            try fm.createDirectory(at: artworkOutDir, withIntermediateDirectories: true)
        }
        let compressedSnapshotOutURL = extractDirectory?.appendingPathComponent("snapshot.json.lzfse")

        var seenPaths = Set<String>()
        var totalPayloadRead: Int64 = 0
        var entryCount = 0

        while let header = try readNextTarHeader(from: reader) {
            entryCount += 1
            guard entryCount <= maxEntryCount else {
                throw ShaudiBackupArchiveError.sizeLimitExceeded("archive contains more than \(maxEntryCount) entries")
            }
            guard isValidEntryPath(header.path) else {
                throw ShaudiBackupArchiveError.unsafeEntryPath(header.path)
            }
            guard let expected = expectedByPath[header.path] else {
                throw ShaudiBackupArchiveError.unexpectedEntry(header.path)
            }
            guard seenPaths.insert(header.path).inserted else {
                throw ShaudiBackupArchiveError.malformedArchive("duplicate entry \(header.path)")
            }
            guard header.size == expected.byteSize else {
                throw ShaudiBackupArchiveError.checksumMismatch("\(header.path) (size mismatch)")
            }
            let maxForEntry: Int64 = header.path == snapshotPath ? maxCompressedSnapshotBytes : maxArtworkFileBytes
            guard header.size <= maxForEntry else {
                throw ShaudiBackupArchiveError.sizeLimitExceeded("\(header.path) exceeds entry cap")
            }
            totalPayloadRead += header.size
            guard totalPayloadRead <= maxTotalArchiveBytes else {
                throw ShaudiBackupArchiveError.sizeLimitExceeded("archive payload exceeds 512 MB")
            }

            let targetOutputURL: URL?
            if header.path == snapshotPath {
                targetOutputURL = compressedSnapshotOutURL
            } else if let artworkOutDir {
                let filename = URL(fileURLWithPath: header.path).lastPathComponent
                targetOutputURL = artworkOutDir.appendingPathComponent(filename)
            } else {
                targetOutputURL = nil
            }

            let actualHash = try streamVerifyEntry(
                byteSize: header.size,
                from: reader,
                writeTo: targetOutputURL
            )
            try skipTarPadding(forSize: header.size, from: reader)
            guard actualHash == expected.sha256 else {
                throw ShaudiBackupArchiveError.checksumMismatch(header.path)
            }
        }

        for expected in manifest.entries where !seenPaths.contains(expected.path) {
            throw ShaudiBackupArchiveError.missingExpectedEntry(expected.path)
        }

        var decodedSnapshot: ShaudiBackupSnapshot?
        if let compressedSnapshotOutURL, let extractDirectory {
            let decompressedURL = extractDirectory.appendingPathComponent("snapshot.json")
            try decompressFileLZFSE(
                from: compressedSnapshotOutURL,
                to: decompressedURL,
                maxOutputBytes: maxDecompressedSnapshotBytes
            )
            let data = try Data(contentsOf: decompressedURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            do {
                decodedSnapshot = try decoder.decode(ShaudiBackupSnapshot.self, from: data)
            } catch {
                throw ShaudiBackupArchiveError.malformedArchive("invalid snapshot JSON: \(error.localizedDescription)")
            }
            try? fm.removeItem(at: compressedSnapshotOutURL)
            try? fm.removeItem(at: decompressedURL)
        }

        let preview = ShaudiBackupArchivePreview(
            fileURL: archiveURL,
            fileSizeBytes: fileSize,
            formatVersion: manifest.formatVersion,
            createdAt: manifest.createdAt,
            kind: manifest.kind,
            appVersion: manifest.appVersion,
            deviceName: manifest.deviceName,
            summary: manifest.summary,
            contentFingerprint: manifest.contentFingerprint
        )
        return (preview, manifest, decodedSnapshot, artworkOutDir)
    }

    // MARK: Hashing & Streaming Helpers

    static func sha256OfFile(at url: URL) throws -> (sha256: String, byteSize: Int64) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var total: Int64 = 0
        while let chunk = try handle.read(upToCount: ioChunkSize), !chunk.isEmpty {
            hasher.update(data: chunk)
            total += Int64(chunk.count)
        }
        return (hasher.finalize().map { String(format: "%02x", $0) }.joined(), total)
    }

    static func isValidEntryPath(_ path: String) -> Bool {
        if path == snapshotPath { return true }
        guard path.hasPrefix(artworkPrefix),
              !path.contains(".."),
              !path.contains("\\"),
              !path.hasPrefix("/")
        else { return false }
        let suffix = String(path.dropFirst(artworkPrefix.count))
        guard !suffix.contains("/") else { return false }
        let parts = suffix.split(separator: ".")
        guard parts.count == 2 else { return false }
        let hex = parts[0]
        let ext = parts[1].lowercased()
        guard hex.count == 64,
              hex.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }),
              ["jpg", "jpeg", "png", "gif"].contains(ext)
        else { return false }
        return true
    }

    private static func validatedArchiveSize(at url: URL) throws -> Int64 {
        let values: URLResourceValues
        do {
            values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        } catch {
            throw ShaudiBackupArchiveError.unreadableFile(error.localizedDescription)
        }
        guard values.isRegularFile != false else {
            throw ShaudiBackupArchiveError.unreadableFile("not a regular file")
        }
        let size = Int64(values.fileSize ?? 0)
        guard size >= 512 else {
            throw ShaudiBackupArchiveError.malformedArchive("file too small")
        }
        guard size <= maxTotalArchiveBytes else {
            throw ShaudiBackupArchiveError.sizeLimitExceeded("file exceeds 512 MB limit")
        }
        return size
    }

    private static func decodeManifest(_ data: Data) throws -> ShaudiBackupManifest {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest: ShaudiBackupManifest
        do {
            manifest = try decoder.decode(ShaudiBackupManifest.self, from: data)
        } catch {
            throw ShaudiBackupArchiveError.malformedArchive("invalid manifest JSON")
        }
        guard manifest.formatVersion == ShaudiBackupManifest.currentFormatVersion else {
            throw ShaudiBackupArchiveError.unsupportedFormatVersion(manifest.formatVersion)
        }
        guard manifest.schemaVersion <= ShaudiBackupManifest.currentSchemaVersion else {
            throw ShaudiBackupArchiveError.unsupportedSchemaVersion(manifest.schemaVersion)
        }
        return manifest
    }

    // MARK: Streaming LZFSE (Apple Compression Framework)

    private static func compressFileLZFSE(from sourceURL: URL, to destinationURL: URL) throws -> (sha256: String, byteSize: Int64) {
        let fm = FileManager.default
        fm.createFile(atPath: destinationURL.path, contents: nil)
        let reader = try FileHandle(forReadingFrom: sourceURL)
        let writer = try FileHandle(forWritingTo: destinationURL)
        defer {
            try? reader.close()
            try? writer.close()
        }

        let dummyPtr = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { dummyPtr.deallocate() }
        var stream = compression_stream(
            dst_ptr: dummyPtr, dst_size: 0,
            src_ptr: dummyPtr, src_size: 0,
            state: nil
        )
        guard compression_stream_init(&stream, COMPRESSION_STREAM_ENCODE, COMPRESSION_LZFSE) == COMPRESSION_STATUS_OK else {
            throw ShaudiBackupArchiveError.compressionFailed
        }
        defer { compression_stream_destroy(&stream) }

        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: ioChunkSize)
        defer { dstBuffer.deallocate() }

        var hasher = SHA256()
        var totalWritten: Int64 = 0

        while true {
            let inputChunk = try reader.read(upToCount: ioChunkSize) ?? Data()
            let isEOF = inputChunk.isEmpty
            let flags = isEOF ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0

            var status = COMPRESSION_STATUS_OK
            try inputChunk.withUnsafeBytes { rawBuf in
                stream.src_ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(dummyPtr)
                stream.src_size = inputChunk.count
                repeat {
                    stream.dst_ptr = dstBuffer
                    stream.dst_size = ioChunkSize
                    status = compression_stream_process(&stream, flags)
                    guard status == COMPRESSION_STATUS_OK || status == COMPRESSION_STATUS_END else {
                        throw ShaudiBackupArchiveError.compressionFailed
                    }
                    let produced = ioChunkSize - stream.dst_size
                    if produced > 0 {
                        let outData = Data(bytesNoCopy: dstBuffer, count: produced, deallocator: .none)
                        hasher.update(data: outData)
                        try writer.write(contentsOf: outData)
                        totalWritten += Int64(produced)
                    }
                } while (isEOF && status == COMPRESSION_STATUS_OK) || (!isEOF && stream.src_size > 0)
            }
            if isEOF { break }
        }
        try writer.synchronize()
        return (hasher.finalize().map { String(format: "%02x", $0) }.joined(), totalWritten)
    }

    private static func decompressFileLZFSE(
        from sourceURL: URL,
        to destinationURL: URL,
        maxOutputBytes: Int64
    ) throws {
        let fm = FileManager.default
        fm.createFile(atPath: destinationURL.path, contents: nil)
        let reader = try FileHandle(forReadingFrom: sourceURL)
        let writer = try FileHandle(forWritingTo: destinationURL)
        defer {
            try? reader.close()
            try? writer.close()
        }

        let dummyPtr = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { dummyPtr.deallocate() }
        var stream = compression_stream(
            dst_ptr: dummyPtr, dst_size: 0,
            src_ptr: dummyPtr, src_size: 0,
            state: nil
        )
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZFSE) == COMPRESSION_STATUS_OK else {
            throw ShaudiBackupArchiveError.decompressionFailed
        }
        defer { compression_stream_destroy(&stream) }

        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: ioChunkSize)
        defer { dstBuffer.deallocate() }

        var totalWritten: Int64 = 0
        var reachedEnd = false

        while !reachedEnd {
            let inputChunk = try reader.read(upToCount: ioChunkSize) ?? Data()
            let isEOF = inputChunk.isEmpty
            let flags = isEOF ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0

            try inputChunk.withUnsafeBytes { rawBuf in
                stream.src_ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(dummyPtr)
                stream.src_size = inputChunk.count
                repeat {
                    stream.dst_ptr = dstBuffer
                    stream.dst_size = ioChunkSize
                    let status = compression_stream_process(&stream, flags)
                    guard status == COMPRESSION_STATUS_OK || status == COMPRESSION_STATUS_END else {
                        throw ShaudiBackupArchiveError.decompressionFailed
                    }
                    let produced = ioChunkSize - stream.dst_size
                    if produced > 0 {
                        totalWritten += Int64(produced)
                        guard totalWritten <= maxOutputBytes else {
                            throw ShaudiBackupArchiveError.sizeLimitExceeded("decompressed snapshot exceeds limit")
                        }
                        let outData = Data(bytesNoCopy: dstBuffer, count: produced, deallocator: .none)
                        try writer.write(contentsOf: outData)
                    }
                    if status == COMPRESSION_STATUS_END {
                        reachedEnd = true
                        break
                    }
                    if isEOF && produced == 0 {
                        throw ShaudiBackupArchiveError.decompressionFailed
                    }
                } while isEOF || stream.src_size > 0
            }
        }
        try writer.synchronize()
    }

    // MARK: POSIX USTAR Tar Helpers

    private struct TarHeader {
        let path: String
        let size: Int64
    }

    private static func makeTarHeader(path: String, size: Int64, mtime: Date) throws -> Data {
        let pathBytes = Array(path.utf8)
        guard pathBytes.count <= 100 else {
            throw ShaudiBackupArchiveError.unsafeEntryPath(path)
        }
        var block = [UInt8](repeating: 0, count: 512)
        for (i, b) in pathBytes.enumerated() { block[i] = b }

        func writeOctal(_ value: Int64, offset: Int, length: Int) {
            let oct = String(max(0, value), radix: 8)
            let padded = String(repeating: "0", count: max(0, length - 1 - oct.count)) + oct
            let bytes = Array(padded.utf8.suffix(length - 1))
            for (i, b) in bytes.enumerated() { block[offset + i] = b }
            block[offset + length - 1] = 0
        }

        writeOctal(0o644, offset: 100, length: 8) // mode
        writeOctal(0, offset: 108, length: 8)     // uid
        writeOctal(0, offset: 116, length: 8)     // gid
        writeOctal(size, offset: 124, length: 12) // size
        writeOctal(Int64(max(0, mtime.timeIntervalSince1970)), offset: 136, length: 12) // mtime

        // Checksum field filled with spaces during checksum calculation.
        for i in 148..<156 { block[i] = 0x20 }
        block[156] = UInt8(ascii: "0") // regular file

        // USTAR magic + version
        let magic = Array("ustar\0".utf8)
        for (i, b) in magic.enumerated() { block[257 + i] = b }
        block[263] = UInt8(ascii: "0")
        block[264] = UInt8(ascii: "0")

        let checksum = block.reduce(Int64(0)) { $0 + Int64($1) }
        writeOctal(checksum, offset: 148, length: 7)
        block[155] = 0x20
        return Data(block)
    }

    private static func writeTarDataEntry(path: String, data: Data, mtime: Date, to writer: FileHandle) throws {
        let header = try makeTarHeader(path: path, size: Int64(data.count), mtime: mtime)
        try writer.write(contentsOf: header)
        try writer.write(contentsOf: data)
        let rem = data.count % 512
        if rem != 0 {
            try writer.write(contentsOf: Data(count: 512 - rem))
        }
    }

    private static func writeTarFileEntry(
        path: String,
        sourceURL: URL,
        byteSize: Int64,
        mtime: Date,
        to writer: FileHandle
    ) throws {
        let header = try makeTarHeader(path: path, size: byteSize, mtime: mtime)
        try writer.write(contentsOf: header)
        let reader = try FileHandle(forReadingFrom: sourceURL)
        defer { try? reader.close() }
        var remaining = byteSize
        while remaining > 0 {
            let count = Int(min(Int64(ioChunkSize), remaining))
            guard let chunk = try reader.read(upToCount: count), !chunk.isEmpty else {
                throw ShaudiBackupArchiveError.malformedArchive("unexpected EOF reading \(path)")
            }
            try writer.write(contentsOf: chunk)
            remaining -= Int64(chunk.count)
        }
        let rem = Int(byteSize % 512)
        if rem != 0 {
            try writer.write(contentsOf: Data(count: 512 - rem))
        }
    }

    private static func readNextTarHeader(from reader: FileHandle) throws -> TarHeader? {
        let headerData = try reader.read(upToCount: 512) ?? Data()
        if headerData.isEmpty { return nil }
        guard headerData.count == 512 else {
            throw ShaudiBackupArchiveError.malformedArchive("truncated tar header")
        }
        if headerData.allSatisfy({ $0 == 0 }) {
            return nil
        }

        // Verify USTAR header checksum.
        let storedChecksumStr = parseNullTerminatedString(headerData[148..<156]).trimmingCharacters(in: .whitespaces)
        guard let storedChecksum = Int64(storedChecksumStr, radix: 8) else {
            throw ShaudiBackupArchiveError.malformedArchive("invalid tar header checksum")
        }
        var computedChecksum: Int64 = 0
        for i in 0..<512 {
            computedChecksum += (148..<156).contains(i) ? 0x20 : Int64(headerData[i])
        }
        guard computedChecksum == storedChecksum else {
            throw ShaudiBackupArchiveError.malformedArchive("tar header checksum mismatch")
        }

        let typeFlag = headerData[156]
        guard typeFlag == UInt8(ascii: "0") || typeFlag == 0 else {
            throw ShaudiBackupArchiveError.unsafeEntryPath("non-regular tar entry type \(typeFlag)")
        }

        let name = parseNullTerminatedString(headerData[0..<100])
        let prefix = parseNullTerminatedString(headerData[345..<500])
        let fullPath = prefix.isEmpty ? name : "\(prefix)/\(name)"

        let sizeStr = parseNullTerminatedString(headerData[124..<136]).trimmingCharacters(in: .whitespaces)
        guard let size = Int64(sizeStr, radix: 8), size >= 0 else {
            throw ShaudiBackupArchiveError.malformedArchive("invalid entry size for \(fullPath)")
        }
        return TarHeader(path: fullPath, size: size)
    }

    private static func parseNullTerminatedString(_ slice: Data.SubSequence) -> String {
        let bytes = slice.prefix(while: { $0 != 0 })
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func readExact(count: Int, from reader: FileHandle) throws -> Data {
        var out = Data()
        out.reserveCapacity(count)
        while out.count < count {
            let chunk = try reader.read(upToCount: min(ioChunkSize, count - out.count)) ?? Data()
            guard !chunk.isEmpty else {
                throw ShaudiBackupArchiveError.malformedArchive("unexpected EOF")
            }
            out.append(chunk)
        }
        return out
    }

    private static func skipTarPadding(forSize size: Int64, from reader: FileHandle) throws {
        let rem = Int(size % 512)
        guard rem != 0 else { return }
        _ = try readExact(count: 512 - rem, from: reader)
    }

    private static func streamVerifyEntry(
        byteSize: Int64,
        from reader: FileHandle,
        writeTo outputURL: URL?
    ) throws -> String {
        var writer: FileHandle?
        if let outputURL {
            FileManager.default.createFile(atPath: outputURL.path, contents: nil)
            writer = try FileHandle(forWritingTo: outputURL)
        }
        defer { try? writer?.close() }

        var hasher = SHA256()
        var remaining = byteSize
        while remaining > 0 {
            let count = Int(min(Int64(ioChunkSize), remaining))
            let chunk = try reader.read(upToCount: count) ?? Data()
            guard !chunk.isEmpty else {
                throw ShaudiBackupArchiveError.malformedArchive("unexpected EOF in entry payload")
            }
            hasher.update(data: chunk)
            if let writer {
                try writer.write(contentsOf: chunk)
            }
            remaining -= Int64(chunk.count)
        }
        try writer?.synchronize()
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
