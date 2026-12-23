//
//  LastPlayed.swift
//  Shaudi
//

import SwiftUI

/// What played last, ready to go on: the picture opens it, the button plays it. The Library shows a playlist this way, Radio
/// a station.
struct LastPlayed<ID: Hashable, Cover: View, Details: View, PlayButton: View>: View {
    let name: String
    /// What the picture grows into when it is opened.
    let id: ID
    let covers: Namespace.ID
    let open: () -> Void
    @ViewBuilder let cover: Cover
    @ViewBuilder let details: Details
    @ViewBuilder let playButton: PlayButton
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .title) private var side = 164.0

    var body: some View {
        // Very large text needs the whole width.
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 14)) : AnyLayout(HStackLayout(spacing: 18))
        layout {
            Button(action: open) {
                cover
                    .frame(width: min(side, 180), height: min(side, 180))
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .matchedTransitionSource(id: id, in: covers)
            }
            .buttonStyle(RadioPressStyle())
            .accessibilityLabel(name)

            VStack(alignment: .leading, spacing: 4) {
                Text(name)
                    .font(ShaudiTheme.scriptFont(size: 32, relativeTo: .title, for: name))
                    .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                    .lineLimit(3)
                    .minimumScaleFactor(0.7)
                    .accessibilityHidden(true)
                details
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                playButton
                    .padding(.top, 8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The round button on a picture. While that playlist or station is the one playing, it pauses and resumes it.
struct RoundPlayButton: View {
    let name: String
    let isActive: Bool
    var size: CGFloat = 58
    let start: () -> Void
    @EnvironmentObject private var playbackManager: PlaybackManager

    var body: some View {
        let control = isActive ? playbackManager.state.primaryControl : (systemImage: "play.fill", label: "Play")
        Button {
            if isActive { playbackManager.togglePlayback() } else { start() }
        } label: {
            Image(systemName: control.systemImage)
                .font(.system(size: size * 0.4, weight: .semibold))
                .foregroundStyle(ShaudiTheme.onAccent)
                .frame(width: size, height: size)
                .background(ShaudiTheme.accent, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(RadioPressStyle())
        .accessibilityLabel("\(control.label) \(name)")
    }
}
