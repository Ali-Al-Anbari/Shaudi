//
//  RadioPlaybackLiveTests.swift
//  ShaudiTests
//
//  Opt-in, on a physical device, over the network, audio muted:
//   TEST_RUNNER_SHAUDI_LIVE_BENCH=1 xcodebuild test -only-testing:ShaudiTests/RadioPlaybackLiveTests ...
//

import XCTest
@testable import Shaudi

@MainActor
final class RadioPlaybackLiveTests: XCTestCase {
    private func attach(_ object: Any, name: String) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        print("[radio-live] \(name) \(String(decoding: data, as: UTF8.self))")
    }

    private func currentID(_ manager: PlaybackManager) -> String? {
        manager.currentPlayableTrack?.youtubeVideoID ?? manager.currentTrack?.youtubeVideoID
    }

    private func isPlaying(_ manager: PlaybackManager) -> Bool {
        manager.currentPlayerForTesting?.timeControlStatus == .playing
    }

    private func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    private func store() -> RadioStationStore {
        RadioStationStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("radio-live-\(UUID()).json"),
                          userDefaults: UserDefaults(suiteName: "radio-live-\(UUID())")!)
    }

    func testSettingsChangeNeverTouchesWhatIsPlayingOrPreparedNext() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHAUDI_LIVE_BENCH"] == "1", "Opt-in live test; set SHAUDI_LIVE_BENCH=1")
        let stations = store()
        let manager = PlaybackManager()
        stations.connect(to: manager)
        let seed = SongIdentity(artist: "Queen", title: "Bohemian Rhapsody")
        let station = stations.station(seededBy: seed, videoID: "fJ9rUzIMcZQ", artworkURL: nil)

        var start = Date()
        RadioLauncher.play(station, resume: false, store: stations, playback: manager)
        let started = await waitUntil(30) { currentID(manager) == "fJ9rUzIMcZQ" && self.isPlaying(manager) }
        XCTAssertTrue(started, "station did not start playing")
        manager.currentPlayerForTesting?.isMuted = true
        let startMs = Date().timeIntervalSince(start) * 1000
        XCTAssertEqual(manager.activeRadioStationID, station.id)

        // Let Radio fill the queue and prepare the next song.
        let filled = await waitUntil(60) { manager.upcomingQueueTracks.count >= 3 && manager.preparedNextVideoIDForTesting != nil }
        XCTAssertTrue(filled, "Radio did not queue and prepare songs in time")
        let current = currentID(manager)
        let prepared = manager.preparedNextVideoIDForTesting
        let upcomingBefore = manager.upcomingQueueTracks.map(\.youtubeVideoID)
        let positionBefore = manager.currentPlayerForTesting?.currentTime().seconds ?? 0

        // Change the station's settings while it plays.
        var custom = RadioPreset.discovery.tuning; custom.variety = 0.9
        start = Date()
        stations.setOverride(custom, for: station.id)
        var checks: [[String: Any]] = []
        for delay in [0.2, 1.5, 4.0, 8.0] {
            try? await Task.sleep(for: .seconds(delay - (checks.isEmpty ? 0 : [0.2, 1.5, 4.0, 8.0][checks.count - 1])))
            let sameCurrent = currentID(manager) == current
            let samePrepared = manager.preparedNextVideoIDForTesting == prepared
            let firstUpcomingSame = manager.upcomingQueueTracks.first?.youtubeVideoID == upcomingBefore.first
            checks.append(["t": delay, "same_current": sameCurrent, "same_prepared": samePrepared, "same_first_upcoming": firstUpcomingSame,
                           "playing": isPlaying(manager), "upcoming": manager.upcomingQueueTracks.count])
            XCTAssertTrue(sameCurrent, "the playing song changed at \(delay)s")
            XCTAssertTrue(samePrepared, "the prepared-next song changed at \(delay)s")
            XCTAssertTrue(firstUpcomingSame, "the next song in the queue changed at \(delay)s")
            XCTAssertTrue(isPlaying(manager), "playback stopped at \(delay)s")
        }
        let positionAfter = manager.currentPlayerForTesting?.currentTime().seconds ?? 0
        XCTAssertGreaterThan(positionAfter, positionBefore + 6, "playback did not keep advancing")
        let upcomingAfter = manager.upcomingQueueTracks.map(\.youtubeVideoID)
        let tailReplaced = Set(upcomingBefore.dropFirst()).subtracting(upcomingAfter).count
        XCTAssertGreaterThanOrEqual(upcomingAfter.count, 3, "the queue did not refill after replanning")

        // The new settings persisted as this station's own.
        XCTAssertEqual(stations.station(station.id)?.override, custom)
        XCTAssertEqual(stations.defaults, RadioTuning.standard, "a station override must not change the defaults")

        // Resume: a fresh player picks the station up where it left off.
        stations.flush()
        let resumePoint = try XCTUnwrap(stations.station(station.id)?.resumePoint)
        manager.pause()
        let second = PlaybackManager()
        stations.connect(to: second)
        RadioLauncher.play(try XCTUnwrap(stations.station(station.id)), resume: true, store: stations, playback: second)
        let resumed = await waitUntil(30) { currentID(second) == resumePoint.videoID && self.isPlaying(second) }
        XCTAssertTrue(resumed, "the station did not resume from its last song")
        second.currentPlayerForTesting?.isMuted = true
        second.pause()

        try attach([
            "start_to_playing_ms": startMs, "queue_before": upcomingBefore.count, "queue_after": upcomingAfter.count,
            "tail_songs_replaced": tailReplaced, "checks": checks, "resumed_video": resumePoint.videoID,
            "advanced_seconds_during_change": positionAfter - positionBefore
        ], name: "radio-playback-live.json")
    }

    /// A station of several songs, edited while it plays: nothing playing, prepared or queued by the listener moves.
    func testStationEditsFollowWithoutInterruptingPlayback() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHAUDI_LIVE_BENCH"] == "1", "Opt-in live test; set SHAUDI_LIVE_BENCH=1")
        let stations = store()
        let manager = PlaybackManager()
        stations.connect(to: manager)
        let seeds = [
            RadioSeed(artist: "Queen", title: "Bohemian Rhapsody", videoID: "fJ9rUzIMcZQ", artworkURL: nil),
            RadioSeed(artist: "Adele", title: "Hello", videoID: "YQHsXMglC9A", artworkURL: nil),
            RadioSeed(artist: "Linkin Park", title: "Numb", videoID: "kXYiU_JCYtU", artworkURL: nil)
        ]
        let station = try XCTUnwrap(stations.station(seededBy: seeds, name: "Live mix"))

        let started = Date()
        RadioLauncher.play(station, resume: false, store: stations, playback: manager)
        let didStart = await waitUntil(30) { currentID(manager) == "fJ9rUzIMcZQ" && self.isPlaying(manager) }
        XCTAssertTrue(didStart, "station did not start")
        manager.currentPlayerForTesting?.isMuted = true
        let startMs = Date().timeIntervalSince(started) * 1000
        let filled = await waitUntil(75) { manager.upcomingQueueTracks.count >= 3 && manager.preparedNextVideoIDForTesting != nil }
        XCTAssertTrue(filled, "a multi-song station did not queue and prepare songs in time")
        let firstQueueMs = Date().timeIntervalSince(started) * 1000

        // The listener's own queue entry.
        let manual = Track(title: "Manual Pick", youtubeURL: URL(string: "https://www.youtube.com/watch?v=manualvid01")!, youtubeVideoID: "manualvid01")
        manager.addToQueue(manual)
        let manualCount = manager.manualQueueCount
        XCTAssertEqual(manualCount, 1)

        let current = currentID(manager)
        let prepared = manager.preparedNextVideoIDForTesting
        let firstUpcoming = manager.upcomingQueueTracks.first?.youtubeVideoID
        func unchanged(_ label: String) {
            XCTAssertEqual(currentID(manager), current, "the playing song changed: \(label)")
            XCTAssertEqual(manager.preparedNextVideoIDForTesting, prepared, "the prepared-next song changed: \(label)")
            XCTAssertEqual(manager.upcomingQueueTracks.first?.youtubeVideoID, firstUpcoming, "the next song changed: \(label)")
            XCTAssertEqual(manager.manualQueueCount, manualCount, "the listener's queue changed: \(label)")
            XCTAssertTrue(self.isPlaying(manager), "playback stopped: \(label)")
            XCTAssertTrue(manager.upcomingQueueTracks.contains { $0.youtubeVideoID == "manualvid01" }, "the manual song left the queue: \(label)")
        }
        var log: [[String: Any]] = []

        // 1. Add a seed.
        let positionBefore = manager.currentPlayerForTesting?.currentTime().seconds ?? 0
        XCTAssertTrue(stations.addSeed(RadioSeed(artist: "Radiohead", title: "Creep", videoID: "XFkzRNyygfk", artworkURL: nil), to: station.id))
        for delay in [0.3, 2.0, 6.0] { try? await Task.sleep(for: .seconds(delay)); unchanged("seed added +\(delay)s") }
        log.append(["step": "add seed", "queue": manager.upcomingQueueTracks.count])

        // 2. Exclude an artist that Radio queued after the prepared-next song.
        let tail = manager.upcomingQueueTracks.dropFirst(2).compactMap { $0.displayArtist }.first { !$0.isEmpty }
        if let tail {
            stations.exclude(artist: tail, from: station.id)
            try? await Task.sleep(for: .seconds(1.5))
            unchanged("artist excluded")
            let key = RecommendationEngine.leadArtistKey(tail)
            let leftovers = manager.upcomingQueueTracks.dropFirst(2).filter { RecommendationEngine.leadArtistKey($0.displayArtist ?? "") == key }
            XCTAssertTrue(leftovers.isEmpty, "an excluded artist is still queued")
            log.append(["step": "exclude artist", "artist": tail, "left_queued": leftovers.count])
        }

        // 3. Remove the seed again, then refresh.
        XCTAssertTrue(stations.removeSeed(key: seeds[2].key, from: station.id))
        try? await Task.sleep(for: .seconds(1.0)); unchanged("seed removed")
        let before = manager.upcomingQueueTracks.map(\.youtubeVideoID)
        XCTAssertTrue(manager.refreshRadioUpcoming())
        for delay in [0.3, 2.0, 6.0] { try? await Task.sleep(for: .seconds(delay)); unchanged("refresh +\(delay)s") }
        let refilled = await waitUntil(45) { manager.upcomingQueueTracks.count >= 3 }
        XCTAssertTrue(refilled, "refresh did not refill the queue")
        let after = manager.upcomingQueueTracks.map(\.youtubeVideoID)
        log.append(["step": "refresh", "before": before.count, "after": after.count, "tail_changed": Set(before.dropFirst(2)).symmetricDifference(after.dropFirst(2)).count])
        XCTAssertGreaterThan((manager.currentPlayerForTesting?.currentTime().seconds ?? 0), positionBefore + 8, "playback did not keep advancing through the edits")

        // 4. Resume lands on the same song, at the second it was left.
        manager.pause()
        let position = try XCTUnwrap(manager.radioPositionSnapshot)
        stations.recordPosition(stationID: station.id, videoID: position.videoID, seconds: position.seconds, duration: position.duration)
        stations.flush()
        XCTAssertEqual(stations.station(station.id)?.resumePoint?.videoID, position.videoID)
        let saved = try XCTUnwrap(stations.station(station.id)?.resumeSeconds)
        let second = PlaybackManager()
        stations.connect(to: second)
        RadioLauncher.play(try XCTUnwrap(stations.station(station.id)), resume: true, store: stations, playback: second)
        let didResume = await waitUntil(40) { currentID(second) == position.videoID && self.isPlaying(second) }
        XCTAssertTrue(didResume, "did not resume the same song")
        second.currentPlayerForTesting?.isMuted = true
        let resumedAt = second.currentPlayerForTesting?.currentTime().seconds ?? 0
        second.pause()
        XCTAssertEqual(resumedAt, saved, accuracy: 8, "resumed at \(resumedAt)s, saved \(saved)s")
        log.append(["step": "resume", "saved_seconds": saved, "resumed_at": resumedAt])

        try attach(["start_ms": startMs, "first_queue_ms": firstQueueMs, "steps": log], name: "radio-edit-live.json")
    }

    /// Real neighbourhoods for seeds from different worlds: the clustering must tell them apart, and the merged list must keep
    /// every direction instead of drifting to the blend.
    func testIncompatibleSeedsStayDistinctDirections() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHAUDI_LIVE_BENCH"] == "1", "Opt-in live test; set SHAUDI_LIVE_BENCH=1")
        // The engine as Radio ships it (the bundled artist model and song graph), with fresh pools in a temporary cache:
        // nothing from the app's own cache is read or written.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("radio-vibe-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = RecommendationBundleManager(root: root.appendingPathComponent("model"), environment: .init(allowsHeavyWork: { true }, bundledResources: Bundle.main.resourceURL))
        guard case .installed = await manager.installBundledModelIfNeeded() else { return XCTFail("model not installed") }
        let modelOptional = await manager.activeBundle()
        let model = try XCTUnwrap(modelOptional)
        let graphManager = RecommendationGraphManager(root: root.appendingPathComponent("graph"), environment: .init(allowsHeavyWork: { true }, bundledResources: Bundle.main.resourceURL))
        guard case .installed = await graphManager.installBundledGraphIfNeeded() else { return XCTFail("graph not installed") }
        let graphOptional = await graphManager.activeGraph()
        let graphValue = try XCTUnwrap(graphOptional)
        var hybrid = RecommendationHybridProvider()
        hybrid.mode = { .hybrid }; hybrid.bundle = { model }; hybrid.taste = { nil }; hybrid.allowsWork = { true }
        var graph = RecommendationGraphProvider()
        graph.mode = { .on }; graph.allowsWork = { true }; graph.graph = { graphValue }; graph.artistBundle = { model }
        var services = RecommendationEngineServices.live()
        services.fatigue = { $0.map { _ in (0, 0) } }
        let engine = RecommendationEngine(services: services, cache: RecommendationChannelCache(fileURL: root.appendingPathComponent("pool.json")),
                                          budget: 6, hybrid: hybrid, acoustic: nil, graph: graph)
        func seed(_ artist: String, _ title: String) -> RecommendationSeed {
            RecommendationSeed(youtubeVideoID: "x", rawTitle: title, displayedArtist: artist, sourceChannel: artist, userArtistOverride: artist)
        }
        // Two Arabic songs that belong together, plus one Western classic-rock song from a different world.
        let songs = [("Fairuz", "Kifak Inta"), ("Amr Diab", "Tamally Maak"), ("Queen", "Bohemian Rhapsody")]
        let seeds = songs.map { seed($0.0, $0.1) }
        print("[radio-live] cleaned seeds: \(seeds.map { "\($0.cleanedArtist) / \($0.cleanedTitle)" })")
        var neighbourhoods: [RadioSeedMixer.Neighbourhood] = []
        for (index, s) in seeds.enumerated() {
            var tracks: [LastFMSimilarTrack] = []
            do { tracks = try await engine.candidates(artist: songs[index].0, title: songs[index].1, limit: 40) } catch { print("[radio-live] \(songs[index].0) failed: \(error)") }
            neighbourhoods.append(.init(seed: s, tracks: tracks))
        }
        let sizes = neighbourhoods.map(\.tracks.count)
        try XCTSkipIf(sizes.contains { $0 < 8 }, "the network gave too little for one seed: \(sizes)")

        let directions = RadioSeedMixer.directions(of: neighbourhoods)
        let merged = RadioSeedMixer.merge(neighbourhoods)
        let first = Set(merged.prefix(12).map { SongIdentity(artist: $0.artist, title: $0.title) })
        func share(_ n: RadioSeedMixer.Neighbourhood) -> Int {
            Set(n.tracks.map { SongIdentity(artist: $0.artist, title: $0.title) }).intersection(first).count
        }
        let shares = neighbourhoods.map(share)
        let support = merged.prefix(12).map { ($0.features?.supportedBy ?? []).joined(separator: "+") }
        try attach(["neighbourhood_sizes": sizes, "directions": directions, "songs_in_first_12_from_each_seed": shares,
                    "first_12": merged.prefix(12).map { "\($0.artist) - \($0.title)" }, "supported_by": support], name: "radio-vibe-live.json")

        XCTAssertNotEqual(directions[0], directions[2], "Fairuz and Queen are different directions")
        XCTAssertNotEqual(directions[1], directions[2], "Amr Diab and Queen are different directions")
        for (index, count) in shares.enumerated() { XCTAssertGreaterThanOrEqual(count, 2, "seed \(index) is barely heard in the first twelve") }
    }

    /// Starting a station must cost no more than starting the same kind of song any other way.
    func testStationStartCostsNothingExtra() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHAUDI_LIVE_BENCH"] == "1", "Opt-in live test; set SHAUDI_LIVE_BENCH=1")
        let rounds = Int(ProcessInfo.processInfo.environment["SHAUDI_PLAYBACK_ROUNDS"] ?? "") ?? 4
        let ids = ["9bZkp7q19f0", "kJQP7kiw5Fk", "JGwWNGJdvx8", "60ItHLz5WEA", "OPf0YbXqDm0", "CevxZvSJLk8", "hT_nvWreIhg", "09R8_2nJtjg",
                   "lp-EO5I60KA", "pRpeEdMmmQ0", "450p7goxZqg", "7wtfhZwyrcc", "kXYiU_JCYtU", "2vjPBrBU-TM", "e-ORhEE9VVg", "IcrbM1l_BoI"]
        var plain: [Double] = [], radio: [Double] = []
        var index = 0
        for round in 0..<rounds {
            for condition in (round % 2 == 0 ? ["plain", "radio"] : ["radio", "plain"]) {
                let id = ids[index % ids.count]; index += 1
                let manager = PlaybackManager()
                let started = Date()
                if condition == "plain" {
                    let track = Track(title: id, youtubeURL: URL(string: "https://www.youtube.com/watch?v=\(id)")!, youtubeVideoID: id, duration: 200)
                    manager.play(track, in: [track], origin: .search)
                } else {
                    let stations = store()
                    let station = stations.station(seededBy: SongIdentity(artist: "Artist \(index)", title: "Song \(index)"), videoID: id, artworkURL: nil)
                    RadioLauncher.play(station, resume: false, store: stations, playback: manager)
                }
                let ok = await waitUntil(30) { currentID(manager) == id && self.isPlaying(manager) }
                let ms = Date().timeIntervalSince(started) * 1000
                manager.currentPlayerForTesting?.isMuted = true
                manager.pause()
                if ok { if condition == "plain" { plain.append(ms) } else { radio.append(ms) } }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        func median(_ v: [Double]) -> Double { v.isEmpty ? 0 : v.sorted()[v.count / 2] }
        try attach(["rounds": rounds, "plain_ms": plain, "radio_ms": radio, "plain_median": median(plain), "radio_median": median(radio),
                    "delta_median_ms": median(radio) - median(plain)], name: "radio-start-cost.json")
        XCTAssertGreaterThanOrEqual(plain.count, 2); XCTAssertGreaterThanOrEqual(radio.count, 2)
        XCTAssertLessThan(median(radio) - median(plain), 150, "starting a station added too much to start-up time")
    }
}
