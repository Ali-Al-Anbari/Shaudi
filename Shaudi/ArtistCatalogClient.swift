//
//  ArtistCatalogClient.swift
//  Shaudi
//

import Foundation

// Artists and albums come from open data only: MusicBrainz (facts, CC0), the Cover Art Archive (covers), Wikidata and
// Wikimedia Commons (photographs, with their credits) and ListenBrainz (which album a recording belongs to). All of it may
// be kept on the device. No request here goes to YouTube.

nonisolated enum ArtistCatalogError: LocalizedError, Equatable {
    case offline, busy, unreadable

    var errorDescription: String? {
        switch self {
        case .offline: "Check your connection, then try again."
        case .busy: "The music catalog has a lot to do right now. Try again in a moment."
        case .unreadable: "The music catalog sent something Shaudi can’t read."
        }
    }
}

nonisolated struct ArtistCatalogClient: Sendable {
    typealias Load = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 2
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration)
    }()

    var load: Load = { try await session.data(for: $0) }
    /// MusicBrainz allows one request a second, shared with everything else in Shaudi that asks it.
    var limiter: MusicBrainzRequestRateLimiter? = .shared

    // MARK: Requests

    /// MusicBrainz refuses requests while its servers are busy, whoever asks; the same request a second later is answered.
    private func musicBrainz<Value: Decodable>(_ path: String, _ query: [String: String]) async throws -> Value {
        var components = URLComponents(string: "https://musicbrainz.org/ws/2/\(path)")!
        components.queryItems = (query.merging(["fmt": "json"]) { first, _ in first })
            .sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        return try await fetch(components.url!, attempts: 5) { try await limiter?.waitForPermit() }
    }

    private func fetch<Value: Decodable>(_ url: URL, attempts: Int, isUrgent: Bool = false, turn: () async throws -> Void = {}) async throws -> Value {
        var request = URLRequest(url: url)
        request.setValue(RecommendationProviderUserAgent.value, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // A song that is starting has the connection to itself.
        if !isUrgent { await RecommendationPlaybackActivity.waitUntilCalm(limit: .seconds(6)) }
        for attempt in 1...attempts {
            try await turn()
            let (data, response): (Data, URLResponse)
            do {
                (data, response) = try await load(request)
            } catch {
                try Task.checkCancellation()
                // The servers drop about one connection in three while it is being made; the next one holds.
                switch (error as? URLError)?.code {
                case .timedOut where attempt < 2: continue
                case .secureConnectionFailed where attempt < attempts, .networkConnectionLost where attempt < attempts:
                    try await Task.sleep(for: .milliseconds(500))
                    continue
                case .timedOut, .secureConnectionFailed, .networkConnectionLost: throw ArtistCatalogError.busy
                default: throw ArtistCatalogError.offline
                }
            }
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else { throw ArtistCatalogError.unreadable }
            if http.statusCode == 200 {
                guard let value = try? JSONDecoder().decode(Value.self, from: data) else { throw ArtistCatalogError.unreadable }
                return value
            }
            guard http.statusCode == 429 || http.statusCode >= 500, attempt < attempts else { throw ArtistCatalogError.busy }
            let wait = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 1
            try await Task.sleep(for: .seconds(min(max(wait, 0.5), 5)))
        }
        throw ArtistCatalogError.busy
    }

    // MARK: Artists

    /// Artists with exactly this name or alias, the best match first.
    func artists(named name: String) async throws -> [ArtistRef] {
        let found: Wire.ArtistSearch = try await musicBrainz("artist", ["query": "artist:\(Self.quoted(name)) OR alias:\(Self.quoted(name))", "limit": "15"])
        let key = SongNormalization.text(name)
        return found.artists
            .filter { ([$0.name] + ($0.aliases ?? []).map(\.name)).contains { SongNormalization.text($0) == key } }
            .map { ArtistRef(id: $0.id, name: $0.name, note: $0.note) }
    }

    // MARK: Albums

    /// Everything released under the artist's name. Bootlegs and promotional pressings stay out, as on MusicBrainz itself.
    func albums(of artist: UUID) async throws -> [CatalogAlbum] {
        var found: [CatalogAlbum] = []
        var total = Int.max, offset = 0
        // shortcut: 500 releases an artist, raise it when somebody misses one.
        while offset < min(total, 500) {
            let page: Wire.AlbumPage = try await musicBrainz("release-group", [
                "artist": artist.id, "inc": "artist-credits", "release-group-status": "website-default",
                "limit": "100", "offset": String(offset)
            ])
            guard !page.groups.isEmpty else { break }
            total = page.count
            offset += page.groups.count
            found += page.groups.map(\.album)
        }
        var seen = Set<UUID>()
        return found.filter { seen.insert($0.id).inserted }.sorted { ($0.date ?? "") > ($1.date ?? "") }
    }

    /// The album's editions with their songs in order. MusicBrainz limits a page by songs, so an album with many editions
    /// takes several; `total` says how many there are.
    func editions(of album: CatalogAlbum, offset: Int = 0) async throws -> (editions: [CatalogEdition], read: Int, total: Int) {
        let page: Wire.ReleasePage = try await musicBrainz("release", [
            "release-group": album.id.id, "status": "official", "inc": "recordings+artist-credits+media+release-groups", "limit": "25", "offset": String(offset)
        ])
        return (page.releases.compactMap { $0.edition(of: album) }, page.releases.count, page.count)
    }

    // MARK: Songs

    /// The artist's own songs that came out since `month` ("2026-06"), newest first.
    func recentSongs(of artist: ArtistRef, since month: String) async throws -> [CatalogSong] {
        let found: Wire.RecordingSearch = try await musicBrainz("recording", [
            "query": "arid:\(artist.id.id) AND status:official AND video:false AND firstreleasedate:[\(month) TO 2100]", "limit": "60"
        ])
        let today = Date.now.formatted(.iso8601.year().month().day())
        return Self.distinct(found.recordings.filter { !$0.isOnlyCollected }.compactMap(\.song).filter { $0.artists.first?.id == artist.id && ($0.date ?? "9") <= today })
            .sorted { ($0.date ?? "") > ($1.date ?? "") }
    }

    /// Other artists' songs with this artist as a guest.
    func appearances(of artist: ArtistRef) async throws -> [CatalogSong] {
        let guest = ["feat", "featuring", "ft", "with"].map { "artist:\(Self.quoted("\($0) \(artist.name)"))~4" }.joined(separator: " OR ")
        let found: Wire.RecordingSearch = try await musicBrainz("recording", [
            "query": "arid:\(artist.id.id) AND status:official AND video:false AND (\(guest))", "limit": "80"
        ])
        return Self.distinct(found.recordings.compactMap(\.song).filter { song in
            song.artists.first?.id != artist.id && song.artists.contains { $0.id == artist.id }
        })
    }

    /// Several takes, edits and masters of a song count once; live versions and remixes give way to the song itself.
    private static func distinct(_ songs: [CatalogSong]) -> [CatalogSong] {
        var seen = Set<String>()
        return songs.filter { ArtworkIdentityMatcher.versionFlags(of: $0.title).subtracting([.remaster]).isEmpty }
            .filter { seen.insert(GraphTitle.songKey(artist: $0.leadArtist, title: $0.title)).inserted }
    }

    /// Length, credits and album for recordings known by ID. Recordings ListenBrainz has not heard of are left out.
    func details(of recordings: [UUID], isUrgent: Bool = false) async throws -> [UUID: CatalogSong] {
        guard !recordings.isEmpty else { return [:] }
        let ids = recordings.map(\.id).joined(separator: ",")
        let found: [String: Wire.Heard] = try await fetch(
            URL(string: "https://api.listenbrainz.org/1/metadata/recording/?inc=artist+release&recording_mbids=\(ids)")!, attempts: 5, isUrgent: isUrgent
        )
        return Dictionary(uniqueKeysWithValues: found.compactMap { key, value in UUID(uuidString: key).map { ($0, value.song($0)) } })
    }

    // MARK: Photographs

    /// Free photographs for those of the artists that have one.
    func photos(of artists: [UUID]) async throws -> [UUID: ArtistPhoto] {
        guard !artists.isEmpty else { return [:] }
        let ids = artists.map { "\"\($0.id)\"" }.joined(separator: " ")
        var question = URLComponents(string: "https://query.wikidata.org/sparql")!
        question.queryItems = [
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "query", value: "SELECT ?m ?p WHERE { VALUES ?m { \(ids) } ?i wdt:P434 ?m ; wdt:P18 ?p }")
        ]
        let answer: Wire.Pictures = try await fetch(question.url!, attempts: 5)
        var artistsOfFile: [String: [UUID]] = [:]
        var taken = Set<UUID>()
        for row in answer.results.bindings {
            guard let id = UUID(uuidString: row.m.value), taken.insert(id).inserted,
                  let file = row.p.value.components(separatedBy: "Special:FilePath/").last?.removingPercentEncoding else { continue }
            artistsOfFile["File:" + file.replacingOccurrences(of: "_", with: " "), default: []].append(id)
        }
        guard !artistsOfFile.isEmpty else { return [:] }

        var files = URLComponents(string: "https://commons.wikimedia.org/w/api.php")!
        files.queryItems = [
            "action": "query", "format": "json", "formatversion": "2", "prop": "imageinfo", "iiprop": "url|extmetadata", "iiurlwidth": "960",
            "iiextmetadatafilter": "Artist|LicenseShortName", "titles": artistsOfFile.keys.sorted().joined(separator: "|")
        ].map { URLQueryItem(name: $0.key, value: $0.value) }
        let pages: Wire.Files = try await fetch(files.url!, attempts: 5)
        var photos: [UUID: ArtistPhoto] = [:]
        for page in pages.query.pages {
            guard let info = page.imageinfo?.first, let url = URL(string: info.thumburl ?? info.url) else { continue }
            let photo = ArtistPhoto(
                url: url, author: info.extmetadata?.artist?.value.flatMap(Self.plainText), license: info.extmetadata?.license?.value,
                page: info.descriptionurl.flatMap { URL(string: $0) }
            )
            for artist in artistsOfFile[page.title] ?? [] { photos[artist] = photo }
        }
        return photos
    }

    /// Commons writes an author as a scrap of HTML.
    static func plainText(_ html: String) -> String? {
        let text = MusicMetadataText.decoded(html.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression))
            .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        return text.isEmpty ? nil : String(text.prefix(80))
    }

    private static func quoted(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

private nonisolated extension UUID {
    var id: String { uuidString.lowercased() }
}

// MARK: - What the services send

private nonisolated enum Wire {
    struct ArtistSearch: Decodable { let artists: [Artist] }

    struct Artist: Decodable {
        struct Alias: Decodable { let name: String }
        struct Area: Decodable { let name: String }
        let id: UUID
        let name: String
        let disambiguation: String?
        let aliases: [Alias]?
        let type: String?
        let area: Area?

        var note: String? {
            if let disambiguation, !disambiguation.isEmpty { return disambiguation }
            let words = [type, area?.name].compactMap(\.self)
            return words.isEmpty ? nil : words.joined(separator: ", ")
        }
    }

    struct Credit: Decodable {
        struct Person: Decodable { let id: UUID; let name: String }
        let name: String?
        let joinphrase: String?
        let artist: Person

        /// As the release spells it, unless a foreign pressing wrote a Latin name in another script.
        var credit: CatalogArtistCredit {
            let isLatin = { (text: String) in text.contains { $0.isLetter && $0.isASCII } }
            let credited = name.flatMap { isLatin(artist.name) && !isLatin($0) ? nil : $0 }
            return CatalogArtistCredit(id: artist.id, name: credited ?? artist.name, join: joinphrase ?? "")
        }
    }

    struct AlbumPage: Decodable {
        let groups: [Album]
        let count: Int
        enum CodingKeys: String, CodingKey { case groups = "release-groups", count = "release-group-count" }
    }

    struct Album: Decodable {
        let id: UUID
        let title: String
        let primary: String?
        let secondary: [String]?
        let date: String?
        let credits: [Credit]?
        enum CodingKeys: String, CodingKey {
            case id, title, primary = "primary-type", secondary = "secondary-types", date = "first-release-date", credits = "artist-credit"
        }

        var isLive: Bool { secondary?.contains("Live") == true }

        var album: CatalogAlbum {
            CatalogAlbum(
                id: id, title: title, artists: credits?.map(\.credit) ?? [], kind: CatalogKind(primary: primary, secondary: secondary ?? []),
                type: primary, date: date.flatMap { $0.isEmpty ? nil : $0 }
            )
        }
    }

    struct ReleasePage: Decodable {
        let releases: [Release]
        let count: Int
        enum CodingKeys: String, CodingKey { case releases, count = "release-count" }
    }

    struct Release: Decodable {
        struct Medium: Decodable {
            let format: String?
            let tracks: [Entry]?
        }
        struct Entry: Decodable {
            let title: String
            let length: Double?
            let credits: [Credit]?
            let recording: Recording
            enum CodingKeys: String, CodingKey { case title, length, recording, credits = "artist-credit" }
        }
        let id: UUID
        let title: String
        let disambiguation: String?
        let date: String?
        let country: String?
        let media: [Medium]?
        let group: Album?
        enum CodingKeys: String, CodingKey { case id, title, disambiguation, date, country, media, group = "release-group" }

        /// Films on a bonus disc are not songs.
        func edition(of album: CatalogAlbum) -> CatalogEdition? {
            let discs: [[CatalogSong]] = (media ?? [])
                .filter { medium in !["DVD", "Blu-ray", "VHS", "LaserDisc"].contains { medium.format?.contains($0) == true } }
                .map { medium in
                    (medium.tracks ?? []).filter { $0.recording.video != true }.map { entry in
                        CatalogSong(
                            id: entry.recording.id, title: entry.title, artists: (entry.credits ?? entry.recording.credits ?? []).map(\.credit),
                            length: (entry.length ?? entry.recording.length).map { $0 / 1000 }, albumID: album.id, albumTitle: album.title,
                            date: album.date, isLive: album.kind == .live || group?.isLive == true ? true : nil
                        )
                    }
                }
                .filter { !$0.isEmpty }
            guard !discs.isEmpty else { return nil }
            return CatalogEdition(
                id: id, title: title, note: disambiguation.flatMap { $0.isEmpty ? nil : $0 }, date: date.flatMap { $0.isEmpty ? nil : $0 },
                country: country, discs: discs
            )
        }
    }

    struct RecordingSearch: Decodable { let recordings: [Recording] }

    struct Recording: Decodable {
        struct Release: Decodable {
            let group: Album?
            enum CodingKeys: String, CodingKey { case group = "release-group" }
        }
        let id: UUID
        let title: String
        let length: Double?
        let video: Bool?
        let credits: [Credit]?
        let date: String?
        let releases: [Release]?
        enum CodingKeys: String, CodingKey { case id, title, length, video, releases, credits = "artist-credit", date = "first-release-date" }

        /// A new collection makes an old song look new.
        var isOnlyCollected: Bool {
            let groups = (releases ?? []).compactMap(\.group)
            return !groups.isEmpty && groups.allSatisfy { $0.secondary?.contains("Compilation") == true }
        }

        /// Shown with the album it belongs to, before any compilation.
        var song: CatalogSong? {
            guard video != true, let credits, !credits.isEmpty else { return nil }
            let groups = (releases ?? []).compactMap(\.group)
            let album = groups.first { $0.primary == "Album" && ($0.secondary ?? []).isEmpty } ?? groups.first { ($0.secondary ?? []).isEmpty } ?? groups.first
            return CatalogSong(
                id: id, title: title, artists: credits.map(\.credit), length: length.map { $0 / 1000 }, albumID: album?.id, albumTitle: album?.title,
                date: date.flatMap { $0.isEmpty ? nil : $0 }, isLive: album?.isLive == true ? true : nil
            )
        }
    }

    /// ListenBrainz' record of a recording.
    struct Heard: Decodable {
        struct People: Decodable {
            struct Person: Decodable { let artist_mbid: UUID; let name: String; let join_phrase: String? }
            let artists: [Person]?
        }
        struct Recording: Decodable {
            struct Link: Decodable { let url: String? }
            let name: String?
            let length: Double?
            let rels: [Link]?
        }
        struct Release: Decodable { let name: String?; let release_group_mbid: UUID? }
        let artist: People?
        let recording: Recording?
        let release: Release?

        func song(_ id: UUID) -> CatalogSong {
            // Only YouTube Music: a plain YouTube link is often the film, with other sound around the song.
            let links = (recording?.rels ?? []).compactMap(\.url).filter { $0.contains("://music.youtube.com/watch") }
                .compactMap { URLComponents(string: $0)?.queryItems?.first { $0.name == "v" }?.value }
            return CatalogSong(
                id: id, title: recording?.name ?? "",
                artists: (artist?.artists ?? []).map { CatalogArtistCredit(id: $0.artist_mbid, name: $0.name, join: $0.join_phrase ?? "") },
                length: recording?.length.map { $0 / 1000 }, albumID: release?.release_group_mbid, albumTitle: release?.name,
                isLive: release?.name.map { ArtworkIdentityMatcher.versionFlags(of: $0).contains(.live) } == true ? true : nil,
                videoIDs: links.isEmpty ? nil : links
            )
        }
    }

    struct Pictures: Decodable {
        struct Results: Decodable { let bindings: [Row] }
        struct Row: Decodable { let m: Value; let p: Value }
        struct Value: Decodable { let value: String }
        let results: Results
    }

    struct Files: Decodable {
        struct Query: Decodable { let pages: [Page] }
        struct Page: Decodable { let title: String; let imageinfo: [Info]? }
        struct Info: Decodable { let url: String; let thumburl: String?; let descriptionurl: String?; let extmetadata: Facts? }
        struct Facts: Decodable {
            struct Fact: Decodable { let value: String? }
            let artist: Fact?
            let license: Fact?
            enum CodingKeys: String, CodingKey { case artist = "Artist", license = "LicenseShortName" }
        }
        let query: Query
    }
}
