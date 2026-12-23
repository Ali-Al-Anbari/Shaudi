//
//  ShaudiRestoreSheet.swift
//  Shaudi
//

import SwiftData
import SwiftUI

/// What a backup holds, and the choice between adding it and starting over from it. Nothing changes before the button.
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
                VStack(alignment: .leading, spacing: 16) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(ShaudiTheme.margin)
            }
            .bottomAction { mainButton }
            .shaudiTitle("Restore a backup")
            .toolbar {
                if !isFinished {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }.disabled(isRestoring)
                    }
                }
            }
            .shaudiSheet()
        }
        .interactiveDismissDisabled(isRestoring)
        .task { await load() }
    }

    private var isRestoring: Bool { if case .restoring = phase { true } else { false } }
    private var isFinished: Bool {
        switch phase { case .done, .failed: true; default: false }
    }

    @ViewBuilder private var content: some View {
        switch phase {
        case .loading:
            progress("Looking inside…")
        case .archive(let preview):
            archiveContent(preview)
        case .csv(let preview):
            csvContent(preview)
        case .restoring:
            progress(service.status.activeOperationLabel ?? "Restoring…", note: "Keep Shaudi open until this is done.")
        case .done(let lines):
            QuietNote(systemImage: "heart", title: "It’s all here", message: lines.joined(separator: "\n"))
        case .failed(let reason):
            QuietNote(systemImage: "exclamationmark.triangle", title: "That didn’t work", message: "\(reason)\n\nWhat you have now was not changed.")
        }
    }

    @ViewBuilder private var mainButton: some View {
        switch phase {
        case .loading, .restoring:
            EmptyView()
        case .archive:
            Button(mode == .merge ? "Add to What I Have" : "Replace Everything", role: mode == .replace ? .destructive : nil) {
                if mode == .replace { confirmReplace = true } else { restore() }
            }
            .buttonStyle(MainButtonStyle())
            .confirmationDialog("Replace everything you have now?", isPresented: $confirmReplace, titleVisibility: .visible) {
                Button("Replace Everything", role: .destructive) { restore() }
            } message: {
                Text("Your songs, playlists, stations, history and settings make way for this backup. Shaudi keeps a copy of them first, under “Earlier backups”.")
            }
        case .csv(let preview):
            Button("Add Them") { importTable(preview) }
                .buttonStyle(MainButtonStyle())
        case .done, .failed:
            Button("Done") { dismiss() }
                .buttonStyle(MainButtonStyle())
        }
    }

    private func progress(_ label: String, note: String? = nil) -> some View {
        VStack(spacing: 14) {
            ProgressView().controlSize(.large)
            Text(label)
            if let note { Text(note).foregroundStyle(ShaudiTheme.dashboardSecondaryText) }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 60)
        .accessibilityElement(children: .combine)
    }

    // MARK: A Shaudi backup

    @ViewBuilder
    private func archiveContent(_ preview: ShaudiBackupArchivePreview) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("From \(preview.createdAt.formatted(date: .long, time: .shortened))")
                .font(ShaudiTheme.bodyFont(size: 21, relativeTo: .title3).weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Text("Made on “\(preview.deviceName)”, \(ByteCountFormatter.string(fromByteCount: preview.fileSizeBytes, countStyle: .file))")
                .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
        }
        Text("Inside: \(contents(of: preview.summary)).")
            .padding(.bottom, 8)

        choice(.merge, "Add to what I have", "Keeps everything and adds what is missing.")
        choice(.replace, "Replace everything", "Takes away what you have now and puts this backup in its place.")

        Label("Before it starts, Shaudi keeps a copy of what you have now, so you can always go back.", systemImage: "arrow.uturn.backward.circle")
            .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
            .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            .padding(.top, 8)
    }

    private func contents(of summary: ShaudiBackupSummary) -> String {
        var parts = [summary.trackCount.counted("song", "songs"), summary.playlistCount.counted("playlist", "playlists")]
        if summary.listeningHistoryCount > 0 { parts.append(summary.listeningHistoryCount.counted("play", "plays")) }
        if summary.radioStationCount > 0 { parts.append(summary.radioStationCount.counted("station", "stations")) }
        if summary.artworkFileCount > 0 { parts.append(summary.artworkFileCount.counted("picture", "pictures")) }
        if summary.lyricsOffsetCount > 0 { parts.append(summary.lyricsOffsetCount.counted("lyrics timing", "lyrics timings")) }
        if summary.hasPreferences { parts.append("your fonts, colors and settings") }
        return parts.formatted(.list(type: .and))
    }

    private func choice(_ value: ShaudiBackupRestoreMode, _ title: String, _ note: String) -> some View {
        let isChosen = mode == value
        return Button { mode = value } label: {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isChosen ? ShaudiTheme.accentText : ShaudiTheme.dashboardSecondaryText)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).fontWeight(.semibold)
                    Text(note)
                        .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                        .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                }
                Spacer(minLength: 0)
            }
            .multilineTextAlignment(.leading)
            .padding(16)
            .modifier(ChoiceTile(isChosen: isChosen))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
        .sensoryFeedback(.selection, trigger: isChosen)
    }

    // MARK: A table of playlists

    @ViewBuilder
    private func csvContent(_ preview: ShaudiBackupImportPreview) -> some View {
        Text("This table holds \(preview.playlistNames.count.counted("playlist", "playlists")) with \(preview.uniqueTrackVideoIDs.count.counted("song", "songs")).")
            .font(ShaudiTheme.bodyFont(size: 21, relativeTo: .title3))
        if preview.invalidRowCount > 0 {
            Text("\(preview.invalidRowCount.counted("line has", "lines have")) no usable YouTube link and will be left out.")
        }
        Text("They are added to what you have. Nothing is deleted.")
            .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
    }

    private func importTable(_ preview: ShaudiBackupImportPreview) {
        do {
            let result = try service.restoreLegacyCSV(preview, modelContext: modelContext)
            var lines = ["\(result.importedTrackCount.counted("song", "songs")) and \(result.createdPlaylistCount.counted("playlist", "playlists")) added"]
            if result.skippedDuplicateMembershipCount > 0 { lines.append("\(result.skippedDuplicateMembershipCount) already there") }
            phase = .done(lines)
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    // MARK: Work

    private func load() async {
        do {
            switch try await service.inspectImportFile(at: url) {
            case .archive(let preview): phase = .archive(preview)
            case .legacyCSV(let preview, _): phase = .csv(preview)
            }
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    private func restore() {
        phase = .restoring
        Task {
            do {
                let result = try await service.restoreArchive(at: url, mode: mode, modelContext: modelContext)
                let verb = mode == .replace ? "restored" : "added"
                func line(_ count: Int, _ one: String, _ many: String, present: Int) -> String {
                    "\(count.counted(one, many)) \(verb)" + (mode == .merge && present > 0 ? ", \(present.formatted()) already there" : "")
                }
                var lines = [
                    line(result.tracksImported, "song", "songs", present: result.tracksReused),
                    line(result.playlistsImported, "playlist", "playlists", present: result.playlistsReused),
                    "\(result.historyEntriesImported.counted("play", "plays")) and \(result.radioStationsImported.counted("station", "stations")) \(verb)"
                ]
                lines += result.warnings
                if result.safetyBackupURL != nil { lines.append("\nWhat you had before is under “Earlier backups”.") }
                phase = .done(lines)
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }
}
