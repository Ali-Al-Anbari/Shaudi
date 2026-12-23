//
//  ShaudiBackupView.swift
//  Shaudi
//

import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// Copies of everything, and the way back to them. Binds to `ShaudiBackupService.shared`; no backend logic lives here.
struct ShaudiBackupView: View {
    @Environment(\.modelContext) private var modelContext
    private let service = ShaudiBackupService.shared

    @State private var isPickingFolder = false
    @State private var isPickingRestoreFile = false
    @State private var isExportingPlaylists = false
    @State private var isShowingEarlier = false
    @State private var restoreTarget: ShaudiRestoreTarget?
    @State private var shareURL: URL?
    @State private var errorMessage: String?

    var body: some View {
        let status = service.status
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                PageTitle("Backup")
                Text(state(status))
                    .font(ShaudiTheme.bodyFont(size: 21, relativeTo: .title3))
                    .lineSpacing(3)
                    .padding(.top, 8)
                if let warning = warning(status) {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .labelStyle(WarningLabelStyle())
                        .padding(.top, 12)
                }
                backUpButton(status)
                    .padding(.top, 20)

                RowCard {
                    Toggle(isOn: Binding(
                        get: { status.automaticBackupEnabled },
                        set: { service.setAutomaticBackupEnabled($0) }
                    )) {
                        CardRow(title: "Back up every week", note: nextBackup(status), systemImage: "calendar")
                    }
                    .tint(ShaudiTheme.accent)
                    place(status)
                        .fileImporter(isPresented: $isPickingFolder, allowedContentTypes: [.folder], onCompletion: useFolder)
                }
                .disabled(status.isBusy)
                .padding(.top, 26)

                SectionTitle("Going back")
                    .padding(.top, 34)
                RowCard {
                    Button { isShowingEarlier = true } label: {
                        CardRow(
                            title: "Earlier backups", note: "Shaudi keeps \((status.automaticBackupCount + status.safetyBackupCount).counted("copy", "copies")) for you.",
                            systemImage: "clock.arrow.circlepath", opensPage: true
                        )
                    }
                    .buttonStyle(.plain)
                    row("A file you saved", note: "You see what is inside before anything changes.", systemImage: "square.and.arrow.down", verb: "Open") {
                        isPickingRestoreFile = true
                    }
                    .disabled(status.isBusy)
                    .fileImporter(isPresented: $isPickingRestoreFile, allowedContentTypes: [.shaudiBackup, .commaSeparatedText, .plainText]) { result in
                        switch result {
                        case .success(let url): restoreTarget = ShaudiRestoreTarget(url: url)
                        case .failure(let error): errorMessage = error.localizedDescription
                        }
                    }
                }
                .padding(.top, 8)

                SectionTitle("Taking it with you")
                    .padding(.top, 34)
                RowCard {
                    row("Everything in one file", note: fileNote(status), systemImage: "square.and.arrow.up", verb: "Save", action: exportManual)
                        .disabled(status.isBusy)
                    row("Playlists as a table", note: "A CSV file that other apps can read.", systemImage: "tablecells", verb: "Export") {
                        isExportingPlaylists = true
                    }
                }
                .padding(.top, 8)
            }
            .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
            .padding(.horizontal, ShaudiTheme.margin)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .pageRoom()
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
        .navigationDestination(isPresented: $isShowingEarlier) { ShaudiBackupHistoryView() }
        .task { await service.refreshBackupInventory() }
        .sheet(isPresented: $isExportingPlaylists) { ShaudiBackupExportSheet() }
        .sheet(item: $restoreTarget) { ShaudiRestoreSheet(url: $0.url) }
        .sheet(isPresented: Binding(get: { shareURL != nil }, set: { if !$0 { service.cleanupTemporaryExport(at: shareURL); shareURL = nil } })) {
            if let shareURL { ShaudiBackupShareSheet(url: shareURL) }
        }
        .alert("That Didn’t Work", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(errorMessage ?? "") }
    }

    // MARK: How things stand

    private func state(_ status: ShaudiBackupStatusSnapshot) -> String {
        guard let last = status.lastBackupAt else {
            return "There is no backup yet. One tap keeps a copy of your songs, playlists, stations, history and settings."
        }
        return "Your songs, playlists, stations, history and settings were last backed up \(last.howLongAgo)."
    }

    private func warning(_ status: ShaudiBackupStatusSnapshot) -> String? {
        if status.destinationWarning != nil {
            return "Shaudi couldn’t reach your folder, so the last backup is on this iPhone. Choose the folder again to go on saving there."
        }
        guard status.lastAutomaticOutcome == .failed else { return nil }
        return status.destinationKind == .bookmarkedFolder
            ? "The last weekly backup didn’t work. Choose the folder again, then back up now."
            : "The last weekly backup didn’t work. Free up some space on this iPhone, then back up now."
    }

    private func nextBackup(_ status: ShaudiBackupStatusSnapshot) -> String {
        guard status.automaticBackupEnabled, let next = status.nextAutomaticBackupDueAt else { return "Off. You decide when." }
        return next <= .now ? "The next one is made when you open Shaudi again." : "The next one is made on \(next.formatted(.dateTime.month(.wide).day()))."
    }

    private func fileNote(_ status: ShaudiBackupStatusSnapshot) -> String {
        "A backup to keep or send anywhere." + (status.lastManualBackupAt.map { " You last did this \($0.howLongAgo)." } ?? "")
    }

    /// Where the copies are kept, and the way to another place.
    @ViewBuilder
    private func place(_ status: ShaudiBackupStatusSnapshot) -> some View {
        if status.destinationKind == .bookmarkedFolder {
            let folder = status.customFolderDisplayName ?? "Your folder"
            Menu {
                Button("Choose Another Folder", systemImage: "folder") { isPickingFolder = true }
                Button("Keep It on This iPhone", systemImage: "iphone") {
                    service.clearAutomaticBackupFolder()
                    Task { await service.refreshBackupInventory() }
                }
            } label: {
                if status.customFolderIsICloudDrive {
                    CardRow(title: "In iCloud Drive, “\(folder)”", note: "Safe even if you lose this iPhone.", systemImage: "icloud", verb: "Change")
                } else {
                    CardRow(title: "In the folder “\(folder)”", note: "A folder in iCloud Drive would also survive losing this iPhone.", systemImage: "folder", verb: "Change")
                }
            }
        } else {
            row(
                "Only on this iPhone",
                note: "If you delete Shaudi or erase this iPhone, the backup goes too. Choose a folder in iCloud Drive to keep it safe.",
                systemImage: "iphone", verb: "Change"
            ) { isPickingFolder = true }
        }
    }

    private func row(_ title: String, note: String, systemImage: String, verb: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { CardRow(title: title, note: note, systemImage: systemImage, verb: verb) }
            .buttonStyle(.plain)
    }

    private func backUpButton(_ status: ShaudiBackupStatusSnapshot) -> some View {
        Button(action: backUpNow) {
            if status.isBusy {
                HStack(spacing: 10) {
                    ProgressView().tint(ShaudiTheme.onAccent)
                    Text(status.activeOperationLabel ?? "Working…")
                }
            } else {
                Text("Back Up Now")
            }
        }
        .buttonStyle(MainButtonStyle())
        .disabled(status.isBusy)
    }

    // MARK: Actions

    private func useFolder(_ result: Result<URL, any Error>) {
        do {
            try service.setAutomaticBackupFolder(result.get())
            Task { await service.refreshBackupInventory() }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func exportManual() {
        Task {
            do {
                shareURL = try await service.createManualBackup(modelContext: modelContext).fileURL
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func backUpNow() {
        Task {
            switch await service.runAutomaticBackupIfDue(modelContext: modelContext, force: true) {
            case .created: RadioStationStore.shared.notice = "Everything is backed up"
            case .fellBackToLocal: break // The page itself says so.
            case .failed: errorMessage = "The backup couldn’t be saved. Check the folder and the free space on this iPhone, then try again."
            case .skippedNoChanges: RadioStationStore.shared.notice = "Nothing has changed since the last backup"
            case .skippedPlaybackBusy: RadioStationStore.shared.notice = "A song is just starting. Try again in a moment"
            default: break
            }
        }
    }
}

private struct WarningLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            configuration.icon.foregroundStyle(.orange)
            configuration.title.font(ShaudiTheme.bodyFont(size: 16))
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: ShaudiTheme.cardRadius, style: .continuous))
    }
}

extension ShaudiBackupStatusSnapshot {
    var lastBackupAt: Date? { [lastAutomaticBackupAt, lastManualBackupAt].compactMap(\.self).max() }

    /// How things stand in a few words, for the line in Settings.
    var shortNote: String {
        if destinationWarning != nil || lastAutomaticOutcome == .failed { return "The last one didn’t go as planned. Have a look." }
        return lastBackupAt.map { "Last made \($0.howLongAgo)." } ?? "There is none yet."
    }
}

extension Date {
    /// "just now", "2 hours ago", "yesterday"
    var howLongAgo: String {
        timeIntervalSinceNow > -60 ? "just now" : formatted(.relative(presentation: .named))
    }
}

extension Int {
    /// "1 song", "54 songs". No line ends between the number and its word.
    func counted(_ one: String, _ many: String) -> String { "\(formatted())\u{A0}\(self == 1 ? one : many)" }
}

struct ShaudiRestoreTarget: Identifiable {
    let url: URL
    var id: URL { url }
}

// MARK: - Earlier backups

private struct ShaudiBackupHistoryView: View {
    @State private var restoreTarget: ShaudiRestoreTarget?
    private let service = ShaudiBackupService.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                PageTitle("Earlier backups")
                Text("Open one to see what is inside. Nothing changes until you say so.")
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                    .padding(.top, 4)
                backups("Your backups", service.automaticBackups, empty: "None yet. The first one is made by itself, or when you back up now.")
                backups("Kept before a restore", service.safetyBackups, empty: "Whenever you restore something, Shaudi first keeps a copy of what you had. It will be here.")
            }
            .font(ShaudiTheme.bodyFont(size: 17))
            .padding(.horizontal, ShaudiTheme.margin)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .pageRoom()
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
        .task { await service.refreshBackupInventory() }
        .sheet(item: $restoreTarget) { ShaudiRestoreSheet(url: $0.url) }
    }

    @ViewBuilder
    private func backups(_ title: String, _ files: [ShaudiStoredBackupFile], empty: String) -> some View {
        SectionTitle(title)
            .padding(.top, 30)
        if files.isEmpty {
            Text(empty)
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                .padding(.top, 4)
        } else {
            RowCard {
                ForEach(files) { file in
                    Button { restoreTarget = ShaudiRestoreTarget(url: file.url) } label: {
                        CardRow(title: "\(file.createdAt.dayName), \(file.createdAt.formatted(date: .omitted, time: .shortened))", note: note(for: file), opensPage: true)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 8)
        }
    }

    private func note(for file: ShaudiStoredBackupFile) -> String {
        let status = service.status
        let place = !file.isInCustomFolder ? "On this iPhone"
            : status.customFolderIsICloudDrive ? "In iCloud Drive" : "In “\(status.customFolderDisplayName ?? "your folder")”"
        return "\(place), \(ByteCountFormatter.string(fromByteCount: file.fileSizeBytes, countStyle: .file))"
    }
}
