//
//  ArtistPageModel.swift
//  Shaudi
//

import Foundation
import Observation

/// What an artist's page shows. The songs and similar artists on the device are there at once; the rest arrives in its own
/// time, and what lies further down is asked for only when the listener gets there.
@MainActor @Observable
final class ArtistPageModel {
    let artist: ArtistRef
    private(set) var popular: [CatalogSong] = []
    private(set) var photo: ArtistPhoto?
    private(set) var isPhotoKnown = false
    private(set) var albums: [CatalogAlbum] = []
    private(set) var recent: [CatalogSong] = []
    private(set) var isLoadingAlbums = true
    private(set) var problem: String?
    private(set) var appearances: [CatalogSong] = []
    private(set) var similar: [ArtistRef] = []
    private(set) var similarPhotos: [UUID: ArtistPhoto] = [:]
    private var missingCovers = Set<URL>()
    private var detailed = 0
    private var hasAskedForAppearances = false

    private let catalog: ArtistCatalog

    init(artist: ArtistRef, catalog: ArtistCatalog = .shared) {
        self.artist = artist
        self.catalog = catalog
    }

    /// The newest album or single.
    var latest: CatalogAlbum? { albums.first { ($0.kind == .albums || $0.kind == .singles) && $0.date != nil } }

    /// Songs beside the newest release, not those on it, and no well-known song that a new sampler brought back.
    var otherRecent: [CatalogSong] {
        let title = latest.map { GraphTitle.key($0.title) }
        let known = Set(popular.map { GraphTitle.key($0.title) })
        return recent.filter { song in
            let key = GraphTitle.key(song.title)
            let isOwnRelease = song.artists.count > 1 || song.albumTitle.map { GraphTitle.key($0) == key } == true
            return song.albumID != latest?.id && key != title && (isOwnRelease || !known.contains(key))
        }
    }

    /// Without a photograph the best-known album stands for the artist.
    var cover: URL? {
        guard isPhotoKnown else { return nil }
        let covers = [photo?.url] + popular.prefix(2).map(\.coverURL) + albums.prefix(2).map(\.coverURL)
        return covers.compactMap(\.self).first { !missingCovers.contains($0) }
    }

    /// Not every release has a picture in the Cover Art Archive.
    func skipCover(_ url: URL) { missingCovers.insert(url) }

    func albums(_ kind: CatalogKind) -> [CatalogAlbum] { albums.filter { $0.kind == kind } }

    func load() async {
        if popular.isEmpty { popular = await catalog.popularSongs(of: artist) }
        if similar.isEmpty {
            let excluded = RecommendationFeedbackStore.shared.snapshot
            // Whoever the listener keeps out of suggestions stays out here too.
            similar = Array(await catalog.similarArtists(to: artist, count: 30).filter { !excluded.isArtistExcluded($0.name) }.prefix(12))
        }
        async let photo: Void = loadPhoto()
        async let details: Void = loadDetails(first: 10)
        async let albums: Void = loadAlbums()
        _ = await (photo, details, albums)
    }

    func loadDetails(first count: Int) async {
        let end = min(count, popular.count)
        guard detailed < end else { return }
        let range = detailed..<end
        guard let songs = try? await catalog.detailed(Array(popular[range])), popular.count >= end else { return }
        popular.replaceSubrange(range, with: songs)
        detailed = max(detailed, end)
    }

    func loadAlbums() async {
        guard albums.isEmpty else { return }
        isLoadingAlbums = true
        problem = nil
        do {
            albums = try await catalog.albums(of: artist)
            isLoadingAlbums = false
            recent = (try? await catalog.recentSongs(of: artist)) ?? []
        } catch {
            isLoadingAlbums = false
            if !Task.isCancelled { problem = error.localizedDescription }
        }
    }

    func loadAppearances() async {
        guard !hasAskedForAppearances else { return }
        hasAskedForAppearances = true
        do { appearances = try await catalog.appearances(of: artist) } catch { hasAskedForAppearances = false }
    }

    func loadSimilarPhotos() async {
        guard similarPhotos.isEmpty, !similar.isEmpty else { return }
        similarPhotos = (try? await catalog.photos(of: similar)) ?? [:]
    }

    /// What Play plays: the best-known songs, else the newest, else the first album.
    func songsToPlay() async throws -> [CatalogSong] {
        if !popular.isEmpty { return popular }
        if !recent.isEmpty { return recent }
        for album in albums.prefix(3) {
            if let songs = try await catalog.editions(of: album).editions.first?.songs, !songs.isEmpty { return songs }
        }
        return []
    }

    private func loadPhoto() async {
        guard photo == nil else { return }
        photo = (try? await catalog.photos(of: [artist]))?[artist.id]
        isPhotoKnown = true
    }
}
