//
//  ArtistPageModel.swift
//  Shaudi
//

import Foundation
import Observation

/// What an artist's page shows. The photograph, the popular songs and the records arrive side by side; what lies further
/// down is asked for only when the listener gets there.
@MainActor @Observable
final class ArtistPageModel {
    private(set) var artist: ArtistRef
    private(set) var popular: [CatalogSong] = []
    private(set) var isPhotoKnown = false
    private(set) var albums: [CatalogAlbum] = []
    private(set) var hasAllAlbums = true
    private(set) var isLoadingAlbums = true
    private(set) var problem: String?
    private(set) var appearances: [CatalogSong] = []
    private(set) var similar: [ArtistRef] = []
    /// The newest music: an album, an EP or a single.
    private(set) var latest: CatalogAlbum?
    /// The newest singles beside it.
    private(set) var recent: [CatalogSong] = []
    private var missingCovers = Set<URL>()
    private var hasAllPopular = false
    private var hasAskedForAppearances = false
    private var hasAskedForSimilar = false

    private let catalog: ArtistCatalog

    init(artist: ArtistRef, catalog: ArtistCatalog = .shared) {
        self.artist = artist
        self.catalog = catalog
    }

    /// Without a photograph the best-known album stands for the artist.
    var cover: URL? {
        guard isPhotoKnown else { return nil }
        let covers = [artist.photo] + popular.prefix(2).map(\.coverURL) + albums.prefix(2).map(\.coverURL)
        return covers.compactMap(\.self).first { !missingCovers.contains($0) }
    }

    /// The picture at this address could not be loaded.
    func skipCover(_ url: URL) { missingCovers.insert(url) }

    func albums(_ kind: CatalogKind) -> [CatalogAlbum] { albums.filter { $0.kind == kind } }

    func load() async {
        async let photo: Void = loadPhoto()
        async let songs: Void = loadPopular()
        async let albums: Void = loadAlbums()
        _ = await (photo, songs, albums)
    }

    private func loadPhoto() async {
        if let found = try? await catalog.profile(of: artist) { artist.photo = found.photo }
        isPhotoKnown = true
    }

    private func loadPopular() async {
        guard popular.isEmpty else { return }
        popular = (try? await catalog.popularSongs(of: artist)) ?? []
    }

    /// Fifty instead of fifteen; the first ones stay where they are.
    func loadAllPopular() async {
        guard !hasAllPopular, let more = try? await catalog.popularSongs(of: artist, limit: 50), !hasAllPopular else { return }
        hasAllPopular = true
        let known = Set(popular.map { GraphTitle.key(CatalogSong.plain($0.title)) })
        popular += more.filter { !known.contains(GraphTitle.key(CatalogSong.plain($0.title))) }
    }

    func loadAlbums() async {
        guard albums.isEmpty else { return }
        isLoadingAlbums = true
        problem = nil
        do {
            show(try await catalog.albums(of: artist))
        } catch {
            if !Task.isCancelled { problem = error.localizedDescription }
        }
        isLoadingAlbums = false
    }

    /// The releases past the first hundred, for whoever opens the whole list.
    func loadAllAlbums() async {
        guard !hasAllAlbums, let all = try? await catalog.albums(of: artist, all: true) else { return }
        show(all)
    }

    private func show(_ found: ArtistCatalog.Albums) {
        // What is only announced for much later is no release yet.
        let soon = Date.now.addingTimeInterval(30 * 86_400).formatted(.iso8601.year().month().day())
        albums = found.albums.filter { ($0.date ?? "") <= soon }
        hasAllAlbums = found.isComplete
        latest = CatalogAlbum.latest(in: albums)
        recent = CatalogAlbum.recentSongs(in: albums, besides: latest)
    }

    /// First the guest songs among the popular ones, then those iTunes knows; without iTunes the first remain.
    func loadAppearances() async {
        guard !hasAskedForAppearances else { return }
        hasAskedForAppearances = true
        let guest = popular.filter { $0.artists.first?.artist?.id != artist.id && $0.artists.first?.artist?.deezerID != nil }
        var more: [CatalogSong] = []
        if RecommendationNetworkConditions.current.allowsOptionalNetwork {
            more = (try? await catalog.appearances(of: artist, known: popular)) ?? []
        }
        var seen = Set<String>()
        appearances = (guest + more).filter { seen.insert(GraphTitle.key($0.title)).inserted }
    }

    /// `liked` are the lead artists of the listener's own songs. Whoever they keep out of suggestions stays out here too.
    func loadSimilar(liked: Set<String> = []) async {
        guard !hasAskedForSimilar else { return }
        hasAskedForSimilar = true
        let found = await catalog.similarArtists(to: artist, songs: popular, liked: liked)
        let excluded = RecommendationFeedbackStore.shared.snapshot
        similar = found.filter { !excluded.isArtistExcluded($0.name) }
    }

    /// What Play plays: the best-known songs, else the newest, else the first album.
    func songsToPlay() async throws -> [CatalogSong] {
        await loadAllPopular()
        if !popular.isEmpty { return popular }
        if !recent.isEmpty { return recent }
        for album in albums.prefix(3) {
            let songs = try await catalog.songs(on: album).flatMap(\.self)
            if !songs.isEmpty { return songs }
        }
        return []
    }
}
