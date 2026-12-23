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
    @State private var editions: [CatalogEdition] = []
    @State private var hasAllEditions = true
    @State private var isLoadingEditions = false
    @State private var chosen: UUID?
    @State private var isLoading = true
    @State private var problem: String?
    @State private var attempt = 0
    @State private var own: [Track] = []
    @State private var copies: [UUID: Track] = [:]
    @State private var light: Color?
    @State private var openPlaylist: Playlist?

    private var saver: AlbumSaver { .shared }
    private var edition: CatalogEdition? { editions.first { $0.id == chosen } ?? editions.first }
    private var songs: [CatalogSong] { edition?.songs ?? [] }
    private var artists: [ArtistCredit] { album.artists.map { ArtistCredit($0.ref) } }
    private var savedPlaylist: Playlist? { CatalogActions.savedAlbum(album.title, by: album.artists.first?.ref, among: playlists) }

    var body: some View {
        CoverPage(name: album.title, light: light) {
            // The page asks for a picture that is not quite square; a cover is, so its edges are cut.
            Color.clear
                .overlay {
                    SongArtworkView(request: ArtworkLookupRequest(picture: album.coverURL), tier: .large, priority: .high) {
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
            if editions.count > 1 || !hasAllEditions { editionMenu.pageRow() }
            trackList
        }
        .tint(ShaudiTheme.accentText)
        .songRoutes(router, origin: .library) { own }
        .navigationDestination(item: $openPlaylist) { PlaylistDetailView(playlist: $0) }
        .task(id: attempt) { await load() }
        .task { await findLight() }
        .onChange(of: library.count, initial: true) { matchOwnSongs() }
        .onChange(of: edition?.id) { matchOwnSongs() }
    }

    /// "2020, 14 songs, 56 minutes"
    private var facts: String {
        let year = album.year ?? edition?.year
        return [year, songs.isEmpty ? nil : PlaylistLength.text(durations: songs.map(\.length))].compactMap(\.self).joined(separator: ", ")
    }

    // MARK: Songs

    @ViewBuilder
    private var trackList: some View {
        if let edition {
            let all = edition.songs
            let starts = edition.discs.reduce(into: [0]) { $0.append(($0.last ?? 0) + $1.count) }
            ForEach(Array(edition.discs.enumerated()), id: \.offset) { disc, songs in
                if edition.discs.count > 1 {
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
            .animation(nil, value: all.count)
            if let date = album.date {
                Text("Released \(date.catalogDate)")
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
            QuietNote(systemImage: "music.note.list", title: "Nobody has written down its songs yet").pageRow()
        }
    }

    // MARK: Editions

    private var editionMenu: some View {
        Menu {
            Picker("Edition", selection: Binding(get: { edition?.id }, set: { chosen = $0 })) {
                ForEach(editions) { one in Text(name(of: one)).tag(Optional(one.id)) }
            }
            if !hasAllEditions {
                Button("Look for More Editions", systemImage: "magnifyingglass", action: loadAllEditions)
            }
        } label: {
            HStack(spacing: 6) {
                Text(edition.map(kind(of:)) ?? "").multilineTextAlignment(.leading)
                if isLoadingEditions {
                    ProgressView()
                } else {
                    Image(systemName: "chevron.up.chevron.down").font(.footnote.weight(.semibold))
                }
            }
        }
        .buttonStyle(HeadingButtonStyle())
        .accessibilityHint("Chooses another edition")
    }

    /// "Deluxe"; the page already says how long it is.
    private func kind(of edition: CatalogEdition) -> String {
        let title = edition.title == album.title ? nil : edition.title
        let kind = [title, edition.note.map { title == nil ? $0.prefix(1).uppercased() + $0.dropFirst() : $0 }].compactMap(\.self)
        if !kind.isEmpty { return kind.joined(separator: ", ") }
        // Many pressings have no name of their own; only the usual one is called the original.
        guard let usual = editions.first(where: { $0.title == album.title && $0.note == nil }), usual.id != edition.id else { return "Original edition" }
        return edition.songs.count > usual.songs.count ? "Longer edition" : edition.songs.count < usual.songs.count ? "Shorter edition" : "Other edition"
    }

    /// "Deluxe, 2020, 17 songs": what tells one track list from the others.
    private func name(of edition: CatalogEdition) -> String {
        [kind(of: edition), edition.year, edition.songs.count.counted("song", "songs")].compactMap(\.self).joined(separator: ", ")
    }

    private func loadAllEditions() {
        isLoadingEditions = true
        Task {
            defer { isLoadingEditions = false }
            let current = edition?.id
            do {
                (editions, hasAllEditions) = try await ArtistCatalog.shared.editions(of: album, all: true)
                chosen = current
            } catch {
                RadioStationStore.shared.notice = error.localizedDescription
            }
        }
    }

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

    private func load() async {
        guard editions.isEmpty else { return }
        isLoading = true
        problem = nil
        do {
            (editions, hasAllEditions) = try await ArtistCatalog.shared.editions(of: album)
        } catch {
            guard !Task.isCancelled else { return }
            problem = error.localizedDescription
        }
        isLoading = false
    }

    private func matchOwnSongs() {
        own = album.artists.first.map { CatalogActions.ownSongs(of: $0.ref, in: library) } ?? []
        copies = CatalogActions.ownCopies(of: songs, among: own)
    }

    private func findLight() async {
        let request = ArtworkLookupRequest(picture: album.coverURL)
        guard await OfficialArtworkService.shared.resolveImage(for: request, tier: .large, priority: .high) != nil else { return }
        light = await RadioPalette.shared.color(for: request)
    }
}
