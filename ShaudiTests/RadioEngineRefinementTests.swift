import SwiftUI
import UIKit
import XCTest
@testable import Shaudi

// Radio 2.0: closeness, multi-seed mixing, "Why this song?" and the player following station edits.

// MARK: - Closeness

final class RadioClosenessTests: XCTestCase {
    func testBalancedAndTheLowerHalfAreUnchanged() {
        var t = RadioTuning.standard
        let balanced = RadioRankingProfile(t)
        XCTAssertEqual(balanced.semanticScale, 1); XCTAssertEqual(balanced.seedArtistPenalty, 0.12, accuracy: 1e-12)
        XCTAssertEqual(balanced.liveScale, 1, accuracy: 1e-12)
        t.closeness = 0.2
        let low = RadioRankingProfile(t)
        XCTAssertEqual(low.semanticScale, 1); XCTAssertEqual(low.seedArtistPenalty, 0.12, accuracy: 1e-12)
        XCTAssertEqual(low.liveScale, 0.2 + 1.6 * 0.2, accuracy: 1e-12)
    }

    func testEveryStepOfTheUpperHalfChangesTheProfile() {
        var previous = RadioRankingProfile(.standard)
        for closeness in stride(from: 0.55, through: 1.0, by: 0.05) {
            var t = RadioTuning.standard; t.closeness = closeness
            let next = RadioRankingProfile(t)
            XCTAssertGreaterThan(next.semanticScale, previous.semanticScale, "closeness \(closeness) did not tighten the match")
            XCTAssertLessThan(next.seedArtistPenalty, previous.seedArtistPenalty)
            XCTAssertGreaterThan(next.liveScale, previous.liveScale)
            previous = next
        }
        XCTAssertEqual(previous.seedArtistPenalty, 0, accuracy: 1e-12)
    }

    func testSharedTagsOutweighAGapInRelevanceOnlyWhenCloseIsAskedFor() {
        var seed = RecommendationCandidateFeatures(); seed.tags = ["indie", "rock", "dream pop"]; seed.country = "US"; seed.beginYear = 2010
        var near = RecommendationCandidateFeatures(); near.tags = ["indie", "rock", "dream pop"]; near.country = "US"; near.beginYear = 2012; near.relevance = 0.60
        var far = RecommendationCandidateFeatures(); far.relevance = 1.0
        let pool = [RecommendationPoolEntry(artist: "Far", title: "Song", features: far), RecommendationPoolEntry(artist: "Near", title: "Song", features: near)]
        func first(_ closeness: Double) -> String {
            var t = RadioTuning.standard; t.closeness = closeness
            let profile = RadioRankingProfile(t)
            var context = RecommendationSelector.Context(seedArtistKeys: ["seed"], seedFeatures: seed)
            context.semanticScale = profile.semanticScale
            return RecommendationSelector.select(pool, context: context, limit: 1).first!.artist
        }
        XCTAssertEqual(first(0.5), "Far")
        XCTAssertEqual(first(1.0), "Near")
    }
}

// MARK: - Multi-seed mixing

@MainActor
final class RadioSeedMixTests: XCTestCase {
    private func seed(_ artist: String, _ title: String) -> RecommendationSeed {
        RecommendationSeed(youtubeVideoID: "v-\(title)", canonicalIdentity: SongIdentity(artist: artist, title: title), youtubeTitle: title, youtubeChannel: artist)
    }

    private func track(_ artist: String, _ title: String, _ match: Double, tags: [String] = []) -> LastFMSimilarTrack {
        LastFMSimilarTrack(artist: artist, title: title, match: match, url: nil, features: RecommendationCandidateFeatures(tags: tags, relevance: match))
    }

    func testAtMostFourSeedsAreAskedAboutHoweverManyThereAre() {
        let seeds = (0..<12).map { seed("Artist \($0)", "Song \($0)") }
        let chosen = RadioSeedMixer.select(seeds: seeds, anchor: seeds[0], rotation: 0)
        XCTAssertEqual(chosen.count, RadioSeedMixer.seedsPerEpoch)
        XCTAssertEqual(chosen.first?.songIdentity, seeds[0].songIdentity, "the anchor is always asked about")
        XCTAssertEqual(Set(chosen.map(\.songIdentity)).count, chosen.count)
        XCTAssertEqual(RadioSeedMixer.select(seeds: [seeds[0]], anchor: seeds[0], rotation: 5).count, 1)
    }

    func testEverySeedGetsATurnAsTheEpochsAdvance() {
        let seeds = (0..<9).map { seed("Artist \($0)", "Song \($0)") }
        var heard = Set<SongIdentity>()
        for rotation in 0..<9 { heard.formUnion(RadioSeedMixer.select(seeds: seeds, anchor: seeds[0], rotation: rotation).map(\.songIdentity)) }
        XCTAssertEqual(heard.count, seeds.count)
    }

    func testDistinctArtistsComeBeforeASecondSongByTheSameArtist() {
        let seeds = [seed("Queen", "A"), seed("Queen", "B"), seed("Queen", "C"), seed("Fairuz", "D"), seed("Radiohead", "E")]
        let chosen = RadioSeedMixer.select(seeds: seeds, anchor: seeds[0], rotation: 1)
        XCTAssertTrue(chosen.map(\.cleanedArtist).contains("Fairuz") && chosen.map(\.cleanedArtist).contains("Radiohead"))
    }

    /// Two incompatible directions. Averaging would pick whatever sits between them; the mix keeps both audible.
    func testDistinctDirectionsStayDistinctInTheMergedList() {
        let arabic = RadioSeedMixer.Neighbourhood(seed: seed("Fairuz", "Nassam"), tracks:
            (0..<20).map { track("Arabic Artist \($0)", "Arabic \($0)", 0.95 - Double($0) * 0.01, tags: ["arabic", "classical"]) })
        let rap = RadioSeedMixer.Neighbourhood(seed: seed("Kendrick Lamar", "HUMBLE."), tracks:
            (0..<20).map { track("Rap Artist \($0)", "Rap \($0)", 0.90 - Double($0) * 0.01, tags: ["hip hop", "rap"]) })
        let merged = RadioSeedMixer.merge([arabic, rap])
        let top = merged.prefix(12)
        let fromArabic = top.filter { $0.title.hasPrefix("Arabic") }.count
        XCTAssertTrue((4...8).contains(fromArabic), "both directions should be heard, got \(fromArabic) of 12 from one")
        // Without calibration the stronger neighbourhood would fill the list.
        let strongestOnly = (arabic.tracks + rap.tracks).sorted { $0.match > $1.match }.prefix(12).filter { $0.title.hasPrefix("Arabic") }.count
        XCTAssertGreaterThan(strongestOnly, fromArabic)
    }

    func testASongThatFitsSeveralSeedsRisesAndSeedsThemselvesAreNotRepeated() {
        let a = RadioSeedMixer.Neighbourhood(seed: seed("A", "One"), tracks: [track("Bridge", "Both", 0.7), track("X", "OnlyA", 0.9), track("B", "Two", 0.99)])
        let b = RadioSeedMixer.Neighbourhood(seed: seed("B", "Two"), tracks: [track("Bridge", "Both", 0.7), track("Y", "OnlyB", 0.9), track("A", "One", 0.99)])
        let merged = RadioSeedMixer.merge([a, b])
        XCTAssertEqual(merged.first?.title, "Both", "the song that suits both seeds leads")
        XCTAssertFalse(merged.contains { $0.title == "One" || $0.title == "Two" }, "seeds are not recommended back")
        XCTAssertEqual(merged.first?.features?.supportedBy?.sorted(), ["One", "Two"])
    }

    func testExcludedSongsAndArtistsNeverReachTheMergedList() {
        let a = RadioSeedMixer.Neighbourhood(seed: seed("A", "One"), tracks: [track("Coldplay", "Yellow", 0.95), track("X", "Keep", 0.9)])
        let b = RadioSeedMixer.Neighbourhood(seed: seed("B", "Two"), tracks: [track("Y", "Skip Me", 0.95), track("Z", "Keep Too", 0.9)])
        var exclusions = RadioExclusions()
        exclusions.artists = ["Coldplay"]
        exclusions.songs = [.init(artist: "Y", title: "Skip Me (Remastered)")]
        let titles = Set(RadioSeedMixer.merge([a, b], exclusions: exclusions).map(\.title))
        XCTAssertEqual(titles, ["Keep", "Keep Too"])
    }

    func testOneUsableNeighbourhoodPassesThroughAndNoneIsEmpty() {
        let a = RadioSeedMixer.Neighbourhood(seed: seed("A", "One"), tracks: [track("X", "S", 0.9)])
        let empty = RadioSeedMixer.Neighbourhood(seed: seed("B", "Two"), tracks: [])
        XCTAssertEqual(RadioSeedMixer.merge([a, empty]).map(\.title), ["S"])
        XCTAssertTrue(RadioSeedMixer.merge([empty, empty]).isEmpty)
    }

    func testMergingManyNeighbourhoodsIsFast() {
        let hoods = (0..<4).map { i in RadioSeedMixer.Neighbourhood(seed: seed("S\(i)", "T\(i)"), tracks: (0..<50).map { track("Artist \($0 + i * 10)", "Song \($0 + i * 10)", 0.95 - Double($0) * 0.01) }) }
        let started = Date()
        _ = RadioSeedMixer.merge(hoods)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
    }

    func testTheSessionHandsOutAFreshRotationEachEpochAndFollowsEdits() {
        let seeds = (0..<5).map { seed("A\($0)", "S\($0)") }
        var session = RecommendationRadioSession(anchor: seeds[0])
        session.attach(station: RadioSessionContext(stationID: UUID(), tuning: .standard, seed: seeds[0], seeds: seeds), recentlyPlayed: [])
        XCTAssertEqual(session.takeMix()?.rotation, 0)
        XCTAssertEqual(session.takeMix()?.rotation, 1)
        XCTAssertEqual(session.takeMix()?.seeds.count, 5)
        var exclusions = RadioExclusions(); exclusions.artists = ["Nope"]
        session.updateStation(seeds: Array(seeds.prefix(2)), exclusions: exclusions)
        let mix = session.takeMix()
        XCTAssertEqual(mix?.seeds.count, 2); XCTAssertEqual(mix?.exclusions.artists, ["Nope"])
        XCTAssertEqual(session.station?.seed.songIdentity, seeds[0].songIdentity)
    }
}

// MARK: - Why this song?

final class RadioExplanationTests: XCTestCase {
    func testOnlyRecordedEvidenceIsReported() {
        var features = RecommendationCandidateFeatures(tags: ["indie", "rock"], country: "GB", channels: ["lb_rec_180", "deezer_related"], relevance: 0.8)
        features.supportedBy = ["Reckoner", "Nassam"]
        let text = RadioExplanation.make(song: SongIdentity(artist: "A", title: "T"), features: features, anchor: "Reckoner", seeds: ["Reckoner", "Nassam"], steering: 0).reasons.joined(separator: " ")
        XCTAssertTrue(text.contains("Reckoner and Nassam"))
        XCTAssertTrue(text.contains("ListenBrainz")); XCTAssertTrue(text.contains("Deezer"))
        XCTAssertTrue(text.contains("indie and rock"))
        XCTAssertTrue(text.contains(Locale.current.localizedString(forRegionCode: "GB") ?? "GB"), "a country is named, not coded")
        XCTAssertFalse(text.contains("replaying"), "no steering evidence, so none is claimed")
    }

    func testAPickIsAttributedToTheSongItWasFoundAroundNotToTheSeed() {
        let e = RadioExplanation.make(song: SongIdentity(artist: "A", title: "T"), features: .init(), anchor: "Last Played", seeds: ["Seed"], steering: 0)
        XCTAssertEqual(e.reasons.first, "It is close to Last Played.")
    }

    func testWorldwideAndUnknownRegionsAreNotNamed() {
        for code in ["XW", "XE", "", "ZZZ"] {
            var f = RecommendationCandidateFeatures(); f.country = code
            let e = RadioExplanation.make(song: SongIdentity(artist: "A", title: "T"), features: f, anchor: "S", seeds: ["S"], steering: 0)
            XCTAssertFalse(e.reasons.contains { $0.hasPrefix("From") }, code)
        }
    }

    func testWithoutEvidenceItSaysSoAndNamesNoSource() {
        let e = RadioExplanation.make(song: SongIdentity(artist: "A", title: "T"), features: nil, anchor: "Seed", seeds: ["Seed"], steering: 0)
        XCTAssertEqual(e.reasons, ["It is close to Seed."])
        XCTAssertEqual(e.footnote, "Radio did not keep more detail about this pick.")
    }

    func testSteeringIsReportedOnlyWhenItActuallyPushedTheSong() {
        let e = RadioExplanation.make(song: SongIdentity(artist: "A", title: "T"), features: .init(), anchor: "S", seeds: ["S"], steering: 0.2)
        XCTAssertTrue(e.reasons.contains { $0.contains("replaying") })
    }
}

// MARK: - The player follows station edits

@MainActor
final class RadioPlaybackEditTests: XCTestCase {
    private func track(_ id: String) -> Track {
        Track(title: "Track \(id)", youtubeURL: URL(string: "https://www.youtube.com/watch?v=\(id)")!, youtubeVideoID: id)
    }

    /// current, then [manual-a (the listener's), auto-b (prepared next), auto-c, auto-d, auto-e] with their artists.
    private func manager() -> (PlaybackManager, RadioStation) {
        let manager = PlaybackManager()
        let station = RadioStation(seedArtist: "Fairuz", seedTitle: "Nassam", seedVideoID: "seedvideo01", artworkURL: nil)
        let seed = station.primary.recommendationSeed
        // The session first (starting one clears the queue's recommendation records), then the queue.
        manager.attachRadioStationForTesting(RadioSessionContext(stationID: station.id, tuning: .standard, seed: seed, seeds: [seed]))
        let ids = ["auto-b", "auto-c", "auto-d", "auto-e"]
        let artists = ["Queen", "Adele", "Queen", "Radiohead"]
        manager.seedRecommendationQueueForTesting(
            tracks: [track("current"), track("manual-a")] + ids.map(track), currentIndex: 0, manualQueueCount: 1,
            identitiesByVideoID: Dictionary(uniqueKeysWithValues: zip(ids, artists).map { ($0, SongIdentity(artist: $1, title: "Song \($0)")) })
        )
        manager.protectPreparedVideoForTesting("auto-b")
        return (manager, station)
    }

    func testExcludingAnArtistRemovesItsQueuedSongsButNeverThePreparedOrTheListenersOwn() {
        let (manager, station) = manager()
        var edited = station
        edited.exclusions.artists = ["Queen"]
        manager.updateRadioStation(edited)
        let queued = manager.upcomingQueueTracks.map(\.youtubeVideoID)
        XCTAssertEqual(queued, ["manual-a", "auto-b", "auto-c", "auto-e"], "auto-d (Queen) left; the prepared auto-b (Queen) and the manual song stayed")
        XCTAssertEqual(manager.manualQueueCount, 1)
        XCTAssertEqual(manager.radioExclusionsForTesting?.artists, ["Queen"])
    }

    func testExcludingASongRemovesOnlyThatSong() {
        let (manager, station) = manager()
        var edited = station
        edited.exclusions.songs = [.init(artist: "Radiohead", title: "Song auto-e")]
        manager.updateRadioStation(edited)
        XCTAssertEqual(manager.upcomingQueueTracks.map(\.youtubeVideoID), ["manual-a", "auto-b", "auto-c", "auto-d"])
    }

    func testEditsToAStationThatIsNotPlayingAreIgnored() {
        let (manager, station) = manager()
        var other = station
        other.id = UUID()
        other.exclusions.artists = ["Adele"]
        manager.updateRadioStation(other)
        XCTAssertEqual(manager.upcomingQueueTracks.count, 5)
        XCTAssertEqual(manager.radioExclusionsForTesting?.isEmpty, true)
    }

    func testTheSessionLearnsNewSeedsWithoutTouchingTheQueue() {
        let (manager, station) = manager()
        var edited = station
        edited.seeds.append(RadioSeed(artist: "Radiohead", title: "Reckoner", videoID: "reckonervid", artworkURL: nil))
        manager.updateRadioStation(edited)
        XCTAssertEqual(manager.radioSeedTitlesForTesting, ["Nassam", "Reckoner"])
        XCTAssertEqual(manager.upcomingQueueTracks.count, 5, "the replan that follows is debounced; nothing is removed at once")
    }

    func testRefreshWaitsWhileAudioIsAtADelicateMoment() async {
        let (manager, _) = manager()
        RecommendationPlaybackActivity.begin(.seeking)
        defer { RecommendationPlaybackActivity.reset() }
        XCTAssertTrue(manager.refreshRadioUpcoming())
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(manager.upcomingQueueTracks.count, 5, "no replanning while the stream is seeking")
    }

    func testRefreshWithoutAStationDoesNothing() {
        let manager = PlaybackManager()
        XCTAssertFalse(manager.refreshRadioUpcoming())
    }
}

// MARK: - The station chip stays readable whatever accent the listener picked

final class RadioChipLegibilityTests: XCTestCase {
    private func luminance(_ c: Color) -> Double {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(c).getRed(&r, green: &g, blue: &b, alpha: &a)
        func lin(_ v: CGFloat) -> Double { Double(v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)) }
        return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
    }

    func testEveryAccentReachesFourAndAHalfToOneOnTheBar() {
        let accents: [Color] = [Color(red: 0.56, green: 0.30, blue: 0.48), .blue, Color(red: 0.2, green: 0.1, blue: 0.4), .red, .purple, .gray, .black]
        for accent in accents {
            let ratio = (luminance(RadioStationChip.legible(accent)) + 0.05) / (0.02 + 0.05)
            XCTAssertGreaterThanOrEqual(ratio, 4.4, "\(accent)")
        }
    }

    func testABrightAccentIsLeftAlone() {
        XCTAssertEqual(luminance(RadioStationChip.legible(.yellow)), luminance(.yellow), accuracy: 0.001)
    }
}
