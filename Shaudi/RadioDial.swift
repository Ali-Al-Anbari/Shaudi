//
//  RadioDial.swift
//  Shaudi
//

import SwiftUI

/// The glass of an old radio. The presets are printed where they lie between familiar and adventurous, and a needle with a
/// lamp behind it shows where the station stands. Drag anywhere to turn it, or tap a name.
struct RadioDial: View {
    @Binding var tuning: RadioTuning
    /// The lamp burns while the station is on the air.
    var isLit = true
    /// Counts the starts: with each one the needle looks for the signal once.
    var starts = 0

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var width: CGFloat = 1

    private static let inset: CGFloat = 18
    private var needle: CGFloat { width * tuning.dialPosition }
    private var glide: Animation? { reduceMotion ? nil : .spring(response: 0.5, dampingFraction: 0.8) }

    var body: some View {
        VStack(spacing: 8) {
            // Larger names would run into each other on the glass, so they are listed below it.
            if dynamicTypeSize >= .xxLarge {
                scale
                    .padding(.vertical, 14)
                    .modifier(DialGlass(needle: needle + Self.inset, isLit: isLit, inset: Self.inset))
                    .gesture(turning)
                ends
                ForEach(RadioPreset.onDial) { preset in
                    presetButton(preset).frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                // Neighbours stand in different rows, to keep their names apart.
                VStack(spacing: 0) {
                    names(startingAt: 0)
                    scale
                    names(startingAt: 1)
                }
                .padding(.vertical, 4)
                .modifier(DialGlass(needle: needle + Self.inset, isLit: isLit, inset: Self.inset))
                .gesture(turning)
                ends
            }
        }
        .sensoryFeedback(.selection, trigger: Int((tuning.dialPosition * 50).rounded()))
        .sensoryFeedback(trigger: tuning.matchesPreset) { _, matches in matches ? .impact(weight: .medium) : nil }
    }

    // MARK: Parts

    private var scale: some View {
        ZStack(alignment: .leading) {
            DialMarks().fill(.white.opacity(0.34))
            // The marks around the needle catch its light.
            DialMarks().fill(ShaudiTheme.accentText)
                .mask(alignment: .leading) {
                    LinearGradient(colors: [.clear, .black, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: 96)
                        .offset(x: needle - 48)
                }
            Capsule()
                .fill(ShaudiTheme.accentText)
                .frame(width: 3)
                .shadow(color: ShaudiTheme.accent, radius: 7)
                .offset(x: needle - 1.5)
                .phaseAnimator([0, -0.05, 0.034, -0.014, 0], trigger: reduceMotion ? 0 : starts) { needle, drift in
                    needle.offset(x: drift * width)
                } animation: { _ in .easeInOut(duration: 0.3) }
        }
        .frame(height: 38)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = max(1, $0) }
        .accessibilityElement()
        .accessibilityLabel("Station character")
        .accessibilityValue(tuning.matchesPreset ? tuning.preset.title : tuning.dialDescription)
        .accessibilityHint("From familiar to adventurous")
        .accessibilityAdjustableAction { direction in
            turn(to: tuning.dialPosition + (direction == .increment ? 0.05 : -0.05))
        }
    }

    private func names(startingAt first: Int) -> some View {
        ZStack(alignment: .leading) {
            Color.clear.frame(maxWidth: .infinity, maxHeight: 0)
            ForEach(Array(stride(from: first, to: RadioPreset.onDial.count, by: 2)), id: \.self) { index in
                let preset = RadioPreset.onDial[index]
                presetButton(preset)
                    .fixedSize()
                    .alignmentGuide(.leading) { $0.width / 2 - width * preset.tuning.dialPosition }
            }
        }
    }

    private func presetButton(_ preset: RadioPreset) -> some View {
        let isChosen = tuning.preset == preset && tuning.matchesPreset
        return Button {
            withAnimation(glide) { tuning = tuning.applying(preset) }
        } label: {
            Text(preset.title)
                .font(ShaudiTheme.scriptFont(size: width < 320 ? 20 : 23, relativeTo: .title3))
                .foregroundStyle(isChosen ? ShaudiTheme.accentText : ShaudiTheme.dashboardPrimaryText.opacity(0.75))
                .shadow(color: isChosen ? ShaudiTheme.accent : .clear, radius: 8)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(RadioPressStyle())
        .accessibilityHint(preset.tagline)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }

    private var ends: some View {
        HStack {
            Text("Familiar")
            Spacer()
            Text("Adventurous")
        }
        .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote))
        .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
        .padding(.horizontal, 4)
        .accessibilityHidden(true)
    }

    // MARK: Turning

    private var turning: SidewaysDrag {
        SidewaysDrag { x in turn(to: Double((x - Self.inset) / width)) }
    }

    private func turn(to position: Double) {
        // Close to a name the needle falls into place.
        let preset = RadioPreset.onDial.first { abs($0.tuning.dialPosition - position) * width < 7 }
        let next = preset.map(tuning.applying) ?? tuning.turned(to: position)
        guard next != tuning else { return }
        withAnimation(reduceMotion ? nil : .interactiveSpring(response: 0.2)) { tuning = next }
    }
}

/// Fifty steps, every fifth one longer.
private struct DialMarks: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        for step in 0...50 {
            let height: CGFloat = step.isMultiple(of: 5) ? 16 : 8
            let x = rect.minX + rect.width * CGFloat(step) / 50
            path.addRect(CGRect(x: x - 0.6, y: rect.midY - height / 2, width: 1.2, height: height))
        }
        return path
    }
}

/// Dark glass over the page, lit from behind where the needle stands.
private struct DialGlass: ViewModifier {
    let needle: CGFloat
    let isLit: Bool
    let inset: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: ShaudiTheme.cardRadius, style: .continuous)
        content
            .padding(.horizontal, inset)
            .background(alignment: .leading) {
                RadialGradient(colors: [ShaudiTheme.accent, ShaudiTheme.accent.opacity(0)], center: .center, startRadius: 0, endRadius: 130)
                    .frame(width: 260, height: 260)
                    .offset(x: needle - 130)
                    .opacity(isLit ? 0.62 : 0.24)
                    .animation(.easeOut(duration: 0.6), value: isLit)
            }
            .background(.white.opacity(0.06))
            .clipShape(shape)
            .overlay { shape.strokeBorder(.white.opacity(0.1)) }
            .contentShape(shape)
    }
}

/// A drag to the side. SwiftUI's own takes a drag in any direction, so a finger that only wanted to scroll past the dial would
/// turn it and the page would stand still. This one lets go of everything that is not sideways, and the page, the tabs and the
/// swipe back wait until that is clear.
private struct SidewaysDrag: UIGestureRecognizerRepresentable {
    /// Where the finger is, in the view's own coordinates.
    let onChange: (CGFloat) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        return pan
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        // Where the finger lifts counts as well: a quick flick may report little else.
        guard [.began, .changed, .ended].contains(pan.state) else { return }
        onChange(context.converter.localLocation.x)
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return false }
            let way = pan.translation(in: pan.view)
            return abs(way.x) > abs(way.y)
        }

        func gestureRecognizer(_: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            other is UIPanGestureRecognizer
        }
    }
}
