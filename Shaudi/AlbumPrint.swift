//
//  AlbumPrint.swift
//  Shaudi
//

import SwiftUI

/// A cover as a photograph in an album: a white edge, stuck in a little crooked, its corners tucked into paper mounts.
/// Without a picture only the mounts are there, waiting for one.
struct AlbumPrint: View {
    var request: ArtworkLookupRequest?
    var track: Track?
    let side: CGFloat
    var tilt = 0.0
    var hasMounts = true
    /// nil unless this is the current song; then whether it is sounding right now.
    var isPlaying: Bool?
    @ObservedObject private var appearance = AppearanceSettings.shared

    var body: some View {
        let edge = max(3, side * 0.035)
        ZStack {
            if let request {
                SongArtworkView(
                    request: request, customCoverID: track?.customCoverID, persistedTrack: track,
                    tier: side > 120 ? .large : .thumbnail, priority: .normal
                ) {
                    Image(systemName: "music.note")
                        .font(.system(size: side * 0.26, weight: .light))
                        .foregroundStyle(ShaudiTheme.lavenderText)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(ShaudiTheme.dashboardCard)
                }
                .overlay {
                    if let isPlaying {
                        Color.black.opacity(0.45)
                        RadioOnAirBars(isPlaying: isPlaying, tint: .white).scaleEffect(max(1, side / 110))
                    }
                }
                .frame(width: side - edge * 2, height: side - edge * 2)
                .clipped()
                .padding(edge)
                .background(Color(red: 0.95, green: 0.94, blue: 0.92))
                // As one sheet, or the picture would throw its shadow on its own white edge.
                .compositingGroup()
                .shadow(color: .black.opacity(0.55), radius: side * 0.05, y: side * 0.025)
            } else {
                Rectangle().fill(.white.opacity(0.035)).frame(width: side, height: side)
            }
            if hasMounts {
                Mounts()
                    .fill(ShaudiTheme.lavender.mix(with: ShaudiTheme.dashboardPlaceholder, by: request == nil ? 0.65 : 0.4))
                    .frame(width: side + 6, height: side + 6)
            }
        }
        .rotationEffect(.degrees(tilt))
    }
}

/// Four paper corners.
private struct Mounts: Shape {
    func path(in rect: CGRect) -> Path {
        let leg = max(10, rect.width * 0.13)
        var path = Path()
        for (x, y) in [(rect.minX, rect.minY), (rect.maxX, rect.minY), (rect.minX, rect.maxY), (rect.maxX, rect.maxY)] {
            path.move(to: CGPoint(x: x, y: y))
            path.addLine(to: CGPoint(x: x == rect.minX ? x + leg : x - leg, y: y))
            path.addLine(to: CGPoint(x: x, y: y == rect.minY ? y + leg : y - leg))
            path.closeSubpath()
        }
        return path
    }
}
