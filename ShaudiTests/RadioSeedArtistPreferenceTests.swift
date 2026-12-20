import XCTest
@testable import Shaudi

final class RadioSeedArtistPreferenceTests: XCTestCase {
    private func track(_ artist: String, _ title: String, _ match: Double) -> LastFMSimilarTrack {
        LastFMSimilarTrack(artist: artist, title: title, match: match, url: nil)
    }
    private var pool: [LastFMSimilarTrack] {
        // Seed artists "A" and "B" (a two-seed station) among strangers.
        (0..<20).map { i in
            let artist = i % 5 == 0 ? "A" : (i % 7 == 0 ? "B" : "Other\(i)")
            return track(artist, "s\(i)", 0.95 - Double(i) * 0.02)
        }
    }
    private let seeds: Set<String> = ["a", "b"]
    private func share(_ tracks: [LastFMSimilarTrack], top n: Int = 8) -> Int {
        tracks.sorted { $0.match > $1.match }.prefix(n).filter { ["A", "B"].contains($0.artist) }.count
    }

    func testNeutralLeavesRankingUntouched() {
        XCTAssertEqual(RadioSeedArtistPreference.apply(to: pool, preference: 0.5, seedArtistKeys: seeds), pool)
        XCTAssertEqual(RadioSeedArtistPreference.apply(to: pool, preference: 0.51, seedArtistKeys: seeds), pool)
    }

    func testSeedShareFallsAndRisesMonotonicallyAcrossTheRange() {
        let extra = (0..<6).map { track($0 % 2 == 0 ? "A" : "B", "top\($0)", 0.6 - Double($0) * 0.015) }
        let shares = stride(from: 0.0, through: 1.0, by: 0.125).map {
            share(RadioSeedArtistPreference.apply(to: pool, preference: $0, seedArtistKeys: seeds, extra: extra))
        }
        XCTAssertEqual(shares, shares.sorted(), "\(shares)")
        XCTAssertEqual(shares.first, 0)
        XCTAssertEqual(shares.last, 8, "at 100% the top of the list is the seed artists")
        XCTAssertGreaterThan(shares[6], shares[4])   // 0.75 beats 0.5
        XCTAssertLessThan(shares[2], shares[4])      // 0.25 below 0.5
    }

    func testZeroExcludesSeedArtistsEvenWhenNothingIsLeft() {
        let out = RadioSeedArtistPreference.apply(to: pool, preference: 0, seedArtistKeys: seeds)
        XCTAssertFalse(out.contains { ["A", "B"].contains($0.artist) })
        XCTAssertTrue(RadioSeedArtistPreference.apply(to: [track("A", "x", 0.9)], preference: 0, seedArtistKeys: seeds).isEmpty)
        XCTAssertFalse(RadioSeedArtistPreference.apply(to: pool, preference: 0.01, seedArtistKeys: seeds).isEmpty)
    }

    func testFullPreferenceIsExclusiveWithNoSpacingAndIncludesEverySeedArtist() {
        let extra = (0..<10).map { track($0 < 7 ? "A" : "B", "top\($0)", 0.6 - Double($0) * 0.01) }
        let out = RadioSeedArtistPreference.apply(to: pool, preference: 1, seedArtistKeys: seeds, extra: extra)
        XCTAssertTrue(out.allSatisfy { ["A", "B"].contains($0.artist) }, "no unrelated artist, ever")
        XCTAssertEqual(Set(out.map(\.artist)), ["A", "B"])
        let order = out.sorted { $0.match > $1.match }.map(\.artist)
        XCTAssertTrue(zip(order, order.dropFirst()).contains { $0 == $1 }, "back-to-back is allowed at 100%")
        // Out of songs: the list simply shrinks (the service reports it) and nothing else is substituted.
        XCTAssertTrue(RadioSeedArtistPreference.apply(to: [track("Z", "z", 0.9)], preference: 1, seedArtistKeys: seeds).isEmpty)
        XCTAssertTrue(RadioSeedArtistPreference.isExclusive(1))
        XCTAssertFalse(RadioSeedArtistPreference.isExclusive(0.99))
        XCTAssertTrue(RadioSeedArtistPreference.apply(to: pool, preference: 0.99, seedArtistKeys: seeds).contains { $0.artist.hasPrefix("Other") })
    }

    func testHighPreferenceAddsSeedSongsWithoutDuplicatesAndBothSeedsAppear() {
        let extra = [track("A", "s0", 0.6), track("B", "new", 0.55), track("Stranger", "n", 0.9)]
        let out = RadioSeedArtistPreference.apply(to: pool, preference: 1, seedArtistKeys: seeds, extra: extra)
        XCTAssertEqual(out.filter { $0.title == "s0" }.count, 1)
        XCTAssertTrue(out.contains { $0.title == "new" })
        XCTAssertFalse(out.contains { $0.title == "n" }, "only seed artists' songs may be added")
    }

    func testPersistenceIsIndependentOfPresetsAndOldDataStillDecodes() throws {
        var t = RadioTuning.standard
        t.seedArtistPreference = 0.9
        for preset in RadioPreset.allCases { XCTAssertEqual(t.applying(preset).seedArtistPreference, 0.9) }
        XCTAssertTrue(t.matchesPreset, "the slider never makes a preset look adjusted")
        XCTAssertFalse(t.sameRanking(as: .standard), "changing it must trigger a refresh of what is next")
        XCTAssertEqual(try JSONDecoder().decode(RadioTuning.self, from: JSONEncoder().encode(t)).seedArtistPreference, 0.9)
        let old = #"{"preset":"discovery","closeness":0.35,"variety":0.7}"#.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(RadioTuning.self, from: old)
        XCTAssertEqual(decoded.seedArtistPreference, 0.5)
        XCTAssertEqual(decoded.closeness, 0.35)
        var wild = t; wild.seedArtistPreference = 7
        XCTAssertEqual(wild.clamped.seedArtistPreference, 1)
    }

    func testEnginePenaltyFadesSoItCannotFightTheSlider() {
        var t = RadioTuning.standard
        let base = RadioRankingProfile(t).seedArtistPenalty
        t.seedArtistPreference = 1
        XCTAssertEqual(RadioRankingProfile(t).seedArtistPenalty, 0)
        t.seedArtistPreference = 0.2
        XCTAssertEqual(RadioRankingProfile(t).seedArtistPenalty, base)
    }

    func testHighPreferenceSpacesTheSeedArtistInsteadOfBlockingThemTogether() {
        // One seed artist with plenty of songs: the repetition rule must hold until the very top of the slider.
        let extra = (0..<15).map { track("A", "top\($0)", 0.6 - Double($0) * 0.01) }
        func longestRun(_ preference: Double) -> Int {
            let out = RadioSeedArtistPreference.apply(to: pool, preference: preference, seedArtistKeys: ["a"], extra: extra)
                .sorted { $0.match > $1.match }.prefix(12).map(\.artist)
            var best = 0, run = 0, last = ""
            for artist in out { run = artist == last ? run + 1 : 1; last = artist; best = max(best, run) }
            return best
        }
        XCTAssertEqual(longestRun(0.75), 1)
        XCTAssertLessThanOrEqual(longestRun(0.99), 2)
        let top = RadioSeedArtistPreference.apply(to: pool, preference: 0.99, seedArtistKeys: ["a"], extra: extra)
            .sorted { $0.match > $1.match }.prefix(12)
        XCTAssertGreaterThanOrEqual(top.filter { $0.artist == "A" }.count, 7, "heavily favoured means the majority")
    }
}
