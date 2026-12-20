import AVFoundation
import Foundation
import SwiftData
import XCTest
@testable import Shaudi

// Opt-in physical-device verification covering the checklist in docs/radio/seed-artist-preference.md:
//
//   TEST_RUNNER_SHAUDI_RADIO_DEVICE_CHECKS=1 xcodebuild test-without-building \
//       -only-testing:ShaudiTests/RadioDeviceVerificationTests ...
//
// Plays real YouTube audio (muted) and exercises real Deezer + YouTube Search on device without
// mutating the user's saved stations, library, or listening history.

@MainActor
final class RadioDeviceVerificationTests: XCTestCase {
    private var enabled: Bool {
        ProcessInfo.processInfo.environment["SHAUDI_RADIO_DEVICE_CHECKS"] == "1"
    }

    private func waitForPlaying(_ manager: PlaybackManager, videoID: String, timeout: TimeInterval = 25) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let player = manager.currentPlayerForTesting {
                player.isMuted = true
                if manager.currentPlayableTrack?.youtubeVideoID == videoID,
                   player.timeControlStatus == .playing
                {
                    return true
                }
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return false
    }

    private func waitUntil(timeout: TimeInterval, pollMs: UInt64 = 100, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(pollMs))
        }
        return condition()
    }

    private func artistOf(_ track: Track, in manager: PlaybackManager) -> String {
        if let identity = manager.recommendationIdentity(for: track), !identity.artist.isEmpty {
            return identity.artist
        }
        return track.title
    }

    private func matchesSeedArtist(_ track: Track, seedKeys: Set<String>, in manager: PlaybackManager) -> Bool {
        let identity = manager.recommendationIdentity(for: track)
        if let artist = identity?.artist {
            let lead = RecommendationEngine.leadArtistKey(artist)
            if seedKeys.contains(lead) { return true }
        }
        let titleNorm = SongNormalization.text(track.title)
        return seedKeys.contains { titleNorm.contains($0) }
    }

    // MARK: - Checks 1 & 2: Live 50% -> 100% and 100% -> 0% replan, zero stutter, manual queue preserved

    func testSingleSeedSlider50To100And0PreservesPlaybackAndManualQueue() async throws {
        try XCTSkipUnless(enabled, "Opt-in physical-device check; set SHAUDI_RADIO_DEVICE_CHECKS=1")

        let manager = PlaybackManager()
        defer { manager.stop() }

        let stationID = UUID()
        let seedVideoID = "fJ9rUzIMcZQ" // Queen - Bohemian Rhapsody
        let seedIdentity = SongIdentity(artist: "Queen", title: "Bohemian Rhapsody")
        let seedTrack = PlayableTrack(
            youtubeVideoID: seedVideoID,
            title: "Bohemian Rhapsody",
            channelTitle: "Queen Official",
            thumbnailURL: nil,
            duration: 355
        )
        let radioSeed = RadioSeed(artist: "Queen", title: "Bohemian Rhapsody", videoID: seedVideoID)

        manager.playRadioStation(
            stationID: stationID,
            seed: seedIdentity,
            seedVideoID: seedVideoID,
            start: seedTrack,
            startIdentity: seedIdentity,
            tuning: .standard, // 50%
            recentlyPlayed: [],
            seeds: [radioSeed]
        )

        let started = await waitForPlaying(manager, videoID: seedVideoID, timeout: 25)
        XCTAssertTrue(started, "Radio station failed to start playback on device")

        let populated = await waitUntil(timeout: 25) { manager.upcomingQueueTracks.count >= 2 }
        XCTAssertTrue(populated, "Initial 50% Radio queue did not populate (count=\(manager.upcomingQueueTracks.count))")

        // Insert a manually queued song (must survive every replan untouched).
        let manualTrack = Track(
            title: "Daft Punk - Instant Crush",
            youtubeURL: URL(string: "https://www.youtube.com/watch?v=a5uQMwRMHcs")!,
            youtubeVideoID: "a5uQMwRMHcs",
            duration: 337
        )
        manager.addToQueue(manualTrack)
        let manualID = manualTrack.youtubeVideoID
        let initialUpcoming = manager.upcomingQueueTracks.map(\.youtubeVideoID)
        let preservedNextID = initialUpcoming.first
        let initialAutoAfterNext = Set(initialUpcoming.dropFirst().filter { $0 != manualID })
        print("[radio-check] initial 50% upcoming=\(initialUpcoming.count) next=\(preservedNextID ?? "nil") autoAfterNext=\(initialAutoAfterNext)")

        // Monitor active playback continuously for stutters while dragging 50% -> 100% and replanning.
        var samples = 0
        var notPlayingSamples = 0
        let monitor = Task { @MainActor in
            while !Task.isCancelled {
                if let player = manager.currentPlayerForTesting {
                    player.isMuted = true
                    samples += 1
                    if player.timeControlStatus != .playing { notPlayingSamples += 1 }
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }

        // Simulate realistic slider drag: rapid intermediate updates before letting go at 100%.
        for step in [0.65, 0.80, 0.90, 1.0] {
            var t = RadioTuning.standard
            t.seedArtistPreference = step
            manager.updateRadioTuning(t, for: stationID)
            if step < 1.0 { try? await Task.sleep(for: .milliseconds(150)) }
        }

        let seedKeys: Set<String> = [RecommendationEngine.leadArtistKey("Queen")]
        let replannedTo100 = await waitUntil(timeout: 25) {
            let autoAfterNext = manager.upcomingQueueTracks.dropFirst().filter { $0.youtubeVideoID != manualID }
            guard !autoAfterNext.isEmpty else { return false }
            let changed = Set(autoAfterNext.map(\.youtubeVideoID)) != initialAutoAfterNext
            return changed && autoAfterNext.allSatisfy { self.matchesSeedArtist($0, seedKeys: seedKeys, in: manager) }
        }

        let upcomingAt100 = manager.upcomingQueueTracks
        let autoAt100 = Array(upcomingAt100.dropFirst().filter { $0.youtubeVideoID != manualID })
        print("[radio-check] at 100% upcoming=\(upcomingAt100.map { "\($0.youtubeVideoID):\(artistOf($0, in: manager)) - \($0.title)" })")
        XCTAssertTrue(replannedTo100, "At 100%, every replaced song after prepared-next must be by the seed artist (Queen)")
        XCTAssertEqual(upcomingAt100.first?.youtubeVideoID, preservedNextID, "Prepared-next track must not be replaced")
        XCTAssertTrue(upcomingAt100.contains { $0.youtubeVideoID == manualID }, "Manually queued track must remain intact at 100%")
        XCTAssertFalse(manager.radioSeedArtistsExhausted, "Queen has plenty of songs and must not be marked exhausted")

        // Check 2: Move slider 100% -> 0%: zero seed-artist songs in replaced automatic entries.
        let idsAt100 = Set(autoAt100.map(\.youtubeVideoID))
        var zeroTuning = RadioTuning.standard
        zeroTuning.seedArtistPreference = 0.0
        manager.updateRadioTuning(zeroTuning, for: stationID)

        let replannedTo0 = await waitUntil(timeout: 25) {
            let autoAfterNext = manager.upcomingQueueTracks.dropFirst().filter { $0.youtubeVideoID != manualID }
            guard !autoAfterNext.isEmpty else { return false }
            let changed = Set(autoAfterNext.map(\.youtubeVideoID)) != idsAt100
            return changed && autoAfterNext.allSatisfy { !self.matchesSeedArtist($0, seedKeys: seedKeys, in: manager) }
        }

        monitor.cancel()
        await monitor.value

        let upcomingAt0 = manager.upcomingQueueTracks
        print("[radio-check] at 0% upcoming=\(upcomingAt0.map { "\($0.youtubeVideoID):\(artistOf($0, in: manager)) - \($0.title)" })")
        let stalls = manager.currentPlayerForTesting?.currentItem?.accessLog()?.events.reduce(0) { $0 + max(0, $1.numberOfStalls) } ?? 0
        print("[radio-check] playback continuity notPlaying=\(notPlayingSamples)/\(samples) accessLogStalls=\(stalls)")

        XCTAssertTrue(replannedTo0, "At 0%, zero seed-artist (Queen) songs may appear in replaced upcoming entries")
        XCTAssertEqual(upcomingAt0.first?.youtubeVideoID, preservedNextID, "Prepared-next track must remain intact at 0%")
        XCTAssertTrue(upcomingAt0.contains { $0.youtubeVideoID == manualID }, "Manually queued track must remain intact at 0%")
        XCTAssertEqual(notPlayingSamples, 0, "Playing track must never stutter during Radio replanning")
        XCTAssertEqual(stalls, 0, "AVPlayer access log must show zero stalls during Radio replanning")
    }

    // MARK: - Check 3 & Exclusive Ends: Multi-seed 100% includes all seed artists; exhausted reports cleanly

    func testMultiSeedAt100IncludesBothArtistsAndExhaustionReportsWithoutFallback() async throws {
        try XCTSkipUnless(enabled, "Opt-in physical-device check; set SHAUDI_RADIO_DEVICE_CHECKS=1")

        let manager = PlaybackManager()
        defer { manager.stop() }

        let stationID = UUID()
        let seed1 = RadioSeed(artist: "Radiohead", title: "Creep", videoID: "XFkzRNyygfk")
        let seed2 = RadioSeed(artist: "Daft Punk", title: "Get Lucky", videoID: "5NV6Rdv1a3I")
        let startTrack = PlayableTrack(
            youtubeVideoID: seed1.videoID,
            title: seed1.title,
            channelTitle: seed1.artist,
            thumbnailURL: nil,
            duration: 238
        )
        var tuning = RadioTuning.standard
        tuning.seedArtistPreference = 1.0

        manager.playRadioStation(
            stationID: stationID,
            seed: seed1.identity,
            seedVideoID: seed1.videoID,
            start: startTrack,
            startIdentity: seed1.identity,
            tuning: tuning,
            recentlyPlayed: [],
            seeds: [seed1, seed2]
        )

        let started = await waitForPlaying(manager, videoID: seed1.videoID, timeout: 25)
        XCTAssertTrue(started, "Multi-seed Radio station failed to start")

        let populated = await waitUntil(timeout: 25) { manager.upcomingQueueTracks.count >= 2 }
        XCTAssertTrue(populated, "Multi-seed 100% station did not populate upcoming tracks")

        let seedKeys: Set<String> = [
            RecommendationEngine.leadArtistKey("Radiohead"),
            RecommendationEngine.leadArtistKey("Daft Punk")
        ]
        let upcoming = manager.upcomingQueueTracks
        print("[radio-check] multi-seed 100% upcoming=\(upcoming.map { "\($0.youtubeVideoID):\(artistOf($0, in: manager)) - \($0.title)" })")
        XCTAssertTrue(
            upcoming.allSatisfy { matchesSeedArtist($0, seedKeys: seedKeys, in: manager) },
            "At 100% multi-seed, every upcoming song must belong to Radiohead or Daft Punk"
        )

        // Verify both seed artists appear in the full 100% ranked candidate pool returned by RecommendationService.
        let service = RecommendationService()
        let mix = RadioSeedMix(
            seeds: [seed1.recommendationSeed, seed2.recommendationSeed],
            rotation: 0,
            exclusions: RadioExclusions()
        )
        let context = RecommendationResolutionContext(sessionID: UUID(), epochID: UUID(), upcomingCount: 0)
        let batch = try await service.recommendations(
            for: seed1.recommendationSeed,
            excludingVideoIDs: [],
            excludingSongIdentities: [],
            context: context,
            tuning: tuning,
            mix: mix
        )
        let allArtists = batch.recommendations.map(\.artist) + batch.reservoirCandidates.map(\.artist)
        let artistsFound = Set(allArtists.map(RecommendationEngine.leadArtistKey))
        print("[radio-check] multi-seed 100% batch recCount=\(batch.recommendations.count) reservoir=\(batch.reservoirCandidates.count) artists=\(artistsFound) exhausted=\(batch.seedArtistsExhausted)")
        XCTAssertEqual(artistsFound, seedKeys, "Multi-seed 100% must include BOTH seed artists and NO unrelated artists")
        XCTAssertFalse(batch.seedArtistsExhausted)

        // Exhaustion check: exclude the seed artist at 100% so zero seed songs remain -> exhausted=true, no other artist substituted!
        let exhaustedManager = PlaybackManager()
        defer { exhaustedManager.stop() }
        let exhaustedStationID = UUID()
        let exclusions = RadioExclusions(songs: [], artists: ["Queen"])
        let exhaustedSeed = RadioSeed(artist: "Queen", title: "Bohemian Rhapsody", videoID: "fJ9rUzIMcZQ")
        let exhaustedTrack = PlayableTrack(
            youtubeVideoID: exhaustedSeed.videoID,
            title: exhaustedSeed.title,
            channelTitle: "Queen Official",
            thumbnailURL: nil,
            duration: 355
        )
        exhaustedManager.playRadioStation(
            stationID: exhaustedStationID,
            seed: exhaustedSeed.identity,
            seedVideoID: exhaustedSeed.videoID,
            start: exhaustedTrack,
            startIdentity: exhaustedSeed.identity,
            tuning: tuning,
            recentlyPlayed: [],
            seeds: [exhaustedSeed],
            exclusions: exclusions
        )
        let exhaustedStarted = await waitForPlaying(exhaustedManager, videoID: exhaustedSeed.videoID, timeout: 25)
        XCTAssertTrue(exhaustedStarted, "Exhaustion check station failed to start")
        let flagged = await waitUntil(timeout: 20) { exhaustedManager.radioSeedArtistsExhausted }
        print("[radio-check] exhausted100 flag=\(exhaustedManager.radioSeedArtistsExhausted) upcoming=\(exhaustedManager.upcomingQueueTracks.count)")
        XCTAssertTrue(flagged, "At 100% with no remaining seed-artist songs, radioSeedArtistsExhausted must turn on")
        XCTAssertTrue(exhaustedManager.upcomingQueueTracks.isEmpty, "Once exhausted at 100%, no unrelated artist may be queued")
    }

    // MARK: - Check 4: Audio-critical defer check (no replan during buffering/seeking)

    func testReplanDefersWhileAudioCriticalAndRunsAfterwards() async throws {
        try XCTSkipUnless(enabled, "Opt-in physical-device check; set SHAUDI_RADIO_DEVICE_CHECKS=1")

        let manager = PlaybackManager()
        defer { manager.stop() }

        let stationID = UUID()
        let seedVideoID = "fJ9rUzIMcZQ"
        let seedIdentity = SongIdentity(artist: "Queen", title: "Bohemian Rhapsody")
        let seedTrack = PlayableTrack(
            youtubeVideoID: seedVideoID,
            title: "Bohemian Rhapsody",
            channelTitle: "Queen Official",
            thumbnailURL: nil,
            duration: 355
        )
        manager.playRadioStation(
            stationID: stationID,
            seed: seedIdentity,
            seedVideoID: seedVideoID,
            start: seedTrack,
            startIdentity: seedIdentity,
            tuning: .standard,
            recentlyPlayed: [],
            seeds: [RadioSeed(artist: "Queen", title: "Bohemian Rhapsody", videoID: seedVideoID)]
        )
        let started = await waitForPlaying(manager, videoID: seedVideoID, timeout: 25)
        XCTAssertTrue(started)
        let populated = await waitUntil(timeout: 25) { manager.upcomingQueueTracks.count >= 2 }
        XCTAssertTrue(populated)
        let beforeIDs = manager.upcomingQueueTracks.map(\.youtubeVideoID)

        // Hold an audio-critical lease (simulating active seeking/buffering) across the 700 ms debounce window.
        RecommendationPlaybackActivity.begin(.seeking)
        defer { RecommendationPlaybackActivity.end(.seeking) }
        var tuning = RadioTuning.standard
        tuning.seedArtistPreference = 1.0
        manager.updateRadioTuning(tuning, for: stationID)
        try? await Task.sleep(for: .milliseconds(1200))
        let duringCriticalIDs = manager.upcomingQueueTracks.map(\.youtubeVideoID)
        XCTAssertEqual(duringCriticalIDs, beforeIDs, "Replan must not mutate the queue while audio is critical (seeking/buffering)")
        print("[radio-check] audio-critical guard held: queue unchanged during seeking lease")
        RecommendationPlaybackActivity.end(.seeking)

        // After the lease ends, the deferred retry (2.5 s) completes the replan cleanly.
        let seedKeys: Set<String> = [RecommendationEngine.leadArtistKey("Queen")]
        let replannedAfter = await waitUntil(timeout: 25) {
            let afterNext = manager.upcomingQueueTracks.dropFirst()
            return !afterNext.isEmpty && afterNext.allSatisfy { self.matchesSeedArtist($0, seedKeys: seedKeys, in: manager) }
        }
        print("[radio-check] post-critical replan succeeded=\(replannedAfter)")
        XCTAssertTrue(replannedAfter, "Deferred replan must execute after audio-critical state ends")
    }

    // MARK: - Check 5: Radio search shows Filtered Videos (N) without re-searching until tapped

    func testRadioSearchShowsFilteredVideosWithoutExtraSearch() async throws {
        try XCTSkipUnless(enabled, "Opt-in physical-device check; set SHAUDI_RADIO_DEVICE_CHECKS=1")

        let search = RadioSearchModel()
        var foundFiltered = false
        for query in ["Kendrick Lamar Not Like Us", "Travis Scott SICKO MODE", "Drake God's Plan"] {
            search.query = query
            search.queryChanged()
            let done = await waitUntil(timeout: 15) {
                if case .results = search.phase { return true }
                if case .failed = search.phase { return true }
                return false
            }
            guard done, case .results = search.phase else { continue }
            print("[radio-check] radio search query=\"\(query)\" ranked=\(search.results.count) filtered=\(search.filtered.count) reasons=\(search.filtered.map(\.reason.label))")
            if !search.filtered.isEmpty {
                foundFiltered = true
                XCTAssertFalse(search.showsFiltered, "Filtered videos must remain collapsed until tapped")
                let rankedIDs = Set(search.results.map(\.id))
                let filteredIDs = Set(search.filtered.map(\.result.id))
                XCTAssertTrue(rankedIDs.isDisjoint(with: filteredIDs), "Filtered videos must not appear in ranked list before reveal")
                let snapshotBeforeToggle = search.results
                search.showsFiltered = true
                XCTAssertEqual(search.results, snapshotBeforeToggle, "Revealing filtered videos must not mutate or re-fetch ranked results")
                break
            }
        }
        XCTAssertTrue(foundFiltered, "Expected at least one mainstream explicit/viral query to produce Filtered Videos (N) in Radio search")
    }

    // MARK: - P0 End-to-End Flow Verification: Library, Playlist, Search, and Radio + Acoustic Enrichment

    func testEndToEndRealAppFlowsLibraryPlaylistSearchAndRadioWithAcousticEnrichment() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["SHAUDI_REAL_FLOWS_CHECK"] == "1",
            "Opt-in real-flows check; set SHAUDI_REAL_FLOWS_CHECK=1"
        )

        // 1. Library flow
        do {
            let manager = PlaybackManager()
            defer { manager.stop() }
            let track = Track(
                title: "Queen - Bohemian Rhapsody",
                youtubeURL: URL(string: "https://www.youtube.com/watch?v=fJ9rUzIMcZQ")!,
                youtubeVideoID: "fJ9rUzIMcZQ",
                duration: 355
            )
            manager.play(track, in: [track], origin: .library)
            let playing = await waitForPlaying(manager, videoID: "fJ9rUzIMcZQ", timeout: 25)
            print("[real-flows] library playing=\(playing)")
            XCTAssertTrue(playing, "Library track playback failed")
        }

        // 2. Playlist flow (regular + predetermined shuffle with pre-resolution)
        do {
            let container = try ModelContainer(for: Track.self, Playlist.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            let playlist = Playlist(name: "Real Flow Playlist")
            container.mainContext.insert(playlist)
            let tracks = [
                Track(title: "The Weeknd - Blinding Lights", youtubeURL: URL(string: "https://www.youtube.com/watch?v=4NRXx6U8ABQ")!, youtubeVideoID: "4NRXx6U8ABQ", duration: 200),
                Track(title: "Daft Punk - Get Lucky", youtubeURL: URL(string: "https://www.youtube.com/watch?v=5NV6Rdv1a3I")!, youtubeVideoID: "5NV6Rdv1a3I", duration: 248),
                Track(title: "Coldplay - Yellow", youtubeURL: URL(string: "https://www.youtube.com/watch?v=yKNxeF4KMsY")!, youtubeVideoID: "yKNxeF4KMsY", duration: 266),
                Track(title: "Adele - Hello", youtubeURL: URL(string: "https://www.youtube.com/watch?v=YQHsXMglC9A")!, youtubeVideoID: "YQHsXMglC9A", duration: 295)
            ]
            let manager = PlaybackManager()
            defer { manager.stop() }
            let wasShuffling = manager.isShuffleEnabled
            if manager.isShuffleEnabled { manager.toggleShuffle() }
            manager.preResolvePlaylistHeads(tracks, playlistID: playlist.persistentModelID)
            try? await Task.sleep(for: .seconds(1))
            manager.restartPlaylist(tracks, playlistID: playlist.persistentModelID)
            let regPlaying = await waitForPlaying(manager, videoID: tracks[0].youtubeVideoID, timeout: 25)
            print("[real-flows] playlist regular playing=\(regPlaying)")
            XCTAssertTrue(regPlaying, "Playlist regular playback failed")

            manager.toggleShuffle()
            let shuffleTarget = manager.predeterminedShuffleOrder(tracks, playlistID: playlist.persistentModelID).first!.youtubeVideoID
            manager.restartPlaylist(tracks, playlistID: playlist.persistentModelID)
            let shufPlaying = await waitForPlaying(manager, videoID: shuffleTarget, timeout: 25)
            print("[real-flows] playlist shuffle playing=\(shufPlaying) target=\(shuffleTarget)")
            XCTAssertTrue(shufPlaying, "Playlist predetermined shuffle playback failed")
            if manager.isShuffleEnabled != wasShuffling { manager.toggleShuffle() }
        }

        // 3. Search flow (YouTube Data API search -> SearchRelevanceFilter -> tap to play)
        do {
            let page = try await YouTubeMetadataClient().search(query: "Daft Punk Instant Crush")
            let knowledge = await SearchLocalKnowledge.live()
            let outcome = SearchRelevanceFilter.process(query: "Daft Punk Instant Crush", results: page.results, knowledge: knowledge)
            let top = try XCTUnwrap(outcome.rankedResults.first, "Search returned no ranked results")
            let manager = PlaybackManager()
            defer { manager.stop() }
            let playable = PlayableTrack(
                youtubeVideoID: top.youtubeVideoID,
                title: top.title,
                channelTitle: top.channelTitle,
                thumbnailURL: top.thumbnailURL,
                duration: top.duration
            )
            manager.play(playable)
            let playing = await waitForPlaying(manager, videoID: top.youtubeVideoID, timeout: 25)
            print("[real-flows] search playing=\(playing) videoID=\(top.youtubeVideoID) title=\"\(top.title)\"")
            XCTAssertTrue(playing, "Search result playback failed")
        }

        // 4. Radio flow + live AcousticFeatureService enrichment (the exact Release crash path!)
        do {
            let manager = PlaybackManager()
            defer { manager.stop() }
            let stationID = UUID()
            let seed = RadioSeed(artist: "Radiohead", title: "Weird Fishes / Arpeggi", videoID: "TNRCvG9YtYI")
            let startTrack = PlayableTrack(youtubeVideoID: seed.videoID, title: seed.title, channelTitle: seed.artist, thumbnailURL: nil, duration: 318)
            manager.playRadioStation(
                stationID: stationID,
                seed: seed.identity,
                seedVideoID: seed.videoID,
                start: startTrack,
                startIdentity: seed.identity,
                tuning: .standard,
                recentlyPlayed: [],
                seeds: [seed]
            )
            let playing = await waitForPlaying(manager, videoID: seed.videoID, timeout: 25)
            XCTAssertTrue(playing, "Radio station failed to start")

            // Exercise AcousticFeatureService.enrich concurrently with live Radio playback (exact -O WMO crash trigger).
            let acousticService = AcousticFeatureService(fileURL: nil, gate: { true }, isCellular: { false })
            let acousticSeed = AcousticCandidate(key: "radiohead\u{1F}weird fishes", artist: "Radiohead", title: "Weird Fishes / Arpeggi")
            let acousticCandidates = [
                AcousticCandidate(key: "radiohead\u{1F}reckoner", artist: "Radiohead", title: "Reckoner"),
                AcousticCandidate(key: "radiohead\u{1F}nude", artist: "Radiohead", title: "Nude"),
                AcousticCandidate(key: "thom yorke\u{1F}hearing damage", artist: "Thom Yorke", title: "Hearing Damage"),
                AcousticCandidate(key: "portishead\u{1F}glory box", artist: "Portishead", title: "Glory Box")
            ]
            async let enrichReport = acousticService.enrich(seed: acousticSeed, candidates: acousticCandidates)

            let populated = await waitUntil(timeout: 25) { manager.upcomingQueueTracks.count >= 2 }
            let report = await enrichReport
            let stillPlaying = manager.currentPlayerForTesting?.timeControlStatus == .playing
            let stalls = manager.currentPlayerForTesting?.currentItem?.accessLog()?.events.reduce(0) { $0 + max(0, $1.numberOfStalls) } ?? 0
            print("[real-flows] radio playing=\(stillPlaying) upcoming=\(manager.upcomingQueueTracks.count) stalls=\(stalls) acousticRequested=\(report.requested) acousticIdentities=\(report.identitiesResolved) acousticFeatures=\(report.withFeatures)")
            XCTAssertTrue(populated, "Radio upcoming queue did not populate")
            XCTAssertTrue(stillPlaying, "Radio stopped playing during concurrent enrichment")
            XCTAssertEqual(stalls, 0, "Radio stuttered during concurrent enrichment")
            XCTAssertGreaterThan(report.identitiesResolved, 0, "Live acoustic enrichment should resolve identities without crashing")
        }
    }
}
