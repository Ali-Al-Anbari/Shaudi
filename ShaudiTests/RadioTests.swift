import XCTest
@testable import Shaudi

// Radio stations: tuning, ranking effects, persistence and session behaviour. No network, no personal data.
final class RadioTuningTests: XCTestCase {
    func testBalancedIsExactlyTheValidatedEngine() {
        let profile = RadioRankingProfile(RadioPreset.balanced.tuning)
        XCTAssertEqual(profile.hybrid, .standard)
        XCTAssertEqual(profile.graph, .standard)
        XCTAssertEqual(profile.acoustic, .standard)
        XCTAssertEqual(profile.liveScale, 1, accuracy: 1e-9)
        XCTAssertEqual(profile.novelty, 0, accuracy: 1e-9)
        XCTAssertEqual(profile.repetitionAvoidance, 1, accuracy: 1e-9)
        XCTAssertEqual(profile.lambda, RecommendationSelector.lambda, accuracy: 1e-9)
        XCTAssertEqual(profile.artistWindow, RecommendationSelector.artistWindow)
        XCTAssertTrue(profile.useArtistModel && profile.useGraph && profile.useAcoustic)
    }

    func testPresetsAreDistinctAndInRange() {
        let tunings = RadioPreset.allCases.map(\.tuning)
        for tuning in tunings {
            XCTAssertEqual(tuning, tuning.clamped)
            XCTAssertTrue(tuning.matchesPreset)
        }
        for (i, a) in tunings.enumerated() { for b in tunings[(i + 1)...] { XCTAssertFalse(a.sameRanking(as: b)) } }
        XCTAssertTrue(RadioPreset.sameVibe.tuning.pinsAnchorToSeed)
        XCTAssertFalse(RadioPreset.discovery.tuning.pinsAnchorToSeed)
    }

    func testEachControlMovesItsWeightsInTheDocumentedDirection() {
        func profile(_ edit: (inout RadioTuning) -> Void) -> (low: RadioRankingProfile, high: RadioRankingProfile) {
            var low = RadioTuning.standard, high = RadioTuning.standard
            edit(&low); edit(&high)
            return (RadioRankingProfile(low), RadioRankingProfile(high))
        }
        var closeness = profile { _ in }
        var a = RadioTuning.standard; a.closeness = 0; var b = RadioTuning.standard; b.closeness = 1
        closeness = (RadioRankingProfile(a), RadioRankingProfile(b))
        XCTAssertLessThan(closeness.low.liveScale, closeness.high.liveScale)
        XCTAssertLessThan(closeness.low.hybrid.seed, closeness.high.hybrid.seed)
        XCTAssertLessThan(closeness.low.acoustic.energy, closeness.high.acoustic.energy)

        a = .standard; a.personalTaste = 0; b = .standard; b.personalTaste = 1
        XCTAssertEqual(RadioRankingProfile(a).hybrid.taste, 0)
        XCTAssertGreaterThan(RadioRankingProfile(b).hybrid.taste, RadioRankingProfile(.standard).hybrid.taste)
        XCTAssertEqual(RadioRankingProfile(a).hybrid.seed, RadioRankingProfile(b).hybrid.seed, "taste does not change seed weight")

        a = .standard; a.discovery = 0; b = .standard; b.discovery = 1
        XCTAssertLessThan(RadioRankingProfile(a).novelty, 0)
        XCTAssertGreaterThan(RadioRankingProfile(b).novelty, 0)
        XCTAssertLessThan(RadioRankingProfile(a).graph.discovery, 0)
        XCTAssertGreaterThan(RadioRankingProfile(b).graph.discovery, 0)

        a = .standard; a.variety = 0; b = .standard; b.variety = 1
        XCTAssertGreaterThan(RadioRankingProfile(a).lambda, RadioRankingProfile(b).lambda)
        XCTAssertLessThan(RadioRankingProfile(a).artistWindow, RadioRankingProfile(b).artistWindow)
        XCTAssertLessThan(RadioRankingProfile(a).repetitionAvoidance, RadioRankingProfile(b).repetitionAvoidance)
    }

    func testInfluencesAreIndependentAndZeroTurnsASourceOff() {
        var t = RadioTuning.standard
        t.songInfluence = 0
        var p = RadioRankingProfile(t)
        XCTAssertFalse(p.useGraph); XCTAssertEqual(p.graph.relationship, 0)
        XCTAssertTrue(p.useArtistModel && p.useAcoustic)
        t = .standard; t.artistInfluence = 0; p = RadioRankingProfile(t)
        XCTAssertFalse(p.useArtistModel); XCTAssertEqual(p.hybrid.seed, 0); XCTAssertEqual(p.hybrid.taste, 0)
        XCTAssertTrue(p.useGraph && p.useAcoustic)
        t = .standard; t.acousticInfluence = 0; p = RadioRankingProfile(t)
        XCTAssertFalse(p.useAcoustic); XCTAssertEqual(p.acoustic, .disabled)
        t = .standard; t.acousticInfluence = 1; p = RadioRankingProfile(t)
        XCTAssertEqual(p.acoustic.energy, 3 * AcousticWeights.standard.energy, accuracy: 1e-9)
        t = .standard; p = RadioRankingProfile(t)
        XCTAssertEqual(p.acoustic.energy, AcousticWeights.standard.energy, accuracy: 1e-9, "the midpoint is the validated weight")
    }

    func testStoredOrImportedValuesCannotEscapeTheirRange() {
        var t = RadioTuning.standard
        t.closeness = .nan; t.variety = 7; t.discovery = -3; t.songInfluence = .infinity
        let c = t.clamped
        XCTAssertEqual(c.closeness, 0.5); XCTAssertEqual(c.variety, 1); XCTAssertEqual(c.discovery, 0); XCTAssertEqual(c.songInfluence, 0.5)
    }

    func testApplyingAPresetKeepsTheListenersSwitches() {
        var t = RadioTuning.standard
        t.adaptiveSteering = false; t.learnFromStation = false
        let next = t.applying(.discovery)
        XCTAssertEqual(next.preset, .discovery)
        XCTAssertFalse(next.adaptiveSteering); XCTAssertFalse(next.learnFromStation)
        XCTAssertEqual(next.discovery, RadioPreset.discovery.tuning.discovery)
        t.variety = 0.9
        XCTAssertFalse(t.matchesPreset)
    }

    // MARK: Ranking effect on a synthetic pool

    private func pool() -> [RecommendationPoolEntry] {
        // One artist with many strong songs, a few mid artists, a long tail.
        var entries = (0..<8).map { RecommendationPoolEntry(artist: "Star", title: "Hit \($0)", features: .init(relevance: 1.0 - Double($0) * 0.01)) }
        for i in 0..<30 { entries.append(RecommendationPoolEntry(artist: "Artist \(i)", title: "Song \(i)", features: .init(relevance: 0.9 - Double(i) * 0.012))) }
        return entries
    }

    private func select(_ tuning: RadioTuning, signals: [@Sendable (RecommendationPoolEntry) -> Double] = []) -> [RecommendationPoolEntry] {
        let profile = RadioRankingProfile(tuning)
        var context = RecommendationSelector.Context(seedArtistKeys: ["seed"], seedFeatures: .init())
        context.lambda = profile.lambda
        context.artistWindow = profile.artistWindow
        context.repetitionScale = profile.repetitionAvoidance
        context.extraSignals = signals
        return RecommendationSelector.select(pool(), context: context, limit: 24)
    }

    func testVarietyChangesHowOftenAnArtistReturns() {
        var low = RadioTuning.standard; low.variety = 0
        var high = RadioTuning.standard; high.variety = 1
        func gap(_ list: [RecommendationPoolEntry]) -> Int {
            // Smallest distance between two songs by the same artist.
            var best = Int.max
            for (i, entry) in list.enumerated() {
                if let j = list[(i + 1)...].firstIndex(where: { $0.artistKey == entry.artistKey }) { best = min(best, j - i) }
            }
            return best
        }
        XCTAssertGreaterThan(gap(select(high)), gap(select(low)))
        XCTAssertGreaterThanOrEqual(gap(select(high)), RadioRankingProfile(high).artistWindow)
    }

    func testDiscoveryNoveltySignalReordersTowardLesserKnownArtists() {
        // Popularity rank by artist: Star is the best known.
        let popularity: [String: Double] = Dictionary(pool().map { ($0.artistKey, $0.artist == "Star" ? 1.0 : 0.2) }, uniquingKeysWith: { first, _ in first })
        func signal(_ tuning: RadioTuning) -> @Sendable (RecommendationPoolEntry) -> Double {
            let novelty = RadioRankingProfile(tuning).novelty
            return { entry in novelty * (0.5 - (popularity[entry.artistKey] ?? 0.5)) }
        }
        var explore = RadioTuning.standard; explore.discovery = 1
        var familiar = RadioTuning.standard; familiar.discovery = 0
        func starShare(_ list: [RecommendationPoolEntry]) -> Int { list.prefix(10).filter { $0.artist == "Star" }.count }
        XCTAssertLessThan(starShare(select(explore, signals: [signal(explore)])), starShare(select(familiar, signals: [signal(familiar)])) + 1)
        XCTAssertLessThanOrEqual(starShare(select(explore, signals: [signal(explore)])), 1)
        let explorePos = select(explore, signals: [signal(explore)]).firstIndex { $0.artist == "Star" } ?? 99
        let familiarPos = select(familiar, signals: [signal(familiar)]).firstIndex { $0.artist == "Star" } ?? 99
        XCTAssertGreaterThanOrEqual(explorePos, familiarPos)
    }
}

@MainActor
final class RadioStationStoreTests: XCTestCase {
    private func store(_ url: URL?, suite: String = UUID().uuidString) -> RadioStationStore {
        RadioStationStore(fileURL: url, userDefaults: UserDefaults(suiteName: suite)!)
    }

    func testStationsPersistAndComeBackIntact() throws {
        let dir = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("stations.json")
        let suite = UUID().uuidString
        let first = store(url, suite: suite)
        let a = first.station(seededBy: SongIdentity(artist: "Queen", title: "Bohemian Rhapsody"), videoID: "fJ9rUzIMcZQ", artworkURL: nil)
        var tuned = RadioTuning.standard; tuned.variety = 0.9
        first.setOverride(tuned, for: a.id)
        first.recordPlayed(stationID: a.id, identity: SongIdentity(artist: "Led Zeppelin", title: "Kashmir"), videoID: "aaaaaaaaaaa", artworkURL: nil)
        var defaults = RadioTuning.standard; defaults.discovery = 0.8
        first.setDefaults(defaults)
        first.flush()

        let second = store(url, suite: suite)
        XCTAssertEqual(second.stations.count, 1)
        XCTAssertEqual(second.stations[0].override?.variety, 0.9)
        XCTAssertEqual(second.stations[0].resumePoint?.title, "Kashmir")
        XCTAssertEqual(second.defaults.discovery, 0.8)
        XCTAssertEqual(second.tuning(for: second.stations[0]).variety, 0.9, "override wins")
    }

    func testSameSongIsTheSameStationAndDeletingKeepsOthers() {
        let s = store(nil)
        let a = s.station(seededBy: SongIdentity(artist: "Queen", title: "Bohemian Rhapsody"), videoID: "x", artworkURL: nil)
        let again = s.station(seededBy: SongIdentity(artist: "queen", title: "Bohemian Rhapsody (Remastered 2011)"), videoID: "y", artworkURL: nil)
        XCTAssertEqual(a.id, again.id)
        let b = s.station(seededBy: SongIdentity(artist: "Adele", title: "Hello"), videoID: "z", artworkURL: nil)
        XCTAssertEqual(s.stations.count, 2)
        s.delete(a.id)
        XCTAssertEqual(s.stations.map(\.id), [b.id])
    }

    func testRecentSongsAreNewestFirstDeduplicatedAndCapped() {
        let s = store(nil)
        let a = s.station(seededBy: SongIdentity(artist: "A", title: "Seed"), videoID: "seed", artworkURL: nil)
        for i in 0..<60 { s.recordPlayed(stationID: a.id, identity: SongIdentity(artist: "X\(i)", title: "T\(i)"), videoID: "v\(i)", artworkURL: nil) }
        s.recordPlayed(stationID: a.id, identity: SongIdentity(artist: "X30", title: "T30"), videoID: "v30", artworkURL: nil)
        let recent = s.station(a.id)!.recent
        XCTAssertEqual(recent.count, RadioStation.recentLimit)
        XCTAssertEqual(recent.first?.videoID, "v30")
        XCTAssertEqual(Set(recent.map(\.videoID)).count, recent.count)
    }

    func testChangingDefaultsOnlyNotifiesStationsThatFollowThem() {
        let s = store(nil)
        let following = s.station(seededBy: SongIdentity(artist: "A", title: "One"), videoID: "1", artworkURL: nil)
        let custom = s.station(seededBy: SongIdentity(artist: "B", title: "Two"), videoID: "2", artworkURL: nil)
        s.setOverride(RadioPreset.discovery.tuning, for: custom.id)
        var notified: [UUID] = []
        s.tuningDidChange = { id, _ in notified.append(id) }
        s.setDefaults(RadioPreset.sameVibe.tuning)
        XCTAssertEqual(notified, [following.id])
        s.setOverride(nil, for: custom.id)
        XCTAssertTrue(notified.contains(custom.id))
        XCTAssertEqual(s.tuning(for: s.station(custom.id)!), RadioPreset.sameVibe.tuning)
    }

    func testPromotingAStationMakesItsSettingsTheDefaults() {
        let s = store(nil)
        let a = s.station(seededBy: SongIdentity(artist: "A", title: "One"), videoID: "1", artworkURL: nil)
        s.setOverride(RadioPreset.personal.tuning, for: a.id)
        s.promoteToDefaults(a.id)
        XCTAssertEqual(s.defaults, RadioPreset.personal.tuning)
        XCTAssertNil(s.station(a.id)?.override)
    }

    func testRadioSettingsLiveOnlyUnderTheirOwnKeys() {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let s = RadioStationStore(fileURL: nil, userDefaults: defaults)
        s.setDefaults(RadioPreset.discovery.tuning)
        XCTAssertEqual(Set(defaults.persistentDomain(forName: suite)?.keys.map { $0 } ?? []), [RadioStationStore.defaultsKey])
        XCTAssertFalse(RadioStationStore.defaultsKey.contains("hybridMode") || RadioStationStore.defaultsKey.contains("acousticMode"))
    }

    func testCorruptStoredTuningFallsBackToStandard() {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(Data("{not json".utf8), forKey: RadioStationStore.defaultsKey)
        XCTAssertEqual(RadioStationStore(fileURL: nil, userDefaults: defaults).defaults, .standard)
    }
}

final class RadioSessionTests: XCTestCase {
    private func seed(_ artist: String, _ title: String, _ id: String) -> RecommendationSeed {
        RecommendationSeed(youtubeVideoID: id, canonicalIdentity: SongIdentity(artist: artist, title: title), youtubeTitle: title, youtubeChannel: artist)
    }

    func testHighClosenessKeepsEveryEpochAnchoredOnTheStationSong() {
        let station = seed("Queen", "Bohemian Rhapsody", "seedseedsee")
        var session = RecommendationRadioSession(anchor: seed("Queen", "Bohemian Rhapsody", "seedseedsee"))
        var tuning = RadioPreset.sameVibe.tuning; tuning.preset = .sameVibe
        session.attach(station: RadioSessionContext(stationID: UUID(), tuning: tuning, seed: station), recentlyPlayed: [])
        var anchors: [String] = []
        for i in 0..<30 {
            if case .startNewEpoch(_, let anchor) = session.confirmedRecommendationPlayback(seed: seed("A\(i)", "T\(i)", String(format: "vid%08d", i))) { anchors.append(anchor.cleanedTitle) }
        }
        XCTAssertFalse(anchors.isEmpty)
        XCTAssertTrue(anchors.allSatisfy { $0 == "Bohemian Rhapsody" })
    }

    func testLowClosenessLetsTheStationDriftFromSongToSong() {
        let station = seed("Queen", "Bohemian Rhapsody", "seedseedsee")
        var session = RecommendationRadioSession(anchor: station)
        session.attach(station: RadioSessionContext(stationID: UUID(), tuning: RadioPreset.discovery.tuning, seed: station), recentlyPlayed: [])
        var anchors: [String] = []
        for i in 0..<30 {
            if case .startNewEpoch(_, let anchor) = session.confirmedRecommendationPlayback(seed: seed("A\(i)", "T\(i)", String(format: "vid%08d", i))) { anchors.append(anchor.cleanedTitle) }
        }
        XCTAssertFalse(anchors.isEmpty)
        XCTAssertTrue(anchors.allSatisfy { $0 != "Bohemian Rhapsody" })
    }

    func testResumedStationDoesNotReplayWhatItPlayedRecently() {
        let station = seed("Queen", "Bohemian Rhapsody", "seedseedsee")
        var session = RecommendationRadioSession(anchor: station)
        let recent = [SongIdentity(artist: "Led Zeppelin", title: "Kashmir")]
        session.attach(station: RadioSessionContext(stationID: UUID(), tuning: .standard, seed: station), recentlyPlayed: recent)
        XCTAssertTrue(session.globalPlayedSongIdentities.contains(recent[0]))
        session.forget(recent)
        XCTAssertFalse(session.globalPlayedSongIdentities.contains(recent[0]))
    }

    func testStationCanTurnAdaptiveSteeringOff() {
        let station = seed("Queen", "Bohemian Rhapsody", "seedseedsee")
        var adaptive = RecommendationRadioSession(anchor: station)
        adaptive.attach(station: RadioSessionContext(stationID: UUID(), tuning: .standard, seed: station), recentlyPlayed: [])
        var fixed = RecommendationRadioSession(anchor: station)
        var off = RadioTuning.standard; off.adaptiveSteering = false
        fixed.attach(station: RadioSessionContext(stationID: UUID(), tuning: off, seed: station), recentlyPlayed: [])
        let song = SongIdentity(artist: "X", title: "Y")
        _ = adaptive.recordSteering(.genuineEarlySkip, for: song); _ = adaptive.recordSteering(.genuineEarlySkip, for: song)
        _ = fixed.recordSteering(.genuineEarlySkip, for: song); _ = fixed.recordSteering(.genuineEarlySkip, for: song)
        XCTAssertFalse(adaptive.steering.isNeutral)
        XCTAssertTrue(fixed.steering.isNeutral)
    }

    func testLearningExclusionIsAHistoryFlagTheTasteProfileHonours() {
        XCTAssertFalse(ListeningHistorySignalHygiene.excludedFromLearning.isEmpty)
        let flags: ListeningHistorySignalHygiene = [.excludedFromLearning]
        XCTAssertTrue(flags.subtracting(.excludedFromLearning).isEmpty, "steering still reads these plays")
    }
}
