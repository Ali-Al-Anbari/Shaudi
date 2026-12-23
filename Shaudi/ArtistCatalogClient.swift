//
//  ArtistCatalogClient.swift
//  Shaudi
//

import Foundation

// Artists, photographs, popular songs, albums and related artists come from Deezer's public catalog; songs on which an
// artist is a guest are completed from iTunes, and only when somebody scrolls that far. Both are asked on demand, at the
// pace and behind the breakers the rest of Shaudi keeps. No audio is requested, and nothing here goes to YouTube.

nonisolated enum ArtistCatalogError: LocalizedError, Equatable {
    case offline, busy, missing, unreadable

    var errorDescription: String? {
        switch self {
        case .offline: "Check your connection, then try again."
        case .busy: "The music catalog has a lot to do right now. Try again in a moment."
        case .missing: "The music catalog doesn’t list this any more."
        case .unreadable: "The music catalog sent something Shaudi can’t read."
        }
    }
}

nonisolated struct ArtistCatalogClient: Sendable {
    typealias Load = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 20
        return URLSession(configuration: configuration)
    }()

    var load: Load = { try await session.data(for: $0) }
    var deezerGuard = DeezerRequestGuard.shared
    var iTunesGuard = PoliteProviderGuard.itunes

    // MARK: Requests

    /// One answer from Deezer. `isUrgent` when the song that is starting waits for it.
    private func deezer<Value: Decodable>(_ path: String, _ query: [String: String] = [:], isUrgent: Bool = false) async throws -> Value {
        guard await deezerGuard.allows() else { throw ArtistCatalogError.busy }
        let request = Self.request("https://api.deezer.com/\(path)", query)
        // A song that is starting has the connection to itself.
        if !isUrgent { await RecommendationPlaybackActivity.waitUntilCalm(limit: .seconds(6)) }
        for attempt in 1...2 {
            try await deezerGuard.waitForPermit()
            let (data, response): (Data, URLResponse)
            do {
                (data, response) = try await load(request)
            } catch {
                try Task.checkCancellation()
                // Being offline is not Deezer's failure and must not close the way to it.
                if Self.isOffline(error) { throw ArtistCatalogError.offline }
                if attempt == 1 { continue }
                await deezerGuard.recordFailure()
                throw ArtistCatalogError.busy
            }
            try Task.checkCancellation()
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                await deezerGuard.recordFailure()
                throw ArtistCatalogError.busy
            }
            // Deezer reports its limits, and what it does not have, inside an answer that says 200.
            if let problem = try? JSONDecoder().decode(Wire.Problem.self, from: data) {
                if problem.error.code == 800 { throw ArtistCatalogError.missing }
                if problem.error.code == 4, attempt == 1 {
                    try await Task.sleep(for: .milliseconds(700))
                    continue
                }
                await deezerGuard.recordFailure()
                throw ArtistCatalogError.busy
            }
            guard let value = try? JSONDecoder().decode(Value.self, from: data) else {
                await deezerGuard.recordFailure()
                throw ArtistCatalogError.unreadable
            }
            await deezerGuard.recordSuccess()
            return value
        }
        throw ArtistCatalogError.busy
    }

    private func iTunes(_ path: String, _ query: [String: String]) async throws -> [Wire.ITunesItem] {
        guard await iTunesGuard.allows() else { throw ArtistCatalogError.busy }
        await RecommendationPlaybackActivity.waitUntilCalm(limit: .seconds(6))
        try await iTunesGuard.waitForPermit()
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await load(Self.request("https://itunes.apple.com/\(path)", query))
        } catch {
            try Task.checkCancellation()
            if Self.isOffline(error) { throw ArtistCatalogError.offline }
            await iTunesGuard.recordFailure()
            throw ArtistCatalogError.busy
        }
        try Task.checkCancellation()
        let status = (response as? HTTPURLResponse)?.statusCode
        if status == 403 || status == 429 {
            await iTunesGuard.tripRateLimit()
            throw ArtistCatalogError.busy
        }
        guard status == 200, let answer = try? JSONDecoder().decode(Wire.ITunesAnswer.self, from: data) else {
            await iTunesGuard.recordFailure()
            throw ArtistCatalogError.unreadable
        }
        await iTunesGuard.recordSuccess()
        return answer.results
    }

    private static func request(_ address: String, _ query: [String: String]) -> URLRequest {
        var components = URLComponents(string: address)!
        if !query.isEmpty { components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) } }
        var request = URLRequest(url: components.url!)
        request.setValue(RecommendationProviderUserAgent.value, forHTTPHeaderField: "User-Agent")
        return request
    }

    private static func isOffline(_ error: Error) -> Bool {
        [.notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff].contains((error as? URLError)?.code)
    }

    // MARK: Artists

    func artist(_ id: Int) async throws -> ArtistRef {
        let found: Wire.Artist = try await deezer("artist/\(id)")
        return found.ref
    }

    /// Everybody with exactly this name, the one with most fans first. "Nirvana (UK)" is a Nirvana too.
    func artists(named name: String) async throws -> [(ref: ArtistRef, fans: Int)] {
        let page: Wire.Page<Wire.Artist> = try await deezer("search/artist", ["q": name, "limit": "25"])
        let key = SongNormalization.text(name)
        return page.data.filter { artist in
            let plain = artist.name.replacing(/\s*\([^)]*\)\s*$/, with: "")
            return (artist.nb_album ?? 0) > 0 && (SongNormalization.text(artist.name) == key || SongNormalization.text(plain) == key)
        }
        .sorted { ($0.nb_fan ?? 0) > ($1.nb_fan ?? 0) }
        .map { ($0.ref, $0.nb_fan ?? 0) }
    }

    func related(to id: Int) async throws -> [ArtistRef] {
        let page: Wire.Page<Wire.Artist> = try await deezer("artist/\(id)/related", ["limit": "16"])
        return page.data.map(\.ref)
    }

    // MARK: Songs

    /// The artist's songs as Deezer ranks them.
    func top(of id: Int, limit: Int) async throws -> [CatalogSong] {
        let page: Wire.Page<Wire.Song> = try await deezer("artist/\(id)/top", ["limit": String(limit)])
        return page.data.compactMap { $0.song() }
    }

    /// What Deezer finds for an artist and a title; the caller decides whether it is what was meant.
    func songs(artist: String, title: String, isUrgent: Bool = false) async throws -> [CatalogSong] {
        let page: Wire.Page<Wire.Song> = try await deezer("search/track", ["q": "\(artist) \(title)", "limit": "6"], isUrgent: isUrgent)
        return page.data.compactMap { $0.song() }
    }

    func song(isrc: String) async throws -> CatalogSong? {
        let found: Wire.Song = try await deezer("track/isrc:\(isrc)")
        return found.song()
    }

    // MARK: Albums

    func albums(of artist: ArtistRef, offset: Int) async throws -> (albums: [CatalogAlbum], total: Int) {
        guard let id = artist.deezerID else { throw ArtistCatalogError.missing }
        let page: Wire.Page<Wire.Album> = try await deezer("artist/\(id)/albums", ["limit": "100", "index": String(offset)])
        return (page.data.map { $0.album(by: CatalogArtistCredit(artist)) }, page.total ?? page.data.count)
    }

    /// The album's songs in order, disc by disc.
    func songs(on album: CatalogAlbum, isUrgent: Bool = false) async throws -> [[CatalogSong]] {
        guard let id = album.deezerID else { throw ArtistCatalogError.missing }
        var songs: [Wire.Song] = [], total = Int.max
        while songs.count < min(total, 500) {
            let page: Wire.Page<Wire.Song> = try await deezer("album/\(id)/tracks", ["limit": "100", "index": String(songs.count)], isUrgent: isUrgent)
            guard !page.data.isEmpty else { break }
            songs += page.data
            total = page.total ?? songs.count
        }
        return Dictionary(grouping: songs) { $0.disk_number ?? 1 }.sorted { $0.key < $1.key }
            .map { $0.value.sorted { ($0.track_position ?? 0) < ($1.track_position ?? 0) }.compactMap { $0.song(on: album) } }
            .filter { !$0.isEmpty }
    }

    // MARK: Guest appearances

    /// Other artists' songs with this artist as a guest. `known` are titles of the artist's own songs: a namesake has none of them.
    func appearances(of name: String, known: Set<String>) async throws -> [CatalogSong] {
        let key = SongNormalization.text(name)
        let candidates = try await iTunes("search", ["term": name, "entity": "musicArtist", "media": "music", "limit": "5"])
            .filter { $0.artistName.map(SongNormalization.text) == key }
        for id in candidates.prefix(2).compactMap(\.artistId) {
            let songs = try await iTunes("lookup", ["id": String(id), "entity": "song", "limit": "100"]).filter { $0.kind == "song" }
            guard known.isEmpty || songs.contains(where: { $0.trackName.map { known.contains(GraphTitle.key($0)) } == true }) else { continue }
            return songs.compactMap { $0.song(withGuest: key) }
        }
        return []
    }
}

// MARK: - Answers

private nonisolated enum Wire {
    struct Problem: Decodable {
        struct Detail: Decodable { let code: Int? }
        let error: Detail
    }

    /// One entry that cannot be read does not cost the others.
    struct Page<Item: Decodable>: Decodable {
        struct Lenient: Decodable {
            let item: Item?
            init(from decoder: Decoder) { item = try? Item(from: decoder) }
        }
        let data: [Item]
        let total: Int?
        enum CodingKeys: String, CodingKey { case data, total }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            data = try container.decode([Lenient].self, forKey: .data).compactMap(\.item)
            total = try? container.decode(Int.self, forKey: .total)
        }
    }

    /// Deezer's stand-in for a missing picture has an address without a picture in it.
    static func picture(_ address: String?) -> URL? { address.flatMap { $0.contains("/artist//") || $0.contains("/cover//") ? nil : URL(string: $0) } }

    struct Artist: Decodable {
        let id: Int
        let name: String
        let picture_xl: String?
        let nb_fan: Int?
        let nb_album: Int?
        let role: String?

        var ref: ArtistRef {
            let facts = [nb_fan.map { "\($0.formatted(.number.notation(.compactName))) \($0 == 1 ? "fan" : "fans")" }, nb_album.map { "\($0) \($0 == 1 ? "release" : "releases")" }]
            return ArtistRef(deezerID: id, name: name, note: facts.compactMap(\.self).joined(separator: ", "), photo: Wire.picture(picture_xl))
        }
        /// As a song names it: without what belongs to the artist's own page.
        var credit: CatalogArtistCredit { CatalogArtistCredit(ArtistRef(deezerID: id, name: name)) }
    }

    struct Album: Decodable {
        let id: Int
        let title: String
        let cover_xl: String?
        let fans: Int?
        let release_date: String?
        let record_type: String?
        let explicit_lyrics: Bool?

        func album(by artist: CatalogArtistCredit) -> CatalogAlbum {
            CatalogAlbum(
                id: "dz:\(id)", title: title, artists: [artist], kind: CatalogKind(type: record_type, title: title),
                type: ["album": "Album", "ep": "EP", "single": "Single"][record_type ?? ""],
                // "1900-01-01" and "0000-00-00" mean that nobody knows.
                date: release_date.flatMap { $0 >= "1950" ? $0 : nil }, coverURL: Wire.picture(cover_xl), fans: fans ?? 0, isExplicit: explicit_lyrics == true
            )
        }
    }

    struct Song: Decodable {
        struct Record: Decodable { let id: Int; let title: String; let cover_xl: String?; let release_date: String? }
        let id: Int
        let title: String
        let title_version: String?
        let duration: Double?
        let isrc: String?
        let artist: Artist?
        let contributors: [Artist]?
        let album: Record?
        let disk_number: Int?
        let track_position: Int?

        func song(on page: CatalogAlbum? = nil) -> CatalogSong? {
            guard let artist else { return nil }
            var full = title
            if let version = title_version, !version.isEmpty, !title.localizedCaseInsensitiveContains(version) { full += " " + version }
            let named = CatalogArtistCredit.guests(in: full)
            let others = (contributors ?? []).filter { $0.id != artist.id }
            func isGuest(_ other: Artist) -> Bool {
                other.role == "Featured" || named.contains { SongNormalization.text($0) == SongNormalization.text(other.name) }
            }
            let guests = others.isEmpty ? named.map(CatalogArtistCredit.init(name:)) : others.filter(isGuest).map(\.credit)
            return CatalogSong(
                id: "dz:\(id)", title: named.isEmpty ? full : SongNormalization.removingFeaturedArtistCredit(from: full),
                artists: CatalogArtistCredit.credits(main: [artist.credit] + others.filter { !isGuest($0) }.map(\.credit), guests: guests),
                length: duration.flatMap { $0 > 0 ? $0 : nil }, albumID: page?.id ?? album.map { "dz:\($0.id)" }, albumTitle: page?.title ?? album?.title,
                coverURL: page?.coverURL ?? Wire.picture(album?.cover_xl), date: page?.date ?? album?.release_date,
                isLive: page?.kind == .live || album.map { CatalogKind.isLive($0.title) } == true ? true : nil, isrc: AcousticIdentity.normalizedISRC(isrc)
            )
        }
    }

    struct ITunesAnswer: Decodable { let results: [ITunesItem] }

    struct ITunesItem: Decodable {
        let kind: String?
        let artistId: Int?
        let artistName: String?
        let trackId: Int?
        let trackName: String?
        let collectionName: String?
        let trackTimeMillis: Double?
        let releaseDate: String?

        /// nil unless somebody else's song names `guest` on it. Names and lengths only: covers come from where all of Shaudi's do.
        func song(withGuest guest: String) -> CatalogSong? {
            guard let trackId, let trackName, let artistName else { return nil }
            let main = ArtworkIdentityMatcher.primaryArtistParts(artistName), guests = CatalogArtistCredit.guests(in: trackName)
            guard main.first != guest, SongNormalization.text(artistName) != guest, main.contains(guest) || guests.contains(where: { SongNormalization.text($0) == guest }) else { return nil }
            return CatalogSong(
                id: "it:\(trackId)", title: guests.isEmpty ? trackName : SongNormalization.removingFeaturedArtistCredit(from: trackName),
                artists: CatalogArtistCredit.credits(main: [CatalogArtistCredit(name: artistName)], guests: guests.map(CatalogArtistCredit.init(name:))),
                length: trackTimeMillis.map { $0 / 1000 }, albumTitle: collectionName, date: releaseDate.map { String($0.prefix(10)) },
                isLive: collectionName.map(CatalogKind.isLive) == true ? true : nil
            )
        }
    }
}
