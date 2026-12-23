//
//  ArtistCatalog.swift
//  Shaudi
//

import CryptoKit
import Foundation

/// Artists, albums and songs for the artist pages: first what is on the device, then what the open catalogs add. Answers
/// are kept on the device, and two pages asking for the same thing share one request.
actor ArtistCatalog {
    static let shared = ArtistCatalog()

    enum Identification: Equatable, Sendable {
        case found(ArtistRef)
        /// Several artists have this name and nothing says which one is meant.
        case several([ArtistRef])
        case unknown
    }

    private let client: ArtistCatalogClient
    private let cache: ArtistCatalogCache
    private let bundle: @Sendable () async -> RecommendationBundle?
    private let graph: @Sendable () async -> RecommendationGraph?
    private let recordings: MusicBrainzRecommendationService?
    private var running: [String: Task<any Sendable, Error>] = [:]

    init(
        client: ArtistCatalogClient = ArtistCatalogClient(), cache: ArtistCatalogCache = ArtistCatalogCache(),
        bundle: @escaping @Sendable () async -> RecommendationBundle? = { await RecommendationBundleManager.shared.activeBundle() },
        graph: @escaping @Sendable () async -> RecommendationGraph? = { await RecommendationGraphManager.shared.activeGraph() },
        recordings: MusicBrainzRecommendationService? = MusicBrainzRecommendationService()
    ) {
        self.client = client
        self.cache = cache
        self.bundle = bundle
        self.graph = graph
        self.recordings = recordings
    }

    // MARK: Who is it?

    /// A song by the artist settles which of several namesakes is meant. Without one, a name that belongs to somebody far
    /// better known than the others means them; otherwise the listener chooses.
    func identify(_ credit: ArtistCredit) async throws -> Identification {
        if let artist = credit.artist { return .found(artist) }
        let name = SongNormalization.artist(credit.name)
        guard !SongNormalization.text(name).isEmpty else { return .unknown }
        let offline = await bundle()?.artists(named: name) ?? []

        if let song = credit.song, let graph = await graph(),
           let row = graph.row(artistNames: [name] + offline.map(\.ref.name), title: song),
           let hit = graph.hydrate(rows: [row]).first, let id = UUID(uuidString: hit.artistMBID) {
            return .found(ArtistRef(id: id, name: hit.artist))
        }
        // The song is not among the well-known ones, so its artist may be a lesser-known namesake.
        if let song = credit.song, let hit = try? await recordings?.recording(artist: name, title: song) {
            return .found(offline.first { $0.ref.id == hit.artistMBID }?.ref ?? ArtistRef(id: hit.artistMBID, name: name))
        }
        if let best = offline.first, offline.count == 1 || best.listeners >= 10 * max(offline[1].listeners, 1) { return .found(best.ref) }
        let all = try await namesakes(name)
        if all.isEmpty { return offline.isEmpty ? .unknown : .several(offline.map(\.ref)) }
        return all.count == 1 ? .found(all[0]) : .several(all)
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

    // MARK: On the device

    /// The artist's best-known songs. At once, without a request; only their lengths and covers are looked up later.
    func popularSongs(of artist: ArtistRef, limit: Int = 50) async -> [CatalogSong] {
        (await graph()?.songs(ofArtist: artist.id, limit: limit) ?? []).compactMap { song in
            UUID(uuidString: song.mbid).map {
                CatalogSong(id: $0, title: GraphTitle.display(song.title), artists: [CatalogArtistCredit(id: artist.id, name: song.artist, join: "")])
            }
        }
    }

    /// Artists whose listeners overlap with this one's. Whoever the listener keeps out of suggestions stays out here too.
    func similarArtists(to artist: ArtistRef, count: Int = 12, excluding isExcluded: @Sendable (String) -> Bool = { _ in false }) async -> [ArtistRef] {
        guard let bundle = await bundle(), let own = bundle.artist(mbid: artist.id), own.isCollaborative else { return [] }
        var names: Set<String> = [SongNormalization.text(artist.name), SongNormalization.text(own.name)]
        var similar: [ArtistRef] = []
        for near in bundle.nearest(to: bundle.unitVector(row: own.row), count: 80, excluding: [own.row]) {
            guard similar.count < count else { break }
            guard let (ref, listeners) = bundle.ref(row: near.row), listeners >= 150,
                  names.insert(SongNormalization.text(ref.name)).inserted, !isExcluded(ref.name) else { continue }
            similar.append(ref)
        }
        return similar
    }

    // MARK: From the catalogs

    func albums(of artist: ArtistRef) async throws -> [CatalogAlbum] {
        let client = client
        return try await kept("albums \(artist.id)", days: 3) { try await client.albums(of: artist.id) }
    }

    func recentSongs(of artist: ArtistRef, now: Date = .now) async throws -> [CatalogSong] {
        let client = client
        let since = String(Calendar.current.date(byAdding: .month, value: -18, to: now)!.formatted(.iso8601.year().month().day()).prefix(7))
        return try await kept("recent \(artist.id)", days: 1) { try await client.recentSongs(of: artist, since: since) }
    }

    func appearances(of artist: ArtistRef) async throws -> [CatalogSong] {
        let client = client
        return try await kept("guest \(artist.id)", days: 7) { try await client.appearances(of: artist) }
    }

    /// The same songs with length, credits and album. A song nothing more is known about stays as it was. `isUrgent` when
    /// the song that is starting waits for the answer.
    func detailed(_ songs: [CatalogSong], isUrgent: Bool = false) async throws -> [CatalogSong] {
        let client = client, ids = songs.map(\.id)
        let found = try await kept("songs " + ids.map(\.uuidString).joined(), days: 30) { try await client.details(of: ids, isUrgent: isUrgent) }
        return songs.map { song in
            guard let more = found[song.id] else { return song }
            return CatalogSong(
                id: song.id, title: song.title, artists: more.artists.isEmpty ? song.artists : more.artists, length: more.length ?? song.length,
                albumID: more.albumID ?? song.albumID, albumTitle: more.albumTitle ?? song.albumTitle, date: song.date, isLive: more.isLive ?? song.isLive, videoIDs: more.videoIDs
            )
        }
    }

    func photos(of artists: [ArtistRef]) async throws -> [UUID: ArtistPhoto] {
        let client = client, ids = artists.map(\.id)
        return try await kept("photos " + ids.map(\.uuidString).joined(), days: 30) { try await client.photos(of: ids) }
    }

    /// The album's different track lists, the usual one first. `all` also reads the editions beyond the first page.
    func editions(of album: CatalogAlbum, all: Bool = false) async throws -> (editions: [CatalogEdition], isComplete: Bool) {
        struct Found: Codable, Sendable { let editions: [CatalogEdition]; let isComplete: Bool }
        let client = client
        let first = try await kept("album \(album.id)", days: 30) {
            let page = try await client.editions(of: album)
            return Found(editions: Self.distinct(page.editions), isComplete: page.read >= page.total)
        }
        guard all, !first.isComplete else { return (first.editions, first.isComplete) }
        let whole = try await kept("album all \(album.id)", days: 30) {
            var editions = first.editions
            var offset = 0, total = Int.max
            // shortcut: 250 pressings an album, enough for all but the most reissued records.
            while offset < min(total, 250) {
                let page = try await client.editions(of: album, offset: offset)
                guard page.read > 0 else { break }
                offset += page.read
                total = page.total
                editions += page.editions
            }
            return Found(editions: Self.distinct(editions, first: first.editions.first?.id), isComplete: true)
        }
        return (whole.editions, true)
    }

    /// Pressings with the same songs are one edition. The usual one is the track list most pressings share; between equals,
    /// the plain one and then the earliest.
    static func distinct(_ editions: [CatalogEdition], first: UUID? = nil) -> [CatalogEdition] {
        var groups: [String: [CatalogEdition]] = [:]
        var order: [String] = []
        for edition in editions {
            let key = edition.songs.map { GraphTitle.key($0.title) }.joined(separator: "\u{1F}")
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(edition)
        }
        let kept = order.compactMap { key -> (edition: CatalogEdition, pressings: Int)? in
            let same = groups[key]!
            // Two LPs hold what one CD does; the division means nothing to somebody who streams.
            let best = same.min { ($0.discs.count, $0.note == nil ? 0 : 1, $0.date ?? "9") < ($1.discs.count, $1.note == nil ? 0 : 1, $1.date ?? "9") }
            return best.map { ($0, same.count) }
        }
        let usual = kept.first { $0.edition.id == first }?.edition ?? kept.max { a, b in
            (a.pressings, a.edition.note == nil ? 1 : 0, b.edition.date ?? "9") < (b.pressings, b.edition.note == nil ? 1 : 0, a.edition.date ?? "9")
        }?.edition
        return [usual].compactMap(\.self) + kept.map(\.edition).filter { $0.id != usual?.id }.sorted { ($0.date ?? "9") < ($1.date ?? "9") }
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
            if let old: Value = cache.value(key, maximumAge: .infinity) { return old }
            throw error
        }
    }
}

/// One small file for each answer, in the folder the system empties when space runs out. Not part of a device backup.
nonisolated struct ArtistCatalogCache: Sendable {
    var folder = URL.cachesDirectory.appending(path: "ArtistCatalog", directoryHint: .isDirectory)
    var maximumFiles = 400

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
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]),
              files.count > maximumFiles else { return }
        let dated = files.map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
        for old in dated.sorted(by: { $0.1 < $1.1 }).prefix(files.count - maximumFiles * 3 / 4) { try? FileManager.default.removeItem(at: old.0) }
    }
}
