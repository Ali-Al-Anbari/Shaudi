import XCTest
@testable import Shaudi

@MainActor
final class PlaylistSearchTests: XCTestCase {
    private func track(_ title: String, _ artist: String) -> Track {
        Track(title: title, youtubeURL: URL(string: "https://youtu.be/x")!, youtubeVideoID: UUID().uuidString, channelTitle: artist)
    }

    func testFindsByTitleOrArtistAndKeepsTheOrder() {
        let songs = [track("Starlight Express", "Muse"), track("Creep", "Radiohead"), track("Star", "Radiohead"), track("Déjà Vu", "Beyoncé"), track("نسم علينا الهوى", "فيروز")]
        let search = PlaylistSearch()
        func found(_ text: String) -> [String] { search.songs(in: songs, matching: text).map(\.displayTitle) }
        XCTAssertEqual(found("star"), ["Starlight Express", "Star"], "the better match does not jump ahead")
        XCTAssertEqual(found("radiohead"), ["Creep", "Star"])
        XCTAssertEqual(found("radiohead star"), ["Star"])
        XCTAssertEqual(found("beyonce"), ["Déjà Vu"])
        XCTAssertEqual(found("فيروز"), ["نسم علينا الهوى"])
        XCTAssertEqual(found("radiohaed"), ["Creep", "Star"], "a slip of the finger is forgiven")
        XCTAssertEqual(found("zebra"), [])
        XCTAssertEqual(found("  ").count, songs.count)
    }

    func testAThousandSongsAnswerWithinAFrameOrTwo() {
        let songs = (0..<1_000).map { track("Song number \($0) of the night", "Artist \($0 % 80)") }
        let search = PlaylistSearch()
        _ = search.songs(in: songs, matching: "n")
        let start = ContinuousClock.now
        XCTAssertFalse(search.songs(in: songs, matching: "night 7").isEmpty)
        let time = ContinuousClock.now - start
        print("[PlaylistSearch] 1000 songs: \(time)")
        XCTAssertLessThan(time, .milliseconds(400), "debug build on a busy Mac")
    }
}
