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

/// One line in Settings: a tap asks first, then the line itself tells how far it is and what came of it.
struct MetadataCleanupSection: View {
    @Environment(\.modelContext) private var modelContext
    @StateObject private var model: MetadataCleanupModel
    @State private var isConfirming = false

    @MainActor
    init(model: MetadataCleanupModel? = nil) {
        _model = StateObject(wrappedValue: model ?? MetadataCleanupModel())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { isConfirming = true } label: {
                CardRow(title: "Song names", note: note, systemImage: symbol, verb: model.isRunning ? nil : "Tidy")
            }
            .buttonStyle(.plain)
            .disabled(model.isRunning)
            .sensoryFeedback(.success, trigger: finishedToken)

            if case .running(let done, let total) = model.phase {
                ProgressView(value: Double(done), total: Double(max(total, 1)))
                    .tint(ShaudiTheme.accentText)
                    .padding(.bottom, 14)
                    .accessibilityHidden(true)
            }
        }
        .onChange(of: model.phase) { _, phase in
            if case .finished(let summary) = phase { AccessibilityNotification.Announcement(message(for: summary)).post() }
        }
        .confirmationDialog("Tidy your song names?", isPresented: $isConfirming, titleVisibility: .visible) {
            Button("Tidy Names") { Task { await model.run(in: modelContext) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Songs and artists get the names a music service would use. A title you wrote yourself changes only if it still looks like a YouTube title. Artists you set by hand, playlists, history, stations and covers stay as they are.")
        }
    }

    private var symbol: String {
        switch model.phase {
        case .idle, .running: "wand.and.stars"
        case .finished: "checkmark.circle"
        case .failed: "exclamationmark.triangle"
        }
    }

    private var note: String {
        switch model.phase {
        case .idle: "“Artist - Song (Official Video)” becomes “Song” by Artist."
        case .running(let done, let total): "Tidying \(done) of \(total) songs…"
        case .finished(let summary): message(for: summary)
        case .failed(let message): "It didn’t work, and nothing was changed. \(message)"
        }
    }

    private var finishedToken: Int {
        if case .finished(let summary) = model.phase { return summary.updated + 1 }
        return 0
    }

    private func message(for summary: MetadataCleanupSummary) -> String {
        if summary.total == 0 { return "Your Library is still empty." }
        var parts = [summary.updated == 0 ? "Everything was tidy already." : "Tidied \(summary.updated) of \(summary.total) songs."]
        if summary.keptEdits > 0 { parts.append("\(summary.keptEdits) you wrote yourself stayed as they were.") }
        return parts.joined(separator: " ")
    }
}
