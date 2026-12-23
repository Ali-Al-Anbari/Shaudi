//
//  SongRow.swift
//  Shaudi
//

import SwiftData
import SwiftUI

/// A saved song, the same in every list: tap to play, dots for everything else.
///
/// Only the row watches the player. The lists around it sort and filter the whole library, which should not happen again
/// each time playback changes state.
struct SongRow: View {
    let track: Track
    let router: SongRouter
    let origin: PlaybackOrigin
    /// The songs that play after this one, in the order they are shown.
    let queue: () -> [Track]
    /// A small extra line, such as how often it was played.
    var note: String?
    /// Set while songs are being chosen; a tap then chooses instead of playing.
    var selection: Binding<Set<PersistentIdentifier>>?
    var removeFromPlaylist: (() -> Void)?

    @EnvironmentObject private var playbackManager: PlaybackManager

    private var isCurrent: Bool {
        playbackManager.isCurrentTrack(track) || playbackManager.isCurrentPlayable(track.youtubeVideoID)
    }

    private var isSelected: Bool { selection?.wrappedValue.contains(track.persistentModelID) == true }

    var body: some View {
        HStack(spacing: 4) {
            Button(action: tap) {
                SongRowLabel(track: track, note: note, isPlaying: isCurrent ? playbackManager.state == .playing : nil)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            if selection != nil {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? ShaudiTheme.accentText : ShaudiTheme.dashboardSecondaryText)
                    .frame(width: 44, height: 44)
                    .accessibilityHidden(true)
            } else {
                Menu {
                    SongMenuItems(track: track, router: router, removeFromPlaylist: removeFromPlaylist)
                } label: {
                    SongMenuDots()
                }
                .accessibilityLabel("Song actions")
                // The dots line up with the page's edge; their touch area reaches past it.
                .padding(.trailing, -12)
            }
        }
    }

    private func tap() {
        guard let selection else {
            playbackManager.play(track, in: queue(), origin: origin)
            return
        }
        if isSelected {
            selection.wrappedValue.remove(track.persistentModelID)
        } else {
            selection.wrappedValue.insert(track.persistentModelID)
        }
    }
}

/// How any song looks in a list: its cover, its name, who sings it. Bars move on the cover of the one that is playing.
struct SongRowLabel: View {
    let title: String
    let artist: String?
    var note: String?
    let request: ArtworkLookupRequest
    var customCoverID: UUID?
    var track: Track?
    /// nil unless this is the current song; then whether it is sounding right now.
    var isPlaying: Bool?

    // The fonts and colours below come from here; without it a row that is otherwise unchanged would keep the old ones.
    @ObservedObject private var appearance = AppearanceSettings.shared
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .headline) private var cover = 50.0

    var body: some View {
        HStack(spacing: 14) {
            SongArtworkView(
                request: request, customCoverID: customCoverID, persistedTrack: track, tier: .thumbnail, priority: .normal
            ) {
                Image(systemName: "music.note")
                    .foregroundStyle(ShaudiTheme.lavenderText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(ShaudiTheme.dashboardPlaceholder)
            }
            .frame(width: min(cover, 76), height: min(cover, 76))
            .overlay {
                if let isPlaying {
                    Color.black.opacity(0.5)
                    RadioOnAirBars(isPlaying: isPlaying, tint: .white)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(ShaudiTheme.bodyFont(size: 17, relativeTo: .headline).weight(isPlaying == nil ? .regular : .semibold))
                    .foregroundStyle(isPlaying == nil ? ShaudiTheme.dashboardPrimaryText : ShaudiTheme.accentText)
                    .lineLimit(2)
                if let artist, !artist.isEmpty {
                    Text(artist)
                        .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                        .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                }
                if let note {
                    Text(note)
                        .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote))
                        .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityValue(isPlaying.map { $0 ? "Playing" : "Paused" } ?? "")
    }
}

extension SongRowLabel {
    init(track: Track, note: String? = nil, isPlaying: Bool? = nil) {
        self.init(
            title: track.displayTitle, artist: track.displayArtist, note: note, request: ArtworkLookupRequest(track: track),
            customCoverID: track.customCoverID, track: track, isPlaying: isPlaying
        )
    }
}

/// The three dots that open a song's menu: quiet, and always a full touch target.
struct SongMenuDots: View {
    var body: some View {
        Image(systemName: "ellipsis")
            .font(.body.weight(.semibold))
            .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }
}
