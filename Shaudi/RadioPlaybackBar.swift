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
                RadioSignalMark(size: 14, tint: ShaudiTheme.accentText)
                Text(name)
                    .font(ShaudiTheme.bodyFont(size: 12, relativeTo: .caption).weight(.semibold))
                    .foregroundStyle(ShaudiTheme.accentText)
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
