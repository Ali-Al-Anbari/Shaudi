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
