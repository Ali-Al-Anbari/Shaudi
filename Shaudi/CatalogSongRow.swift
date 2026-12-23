//
//  CatalogSongRow.swift
//  Shaudi
//

import SwiftData
import SwiftUI

/// A song on an artist's or album's page. If the listener has it, its menu is that of any saved song.
struct CatalogSongRow: View {
    let song: CatalogSong
    /// The listener's own copy.
    let own: Track?
    let router: SongRouter
    /// Its place on the album. Shown instead of a cover, which would be the same on every line.
    var number: Int?
    /// The second line; nil where it would only repeat the page's name.
    var line: String?
    let play: () -> Void

    @EnvironmentObject private var playbackManager: PlaybackManager
    @Environment(\.modelContext) private var modelContext
    @Environment(CatalogRoute.self) private var route: CatalogRoute?

    private var saved: Track? { own.flatMap { $0.isGone ? nil : $0 } }

    var body: some View {
        let saved = saved
        let isCurrent = playbackManager.currentTrack?.catalogSong?.id == song.id || saved.map(playbackManager.isCurrent) == true
        let isPlaying = isCurrent ? playbackManager.state == .playing : nil
        HStack(spacing: 4) {
            Button(action: play) {
                if let number {
                    AlbumSongLabel(song: song, number: number, line: line, note: isCurrent ? problem : nil, isPlaying: isPlaying)
                } else {
                    SongRowLabel(
                        title: song.title, artist: line, note: isCurrent ? problem : nil,
                        request: song.coverURL == nil ? saved.map(ArtworkLookupRequest.init(track:)) ?? ArtworkLookupRequest(song) : ArtworkLookupRequest(song),
                        customCoverID: saved?.customCoverID, isPlaying: isPlaying
                    )
                }
            }
            .buttonStyle(.plain)

            Menu {
                if let saved {
                    SongMenuItems(track: saved, router: router)
                } else {
                    items
                }
                if route?.here != nil, let album = song.album {
                    Divider()
                    Button("Go to Album", systemImage: "square.stack") { route?.album = album }
                }
            } label: {
                SongMenuDots(song: song.title)
            }
            .padding(.trailing, -12)
        }
    }

    private var problem: String? {
        if case .failed(let reason) = playbackManager.state { reason } else { nil }
    }

    @ViewBuilder
    private var items: some View {
        Button("Save to Library", systemImage: "plus") {
            perform {
                try await CatalogActions.save(song, in: modelContext)
                RadioStationStore.shared.notice = "Added “\(song.title)” to Library"
            }
        }
        Button("Add to Playlist", systemImage: "text.badge.plus") {
            perform { router.sheet = .addToPlaylist(try await CatalogActions.found(song)) }
        }
        QueueMenuItems { Track(song) }

        Divider()

        RadioSongMenuItems(
            resolve: { (try? await CatalogActions.found(song)).flatMap(RadioSongRef.init(track:)) },
            identity: { song.identity }, artists: { ArtistCredit.all(of: song) }
        )
    }

    /// Finding a song's video takes a moment and can fail; either way the listener hears of it.
    private func perform(_ action: @escaping () async throws -> Void) {
        Task {
            do { try await action() } catch { RadioStationStore.shared.notice = error.localizedDescription }
        }
    }
}

/// A line of an album: its number, its name, its length.
private struct AlbumSongLabel: View {
    let song: CatalogSong
    let number: Int
    let line: String?
    let note: String?
    let isPlaying: Bool?
    @ScaledMetric(relativeTo: .headline) private var numberWidth = 26.0

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let isPlaying {
                    RadioOnAirBars(isPlaying: isPlaying, tint: ShaudiTheme.accentText)
                } else {
                    Text(number, format: .number)
                        .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .headline))
                        .monospacedDigit()
                        .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                }
            }
            .frame(width: min(numberWidth, 44), alignment: .leading)

            VStack(alignment: .leading, spacing: 2) {
                Text(song.title)
                    .font(ShaudiTheme.bodyFont(size: 17, relativeTo: .headline).weight(isPlaying == nil ? .regular : .semibold))
                    .foregroundStyle(isPlaying == nil ? ShaudiTheme.dashboardPrimaryText : ShaudiTheme.accentText)
                    .lineLimit(3)
                ForEach([line, note].compactMap(\.self), id: \.self) { text in
                    Text(text)
                        .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                        .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            if let length = song.length {
                Text(YouTubeDuration.formatted(length))
                    .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                    .monospacedDigit()
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            }
        }
        .padding(.vertical, 5)
        .frame(minHeight: 50)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityValue(isPlaying.map { $0 ? "Playing" : "Paused" } ?? "")
    }
}

extension ArtworkLookupRequest {
    nonisolated init(_ song: CatalogSong) {
        self.init(artist: song.leadArtist, title: song.title, persistedOfficialURL: song.coverURL)
    }

    /// An album without a cover shows the placeholder.
    nonisolated init(_ album: CatalogAlbum) {
        self.init(artist: nil, title: nil, fallbackThumbnailURL: album.coverURL, persistedOfficialURL: album.coverURL)
    }

    /// A picture that stands for itself, not for a song.
    nonisolated init(picture url: URL) {
        self.init(artist: nil, title: nil, fallbackThumbnailURL: url, persistedOfficialURL: url)
    }
}

extension CatalogSong {
    /// The album it is shown with, as far as the song itself knows it.
    var album: CatalogAlbum? {
        guard let albumID, let albumTitle else { return nil }
        return CatalogAlbum(id: albumID, title: albumTitle, artists: Array(artists.prefix(1)), kind: isLive == true ? .live : .albums, type: nil, date: date, coverURL: coverURL)
    }
}
