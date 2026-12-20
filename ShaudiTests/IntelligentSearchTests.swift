import SwiftData
import SwiftUI
import XCTest
@testable import Shaudi

@MainActor
final class IntelligentSearchTests: XCTestCase {
    private var container: ModelContainer!
    private var tracks: [Track] = []

    private let catalog: [(String, String)] = [
        ("Dracula", "Tame Impala"), ("The Less I Know The Better", "Tame Impala"), ("It Was A Good Day", "Ice Cube"),
        ("Blinding Lights", "The Weeknd"), ("Hotline Bling", "Drake"), ("Empire State of Mind", "Jay-Z & Alicia Keys"),
        ("Don't Stop Believin'", "Journey"), ("Halo", "Beyoncé"), ("Ace of Spades", "Motörhead"),
        ("نور العين", "عمرو دياب"), ("Nour El Ain", "Amr Diab"), ("Tamally Maak", "Amr Diab"), ("يا قمر", "فيروز"),
        ("Kifak Inta", "Fairuz"), ("Ensa Elnas", "Mohammed Abdu"), ("أبعاد", "محمد عبده"), ("Stronger", "Kanye West"),
        ("Creep", "Radiohead"), ("Smells Like Teen Spirit", "Nirvana"), ("Bohemian Rhapsody", "Queen"),
        ("Shape of You", "Ed Sheeran"), ("Lose Yourself", "Eminem"), ("Straight Outta Compton", "N.W.A"),
        ("Thunderstruck", "AC/DC"), ("Sicko Mode", "Travis Scott"), ("Dracula (Remix)", "Gesaffelstein"),
        ("Zeitgeist", "Zeit"), ("Ya Habibi", "Wael Kfoury"), ("Habibi Ya Nour El Ain", "Fares Karam")
    ]

    override func setUp() async throws {
        container = try ModelContainer(for: Track.self, Playlist.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        tracks = catalog.enumerated().map { index, entry in
            let track = Track(title: entry.0, youtubeURL: URL(string: "https://www.youtube.com/watch?v=sea\(index)")!,
                              youtubeVideoID: "sea\(index)", channelTitle: entry.1, duration: 200)
            container.mainContext.insert(track)
            return track
        }
    }

    private func makeIndex(stationName: String = "Tame Impala Radio") -> LocalSearchIndex {
        let inputs = tracks.map { SearchTrackInput(id: $0.persistentModelID, title: $0.displayTitle, artist: $0.displayArtist, playlistNames: [], playCount: 0) }
        return LocalSearchIndex(
            tracks: inputs,
            playlists: [SearchPlaylistInput(id: tracks[0].persistentModelID, name: "Late Night Drives", songCount: 5)],
            stations: [SearchStationInput(id: UUID(), name: stationName, seedTitles: ["Dracula"], songCount: 1)],
            aliases: ["amr diab": ["amro diab", "عمرو دياب"], "kanye west": ["ye"], "fairuz": ["فيروز", "fayrouz"]]
        )
    }

    private func topSong(_ query: String, in index: LocalSearchIndex) -> String? { index.search(query)[.song]?.first?.title }
    private func topArtist(_ query: String, in index: LocalSearchIndex) -> String? { index.search(query)[.artist]?.first?.title }

    func testExactMatchesOutrankFuzzyOnes() {
        let index = makeIndex()
        let hits = index.search("dracula")[.song] ?? []
        XCTAssertEqual(hits.first?.title, "Dracula")
        XCTAssertEqual(hits.first?.score, 100)
        XCTAssertTrue(hits.dropFirst().allSatisfy { $0.score < 100 })
        XCTAssertEqual(topSong("zeit", in: index), "Zeitgeist")           // a prefix beats nothing, but…
        XCTAssertEqual(topArtist("zeit", in: index), "Zeit")              // …the exact artist is the top artist
        XCTAssertEqual(topArtist("drake", in: index), "Drake")
        XCTAssertNotEqual(topArtist("dracula", in: index), "Drake", "a longer, different word is not a typo of a short one")
    }

    func testTyposPartialWordsAndMissingSpaces() {
        let index = makeIndex()
        for (query, song) in [("dracla", "Dracula"), ("draculla", "Dracula"), ("drac", "Dracula"), ("hotlin bling", "Hotline Bling"),
                              ("blindng lights", "Blinding Lights"), ("bohemian rapsody", "Bohemian Rhapsody"),
                              ("smells like teen", "Smells Like Teen Spirit"), ("thunderstrck", "Thunderstruck")] {
            XCTAssertEqual(topSong(query, in: index), song, query)
        }
        for (query, artist) in [("tame impla", "Tame Impala"), ("tameimpala", "Tame Impala"), ("jayz", "Jay-Z"), ("jay z", "Jay-Z"),
                                ("acdc", "AC/DC"), ("ac dc", "AC/DC"), ("nwa", "N.W.A"), ("ed sheran", "Ed Sheeran"), ("the weekend", "The Weeknd"),
                                ("raidohead", "Radiohead"), ("nirvanna", "Nirvana")] {
            XCTAssertEqual(topArtist(query, in: index), artist, query)
        }
    }

    func testQueryWordsMaySpanTitleAndArtist() {
        let index = makeIndex()
        XCTAssertEqual(topSong("dracula tame", in: index), "Dracula")
        XCTAssertEqual(topSong("tame impala dracula", in: index), "Dracula")
        XCTAssertEqual(topSong("ice cube good", in: index), "It Was A Good Day")
        XCTAssertEqual(topSong("eminem lose yoursef", in: index), "Lose Yourself")
    }

    func testDiacriticsPunctuationAndCase() {
        let index = makeIndex()
        XCTAssertEqual(topArtist("beyonce", in: index), "Beyoncé")
        XCTAssertEqual(topArtist("BEYONCÉ", in: index), "Beyoncé")
        XCTAssertEqual(topArtist("motorhead", in: index), "Motörhead")
        XCTAssertEqual(topSong("dont stop believin", in: index), "Don't Stop Believin'")
        XCTAssertEqual(topSong("don’t stop", in: index), "Don't Stop Believin'")
        XCTAssertEqual(topSong("  empire   state  ", in: index), "Empire State of Mind")
        XCTAssertEqual(topArtist("alicia", in: index), "Alicia Keys", "a credit with & is searchable by each artist")
    }

    func testArabicAndEnglishFindEachOther() {
        let index = makeIndex()
        XCTAssertEqual(topArtist("amr diab", in: index), "Amr Diab")
        XCTAssertEqual(topArtist("amro dyab", in: index), "Amr Diab")
        XCTAssertEqual(topArtist("عمرو دياب", in: index), "عمرو دياب")
        XCTAssertEqual(Set((index.search("عمرو دياب")[.song] ?? []).prefix(3).map(\.title)), ["نور العين", "Nour El Ain", "Tamally Maak"],
                       "the Arabic and English spellings of one artist return the same songs")
        XCTAssertEqual(topArtist("fayrouz", in: index), "Fairuz")
        XCTAssertEqual(topArtist("فيروز", in: index), "فيروز")
        XCTAssertEqual(topSong("nour el ain", in: index), "Nour El Ain")
        XCTAssertEqual(topSong("نور العين", in: index), "نور العين")
        XCTAssertEqual(topArtist("mohamed abdo", in: index), "Mohammed Abdu")
        XCTAssertEqual(topArtist("محمد عبده", in: index), "محمد عبده")
        XCTAssertEqual(topArtist("mohammad abdo", in: index), "Mohammed Abdu")
        XCTAssertEqual(SearchFold.fold("أَحْمَد"), SearchFold.fold("احمد"), "alef forms and harakat unify")
        XCTAssertEqual(SearchFold.fold("مدرسة"), SearchFold.fold("مدرسه"), "teh marbuta and heh unify")
        XCTAssertEqual(SearchFold.fold("٣٦٠"), "360", "Arabic-Indic digits")
    }

    func testArtistAliasesFindTheArtist() {
        let index = makeIndex()
        XCTAssertEqual(topArtist("ye", in: index), "Kanye West")
        XCTAssertEqual(topSong("ye", in: index), "Stronger")
    }

    func testPlaylistsAndStationsAreSearchedToo() {
        let index = makeIndex()
        XCTAssertEqual(index.search("late nigth")[.playlist]?.first?.title, "Late Night Drives")
        XCTAssertEqual(index.search("tame impala radio")[.station]?.first?.title, "Tame Impala Radio")
        XCTAssertEqual(index.search("dracula")[.station]?.first?.title, "Tame Impala Radio", "a station is found by its seed songs")
    }

    func testShortQueriesStayPrecise() {
        let index = makeIndex()
        XCTAssertTrue((index.search("q")[.song] ?? []).allSatisfy { $0.score >= 85 })
        XCTAssertTrue(index.search("zzzz").isEmpty || index.search("zzzz").values.allSatisfy(\.isEmpty))
        XCTAssertTrue(index.search("   ").isEmpty)
        XCTAssertTrue(index.search("qqqqzzzz").values.allSatisfy(\.isEmpty), "sound-alike keys must not match within one script by accident")
        XCTAssertTrue(index.search("xyzzy").values.allSatisfy(\.isEmpty), "nonsense finds nothing")
    }

    func testOnlineRankingForgivesTyposWithoutChangingTheRequest() {
        func result(_ title: String, _ id: String) -> YouTubeSearchResult {
            YouTubeSearchResult(youtubeVideoID: id, title: title, channelTitle: "Tame Impala - Topic", thumbnailURL: nil, duration: 200)
        }
        let outcome = SearchRelevanceFilter.process(
            query: "dracla tame impala",
            results: [result("Something Else", "aaaaaaaaaaa"), result("Dracula", "bbbbbbbbbbb")]
        )
        XCTAssertEqual(outcome.rankedResults.first?.youtubeVideoID, "bbbbbbbbbbb", "the typo'd query still prefers the matching upload")
    }

    // MARK: Performance (Debug build, Simulator: Release is several times faster)

    func testPerformanceOnLargeLibraries() throws {
        func library(_ count: Int) -> [SearchTrackInput] {
            let words = ["love", "night", "fire", "dream", "heart", "road", "sun", "moon", "blue", "gold", "dance", "rain", "shadow", "river", "storm", "echo", "wild", "silent", "summer", "city"]
            let artists = ["Aurora Vale", "The Nightingales", "Kamal Haddad", "Luna Park", "Mira Sol", "Black River", "Omar Khalid", "Echo Chamber", "Nora Jones Trio", "DJ Sandstorm", "عمرو دياب", "فيروز"]
            var generator = SystemRandomNumberGenerator()
            let id = tracks[0].persistentModelID
            return (0..<count).map { index in
                let title = (0..<Int.random(in: 2...4, using: &generator)).map { _ in words.randomElement(using: &generator)! }.joined(separator: " ")
                return SearchTrackInput(id: id, title: title.capitalized + " \(index % 97)", artist: artists[index % artists.count], playlistNames: [], playCount: index % 7)
            }
        }
        var report: [String] = []
        for size in [1_000, 5_000, 10_000] {
            let inputs = library(size)
            let built = Date()
            let index = LocalSearchIndex(tracks: inputs, playlists: [], stations: [])
            let buildMs = Date().timeIntervalSince(built) * 1000
            var worst = 0.0
            for query in ["love", "love night", "lve nigt", "kamal haddad", "kmal hadad", "echochamber", "storm sho", "عمرو", "zzzz qqqq"] {
                var times: [Double] = []
                for _ in 0..<3 {
                    let start = Date()
                    _ = index.search(query)
                    times.append(Date().timeIntervalSince(start) * 1000)
                }
                worst = max(worst, times.sorted()[1])
            }
            report.append("\(size) songs: index \(Int(buildMs)) ms, slowest query (median of 3) \(String(format: "%.1f", worst)) ms")
            if size <= 1_000 { XCTAssertLessThan(worst, 100, "\(size)-song library should answer well inside a frame budget in a Debug build") }
        }
        let attachment = XCTAttachment(string: report.joined(separator: "\n"))
        attachment.name = "search-performance"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // MARK: UI

    func testSnapshotOfGroupedResults() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHAUDI_SNAPSHOT"] == "1", "Opt-in; set SHAUDI_SNAPSHOT=1")
        let playlist = Playlist(name: "Amr Diab Essentials", tracks: [tracks[10], tracks[11]])
        container.mainContext.insert(playlist)
        LocalSearchIndexCache.shared.update(tracks: tracks, playlists: [playlist], stations: [])
        try await Task.sleep(nanoseconds: 800_000_000)
        func render(_ query: String, _ name: String) async throws {
            let model = LocalSearchModel()
            model.query = query
            model.run()
            try await Task.sleep(nanoseconds: 600_000_000)
            let view = NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        LibrarySearchField(model: model)
                        LibrarySearchResults(model: model, tracks: tracks, playlists: [playlist])
                    }.padding(.horizontal).padding(.vertical, 12)
                }.background(ShaudiTheme.dashboardBackground)
            }
            .modelContainer(container)
            .environmentObject(PlaybackManager())
            .tint(AppearanceSettings.shared.primaryColor)
            let data = try await ScreenSnapshot.render(view, size: CGSize(width: 430, height: 760), settle: 1.2)
            let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        try await render("amro dyab", "search-typo-english")
        try await render("عمرو دياب", "search-arabic")
        try await render("tame impala", "search-artist")
        try await render("qqqqzzzz", "search-empty")
    }

    func testSnapshotOfLibraryWithSearchBar() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHAUDI_SNAPSHOT"] == "1", "Opt-in; set SHAUDI_SNAPSHOT=1")
        let view = LibraryView()
            .modelContainer(container)
            .environmentObject(PlaybackManager())
            .environmentObject(AppearanceSettings.shared)
        let data = try await ScreenSnapshot.render(view, size: CGSize(width: 430, height: 900), settle: 2)
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = "library-with-search"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
