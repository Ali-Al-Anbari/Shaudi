import Foundation
import SwiftData
import XCTest
@testable import Shaudi

// Phase 2: genre enrichment from ListenBrainz and MusicBrainz, without Last.fm.
private nonisolated func metadata(genres: [(String, Int)], plain: [String] = []) -> ListenBrainzRecordingMetadata {
    var rows: [[String: Any]] = genres.map { ["tag": $0.0, "count": $0.1, "genre_mbid": UUID().uuidString] }
    rows += plain.map { ["tag": $0, "count": 1] }
    return ListenBrainzRecordingMetadata(json: [
        "recording": ["name": "Song"],
        "artist": ["name": "Artist", "artists": [["artist_mbid": UUID().uuidString, "area": "Egypt", "begin_year": 2000]]],
        "tag": ["artist": rows]
    ])!
}

@MainActor
final class GenreEnrichmentTests: XCTestCase {
    private func track(_ artist: String, _ title: String) -> Track {
        let id = UUID().uuidString
        return Track(
            title: title, youtubeURL: URL(string: "https://www.youtube.com/watch?v=\(id)")!, youtubeVideoID: id,
            dateAdded: .now, channelTitle: artist, thumbnailURL: nil, duration: 200, metadataLastRefreshed: .now,
            authoritativeRecommendationTitle: title, authoritativeRecommendationArtist: artist
        )
    }

    // MARK: Genres

    func testCuratedGenresKeepTheirOwnNameInAnyScriptAndFamiliesFold() {
        XCTAssertEqual(GenreTagNormalizer.normalizedGenre(for: "شعبي", isCurated: true), "شعبي")
        XCTAssertEqual(GenreTagNormalizer.normalizedGenre(for: "Türk halk müziği", isCurated: true), "Türk Halk Müziği")
        XCTAssertEqual(GenreTagNormalizer.normalizedGenre(for: "glam rock", isCurated: true), "Rock")
        XCTAssertEqual(GenreTagNormalizer.normalizedGenre(for: "conscious hip hop", isCurated: true), "Hip-Hop")
        XCTAssertEqual(GenreTagNormalizer.normalizedGenre(for: "arabic pop", isCurated: true), "Arabic Pop")
        XCTAssertEqual(GenreTagNormalizer.normalizedGenre(for: "k-pop", isCurated: true), "K-Pop")
        XCTAssertEqual(GenreTagNormalizer.normalizedGenre(for: "contemporary r&b", isCurated: true), "R&B")
        XCTAssertEqual(GenreTagNormalizer.normalizedGenre(for: "anatolian rock", isCurated: true), "Anatolian Rock")
        XCTAssertEqual(GenreTagNormalizer.normalizedGenre(for: "arabic"), "Arabic")
        // Free-form tags still need to be a known genre.
        XCTAssertNil(GenreTagNormalizer.normalizedGenre(for: "seen live", isCurated: false))
        XCTAssertNil(GenreTagNormalizer.normalizedGenre(for: "شعبي"))
    }

    func testArabicGenresSurviveIntoTheTopThree() {
        let genres = GenreTagNormalizer.normalizedGenres(from: [
            GenreTag(name: "شعبي", weight: 30, isCurated: true),
            GenreTag(name: "pop", weight: 20, isCurated: true),
            GenreTag(name: "american", weight: 90)
        ])
        XCTAssertEqual(genres, ["شعبي", "Pop"])
    }

    private func services(
        search: [ListenBrainzSimilarRecording] = [],
        meta: [UUID: ListenBrainzRecordingMetadata] = [:],
        profile: MusicBrainzArtistProfile? = nil,
        genres: [GenreTag] = [],
        calls: Calls = Calls()
    ) -> OpenGenreTagService.Services {
        .init(
            searchRecordings: { _ in calls.add("search"); return search },
            recordingMetadata: { _ in calls.add("metadata"); return meta },
            artistProfile: { _ in calls.add("profile"); return profile },
            artistGenres: { _ in calls.add("genres"); return genres }
        )
    }

    final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var names: [String] = []
        func add(_ name: String) { lock.lock(); names.append(name); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return names }
    }

    func testGenresComeFromListenBrainzWithoutTouchingMusicBrainz() async throws {
        let mbid = UUID()
        let calls = Calls()
        let row = ListenBrainzSimilarRecording(recordingMBID: mbid, title: "Song", artist: "Artist", artistMBIDs: nil, score: nil)
        let service = OpenGenreTagService(services: services(
            search: [row], meta: [mbid: metadata(genres: [("shaabi", 20), ("pop", 5)], plain: ["egyptian"])], calls: calls
        ))
        let tags = try await service.topTags(artist: "Artist", title: "Song")
        XCTAssertEqual(tags.map(\.name), ["shaabi", "pop"])
        XCTAssertTrue(tags.allSatisfy(\.isCurated))
        XCTAssertEqual(calls.all, ["search", "metadata"])
    }

    func testGenresFallBackToMusicBrainzWhenListenBrainzCannotPlaceTheSong() async throws {
        let calls = Calls()
        let profile = MusicBrainzArtistProfile(mbid: UUID(), name: "Fairuz", aliases: [], country: "LB", tags: ["lebanese"])
        let service = OpenGenreTagService(services: services(
            profile: profile, genres: [GenreTag(name: "arabic pop", weight: 3, isCurated: true)], calls: calls
        ))
        let tags = try await service.topTags(artist: "فيروز", title: "سألوني الناس")
        XCTAssertEqual(tags.map(\.name), ["arabic pop"])
        XCTAssertEqual(calls.all, ["search", "profile", "genres"])
    }

    func testUnknownArtistHasNoGenresAndOutagesAreErrorsNotEmptyResults() async throws {
        let none = OpenGenreTagService(services: services())
        let empty = try await none.topTags(artist: "Nobody", title: "Nothing")
        XCTAssertEqual(empty, [])

        struct Down: Error {}
        var down = services()
        down.searchRecordings = { _ in throw Down() }
        do {
            _ = try await OpenGenreTagService(services: down).topTags(artist: "A", title: "B")
            XCTFail("an outage must not be cached as an empty genre list")
        } catch is Down {}
    }

    func testBackfillTagsListenedSongsOnceAndSkipsUnlistenedOnes() async throws {
        let container = try ModelContainer(for: Track.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let listened = track("Artist", "Heard")
        listened.totalListenedDuration = 120
        let unheard = track("Artist", "Unheard")
        [listened, unheard].forEach(container.mainContext.insert)
        let fetcher = FakeGenreTagFetcher(result: .success([GenreTag(name: "pop", weight: 9, isCurated: true)]))

        await GenreBackfill.run(tracks: [listened, unheard], fetcher: fetcher, allowsWork: { true })
        await GenreBackfill.run(tracks: [listened, unheard], fetcher: fetcher, allowsWork: { true })

        XCTAssertEqual(listened.cachedGenreTags, ["Pop"])
        XCTAssertTrue(unheard.cachedGenreTags.isEmpty)
        let calls = await fetcher.calls()
        XCTAssertEqual(calls, 1)
    }
}
