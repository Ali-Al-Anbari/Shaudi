import SwiftData
import XCTest
@testable import Shaudi

@MainActor
final class PlaylistPreResolutionTests: XCTestCase {
    private func track(_ id: String) -> Track {
        Track(title: id, youtubeURL: URL(string: "https://www.youtube.com/watch?v=\(id)")!, youtubeVideoID: id, duration: 215)
    }

    private func makePlaylist() throws -> (Playlist, ModelContainer) {
        let container = try ModelContainer(for: Track.self, Playlist.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let playlist = Playlist(name: "P")
        container.mainContext.insert(playlist)
        return (playlist, container)
    }

    private func signedURL() -> URL {
        URL(string: "https://rr.example.test/videoplayback?expire=\(Int(Date.now.addingTimeInterval(6 * 3600).timeIntervalSince1970))")!
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    private final class Recorder { var ids: [String] = [] }

    private func ids(_ tracks: [Track]) -> [String] { tracks.map(\.youtubeVideoID) }

    func testOpeningAPlaylistResolvesTheFirstTwoOfEachOrderOnceAndLeavesTheQueueAlone() async throws {
        let (playlist, container) = try makePlaylist()
        withExtendedLifetime(container) {}
        let tracks = (0..<8).map { track("song\($0)aaaaaa") }
        let recorder = Recorder()
        let manager = PlaybackManager()
        manager.testPreResolutionConditions = PreResolutionConditions()
        manager.testStreamURLProvider = { [signed = signedURL()] id in recorder.ids.append(id); return signed }
        let other = ["x1", "x2", "x3"].map(track)
        manager.seedQueueForTesting(tracks: other, currentIndex: 1)

        manager.preResolvePlaylistHeads(tracks, playlistID: playlist.persistentModelID)
        let shuffled = manager.predeterminedShuffleOrder(tracks, playlistID: playlist.persistentModelID)
        let expected = Set(ids(Array(tracks.prefix(2))) + ids(Array(shuffled.prefix(2))))
        XCTAssertLessThanOrEqual(expected.count, 4)

        await waitUntil { Set(recorder.ids) == expected }
        XCTAssertEqual(Set(recorder.ids), expected)
        XCTAssertEqual(recorder.ids.count, expected.count, "overlap between the two orders is resolved once")
        XCTAssertEqual(manager.queue.map(\.youtubeVideoID), ["x1", "x2", "x3"], "opening a playlist never modifies the queue")
        XCTAssertEqual(manager.currentIndex, 1)
    }

    func testShuffleStartsExactlyTheOrderThatWasPreResolved() async throws {
        let (playlist, container) = try makePlaylist()
        withExtendedLifetime(container) {}
        let id = playlist.persistentModelID
        let tracks = (0..<8).map { track("song\($0)bbbbbb") }
        let manager = PlaybackManager()
        manager.testStreamURLProvider = { _ in try await Task.sleep(for: .seconds(60)); return URL(string: "https://example.invalid")! }
        if !manager.isShuffleEnabled { manager.toggleShuffle() }
        defer { if manager.isShuffleEnabled { manager.toggleShuffle() }; manager.stop() }

        manager.preResolvePlaylistHeads(tracks, playlistID: id)
        let planned = ids(manager.predeterminedShuffleOrder(tracks, playlistID: id))
        XCTAssertEqual(ids(manager.predeterminedShuffleOrder(tracks, playlistID: id)), planned, "reopening keeps the order")

        manager.restartPlaylist(tracks, playlistID: id)
        XCTAssertEqual(manager.queue.map(\.youtubeVideoID), planned, "Shuffle plays the predetermined order, not a reshuffle")
        XCTAssertEqual(manager.currentIndex, 0)

        let next = ids(manager.predeterminedShuffleOrder(tracks, playlistID: id))
        XCTAssertNotEqual(next, planned, "a new shuffle session gets a fresh random order")
    }

    func testPlanFollowsPlaylistChangesWithoutReshuffling() throws {
        let (playlist, container) = try makePlaylist()
        withExtendedLifetime(container) {}
        let id = playlist.persistentModelID
        let tracks = (0..<6).map { track("song\($0)cccccc") }
        let manager = PlaybackManager()
        let first = ids(manager.predeterminedShuffleOrder(tracks, playlistID: id))

        let removed = first[2]
        let afterRemoval = ids(manager.predeterminedShuffleOrder(tracks.filter { $0.youtubeVideoID != removed }, playlistID: id))
        XCTAssertEqual(afterRemoval, first.filter { $0 != removed })

        let added = track("newsongaaaaa")
        let afterAdd = ids(manager.predeterminedShuffleOrder(tracks.filter { $0.youtubeVideoID != removed } + [added], playlistID: id))
        XCTAssertEqual(Array(afterAdd.dropLast()), afterRemoval)
        XCTAssertEqual(afterAdd.last, "newsongaaaaa")
    }

    func testRegularPlayStillStartsThePlaylistInOrder() async throws {
        let (playlist, container) = try makePlaylist()
        withExtendedLifetime(container) {}
        let tracks = (0..<5).map { track("song\($0)dddddd") }
        let manager = PlaybackManager()
        manager.testStreamURLProvider = { _ in try await Task.sleep(for: .seconds(60)); return URL(string: "https://example.invalid")! }
        if manager.isShuffleEnabled { manager.toggleShuffle() }
        defer { manager.stop() }
        manager.preResolvePlaylistHeads(tracks, playlistID: playlist.persistentModelID)
        manager.restartPlaylist(tracks, playlistID: playlist.persistentModelID)
        XCTAssertEqual(manager.queue.map(\.youtubeVideoID), ids(tracks))
    }
}
