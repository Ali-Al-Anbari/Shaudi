import AVFoundation
import Foundation
import SwiftData
import XCTest
@testable import Shaudi

// Phase 0/1 gates for the Radio redesign. Everything here runs on mock transports, in
// memory or in temporary files: no network, no personal data, no shared stores.
private final class Probe: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func record(_ value: String) { lock.lock(); values.append(value); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return values }
    func count(_ prefix: String) -> Int { all.filter { $0.hasPrefix(prefix) }.count }
}

private nonisolated func recording(
    _ artist: String, _ title: String, mbid: UUID = UUID(), artistMBID: UUID? = nil
) -> ListenBrainzSimilarRecording {
    ListenBrainzSimilarRecording(
        recordingMBID: mbid, title: title, artist: artist,
        artistMBIDs: artistMBID.map { [$0] }, score: nil
    )
}

private nonisolated func neighbours(_ count: Int, artists: Int = 12) -> [ListenBrainzSimilarRecording] {
    (0..<count).map { recording("Artist \($0 % artists)", "Song \($0)") }
}

private let nominal = RecommendationResourcePolicy(isLowPowerMode: false, thermalState: .nominal)

@MainActor
final class RecommendationRedesignGateTests: XCTestCase {
    // MARK: Helpers

    private func services(
        probe: Probe = Probe(),
        policy: RecommendationResourcePolicy = nominal,
        profile: MusicBrainzArtistProfile? = nil,
        search: @escaping @Sendable (String) -> [ListenBrainzSimilarRecording] = { _ in [] },
        similar: @escaping @Sendable (String) -> [ListenBrainzSimilarRecording] = { _ in [] },
        deezer: [RecommendationChannelItem] = [],
        deezerRelated: [RecommendationChannelItem] = [],
        fatigue: @escaping @Sendable (String, String) -> (song: Double, artist: Double) = { _, _ in (0, 0) }
    ) -> RecommendationEngineServices {
        RecommendationEngineServices(
            artistProfile: { name in probe.record("mb-artist:\(name)"); return profile },
            recordingSearch: { query in probe.record("lb-search:\(query)"); return search(query) },
            recordingLookup: { _, _ in probe.record("mb-recording"); return nil },
            similarRecordings: { _, algorithm in probe.record("lb-similar:\(algorithm.contains("days_180") ? "180" : "other")"); return similar(algorithm) },
            artistRadio: { _ in probe.record("lb-radio"); return [] },
            recordingMetadata: { _ in [:] },
            deezerArtist: { _, _ in probe.record("dz-artist"); return deezer.isEmpty ? nil : .init(id: 1, name: "Seed") },
            deezerRadio: { _, _ in probe.record("dz-radio"); return deezer },
            deezerRelated: { _ in probe.record("dz-related"); return deezerRelated },
            fatigue: { keys in probe.record("fatigue-batch:\(keys.count)"); return keys.map { fatigue($0.artist, $0.song) } },
            resourcePolicy: { policy }
        )
    }

    private func engine(_ services: RecommendationEngineServices, cache: RecommendationChannelCache? = nil) -> RecommendationEngine {
        RecommendationEngine(
            services: services,
            cache: cache ?? RecommendationChannelCache(
                fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("rec-gate-\(UUID()).json")
            ),
            budget: 3
        )
    }

    // MARK: Normalisation

    func testArabicAndTurkishSpellingVariantsNormalizeTogether() {
        XCTAssertEqual(SongNormalization.text("أحمد"), SongNormalization.text("احمد"))
        XCTAssertEqual(SongNormalization.text("فَيْرُوز"), SongNormalization.text("فيروز"))
        XCTAssertEqual(SongNormalization.text("مدرسة"), SongNormalization.text("مدرسه"))
        XCTAssertEqual(SongNormalization.text("Altın Gün"), SongNormalization.text("Altin Gun"))
        XCTAssertEqual(SongNormalization.text("İstanbul"), SongNormalization.text("Istanbul"))
        XCTAssertNotEqual(SongNormalization.text("فيروز"), SongNormalization.text("Fairuz"))
    }

    // MARK: Retrieval

    func testArabicSeedResolvesThroughLatinAlias() async throws {
        let profile = MusicBrainzArtistProfile(
            mbid: UUID(), name: "فيروز", aliases: ["فيروز", "Fairuz", "Fayrouz"], country: "Lebanon", tags: ["arabic"]
        )
        let probe = Probe()
        let fairuzID = UUID()
        let engine = engine(services(
            probe: probe, profile: profile,
            search: { query in
                // The native-script query finds nothing; the Latin alias does.
                query.contains("Fairuz") ? [recording("Fairuz", "سألوني الناس", mbid: fairuzID, artistMBID: profile.mbid)] : []
            },
            similar: { _ in neighbours(30) }
        ))
        let tracks = try await engine.candidates(artist: "فيروز", title: "سألوني الناس")
        XCTAssertGreaterThanOrEqual(tracks.count, 10, "A native-script Arabic seed must reach the open catalogues")
        XCTAssertTrue(probe.all.contains { $0.hasPrefix("lb-search:Fairuz") })
    }

    func testRecentWindowIsQueriedBeforeLongerOnes() async throws {
        let probe = Probe()
        let engine = engine(services(
            probe: probe,
            search: { _ in [recording("Charli XCX", "360")] },
            similar: { algorithm in algorithm.contains("days_180") ? neighbours(40) : [] }
        ))
        let tracks = try await engine.candidates(artist: "Charli XCX", title: "360")
        XCTAssertGreaterThanOrEqual(tracks.count, 10)
        XCTAssertGreaterThanOrEqual(probe.count("lb-similar:180"), 1)
    }

    func testOneChannelFailingDegradesWithoutLosingTheOthers() async throws {
        var base = services(
            search: { _ in [recording("Seed", "Song")] },
            similar: { _ in neighbours(20) },
            deezer: [RecommendationChannelItem(artist: "Deezer Artist", title: "Deezer Song")]
        )
        base.deezerRadio = { _, _ in throw DeezerRecommendationClient.DeezerError.unavailable }
        let tracks = try await engine(base).candidates(artist: "Seed", title: "Song")
        XCTAssertGreaterThanOrEqual(tracks.count, 10)
    }

    func testStaleCacheAnswersWhenEveryNetworkChannelIsDown() async throws {
        let cache = RecommendationChannelCache(
            fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("rec-gate-\(UUID()).json"),
            timeToLive: 0.001
        )
        let live = engine(services(search: { _ in [recording("Seed", "Song")] }, similar: { _ in neighbours(20) }), cache: cache)
        let first = try await live.candidates(artist: "Seed", title: "Song")
        XCTAssertFalse(first.isEmpty)
        try await Task.sleep(nanoseconds: 20_000_000)

        var offline = services()
        offline.recordingSearch = { _ in throw URLError(.notConnectedToInternet) }
        offline.artistProfile = { _ in throw URLError(.notConnectedToInternet) }
        offline.recordingLookup = { _, _ in throw URLError(.notConnectedToInternet) }
        let second = try await engine(offline, cache: cache).candidates(artist: "Seed", title: "Song")
        XCTAssertEqual(second.map(\.title).sorted(), first.map(\.title).sorted())
    }

    // MARK: Radio never talks to Last.fm

    func testRadioEngineNeverCallsLastFM() async throws {
        var lastFMCalls = 0
        let resolver = YouTubeRecommendationResolver(primarySearch: { _ in [] }, dataAPISearch: { _ in [] })
        let service = RecommendationService(
            similarTracks: { _, _, _ in lastFMCalls += 1; return [] },
            topTracks: { _, _ in lastFMCalls += 1; return [] },
            videoResolver: resolver,
            resolutionCache: MemoryYouTubeResolutionCache(),
            feedbackStore: RecommendationFeedbackStore(defaults: UserDefaults(suiteName: UUID().uuidString)!),
            personalizationStore: RecommendationPersonalizationStore(),
            radioEngine: engine(services(
                search: { _ in [recording("Queen", "Bohemian Rhapsody")] },
                similar: { _ in neighbours(30) }
            ))
        )
        let seed = RecommendationSeed(
            youtubeVideoID: "queenbohrhap", rawTitle: "Queen - Bohemian Rhapsody",
            displayedArtist: "Queen", sourceChannel: "Queen Official", userArtistOverride: nil
        )
        let ranked = try await service.rankedCandidates(for: seed, excludingSongIdentities: [])
        XCTAssertFalse(ranked.isEmpty)
        XCTAssertEqual(lastFMCalls, 0)
    }

    // MARK: Diversity and repetition

    func testSelectionNeverRepeatsAnArtistBackToBackOrWithinSixSongs() async throws {
        // 60 candidates from only 12 artists: a plain score sort would cluster them.
        let engine = engine(services(
            search: { _ in [recording("Seed", "Song")] },
            similar: { _ in neighbours(60, artists: 12) }
        ))
        let tracks = try await engine.candidates(artist: "Seed", title: "Song")
        XCTAssertGreaterThanOrEqual(tracks.count, 36)
        for index in tracks.indices {
            let window = tracks[index..<min(index + 6, tracks.count)].map(\.artist)
            XCTAssertEqual(Set(window).count, window.count, "Artist repeated inside a six-song window at \(index)")
        }
    }

    func testRecentlyPlayedSongsAreCooledDownAcrossSessions() async throws {
        let engine = engine(services(
            search: { _ in [recording("Seed", "Song")] },
            similar: { _ in neighbours(24, artists: 24) },
            fatigue: { _, song in song.contains("song 0") ? (1, 0) : (0, 0) }
        ))
        let tracks = try await engine.candidates(artist: "Seed", title: "Song")
        let position = tracks.firstIndex { $0.title == "Song 0" }
        XCTAssertNotNil(position)
        XCTAssertGreaterThan(position ?? 0, 5, "A song played moments ago should not lead the next session")
    }

    func testCooldownIsReadOnceForTheWholeShortlist() async throws {
        let probe = Probe()
        let engine = engine(services(
            probe: probe,
            search: { _ in [recording("Seed", "Song")] },
            similar: { _ in neighbours(60, artists: 30) }
        ))
        _ = try await engine.candidates(artist: "Seed", title: "Song")
        XCTAssertEqual(probe.count("fatigue-batch"), 1, "one actor call, not one per candidate")
    }

    func testCooldownDecaysOverDaysNotForever() async {
        let store = RecommendationCooldownStore(
            fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("cooldown-\(UUID()).json")
        )
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        await store.record(artistKey: "artist", songKey: "artist\u{1F}song", now: start)
        let fresh = await store.fatigue(artistKey: "artist", songKey: "artist\u{1F}song", now: start)
        let tenDays = await store.fatigue(artistKey: "artist", songKey: "artist\u{1F}song", now: start.addingTimeInterval(10 * 86_400))
        let artistNextDay = await store.fatigue(artistKey: "artist", songKey: "other", now: start.addingTimeInterval(86_400))
        XCTAssertEqual(fresh.song, 1, accuracy: 0.001)
        XCTAssertEqual(tenDays.song, exp(-1), accuracy: 0.01)
        XCTAssertEqual(artistNextDay.artist, exp(-1), accuracy: 0.01)
    }

    // MARK: Live steering

    private func features(_ tags: [String]) -> RecommendationCandidateFeatures {
        RecommendationCandidateFeatures(tags: tags, country: nil, beginYear: nil, channels: [], relevance: 0.5)
    }

    func testTwoEarlySkipsShiftTheNextCandidateAwayFromTheSkippedCluster() {
        func track(_ artist: String, _ title: String, tags: [String], match: Double) -> LastFMSimilarTrack {
            LastFMSimilarTrack(artist: artist, title: title, match: match, url: nil, features: features(tags))
        }
        var reservoir = RecommendationCandidateReservoir()
        reservoir.store([
            track("Rock A", "r1", tags: ["rock", "guitar"], match: 0.90),
            track("Rock B", "r2", tags: ["rock", "guitar"], match: 0.89),
            track("Calm C", "c1", tags: ["ambient", "calm"], match: 0.80),
            track("Calm D", "c2", tags: ["ambient", "calm"], match: 0.79)
        ], excluding: [], limit: 10)
        XCTAssertEqual(reservoir.candidates.first?.artist, "Rock A")

        var steering = RecommendationSessionSteering()
        steering.record(.genuineEarlySkip, features: features(["rock", "guitar"]), artistKey: "rock z")
        steering.record(.genuineEarlySkip, features: features(["rock", "guitar"]), artistKey: "rock y")
        reservoir.rerank(by: steering)

        XCTAssertTrue(steering.needsMicroRefresh)
        XCTAssertEqual(reservoir.candidates.first?.artist, "Calm C")
        let shift = steering.adjustment(for: features(["ambient", "calm"]), artistKey: "calm c")
            - steering.adjustment(for: features(["rock", "guitar"]), artistKey: "rock a")
        XCTAssertGreaterThanOrEqual(shift, 0.15, "Recovery must be noticeable within one track")
    }

    func testPositiveListensAndExplicitFeedbackSteerTowardTheirNeighbourhood() {
        var steering = RecommendationSessionSteering()
        steering.record(.moreLikeThis, features: features(["jazz"]), artistKey: "a")
        XCTAssertGreaterThan(steering.adjustment(for: features(["jazz"]), artistKey: "b"), 0.1)
        XCTAssertEqual(steering.consecutiveGenuineSkips, 0)
        XCTAssertGreaterThan(steering.coherence, 0.5)
    }

    func testSessionLengthFollowsHowWellRadioIsLanding() {
        var steering = RecommendationSessionSteering()
        XCTAssertEqual(steering.epochLength, RecommendationRadioPolicy.epochLength)
        for _ in 0..<5 { steering.record(.genuineEarlySkip, features: nil, artistKey: "x") }
        XCTAssertLessThan(steering.epochLength, RecommendationRadioPolicy.epochLength)
    }

    // MARK: Resource awareness

    func testConstrainedDeviceSkipsOptionalChannelsButKeepsCoreOnes() async throws {
        let probe = Probe()
        let constrained = RecommendationResourcePolicy(isLowPowerMode: true, thermalState: .nominal)
        let engine = engine(services(
            probe: probe, policy: constrained,
            search: { _ in [recording("Seed", "Song")] },
            similar: { _ in neighbours(20) },
            deezer: [RecommendationChannelItem(artist: "D", title: "T")],
            deezerRelated: [RecommendationChannelItem(artist: "R", title: "T")]
        ))
        let tracks = try await engine.candidates(artist: "Seed", title: "Song")
        XCTAssertFalse(tracks.isEmpty)
        XCTAssertEqual(probe.count("dz-related"), 0, "Optional fan-out must wait for a comfortable device")
        XCTAssertGreaterThan(probe.count("lb-similar"), 0)
    }

    func testHeavyAnalysisNeedsComfortUnmeteredNetworkAndNoPlayback() {
        XCTAssertTrue(nominal.allowsHeavyAnalysis(onUnmeteredNetwork: true, isPlaying: false))
        XCTAssertFalse(nominal.allowsHeavyAnalysis(onUnmeteredNetwork: false, isPlaying: false), "Never on cellular")
        XCTAssertFalse(nominal.allowsHeavyAnalysis(onUnmeteredNetwork: true, isPlaying: true), "Never during live playback")
        let hot = RecommendationResourcePolicy(isLowPowerMode: false, thermalState: .serious)
        XCTAssertFalse(hot.allowsHeavyAnalysis(onUnmeteredNetwork: true, isPlaying: false))
    }

    // MARK: Signal hygiene

    private func earlySkip(_ hygiene: ListeningHistorySignalHygiene, source: ListeningHistoryPlaybackSource? = .recommendations) -> RecommendationListeningEvent {
        RecommendationListeningEvent(
            identity: SongIdentity(artist: "Artist", title: "Song"),
            listenedDuration: 5, authoritativeDuration: 200,
            startedAt: .now, completionOutcome: .manualNext, confirmedPlay: true,
            signalHygiene: hygiene, source: source
        )
    }

    func testFaultsInterruptionsAndRapidNavigationNeverBecomeNegativePreference() {
        let identity = SongIdentity(artist: "Artist", title: "Song")
        XCTAssertLessThan(RecommendationPersonalizationProfile(events: [earlySkip([])]).adjustment(for: identity).total, 0)
        for flag in [
            ListeningHistorySignalHygiene.hadPlaybackError, .hadStallRecovery, .hadAudioInterruption,
            .wasRapidNavigationBurst, .wasUnattendedUnplayableSkip
        ] {
            let profile = RecommendationPersonalizationProfile(events: [earlySkip(flag)])
            XCTAssertEqual(profile.adjustment(for: identity).total, 0, "Flag \(flag.rawValue) leaked into taste")
        }
    }

    func testSkippingInYourOwnLibraryIsOnlyAWeakSignal() {
        let identity = SongIdentity(artist: "Artist", title: "Song")
        let radio = RecommendationPersonalizationProfile(events: [earlySkip([], source: .recommendations)]).adjustment(for: identity).total
        let library = RecommendationPersonalizationProfile(events: [earlySkip([], source: .library)]).adjustment(for: identity).total
        XCTAssertLessThan(radio, library)
        XCTAssertLessThan(library, 0)
    }

    func testHistoryTagsAFastNextAsNavigationNotRejection() throws {
        let container = try ModelContainer(
            for: Track.self, Playlist.self, ListeningHistoryEntry.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let recorder = ListeningHistoryRecorder(modelContext: container.mainContext)
        let requestID = UUID()
        recorder.confirmPlayback(
            requestID: requestID,
            snapshot: ListeningHistorySnapshot(
                youtubeVideoID: "video", identity: SongIdentity(artist: "Artist", title: "Song"),
                artworkURL: nil, source: .recommendations, authoritativeDuration: 200
            ),
            mediaTime: 0
        )
        recorder.finalize(requestID: requestID, mediaTime: 1, outcome: .manualNext)
        let entry = try XCTUnwrap(container.mainContext.fetch(FetchDescriptor<ListeningHistoryEntry>()).first)
        XCTAssertTrue(ListeningHistorySignalHygiene(rawValue: entry.signalHygieneFlagsRawValue).contains(.wasRapidNavigationBurst))
        XCTAssertEqual(recorder.personalizationProfile().adjustment(for: SongIdentity(artist: "Artist", title: "Song")).total, 0)
    }

    private func finishedPlay(
        interrupt: Bool = false, recover: Bool = false
    ) throws -> (flags: ListeningHistorySignalHygiene, adjustment: Double) {
        let container = try ModelContainer(
            for: Track.self, Playlist.self, ListeningHistoryEntry.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let first = Track(title: "Song", youtubeURL: URL(string: "https://www.youtube.com/watch?v=video000001")!, youtubeVideoID: "video000001")
        let second = Track(title: "Next", youtubeURL: URL(string: "https://www.youtube.com/watch?v=video000002")!, youtubeVideoID: "video000002")
        let manager = PlaybackManager()
        manager.seedQueueForTesting(tracks: [first, second], currentIndex: 0)
        let player = AVPlayer(playerItem: AVPlayerItem(url: URL(string: "https://example.invalid/audio.m4a")!))
        let requestID = UUID()
        manager.seedInterruptionStateForTesting(state: .playing, requestID: requestID, player: player)
        manager.configureRecoveryForTesting(requestID: requestID, origin: .recommendations, cachedURLOnly: true, hasStarted: true)
        manager.configureListeningHistory(modelContext: container.mainContext)
        manager.confirmListeningHistoryForTesting(player: player, requestID: requestID)
        if interrupt { manager.handleAudioSessionInterruption(type: .began) }
        if recover {
            manager.testStreamURLProvider = { _ in URL(string: "https://rr.example.test/videoplayback")! }
            manager.testRecoveryPlaybackSink = { _, _, _, _ in }
            _ = manager.beginRecoveryForTesting(item: try XCTUnwrap(player.currentItem), requestID: requestID, midTrack: true, currentPosition: 4)
        }
        manager.testStreamURLProvider = { _ in URL(string: "https://rr.example.test/videoplayback")! }
        manager.nextTrack()
        let entry = try XCTUnwrap(container.mainContext.fetch(FetchDescriptor<ListeningHistoryEntry>()).first)
        XCTAssertEqual(entry.completionOutcomeRawValue, ListeningHistoryCompletionOutcome.manualNext.rawValue, "entry should be finalized by Next")
        // Treat the listen as a clear early skip so only hygiene decides the outcome.
        entry.listenedDuration = 8
        entry.authoritativeDuration = 200
        let recorder = ListeningHistoryRecorder(modelContext: container.mainContext)
        return (
            ListeningHistorySignalHygiene(rawValue: entry.signalHygieneFlagsRawValue),
            recorder.personalizationProfile().adjustment(for: SongIdentity(artist: entry.canonicalArtist, title: entry.canonicalTitle)).total
        )
    }

    func testAudioInterruptionBeforeNextIsRecordedAndNotHeldAgainstTheSong() throws {
        let result = try finishedPlay(interrupt: true)
        XCTAssertTrue(result.flags.contains(.hadAudioInterruption))
        XCTAssertEqual(result.adjustment, 0)
    }

    func testRecoveryBeforeNextIsRecordedAndNotHeldAgainstTheSong() throws {
        let result = try finishedPlay(recover: true)
        XCTAssertFalse(result.flags.intersection([.hadStallRecovery, .hadPlaybackError]).isEmpty)
        XCTAssertEqual(result.adjustment, 0)
    }
}
