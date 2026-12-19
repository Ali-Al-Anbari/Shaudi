//
//  RadioPlaybackBar.swift
//  Shaudi
//

import SwiftUI

// MARK: - The playback bar's station mark

/// Radio's mark and the station's name in the listener's accent colour, beside the artist in the playback bar.
/// Tapping it opens the station. A long name gives way before the artist does.
struct RadioStationChip: View {
    let name: String
    var onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 4) {
                RadioSignalMark(size: 14, tint: ShaudiTheme.accent)
                Text(name)
                    .font(ShaudiTheme.bodyFont(size: 12, relativeTo: .caption).weight(.semibold))
                    .foregroundStyle(Self.legible(ShaudiTheme.accent))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 7)
            .frame(minHeight: 22)
            .background(ShaudiTheme.accent.opacity(0.16), in: Capsule())
            // A touch target taller than the 22 pt capsule; the row's own clipping bounds it.
            .contentShape(Rectangle().inset(by: -10))
        }
        .buttonStyle(.plain)
        // The bar has a fixed height; at accessibility sizes the chip stays at the default size rather than clipping.
        .dynamicTypeSize(...DynamicTypeSize.large)
        .accessibilityLabel("\(name) Radio")
        .accessibilityHint("Opens the station")
    }

    /// The listener's accent, lifted toward white only as far as 12 pt text needs to reach 4.5:1 on the dark bar.
    /// The mark and the capsule stay the exact accent; a muted accent measured 2.7:1 as text.
    static func legible(_ color: Color) -> Color {
        let base = UIColor(color)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard base.getRed(&r, green: &g, blue: &b, alpha: &a) else { return color }
        func luminance(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGFloat {
            func lin(_ v: CGFloat) -> CGFloat { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
        }
        let barLuminance: CGFloat = 0.02
        for step in 0...12 {
            let t = CGFloat(step) * 0.05
            let (lr, lg, lb) = (r + (1 - r) * t, g + (1 - g) * t, b + (1 - b) * t)
            if (luminance(lr, lg, lb) + 0.05) / (barLuminance + 0.05) >= 4.5 { return Color(red: lr, green: lg, blue: lb) }
        }
        return Color(red: r + (1 - r) * 0.6, green: g + (1 - g) * 0.6, blue: b + (1 - b) * 0.6)
    }
}

// MARK: - A short confirmation

struct RadioNoticeToast: View {
    @ObservedObject var store: RadioStationStore = .shared
    @State private var shown: String?

    var body: some View {
        ZStack {
            if let shown {
                Text(shown)
                    .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline).weight(.semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16).padding(.vertical, 11)
                    .shaudiGlassSurface(in: Capsule(), tint: ShaudiTheme.accent.opacity(0.25))
                    .padding(.horizontal, 24)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .accessibilityAddTraits(.updatesFrequently)
            }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: shown)
        .onChange(of: store.notice) { _, notice in
            guard let notice else { return }
            shown = notice
            store.notice = nil
            UIAccessibility.post(notification: .announcement, argument: notice)
            Task {
                try? await Task.sleep(for: .seconds(2.4))
                if shown == notice { shown = nil }
            }
        }
        .allowsHitTesting(false)
    }
}
