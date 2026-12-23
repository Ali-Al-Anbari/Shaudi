//
//  MetadataCleanup.swift
//  Shaudi
//

import Combine
import SwiftData
import SwiftUI

struct MetadataCleanupSummary: Equatable {
    var total = 0
    var updated = 0
    var alreadyClean = 0
    /// Titles the listener edited after they were cleaned: left exactly as written.
    var keptEdits = 0
}

/// Cleans the on-device catalog from the original titles and channels. Local, idempotent and non-destructive: it
/// only fills the cleaned fields next to the originals, so identities, playlists, history, Radio stations, artwork,
/// custom artists, trims and playback state are never touched.
@MainActor
enum MetadataCleanup {
    static func apply(to tracks: [Track], batchSize: Int = 150, progress: (Int, Int) -> Void = { _, _ in }) async -> MetadataCleanupSummary {
        var summary = MetadataCleanupSummary(total: tracks.count)
        for (index, track) in tracks.enumerated() {
            if track.hasCurrentNormalizedMetadata {
                summary.alreadyClean += 1
            } else if track.metadataNormalizationVersion > 0, let source = track.normalizedSourceTitle, source != track.title {
                summary.keptEdits += 1
            } else {
                let before = (track.displayTitle, track.displayArtist)
                track.refreshNormalizedMetadata()
                if before == (track.displayTitle, track.displayArtist) { summary.alreadyClean += 1 } else { summary.updated += 1 }
            }
            if (index + 1) % batchSize == 0 {
                progress(index + 1, tracks.count)
                await Task.yield()
            }
        }
        progress(tracks.count, tracks.count)
        return summary
    }
}

@MainActor
final class MetadataCleanupModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case running(done: Int, total: Int)
        case finished(MetadataCleanupSummary)
        case failed(String)
    }

    @Published private(set) var phase: Phase

    init(phase: Phase = .idle) { self.phase = phase }

    var isRunning: Bool { if case .running = phase { return true } else { return false } }

    func run(in context: ModelContext) async {
        guard !isRunning else { return }
        do {
            let tracks = try context.fetch(FetchDescriptor<Track>())
            phase = .running(done: 0, total: tracks.count)
            let summary = await MetadataCleanup.apply(to: tracks) { [weak self] done, total in
                self?.phase = .running(done: done, total: total)
            }
            if context.hasChanges { try context.save() }
            phase = .finished(summary)
        } catch {
            context.rollback()
            phase = .failed(error.localizedDescription)
        }
    }
}

/// Settings > Your Library: one action, with progress and a plain-language result.
struct MetadataCleanupSection: View {
    @Environment(\.modelContext) private var modelContext
    @StateObject private var model: MetadataCleanupModel
    @State private var isConfirming = false

    @MainActor
    init(model: MetadataCleanupModel? = nil) {
        _model = StateObject(wrappedValue: model ?? MetadataCleanupModel())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                isConfirming = true
            } label: {
                Label("Clean Up Song Titles", systemImage: "wand.and.stars")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .disabled(model.isRunning)
            .sensoryFeedback(.success, trigger: finishedToken)

            Text("Tidies names the way a music service would (“Artist - Song (Official Video)” becomes “Song” by Artist). Works offline, keeps your edits, and can be run again any time.")
                .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote))
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                .fixedSize(horizontal: false, vertical: true)

            switch model.phase {
            case .idle:
                EmptyView()
            case .running(let done, let total):
                ProgressView(value: Double(done), total: Double(max(total, 1)))
                    .tint(ShaudiTheme.accentText)
                Text("Cleaning \(done) of \(total) songs…")
                    .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                    .monospacedDigit()
            case .finished(let summary):
                Label(message(for: summary), systemImage: "checkmark.circle.fill")
                    .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote))
                    .foregroundStyle(ShaudiTheme.accentText)
            case .failed(let message):
                Label("Couldn’t finish: \(message). Nothing was changed.", systemImage: "exclamationmark.triangle.fill")
                    .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote))
                    .foregroundStyle(.red)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.phase)
        .confirmationDialog("Clean up song titles?", isPresented: $isConfirming, titleVisibility: .visible) {
            Button("Clean Up Titles") { Task { await model.run(in: modelContext) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Titles and artists will be tidied the way a music service shows them. Songs you renamed yourself may be tidied too if their wording still looks like a YouTube title (for example “(Official Video)”). Original YouTube names are kept, so playlists, history, Radio stations and artwork are unaffected. Artists you set by hand are never changed.")
        }
    }

    private var finishedToken: Int {
        if case .finished(let summary) = model.phase { return summary.updated + 1 }
        return 0
    }

    private func message(for summary: MetadataCleanupSummary) -> String {
        if summary.total == 0 { return "Your library is empty." }
        var parts = [summary.updated == 0 ? "Everything was already clean." : "Cleaned \(summary.updated) of \(summary.total) songs."]
        if summary.keptEdits > 0 { parts.append("\(summary.keptEdits) you edited were left as written.") }
        return parts.joined(separator: " ")
    }
}
