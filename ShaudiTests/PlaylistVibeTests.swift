import Foundation
import SwiftData
import XCTest
@testable import Shaudi

// Phase 2: playlist vibes on the shared engine. Mock transports and in-memory stores only.
private nonisolated func vec(_ pairs: (String, Double)...) -> [String: Double] {
    Dictionary(uniqueKeysWithValues: pairs)
}

@MainActor
final class PlaylistVibeTests: XCTestCase {
    // MARK: Vibe clustering

    func testDistinctNeighbourhoodsFormSeparateVibesAndSimilarOnesMerge() {
        let rock = ["a:a", "a:b", "tag:rock"].map { ($0, 1.0) }
        let tarab = ["a:x", "a:y", "tag:tarab"].map { ($0, 1.0) }
        let vectors = [
            Dictionary(uniqueKeysWithValues: rock), Dictionary(uniqueKeysWithValues: rock + [("a:c", 1)]),
            Dictionary(uniqueKeysWithValues: tarab), Dictionary(uniqueKeysWithValues: tarab + [("a:z", 1)])
        ]
        let clusters = PlaylistVibeClustering.clusters(of: vectors, weights: [1, 1, 1, 1])
        XCTAssertEqual(clusters[0], clusters[1])
        XCTAssertEqual(clusters[2], clusters[3])
        XCTAssertNotEqual(clusters[0], clusters[2])

        let coherent = PlaylistVibeClustering.clusters(of: [vectors[0], vectors[1]], weights: [1, 1])
        XCTAssertEqual(Set(coherent).count, 1)
    }

    func testNeverMoreThanThreeVibesAndEmptyNeighbourhoodsAreIgnored() {
        let vectors = (0..<5).map { vec(("a:\($0)", 1)) } + [[:]]
        let clusters = PlaylistVibeClustering.clusters(of: vectors, weights: [Double](repeating: 1, count: 6))
        XCTAssertLessThanOrEqual(Set(clusters.filter { $0 >= 0 }).count, 3)
        XCTAssertEqual(clusters.last, -1)
    }

    func testBiggestVibeGetsTheLowestClusterNumber() {
        let vectors = [vec(("a:1", 1)), vec(("a:2", 1))]
        XCTAssertEqual(PlaylistVibeClustering.clusters(of: vectors, weights: [1, 5]), [1, 0])
    }

    // MARK: Calibration

    private func items(_ spec: [(Double, [Double], String)]) -> [PlaylistVibeClustering.Item] {
        spec.map { .init(score: $0.0, affinity: $0.1, artistKey: $0.2) }
    }

    func testCalibratedOrderFollowsThePlaylistMixtureInsteadOfTheTopScoresAlone() {
        // Vibe A is 70% of the playlist and scores higher; vibe B is 30% and scores lower.
        var spec: [(Double, [Double], String)] = (0..<10).map { (0.95 - Double($0) * 0.01, [1, 0], "a\($0)") }
        spec += (0..<5).map { (0.70 - Double($0) * 0.01, [0, 1], "b\($0)") }
        let order = PlaylistVibeClustering.order(items(spec), share: [0.7, 0.3], playlistArtistCounts: [:])
        let topSix = order.prefix(6)
        let fromB = topSix.filter { $0 >= 10 }.count
        XCTAssertTrue((1...3).contains(fromB), "vibe B holds 30% of the playlist, got \(fromB) of 6")
        XCTAssertGreaterThanOrEqual(topSix.filter { $0 < 10 }.count, 3)
        XCTAssertEqual(Set(order).count, 15)
    }

    func testSingleVibeKeepsRelevanceOrderAndHoldsBackArtistsThePlaylistAlreadyHas() {
        let order = PlaylistVibeClustering.order(
            items([(0.90, [1], "crowded"), (0.88, [1], "fresh"), (0.50, [1], "other")]),
            share: [1], playlistArtistCounts: ["crowded": 1]
        )
        XCTAssertEqual(order, [1, 0, 2])
        let plain = PlaylistVibeClustering.order(items([(0.9, [1], "x"), (0.8, [1], "y")]), share: [1], playlistArtistCounts: [:])
        XCTAssertEqual(plain, [0, 1])
    }

    // MARK: Service

    private func track(_ artist: String, _ title: String) -> Track {
        let id = UUID().uuidString
        return Track(
            title: title, youtubeURL: URL(string: "https://www.youtube.com/watch?v=\(id)")!, youtubeVideoID: id,
            dateAdded: .now, channelTitle: artist,
            thumbnailURL: nil, duration: 200, metadataLastRefreshed: .now,
            authoritativeRecommendationTitle: title, authoritativeRecommendationArtist: artist
        )
    }

    func testEclecticPlaylistSurfacesBothVibesInProportionToTheMix() async throws {
        let container = try ModelContainer(for: Track.self, Playlist.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        var tracks: [Track] = []
        for i in 0..<6 { tracks.append(track("Rock Artist \(i)", "Rock Song \(i)")) }
        for i in 0..<3 { tracks.append(track("Tarab Artist \(i)", "Tarab Song \(i)")) }
        tracks.forEach(container.mainContext.insert)

        let suite = "shaudi.tests.phase2.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let defaults = UserDefaults(suiteName: suite)!
        let service = PlaylistRecommendationService(
            similarTracks: { artist, _, _, _ in
                let rock = artist.hasPrefix("Rock")
                var features = RecommendationCandidateFeatures()
                features.tags = [rock ? "rock" : "tarab"]
                return (0..<12).map { index in
                    LastFMSimilarTrack(
                        artist: rock ? "Neighbour R\(artist.last!)\(index)" : "Neighbour T\(artist.last!)\(index)",
                        title: "Song \(index)", match: (rock ? 0.9 : 0.6) - Double(index) * 0.01, url: nil, features: features
                    )
                }
            },
            safeResolve: { _ in nil },
            officialResolve: { _ in nil },
            feedbackStore: RecommendationFeedbackStore(defaults: defaults),
            personalizationStore: RecommendationPersonalizationStore(),
            rejectionStore: PlaylistRejectionStore(defaults: defaults),
            cache: PlaylistRecommendationCache()
        )
        let profile = PlaylistVibeProfile.build(from: tracks)
        XCTAssertEqual(profile.representativeAnchors.count, 8)
        let ranked = try await service.fetchAndRankCandidates(profile: profile)
        let topSix = ranked.prefix(6)
        let tarab = topSix.filter { $0.identity.artist.lowercased().hasPrefix("neighbour t") }.count
        XCTAssertGreaterThanOrEqual(tarab, 1, "the smaller vibe must still be represented")
        XCTAssertLessThanOrEqual(tarab, 3, "and must not take over")
    }
}
