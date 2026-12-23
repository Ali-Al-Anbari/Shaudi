import XCTest
@testable import Shaudi

/// Opt-in: Gemini's cohorts against the real Deezer, iTunes and YouTube. Writes what it found to SHAUDI_LIVE_OUT for reading.
@MainActor
final class ArtistCatalogLiveTests: XCTestCase {
    private var lines: [String] = []
    private let clock = ContinuousClock()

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

    /// Counts requests and bytes; everything is asked for anew.
    private func catalog(_ traffic: Traffic = Traffic()) -> ArtistCatalog {
        ArtistCatalog(
            client: ArtistCatalogClient(load: { request in
                let start = ContinuousClock.now
                let answer = try await URLSession.shared.data(for: request)
                traffic.add(answer.0.count, ContinuousClock.now - start)
                return answer
            }),
            cache: ArtistCatalogCache(folder: .temporaryDirectory.appending(path: UUID().uuidString)), harvest: { _ in }, isrc: { _, _ in nil }
        )
    }

    private func milliseconds(_ duration: Duration) -> Int { Int(duration / .milliseconds(1)) }

    func testCatalogCohort() async throws {
        let cohort: [(String, String, Int?)] = [
            ("The Weeknd", "Blinding Lights", 4050205), ("Lil Peep", "Star Shopping", 11420468), ("Yung Bruh", "White Tee", 503394), ("Tame Impala", "The Less I Know The Better", 134790),
            ("Radiohead", "Creep", 399), ("AC/DC", "Back in Black", 115), ("Frank Ocean", "Nights", 1350335), ("MF DOOM", "Rapp Snitch Knishes", 2857), ("Genesis", "Invisible Touch", 3037),
            ("Future", "Mask Off", 165930), ("Pink Floyd", "Time", 860), ("Billie Eilish", "BIRDS OF A FEATHER", nil), ("Nujabes", "Feather", nil), ("SOPHIE", "Immaterial", 6478881),
            ("Aphex Twin", "Windowlicker", nil)
        ]
        var right = 0, opened: [Int] = [], identified: [Int] = []
        let whole = Traffic()
        for (name, song, id) in cohort {
            for song in [song, nil] {
                let traffic = Traffic(), catalog = catalog(traffic)
                var start = clock.now
                guard case .found(let artist) = try await catalog.identify(ArtistCredit(name: name, song: song)) else { lines.append("?? \(name) \(song ?? "")"); continue }
                identified.append(milliseconds(clock.now - start))
                let isRight = id == nil || artist.deezerID == id
                if isRight { right += 1 }
                guard song != nil else { lines.append("   \(name) by name alone \(isRight ? "right" : "WRONG \(artist)")"); whole.add(traffic); continue }
                let before = traffic.sizes
                start = clock.now
                let page = ArtistPageModel(artist: artist, catalog: catalog)
                await page.load()
                opened.append(milliseconds(clock.now - start))
                let after = traffic.sizes
                await page.loadSimilar()
                let kinds = CatalogKind.allCases.map { kind in "\(kind.rawValue) \(page.albums(kind).count)" }.joined(separator: ", ")
                lines.append("\(isRight ? "OK" : "WRONG") \(name) \(artist.id) page \(opened.last!) ms, \(after.count - before.count) requests, \((after.reduce(0, +) - before.reduce(0, +)) / 1000) KB | photo \(page.artist.photo != nil) | \(kinds), whole \(page.hasAllAlbums) | latest \(page.latest?.title ?? "-") \(page.latest?.date ?? "-") | recent \(page.recent.prefix(3).map(\.title)) | popular \(page.popular.count) \(page.popular.prefix(5).map(\.title)) | similar \(page.similar.prefix(6).map(\.name))")
                whole.add(traffic)
            }
        }
        lines.append("right \(right) of \(cohort.count * 2), requests \(whole.sizes.count), answer p50 \(whole.times.sorted()[whole.times.count / 2]) ms, page p50 \(opened.sorted()[opened.count / 2]) ms, identify p50 \(identified.sorted()[identified.count / 2]) ms")
        try finish("catalog.txt")
        XCTAssertEqual(right, cohort.count * 2)
    }

    func testAlbumsAndAppearances() async throws {
        let catalog = catalog()
        for (name, title) in [("The Weeknd", "After Hours"), ("Pink Floyd", "The Wall"), ("Genesis", "Duke")] {
            guard case .found(let artist) = try await catalog.identify(ArtistCredit(name: name)) else { return XCTFail(name) }
            let albums = try await catalog.albums(of: artist).albums
            let album = try XCTUnwrap(albums.first { $0.baseTitle == title && $0.kind == .albums })
            for edition in await catalog.editions(of: album) {
                let start = clock.now
                let discs = try await catalog.songs(on: edition)
                lines.append("\(edition.title) [\(edition.edition ?? "original")] \(edition.date ?? "-") discs \(discs.map(\.count)) \(milliseconds(clock.now - start)) ms, with length \(discs.flatMap(\.self).count { $0.length != nil }), with ISRC \(discs.flatMap(\.self).count { $0.isrc != nil }): \(discs[0].prefix(4).map(\.title))")
            }
        }
        for name in ["Frank Ocean", "The Weeknd", "Kendrick Lamar", "SOPHIE"] {
            guard case .found(let artist) = try await catalog.identify(ArtistCredit(name: name)) else { return XCTFail(name) }
            let page = ArtistPageModel(artist: artist, catalog: catalog)
            await page.load()
            await page.loadAppearances()
            lines.append("\(name) guest \(page.appearances.count): " + page.appearances.prefix(8).map { "\($0.title) - \($0.artistLine)" }.joined(separator: " / "))
        }
        try finish("albums.txt")
    }

    /// A station from an artist's page: real seeds, real playback (muted), a queue, and nobody the listener keeps out.
    func testArtistRadio() async throws {
        let catalog = catalog()
        let graph = await RecommendationGraphManager.shared.activeGraph()
        for name in ["The Weeknd", "Genesis", "Yung Bruh", "Future", "Nujabes"] {
            guard case .found(let artist) = try await catalog.identify(ArtistCredit(name: name)) else { return XCTFail(name) }
            let seeds = CatalogActions.radioSeeds(of: artist, in: try await catalog.popularSongs(of: artist), excluded: RecommendationFeedbackSnapshot()).prefix(5)
            let known = seeds.count { graph?.row(artistNames: [$0.leadArtist], title: CatalogSong.plain($0.title)) != nil }
            lines.append("\(name) seeds, \(known) of \(seeds.count) known offline: \(seeds.map { "\($0.leadArtist) - \(CatalogSong.plain($0.title))" })")
        }

        guard case .found(let artist) = try await catalog.identify(ArtistCredit(name: "Radiohead")) else { return XCTFail("Radiohead") }
        let songs = try await catalog.popularSongs(of: artist)
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString), feedback = RecommendationFeedbackStore.shared
        defer { feedback.clearAll() }
        var others: [String] = []
        for round in 1...2 {
            let store = RadioStationStore(fileURL: folder.appending(path: "\(round).json"), userDefaults: UserDefaults(suiteName: UUID().uuidString)!)
            let manager = PlaybackManager()
            store.connect(to: manager)
            let start = clock.now
            try await CatalogActions.startRadio(of: artist, songs: songs, playback: manager, store: store)
            let deadline = clock.now + .seconds(40)
            var played: Int?
            while clock.now < deadline, played == nil || manager.upcomingQueueTracks.count < 5 {
                manager.currentPlayerForTesting?.isMuted = true
                if played == nil, manager.currentPlayerForTesting?.timeControlStatus == .playing { played = milliseconds(clock.now - start) }
                try await Task.sleep(for: .milliseconds(50))
            }
            let queued = manager.upcomingQueueTracks.map { $0.displayArtist ?? "" }
            lines.append("round \(round): seeds \(store.stations.first?.seeds.map(\.title) ?? []), plays \(manager.currentPlayableTrack?.title ?? "-") after \(played ?? -1) ms, next \(manager.upcomingQueueTracks.map { "\($0.displayArtist ?? "") - \($0.displayTitle)" })")
            XCTAssertNotNil(played)
            XCTAssertGreaterThanOrEqual(queued.count, 3)
            XCTAssertEqual(store.stations.count, 1)
            if round == 1 {
                others = Array(Set(queued.map { RecommendationEngine.leadArtist($0) }.filter { SongNormalization.text($0) != "radiohead" }))
                others.forEach { feedback.record(.dontRecommendArtist, identity: SongIdentity(artist: $0, title: "")) }
                lines.append("excluded: \(others)")
            } else {
                XCTAssertFalse(others.isEmpty)
                XCTAssertTrue(queued.allSatisfy { !feedback.snapshot.isArtistExcluded($0) }, "\(queued)")
            }
            manager.stop()
        }
        try finish("radio.txt")
    }

    /// Gemini's 22 songs with its expected lengths, then songs as the pages hand them to the resolver.
    func testResolverCohort() async throws {
        var songs = [
            ("The Weeknd", "Blinding Lights", 200), ("The Weeknd", "After Hours", 361), ("The Weeknd", "Creepin'", 221), ("Lil Peep", "Star Shopping", 142), ("Lil Peep", "Witchblades", 150),
            ("Lil Peep", "Hellboy", 177), ("Yung Bruh", "White Tee", 132), ("Yung Bruh", "Vintage LSD", 155), ("Tame Impala", "Let It Happen", 467), ("Tame Impala", "The Less I Know The Better", 216),
            ("Radiohead", "Paranoid Android", 387), ("Radiohead", "Weird Fishes/Arpeggi", 318), ("AC/DC", "Back in Black", 255), ("AC/DC", "Thunderstruck", 292), ("Pink Floyd", "Time", 413),
            ("Frank Ocean", "Nights", 307), ("Frank Ocean", "Novacane", 302), ("Frank Ocean", "Rushes", 206), ("MF DOOM", "Rapp Snitch Knishes", 172), ("SOPHIE", "Immaterial", 232),
            ("Nujabes", "Aruarian Dance", 250), ("Genesis", "Land of Confusion", 285)
        ].map { CatalogSong(id: "test:\($0.1)", title: $0.1, artists: [CatalogArtistCredit(name: $0.0)], length: TimeInterval($0.2)) }
        let given = songs.count, catalog = catalog()
        for name in ["Yung Bruh", "Fairuz", "Genesis", "Pink Floyd", "Lil Tracy", "Kam"] {
            guard case .found(let artist) = try await catalog.identify(ArtistCredit(name: name)) else { lines.append("?? \(name)"); continue }
            songs += try await catalog.popularSongs(of: artist).prefix(4)
            if name == "Genesis" || name == "Pink Floyd", let live = try await catalog.albums(of: artist).albums.last(where: { $0.kind == .live }) {
                songs += try await catalog.songs(on: live).flatMap(\.self).prefix(3)
            }
        }
        // Without a memory from earlier runs.
        try? FileManager.default.removeItem(at: .cachesDirectory.appending(path: "CatalogVideos"))
        let resolver = CatalogSongResolver()
        var found = [0, 0], times: [Int] = []
        for (index, song) in songs.enumerated() {
            let start = clock.now, what = "\(song.artistLine) - \(song.title) [\(Int(song.length ?? 0))\(song.isLive == true ? " live" : "")]"
            do {
                let video = try await resolver.video(for: song)
                found[index < given ? 0 : 1] += 1
                times.append(milliseconds(clock.now - start))
                lines.append("OK \(what) => \(video.channel) - \(video.title) [\(Int(video.duration ?? 0))] \(video.id) \(times.last!) ms")
            } catch {
                lines.append("-- \(what) \(error)")
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        lines.append("Gemini's \(found[0]) of \(given), others \(found[1]) of \(songs.count - given), p50 \(times.sorted()[times.count / 2]) ms")
        try finish("resolver.txt")
    }
}

private final class Traffic: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [(size: Int, time: Int)] = []
    func add(_ size: Int, _ time: Duration) { lock.withLock { answers.append((size, Int(time / .milliseconds(1)))) } }
    func add(_ other: Traffic) { let more = other.lock.withLock { other.answers }; lock.withLock { answers += more } }
    var sizes: [Int] { lock.withLock { answers.map(\.size) } }
    var times: [Int] { lock.withLock { answers.map(\.time) } }
}
