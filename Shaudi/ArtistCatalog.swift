//
//  ArtistCatalog.swift
//  Shaudi
//

import CryptoKit
import Foundation

/// Artists, albums and songs for the artist pages. Deezer names them and lists their work; what is on the device tells
/// artists apart, orders the similar ones, and stands in when there is no connection. Answers are kept on the device for a
/// limited time, and two pages asking for the same thing share one request.
actor ArtistCatalog {
    static let shared = ArtistCatalog()

    enum Identification: Codable, Equatable, Sendable {
        case found(ArtistRef)
        /// Several artists have this name and nothing says which one is meant.
        case several([ArtistRef])
        case unknown
    }

    struct Albums: Codable, Sendable {
        var albums: [CatalogAlbum]
        var isComplete: Bool
    }

    private let client: ArtistCatalogClient
    private let cache: ArtistCatalogCache
    private let bundle: @Sendable () async -> RecommendationBundle?
    private let graph: @Sendable () async -> RecommendationGraph?
    /// Covers and ISRCs that arrive anyway spare the rest of the app its own requests.
    private let harvest: @Sendable ([CatalogSong]) async -> Void
    private let isrc: @Sendable (String, String) async -> String?
    private var running: [String: Task<any Sendable, Error>] = [:]

    init(
        client: ArtistCatalogClient = ArtistCatalogClient(), cache: ArtistCatalogCache = ArtistCatalogCache(),
        bundle: @escaping @Sendable () async -> RecommendationBundle? = { await RecommendationBundleManager.shared.activeBundle() },
        graph: @escaping @Sendable () async -> RecommendationGraph? = { await RecommendationGraphManager.shared.activeGraph() },
        harvest: @escaping @Sendable ([CatalogSong]) async -> Void = { await OfficialArtworkResolver.shared.recordExternalDeezerMatches($0.compactMap(\.artworkMatch)) },
        isrc: @escaping @Sendable (String, String) async -> String? = { await OfficialArtworkResolver.shared.cachedISRC(artist: $0, title: $1) }
    ) {
        self.client = client
        self.cache = cache
        self.bundle = bundle
        self.graph = graph
        self.harvest = harvest
        self.isrc = isrc
    }

    // MARK: Who is it?

    /// A song by the artist settles which of several namesakes is meant. Without one, a name that belongs to somebody with
    /// far more fans than the others means them; otherwise the listener chooses.
    func identify(_ credit: ArtistCredit) async throws -> Identification {
        if let artist = credit.artist, artist.deezerID != nil { return .found(artist) }
        let name = SongNormalization.artist(credit.name)
        guard !SongNormalization.text(name).isEmpty else { return .unknown }
        let offline = await bundle()?.artists(named: name).map(\.ref) ?? []
        do {
            let key = "who \(SongNormalization.text(name))\u{1F}\(SongNormalization.text(credit.song ?? ""))"
            let answer = try await kept(key, days: 30) { [self] in try await look(for: name, song: credit.song, offline: offline) }
            // Somebody new may be listed tomorrow.
            if answer == .unknown { cache.remove(key) }
            return answer
        } catch {
            // Without a connection there is still what the device knows.
            guard !Task.isCancelled, let artist = offline.first else { throw error }
            return .found(credit.artist ?? artist)
        }
    }

    private func look(for name: String, song: String?, offline: [ArtistRef]) async throws -> Identification {
        // "Yung Bruh" is the Lil Tracy of other catalogs.
        let names = [name] + offline.prefix(1).map(\.name).filter { SongNormalization.text($0) != SongNormalization.text(name) }
        let keys = names.map(SongNormalization.text)
        if let song {
            let key = GraphTitle.key(song)
            func credited(in songs: [CatalogSong]) -> ArtistRef? {
                let artists = songs.filter { GraphTitle.key($0.title) == key }.flatMap(\.artists).compactMap(\.artist)
                return keys.lazy.compactMap { key in artists.first { SongNormalization.text($0.name) == key } }.first
            }
            if let code = await isrc(name, song), let same = try? await client.song(isrc: code), let artist = credited(in: [same]) { return .found(artist) }
            let songs = try await client.songs(artist: name, title: song)
            await harvest(songs)
            if let artist = credited(in: songs) { return .found(artist) }
        }
        for name in names {
            let all = try await client.artists(named: name)
            guard let best = all.first else { continue }
            return all.count == 1 || (best.fans ?? 0) >= 10 * max(all[1].fans ?? 0, 1) ? .found(best) : .several(all)
        }
        return .unknown
    }

    /// The one clearly best-known artist with this name, from the device alone.
    func wellKnown(_ name: String) async -> ArtistRef? {
        let all = await bundle()?.artists(named: name) ?? []
        guard let best = all.first, all.count == 1 || best.listeners >= 10 * max(all[1].listeners, 1) else { return nil }
        return best.ref
    }

    /// Everybody with this name, for choosing by hand.
    func namesakes(_ name: String) async throws -> [ArtistRef] {
        let client = client
        return try await kept("names " + SongNormalization.text(name), days: 30) { try await client.artists(named: name) }
    }

    /// The artist with their photograph.
    func profile(of artist: ArtistRef) async throws -> ArtistRef {
        guard artist.photo == nil, let id = artist.deezerID else { return artist }
        let client = client
        return try await kept("artist \(id)", days: 1) { try await client.artist(id) }
    }

    // MARK: Songs

    /// The artist's best-known songs, in Deezer's order. Without Deezer, the ones the device knows.
    func popularSongs(of artist: ArtistRef, limit: Int = 15) async throws -> [CatalogSong] {
        guard let id = artist.deezerID else { return await offlineSongs(of: artist, limit: limit) }
        let client = client, harvest = harvest
        do {
            let top: [CatalogSong] = try await kept("top \(limit) \(id)", days: 1) {
                let songs = try await client.top(of: id, limit: limit)
                await harvest(songs)
                return songs
            }
            return Self.popular(top, of: artist)
        } catch {
            let songs = await offlineSongs(of: artist, limit: limit)
            if songs.isEmpty { throw error }
            return songs
        }
    }

    private func offlineSongs(of artist: ArtistRef, limit: Int) async -> [CatalogSong] {
        var known = artist.mbid
        if known == nil {
            // A little-known namesake must not be given the songs of the famous one.
            let profile: ArtistRef? = artist.deezerID.flatMap { cache.value("artist \($0)", maximumAge: 30 * 86_400) }
            guard (artist.fans ?? profile?.fans ?? .max) >= 1_000 else { return [] }
            known = await wellKnown(artist.name)?.mbid
        }
        guard let mbid = known else { return [] }
        return (await graph()?.songs(ofArtist: mbid, limit: limit) ?? []).map {
            CatalogSong(id: "mb:" + $0.mbid, title: GraphTitle.display($0.title), artists: [CatalogArtistCredit(artist)])
        }
    }

    /// Each song once, in the version that was on a record of its own; then songs the artist is a guest on, then altered ones.
    static func popular(_ songs: [CatalogSong], of artist: ArtistRef) -> [CatalogSong] {
        func isAltered(_ song: CatalogSong) -> Bool {
            !ArtworkIdentityMatcher.versionFlags(of: song.title).isDisjoint(with: [.derivative, .live, .remix]) || song.isLive == true
        }
        var order: [String] = [], versions: [String: [CatalogSong]] = [:]
        for song in songs {
            let key = GraphTitle.key(CatalogSong.plain(song.title))
            if versions[key] == nil { order.append(key) }
            versions[key, default: []].append(song)
        }
        let distinct = order.compactMap { key in
            let all = versions[key]!
            return all.first { !isAltered($0) && !ArtworkIdentityMatcher.isCompilationAlbum($0.albumTitle) } ?? all.first { !isAltered($0) } ?? all.first
        }
        let altered = distinct.filter(isAltered), plain = distinct.filter { !isAltered($0) }
        let own = plain.filter { $0.artists.first?.artist?.id == artist.id }
        return own + plain.filter { $0.artists.first?.artist?.id != artist.id } + altered
    }

    /// The same song with its length, for one known only by its title. The song that is starting waits for the answer.
    func detailed(_ song: CatalogSong) async throws -> CatalogSong {
        guard song.length == nil else { return song }
        let client = client
        return try await kept("song \(song.id)", days: 30) {
            let key = GraphTitle.key(song.title)
            let isAltered = !ArtworkIdentityMatcher.versionFlags(of: song.title).isEmpty
            var found: [CatalogSong]
            if let id = song.albumID, song.id.hasPrefix("single:") {
                let album = CatalogAlbum(id: id, title: song.albumTitle ?? song.title, artists: song.artists, kind: .singles, date: song.date, coverURL: song.coverURL)
                found = try await client.songs(on: album, isUrgent: true).flatMap(\.self)
            } else {
                let lead = SongNormalization.text(song.leadArtist)
                found = try await client.songs(artist: song.leadArtist, title: song.title, isUrgent: true).filter { song in song.artists.contains { SongNormalization.text($0.name) == lead } }
            }
            found = found.filter { GraphTitle.key($0.title) == key && ArtworkIdentityMatcher.versionFlags(of: $0.title).subtracting([.remaster]).isEmpty != isAltered }
            guard let same = found.first else { throw ArtistCatalogError.missing }
            return CatalogSong(
                id: song.id, title: same.title, artists: same.artists, length: same.length, albumID: song.albumID ?? same.albumID, albumTitle: song.albumTitle ?? same.albumTitle,
                coverURL: song.coverURL ?? same.coverURL, date: song.date ?? same.date, isLive: same.isLive, isrc: same.isrc
            )
        }
    }

    /// Songs of others with this artist on them. `known` are the artist's own songs, which tell them from a namesake.
    func appearances(of artist: ArtistRef, known: [CatalogSong]) async throws -> [CatalogSong] {
        let client = client, titles = Set(known.filter { $0.artists.first?.artist?.id == artist.id }.map { GraphTitle.key($0.title) })
        return try await kept("guest \(artist.id)", days: 7) { try await client.appearances(of: artist.name, known: titles) }
    }

    // MARK: Albums

    /// The artist's records, one entry for each. `all` reads past the first hundred releases.
    func albums(of artist: ArtistRef, all: Bool = false) async throws -> Albums {
        let client = client
        let first = try await kept("albums \(artist.id)", days: 7) {
            let page = try await client.albums(of: artist, offset: 0)
            return Albums(albums: page.albums, isComplete: page.albums.count >= page.total)
        }
        guard all, !first.isComplete else { return Albums(albums: CatalogAlbum.grouped(first.albums), isComplete: first.isComplete) }
        let whole = try await kept("albums all \(artist.id)", days: 7) {
            var albums = first.albums, offset = 100, total = Int.max
            // shortcut: 1,000 releases an artist; more only compilers of samplers have.
            while offset < min(total, 1_000) {
                let page = try await client.albums(of: artist, offset: offset)
                albums += page.albums
                total = page.total
                offset += 100
            }
            return Albums(albums: albums, isComplete: true)
        }
        return Albums(albums: CatalogAlbum.grouped(whole.albums), isComplete: true)
    }

    /// The album's editions, the plain one first. An album opened from a song finds the others among the kept records of its artist.
    func editions(of album: CatalogAlbum) async -> [CatalogAlbum] {
        if !album.editions.isEmpty { return album.editions }
        if let artist = album.artists.first?.artist {
            for key in ["albums all \(artist.id)", "albums \(artist.id)"] {
                let known: Albums? = cache.value(key, maximumAge: 30 * 86_400)
                if let same = CatalogAlbum.grouped(known?.albums ?? []).first(where: { $0.id == album.id || $0.editions.contains { $0.id == album.id } }) {
                    return same.editions.isEmpty ? [same] : same.editions
                }
            }
        }
        return [album]
    }

    /// The album's songs in order, disc by disc.
    func songs(on album: CatalogAlbum) async throws -> [[CatalogSong]] {
        let client = client, harvest = harvest
        return try await kept("album \(album.id)", days: 7) {
            let discs = try await client.songs(on: album)
            await harvest(discs.flatMap(\.self))
            return discs
        }
    }

    // MARK: Similar artists

    /// Deezer's related artists, reordered by how much their listeners overlap on the device and whom the listener has in
    /// their Library. Without Deezer, or on Low Data Mode, the closest ones the device knows.
    func similarArtists(to artist: ArtistRef, songs: [CatalogSong], liked: Set<String> = [], count: Int = 16) async -> [ArtistRef] {
        let bundle = await bundle()
        let own = await twin(of: artist, songs: songs)
        if let id = artist.deezerID, !RecommendationNetworkConditions.current.isConstrained {
            let client = client
            let related: [ArtistRef] = (try? await kept("related \(id)", days: 7) { try await client.related(to: id) }) ?? []
            if related.count >= 4 {
                let vector = own.flatMap { row in bundle?.unitVector(row: row) }
                let overlap = related.map { other in
                    vector.flatMap { vector in bundle?.artist(name: other.name).flatMap { $0.isCollaborative ? bundle?.unitVector(row: $0.row) : nil }.map { zip(vector, $0).reduce(0) { $0 + Double($1.0 * $1.1) } } }
                }
                return Self.fused(related, overlap: overlap, liked: liked)
            }
        }
        guard let bundle, let own else { return [] }
        var names: Set<String> = [SongNormalization.text(artist.name), SongNormalization.text(bundle.artist(row: own)?.name ?? "")]
        var similar: [ArtistRef] = []
        for near in bundle.nearest(to: bundle.unitVector(row: own), count: 80, excluding: [own]) {
            guard similar.count < count else { break }
            guard let (ref, listeners) = bundle.ref(row: near.row), listeners >= 50, !ref.name.contains(/(?i)\btribute\b|\bkaraoke\b|\bcover(?:s| band)\b/),
                  names.insert(SongNormalization.text(ref.name)).inserted else { continue }
            similar.append(ref)
        }
        return similar
    }

    /// 0.55 Deezer's order, 0.35 shared listeners, 0.10 the listener's own taste. Whom the device does not know counts as average.
    static func fused(_ related: [ArtistRef], overlap: [Double?], liked: Set<String>) -> [ArtistRef] {
        let known = overlap.compactMap(\.self), low = known.min() ?? 0, range = (known.max() ?? 0) - low
        return related.enumerated().map { place, artist in
            let shared = overlap[place].map { range > 0 ? ($0 - low) / range : 0.5 } ?? 0.5
            return (artist, 0.55 * (1 - Double(place) / Double(related.count)) + 0.35 * shared + (liked.contains(SongNormalization.text(artist.name)) ? 0.10 : 0))
        }
        .sorted { $0.1 > $1.1 }.map(\.0)
    }

    /// The same artist in the catalog on the device: one of that name with at least one of these songs.
    private func twin(of artist: ArtistRef, songs: [CatalogSong]) async -> Int? {
        guard let bundle = await bundle() else { return nil }
        let row: (UUID) -> Int? = { mbid in bundle.artist(mbid: mbid).flatMap { $0.isCollaborative ? $0.row : nil } }
        if let mbid = artist.mbid { return row(mbid) }
        let titles = Set(songs.map { GraphTitle.key($0.title) }), graph = await graph()
        return bundle.artists(named: artist.name).lazy.compactMap(\.ref.mbid)
            .first { mbid in graph?.songs(ofArtist: mbid, limit: 60).contains { titles.contains(GraphTitle.key($0.title)) } == true }
            .flatMap(row)
    }

    // MARK: Keeping

    /// From the device while it is fresh, else asked for; if that fails, an old answer is better than none.
    private func kept<Value: Codable & Sendable>(_ key: String, days: Double, _ ask: @escaping @Sendable () async throws -> Value) async throws -> Value {
        if let value: Value = cache.value(key, maximumAge: days * 86_400) { return value }
        let task: Task<any Sendable, Error>
        if let same = running[key] {
            task = same
        } else {
            // Not stopped when a page closes: the answer is nearly here and is kept for the next visit.
            task = Task { try await ask() }
            running[key] = task
        }
        do {
            guard let value = try await task.value as? Value else { throw ArtistCatalogError.unreadable }
            if running[key] == task {
                running[key] = nil
                cache.store(value, key)
            }
            return value
        } catch {
            if running[key] == task { running[key] = nil }
            if let old: Value = cache.value(key, maximumAge: 30 * 86_400) { return old }
            throw error
        }
    }
}

private nonisolated extension CatalogSong {
    /// Its cover and ISRC, as the rest of the app keeps them.
    var artworkMatch: (artist: String, title: String, match: OfficialArtworkMatch)? {
        guard let coverURL else { return nil }
        return (leadArtist, title, OfficialArtworkMatch(
            artworkURL: OfficialArtworkService.thumbnailVariantURL(for: coverURL), largeArtworkURL: coverURL, provider: .deezer, isrc: isrc,
            matchedArtist: leadArtist, matchedTitle: title, albumTitle: albumTitle, score: 90
        ))
    }
}

/// One small file for each answer, in the folder the system empties when space runs out. Not part of a device backup.
/// Nothing stays longer than `maximumDays`.
nonisolated struct ArtistCatalogCache: Sendable {
    var folder = URL.cachesDirectory.appending(path: "ArtistCatalog", directoryHint: .isDirectory)
    var maximumFiles = 400
    var maximumBytes = 4_000_000
    var maximumDays = 30.0

    private func file(_ key: String) -> URL {
        folder.appending(path: SHA256.hash(data: Data(key.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined() + ".json")
    }

    func value<Value: Decodable>(_ key: String, maximumAge: TimeInterval) -> Value? {
        let file = file(key)
        guard let written = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              Date.now.timeIntervalSince(written) < maximumAge, let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(Value.self, from: data)
    }

    func remove(_ key: String) { try? FileManager.default.removeItem(at: file(key)) }

    func store(_ value: some Encodable, _ key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(to: file(key), options: .atomic)
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys)) else { return }
        let oldest = Date.now.addingTimeInterval(-maximumDays * 86_400)
        var count = 0, bytes = 0
        let dated = files.map { file in (file, try? file.resourceValues(forKeys: keys)) }
        for (file, values) in dated.sorted(by: { ($0.1?.contentModificationDate ?? .distantPast) > ($1.1?.contentModificationDate ?? .distantPast) }) {
            count += 1
            bytes += values?.fileSize ?? 0
            if count > maximumFiles || bytes > maximumBytes || (values?.contentModificationDate ?? .distantPast) < oldest { try? FileManager.default.removeItem(at: file) }
        }
    }
}
