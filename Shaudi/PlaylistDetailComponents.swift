//
//  PlaylistDetailComponents.swift
//  Shaudi
//

import SwiftData
import SwiftUI

/// Play, shuffle and repeat. Only this row watches the player.
struct PlaylistControls: View {
    let playlist: Playlist
    let hasPlayableTrack: Bool
    @EnvironmentObject private var playbackManager: PlaybackManager

    var body: some View {
        let isActive = playbackManager.hasActivePlaylistQueue(for: playlist.persistentModelID)
        let control = isActive ? playbackManager.state.primaryControl : (systemImage: "play.fill", label: "Play")
        HStack(spacing: 12) {
            Button {
                playbackManager.playOrPause(playlist)
            } label: {
                Label(control.label, systemImage: control.systemImage)
            }
            .buttonStyle(MainButtonStyle())
            .disabled(!hasPlayableTrack)

            modeButton("Shuffle", systemImage: "shuffle", isOn: playbackManager.isShuffleEnabled) {
                playbackManager.toggleShuffle()
            }
            .accessibilityValue(playbackManager.isShuffleEnabled ? "On" : "Off")

            modeButton(
                "Repeat",
                systemImage: playbackManager.repeatMode == .one ? "repeat.1" : "repeat",
                isOn: playbackManager.repeatMode != .off
            ) {
                playbackManager.toggleRepeatMode()
            }
            .accessibilityValue(repeatDescription)
        }
    }

    private func modeButton(_ title: String, systemImage: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(isOn ? ShaudiTheme.dashboardBackground : ShaudiTheme.dashboardPrimaryText)
                .frame(width: 52, height: 52)
                .background(isOn ? ShaudiTheme.accentText : .white.opacity(0.1), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(RadioPressStyle())
        .accessibilityLabel(title)
        .sensoryFeedback(.selection, trigger: isOn)
    }

    private var repeatDescription: String {
        switch playbackManager.repeatMode {
        case .off: "Off"
        case .playlist: "Playlist"
        case .one: "One song"
        }
    }
}

/// Songs that would suit the playlist, listed like its own, each with a plus.
struct PlaylistSuggestions: View {
    let result: PlaylistRecommendationResult
    let isLoading: Bool
    let isFindingMore: Bool
    let errorMessage: String?
    let viewport: PreResolutionViewport
    let onRefresh: () -> Void
    let onRetry: () -> Void
    let onFindMore: () -> Void
    let onPlay: (ResolvedRecommendation) -> Void
    let onAdd: (ResolvedRecommendation) -> Void
    let onAddToPlaylist: (ResolvedRecommendation) -> Void
    let onReject: (ResolvedRecommendation) -> Void

    var body: some View {
        let suggestions = result.visibleRecommendations
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                SectionTitle("Songs that would fit")
                Spacer()
                Button(action: onRefresh) {
                    PageAction(title: "Refresh recommendations", systemImage: "arrow.clockwise")
                        .opacity(isLoading ? 0.4 : 1)
                }
                .buttonStyle(.plain)
                .disabled(isLoading || isFindingMore)
                .padding(.trailing, -10)
            }
            .padding(.top, 30)
            .padding(.bottom, 6)

            if isLoading && suggestions.isEmpty {
                HStack(spacing: 10) {
                    ProgressView().tint(ShaudiTheme.accentText)
                    note("Finding recommendations…")
                }
                .padding(.vertical, 16)
            } else if suggestions.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    note(errorMessage == nil
                        ? "Nothing new turned up this time. A few more songs in the playlist give it more to go on."
                        : "Couldn’t load recommendations.")
                    Button(errorMessage == nil ? "Look Again" : "Try Again", action: errorMessage == nil ? onRefresh : onRetry)
                        .buttonStyle(QuietButtonStyle())
                }
                .padding(.vertical, 10)
            } else {
                ForEach(Array(suggestions.enumerated()), id: \.element.youtubeResult.youtubeVideoID) { index, item in
                    SuggestionRow(
                        item: item,
                        onPlay: { onPlay(item) },
                        onAdd: { onAdd(item) },
                        onAddToPlaylist: { onAddToPlaylist(item) },
                        onReject: { onReject(item) }
                    )
                    .preResolvesWhileVisible(item.youtubeResult.youtubeVideoID, order: index, in: viewport)
                }

                if let errorMessage { note(errorMessage).padding(.vertical, 6) }

                if result.canFindMore {
                    Button(action: onFindMore) {
                        HStack(spacing: 8) {
                            if isFindingMore { ProgressView().tint(ShaudiTheme.accentText) }
                            Text(isFindingMore ? "Finding more…" : "Find More")
                        }
                    }
                    .buttonStyle(QuietButtonStyle(fillsWidth: true))
                    .disabled(isFindingMore)
                    .padding(.top, 10)
                }
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .body))
            .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
    }
}

private struct SuggestionRow: View {
    let item: ResolvedRecommendation
    let onPlay: () -> Void
    let onAdd: () -> Void
    let onAddToPlaylist: () -> Void
    let onReject: () -> Void
    @EnvironmentObject private var playbackManager: PlaybackManager

    var body: some View {
        let isCurrent = playbackManager.isCurrentPlayable(item.youtubeResult.youtubeVideoID)
        HStack(spacing: 0) {
            Button(action: onPlay) {
                SongRowLabel(
                    title: item.title, artist: item.artist, request: ArtworkLookupRequest(recommendation: item),
                    isPlaying: isCurrent ? playbackManager.state == .playing : nil
                )
            }
            .buttonStyle(.plain)

            Button(action: onAdd) {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(ShaudiTheme.accentText)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Add \(item.title) to this playlist")

            Menu {
                QueueMenuItems { TrackPersistence.transientTrack(for: item) }
                Button("Add to Playlist", systemImage: "text.badge.plus", action: onAddToPlaylist)
                Divider()
                RadioSongMenuItems {
                    RadioSongRef(
                        identity: item.songIdentity, videoID: item.youtubeResult.youtubeVideoID,
                        artworkURL: item.youtubeResult.thumbnailURL
                    )
                }
                Divider()
                Button("Not for This Playlist", systemImage: "hand.thumbsdown", role: .destructive, action: onReject)
            } label: {
                SongMenuDots()
            }
            .accessibilityLabel("Song actions")
            .padding(.trailing, -12)
        }
    }
}
