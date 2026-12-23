//
//  AlbumView.swift
//  Shaudi
//

import SwiftData
import SwiftUI

/// An album with its songs in order, in whichever edition the listener prefers.
struct AlbumView: View {
    let album: CatalogAlbum

    @EnvironmentObject private var playbackManager: PlaybackManager
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Track.dateAdded, order: .reverse) private var library: [Track]
    @Query(sort: \Playlist.dateCreated, order: .reverse) private var playlists: [Playlist]
    @State private var router = SongRouter()
    @State private var editions: [CatalogAlbum] = []
    @State private var chosen: String?
    @State private var discs: [[CatalogSong]] = []
    @State private var isLoading = true
    @State private var problem: String?
    @State private var attempt = 0
    @State private var own: [Track] = []
    @State private var copies: [String: Track] = [:]
    @State private var light: Color?
    @State private var openPlaylist: Playlist?

    private var saver: AlbumSaver { .shared }
    private var shown: CatalogAlbum { editions.first { $0.id == chosen } ?? album }
    private var songs: [CatalogSong] { discs.flatMap(\.self) }
    private var artists: [ArtistCredit] { album.artists.map { ArtistCredit($0, song: nil) } }
    private var savedPlaylist: Playlist? { CatalogActions.saved(album, among: playlists) }

    var body: some View {
        CoverPage(name: album.title, light: light) {
            // The page asks for a picture that is not quite square; a cover is, so its edges are cut.
            Color.clear
                .overlay {
                    SongArtworkView(request: ArtworkLookupRequest(shown), tier: .large, priority: .high) {
                        CoverPlaceholder(font: .system(size: 60, weight: .light))
                    }
                }
                .clipped()
        } details: {
            VStack(alignment: .leading, spacing: 3) {
                ArtistLine(text: album.artists.line, artists: artists)
                    .font(ShaudiTheme.bodyFont(size: 19, relativeTo: .headline))
                Text(facts).font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
            }
            .foregroundStyle(ShaudiTheme.dashboardPrimaryText.opacity(0.8))
        } controls: {
            HStack(spacing: 12) {
                CatalogPlayButtons(id: album.id, isEnabled: !songs.isEmpty, play: { play(from: 0) }) {
                    CatalogActions.shuffle(songs, own: own, origin: album.id, playback: playbackManager)
                }
                saveButton
            }
        } barButton: {
            if !songs.isEmpty {
                RoundPlayButton(name: album.title, isActive: playbackManager.isPlayingCatalog(album.id), size: 36) { play(from: 0) }
            }
        } rows: {
            if editions.count > 1 { editionMenu.pageRow() }
            trackList
        }
        .tint(ShaudiTheme.accentText)
        .songRoutes(router, origin: .library) { own }
        .navigationDestination(item: $openPlaylist) { PlaylistDetailView(playlist: $0) }
        .task(id: Reading(edition: chosen, attempt: attempt)) { await load() }
        .task(id: shown.coverURL) { await findLight() }
        .onChange(of: library.count, initial: true) { matchOwnSongs() }
        .onChange(of: discs) { matchOwnSongs() }
    }

    /// "2020, 14 songs, 56 minutes"
    private var facts: String {
        let year = shown.year ?? album.year
        return [year, songs.isEmpty ? nil : PlaylistLength.text(durations: songs.map(\.length))].compactMap(\.self).joined(separator: ", ")
    }

    // MARK: Songs

    @ViewBuilder
    private var trackList: some View {
        if !discs.isEmpty {
            let starts = discs.reduce(into: [0]) { $0.append(($0.last ?? 0) + $1.count) }
            ForEach(Array(discs.enumerated()), id: \.offset) { disc, songs in
                if discs.count > 1 {
                    Text("Disc \(disc + 1)")
                        .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .headline).weight(.semibold))
                        .foregroundStyle(ShaudiTheme.accentText)
                        .accessibilityAddTraits(.isHeader)
                        .pageRow(top: disc == 0 ? 8 : 24, bottom: 4)
                }
                // One recording can stand on an album twice.
                ForEach(Array(songs.enumerated()), id: \.offset) { index, song in
                    CatalogSongRow(
                        song: song, own: copies[song.id], router: router, number: index + 1,
                        line: song.artistLine == album.artists.line ? nil : song.artistLine
                    ) { play(from: starts[disc] + index) }
                        .pageRow()
                }
            }
            .animation(nil, value: discs)
            if let date = shown.date {
                let isOut = date <= Date.now.formatted(.iso8601.year().month().day())
                Text("\(isOut ? "Released" : "Coming") \(date.catalogDate)")
                    .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                    .pageRow(top: 22, bottom: 8)
            }
        } else if isLoading {
            ProgressView().frame(maxWidth: .infinity, minHeight: 160).pageRow().accessibilityLabel("Loading songs")
        } else if let problem {
            QuietNote(systemImage: "wifi.exclamationmark", title: "The songs didn’t arrive", message: problem, actionTitle: "Try Again") { attempt += 1 }
                .pageRow()
        } else {
            QuietNote(systemImage: "music.note.list", title: "Its songs aren’t listed yet").pageRow()
        }
    }

    // MARK: Editions

    private var editionMenu: some View {
        Menu {
            Picker("Edition", selection: $chosen) {
                ForEach(editions) { one in Text([name(of: one), one.year].compactMap(\.self).joined(separator: ", ")).tag(Optional(one.id)) }
            }
        } label: {
            HStack(spacing: 6) {
                Text(name(of: shown)).multilineTextAlignment(.leading)
                Image(systemName: "chevron.up.chevron.down").font(.footnote.weight(.semibold))
            }
        }
        .buttonStyle(HeadingButtonStyle())
        .accessibilityHint("Chooses another edition")
    }

    private func name(of one: CatalogAlbum) -> String { one.edition ?? "Original edition" }

    // MARK: Saving

    /// A plus; while it saves, a ring that can be stopped; afterwards the way to the playlist.
    private var saveButton: some View {
        let progress = saver.progress[album.id]
        let saved = savedPlaylist
        return Button {
            if progress != nil {
                saver.cancel(album)
            } else if let saved {
                openPlaylist = saved
            } else {
                saver.save(album, songs: songs, own: own, in: modelContext)
            }
        } label: {
            RoundButtonLabel(systemImage: progress != nil ? "stop.fill" : saved != nil ? "checkmark" : "plus")
                .overlay {
                    if let progress {
                        Circle()
                            .trim(from: 0, to: max(0.03, progress))
                            .stroke(ShaudiTheme.accentText, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .padding(1.5)
                            .animation(.easeOut(duration: 0.3), value: progress)
                    }
                }
        }
        .buttonStyle(RadioPressStyle())
        .disabled(songs.isEmpty && saved == nil)
        .accessibilityLabel(progress != nil ? "Stop saving" : saved != nil ? "Open the saved playlist" : "Save as Playlist")
        .accessibilityValue(progress.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "")
        .sensoryFeedback(.success, trigger: saved != nil) { !$0 && $1 }
    }

    // MARK: Actions

    private func play(from index: Int) {
        CatalogActions.play(songs, from: index, own: own, origin: album.id, playback: playbackManager)
    }

    private struct Reading: Equatable { let edition: String?, attempt: Int }

    private func load() async {
        if editions.isEmpty {
            editions = await ArtistCatalog.shared.editions(of: album)
            // Opened from a song, the page starts with the edition that song is on.
            chosen = album.id
        }
        discs = []
        isLoading = true
        problem = nil
        do {
            let found = try await ArtistCatalog.shared.songs(on: shown)
            guard !Task.isCancelled else { return }
            discs = found
        } catch {
            guard !Task.isCancelled else { return }
            problem = error.localizedDescription
        }
        isLoading = false
    }

    private func matchOwnSongs() {
        own = album.artists.first.map { CatalogActions.ownSongs(of: $0.name, in: library) } ?? []
        copies = CatalogActions.ownCopies(of: songs, among: own)
    }

    private func findLight() async {
        let request = ArtworkLookupRequest(shown)
        guard await OfficialArtworkService.shared.resolveImage(for: request, tier: .large, priority: .high) != nil else { return }
        light = await RadioPalette.shared.color(for: request)
    }
}
