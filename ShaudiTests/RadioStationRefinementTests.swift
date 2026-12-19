import ImageIO
import UIKit
import XCTest
@testable import Shaudi

// Radio 2.0: station customisation, seeds, exclusions, resume position, and the migration that protects stations
// saved by the first version. No network, no personal data; every store lives in a temporary directory.
@MainActor
final class RadioStationRefinementTests: XCTestCase {
    private func store(_ url: URL? = nil) -> RadioStationStore {
        RadioStationStore(fileURL: url, userDefaults: UserDefaults(suiteName: UUID().uuidString)!)
    }

    private func seed(_ artist: String, _ title: String, _ id: String = UUID().uuidString) -> RadioSeed {
        RadioSeed(artist: artist, title: title, videoID: id, artworkURL: nil)
    }

    // MARK: Migration

    /// A file exactly as the first version of Radio wrote it: no version, no seeds, no names or pins.
    private let legacyFile = """
    {"stations":[{"id":"6C1F6B2A-0A55-4B7D-9D5B-0E4F6C0D1111","seedArtist":"Queen","seedTitle":"Bohemian Rhapsody",
    "seedVideoID":"fJ9rUzIMcZQ","artworkURL":"https://i.ytimg.com/vi/fJ9rUzIMcZQ/hqdefault.jpg","createdAt":788918400,
    "lastPlayedAt":788922000,"playCount":3,
    "override":{"preset":"discovery","closeness":0.35,"personalTaste":0.35,"discovery":0.9,"variety":0.7,"songInfluence":0.5,
    "artistInfluence":0.35,"acousticInfluence":0.35,"adaptiveSteering":true,"learnFromStation":false},
    "recent":[{"artist":"Led Zeppelin","title":"Kashmir","videoID":"aaaaaaaaaaa","playedAt":788922000}]}]}
    """

    func testStationsSavedByTheFirstVersionLoadUnchangedAndAreBackedUp() throws {
        let dir = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("stations.json")
        try Data(legacyFile.utf8).write(to: url)

        let s = store(url)
        let station = try XCTUnwrap(s.stations.first)
        XCTAssertEqual(s.stations.count, 1)
        XCTAssertEqual(station.id.uuidString, "6C1F6B2A-0A55-4B7D-9D5B-0E4F6C0D1111")
        XCTAssertEqual(station.seeds.count, 1)
        XCTAssertEqual(station.seedArtist, "Queen"); XCTAssertEqual(station.seedTitle, "Bohemian Rhapsody")
        XCTAssertEqual(station.seedVideoID, "fJ9rUzIMcZQ")
        XCTAssertEqual(station.playCount, 3)
        XCTAssertEqual(station.override?.discovery, 0.9); XCTAssertEqual(station.override?.learnFromStation, false)
        XCTAssertEqual(station.resumePoint?.title, "Kashmir")
        XCTAssertFalse(station.isPinned); XCTAssertNil(station.name); XCTAssertNil(station.artworkID)
        XCTAssertEqual(station.displayName, "Bohemian Rhapsody")

        // The original bytes are kept before anything is written over them.
        let backup = dir.appendingPathComponent("stations.v1.backup.json")
        XCTAssertEqual(try Data(contentsOf: backup), Data(legacyFile.utf8))

        // Saved again, the file still carries the first version's keys, so an older build can read it.
        s.flush()
        let written = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let stations = try XCTUnwrap(written?["stations"] as? [[String: Any]])
        XCTAssertEqual(stations.first?["seedTitle"] as? String, "Bohemian Rhapsody")
        XCTAssertEqual(stations.first?["seedVideoID"] as? String, "fJ9rUzIMcZQ")
        XCTAssertEqual(written?["version"] as? Int, RadioStationStore.schemaVersion)
        // The backup is never overwritten by a later load.
        _ = store(url)
        XCTAssertEqual(try Data(contentsOf: backup), Data(legacyFile.utf8))
    }

    func testOneUnreadableStationCostsOnlyThatStation() throws {
        let dir = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("stations.json")
        let broken = legacyFile.replacingOccurrences(of: "{\"stations\":[", with: "{\"stations\":[{\"id\":\"nope\"},")
        try Data(broken.utf8).write(to: url)
        XCTAssertEqual(store(url).stations.count, 1)
    }

    func testAnUnreadableFileIsKeptNotOverwritten() throws {
        let dir = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("stations.json")
        try Data("{not json".utf8).write(to: url)
        let s = store(url)
        XCTAssertTrue(s.stations.isEmpty)
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("stations.unreadable.json")), Data("{not json".utf8))
    }

    func testEveryNewFieldSurvivesARoundTrip() throws {
        let dir = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("stations.json")
        let a = store(url)
        let station = try XCTUnwrap(a.station(seededBy: [seed("Fairuz", "Nassam Alayna"), seed("Radiohead", "Reckoner"), seed("Khruangbin", "Maria También")], name: "Late drive"))
        a.setPinned(true, for: station.id)
        let artwork = UUID()
        a.setArtwork(artwork, for: station.id)
        a.exclude(song: SongIdentity(artist: "Radiohead", title: "Creep"), from: station.id)
        a.exclude(artist: "Coldplay", from: station.id)
        a.recordPlayed(stationID: station.id, identity: SongIdentity(artist: "Adele", title: "Hello"), videoID: "helloVideo01", artworkURL: nil)
        a.recordPosition(stationID: station.id, videoID: "helloVideo01", seconds: 61.5, duration: 295)
        a.flush()

        let b = try XCTUnwrap(store(url).stations.first)
        XCTAssertEqual(b.seeds.map(\.title), ["Nassam Alayna", "Reckoner", "Maria También"])
        XCTAssertEqual(b.name, "Late drive"); XCTAssertTrue(b.isPinned); XCTAssertNotNil(b.pinnedAt)
        XCTAssertEqual(b.artworkID, artwork)
        XCTAssertEqual(b.exclusions.songs.count, 1); XCTAssertEqual(b.exclusions.artists, ["Coldplay"])
        XCTAssertEqual(b.position?.seconds, 61.5); XCTAssertEqual(b.resumeSeconds, 61.5)
    }

    // MARK: Sorting, pinning, naming

    func testStationsSortByRecentPlayWithPinnedFirst() {
        let s = store()
        let a = s.station(seededBy: SongIdentity(artist: "A", title: "One"), videoID: "1", artworkURL: nil)
        let b = s.station(seededBy: SongIdentity(artist: "B", title: "Two"), videoID: "2", artworkURL: nil)
        let c = s.station(seededBy: SongIdentity(artist: "C", title: "Three"), videoID: "3", artworkURL: nil)
        let now = Date()
        s.recordPlayed(stationID: a.id, identity: a.seedIdentity, videoID: "1", artworkURL: nil, at: now.addingTimeInterval(-300))
        s.recordPlayed(stationID: b.id, identity: b.seedIdentity, videoID: "2", artworkURL: nil, at: now.addingTimeInterval(-100))
        s.recordPlayed(stationID: c.id, identity: c.seedIdentity, videoID: "3", artworkURL: nil, at: now.addingTimeInterval(-200))
        XCTAssertEqual(s.sorted.map(\.id), [b.id, c.id, a.id])
        s.setPinned(true, for: a.id)
        XCTAssertEqual(s.sorted.map(\.id), [a.id, b.id, c.id], "pinned first, then by recent play")
        s.setPinned(true, for: c.id)
        XCTAssertEqual(s.sorted.map(\.id), [c.id, a.id, b.id], "pinned stations also order by recent play")
        s.setPinned(false, for: a.id)
        XCTAssertEqual(s.sorted.map(\.id), [c.id, b.id, a.id])
        XCTAssertNil(s.station(a.id)?.pinnedAt)
    }

    func testRenamingTrimsAndAnEmptyNameRestoresTheDefault() {
        let s = store()
        let a = s.station(seededBy: SongIdentity(artist: "Queen", title: "Bohemian Rhapsody"), videoID: "x", artworkURL: nil)
        s.rename(a.id, to: "  Sunday morning  ")
        XCTAssertEqual(s.station(a.id)?.displayName, "Sunday morning")
        s.rename(a.id, to: "   ")
        XCTAssertEqual(s.station(a.id)?.displayName, "Bohemian Rhapsody")
        s.rename(a.id, to: String(repeating: "x", count: 200))
        XCTAssertEqual(s.station(a.id)?.displayName.count, 60)
    }

    func testDuplicateCopiesSettingsAndSeedsButNotHistory() throws {
        let s = store()
        let a = try XCTUnwrap(s.station(seededBy: [seed("A", "One"), seed("B", "Two")], name: "Mix"))
        s.setOverride(RadioPreset.discovery.tuning, for: a.id)
        s.exclude(artist: "Z", from: a.id)
        s.recordPlayed(stationID: a.id, identity: SongIdentity(artist: "Q", title: "R"), videoID: "q", artworkURL: nil)
        s.setPinned(true, for: a.id)
        let copy = try XCTUnwrap(s.duplicate(a.id))
        XCTAssertNotEqual(copy.id, a.id)
        XCTAssertEqual(copy.displayName, "Mix Copy")
        XCTAssertEqual(copy.seeds.map(\.key), a.seeds.map(\.key))
        XCTAssertEqual(copy.override, RadioPreset.discovery.tuning)
        XCTAssertEqual(copy.exclusions.artists, ["Z"])
        XCTAssertTrue(copy.recent.isEmpty); XCTAssertNil(copy.lastPlayedAt); XCTAssertFalse(copy.isPinned)
        XCTAssertEqual(s.stations.count, 2)
        s.delete(a.id)
        XCTAssertEqual(s.stations.map(\.id), [copy.id], "deleting one leaves the copy")
    }

    // MARK: Artwork

    func testCustomArtworkIsKeptDuplicatedAndRemovedWithTheStation() throws {
        let s = store()
        let a = s.station(seededBy: SongIdentity(artist: "A", title: "One"), videoID: "1", artworkURL: nil)
        let id = UUID()
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40)).image { ctx in
            UIColor.systemPink.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
        }
        try ArtworkStorage.savePlaylistImage(image, for: id)
        s.setArtwork(id, for: a.id)
        XCTAssertNotNil(ArtworkStorage.playlistCover(for: id))

        let copy = try XCTUnwrap(s.duplicate(a.id))
        let copyArt = try XCTUnwrap(copy.artworkID)
        XCTAssertNotEqual(copyArt, id)
        XCTAssertNotNil(ArtworkStorage.playlistCover(for: copyArt))

        s.restoreAutomaticArtwork(for: a.id)
        XCTAssertNil(s.station(a.id)?.artworkID)
        XCTAssertNil(ArtworkStorage.playlistImage(for: id), "the chosen artwork is removed when automatic artwork is restored")
        XCTAssertNotNil(ArtworkStorage.playlistCover(for: copyArt), "the copy keeps its own")

        s.delete(copy.id)
        XCTAssertNil(ArtworkStorage.playlistImage(for: copyArt))
    }

    func testAnimatedGIFArtworkPersistsThroughTheSharedStorage() throws {
        let id = UUID(); defer { ArtworkStorage.deletePlaylistImage(for: id) }
        let data = makeGIF(frames: 3)
        try ArtworkStorage.savePlaylistGIF(data, for: id)
        ArtworkStorage.clearPlaylistCoverCache()
        guard case .animatedGIF(let image, _) = try XCTUnwrap(ArtworkStorage.playlistCover(for: id)) else { return XCTFail("expected an animated cover") }
        XCTAssertEqual(image.images?.count, 3)
    }

    /// The whole journey of a GIF cover: saved with the crop the listener framed, chosen for a station, still there after a
    /// relaunch (a new store reading the same file, a cold artwork cache), replaced by a photo, and then gone from disk.
    func testAGIFCoverWithItsCropSurvivesARelaunchAndIsRemovedWhenReplaced() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("radio-gif-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let gifID = UUID(), photoID = UUID()
        defer { ArtworkStorage.deletePlaylistImage(for: gifID); ArtworkStorage.deletePlaylistImage(for: photoID) }
        let first = store(file)
        let station = first.station(seededBy: SongIdentity(artist: "A", title: "One"), videoID: "1", artworkURL: nil)
        let crop = ArtworkCrop(scale: 2, normalizedOffsetX: 0.25, normalizedOffsetY: -0.1)
        try ArtworkStorage.savePlaylistGIF(makeGIF(frames: 4), crop: crop, for: gifID)
        first.setArtwork(gifID, for: station.id)
        first.flush()

        ArtworkStorage.clearPlaylistCoverCache()
        let relaunched = store(file)
        let artworkID = try XCTUnwrap(relaunched.station(station.id)?.artworkID)
        XCTAssertEqual(artworkID, gifID)
        guard case .animatedGIF(let image, let storedCrop) = try XCTUnwrap(ArtworkStorage.playlistCover(for: artworkID)) else { return XCTFail("expected a GIF") }
        XCTAssertEqual(image.images?.count, 4, "every frame is kept")
        XCTAssertEqual(storedCrop, crop, "the framing the listener chose is kept")
        XCTAssertNotNil(ArtworkStorage.playlistGIFData(for: gifID))

        let photo = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40)).image { ctx in UIColor.blue.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 40)) }
        try ArtworkStorage.savePlaylistImage(photo, for: photoID)
        relaunched.setArtwork(photoID, for: station.id)
        XCTAssertNil(ArtworkStorage.playlistGIFData(for: gifID), "the replaced GIF is deleted from disk")
        XCTAssertNil(ArtworkStorage.playlistCover(for: gifID))
        guard case .image = try XCTUnwrap(ArtworkStorage.playlistCover(for: photoID)) else { return XCTFail("expected a photo") }
    }

    // MARK: Seeds

    func testSeedsAreAddedRemovedAndReplacedAndNeverEmpty() throws {
        let s = store()
        var changes: [UUID] = []
        s.contentDidChange = { changes.append($0) }
        let a = s.station(seededBy: SongIdentity(artist: "A", title: "One"), videoID: "1", artworkURL: nil)
        XCTAssertTrue(s.addSeed(seed("B", "Two"), to: a.id))
        XCTAssertFalse(s.addSeed(seed("b", "Two (Remastered 2011)"), to: a.id), "the same song is not added twice")
        XCTAssertEqual(s.station(a.id)?.seeds.count, 2)
        XCTAssertTrue(s.replaceSeed(key: RadioSeed.key(for: SongIdentity(artist: "B", title: "Two")), with: seed("C", "Three"), in: a.id))
        XCTAssertEqual(s.station(a.id)?.seeds.map(\.title), ["One", "Three"])
        XCTAssertFalse(s.replaceSeed(key: RadioSeed.key(for: SongIdentity(artist: "C", title: "Three")), with: seed("A", "One"), in: a.id), "cannot replace with a seed the station has")
        XCTAssertTrue(s.removeSeed(key: RadioSeed.key(for: SongIdentity(artist: "A", title: "One")), from: a.id))
        XCTAssertEqual(s.station(a.id)?.seedTitle, "Three", "the next seed becomes the anchor")
        XCTAssertFalse(s.removeSeed(key: RadioSeed.key(for: SongIdentity(artist: "C", title: "Three")), from: a.id), "the last seed stays")
        XCTAssertEqual(changes.count, 3)
    }

    func testStationsAreCappedAtTheSeedLimit() throws {
        let s = store()
        let station = try XCTUnwrap(s.station(seededBy: (0..<30).map { seed("Artist \($0)", "Song \($0)") }))
        XCTAssertEqual(station.seeds.count, RadioStation.maximumSeeds)
        XCTAssertFalse(s.addSeed(seed("New", "Song"), to: station.id))
    }

    func testSameSongsMakeTheSameMultiSeedStation() throws {
        let s = store()
        let a = try XCTUnwrap(s.station(seededBy: [seed("A", "One"), seed("B", "Two")]))
        let b = try XCTUnwrap(s.station(seededBy: [seed("B", "Two"), seed("A", "One")]))
        XCTAssertEqual(a.id, b.id)
        XCTAssertNil(s.station(seededBy: []))
    }

    func testStartingARadioFromASongReusesItsSingleSongStationButNotAMixThatContainsIt() throws {
        let s = store()
        let mix = try XCTUnwrap(s.station(seededBy: [seed("A", "One"), seed("B", "Two")]))
        let single = s.station(seededBy: SongIdentity(artist: "A", title: "One"), videoID: "v", artworkURL: nil)
        XCTAssertNotEqual(mix.id, single.id)
    }

    // MARK: Exclusions

    func testExclusionsMatchLeadArtistsAndRemasteredSongsAndLiveOnlyInTheStation() throws {
        let s = store()
        let a = s.station(seededBy: SongIdentity(artist: "A", title: "One"), videoID: "1", artworkURL: nil)
        let b = s.station(seededBy: SongIdentity(artist: "B", title: "Two"), videoID: "2", artworkURL: nil)
        s.exclude(artist: "Coldplay feat. Rihanna", from: a.id)
        s.exclude(song: SongIdentity(artist: "Queen", title: "Bohemian Rhapsody"), from: a.id)
        let x = try XCTUnwrap(s.station(a.id)?.exclusions)
        XCTAssertTrue(x.excludes(SongIdentity(artist: "Coldplay", title: "Yellow")))
        XCTAssertTrue(x.excludes(SongIdentity(artist: "Queen", title: "Bohemian Rhapsody (Remastered 2011)")))
        XCTAssertFalse(x.excludes(SongIdentity(artist: "Queen", title: "Under Pressure")))
        XCTAssertTrue(s.station(b.id)?.exclusions.isEmpty == true, "another station is unaffected")
        s.exclude(artist: "coldplay", from: a.id)
        XCTAssertEqual(s.station(a.id)?.exclusions.artists.count, 1, "no duplicates")
        s.removeExclusion(artist: "Coldplay", from: a.id)
        s.removeExclusion(song: RadioSeed.key(for: SongIdentity(artist: "Queen", title: "Bohemian Rhapsody")), from: a.id)
        XCTAssertTrue(s.station(a.id)?.exclusions.isEmpty == true)
    }

    // MARK: Resume position

    func testResumePositionBelongsToTheSongItWasSavedFor() {
        let s = store()
        let a = s.station(seededBy: SongIdentity(artist: "A", title: "One"), videoID: "1", artworkURL: nil)
        s.recordPlayed(stationID: a.id, identity: SongIdentity(artist: "B", title: "Two"), videoID: "two", artworkURL: nil)
        s.recordPosition(stationID: a.id, videoID: "two", seconds: 90, duration: 240)
        XCTAssertEqual(s.station(a.id)?.resumeSeconds, 90)
        s.recordPosition(stationID: a.id, videoID: "not-the-current-song", seconds: 10, duration: 240)
        XCTAssertEqual(s.station(a.id)?.position?.videoID, "two", "a position for another song is ignored")
        // A resumed song keeps its second; the next song starts at zero.
        s.recordPlayed(stationID: a.id, identity: SongIdentity(artist: "B", title: "Two"), videoID: "two", artworkURL: nil)
        XCTAssertEqual(s.station(a.id)?.resumeSeconds, 90)
        s.recordPlayed(stationID: a.id, identity: SongIdentity(artist: "C", title: "Three"), videoID: "three", artworkURL: nil)
        XCTAssertNil(s.station(a.id)?.position)
        XCTAssertNil(s.station(a.id)?.resumeSeconds)
    }

    func testPositionsNotWorthResumingAreIgnored() {
        XCTAssertNil(RadioResumePosition(videoID: "v", seconds: 2, duration: 200).usableSeconds, "the first seconds start over")
        XCTAssertNil(RadioResumePosition(videoID: "v", seconds: 195, duration: 200).usableSeconds, "the last seconds start over")
        XCTAssertEqual(RadioResumePosition(videoID: "v", seconds: 100, duration: nil).usableSeconds, 100)
        XCTAssertNil(RadioResumePosition(videoID: "v", seconds: .nan, duration: 200).usableSeconds)
    }

    func testStartingOverForgetsThePosition() {
        let s = store()
        let a = s.station(seededBy: SongIdentity(artist: "A", title: "One"), videoID: "1", artworkURL: nil)
        s.recordPlayed(stationID: a.id, identity: a.seedIdentity, videoID: "1", artworkURL: nil)
        s.recordPosition(stationID: a.id, videoID: "1", seconds: 50, duration: 200)
        s.forgetPosition(for: a.id)
        XCTAssertNil(s.station(a.id)?.resumeSeconds)
    }

    // MARK: Requests

    func testOpeningTheSameStationTwiceIsTwoRequests() {
        let s = store()
        let id = UUID()
        s.requestOpen(id); let first = s.openRequest?.token
        s.requestOpen(id)
        XCTAssertNotEqual(first, s.openRequest?.token)
    }
}

/// A small animated GIF with `frames` solid-colour frames.
func makeGIF(frames: Int) -> Data {
    let data = NSMutableData()
    let colors: [UIColor] = [.red, .green, .blue, .yellow]
    guard let destination = CGImageDestinationCreateWithData(data, "com.compuserve.gif" as CFString, frames, nil) else { return Data() }
    CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
    for index in 0..<frames {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image { ctx in
            colors[index % colors.count].setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }
        CGImageDestinationAddImage(destination, image.cgImage!, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1]] as CFDictionary)
    }
    CGImageDestinationFinalize(destination)
    return data as Data
}
