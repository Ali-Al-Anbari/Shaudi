import SwiftData
import XCTest
@testable import Shaudi

/// The facts behind the artist pages: who is meant, what an album is, which video is which recording. No network.
@MainActor
final class ArtistCatalogTests: XCTestCase {
    private let artist = ArtistRef(deezerID: 4050205, name: "The Weeknd")
    private var folder: URL!

    override func setUp() async throws { folder = .temporaryDirectory.appending(path: UUID().uuidString) }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func song(_ title: String, length: Double? = 200, live: Bool? = nil, artist name: String = "The Weeknd", guest: String? = nil) -> CatalogSong {
        let artists = CatalogArtistCredit.credits(
            main: [name == artist.name ? CatalogArtistCredit(artist) : CatalogArtistCredit(name: name)], guests: guest.map { [CatalogArtistCredit(name: $0)] } ?? []
        )
        return CatalogSong(id: UUID().uuidString, title: title, artists: artists, length: length, albumTitle: "Album", isLive: live)
    }

    private func result(_ title: String, _ channel: String = "The Weeknd", _ duration: Double? = 201, id: String = "abcdefghijk") -> YouTubeSearchResult {
        YouTubeSearchResult(youtubeVideoID: id, title: title, channelTitle: channel, thumbnailURL: nil, duration: duration)
    }

    private func catalog(_ answer: @escaping @Sendable (URLRequest) throws -> (Int, String)) -> ArtistCatalog {
        ArtistCatalog(
            client: ArtistCatalogClient(load: { request in
                let (status, body) = try answer(request)
                return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Retry-After": "0"])!)
            }, deezerGuard: DeezerRequestGuard(interval: 0), iTunesGuard: PoliteProviderGuard(interval: 0, failureLimit: 3, cooldown: 600)),
            cache: ArtistCatalogCache(folder: folder), bundle: { nil }, graph: { nil }, harvest: { _ in }, isrc: { _, _ in nil }
        )
    }

    // MARK: The right recording

    func testOnlyTheSameRecordingMatches() {
        let studio = song("Blinding Lights")
        XCTAssertNotNil(CatalogSongMatch.score(result("Blinding Lights"), for: studio))
        XCTAssertNotNil(CatalogSongMatch.score(result("The Weeknd - Blinding Lights (Official Audio)", "TheWeekndVEVO"), for: studio))
        XCTAssertNotNil(CatalogSongMatch.score(result("Blinding Lights (2021 Remaster)"), for: studio))
        for other in ["Blinding Lights (Live)", "Blinding Lights (Remix)", "Blinding Lights (Instrumental)", "Blinding Lights (Slowed + Reverb)",
                      "Blinding Lights (Demo)", "Blinding Lights (Sped Up)", "Blinding Lights cover", "In Your Eyes"] {
            XCTAssertNil(CatalogSongMatch.score(result(other), for: studio), other)
        }
        XCTAssertNil(CatalogSongMatch.score(result("Blinding Lights", "The Weeknd", 262), for: studio), "the film version is longer")
        XCTAssertNil(CatalogSongMatch.score(result("Blinding Lights", "Some Cover Band"), for: studio))
        let queen = song("Bohemian Rhapsody", length: 354, artist: "Queen")
        XCTAssertNil(CatalogSongMatch.score(result("Bohemian Rhapsody", "Queen Tribute Band", 354), for: queen))
        XCTAssertNil(CatalogSongMatch.score(result("Queen Tribute Band - Bohemian Rhapsody", "archive", 354), for: queen))
        XCTAssertNotNil(CatalogSongMatch.score(result("Bohemian Rhapsody (Official Video)", "Queen Official", 354), for: queen, isVideo: true))
    }

    func testASongWithoutALengthIsMeasuredFirst() async throws {
        var measured = song("Blinding Lights")
        measured.length = 200
        let long = result("Blinding Lights", "The Weeknd", 262, id: "long0000000"), right = result("Blinding Lights", "The Weeknd", 201, id: "right000000")
        let resolver = CatalogSongResolver(
            searchSongs: { _ in .results([long, right]) }, searchVideos: { _ in .results([]) }, cache: ArtistCatalogCache(folder: folder),
            known: PersistentYouTubeResolutionCache(fileURL: folder.appending(path: "known.json")), details: { [measured] _ in measured }
        )
        let bare = CatalogSong(id: measured.id, title: measured.title, artists: measured.artists)
        let first = try await resolver.video(for: bare)
        XCTAssertEqual(first.id, "right000000")
        resolver.forget("right000000", of: bare)
        do { _ = try await resolver.video(for: bare); XCTFail("the only upload is gone") } catch { XCTAssertEqual(error as? CatalogSongResolver.Failure, .noMatch) }
    }

    func testSongsOfALiveRecordAreLiveWhereverTheyAreFound() async throws {
        let catalog = catalog { _ in (200, #"{"data":[\#(Deezer.song(2, "Faith", disc: 2)),\#(Deezer.song(1, "Alone Again"))],"total":2}"#) }
        let album = CatalogAlbum(id: "dz:9", title: "Live At SoFi Stadium", artists: [CatalogArtistCredit(artist)], kind: .live, date: "2023-03-04")
        let discs = try await catalog.songs(on: album)
        XCTAssertEqual(discs.map { $0.map(\.title) }, [["Alone Again"], ["Faith"]], "disc by disc")
        XCTAssertEqual(discs.flatMap(\.self).map(\.isLive), [true, true])
        XCTAssertEqual(discs[0][0].albumID, "dz:9")
    }

    // MARK: Browsing

    func testBrowsingAsksYouTubeNothingAndLittleElsewhere() async throws {
        let asked = Asked()
        let page = ArtistPageModel(artist: ArtistRef(deezerID: 4050205, name: "The Weeknd"), catalog: catalog { request in
            asked.add(request.url!)
            let path = request.url!.path
            if request.url!.host() == "itunes.apple.com" {
                return (200, path == "/search" ? #"{"results":[{"artistId":7,"artistName":"The Weeknd"}]}"#
                    : #"{"results":[{"wrapperType":"artist"},{"kind":"song","trackId":1,"trackName":"Blinding Lights","artistName":"The Weeknd"},{"kind":"song","trackId":2,"trackName":"Crew Love (feat. The Weeknd)","artistName":"Drake","trackTimeMillis":208000}]}"#)
            }
            if path.hasSuffix("/top") { return (200, #"{"data":[\#(Deezer.song(1, "Blinding Lights"))],"total":1}"#) }
            if path.hasSuffix("/albums") { return (200, #"{"data":[\#(Deezer.album(1, "After Hours", "album", "2020-03-20"))],"total":1}"#) }
            if path.hasSuffix("/related") { return (200, #"{"data":[{"id":1,"name":"A"},{"id":2,"name":"B"},{"id":3,"name":"C"},{"id":4,"name":"D"}]}"#) }
            return (200, #"{"id":4050205,"name":"The Weeknd","picture_xl":"https://cdn-images.dzcdn.net/images/artist/x/1000x1000-000000-80-0-0.jpg"}"#)
        })
        await page.load()
        XCTAssertEqual(asked.all.count, 3, "photograph, songs, records")
        XCTAssertEqual(page.albums.map(\.title), ["After Hours"])
        XCTAssertEqual(page.cover, page.artist.photo)
        page.skipCover(page.cover!)
        XCTAssertNotEqual(page.cover, page.artist.photo, "a picture that does not exist leaves no empty frame")
        await page.loadSimilar()
        XCTAssertEqual(page.similar.map(\.name), ["A", "B", "C", "D"])
        XCTAssertEqual(asked.all.count, 4)
        await page.loadAppearances()
        XCTAssertEqual(page.appearances.map { "\($0.title) - \($0.artistLine)" }, ["Crew Love - Drake feat. The Weeknd"])
        XCTAssertEqual(Set(asked.all.compactMap { $0.host() }), ["api.deezer.com", "itunes.apple.com"])
    }

    func testThePressingIsNotPartOfTheTitle() {
        for title in ["That's All (Platinum Collection Version)", "That's All (2007 Remaster)", "That's All (Explicit Version)", "That's All (2007 Stereo Mix)", "That's All [From GTAVI: Original Score]"] {
            XCTAssertEqual(CatalogSong.plain(title), "That's All")
            XCTAssertNotNil(CatalogSongMatch.score(result("That's All", "Genesis", 201), for: song(title, artist: "Genesis")), title)
        }
        for title in ["That's All (Live)", "That's All (Remix)", "That's All (2019 Remix)", "Pictures (Interlude)"] { XCTAssertEqual(CatalogSong.plain(title), title) }
    }

    func testLiveAndRemixedSongsAreNotReplacedByTheStudioVersion() {
        let live = song("Creep", length: 250, live: true, artist: "Radiohead")
        XCTAssertNil(CatalogSongMatch.score(result("Creep", "Radiohead", 250), for: live), "the studio version may be as long")
        XCTAssertNotNil(CatalogSongMatch.score(result("Creep (Live)", "Radiohead", 252), for: live))
        let remix = song("Save Your Tears (remix)", guest: "Ariana Grande")
        XCTAssertNil(CatalogSongMatch.score(result("Save Your Tears"), for: remix))
        XCTAssertNotNil(CatalogSongMatch.score(result("Save Your Tears (Remix) (feat. Ariana Grande)"), for: remix))
    }

    func testAStrangersUploadNeedsTheRightLength() {
        let rare = song("nineteen", length: 120, artist: "Yung Bruh")
        XCTAssertNotNil(CatalogSongMatch.score(result("Yung Bruh - nineteen", "archive", 121), for: rare, isVideo: true))
        XCTAssertNil(CatalogSongMatch.score(result("Yung Bruh - nineteen", "archive", 140), for: rare, isVideo: true))
        XCTAssertNil(CatalogSongMatch.score(result("Yung Bruh - nineteen", "archive", nil), for: rare, isVideo: true))
    }

    private func resolver(_ songs: [YouTubeSearchResult], videos: [YouTubeSearchResult] = [], count: @escaping () -> Void = {}) -> CatalogSongResolver {
        CatalogSongResolver(
            searchSongs: { _ in count(); return .results(songs) }, searchVideos: { _ in count(); return .results(videos) },
            cache: ArtistCatalogCache(folder: folder),
            known: PersistentYouTubeResolutionCache(fileURL: folder.appending(path: "known.json"))
        )
    }

    func testAResolvedSongIsAskedForOnceAndAMissingOneIsAdmitted() async throws {
        var asked = 0
        let studio = song("Blinding Lights")
        let first = resolver([result("Blinding Lights (Live)", id: "live0000000"), result("Blinding Lights", id: "studio00000")]) { asked += 1 }
        async let a = first.video(for: studio)
        async let b = first.video(for: studio)
        let ids = try await [a.id, b.id]
        XCTAssertEqual(ids, ["studio00000", "studio00000"])
        XCTAssertEqual(asked, 1)
        let later = try await resolver([]) { asked += 1 }.video(for: studio)
        XCTAssertEqual(later.id, "studio00000", "kept on the device")
        XCTAssertEqual(asked, 1)

        let none = resolver([result("Something Else")]) { asked += 1 }
        for _ in 0..<2 {
            do { _ = try await none.video(for: song("Lost Song")); XCTFail("nothing matches") } catch {
                XCTAssertEqual(error as? CatalogSongResolver.Failure, .noMatch)
            }
        }
    }

    // MARK: Catalog

    func testTheFirstHundredReleasesAreReadAndTheRestOnlyForTheWholeList() async throws {
        let asked = Asked()
        let catalog = catalog { request in
            asked.add(request.url!)
            let isSecond = request.url!.query()!.contains("index=100")
            let page = isSecond ? [Deezer.album(200, "Old", "single", "2011-01-01")] : (0..<100).map { Deezer.album($0, "Record \($0)", "album", "2020-01-01") }
            return (200, "{\"data\":[\(page.joined(separator: ","))],\"total\":101}")
        }
        let first = try await catalog.albums(of: artist)
        XCTAssertEqual(first.albums.count, 100)
        XCTAssertFalse(first.isComplete)
        let all = try await catalog.albums(of: artist, all: true)
        XCTAssertEqual(all.albums.last?.title, "Old")
        XCTAssertTrue(all.isComplete)
        _ = try await catalog.albums(of: artist, all: true)
        XCTAssertEqual(asked.all.count, 2, "both pages are kept")
    }

    private func album(_ title: String, _ type: String = "album", _ date: String? = "2020-01-01", fans: Int = 0, id: Int = Int.random(in: 1...1_000_000)) -> CatalogAlbum {
        CatalogAlbum(id: "dz:\(id)", title: title, artists: [], kind: CatalogKind(type: type, title: title), type: ["album": "Album", "ep": "EP", "single": "Single"][type], date: date, fans: fans)
    }

    func testRecordsAreSortedByWhatTheyAre() {
        for title in ["Live Over Europe, 2007", "Genesis Live", "Seconds Out (Live)", "Three Sides Live (1994 Remaster)", "The Way We Walk, Vol. 2: The Longs (Live)",
                      "Live At SoFi Stadium", "Delicate Sound of Thunder (2019 Remix) (Live)", "MTV Unplugged In New York"] {
            XCTAssertEqual(CatalogKind(type: "album", title: title), .live, title)
        }
        for title in ["Platinum Collection", "Archive #2 (1976 - 1992)", "R-Kive", "The Highlights (Deluxe)", "The Early Years, 1967-1972, Cre/ation", "1965-67 Cambridge St/ation", "8-Tracks"] {
            XCTAssertEqual(CatalogKind(type: "album", title: title), .compilations, title)
        }
        for title in ["After Hours", "Long Live", "Live Your Life", "The Wall", "Animals (2018 Remix)", "Foxtrot (2007 Stereo Mix)"] {
            XCTAssertEqual(CatalogKind(type: "album", title: title), .albums, title)
        }
        XCTAssertEqual(CatalogKind(type: "ep", title: "My Dear Melancholy,"), .singles)
        XCTAssertEqual(CatalogKind(type: "compile", title: "Hits"), .compilations)
    }

    func testEditionsOfAnAlbumAreOneEntryDatedByTheFirst() {
        let grouped = CatalogAlbum.grouped([
            album("After Hours (Deluxe)", "album", "2022-03-21", fans: 12), album("After Hours", "album", "2020-03-20", fans: 149), album("After Hours (Deluxe)", "album", "2020-04-03", fans: 54),
            album("After Hours (Remixes)", "ep", "2020-04-03"), album("Foxtrot (2007 Stereo Mix)", "album", "2008-11-11"), album("The Dark Side Of The Moon (50th Anniversary) [2023 Remaster]", "album", "1973-03-02", fans: 19),
            album("The Dark Side of the Moon", "album", "1973-03-02", fans: 1)
        ])
        XCTAssertEqual(grouped.map(\.title), ["After Hours (Remixes)", "After Hours", "Foxtrot (2007 Stereo Mix)", "The Dark Side of the Moon"])
        XCTAssertEqual(grouped[1].editions.map(\.edition), [nil, "Deluxe"])
        XCTAssertEqual(grouped[1].editions.last?.fans, 54)
        XCTAssertEqual(grouped[1].date, "2020-03-20")
        XCTAssertEqual(grouped[3].editions.count, 2)
    }

    func testTheLatestIsNewMusic() {
        let records = [
            album("Announced", "album", "2027-01-20"), album("Song", "single", "2026-12-12"), album("The Album", "album", "2026-12-10"),
            album("Old Record (50th Anniversary)", "album", "2026-12-15"), album("Live in Rome", "album", "2026-12-14"), album("Hits (2026 Remaster)", "single", "2026-12-15"),
            album("ROCKET (sped up)", "single", "2026-12-16"), album("Dogs (Early Version Rough Mix)", "ep", "2026-12-16")
        ]
        XCTAssertEqual(CatalogAlbum.latest(in: records, today: "2026-12-23")?.title, "The Album")
        let recent = CatalogAlbum.recentSongs(in: records + [album("Duet (feat. Drake)", "single", "2026-01-01"), album("Ancient", "single", "2019-01-01")],
                                              besides: records[2], now: Date(timeIntervalSince1970: 1_798_000_000))
        XCTAssertEqual(recent.map(\.title), ["Song", "Duet"])
        XCTAssertTrue(recent.allSatisfy { $0.length == nil }, "its length is read when it is played")
    }

    func testPopularSongsStandOnceAndGuestsFollow() {
        let drake = ArtistRef(deezerID: 246791, name: "Drake")
        func by(_ artist: ArtistRef, _ title: String, on album: String = "Record") -> CatalogSong {
            CatalogSong(id: UUID().uuidString, title: title, artists: [CatalogArtistCredit(artist)], length: 200, albumTitle: album)
        }
        let songs = ArtistCatalog.popular([
            by(artist, "Starboy", on: "Greatest Hits"), by(drake, "Crew Love"), by(artist, "Often (Sped Up)"), by(artist, "Starboy"), by(artist, "Blinding Lights (Remix)"), by(artist, "Blinding Lights")
        ], of: artist)
        XCTAssertEqual(songs.map(\.title), ["Starboy", "Blinding Lights", "Crew Love", "Often (Sped Up)"])
        XCTAssertEqual(songs[0].albumTitle, "Record")
    }

    func testSimilarArtistsWeighListenersAndTaste() {
        let related = ["A", "B", "C", "D"].enumerated().map { ArtistRef(deezerID: $0.offset + 1, name: $0.element) }
        XCTAssertEqual(ArtistCatalog.fused(related, overlap: [nil, nil, nil, nil], liked: []).map(\.name), ["A", "B", "C", "D"])
        XCTAssertEqual(ArtistCatalog.fused(related, overlap: [0.1, 0.9, 0.5, nil], liked: []).map(\.name), ["B", "A", "C", "D"])
        XCTAssertEqual(ArtistCatalog.fused(related, overlap: [nil, nil, nil, nil], liked: ["d", "c"]).map(\.name), ["A", "B", "C", "D"], "taste nudges, it does not overturn")
        XCTAssertEqual(ArtistCatalog.fused(related, overlap: [0.5, 0.5, nil, nil], liked: ["c"]).map(\.name).first, "A")
    }

    func testNamesakesAreLeftToTheListenerUnlessOneIsFarBetterKnown() async throws {
        func answer(_ fans: Int) -> ArtistCatalog {
            catalog { _ in (200, #"{"data":[{"id":1,"name":"Nirvana","nb_fan":\#(fans),"nb_album":26},{"id":2,"name":"Nirvana (UK)","nb_fan":298,"nb_album":5},{"id":3,"name":"Nirvana Tribute","nb_fan":9000,"nb_album":2}]}"#) }
        }
        guard case .several(let artists) = try await answer(900).identify(ArtistCredit(name: "Nirvana")) else { return XCTFail("two are meant") }
        XCTAssertEqual(artists.map(\.name), ["Nirvana", "Nirvana (UK)"])
        XCTAssertEqual(artists[1].note, "298 fans, 5 releases")
        try? FileManager.default.removeItem(at: folder)
        guard case .found(let artist) = try await answer(10_000_000).identify(ArtistCredit(name: "Nirvana")) else { return XCTFail("the band is meant") }
        XCTAssertEqual(artist.deezerID, 1)
    }

    func testASongTellsNamesakesApart() async throws {
        let catalog = catalog { request in
            XCTAssertTrue(request.url!.path.hasSuffix("search/track"))
            return (200, #"{"data":[\#(Deezer.song(1, "Rainbow Chaser", by: (2, "Nirvana")))],"total":1}"#)
        }
        let found = try await catalog.identify(ArtistCredit(name: "Nirvana", song: "Rainbow Chaser"))
        XCTAssertEqual(found, .found(ArtistRef(deezerID: 2, name: "Nirvana")))
    }

    func testADroppedConnectionIsTriedAgainAndNoConnectionIsNot() async throws {
        let asked = Asked()
        let dropped = catalog { request in
            asked.add(request.url!)
            if asked.all.count == 1 { throw URLError(.secureConnectionFailed) }
            return (200, #"{"data":[],"total":0}"#)
        }
        _ = try await dropped.albums(of: artist)
        XCTAssertEqual(asked.all.count, 2)

        let without = Asked()
        let offline = catalog { request in without.add(request.url!); throw URLError(.notConnectedToInternet) }
        let other = ArtistRef(deezerID: 5, name: "Other")
        do { _ = try await offline.albums(of: other); XCTFail("there is no connection") } catch { XCTAssertEqual(error as? ArtistCatalogError, .offline) }
        XCTAssertEqual(without.all.count, 1)
    }

    func testWithoutAConnectionTheDeviceStandsIn() async throws {
        await RecommendationBundleManager.shared.ensureBundledModel()
        await RecommendationGraphManager.shared.ensureBundledGraph()
        let offline = ArtistCatalog(
            client: ArtistCatalogClient(load: { _ in throw URLError(.notConnectedToInternet) }, deezerGuard: DeezerRequestGuard(interval: 0)),
            cache: ArtistCatalogCache(folder: folder), harvest: { _ in }, isrc: { _, _ in nil }
        )
        guard case .found(let known) = try await offline.identify(ArtistCredit(name: "The Weeknd")) else { return XCTFail("the device knows them") }
        XCTAssertNotNil(known.mbid)
        for artist in [known, artist] {
            let page = ArtistPageModel(artist: artist, catalog: offline)
            await page.load()
            await page.loadSimilar()
            XCTAssertGreaterThan(page.popular.count, 5)
            XCTAssertGreaterThan(page.similar.count, 5)
            XCTAssertNotNil(page.problem, "the albums say why they are missing")
        }
        let namesake = try? await offline.popularSongs(of: ArtistRef(deezerID: 9, name: "The Weeknd", fans: 12))
        XCTAssertNil(namesake, "the famous one's songs are not theirs")
    }

    func testALookupThatFindsNothingIsNotKept() async throws {
        let asked = Asked()
        let catalog = catalog { request in asked.add(request.url!); return (200, #"{"data":[]}"#) }
        for _ in 0..<2 {
            let answer = try await catalog.identify(ArtistCredit(name: "Nobody"))
            XCTAssertEqual(answer, .unknown)
        }
        XCTAssertEqual(asked.all.count, 2)
    }

    func testDeezersLimitClosesTheWayToIt() async throws {
        let asked = Asked()
        let busy = catalog { request in asked.add(request.url!); return (200, #"{"error":{"type":"Exception","message":"Quota limit exceeded","code":4}}"#) }
        for id in 1...6 { _ = try? await busy.albums(of: ArtistRef(deezerID: id, name: "A")) }
        XCTAssertEqual(asked.all.count, 8, "four answers and their repeats, then nothing more")
    }

    func testTheCacheStaysSmall() throws {
        var cache = ArtistCatalogCache(folder: folder)
        cache.maximumBytes = 5_000
        for index in 0..<10 {
            cache.store(String(repeating: "x", count: 1_000), "k\(index)")
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertLessThanOrEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 5)
        XCTAssertNotNil(cache.value("k9", maximumAge: 60) as String?)
        XCTAssertNil(cache.value("k0", maximumAge: 60) as String?)
    }

    // MARK: Albums as playlists

    func testASavedAlbumKeepsItsOrderAndLeavesOldDatesAlone() async throws {
        let container = try ModelContainer(for: Track.self, Playlist.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let added = Date(timeIntervalSince1970: 1_000_000)
        let old = Track(title: "Two", youtubeURL: URL(string: "https://www.youtube.com/watch?v=own")!, youtubeVideoID: "own", dateAdded: added,
                        channelTitle: "The Weeknd", duration: 200)
        context.insert(old)
        let songs = ["One", "Two", "Three", "Four"].map { song($0) }
        var steps: [Int] = []
        let album = CatalogAlbum(id: UUID().uuidString, title: "After Hours", artists: [], kind: .albums, type: nil, date: nil)
        let single = CatalogAlbum(id: UUID().uuidString, title: "After Hours", artists: [], kind: .singles, type: nil, date: nil)
        let saved = try await CatalogActions.saveAlbum(album, songs: songs, own: [old], in: context, progress: { steps.append($0) }) { song in
            if song.title == "Three" { throw CatalogSongResolver.Failure.noMatch }
            return .init(id: "v" + song.title, title: song.title, channel: "The Weeknd", duration: 200, thumbnailURL: nil)
        }
        XCTAssertEqual(saved.playlist.tracksInPlaybackOrder.map(\.title), ["One", "Two", "Four"])
        XCTAssertEqual(saved.playlist.leadTrackInPlaybackOrder?.title, "One")
        XCTAssertEqual(saved.missing.map(\.title), ["Three"])
        XCTAssertEqual(old.dateAdded, added)
        XCTAssertEqual(steps, [1, 2, 3, 4])
        XCTAssertTrue(CatalogActions.saved(album, among: [saved.playlist]) === saved.playlist)
        XCTAssertNil(CatalogActions.saved(single, among: [saved.playlist]), "the single of that name can be saved too")

        let extra = Track(title: "Extra", youtubeURL: old.youtubeURL, youtubeVideoID: "extra")
        saved.playlist.tracks.append(extra)
        XCTAssertEqual(saved.playlist.tracksInPlaybackOrder.last?.title, "Extra")
        context.delete(saved.playlist)
        try context.save()
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Track>()), 4, "the songs stay in the Library")
    }

    func testASongDeletedWhileTheAlbumIsSavedStaysDeleted() async throws {
        let container = try ModelContainer(for: Track.self, Playlist.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let old = Track(title: "One", youtubeURL: URL(string: "https://www.youtube.com/watch?v=own")!, youtubeVideoID: "own", channelTitle: "The Weeknd", duration: 200)
        context.insert(old)
        try context.save()
        let album = CatalogAlbum(id: UUID().uuidString, title: "After Hours", artists: [], kind: .albums, type: nil, date: nil)
        let saved = try await CatalogActions.saveAlbum(album, songs: [song("One"), song("Two")], own: [old], in: context, progress: { _ in }) { song in
            context.delete(old)
            try context.save()
            return .init(id: "v" + song.title, title: song.title, channel: "The Weeknd", duration: 200, thumbnailURL: nil)
        }
        XCTAssertEqual(saved.playlist.tracksInPlaybackOrder.map(\.title), ["Two"])
    }

    // MARK: Playing

    private func waitUntil(line: UInt = #line, _ condition: @MainActor () -> Bool) async {
        let deadline = Date.now.addingTimeInterval(5)
        while Date.now < deadline, !condition() { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), "Condition was not reached", line: line)
    }

    private func manager(asked: @escaping (String) -> Void, streams: @escaping (String) -> Void = { _ in }) -> PlaybackManager {
        let manager = PlaybackManager()
        manager.testCatalogVideo = { song in
            asked(song.title)
            if song.title.hasPrefix("Lost") { throw CatalogSongResolver.Failure.noMatch }
            return .init(id: "video-" + song.title, title: song.title, channel: "The Weeknd", duration: 200, thumbnailURL: nil)
        }
        manager.testStreamURLProvider = { videoID in
            streams(videoID)
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        }
        return manager
    }

    func testOnlyTheSongThatPlaysIsLookedUp() async {
        var asked: [String] = [], streams: [String] = []
        let manager = manager(asked: { asked.append($0) }, streams: { streams.append($0) })
        if manager.isShuffleEnabled { manager.toggleShuffle() }
        CatalogActions.play(["A", "B", "C", "D"].map { song($0) }, from: 1, own: [], origin: "dz:1", playback: manager)
        await waitUntil { streams == ["video-B"] }
        XCTAssertEqual(asked, ["B"])
        XCTAssertEqual(manager.upcomingQueueTracks.map(\.title), ["C", "D"])

        manager.playNext(Track(song("Chosen")))
        manager.nextTrack()
        await waitUntil { streams.last == "video-Chosen" }
        manager.removeFromQueue(upcomingIndex: 0)
        XCTAssertEqual(manager.upcomingQueueTracks.map(\.title), ["D"])
        manager.previousTrack()
        XCTAssertEqual(manager.currentPlayableTrack?.youtubeVideoID, "video-B", "a video once found is not looked for again")
        XCTAssertFalse(asked.contains("C") || asked.contains("A") || asked.contains("D"))
        manager.stop()
    }

    func testAnAlbumShufflesAndRepeatsLikeAPlaylist() async {
        let manager = manager(asked: { _ in })
        if manager.isShuffleEnabled { manager.toggleShuffle() }
        while manager.repeatMode != .playlist { manager.toggleRepeatMode() }
        let songs = (0..<12).map { song("S\($0)") }
        CatalogActions.play(songs, from: 11, own: [], origin: "dz:1", playback: manager)
        XCTAssertEqual(manager.nextQueueTrack?.title, "S0", "repeat goes back to the start")
        CatalogActions.play(songs, from: 0, own: [], origin: "dz:1", playback: manager)
        manager.toggleShuffle()
        XCTAssertEqual(manager.currentPlayableTrack?.title, "S0")
        XCTAssertEqual(Set(manager.upcomingQueueTracks.map(\.title)), Set((1..<12).map { "S\($0)" }))
        manager.toggleShuffle()
        XCTAssertEqual(manager.upcomingQueueTracks.map(\.title), (1..<12).map { "S\($0)" })
        while manager.repeatMode != .off { manager.toggleRepeatMode() }
        manager.stop()
    }

    func testASongWithoutAVideoSaysSo() async {
        let manager = manager(asked: { _ in })
        CatalogActions.play([song("Lost One")], own: [], origin: "dz:1", playback: manager)
        await waitUntil { if case .failed = manager.state { true } else { false } }
        XCTAssertEqual(manager.state, .failed("This exact recording isn’t on YouTube."))
        manager.stop()
    }

    func testAnArtistsStationGrowsFromTheirOwnSongsAndIsFoundAgain() async throws {
        let store = RadioStationStore(fileURL: folder.appending(path: "stations.json"), userDefaults: UserDefaults(suiteName: UUID().uuidString)!)
        let manager = manager(asked: { _ in })
        var asked: [String] = []
        func start(_ songs: [CatalogSong]) async throws {
            try await CatalogActions.startRadio(of: artist, songs: songs, playback: manager, store: store) { song in
                asked.append(song.title)
                if song.title.hasPrefix("Lost") { throw CatalogSongResolver.Failure.noMatch }
                return .init(id: "v" + song.title, title: song.title, channel: "", duration: 200, thumbnailURL: nil)
            }
        }
        let songs = [song("Lost One"), song("Starboy (2016 Remaster)", guest: "Daft Punk"), song("Crew Love", artist: "Drake", guest: "The Weeknd"), song("The Hills")]
        try await start(songs)
        let station = try XCTUnwrap(store.stations.first)
        XCTAssertEqual(station.displayName, "The Weeknd Radio")
        XCTAssertEqual(station.seeds.map(\.title), ["Starboy", "The Hills"], "Drake's song speaks for Drake")
        XCTAssertEqual(Set(station.seeds.map(\.artist)), ["The Weeknd"])
        XCTAssertEqual(asked, ["Lost One", "Starboy (2016 Remaster)", "The Hills"])

        store.exclude(artist: "Drake", from: station.id)
        try await start([song("Something New")])
        XCTAssertEqual(store.stations.count, 1, "the same station goes on")
        XCTAssertEqual(asked.count, 3)
        XCTAssertEqual(store.stations.first?.exclusions.artists, ["Drake"])
        manager.stop()
    }

    func testNobodyKeptOutOfSuggestionsSeedsAStation() {
        var excluded = RecommendationFeedbackSnapshot()
        excluded.record(.dontRecommendArtist, identity: SongIdentity(artist: "Drake", title: ""))
        let songs = [song("Live For", guest: "Drake"), song("The Hills"), song("Crew Love", artist: "Drake", guest: "The Weeknd")]
        XCTAssertEqual(CatalogActions.radioSeeds(of: artist, in: songs, excluded: excluded).map(\.title), ["The Hills"])
        // Asked for by name, an excluded artist still has a station.
        excluded.record(.dontRecommendArtist, identity: SongIdentity(artist: "The Weeknd", title: ""))
        XCTAssertEqual(CatalogActions.radioSeeds(of: artist, in: songs, excluded: excluded).map(\.title), ["The Hills"])
    }

    func testASongAlreadyInTheLibraryPlaysFromThere() {
        let own = Track(title: "Blinding Lights", youtubeURL: URL(string: "https://www.youtube.com/watch?v=own")!, youtubeVideoID: "own", channelTitle: "The Weeknd", duration: 201)
        let queue = CatalogActions.queue([song("Blinding Lights"), song("Blinding Lights (remix)")], own: [own])
        XCTAssertTrue(queue[0] === own)
        XCTAssertEqual(queue[1].youtubeVideoID, "")
        XCTAssertEqual(CatalogActions.ownSongs(of: artist.name, in: [own]).count, 1)
        XCTAssertEqual(CatalogActions.ownSongs(of: "Weeknd", in: [own]).count, 0)
    }
}

private final class Asked: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    func add(_ url: URL) { lock.withLock { urls.append(url) } }
    var all: [URL] { lock.withLock { urls } }
}

private nonisolated enum Deezer {
    static func song(_ id: Int, _ title: String, by artist: (id: Int, name: String) = (4050205, "The Weeknd"), disc: Int = 1) -> String {
        #"{"id":\#(id),"title":"\#(title)","duration":200,"disk_number":\#(disc),"track_position":1,"artist":{"id":\#(artist.id),"name":"\#(artist.name)"},"album":{"id":9,"title":"Record","cover_xl":"https://cdn-images.dzcdn.net/images/cover/y/1000x1000-000000-80-0-0.jpg"}}"#
    }

    static func album(_ id: Int, _ title: String, _ type: String, _ date: String) -> String {
        #"{"id":\#(id),"title":"\#(title)","record_type":"\#(type)","release_date":"\#(date)","fans":1,"cover_xl":"https://cdn-images.dzcdn.net/images/cover/z/1000x1000-000000-80-0-0.jpg"}"#
    }
}
