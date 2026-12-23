import XCTest
@testable import Shaudi

/// Opt-in: a small cohort against the real catalogs and YouTube. Writes what it found to SHAUDI_LIVE_OUT for reading.
@MainActor
final class ArtistCatalogLiveTests: XCTestCase {
    private var lines: [String] = []

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHAUDI_LIVE_CATALOG"] == "1", "Opt-in live test; set SHAUDI_LIVE_CATALOG=1")
        await RecommendationBundleManager.shared.ensureBundledModel()
        await RecommendationGraphManager.shared.ensureBundledGraph()
    }

    private func finish(_ name: String) throws {
        if let folder = ProcessInfo.processInfo.environment["SHAUDI_LIVE_OUT"] {
            try lines.joined(separator: "\n").write(toFile: folder + "/" + name, atomically: true, encoding: .utf8)
        }
    }

    private func catalog() -> ArtistCatalog {
        ArtistCatalog(cache: ArtistCatalogCache(folder: .temporaryDirectory.appending(path: UUID().uuidString)))
    }

    private func artist(_ name: String, _ song: String?, in catalog: ArtistCatalog) async throws -> ArtistRef? {
        if case .found(let artist) = try await catalog.identify(ArtistCredit(name: name, song: song)) { return artist }
        return nil
    }

    func testCatalogCohort() async throws {
        let catalog = catalog()
        let clock = ContinuousClock()
        for (name, song) in [("The Weeknd", "Blinding Lights"), ("Radiohead", nil), ("Lil Peep", nil), ("Yung Bruh", nil), ("فيروز", nil),
                             ("Tame Impala", nil), ("Laufey", nil), ("Nirvana", nil), ("Phoenix", "1901")] as [(String, String?)] {
            let start = clock.now
            guard let artist = try await artist(name, song, in: catalog) else {
                let answer = try await catalog.identify(ArtistCredit(name: name, song: song))
                lines.append("\(name): \(answer)")
                continue
            }
            let identified = clock.now - start
            let popular = await catalog.popularSongs(of: artist)
            let similar = await catalog.similarArtists(to: artist)
            let offline = clock.now - start
            let albums = try await catalog.albums(of: artist)
            let whole = clock.now - start
            let photo = try? await catalog.photos(of: [artist])[artist.id]
            let kinds = CatalogKind.allCases.map { kind in "\(kind.rawValue) \(albums.count { $0.kind == kind })" }.joined(separator: ", ")
            lines.append("\(name) -> \(artist.name) \(artist.id) | identify \(identified) offline \(offline) albums \(whole) | \(kinds) | latest \(albums.first?.title ?? "-") \(albums.first?.date ?? "-") | popular \(popular.count): \(popular.prefix(5).map(\.title)) | similar \(similar.prefix(6).map(\.name)) | photo \(photo?.credit ?? "none")")
        }
        let peep = try await artist("The Weeknd", nil, in: catalog)!
        for (title, songs) in [("recent", try await catalog.recentSongs(of: peep)), ("guest", try await catalog.appearances(of: peep))] {
            lines.append("\(title) \(songs.count): " + songs.prefix(8).map { "\($0.title) - \($0.artistLine) (\($0.date ?? "?"), \($0.albumTitle ?? "?"))" }.joined(separator: " / "))
        }
        let albums = try await catalog.albums(of: peep)
        let hours = try XCTUnwrap(albums.first { $0.title == "After Hours" && $0.kind == .albums })
        let start = clock.now
        let editions = try await catalog.editions(of: hours)
        lines.append("After Hours \(clock.now - start) complete \(editions.isComplete): " + editions.editions.map { "\($0.title) \($0.note ?? "") \($0.songs.count)" }.joined(separator: " / "))
        lines.append("order: " + editions.editions[0].songs.map(\.title).joined(separator: ", "))
        try finish("catalog.txt")
        XCTAssertEqual(editions.editions[0].songs.first?.title, "Alone Again")
    }

    func testResolverCohort() async throws {
        let catalog = catalog()
        var songs: [CatalogSong] = []
        for (name, count) in [("The Weeknd", 5), ("Radiohead", 4), ("Lil Peep", 5), ("Fairuz", 3), ("Tame Impala", 3), ("Yung Bruh", 1)] {
            guard let artist = try await artist(name, nil, in: catalog) else { continue }
            let known = await catalog.popularSongs(of: artist, limit: 30)
            songs += try await catalog.detailed(stride(from: 0, to: known.count, by: max(1, known.count / count)).prefix(count).map { known[$0] })
        }
        let bruh = try await artist("Yung Bruh", nil, in: catalog)!
        for (artist, kind, count) in [(bruh, CatalogKind.albums, 4), (try await self.artist("Radiohead", nil, in: catalog)!, .live, 3)] {
            for album in try await catalog.albums(of: artist).reversed().filter({ $0.kind == kind }).prefix(3) {
                guard let edition = try await catalog.editions(of: album).editions.first else { lines.append("no track list: \(album.title)"); continue }
                songs += edition.songs.prefix(count)
                break
            }
        }
        let resolver = CatalogSongResolver()
        var found = 0
        for song in songs {
            let start = ContinuousClock.now
            do {
                let video = try await resolver.video(for: song)
                found += 1
                lines.append("OK \(song.artistLine) - \(song.title) [\(song.length ?? 0)\(song.isLive == true ? " live" : "")] => \(video.channel) - \(video.title) [\(video.duration ?? 0)] \(video.id) \(ContinuousClock.now - start)")
            } catch {
                lines.append("-- \(song.artistLine) - \(song.title) [\(song.length ?? 0)\(song.isLive == true ? " live" : "")] \(error)")
            }
            try await Task.sleep(for: .milliseconds(300))
        }
        lines.append("found \(found) of \(songs.count)")
        try finish("resolver.txt")
    }
}
