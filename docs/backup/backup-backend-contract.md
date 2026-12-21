# Shaudi Phase 3 Backup & Restoration — Backend Interface Contract

This document defines the stable Swift API between the Phase 3 backup backend (`ShaudiBackupArchive.swift`, `ShaudiBackupService.swift`) and the Settings UI so Claude can build the Backup & Restore UI independently.

---

## 1. File Format & Uniform Type Identifier

- **File extension:** `.shaudibackup`
- **Exported UTType:** `UTType.shaudiBackup` (`com.shaudi.backup`, conforms to `public.data`, `public.archive`), declared in `Shaudi/Info.plist`.
- **Legacy compatibility:** Existing 5-column `.csv` / `.txt` exports remain supported via `ShaudiBackupExporter` (playlist CSV export) and `ShaudiBackupImporter` (legacy CSV merge import). The unified import entry point accepts `[.shaudiBackup, .commaSeparatedText, .plainText]`.
- **Container format:** Streaming POSIX USTAR `.tar` with:
  1. `manifest.json` (first entry, uncompressed — enables <2 ms preview without reading artwork)
  2. `payload/snapshot.json.lzfse` (LZFSE-compressed JSON snapshot of all structured user data)
  3. `payload/artwork/<sha256>.<ext>` (content-addressed, SHA-256 deduplicated raw JPEG/PNG/GIF files)
- **Explicitly excluded:** Unpacked recommendation models (`Recommendations/active/`, `Recommendations/graph/`), staging folders, and all regenerable caches (`Lyrics/documents/`, `Lyrics/timing/`, `official-artwork-cache.json`, `acoustic-cache.json`, `musicbrainz-recording-cache.json`, `channel-cache.json`, `youtube-resolution-cache.json`, `resolved-stream-cache.json`, circuit breakers, `URLCache`).

---

## 2. Destination & Free Apple Signing Behavior

Under free Apple Personal Team signing (`DEVELOPMENT_TEAM = JFBQ8947T6`), the paid iCloud Container capability (`com.apple.developer.icloud-container-identifiers`) cannot be provisioned. Instead, the backend provides two zero-cost, entitlement-free destinations:

1. **User-Chosen Persistent Folder (including iCloud Drive folders):**
   - The UI presents `.fileImporter(isPresented:, allowedContentTypes: [.folder])` and passes the picked folder URL to `ShaudiBackupService.shared.setAutomaticBackupFolder(_:)`.
   - The backend saves a persistent security-scoped bookmark (`URL.bookmarkData()`), accesses it via `startAccessingSecurityScopedResource()` + `NSFileCoordinator`, and refreshes stale bookmarks automatically.
   - If the user picks a folder inside **iCloud Drive** (e.g., `iCloud Drive/Shaudi Backups`), iOS syncs `.shaudibackup` files across devices automatically.
2. **Built-in Local Files Folder (Automatic Fallback):**
   - `Documents/Shaudi Backups/Automatic/` (exposed in the iOS **Files** app under **On My iPhone → Shaudi** via `UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace`).
   - Used automatically when no custom folder is configured, or as a safe fallback if the bookmarked folder becomes unreachable/revoked (setting `status.destinationWarning` so the UI can prompt the user to re-select the folder).

---

## 3. Public Swift Types & Service API

All UI-facing state lives on `@MainActor @Observable final class ShaudiBackupService` (`ShaudiBackupService.shared`).

### Core Enums & Value Types

```swift
enum ShaudiBackupKind: String, Codable, Sendable {
    case manual
    case automatic
    case preRestoreSafety
}

enum ShaudiBackupRestoreMode: String, CaseIterable, Identifiable, Sendable {
    case merge    // Keeps existing data; adds missing items & fills empty fields
    case replace  // Replaces all live personalized user data with archive contents
    var id: String { rawValue }
}

enum ShaudiBackupDestinationKind: String, Codable, Sendable {
    case localDocumentsFolder   // On My iPhone -> Shaudi -> Shaudi Backups -> Automatic
    case bookmarkedFolder       // User-picked Files / iCloud Drive folder
}

struct ShaudiBackupSummary: Codable, Equatable, Sendable {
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

struct ShaudiBackupArchivePreview: Equatable, Sendable {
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

enum ShaudiUnifiedImportPreview: Sendable {
    case archive(ShaudiBackupArchivePreview)
    case legacyCSV(ShaudiBackupImportPreview, sourceURL: URL)
}

struct ShaudiBackupRestoreResult: Equatable, Sendable {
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

struct ShaudiStoredBackupFile: Identifiable, Equatable, Sendable {
    let id: String              // Stable filename / path identifier
    let url: URL
    let filename: String
    let createdAt: Date
    let fileSizeBytes: Int64
    let kind: ShaudiBackupKind
    let isInCustomFolder: Bool
}

enum ShaudiAutoBackupRunOutcome: String, Codable, Equatable, Sendable {
    case created
    case skippedNotDue
    case skippedNoChanges
    case skippedPlaybackBusy
    case skippedDisabled
    case fellBackToLocal
    case failed
}

struct ShaudiBackupStatusSnapshot: Equatable, Sendable {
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
```

### Primary Service Methods (`@MainActor ShaudiBackupService.shared`)

```swift
// Observable state for Settings UI
var status: ShaudiBackupStatusSnapshot { get }
var automaticBackups: [ShaudiStoredBackupFile] { get }
var safetyBackups: [ShaudiStoredBackupFile] { get }

// 1. Manual Export (.shaudibackup)
/// Creates a verified .shaudibackup archive in a temporary directory for UIActivityViewController / ShareLink,
/// or writes directly to `destinationURL` if provided.
func createManualBackup(
    modelContext: ModelContext,
    destinationURL: URL? = nil
) async throws -> ShaudiBackupArchivePreview

/// Removes temporary export folder after share sheet dismissal.
func cleanupTemporaryExport(at url: URL?)

// 2. Unified Preview & Verification (supports both .shaudibackup and legacy .csv/.txt)
/// Fast preview (<2 ms for .shaudibackup via manifest.json only; parses legacy CSV for .csv/.txt).
func inspectImportFile(at url: URL) async throws -> ShaudiUnifiedImportPreview

/// Full streaming SHA-256 verification of every entry in a .shaudibackup archive.
func verifyArchive(at url: URL) async throws -> ShaudiBackupArchivePreview

// 3. Safe Restoration (with automatic pre-restore safety backup & rollback)
/// Verifies archive integrity, writes an automatic pre-restore safety backup (unless live store is empty),
/// applies merge or replace transactionally, reloads all live singletons, and rolls back on any error.
func restoreArchive(
    at url: URL,
    mode: ShaudiBackupRestoreMode,
    modelContext: ModelContext,
    createSafetyBackup: Bool = true
) async throws -> ShaudiBackupRestoreResult

/// Applies a legacy CSV preview (delegates to ShaudiBackupImporter with corrected rollback).
func restoreLegacyCSV(
    _ preview: ShaudiBackupImportPreview,
    modelContext: ModelContext
) throws -> ShaudiBackupImportResult

// 4. Weekly Automatic Backup & Destination Management
func setAutomaticBackupEnabled(_ enabled: Bool)
func setAutomaticBackupFolder(_ folderURL: URL) throws
func clearAutomaticBackupFolder() // reverts cleanly to local Documents folder

/// Lightweight check called on foreground/launch (throttled; never runs during playback startup/buffering;
/// skips when nothing meaningful has changed since last successful automatic backup).
@discardableResult
func runAutomaticBackupIfDue(
    modelContext: ModelContext,
    force: Bool = false
) async -> ShaudiAutoBackupRunOutcome

/// Refreshes `automaticBackups`, `safetyBackups`, and `status` from disk.
func refreshBackupInventory() async
```

---

## 4. UI Integration Notes for Claude

- **Settings → Backup & Restore:**
  - Bind directly to `ShaudiBackupService.shared.status`, `.automaticBackups`, and `.safetyBackups`.
  - **Manual Backup:** Call `createManualBackup(modelContext:)` → share returned `preview.fileURL` via `ShareLink` or `UIActivityViewController`, then call `cleanupTemporaryExport(at:)` on dismiss. Keep existing single/multi-playlist CSV export accessible as "Export Playlist CSV".
  - **Restore Backup:** Present `.fileImporter(allowedContentTypes: [.shaudiBackup, .commaSeparatedText, .plainText])` → call `inspectImportFile(at:)` → show preview sheet:
    - For `.archive(preview)`: display counts (`trackCount`, `playlistCount`, `listeningHistoryCount`, `radioStationCount`, `artworkFileCount`, `lyricsOffsetCount`, size, date), let user pick **Merge** (default, safe) or **Replace All Data** (destructive confirmation), note that a pre-restore safety backup is created automatically, then call `restoreArchive(at:mode:modelContext:)`.
    - For `.legacyCSV(csvPreview, _)`: show existing CSV merge preview and call `restoreLegacyCSV(_:modelContext:)`.
  - **Weekly Automatic Backups:** Toggle `setAutomaticBackupEnabled(_:)`, show folder picker button (`allowedContentTypes: [.folder]` → `setAutomaticBackupFolder(_:)`), display `status.customFolderDisplayName ?? "On My iPhone (Shaudi)"`, `status.destinationWarning`, `status.lastAutomaticBackupAt`, "Back Up Now" button (`runAutomaticBackupIfDue(modelContext: force: true)`), and expandable list of recent Automatic & Pre-Restore Safety backups with one-tap Preview/Restore.
- **No background timers or SwiftData `@Query` needed in Settings for backup metadata:** `ShaudiBackupService` snapshots `ModelContext` on demand only when exporting or checking weekly automatic backups.
