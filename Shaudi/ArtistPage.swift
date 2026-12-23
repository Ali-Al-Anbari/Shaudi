//
//  ArtistPage.swift
//  Shaudi
//

import SwiftData
import SwiftUI

/// An artist: their photograph, their songs, what the listener has of them, and everything they released.
struct ArtistPage: View {
    let artist: ArtistRef
    /// Returns false when nobody else has this name.
    let chooseAnother: () async throws -> Bool

    @EnvironmentObject private var playbackManager: PlaybackManager
    @Query(sort: \Track.dateAdded, order: .reverse) private var library: [Track]
    @State private var model: ArtistPageModel
    @State private var router = SongRouter()
    @State private var own: [Track] = []
    @State private var copies: [UUID: Track] = [:]
    @State private var light: Color?
    @State private var showsAllPopular = false
    @State private var showsAllAppearances = false
    @State private var openKind: CatalogKind?
    @State private var isShowingOwn = false
    @State private var isStartingRadio = false

    init(artist: ArtistRef, chooseAnother: @escaping () async throws -> Bool) {
        self.artist = artist
        self.chooseAnother = chooseAnother
        _model = State(initialValue: ArtistPageModel(artist: artist))
    }

    var body: some View {
        CoverPage(name: artist.name, light: light, hasCover: model.cover != nil || !model.isPhotoKnown) {
            picture
        } details: {
            EmptyView()
        } controls: {
            HStack(spacing: 12) {
                CatalogPlayButtons(id: artist.id, isEnabled: canPlay, play: { play(shuffled: false) }, shuffle: { play(shuffled: true) })
                radioButton
            }
        } barButton: {
            RoundPlayButton(name: artist.name, isActive: playbackManager.isPlayingCatalog(artist.id), size: 36) { play(shuffled: false) }
        } rows: {
            popular
            latest
            ownSongs
            discography
            appearances
            similar
            credit
        }
        .tint(ShaudiTheme.accentText)
        .toolbar {
            Menu {
                Button("Someone Else Called \(artist.name)", systemImage: "person.2") { lookForOthers() }
                Divider()
                NeverShowArtistButton { SongIdentity(artist: artist.name, title: "") }
            } label: {
                Label("Artist Options", systemImage: "ellipsis")
            }
            // Untinted, the symbol turns dark by itself when the picture behind it is bright.
            .tint(.primary)
        }
        .songRoutes(router, origin: .library, here: artist) { own }
        .navigationDestination(item: $openKind) { kind in
            AlbumsPage(title: kind.rawValue, albums: model.albums(kind), light: light, here: artist)
        }
        .navigationDestination(isPresented: $isShowingOwn) { CollectionView(initialSearch: artist.name) }
        .task { await model.load() }
        .task(id: model.cover) { await findLight() }
        .onChange(of: library.count, initial: true) { matchOwnSongs() }
        .onChange(of: model.popular) { matchOwnSongs() }
        .onChange(of: model.recent) { matchOwnSongs() }
        .onChange(of: model.appearances) { matchOwnSongs() }
    }

    private var picture: some View {
        Color.clear
            // Faces are in the upper part of a portrait.
            .overlay(alignment: .top) {
                if let url = model.cover {
                    SongArtworkView(request: ArtworkLookupRequest(picture: url), tier: .large, priority: .high) { ShaudiTheme.dashboardPlaceholder }
                        .transition(.opacity)
                }
            }
            .clipped()
    }

    // MARK: Songs

    @ViewBuilder
    private var popular: some View {
        if !model.popular.isEmpty {
            heading("Popular", action: model.popular.count > 5 ? (showsAllPopular ? "Show less" : "Show all \(model.popular.count)") : nil) {
                withAnimation(.easeOut(duration: 0.2)) { showsAllPopular.toggle() }
                if showsAllPopular { Task { await model.loadDetails(first: 50) } }
            }
            .pageRow(top: 10)
            songs(showsAllPopular ? model.popular : Array(model.popular.prefix(5)), of: model.popular)
        }
    }

    @ViewBuilder
    private var latest: some View {
        if let album = model.latest {
            SectionTitle("Latest").pageRow(top: 28, bottom: 8)
            OpenAlbumButton(album: album) { LatestRelease(album: album) }
                .pageRow(bottom: 12)
        }
        let recent = Array(model.otherRecent.prefix(4))
        if model.latest == nil, !recent.isEmpty { SectionTitle("Latest").pageRow(top: 28) }
        songs(recent, of: model.otherRecent)
    }

    @ViewBuilder
    private var ownSongs: some View {
        let own = own.filter { !$0.isGone }
        if !own.isEmpty {
            heading("In your Library", action: own.count > 3 ? "Show all \(own.count)" : nil) { isShowingOwn = true }
                .pageRow(top: 28)
            ForEach(own.prefix(3)) { track in
                SongRow(track: track, router: router, origin: .library, queue: { self.own }).pageRow()
            }
        }
    }

    @ViewBuilder
    private var appearances: some View {
        let songs = model.appearances
        if songs.isEmpty {
            // Asked for once the listener has come this far down.
            if !model.isLoadingAlbums { Color.clear.frame(height: 1).pageRow().task { await model.loadAppearances() } }
        } else {
            heading("With others", action: songs.count > 4 ? (showsAllAppearances ? "Show less" : "Show all \(songs.count)") : nil) {
                withAnimation(.easeOut(duration: 0.2)) { showsAllAppearances.toggle() }
            }
            .pageRow(top: 28)
            self.songs(showsAllAppearances ? songs : Array(songs.prefix(4)), of: songs, showsArtists: true)
        }
    }

    /// A song's second line says what the page does not: who else is on it, or its album.
    private func songs(_ shown: [CatalogSong], of all: [CatalogSong], showsArtists: Bool = false) -> some View {
        ForEach(shown) { song in
            CatalogSongRow(
                song: song, own: copies[song.id], router: router,
                line: showsArtists || song.artists.count > 1 ? song.artistLine : song.albumTitle == song.title ? nil : song.albumTitle
            ) {
                guard let index = all.firstIndex(of: song) else { return }
                CatalogActions.play(all, from: index, own: own, origin: artist.id, playback: playbackManager)
            }
            .pageRow()
        }
    }

    // MARK: Albums

    @ViewBuilder
    private var discography: some View {
        ForEach(CatalogKind.allCases, id: \.self) { kind in
            let albums = model.albums(kind)
            if !albums.isEmpty {
                heading(kind.rawValue, action: albums.count > 6 ? "Show all \(albums.count)" : nil) { openKind = kind }
                    .pageRow(top: 28, bottom: 6)
                PictureShelf(items: Array(albums.prefix(12)), width: kind == .albums ? 156 : 122) { album in
                    OpenAlbumButton(album: album) { AlbumTile(album: album) }
                }
                .pageRow()
            }
        }
        if model.isLoadingAlbums {
            ProgressView().frame(maxWidth: .infinity, minHeight: 120).pageRow().accessibilityLabel("Loading albums")
        } else if let problem = model.problem {
            QuietNote(systemImage: "wifi.exclamationmark", title: "The albums didn’t arrive", message: problem, actionTitle: "Try Again") {
                Task { await model.loadAlbums() }
            }
            .pageRow()
        }
    }

    // MARK: Others

    @ViewBuilder
    private var similar: some View {
        if !model.similar.isEmpty {
            SectionTitle("Similar artists").pageRow(top: 28, bottom: 8)
            PictureShelf(items: model.similar, width: 108, spacing: 16) { other in
                OpenArtistButton(artist: other) {
                    VStack(spacing: 8) {
                        ArtistPortrait(name: other.name, photo: model.similarPhotos[other.id], letterSize: 40)
                            .aspectRatio(1, contentMode: .fit)
                        Text(other.name)
                            .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                            .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                    }
                }
            }
            .pageRow()
            .task { await model.loadSimilarPhotos() }
        }
    }

    /// The photographer is named, as the licence asks.
    @ViewBuilder
    private var credit: some View {
        if let photo = model.photo {
            Group {
                if let page = photo.page { Link(photo.credit, destination: page) } else { Text(photo.credit) }
            }
            .font(ShaudiTheme.bodyFont(size: 13, relativeTo: .footnote))
            .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            .pageRow(top: 34, bottom: 8)
        }
    }

    private func heading(_ title: String, action: String?, perform: @escaping () -> Void) -> some View {
        HStack {
            SectionTitle(title)
            Spacer(minLength: 8)
            if let action { Button(action, action: perform).buttonStyle(HeadingButtonStyle()) }
        }
        .frame(minHeight: 44)
    }

    private var radioButton: some View {
        Button(action: startRadio) {
            RoundButtonLabel(systemImage: "dot.radiowaves.left.and.right")
                .opacity(isStartingRadio ? 0.3 : 1)
                .overlay { if isStartingRadio { ProgressView() } }
        }
        .buttonStyle(RadioPressStyle())
        .disabled(isStartingRadio || !canPlay)
        .accessibilityLabel("\(artist.name) Radio")
    }

    // MARK: Actions

    private var canPlay: Bool { !model.popular.isEmpty || !model.recent.isEmpty || !model.albums.isEmpty }

    private func play(shuffled: Bool) {
        perform {
            let songs = try await model.songsToPlay()
            if shuffled {
                CatalogActions.shuffle(songs, own: own, origin: artist.id, playback: playbackManager)
            } else {
                CatalogActions.play(songs, own: own, origin: artist.id, playback: playbackManager)
            }
        }
    }

    private func startRadio() {
        isStartingRadio = true
        perform {
            defer { isStartingRadio = false }
            try await CatalogActions.startRadio(of: artist, songs: try await model.songsToPlay(), playback: playbackManager)
        }
    }

    private func lookForOthers() {
        perform {
            if try await !chooseAnother() { RadioStationStore.shared.notice = "Nobody else is called \(artist.name)" }
        }
    }

    private func perform(_ action: @escaping () async throws -> Void) {
        Task {
            do { try await action() } catch { RadioStationStore.shared.notice = error.localizedDescription }
        }
    }

    private func matchOwnSongs() {
        own = CatalogActions.ownSongs(of: artist, in: library)
        copies = CatalogActions.ownCopies(of: model.popular + model.recent + model.appearances, among: own)
    }

    private func findLight() async {
        guard let url = model.cover else { return }
        let request = ArtworkLookupRequest(picture: url)
        // The page's own picture gives the light; a second copy need not be loaded.
        guard await OfficialArtworkService.shared.resolveImage(for: request, tier: .large, priority: .high) != nil else {
            if !Task.isCancelled { model.skipCover(url) }
            return
        }
        light = await RadioPalette.shared.color(for: request)
    }
}

/// The newest record, larger than the rest.
private struct LatestRelease: View {
    let album: CatalogAlbum
    @ScaledMetric(relativeTo: .title) private var side = 118.0

    var body: some View {
        HStack(spacing: 18) {
            SongArtworkView(request: ArtworkLookupRequest(picture: album.coverURL), tier: .large) { CoverPlaceholder(font: .title) }
                .frame(width: min(side, 150), height: min(side, 150))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                Text(album.title)
                    .font(ShaudiTheme.scriptFont(size: 30, relativeTo: .title, for: album.title))
                    .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                    .lineLimit(3)
                    .minimumScaleFactor(0.7)
                Text([album.type, album.date?.catalogDate].compactMap(\.self).joined(separator: ", "))
                    .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// Opens an album through the page around it.
struct OpenAlbumButton<Label: View>: View {
    let album: CatalogAlbum
    @ViewBuilder let label: Label
    @Environment(CatalogRoute.self) private var route: CatalogRoute?

    var body: some View {
        Button { route?.album = album } label: { label }.buttonStyle(RadioPressStyle())
    }
}

private struct OpenArtistButton<Label: View>: View {
    let artist: ArtistRef
    @ViewBuilder let label: Label
    @Environment(CatalogRoute.self) private var route: CatalogRoute?

    var body: some View {
        Button { route?.artist = ArtistCredit(artist) } label: { label }.buttonStyle(RadioPressStyle())
    }
}

/// Every album of one kind.
private struct AlbumsPage: View {
    let title: String
    let albums: [CatalogAlbum]
    let light: Color?
    let here: ArtistRef
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                PageTitle(title)
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: dynamicTypeSize.isAccessibilitySize ? 280 : 130), spacing: 16, alignment: .top)],
                    alignment: .leading, spacing: 24
                ) {
                    ForEach(albums) { album in OpenAlbumButton(album: album) { AlbumTile(album: album) } }
                }
            }
            .padding(.horizontal, ShaudiTheme.margin)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .pageRoom(light: light.map(ShaudiTheme.roomLight))
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
        .modifier(CatalogRoutes(here: here))
    }
}
