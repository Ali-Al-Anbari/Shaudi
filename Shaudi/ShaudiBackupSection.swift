import SwiftData
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Settings → Backup & Restore. Binds to `ShaudiBackupService.shared`; no backend logic lives here.
struct ShaudiBackupSection: View {
    @Environment(\.modelContext) private var modelContext
    private let service = ShaudiBackupService.shared

    @State private var isPickingFolder = false
    @State private var isPickingRestoreFile = false
    @State private var isShowingCSVExport = false
    @State private var restoreTarget: ShaudiRestoreTarget?
    @State private var shareURL: URL?
    @State private var message: String?

    var body: some View {
        let status = service.status

        VStack(alignment: .leading, spacing: 14) {
            Text("Back up your library, playlists, history and settings. Restoring never happens without a preview.")
                .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)

            // Manual
            actionRow("Export Backup File", icon: "square.and.arrow.up", disabled: status.isBusy) { exportManual() }
            Divider()
            actionRow("Restore from File…", icon: "square.and.arrow.down", disabled: status.isBusy) { isPickingRestoreFile = true }
                .fileImporter(
                    isPresented: $isPickingRestoreFile,
                    allowedContentTypes: [.shaudiBackup, .commaSeparatedText, .plainText]
                ) { result in
                    switch result {
                    case .success(let url): restoreTarget = ShaudiRestoreTarget(url: url)
                    case .failure(let error): message = error.localizedDescription
                    }
                }
            Divider()
            actionRow("Export Playlist CSV", icon: "tablecells", disabled: false) { isShowingCSVExport = true }
            Divider()

            // Automatic
            Toggle("Weekly Automatic Backup", isOn: Binding(
                get: { status.automaticBackupEnabled },
                set: { service.setAutomaticBackupEnabled($0) }
            ))
            .tint(ShaudiTheme.accentText)

            destinationRow(status)

            if let warning = status.destinationWarning {
                warningBanner(warning, hasCustomFolder: status.destinationKind == .bookmarkedFolder)
            } else if status.lastAutomaticOutcome == .failed {
                warningBanner(
                    "The last automatic backup failed. Check that the destination folder is available, then tap Back Up Now.",
                    hasCustomFolder: status.destinationKind == .bookmarkedFolder
                )
            }

            actionRow("Choose Folder…", icon: "folder.badge.plus", disabled: status.isBusy) { isPickingFolder = true }
                .fileImporter(isPresented: $isPickingFolder, allowedContentTypes: [.folder]) { result in
                    do {
                        let url = try result.get()
                        try service.setAutomaticBackupFolder(url)
                        Task { await service.refreshBackupInventory() }
                    } catch {
                        message = error.localizedDescription
                    }
                }
            if status.destinationKind == .bookmarkedFolder {
                actionRow("Use On My iPhone Instead", icon: "iphone", disabled: status.isBusy) {
                    service.clearAutomaticBackupFolder()
                    Task { await service.refreshBackupInventory() }
                }
            }
            actionRow("Back Up Now", icon: "arrow.triangle.2.circlepath", disabled: status.isBusy) { backUpNow() }

            if status.isBusy {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(status.activeOperationLabel ?? "Working…")
                }
                .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .caption))
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("Last automatic: \(status.lastAutomaticBackupAt.map(Self.format) ?? "never")")
                if status.automaticBackupEnabled, let next = status.nextAutomaticBackupDueAt {
                    Text("Next: \(next <= Date() ? "next time you open Shaudi" : Self.format(next))")
                }
                if let manual = status.lastManualBackupAt { Text("Last exported: \(Self.format(manual))") }
            }
            .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .caption))
            .foregroundStyle(ShaudiTheme.dashboardSecondaryText)

            Divider()
            NavigationLink {
                ShaudiBackupHistoryView()
            } label: {
                Label("Backup History (\(status.automaticBackupCount + status.safetyBackupCount))", systemImage: "clock.arrow.circlepath")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
        }
        .task { await service.refreshBackupInventory() }
        .sheet(isPresented: $isShowingCSVExport) { ShaudiBackupExportSheet() }
        .sheet(item: $restoreTarget) { target in
            ShaudiRestoreSheet(url: target.url)
        }
        .sheet(isPresented: Binding(get: { shareURL != nil }, set: { if !$0 { service.cleanupTemporaryExport(at: shareURL); shareURL = nil } })) {
            if let shareURL { ShaudiBackupShareSheet(url: shareURL) }
        }
        .alert("Backup & Restore", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK") { message = nil }
        } message: { Text(message ?? "") }
    }

    // MARK: Rows

    private func destinationRow(_ status: ShaudiBackupStatusSnapshot) -> some View {
        let (icon, title, detail): (String, String, String) = {
            switch status.destinationKind {
            case .bookmarkedFolder where status.customFolderIsICloudDrive:
                return ("icloud", "iCloud Drive · \(status.customFolderDisplayName ?? "Folder")", "Syncs to your other devices through iCloud Drive.")
            case .bookmarkedFolder:
                return ("folder", "Folder · \(status.customFolderDisplayName ?? "Selected")", "Saved in a Files folder you chose. Pick one inside iCloud Drive to sync across devices.")
            case .localDocumentsFolder:
                return ("iphone", "On My iPhone (Shaudi)", "Local only — not in iCloud. Lost if you delete the app or erase this iPhone. Choose an iCloud Drive folder for off-device protection.")
            }
        }()
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(ShaudiTheme.accentText).frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(ShaudiTheme.bodyFont(size: 16, relativeTo: .body).weight(.semibold))
                Text(detail)
                    .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .caption))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func warningBanner(_ text: String, hasCustomFolder: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 6) {
                Text(text).font(ShaudiTheme.bodyFont(size: 14, relativeTo: .caption))
                Text(hasCustomFolder
                     ? "Tap Choose Folder… to pick it again, or Use On My iPhone Instead."
                     : "Tap Choose Folder… to pick a destination folder, or try Back Up Now again.")
                    .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .caption))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            }
        }
        .padding(10)
        .background(Color.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func actionRow(_ title: String, icon: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .disabled(disabled)
    }

    // MARK: Actions

    private func exportManual() {
        Task {
            do {
                let preview = try await service.createManualBackup(modelContext: modelContext)
                shareURL = preview.fileURL
            } catch {
                message = "Backup failed. \(error.localizedDescription)"
            }
        }
    }

    private func backUpNow() {
        Task {
            let outcome = await service.runAutomaticBackupIfDue(modelContext: modelContext, force: true)
            switch outcome {
            case .created:
                let status = service.status
                if status.destinationKind == .bookmarkedFolder {
                    let folder = status.customFolderDisplayName ?? "your chosen folder"
                    message = status.customFolderIsICloudDrive
                        ? "Backup saved to iCloud Drive (\(folder))."
                        : "Backup saved to \(folder)."
                } else {
                    message = "Backup saved On My iPhone."
                }
            case .fellBackToLocal: message = "Your chosen folder wasn't reachable, so the backup was saved On My iPhone instead. Choose the folder again to fix this."
            case .failed: message = "The backup could not be saved. Check the destination folder and try again."
            case .skippedNoChanges: message = "Nothing has changed since your last automatic backup."
            case .skippedPlaybackBusy: message = "Shaudi is busy starting playback. Try again in a moment."
            default: break
            }
        }
    }

    private static func format(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }
}

struct ShaudiRestoreTarget: Identifiable {
    let url: URL
    var id: URL { url }
}

// MARK: - History

private struct ShaudiBackupHistoryView: View {
    @State private var restoreTarget: ShaudiRestoreTarget?
    private let service = ShaudiBackupService.shared

    var body: some View {
        List {
            historySection("Automatic Backups", service.automaticBackups, empty: "No automatic backups yet.")
            historySection("Before-Restore Safety Backups", service.safetyBackups, empty: "Created automatically before every restore.")
        }
        .scrollContentBackground(.hidden)
        .background(ShaudiTheme.dashboardBackground)
        .navigationTitle("Backup History")
        .navigationBarTitleDisplayMode(.inline)
        .task { await service.refreshBackupInventory() }
        .sheet(item: $restoreTarget) { target in
            ShaudiRestoreSheet(url: target.url)
        }
    }

    private func locationLabel(for file: ShaudiStoredBackupFile) -> String {
        guard file.isInCustomFolder else { return "On My iPhone" }
        let status = service.status
        if status.customFolderIsICloudDrive {
            return "iCloud Drive"
        }
        return status.customFolderDisplayName ?? "Chosen folder"
    }

    private func historySection(_ title: String, _ files: [ShaudiStoredBackupFile], empty: String) -> some View {
        Section(title) {
            if files.isEmpty {
                Text(empty).foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            }
            ForEach(files) { file in
                Button {
                    restoreTarget = ShaudiRestoreTarget(url: file.url)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(file.createdAt.formatted(date: .abbreviated, time: .shortened))
                            Text("\(locationLabel(for: file)) · \(ByteCountFormatter.string(fromByteCount: file.fileSizeBytes, countStyle: .file))")
                                .font(ShaudiTheme.bodyFont(size: 13, relativeTo: .caption))
                                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                        }
                        Spacer()
                        Text("Preview").foregroundStyle(ShaudiTheme.accentText)
                    }
                    .contentShape(Rectangle())
                }
                .listRowBackground(ShaudiTheme.dashboardCard)
            }
        }
    }
}

// MARK: - Restore sheet

struct ShaudiRestoreSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    let url: URL
    private let service = ShaudiBackupService.shared

    private enum Phase {
        case loading
        case archive(ShaudiBackupArchivePreview)
        case csv(ShaudiBackupImportPreview)
        case restoring
        case done([String])
        case failed(String)
    }

    @State private var phase = Phase.loading
    @State private var mode = ShaudiBackupRestoreMode.merge
    @State private var confirmReplace = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) { content }
                    .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .body))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
            }
            .background(ShaudiTheme.dashboardBackground)
            .navigationTitle("Restore Backup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(isFinished ? "Done" : "Cancel") { dismiss() }.disabled(isRestoring)
                }
            }
        }
        .tint(ShaudiTheme.accentText)
        .presentationDetents([.large])
        .interactiveDismissDisabled(isRestoring)
        .task { await load() }
        .confirmationDialog("Replace all data?", isPresented: $confirmReplace, titleVisibility: .visible) {
            Button("Replace All Data", role: .destructive) { restore() }
        } message: {
            Text("Your current library, playlists, history and settings will be replaced by this backup. A safety backup is saved first so you can undo this from Backup History.")
        }
    }

    private var isRestoring: Bool { if case .restoring = phase { true } else { false } }
    private var isFinished: Bool {
        switch phase { case .done, .failed: true; default: false }
    }

    @ViewBuilder private var content: some View {
        switch phase {
        case .loading:
            ProgressView("Reading backup…")
        case .archive(let p):
            archiveContent(p)
        case .csv(let p):
            csvContent(p)
        case .restoring:
            ProgressView(service.status.activeOperationLabel ?? "Restoring…")
            Text("Keep Shaudi open until this finishes.")
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
        case .done(let lines):
            Label("Restore complete", systemImage: "checkmark.circle.fill").foregroundStyle(ShaudiTheme.accentText)
            ForEach(lines, id: \.self) { Text($0) }
            Button { dismiss() } label: { Text("Done").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent)
                .padding(.top, 4)
        case .failed(let text):
            Label("Couldn't restore", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(text)
            Text("Your existing data was not changed.").foregroundStyle(ShaudiTheme.dashboardSecondaryText)
        }
    }

    private func archiveContent(_ p: ShaudiBackupArchivePreview) -> some View {
        let s = p.summary
        return VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(p.createdAt.formatted(date: .long, time: .shortened)).font(.headline)
                Text("\(p.deviceName) · Shaudi \(p.appVersion) · \(ByteCountFormatter.string(fromByteCount: p.fileSizeBytes, countStyle: .file))")
                    .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .caption))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("\(s.trackCount) songs · \(s.playlistCount) playlists")
                Text("\(s.listeningHistoryCount) history entries · \(s.radioStationCount) radio stations")
                Text("\(s.artworkFileCount) artwork files · \(s.lyricsOffsetCount) lyrics offsets")
                if s.hasPreferences { Text("Appearance & playback settings") }
            }
            Picker("Restore as", selection: $mode) {
                Text("Merge").tag(ShaudiBackupRestoreMode.merge)
                Text("Replace All").tag(ShaudiBackupRestoreMode.replace)
            }
            .pickerStyle(.segmented)
            Text(mode == .merge
                 ? "Keeps everything you have now and adds what's missing from this backup."
                 : "Erases your current library data and settings, then loads this backup.")
                .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .caption))
                .foregroundStyle(mode == .replace ? .orange : ShaudiTheme.dashboardSecondaryText)
            Label("A safety backup of your current data is saved automatically first.", systemImage: "shield")
                .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .caption))
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            Button {
                if mode == .replace { confirmReplace = true } else { restore() }
            } label: {
                Text(mode == .merge ? "Merge Backup" : "Replace All Data").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(mode == .replace ? .red : ShaudiTheme.accentText)
        }
    }

    private func csvContent(_ p: ShaudiBackupImportPreview) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Playlist CSV").font(.headline)
            Text("\(p.playlistNames.count) playlists · \(p.uniqueTrackVideoIDs.count) songs")
            if p.invalidRowCount > 0 { Text("\(p.invalidRowCount) invalid rows will be skipped") }
            Text("Merged into your library; nothing is deleted.")
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            Button {
                do {
                    let r = try service.restoreLegacyCSV(p, modelContext: modelContext)
                    phase = .done(["\(r.importedTrackCount) songs added", "\(r.createdPlaylistCount) playlists created", "\(r.skippedDuplicateMembershipCount) duplicates skipped"])
                } catch { phase = .failed(error.localizedDescription) }
            } label: { Text("Import").frame(maxWidth: .infinity) }
            .buttonStyle(.borderedProminent)
        }
    }

    private func load() async {
        do {
            switch try await service.inspectImportFile(at: url) {
            case .archive(let p): phase = .archive(p)
            case .legacyCSV(let p, _): phase = .csv(p)
            }
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    private func restore() {
        phase = .restoring
        Task {
            do {
                let r = try await service.restoreArchive(at: url, mode: mode, modelContext: modelContext)
                var lines: [String] = if mode == .replace {
                    [
                        "\(r.tracksImported) songs restored",
                        "\(r.playlistsImported) playlists restored",
                        "\(r.historyEntriesImported) history entries, \(r.radioStationsImported) radio stations",
                    ]
                } else {
                    [
                        "\(r.tracksImported) songs added, \(r.tracksReused) already present",
                        "\(r.playlistsImported) playlists added, \(r.playlistsReused) already present",
                        "\(r.historyEntriesImported) history entries, \(r.radioStationsImported) radio stations",
                    ]
                }
                if r.safetyBackupURL != nil { lines.append("Safety backup saved — find it in Backup History to undo.") }
                lines += r.warnings
                phase = .done(lines)
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }
}
