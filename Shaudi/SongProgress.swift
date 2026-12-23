//
//  SongProgress.swift
//  Shaudi
//

import SwiftUI

/// The song's line and its times. The playback clock lives here, not in `NowPlayingView`: a tick there re-evaluated the
/// whole screen four times a second (artwork identity, a scan of every playlist, the lyrics panel).
struct NowPlayingProgress: View {
    @ObservedObject var playbackManager: PlaybackManager
    @Binding var isScrubbing: Bool
    let didSeek: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var playbackTime: TimeInterval = 0

    private var isClockActive: Bool {
        playbackManager.state == .playing && scenePhase == .active && !isScrubbing
    }

    private var duration: TimeInterval? {
        playbackManager.currentEffectivePlaybackDuration
    }

    var body: some View {
        let duration = duration
        let progress = duration.map { $0 > 0 ? min(1, max(0, playbackTime / $0)) : 0 } ?? 0
        let isLarge = dynamicTypeSize.isAccessibilitySize
        VStack(spacing: isLarge ? 6 : 0) {
            SongPositionLine(time: $playbackTime, duration: duration, isScrubbing: $isScrubbing) {
                playbackManager.seek(toPlaybackProgressTime: playbackTime)
                didSeek()
            }

            HStack {
                Text(YouTubeDuration.formatted(playbackTime))
                Spacer()
                Text(duration.map { "−\(YouTubeDuration.formatted(max(0, $0 - playbackTime)))" } ?? "—")
            }
            .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote).monospacedDigit())
            .foregroundStyle(.white.opacity(0.7))
            .accessibilityHidden(true)
            .overlay { if !isLarge { LoveLine(progress: progress) } }

            if isLarge { LoveLine(progress: progress) }
        }
        .onAppear(perform: update)
        .task(id: isClockActive) {
            guard isClockActive else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250), tolerance: .milliseconds(50))
                guard !Task.isCancelled else { break }
                update()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, !isScrubbing { update() }
        }
        .onChange(of: playbackManager.state) { _, _ in
            if !isScrubbing { update() }
        }
        .onChange(of: playbackManager.currentPlayableTrack?.id) { _, _ in update() }
    }

    private func update() {
        playbackTime = min(max(0, playbackManager.currentPlaybackProgressTime ?? 0), duration ?? 0)
    }
}

/// The sentence every song says: it lights up from the first word to the last while the song plays.
struct LoveLine: View {
    let progress: Double

    var body: some View {
        let words = Text("Hey Shaudi, I LOVE YOU!!")
            .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .footnote).italic())
            // At very large text the sentence is wider than the phone; at its full width it pushed the whole deck aside.
            .minimumScaleFactor(0.5)
        words
            .foregroundStyle(ShaudiTheme.lavenderText.opacity(0.85))
            .overlay {
                words
                    .foregroundStyle(ShaudiTheme.lavenderText.mix(with: .white, by: 0.55))
                    .mask {
                        LinearGradient(
                            stops: [.init(color: .black, location: progress - 0.04), .init(color: .clear, location: progress + 0.04)],
                            startPoint: .leading, endPoint: .trailing
                        )
                    }
                    .accessibilityHidden(true)
            }
            .lineLimit(1)
    }
}

/// How far the song is. The heart that marks the open tab marks the place in the song as well; dragging anywhere along the
/// line moves it, a mere touch does not.
private struct SongPositionLine: View {
    @Binding var time: TimeInterval
    let duration: TimeInterval?
    @Binding var isScrubbing: Bool
    let onRelease: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var width: CGFloat = 1
    @State private var startTime: TimeInterval = 0
    /// Falls back by itself, also when iOS takes the touch away and the gesture never hears of its end.
    @GestureState private var isDragging = false

    private static let accessibilityStep: TimeInterval = 10

    var body: some View {
        let length = duration ?? 0
        let filled = length > 0 ? width * min(1, max(0, time / length)) : 0
        Capsule()
            .fill(.white.opacity(0.2))
            .overlay(alignment: .leading) {
                Capsule().fill(ShaudiTheme.accentText).frame(width: filled)
            }
            .frame(height: isScrubbing ? 7 : 5)
            .overlay(alignment: .leading) {
                if length > 0 {
                    Image(systemName: "heart.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(ShaudiTheme.accentText)
                        .scaleEffect(isScrubbing ? 1.6 : 1)
                        .offset(x: filled - 10)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = max(1, $0) }
            .animation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.7), value: isScrubbing)
            .gesture(
                DragGesture(minimumDistance: 1)
                    .updating($isDragging) { _, state, _ in state = true }
                    .onChanged { value in
                        guard length > 0 else { return }
                        if !isScrubbing {
                            startTime = time
                            isScrubbing = true
                        }
                        time = min(length, max(0, startTime + value.translation.width / width * length))
                    }
            )
            .onChange(of: isDragging) { _, isDragging in
                guard !isDragging, isScrubbing else { return }
                isScrubbing = false
                onRelease()
            }
            .accessibilityElement()
            .accessibilityLabel("Song position")
            .accessibilityValue(length > 0 ? "\(Self.spoken(time)) of \(Self.spoken(length))" : "Unknown")
            .accessibilityAdjustableAction { direction in
                guard length > 0 else { return }
                time = min(length, max(0, time + (direction == .increment ? Self.accessibilityStep : -Self.accessibilityStep)))
                onRelease()
            }
    }

    private static func spoken(_ time: TimeInterval) -> String {
        Duration.seconds(time.rounded()).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
    }
}

/// A ring that turns while a song is on its way.
struct LoadingRing: View {
    var lineWidth: CGFloat = 3
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isTurning = false

    var body: some View {
        Circle()
            .trim(from: 0, to: 0.7)
            .stroke(ShaudiTheme.accentText, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
            .rotationEffect(.degrees(isTurning ? 360 : 0))
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.linear(duration: 1.1).repeatForever(autoreverses: false)) { isTurning = true }
            }
            .accessibilityHidden(true)
    }
}
