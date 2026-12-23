import Foundation
import SwiftData
import SwiftUI
import UIKit

enum ShaudiBackupSettingsError: LocalizedError, Equatable {
    case wrongFileType
    case inaccessibleFile
    case noPreview
    case noExportSelection
    case noExportableSongs(Int)

    var errorDescription: String? {
        switch self {
        case .wrongFileType: "Choose a CSV file."
        case .inaccessibleFile: "Shaudi can’t open this file. Save it to Files, then choose it again."
        case .noPreview: "Choose a file first."
        case .noExportSelection: "Choose at least one playlist."
        case .noExportableSongs(let count): "There is nothing to export: \(count.counted("song has", "songs have")) no usable YouTube link."
        }
    }
}

enum ShaudiBackupExportMode {
    case one, multiple, full

    static func selection(
        for mode: Self,
        playlists: [Playlist],
        selectedIDs: Set<ObjectIdentifier>
    ) -> ShaudiBackupSelection? {
        switch mode {
        case .one:
            guard let playlist = playlists.first(where: { selectedIDs.contains(ObjectIdentifier($0)) }) else { return nil }
            return .playlist(playlist)
        case .multiple:
            let selected = playlists.filter { selectedIDs.contains(ObjectIdentifier($0)) }
            return selected.isEmpty ? nil : .playlists(selected)
        case .full:
            return .fullBackup
        }
    }
}

enum ShaudiBackupTemporaryFile {
    static func write(_ result: ShaudiBackupExportResult, in root: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let folder = root.appendingPathComponent("ShaudiBackup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            let url = folder.appendingPathComponent(result.suggestedFilename, isDirectory: false)
            try result.csvData.write(to: url, options: .atomic)
            return url
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    static func remove(_ url: URL?) {
        guard let url else { return }
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}

@MainActor @Observable
final class ShaudiBackupCoordinator {
    private(set) var preview: ShaudiBackupImportPreview?
    private(set) var result: ShaudiBackupImportResult?
    private(set) var isApplying = false
    var errorMessage: String?

    func prepareImport(from url: URL) throws {
        guard ["csv", "txt"].contains(url.pathExtension.lowercased()) else {
            throw ShaudiBackupSettingsError.wrongFileType
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw ShaudiBackupSettingsError.inaccessibleFile
        }
        try prepareImport(data: data)
    }

    func prepareImport(data: Data) throws {
        preview = nil
        result = nil
        preview = try ShaudiBackupImporter.preview(data: data)
    }

    func cancelImport() {
        guard !isApplying else { return }
        preview = nil
        result = nil
        errorMessage = nil
    }

    func beginImport() -> Bool {
        guard !isApplying, preview != nil else { return false }
        isApplying = true
        return true
    }

    @discardableResult
    func confirmImport(in context: ModelContext) throws -> Bool {
        guard isApplying else { return false }
        guard let preview else { throw ShaudiBackupSettingsError.noPreview }
        defer { isApplying = false }
        result = try ShaudiBackupImporter.apply(preview, in: context)
        return true
    }
}

struct ShaudiBackupShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// Playlists as a table other apps can read: one, several, or the whole Library.
struct ShaudiBackupExportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \Playlist.dateCreated, order: .reverse) private var playlists: [Playlist]
    @Query(sort: \Track.dateAdded, order: .reverse) private var libraryTracks: [Track]

    @State private var isWholeLibrary = true
    @State private var selectedIDs = Set<ObjectIdentifier>()
    @State private var exportResult: ShaudiBackupExportResult?
    @State private var exportURL: URL?
    @State private var isShowingShare = false
    @State private var errorMessage: String?

    private var mode: ShaudiBackupExportMode {
        isWholeLibrary ? .full : selectedIDs.count == 1 ? .one : .multiple
    }

    var body: some View {
        NavigationStack {
            Group {
                if let exportResult, exportResult.skippedTrackCount > 0 { warning(exportResult) } else { choices }
            }
            .bottomAction { mainButton }
            .shaudiTitle("Export playlists")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .shaudiSheet()
        }
        .sheet(isPresented: $isShowingShare, onDismiss: {
            ShaudiBackupTemporaryFile.remove(exportURL)
            exportURL = nil
            dismiss()
        }) {
            if let exportURL { ShaudiBackupShareSheet(url: exportURL) }
        }
        .alert("Couldn’t Export", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .onDisappear {
            if !isShowingShare { ShaudiBackupTemporaryFile.remove(exportURL) }
        }
    }

    private var choices: some View {
        List {
            row("My whole Library", note: "All playlists, and the songs that are in none.", isChosen: isWholeLibrary) {
                isWholeLibrary = true
                selectedIDs = []
            } cover: {
                Image(systemName: "music.note.house")
                    .font(.title3)
                    .foregroundStyle(ShaudiTheme.lavenderText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(ShaudiTheme.dashboardPlaceholder)
            }
            ForEach(playlists) { playlist in
                let id = ObjectIdentifier(playlist)
                row(playlist.name, note: playlist.tracks.count.counted("song", "songs"), isChosen: selectedIDs.contains(id)) {
                    selectedIDs.formSymmetricDifference([id])
                    isWholeLibrary = selectedIDs.isEmpty
                } cover: {
                    PlaylistArtworkView(playlist: playlist)
                }
            }
        }
        .listStyle(.plain)
        .sensoryFeedback(.selection, trigger: selectedIDs)
    }

    private func row(
        _ title: String, note: String, isChosen: Bool, choose: @escaping () -> Void, @ViewBuilder cover: () -> some View
    ) -> some View {
        Button(action: choose) {
            HStack(spacing: 14) {
                cover()
                    .frame(width: 50, height: 50)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(note)
                        .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                        .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                }
                Spacer(minLength: 0)
                Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isChosen ? ShaudiTheme.accentText : ShaudiTheme.dashboardSecondaryText)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
        .pageRow()
    }

    private func warning(_ result: ShaudiBackupExportResult) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("\(result.exportedSongCount.counted("song is", "songs are")) in the file. \(result.skippedTrackCount.counted("song has", "songs have")) no usable YouTube link and had to stay out:")
                    .font(ShaudiTheme.bodyFont(size: 21, relativeTo: .title3))
                ForEach(Array(result.skippedTracks.prefix(5).enumerated()), id: \.offset) { _, track in
                    Text(track.title).foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                }
                if result.skippedTrackCount > 5 {
                    Text("and \((result.skippedTrackCount - 5).formatted()) more").foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(ShaudiTheme.margin)
        }
    }

    private var mainButton: some View {
        Button {
            if let exportResult { share(exportResult) } else { exportSelected() }
        } label: {
            Text(exportResult != nil ? "Share the File" : isWholeLibrary ? "Export Everything"
                 : "Export \(selectedIDs.count.counted("Playlist", "Playlists"))")
        }
        .buttonStyle(MainButtonStyle())
    }

    private func exportSelected() {
        guard let selection = ShaudiBackupExportMode.selection(for: mode, playlists: playlists, selectedIDs: selectedIDs)
        else { errorMessage = ShaudiBackupSettingsError.noExportSelection.localizedDescription; return }
        do {
            let result = try ShaudiBackupExporter.export(selection, allPlaylists: playlists, libraryTracks: libraryTracks)
            exportResult = result
            if result.skippedTrackCount == 0 { share(result) }
        } catch ShaudiBackupExportError.noValidRows(let skipped) {
            errorMessage = ShaudiBackupSettingsError.noExportableSongs(skipped.count).localizedDescription
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func share(_ result: ShaudiBackupExportResult) {
        do {
            exportURL = try ShaudiBackupTemporaryFile.write(result)
            isShowingShare = true
        } catch {
            errorMessage = "The file couldn’t be written. \(error.localizedDescription)"
        }
    }
}

struct ShaudiBackupImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    let backup: ShaudiBackupCoordinator

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let result = backup.result {
                        resultContent(result)
                    } else if let preview = backup.preview {
                        previewContent(preview)
                    }
                }
                .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .body))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            .background(ShaudiTheme.dashboardBackground)
            .navigationTitle(backup.result == nil ? "Restore Shaudi Backup" : "Import Complete")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(backup.isApplying)
        }
        .tint(ShaudiTheme.accentText)
        .presentationDetents([.medium, .large])
        .alert("Import Failed", isPresented: Binding(
            get: { backup.errorMessage != nil },
            set: { if !$0 { backup.errorMessage = nil } }
        )) {
            Button("OK") { backup.errorMessage = nil }
        } message: {
            Text(backup.errorMessage ?? "")
        }
    }

    private func previewContent(_ preview: ShaudiBackupImportPreview) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("\(preview.playlistNames.count) playlists")
            Text("\(preview.uniqueTrackVideoIDs.count) songs")
            Text("Your existing library will not be deleted. Imported data will be merged with your current library.")
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            if preview.invalidRowCount > 0 {
                Text("\(preview.invalidRowCount) invalid rows will be skipped")
                ForEach(Array(preview.warnings.prefix(5).enumerated()), id: \.offset) { _, warning in
                    Text("Row \(warning.rowNumber): \(warning.reason)")
                        .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .caption))
                        .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                }
            }
            HStack {
                Button("Cancel") {
                    backup.cancelImport()
                    dismiss()
                }
                .disabled(backup.isApplying)
                Spacer()
                Button {
                    guard backup.beginImport() else { return }
                    Task { @MainActor in
                        await Task.yield()
                        do { try backup.confirmImport(in: modelContext) }
                        catch { backup.errorMessage = error.localizedDescription }
                    }
                } label: {
                    if backup.isApplying { ProgressView() } else { Text("Import") }
                }
                .buttonStyle(.borderedProminent)
                .disabled(backup.isApplying)
            }
        }
    }

    private func resultContent(_ result: ShaudiBackupImportResult) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(result.importedTrackCount) tracks added")
            Text("\(result.reusedTrackCount) existing tracks reused")
            Text("\(result.createdPlaylistCount) playlists created")
            Text("\(result.reusedPlaylistCount) playlists reused")
            Text("\(result.addedMembershipCount) playlist memberships added")
            Text("\(result.skippedDuplicateMembershipCount) duplicates skipped")
            if result.skippedInvalidRowCount > 0 {
                Text("\(result.skippedInvalidRowCount) invalid rows skipped")
            }
            Button("Done") { dismiss() }
                .buttonStyle(.borderedProminent)
                .padding(.top, 8)
        }
    }
}
