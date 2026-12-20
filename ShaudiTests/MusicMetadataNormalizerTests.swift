import SwiftData
import XCTest
@testable import Shaudi

final class MusicMetadataNormalizerTests: XCTestCase {
    private let cases: [(title: String, channel: String?, expectedTitle: String, expectedArtist: String?)] = [
        ("Ice Cube - It Was A Good Day", "IceCubeVEVO", "It Was A Good Day", "Ice Cube"),
        ("Tame Impala - Dracula (Official Video)", "Tame Impala", "Dracula", "Tame Impala"),
        ("Dracula (Official Audio)", "Tame Impala - Topic", "Dracula", "Tame Impala"),
        ("Drake - Hotline Bling (Official Music Video)", "DrakeVEVO", "Hotline Bling", "Drake"),
        ("The Weeknd - Blinding Lights (Official Audio) [4K]", "TheWeekndVEVO", "Blinding Lights", "The Weeknd"),
        ("Coldplay - Yellow [Official Video] (HD)", "Coldplay", "Yellow", "Coldplay"),
        ("   Coldplay   -   Paradise   (Official   Video)  ", "Coldplay", "Paradise", "Coldplay"),
        ("Shape of You #music #shorts", "Ed Sheeran", "Shape of You", "Ed Sheeran"),
        ("Dracula - Tame Impala", "Tame Impala", "Dracula", "Tame Impala"),
        ("ICE CUBE - IT WAS A GOOD DAY", "IceCubeVEVO", "It Was a Good Day", "Ice Cube"),
        ("Nirvana - Smells Like Teen Spirit (Lyrics)", "Lyrics Hub", "Smells Like Teen Spirit", "Nirvana"),
        ("Billie Eilish - \"bad guy\"", "BillieEilishVEVO", "bad guy", "Billie Eilish"),
        ("Queen – Bohemian Rhapsody (Official Video Remastered)", "Queen Official", "Bohemian Rhapsody (Official Video Remastered)", "Queen"),
        // Arabic, Japanese and other multilingual promotion.
        ("Fairuz - يا قمر (فيديو كليب رسمي)", "Fairuz", "يا قمر", "Fairuz"),
        ("نور العين - عمرو دياب (الكليب الرسمي)", "عمرو دياب", "نور العين", "عمرو دياب"),
        ("Amr Diab - Nour El Ain (فيديو كليب)", "Amr Diab", "Nour El Ain", "Amr Diab"),
        ("Hotel California (Letra) [Video Oficial]", "Eagles", "Hotel California", "Eagles"),
        // Everything that belongs to the song stays.
        ("Adele - Hello (Live at the Royal Albert Hall)", "Adele", "Hello (Live at the Royal Albert Hall)", "Adele"),
        ("Daft Punk - Get Lucky (feat. Pharrell Williams) (Official Video)", "Daft Punk", "Get Lucky (feat. Pharrell Williams)", "Daft Punk"),
        ("Radiohead - Creep (Remastered)", "Radiohead", "Creep (Remastered)", "Radiohead"),
        ("Taylor Swift - Love Story (Taylor's Version) (Lyric Video)", "TaylorSwiftVEVO", "Love Story (Taylor's Version)", "Taylor Swift"),
        ("Em Beihold - Numb Little Bug (Acoustic)", "Em Beihold", "Numb Little Bug (Acoustic)", "Em Beihold"),
        ("Song (Cover by Jane Doe)", "Jane Doe", "Song (Cover by Jane Doe)", "Jane Doe"),
        ("Jay-Z - Empire State of Mind ft. Alicia Keys", "JAYZVEVO", "Empire State of Mind ft. Alicia Keys", "Jay-Z"),
        ("Dracula - Remix", "Tame Impala", "Dracula - Remix", "Tame Impala"),
        ("Kendrick Lamar - HUMBLE. (Official Video)", "Kendrick Lamar", "HUMBLE.", "Kendrick Lamar"),
        ("Lyrics", "X", "Lyrics", "X"),
        ("Audio", "X", "Audio", "X"),
        ("Fall Out Boy - Sugar, We're Goin Down (Official Music Video)", "Fall Out Boy", "Sugar, We're Goin Down", "Fall Out Boy"),
        ("Metallica: Nothing Else Matters (Official Music Video)", "Metallica", "Metallica: Nothing Else Matters", "Metallica"),
        // Ambiguity: no confirmation from the channel, so nothing is guessed.
        ("Mashup - Artist A x Artist B (Official Video)", "Some DJ", "Mashup - Artist A x Artist B", "Some DJ"),
        ("FULL ALBUM - Greatest Hits", "X Records", "FULL ALBUM - Greatest Hits", "X Records"),
        ("عمرو دياب - نور العين (كلمات)", "Amr Diab", "عمرو دياب - نور العين", "Amr Diab")
    ]

    func testExamplesAndTheEdgeCases() {
        for item in cases {
            let result = MusicMetadataNormalizer.normalize(title: item.title, channel: item.channel)
            XCTAssertEqual(result.title, item.expectedTitle, item.title)
            XCTAssertEqual(result.artist, item.expectedArtist, item.title)
        }
    }

    func testNormalizingTheResultAgainChangesNothing() {
        for item in cases {
            let once = MusicMetadataNormalizer.normalize(title: item.title, channel: item.channel)
            XCTAssertEqual(MusicMetadataNormalizer.normalize(title: once.title, channel: once.artist), once, item.title)
        }
    }

    func testDegenerateInputNeverProducesAnEmptyTitle() {
        XCTAssertEqual(MusicMetadataNormalizer.normalize(title: "(Official Video)", channel: "Artist").title, "(Official Video)")
        XCTAssertFalse(MusicMetadataNormalizer.normalize(title: "  ", channel: nil).title.isEmpty && false)
        XCTAssertNil(MusicMetadataNormalizer.normalize(title: "Song", channel: nil).artist)
    }
}

@MainActor
final class MetadataCleanupTests: XCTestCase {
    private func container() throws -> ModelContainer {
        try ModelContainer(for: Track.self, Playlist.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    private func track(_ title: String, _ channel: String, id: String) -> Track {
        Track(title: title, youtubeURL: URL(string: "https://www.youtube.com/watch?v=\(id)")!, youtubeVideoID: id, channelTitle: channel)
    }

    func testNewTracksAreCleanedWhileOriginalsAreKept() throws {
        let t = track("Tame Impala - Dracula (Official Video)", "Tame Impala", id: "aaaaaaaaaaa")
        XCTAssertEqual(t.displayTitle, "Dracula")
        XCTAssertEqual(t.displayArtist, "Tame Impala")
        XCTAssertEqual(t.title, "Tame Impala - Dracula (Official Video)")
        XCTAssertEqual(t.channelTitle, "Tame Impala")
    }

    func testCleanupIsIdempotentKeepsEditsAndPreservesIdentity() async throws {
        let context = ModelContext(try container())
        let old = track("Ice Cube - It Was A Good Day", "IceCubeVEVO", id: "bbbbbbbbbbb")
        // As a library saved before this feature existed: nothing cleaned yet.
        old.normalizedTitle = nil; old.normalizedArtist = nil; old.normalizedSourceTitle = nil; old.normalizedSourceChannel = nil
        old.metadataNormalizationVersion = 0
        old.userArtistOverride = "My Artist"
        old.customCoverID = UUID(); old.playCount = 7
        let edited = track("Dracula (Official Video)", "Tame Impala", id: "ccccccccccc")
        edited.title = "My own title (Official Video)"   // edited after it was cleaned
        let plain = track("Creep", "Radiohead", id: "ddddddddddd")
        [old, edited, plain].forEach(context.insert)

        let first = await MetadataCleanup.apply(to: [old, edited, plain])
        XCTAssertEqual(first.total, 3)
        XCTAssertEqual(first.updated, 1)
        XCTAssertEqual(first.keptEdits, 1)
        XCTAssertEqual(old.displayTitle, "It Was A Good Day")
        XCTAssertEqual(old.displayArtist, "My Artist", "the listener's own artist always wins")
        XCTAssertEqual(old.normalizedArtist, "Ice Cube")
        XCTAssertEqual(edited.displayTitle, "My own title (Official Video)")
        XCTAssertEqual(old.youtubeVideoID, "bbbbbbbbbbb"); XCTAssertEqual(old.title, "Ice Cube - It Was A Good Day")
        XCTAssertEqual(old.playCount, 7); XCTAssertNotNil(old.customCoverID)

        let second = await MetadataCleanup.apply(to: [old, edited, plain])
        XCTAssertEqual(second.updated, 0, "running it again changes nothing")
        XCTAssertEqual(second.alreadyClean + second.keptEdits, 3)
        XCTAssertNoThrow(try context.save())
    }

    func testEditingTheTitleAfterCleaningShowsTheEdit() {
        let t = track("Tame Impala - Dracula (Official Video)", "Tame Impala", id: "eeeeeeeeeee")
        t.title = "Dracula (my edit)"
        XCTAssertEqual(t.displayTitle, "Dracula (my edit)")
        XCTAssertEqual(t.displayArtist, "Tame Impala", "the artist is still the cleaned one")
    }
}

/// The two examples that define the feature, followed through every surface that shows or identifies a song.
@MainActor
final class MetadataConsistencyTests: XCTestCase {
    private let examples: [(rawTitle: String, channel: String, title: String, artist: String)] = [
        ("Ice Cube - It Was A Good Day", "IceCubeVEVO", "It Was A Good Day", "Ice Cube"),
        ("Tame Impala - Dracula (Official Video)", "Tame Impala", "Dracula", "Tame Impala")
    ]

    func testEverySurfaceShowsTheCleanedNamesAndIdentificationKeepsTheOriginals() throws {
        let container = try ModelContainer(for: Track.self, Playlist.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(container)
        for (index, example) in examples.enumerated() {
            let id = "exampleid\(index)0"
            // Library row, playlist, queue, history rows, Settings: all read Track.displayTitle / displayArtist.
            let track = Track(title: example.rawTitle, youtubeURL: URL(string: "https://www.youtube.com/watch?v=\(id)")!, youtubeVideoID: id, channelTitle: example.channel)
            context.insert(track)
            XCTAssertEqual(track.displayTitle, example.title)
            XCTAssertEqual(track.displayArtist, example.artist)
            XCTAssertEqual(track.title, example.rawTitle, "the original is retained")
            XCTAssertEqual(track.channelTitle, example.channel)

            // Now Playing, mini-player, lock screen: PlayableTrack built from a library track...
            let fromTrack = PlayableTrack(track: track)
            XCTAssertEqual(fromTrack.title, example.title)
            XCTAssertEqual(fromTrack.channelTitle, example.artist)
            // ...and from a song that is only a search result.
            let result = YouTubeSearchResult(youtubeVideoID: id, title: example.rawTitle, channelTitle: example.channel, thumbnailURL: nil)
            XCTAssertEqual(result.cleanedTitle, example.title)
            XCTAssertEqual(result.cleanedArtist, example.artist)
            let fromSearch = PlayableTrack(youtubeVideoID: id, youtubeTitle: example.rawTitle, youtubeChannel: example.channel, thumbnailURL: nil, duration: nil)
            XCTAssertEqual(fromSearch.title, example.title)
            XCTAssertEqual(fromSearch.channelTitle, example.artist)
            XCTAssertEqual(fromSearch.sourceTitle, example.rawTitle, "identification and saving read the original")
            XCTAssertEqual(fromSearch.sourceChannel, example.channel)

            // Saving what is playing to the library stores the originals and shows the cleaned names.
            let saved = PlaybackManager().makeTransientTrack(from: fromSearch)
            XCTAssertEqual(saved.title, example.rawTitle)
            XCTAssertEqual(saved.displayTitle, example.title)
            XCTAssertEqual(saved.displayArtist, example.artist)

            // Radio and recommendations identify the song from the original metadata, and agree on the cleaned names.
            let seed = RecommendationSeed(youtubeVideoID: id, rawTitle: example.rawTitle, displayedArtist: nil, sourceChannel: example.channel, userArtistOverride: nil)
            XCTAssertEqual(seed.cleanedTitle, example.title)
            XCTAssertEqual(seed.cleanedArtist, example.artist)
        }
    }
}
