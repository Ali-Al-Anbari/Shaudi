//
//  PlaylistShelf.swift
//  Shaudi
//

import SwiftData
import SwiftUI

// The Playlists tab is a stack of tapes labelled by hand. The one played last lies open on top; the others show their
// spines, each lit by its own cover.

struct PlaylistShelfRow: View {
    let playlist: Playlist
    let isOpen: Bool
    let covers: Namespace.ID
    let open: () -> Void

    @ObservedObject private var appearance = AppearanceSettings.shared
    @State private var light: Color?

    var body: some View {
        let light = ShaudiTheme.roomLight(light ?? appearance.primaryColor)
        Group {
            if isOpen {
                OpenPlaylistSleeve(playlist: playlist, light: light, covers: covers, open: open)
                    .padding(.bottom, 8)
            } else {
                Button(action: open) { PlaylistSpine(playlist: playlist, light: light, covers: covers) }
                    .buttonStyle(RadioPressStyle())
            }
        }
        .task(id: PlaylistLightKey(playlist)) { self.light = await RadioPalette.shared.color(for: playlist) }
    }
}

/// Changes when a playlist's cover does, so its light is looked up again.
struct PlaylistLightKey: Equatable {
    let artworkID: UUID?
    let songs: Int

    init(_ playlist: Playlist) {
        artworkID = playlist.artworkID
        songs = playlist.tracks.count
    }
}

/// "14 songs, 56 minutes". The length is left out while a song's own length is still unknown, rather than shown too short.
struct PlaylistLength: View {
    let playlist: Playlist

    var body: some View {
        Text(Self.text(durations: playlist.tracks.map(\.duration)))
            .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
            .lineLimit(2)
    }

    static func text(durations: [TimeInterval?]) -> String {
        guard !durations.isEmpty else { return "No songs yet" }
        let songs = durations.count == 1 ? "1 song" : "\(durations.count) songs"
        let known = durations.compactMap { $0 }.filter { $0 > 0 }
        guard known.count == durations.count else { return songs }
        let minutes = max(1, Int((known.reduce(0, +) / 60).rounded()))
        guard minutes >= 60 else { return songs + (minutes == 1 ? ", 1 minute" : ", \(minutes) minutes") }
        let hours = minutes / 60, rest = minutes % 60
        return songs + ", \(hours) h" + (rest == 0 ? "" : " \(rest) min")
    }
}

/// The open tape: its picture, its name written across it, and a button that plays it.
private struct OpenPlaylistSleeve: View {
    let playlist: Playlist
    let light: Color
    let covers: Namespace.ID
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 2) {
                Spacer(minLength: 120)
                Text(playlist.name)
                    .font(ShaudiTheme.scriptFont(size: playlist.name.count > 20 ? 36 : 46, relativeTo: .largeTitle, for: playlist.name))
                    .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                    .lineLimit(3)
                    .minimumScaleFactor(0.6)
                    .multilineTextAlignment(.leading)
                PlaylistLength(playlist: playlist)
                    .foregroundStyle(ShaudiTheme.dashboardPrimaryText.opacity(0.85))
            }
            .padding(.leading, 18)
            .padding(.trailing, 86)
            .padding(.bottom, 18)
            .frame(maxWidth: .infinity, minHeight: 300, alignment: .bottomLeading)
            .background {
                PlaylistArtworkView(playlist: playlist)
                    .overlay {
                        LinearGradient(
                            stops: [
                                .init(color: light.opacity(0), location: 0.3), .init(color: light.opacity(0.72), location: 0.68),
                                .init(color: light, location: 1)
                            ],
                            startPoint: .top, endPoint: .bottom
                        )
                    }
                    .accessibilityHidden(true)
            }
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            .matchedTransitionSource(id: playlist.persistentModelID, in: covers)
            .contentShape(Rectangle())
        }
        .buttonStyle(RadioPressStyle())
        .overlay(alignment: .bottomTrailing) {
            if !playlist.tracks.isEmpty {
                PlaylistPlayButton(playlist: playlist)
                    .padding(16)
            }
        }
    }
}

/// A closed tape: the cover at the end, the name on the spine.
private struct PlaylistSpine: View {
    let playlist: Playlist
    let light: Color
    let covers: Namespace.ID
    private let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)

    var body: some View {
        HStack(spacing: 16) {
            PlaylistArtworkView(playlist: playlist)
                .frame(width: 86)
                .frame(minHeight: 86, maxHeight: .infinity)
                .clipShape(shape)
                .matchedTransitionSource(id: playlist.persistentModelID, in: covers)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 0) {
                Text(playlist.name)
                    .font(ShaudiTheme.scriptFont(size: 27, relativeTo: .title2, for: playlist.name))
                    .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                PlaylistLength(playlist: playlist)
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            }
            .padding(.vertical, 10)
            Spacer(minLength: 8)
        }
        .fixedSize(horizontal: false, vertical: true)
        .background {
            shape.fill(LinearGradient(colors: [light, light.opacity(0)], startPoint: .leading, endPoint: .trailing))
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// The round button on a playlist's cover. While that playlist is the one playing, it pauses and resumes it.
struct PlaylistPlayButton: View {
    let playlist: Playlist
    var size: CGFloat = 58
    @EnvironmentObject private var playbackManager: PlaybackManager

    var body: some View {
        let isActive = playbackManager.hasActivePlaylistQueue(for: playlist.persistentModelID)
        let control = isActive ? playbackManager.state.primaryControl : (systemImage: "play.fill", label: "Play")
        Button {
            playbackManager.playOrPause(playlist)
        } label: {
            Image(systemName: control.systemImage)
                .font(.system(size: size * 0.4, weight: .semibold))
                .foregroundStyle(ShaudiTheme.onAccent)
                .frame(width: size, height: size)
                .background(ShaudiTheme.accent, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(RadioPressStyle())
        .accessibilityLabel("\(control.label) \(playlist.name)")
    }
}

extension PlaybackManager {
    /// Starts a playlist from its first song (or shuffled); if it is already the one playing, pauses or resumes it.
    func playOrPause(_ playlist: Playlist) {
        if hasActivePlaylistQueue(for: playlist.persistentModelID) {
            togglePlayback()
        } else {
            restartPlaylist(playlist.tracksInPlaybackOrder, playlistID: playlist.persistentModelID)
        }
    }
}

/// Deletes a playlist with its cover and its "not for this playlist" notes. Its songs stay in the Library.
func deletePlaylist(_ playlist: Playlist, in modelContext: ModelContext) {
    if let artworkID = playlist.artworkID {
        ArtworkStorage.deletePlaylistImage(for: artworkID)
    }
    PlaylistRejectionStore.shared.clearRejections(for: PlaylistRejectionStore.playlistKey(playlist))
    modelContext.delete(playlist)
}
