//
//  CatalogParts.swift
//  Shaudi
//

import SwiftUI

/// An artist in a circle: the photograph, or the first letter of the name.
struct ArtistPortrait: View {
    let name: String
    let photo: ArtistPhoto?
    var letterSize: CGFloat = 22

    var body: some View {
        Color.clear
            // Faces are in the upper part of a portrait.
            .overlay(alignment: .top) {
                if let photo {
                    SongArtworkView(request: ArtworkLookupRequest(picture: photo.smallURL)) { letter }
                } else {
                    letter
                }
            }
            .background(ShaudiTheme.dashboardPlaceholder)
            .clipShape(Circle())
            .accessibilityHidden(true)
    }

    private var letter: some View {
        Text(name.prefix(1))
            .font(ShaudiTheme.scriptFont(size: letterSize, relativeTo: .title, for: name))
            .foregroundStyle(ShaudiTheme.accentText)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// An album's cover, name and year.
struct AlbumTile: View {
    let album: CatalogAlbum

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    SongArtworkView(request: ArtworkLookupRequest(picture: album.coverURL)) { CoverPlaceholder(font: .title) }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.bottom, 6)
            Text(album.title)
                .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .subheadline))
                .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            if let year = album.year {
                Text(year)
                    .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

/// Pictures in a row that runs past both edges of the page.
struct PictureShelf<Item: Identifiable, Tile: View>: View {
    let items: [Item]
    let width: CGFloat
    var spacing: CGFloat = 14
    @ViewBuilder let tile: (Item) -> Tile
    @ScaledMetric(relativeTo: .subheadline) private var scale = 1.0

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(alignment: .top, spacing: spacing) {
                ForEach(items) { tile($0).frame(width: width * min(scale, 1.5)) }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.viewAligned)
        .contentMargins(.horizontal, ShaudiTheme.margin, for: .scrollContent)
        .scrollIndicators(.hidden)
        .padding(.horizontal, -ShaudiTheme.margin)
    }
}

/// A round button beside the main one.
struct RoundButtonLabel: View {
    let systemImage: String
    var isOn = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 19, weight: .semibold))
            .foregroundStyle(isOn ? ShaudiTheme.dashboardBackground : ShaudiTheme.dashboardPrimaryText)
            .frame(width: 52, height: 52)
            .background(isOn ? ShaudiTheme.accentText : .white.opacity(0.1), in: Circle())
            .contentShape(Circle())
            .opacity(isEnabled ? 1 : 0.4)
    }
}

/// Play and shuffle for a page of songs. While they are what plays, the first pauses and the second switches the order.
struct CatalogPlayButtons: View {
    let id: UUID
    var isEnabled = true
    let play: () -> Void
    let shuffle: () -> Void
    @EnvironmentObject private var playbackManager: PlaybackManager

    var body: some View {
        let isActive = playbackManager.isPlayingCatalog(id)
        let control = isActive ? playbackManager.state.primaryControl : (systemImage: "play.fill", label: "Play")
        let isShuffled = isActive && playbackManager.isShuffleEnabled
        Button {
            if isActive { playbackManager.togglePlayback() } else { play() }
        } label: {
            Label(control.label, systemImage: control.systemImage)
        }
        .buttonStyle(MainButtonStyle())
        .disabled(!isEnabled)

        Button {
            if isActive { playbackManager.toggleShuffle() } else { shuffle() }
        } label: {
            RoundButtonLabel(systemImage: "shuffle", isOn: isShuffled)
        }
        .buttonStyle(RadioPressStyle())
        .disabled(!isEnabled)
        .accessibilityLabel("Shuffle")
        .accessibilityValue(isActive ? (isShuffled ? "On" : "Off") : "")
        .sensoryFeedback(.selection, trigger: isShuffled)
    }
}

extension PlaybackManager {
    /// Whether what plays was started on this artist's or album's page.
    func isPlayingCatalog(_ id: UUID) -> Bool { currentPlayableTrack != nil && isPlaying(from: .catalog(id)) }
}

extension String {
    /// A catalog's date in words, as exactly as it is known: "20 March 2020", "March 1973", "1973".
    var catalogDate: String {
        let parts = split(separator: "-").compactMap { Int($0) }
        guard let year = parts.first else { return self }
        guard parts.count > 1, let date = Calendar(identifier: .gregorian).date(from: DateComponents(year: year, month: parts[1], day: parts.count > 2 ? parts[2] : 1))
        else { return String(year) }
        return parts.count > 2 ? date.formatted(date: .long, time: .omitted) : date.formatted(.dateTime.month(.wide).year())
    }
}
