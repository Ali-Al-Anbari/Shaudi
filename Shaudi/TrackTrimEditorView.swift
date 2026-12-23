//
//  TrackTrimEditorView.swift
//  Shaudi
//

import SwiftUI

/// Chooses the part of a song that Shaudi plays, and lets it be heard before it is kept.
struct TrackTrimEditorView: View {
    let track: Track

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @EnvironmentObject private var playbackManager: PlaybackManager
    @State private var start: TimeInterval
    @State private var end: TimeInterval
    @State private var needle: TimeInterval
    @State private var isMovingNeedle = false

    private let minimumLength: TimeInterval = 1

    init(track: Track) {
        self.track = track

        let duration = track.duration?.isFinite == true ? max(0, track.duration ?? 0) : 0
        let start = track.playbackStartTime ?? 0
        let end = track.playbackEndTime ?? duration
        let isValid = start >= 0 && start < end && end <= duration
        _start = State(initialValue: isValid ? start : 0)
        _end = State(initialValue: isValid ? end : duration)
        _needle = State(initialValue: isValid ? start : 0)
    }

    private var duration: TimeInterval? {
        guard let duration = track.duration, duration.isFinite, duration > minimumLength else { return nil }
        return duration
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    SongRowLabel(track: track)
                    if let duration {
                        editor(for: duration)
                    } else {
                        QuietNote(systemImage: "clock", title: "Its length isn’t known yet", message: "Play the song once, then trim it.")
                    }
                }
                .padding(.horizontal, ShaudiTheme.margin)
                .padding(.vertical, 8)
            }
            .scrollBounceBehavior(.basedOnSize)
            .bottomAction {
                Button(duration == nil ? "Done" : "Save", action: save).buttonStyle(MainButtonStyle())
            }
            .shaudiTitle("Trim song")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .shaudiSheet()
        }
        .presentationDetents(dynamicTypeSize.isAccessibilitySize ? [.large] : [.height(590), .large])
        .onDisappear { playbackManager.endTrimPreview(for: track) }
        .onReceive(playbackManager.$trimPreviewTime) { time in
            guard !isMovingNeedle, playbackManager.isTrimPreviewing(track), let time else { return }
            needle = min(max(time, start), end)
        }
    }

    @ViewBuilder
    private func editor(for duration: TimeInterval) -> some View {
        let isTrimmed = start > 0.001 || end < duration - 0.001
        TrimTape(duration: duration, start: start, end: end, needle: needle) { mark, time, isDone in
            move(mark, to: time, isDone: isDone, duration: duration)
        }
        HStack {
            time("Start", start, alignment: .leading)
            Spacer()
            time("End", end, alignment: .trailing)
        }
        // The handles are read out with their times already.
        .accessibilityHidden(true)

        preview(isTrimmed: isTrimmed, duration: duration)

        Text(isTrimmed ? "Shaudi plays \(YouTubeDuration.formatted(end - start)) of \(YouTubeDuration.formatted(duration))." : "Shaudi plays the whole song.")
        Text("Drag the two handles to set the start and the end. Touch the tape to listen from there.")
            .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
            .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
    }

    private func time(_ title: String, _ value: TimeInterval, alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 0) {
            Text(title)
                .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            Text(YouTubeDuration.formatted(value))
                .font(ShaudiTheme.bodyFont(size: 24, relativeTo: .title2).monospacedDigit())
        }
    }

    @ViewBuilder
    private func preview(isTrimmed: Bool, duration: TimeInterval) -> some View {
        let isPreviewing = playbackManager.isTrimPreviewing(track)
        let state = isPreviewing ? playbackManager.state : .idle
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
        layout {
            Button(action: togglePreview) {
                Label(
                    state.isStarting ? "Starting…" : state.hasFailed ? "Try Again" : state == .playing ? "Pause" : "Listen",
                    systemImage: state.hasFailed ? "arrow.clockwise" : state == .playing ? "pause.fill" : "play.fill"
                )
            }
            .disabled(state.isStarting)
            Button("Whole Song", systemImage: "arrow.counterclockwise") {
                start = 0
                end = duration
                needle = 0
                playbackManager.updateTrimPreviewRange(for: track, startTime: start, endTime: end)
            }
            .disabled(!isTrimmed)
        }
        .buttonStyle(QuietButtonStyle(fillsWidth: true))
        if case .failed(let message) = state {
            Text(message).foregroundStyle(ShaudiTheme.lavenderText)
        }
    }

    private func move(_ mark: TrimTape.Mark, to time: TimeInterval, isDone: Bool, duration: TimeInterval) {
        switch mark {
        case .start:
            start = max(0, min(time, end - minimumLength))
            needle = max(needle, start)
        case .needle:
            needle = min(max(time, start), end)
            isMovingNeedle = !isDone
        case .end:
            end = min(duration, max(time, start + minimumLength))
            needle = min(needle, end)
        }
        guard isDone else { return }
        if mark == .needle {
            playbackManager.seekTrimPreview(for: track, to: needle)
        } else {
            playbackManager.updateTrimPreviewRange(for: track, startTime: start, endTime: end)
        }
    }

    private func togglePreview() {
        if playbackManager.isTrimPreviewing(track) {
            if playbackManager.state == .playing { return playbackManager.pauseTrimPreview(for: track) }
            guard playbackManager.state.hasFailed else { return playbackManager.resumeTrimPreview(for: track) }
            // A preview that failed cannot be resumed, only begun again.
            playbackManager.endTrimPreview(for: track)
        }
        playbackManager.beginTrimPreview(track, startTime: start, endTime: end, previewTime: needle)
    }

    private func save() {
        if let duration {
            track.playbackStartTime = start <= 0.001 ? nil : start
            track.playbackEndTime = abs(end - duration) <= 0.001 ? nil : end
        }
        playbackManager.endTrimPreview(for: track)
        dismiss()
    }
}
