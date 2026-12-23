//
//  CatalogActions.swift
//  Shaudi
//

import Foundation
import SwiftData

/// What a listener can do with an artist's songs: hear them, keep them, build a station on them.
@MainActor
enum CatalogActions {
    // MARK: The listener's own copies

    /// The listener's songs by this artist, also those they only appear on.
    static func ownSongs(of artist: String, in library: [Track]) -> [Track] {
        let name = SongNormalization.text(artist)
        guard !name.isEmpty else { return [] }
        return library.filter { track in
            guard let credit = track.displayArtist, " \(SongNormalization.text(credit)) ".contains(" \(name) ") else { return false }
            let parsed = RecommendationEngine.parseArtistCredit(credit)
            return ([credit] + parsed.explicitArtists + parsed.fallbackArtists).contains { SongNormalization.text($0) == name }
        }
    }

    /// The listener's own copy of each recording, if they have one. `own` are their songs by the artist.
    static func ownCopies(of songs: [CatalogSong], among own: [Track]) -> [String: Track] {
        guard !own.isEmpty else { return [:] }
        let results = own.map { track in
            (track, YouTubeSearchResult(youtubeVideoID: track.youtubeVideoID, title: track.displayTitle, channelTitle: track.displayArtist ?? "",
                                        thumbnailURL: nil, duration: track.duration), GraphTitle.key(track.displayTitle))
        }
        var copies: [String: Track] = [:]
        for song in songs {
            let key = GraphTitle.key(song.title)
            copies[song.id] = results.first { $0.2 == key && CatalogSongMatch.score($0.1, for: song) != nil }?.0
        }
        return copies
    }

    // MARK: Playing

    /// The songs as a queue. The listener's own copy plays where there is one, with its trim and its cover; the others find
    /// their video when their turn comes.
    static func queue(_ songs: [CatalogSong], own: [Track]) -> [Track] {
        let copies = ownCopies(of: songs, among: own)
        return songs.map { song in
            guard let copy = copies[song.id] else { return Track(song) }
            copy.catalogSong = song
            return copy
        }
    }

    static func play(_ songs: [CatalogSong], from index: Int = 0, own: [Track], origin: String, playback: PlaybackManager) {
        guard songs.indices.contains(index) else { return }
        let queue = queue(songs, own: own)
        playback.play(queue[index], in: queue, origin: .catalog(origin))
    }

    static func shuffle(_ songs: [CatalogSong], own: [Track], origin: String, playback: PlaybackManager) {
        if !playback.isShuffleEnabled { playback.toggleShuffle() }
        play(songs, from: songs.indices.randomElement() ?? 0, own: own, origin: origin, playback: playback)
    }

    // MARK: Radio

    /// A station on the artist's best-known songs. It starts with the first two; the others join once music plays.
    static func startRadio(
        of artist: ArtistRef, songs: [CatalogSong], playback: PlaybackManager, store: RadioStationStore = .shared,
        video: (CatalogSong) async throws -> CatalogSongResolver.Video = { try await CatalogSongResolver.shared.video(for: $0) }
    ) async throws {
        let name = "\(artist.name) Radio"
        if let existing = store.stations.first(where: { $0.name == name && $0.seeds.contains { SongNormalization.text($0.artist) == SongNormalization.text(artist.name) } }) {
            RadioLauncher.play(existing, resume: false, store: store, playback: playback)
            return
        }
        func seed(_ song: CatalogSong) async throws -> RadioSeed {
            let video = try await video(song)
            return RadioSeed(artist: song.leadArtist, title: CatalogSong.plain(song.title), videoID: video.id, artworkURL: video.thumbnailURL)
        }
        var seeds: [RadioSeed] = [], rest = radioSeeds(of: artist, in: songs, excluded: RecommendationFeedbackStore.shared.snapshot).prefix(8), failure: Error = CatalogSongResolver.Failure.noMatch
        while seeds.count < 2, let song = rest.popFirst() {
            do { seeds.append(try await seed(song)) } catch CatalogSongResolver.Failure.noMatch {} catch { failure = error; break }
        }
        try Task.checkCancellation()
        guard let station = store.station(seededBy: seeds, name: name) else { throw failure }
        RadioLauncher.play(station, resume: false, store: store, playback: playback)
        for song in rest.prefix(3) {
            await RecommendationPlaybackActivity.waitUntilCalm()
            guard let more = try? await seed(song) else { continue }
            _ = store.addSeed(more, to: station.id)
        }
    }

    /// The artist's own songs; those they are only a guest on speak for somebody else. Nobody the listener keeps out of
    /// suggestions is brought in as a guest.
    static func radioSeeds(of artist: ArtistRef, in songs: [CatalogSong], excluded: RecommendationFeedbackSnapshot) -> [CatalogSong] {
        let name = SongNormalization.text(artist.name)
        let allowed = songs.filter { song in !song.artists.contains { SongNormalization.text($0.name) != name && excluded.isArtistExcluded($0.name) } }
        let own = allowed.filter { SongNormalization.text($0.leadArtist) == name }
        return own.isEmpty ? allowed : own
    }

    // MARK: Keeping

    @discardableResult
    static func save(_ song: CatalogSong, own: [Track] = [], in context: ModelContext, playlist: Playlist? = nil) async throws -> Track {
        try TrackPersistence.promoteOrReuse(track: try await found(song, own: own), in: context, targetPlaylist: playlist)
    }

    /// The song with its video, ready to be saved or handed on.
    static func found(_ song: CatalogSong, own: [Track] = []) async throws -> Track {
        if let copy = ownCopies(of: [song], among: own)[song.id] { return copy }
        let track = Track(song)
        track.use(try await CatalogSongResolver.shared.video(for: song))
        return track
    }

    /// The playlist this album was saved as.
    static func saved(_ album: CatalogAlbum, among playlists: [Playlist]) -> Playlist? { playlists.first { $0.catalogAlbumID == album.id } }

    /// The song for a station. One waiting from an artist's page has no video yet, and a station needs one.
    static func radioSong(_ song: RadioSongRef?, of track: Track?) async -> RadioSongRef? {
        guard song?.videoID.isEmpty != false, let waiting = track?.catalogSong else { return song }
        return (try? await found(waiting)).flatMap(RadioSongRef.init(track:))
    }

    /// Saves an album as a playlist in its own order. Songs the listener already has are used as they are; nothing about them
    /// changes, not even when they were added. Either everything is saved or nothing.
    static func saveAlbum(
        _ album: CatalogAlbum, songs: [CatalogSong], own: [Track], in context: ModelContext, progress: (Int) -> Void,
        video: (CatalogSong) async throws -> CatalogSongResolver.Video = { try await CatalogSongResolver.shared.video(for: $0) }
    ) async throws -> (playlist: Playlist, missing: [CatalogSong]) {
        let copies = ownCopies(of: songs, among: own)
        var picked: [Track] = [], missing: [CatalogSong] = []
        for (index, song) in songs.enumerated() {
            try Task.checkCancellation()
            if let copy = copies[song.id] {
                picked.append(copy)
            } else {
                do {
                    let track = Track(song)
                    track.use(try await video(song))
                    picked.append(track)
                } catch CatalogSongResolver.Failure.noMatch {
                    missing.append(song)
                }
            }
            progress(index + 1)
        }
        try Task.checkCancellation()
        // The search took a while; a song deleted meanwhile must not be read again.
        let deleted = Set(copies.values.filter(\.isGone).map(ObjectIdentifier.init))
        picked.removeAll { deleted.contains(ObjectIdentifier($0)) }
        guard !picked.isEmpty else { throw CatalogSongResolver.Failure.noMatch }

        let saved = Dictionary(try context.fetch(FetchDescriptor<Track>()).map { ($0.youtubeVideoID, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>(), members: [Track] = [], new: [Track] = []
        let now = Date.now
        for track in picked where seen.insert(track.youtubeVideoID).inserted {
            if let existing = saved[track.youtubeVideoID] {
                members.append(existing)
            } else {
                // The Library lists the newest first; so the album stands there in its order too.
                track.dateAdded = now.addingTimeInterval(-Double(new.count) / 1000)
                context.insert(track)
                new.append(track)
                members.append(track)
            }
        }
        let playlist = Playlist(name: album.title, tracks: members)
        playlist.songOrder = members.map(\.youtubeVideoID).joined(separator: "|")
        playlist.catalogAlbumID = album.id
        context.insert(playlist)
        do {
            try TrackPersistence.saveOverride?(context)
            try context.save()
        } catch {
            context.delete(playlist)
            new.forEach(context.delete)
            throw TrackPersistenceError.saveFailed(error)
        }
        return (playlist, missing)
    }
}
