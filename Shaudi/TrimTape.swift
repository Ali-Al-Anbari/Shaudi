//
//  TrimTape.swift
//  Shaudi
//

import SwiftUI

/// A song as a strip of tape with its time marked on it. The part that plays is framed between two handles, and a needle
/// carries the time it stands at. Handles stand outside the part they frame, so they never cover each other.
struct TrimTape: View {
    enum Mark { case start, needle, end }

    let duration: TimeInterval
    let start: TimeInterval
    let end: TimeInterval
    let needle: TimeInterval
    /// Called while a mark is being moved, and once more when it is let go.
    let move: (_ mark: Mark, _ time: TimeInterval, _ isDone: Bool) -> Void

    @State private var grabbedTime: TimeInterval?
    @State private var width: CGFloat = 340
    private let inset: CGFloat = 22
    private let height: CGFloat = 68
    private let needleRoom: CGFloat = 38

    private var tapeWidth: CGFloat { max(1, width - inset * 2) }
    private func x(_ time: TimeInterval) -> CGFloat { inset + tapeWidth * time / duration }

    var body: some View {
        ZStack(alignment: .topLeading) {
            tape
                .frame(height: height)
                .offset(y: needleRoom)
            needleView
            // Touching the tape puts the needle there; the handles lie above this.
            Color.clear
                .contentShape(Rectangle())
                .gesture(needleDrag)
                .accessibilityElement()
                .accessibilityLabel("Listening position")
                .adjustable(value: needle) { step in move(.needle, needle + step * 5, true) }
            handle(.start, at: x(start) - inset / 2, time: start)
            handle(.end, at: x(end) + inset / 2, time: end)
        }
        .frame(height: needleRoom + height)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        // Time runs from left to right in every language.
        .environment(\.layoutDirection, .leftToRight)
    }

    private var tape: some View {
        ZStack(alignment: .topLeading) {
            ShaudiTheme.dashboardCard
            ShaudiTheme.accent.opacity(0.3)
                .frame(width: max(0, x(end) - x(start)))
                .offset(x: x(start))
            scale
            // What does not play lies in the dark.
            HStack(spacing: 0) {
                ShaudiTheme.sheetBackground.opacity(0.62).frame(width: max(0, x(start) - inset))
                Color.clear.frame(width: max(0, x(end) - x(start) + inset * 2))
                ShaudiTheme.sheetBackground.opacity(0.62)
            }
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(ShaudiTheme.accentText, lineWidth: 3)
                .frame(width: max(0, x(end) - x(start) + inset * 2))
                .offset(x: x(start) - inset)
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityHidden(true)
    }

    private var scale: some View {
        Canvas { context, size in
            let (step, labelled) = Self.scale(duration: duration, width: tapeWidth)
            for index in 0...Int(duration / step) {
                let time = Double(index) * step, isLabelled = time.truncatingRemainder(dividingBy: labelled) == 0
                context.fill(
                    Path(CGRect(x: x(time) - 0.75, y: 3, width: 1.5, height: isLabelled ? 17 : 9)),
                    with: .color(.white.opacity(isLabelled ? 0.6 : 0.3))
                )
                // A number the handles would cut in half is left out.
                if isLabelled, abs(x(time) - x(start) + inset / 2) > 28, abs(x(time) - x(end) - inset / 2) > 28, time > 0 {
                    context.draw(
                        Text(YouTubeDuration.formatted(time)).font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote))
                            .foregroundStyle(.white.opacity(0.7)),
                        at: CGPoint(x: x(time), y: size.height * 0.6)
                    )
                }
            }
        }
        // The scale has only so much room; the times below it grow with the text size.
        .dynamicTypeSize(...DynamicTypeSize.large)
    }

    /// How many seconds lie between two marks and between two numbers, so that neither run into each other.
    nonisolated static func scale(duration: TimeInterval, width: CGFloat) -> (step: TimeInterval, labelled: TimeInterval) {
        let steps: [TimeInterval] = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 1_800, 3_600, 7_200, 21_600, 86_400]
        let perSecond = width / max(duration, 1)
        let step = steps.first { $0 * perSecond >= 7 } ?? duration
        let labelled = steps.first { $0 * perSecond >= 50 && $0.truncatingRemainder(dividingBy: step) == 0 } ?? duration
        return (step, labelled)
    }

    private var needleView: some View {
        ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(.white)
                .frame(width: 2.5, height: height + 10)
                .offset(x: x(needle) - 1.25, y: needleRoom - 10)
            Text(YouTubeDuration.formatted(needle))
                .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline).weight(.semibold).monospacedDigit())
                .foregroundStyle(ShaudiTheme.dashboardBackground)
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                .frame(width: labelWidth, height: 28)
                .background(.white, in: Capsule())
                // At the ends the time stays on the page while its needle goes on.
                .offset(x: min(max(x(needle) - labelWidth / 2, 0), width - labelWidth))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var labelWidth: CGFloat { duration >= 3_600 ? 76 : 58 }

    private func handle(_ mark: Mark, at x: CGFloat, time: TimeInterval) -> some View {
        let isStart = mark == .start
        return UnevenRoundedRectangle(
            topLeadingRadius: isStart ? 14 : 0, bottomLeadingRadius: isStart ? 14 : 0,
            bottomTrailingRadius: isStart ? 0 : 14, topTrailingRadius: isStart ? 0 : 14, style: .continuous
        )
        .fill(ShaudiTheme.accentText)
        .frame(width: inset, height: height)
        .overlay {
            Image(systemName: isStart ? "chevron.compact.left" : "chevron.compact.right")
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(ShaudiTheme.dashboardBackground)
        }
        // The touch area reaches outward, away from the part that plays.
        .padding(isStart ? .leading : .trailing, 14)
        .padding(isStart ? .trailing : .leading, 8)
        .contentShape(Rectangle())
        .accessibilityElement()
        .accessibilityLabel(isStart ? "Start" : "End")
        .adjustable(value: time) { step in move(mark, time + step, true) }
        .position(x: x + (isStart ? -3 : 3), y: needleRoom + height / 2)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    // Each touch begins at zero. iOS may have taken the last one away without telling of its end.
                    let from = value.translation == .zero ? time : grabbedTime ?? time
                    grabbedTime = from
                    move(mark, from + value.translation.width / tapeWidth * duration, false)
                }
                .onEnded { value in
                    move(mark, (grabbedTime ?? time) + value.translation.width / tapeWidth * duration, true)
                    grabbedTime = nil
                }
        )
    }

    private var needleDrag: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { move(.needle, ($0.location.x - inset) / tapeWidth * duration, false) }
            .onEnded { move(.needle, ($0.location.x - inset) / tapeWidth * duration, true) }
    }
}

private extension View {
    /// Moved by swiping up and down with VoiceOver, one step at a time.
    func adjustable(value: TimeInterval, _ change: @escaping (Double) -> Void) -> some View {
        accessibilityValue(Duration.seconds(value.rounded()).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide)))
            .accessibilityAdjustableAction { change($0 == .increment ? 1 : -1) }
    }
}
