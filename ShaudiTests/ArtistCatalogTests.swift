import SwiftData
import XCTest
@testable import Shaudi

/// The facts behind the artist pages: who is meant, what an album is, which video is which recording. No network.
@MainActor
final class ArtistCatalogTests: XCTestCase {
    private let artist = ArtistRef(id: UUID(), name: "The Weeknd")
    private var folder: URL!

    override func setUp() async throws { folder = .temporaryDirectory.appending(path: UUID().uuidString) }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func song(_ title: String, length: Double? = 200, live: Bool? = nil, artist name: String = "The Weeknd", guest: String? = nil) -> CatalogSong {
        var artists = [CatalogArtistCredit(id: artist.id, name: name, join: guest == nil ? "" : " feat. ")]
        if let guest { artists.append(CatalogArtistCredit(id: UUID(), name: guest, join: "")) }
        return CatalogSong(id: UUID(), title: title, artists: artists, length: length, albumTitle: "Album", isLive: live)
    }

    private func result(_ title: String, _ channel: String = "The Weeknd", _ duration: Double? = 201, id: String = "abcdefghijk") -> YouTubeSearchResult {
        YouTubeSearchResult(youtubeVideoID: id, title: title, channelTitle: channel, thumbnailURL: nil, duration: duration)
    }

    private func catalog(_ answer: @escaping @Sendable (URLRequest) throws -> (Int, String)) -> ArtistCatalog {
        ArtistCatalog(
            client: ArtistCatalogClient(load: { request in
                let (status, body) = try answer(request)
                return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Retry-After": "0"])!)
            }, limiter: nil),
            cache: ArtistCatalogCache(folder: folder), bundle: { nil }, graph: { nil }, recordings: nil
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
        let id = UUID().uuidString, other = UUID().uuidString
        let credit = #""artist-credit":[{"name":"The Weeknd","joinphrase":"","artist":{"id":"\#(artist.id.uuidString)","name":"The Weeknd"}}]"#
        let group = #""release-group":{"id":"\#(id)","title":"Wembley","primary-type":"Album","secondary-types":["Live"]}"#
        let catalog = catalog { request in
            request.url!.path.hasSuffix("recording")
                ? (200, #"{"recordings":[{"id":"\#(other)","title":"Faith","length":200000,"first-release-date":"2025-01-01",\#(credit),"releases":[{\#(group)}]}]}"#)
                : (200, #"{"release-count":1,"releases":[{"id":"\#(other)","title":"Wembley",\#(group),"media":[{"format":"CD","tracks":[{"title":"Faith","length":200000,"recording":{"id":"\#(other)","title":"Faith",\#(credit)}}]}]}]}"#)
        }
        let guests = try await catalog.recentSongs(of: artist)
        XCTAssertEqual(guests.first?.isLive, true)
        let album = CatalogAlbum(id: UUID(uuidString: id)!, title: "Wembley", artists: [], kind: .albums, type: nil, date: nil)
        let editions = try await catalog.editions(of: album).editions
        XCTAssertEqual(editions.first?.songs.first?.isLive, true)
    }

    // MARK: Browsing

    func testBrowsingAsksYouTubeNothing() async throws {
        let hosts = Hosts()
        let page = ArtistPageModel(artist: artist, catalog: catalog { request in
            hosts.add(request.url!.host()!)
            return (200, #"{"release-groups":[{"id":"\#(UUID().uuidString)","title":"After Hours","primary-type":"Album","first-release-date":"2020-03-20"}],"release-group-count":1,"recordings":[],"releases":[],"release-count":0,"results":{"bindings":[]}}"#)
        })
        await page.load()
        await page.loadDetails(first: 50)
        await page.loadAppearances()
        await page.loadSimilarPhotos()
        XCTAssertEqual(page.albums.map(\.title), ["After Hours"])
        XCTAssertNotNil(page.cover)
        page.skipCover(page.cover!)
        XCTAssertNil(page.cover, "a picture that does not exist leaves no empty frame")
        XCTAssertFalse(hosts.all.isEmpty)
        XCTAssertTrue(hosts.all.isSubset(of: ["musicbrainz.org", "api.listenbrainz.org", "query.wikidata.org", "commons.wikimedia.org"]), "\(hosts.all)")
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

    func testAlbumsAreReadToTheEndSortedAndKept() async throws {
        let calls = Counter()
        let catalog = catalog { request in
            let number = calls.next()
            if number == 1 { return (503, "busy") }
            let second = request.url!.query()!.contains("offset=2")
            func group(_ title: String, _ type: String, _ secondary: String, _ date: String) -> String {
                "{\"id\":\"\(UUID().uuidString)\",\"title\":\"\(title)\",\"primary-type\":\(type),\"secondary-types\":[\(secondary)],\"first-release-date\":\"\(date)\",\"artist-credit\":[]}"
            }
            let groups = second ? [group("Live at X", "\"Album\"", "\"Live\"", "2023")]
                : [group("After Hours", "\"Album\"", "", "2020-03-20"), group("The Highlights", "\"Album\"", "\"Compilation\"", "2021-02-05")]
            return (200, "{\"release-group-count\":3,\"release-groups\":[\(groups.joined(separator: ","))]}")
        }
        let albums = try await catalog.albums(of: artist)
        XCTAssertEqual(albums.map(\.title), ["Live at X", "The Highlights", "After Hours"])
        XCTAssertEqual(albums.map(\.kind), [.live, .compilations, .albums])
        _ = try await catalog.albums(of: artist)
        XCTAssertEqual(calls.value, 3, "a busy answer, two pages, then the kept answer")
    }

    func testPressingsWithTheSameSongsAreOneEdition() {
        func edition(_ titles: [String], _ date: String, note: String? = nil) -> CatalogEdition {
            CatalogEdition(id: UUID(), title: "A", note: note, date: date, country: nil, discs: [titles.map { song($0) }])
        }
        let deluxe = edition(["One", "Two", "Three"], "2020-03-19", note: "deluxe")
        let editions = ArtistCatalog.distinct([deluxe, edition(["One", "Two"], "2021"), edition(["One", "Two"], "2020-03-20")])
        XCTAssertEqual(editions.map(\.songs.count), [2, 3])
        XCTAssertEqual(editions.first?.date, "2020-03-20")
    }

    func testNamesakesAreLeftToTheListener() async throws {
        let catalog = catalog { _ in
            (200, "{\"artists\":[{\"id\":\"\(UUID().uuidString)\",\"name\":\"Nirvana\",\"disambiguation\":\"US grunge band\"},"
             + "{\"id\":\"\(UUID().uuidString)\",\"name\":\"Nirvana\",\"disambiguation\":\"60s band from the UK\"},"
             + "{\"id\":\"\(UUID().uuidString)\",\"name\":\"Nirvana UK Tribute\"}]}")
        }
        guard case .several(let artists) = try await catalog.identify(ArtistCredit(name: "Nirvana")) else { return XCTFail("two are meant") }
        XCTAssertEqual(artists.map(\.note), ["US grunge band", "60s band from the UK"])
    }

    func testADroppedConnectionIsTriedAgainAndNoConnectionIsNot() async throws {
        nonisolated(unsafe) var requests = 0
        let dropped = catalog { _ in
            requests += 1
            if requests == 1 { throw URLError(.secureConnectionFailed) }
            return (200, "{\"release-groups\":[],\"release-group-count\":0}")
        }
        _ = try await dropped.albums(of: artist)
        XCTAssertEqual(requests, 2)

        requests = 0
        let offline = catalog { _ in requests += 1; throw URLError(.notConnectedToInternet) }
        do { _ = try await offline.recentSongs(of: artist); XCTFail("there is no connection") } catch { XCTAssertEqual(error as? ArtistCatalogError, .offline) }
        XCTAssertEqual(requests, 1)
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
        let album = CatalogAlbum(id: UUID(), title: "After Hours", artists: [], kind: .albums, type: nil, date: nil)
        let single = CatalogAlbum(id: UUID(), title: "After Hours", artists: [], kind: .singles, type: nil, date: nil)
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
        let album = CatalogAlbum(id: UUID(), title: "After Hours", artists: [], kind: .albums, type: nil, date: nil)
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
        CatalogActions.play(["A", "B", "C", "D"].map { song($0) }, from: 1, own: [], origin: UUID(), playback: manager)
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
        CatalogActions.play(songs, from: 11, own: [], origin: UUID(), playback: manager)
        XCTAssertEqual(manager.nextQueueTrack?.title, "S0", "repeat goes back to the start")
        CatalogActions.play(songs, from: 0, own: [], origin: UUID(), playback: manager)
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
        CatalogActions.play([song("Lost One")], own: [], origin: UUID(), playback: manager)
        await waitUntil { if case .failed = manager.state { true } else { false } }
        XCTAssertEqual(manager.state, .failed("This exact recording isn’t on YouTube."))
        manager.stop()
    }

    func testASongAlreadyInTheLibraryPlaysFromThere() {
        let own = Track(title: "Blinding Lights", youtubeURL: URL(string: "https://www.youtube.com/watch?v=own")!, youtubeVideoID: "own", channelTitle: "The Weeknd", duration: 201)
        let queue = CatalogActions.queue([song("Blinding Lights"), song("Blinding Lights (remix)")], own: [own])
        XCTAssertTrue(queue[0] === own)
        XCTAssertEqual(queue[1].youtubeVideoID, "")
        XCTAssertEqual(CatalogActions.ownSongs(of: artist, in: [own]).count, 1)
        XCTAssertEqual(CatalogActions.ownSongs(of: ArtistRef(id: UUID(), name: "Weeknd"), in: [own]).count, 0)
    }
}

private final class Hosts: @unchecked Sendable {
    private let lock = NSLock()
    private var hosts = Set<String>()
    func add(_ host: String) { lock.withLock { _ = hosts.insert(host) } }
    var all: Set<String> { lock.withLock { hosts } }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
    var value: Int { lock.withLock { count } }
}
