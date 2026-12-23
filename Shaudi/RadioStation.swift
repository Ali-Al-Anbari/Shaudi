//
//  RadioStation.swift
//  Shaudi
//

import Combine
import Foundation
import UIKit

// Saved stations and the Radio defaults. Stored in their own file and defaults key, apart from the library,
// the listening history and every other recommendation setting, so nothing here can touch them.

nonisolated struct RadioPlayedSong: Codable, Equatable, Identifiable, Sendable {
    var artist: String
    var title: String
    var videoID: String
    var artworkURL: URL?
    var playedAt: Date

    var id: String { videoID }
    var identity: SongIdentity { SongIdentity(artist: artist, title: title) }
}

/// One song a station is built around. A station has one or more.
nonisolated struct RadioSeed: Codable, Equatable, Identifiable, Sendable {
    var artist: String
    var title: String
    var videoID: String
    var artworkURL: URL?
    var addedAt = Date()

    var identity: SongIdentity { SongIdentity(artist: artist, title: title) }
    /// The same song, whatever its remaster or video: what makes two seeds "the same".
    var key: String { SongNormalization.text(artist) + "\u{1F}" + GraphTitle.key(title) }
    var id: String { key }

    static func key(for identity: SongIdentity) -> String {
        SongNormalization.text(identity.artist) + "\u{1F}" + GraphTitle.key(identity.title)
    }

    var artworkRequest: ArtworkLookupRequest {
        ArtworkLookupRequest(artist: artist, title: title, videoID: videoID, fallbackThumbnailURL: artworkURL)
    }

    /// What the engine reads: the song as a learned, trusted identity.
    @MainActor var recommendationSeed: RecommendationSeed {
        RecommendationSeed(
            youtubeVideoID: videoID, canonicalIdentity: identity,
            youtubeTitle: title, youtubeChannel: artist, authoritativeSource: .learnedCache
        )
    }
}

/// Songs and artists a station never plays. Kept with the station: they never reach the listener's taste profile.
nonisolated struct RadioExclusions: Codable, Equatable, Sendable {
    struct Song: Codable, Equatable, Identifiable, Sendable {
        var artist: String
        var title: String
        var id: String { RadioSeed.key(for: SongIdentity(artist: artist, title: title)) }
        var identity: SongIdentity { SongIdentity(artist: artist, title: title) }
    }

    var songs: [Song] = []
    /// Display names; compared by lead artist, so "Artist feat. Guest" is "Artist".
    var artists: [String] = []

    var isEmpty: Bool { songs.isEmpty && artists.isEmpty }

    var artistKeys: Set<String> { Set(artists.map(RecommendationEngine.leadArtistKey)) }
    var songIdentities: Set<SongIdentity> { Set(songs.map(\.identity)) }

    func excludes(_ identity: SongIdentity) -> Bool {
        artistKeys.contains(RecommendationEngine.leadArtistKey(identity.artist))
            || songs.contains { $0.id == RadioSeed.key(for: identity) }
    }
}

/// Where a station stopped, so Resume continues the same song at the same second.
nonisolated struct RadioResumePosition: Codable, Equatable, Sendable {
    var videoID: String
    var seconds: TimeInterval
    var duration: TimeInterval?
    var savedAt = Date()

    /// Not worth resuming at the very start or in the last seconds of a song.
    var usableSeconds: TimeInterval? {
        guard seconds.isFinite, seconds > 3 else { return nil }
        if let duration, duration > 0, seconds > duration - 8 { return nil }
        return seconds
    }
}

nonisolated struct RadioStation: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    /// At least one. The first is the station's anchor.
    var seeds: [RadioSeed]
    /// nil: the station is called after its song.
    var name: String?
    var isPinned = false
    var pinnedAt: Date?
    /// Artwork the listener chose, kept by the shared artwork storage. nil: generated from the seeds.
    var artworkID: UUID?
    var createdAt = Date()
    var lastPlayedAt: Date?
    var playCount = 0
    /// nil: the station follows the Radio defaults.
    var override: RadioTuning?
    /// Newest first.
    var recent: [RadioPlayedSong] = []
    var exclusions = RadioExclusions()
    var position: RadioResumePosition?

    static let recentLimit = 40
    static let maximumSeeds = 12

    init(seeds: [RadioSeed], name: String? = nil) {
        self.seeds = seeds
        self.name = name
    }

    init(seedArtist: String, seedTitle: String, seedVideoID: String, artworkURL: URL?) {
        self.init(seeds: [RadioSeed(artist: seedArtist, title: seedTitle, videoID: seedVideoID, artworkURL: artworkURL)])
    }

    // The anchor song, under the names every earlier version of Radio used.
    var primary: RadioSeed { seeds[0] }
    var seedArtist: String { primary.artist }
    var seedTitle: String { primary.title }
    var seedVideoID: String { primary.videoID }
    var artworkURL: URL? { primary.artworkURL }
    var seedIdentity: SongIdentity { primary.identity }

    var displayName: String {
        if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
        return seeds.count > 1 ? "\(seedTitle) & \(seeds.count - 1) more" : seedTitle
    }

    var hasCustomName: Bool { !(name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }

    /// Where Resume begins: the last song heard, or the seed for a station not yet played.
    var resumePoint: RadioPlayedSong? { recent.first }

    /// Seconds into the last song that Resume continues from, if that is the song the position belongs to.
    var resumeSeconds: TimeInterval? {
        guard let point = resumePoint, let position, position.videoID == point.videoID else { return nil }
        return position.usableSeconds
    }

    /// The same song is the same station.
    func isSeededBy(_ identity: SongIdentity) -> Bool {
        seeds.count == 1 && primary.key == RadioSeed.key(for: identity)
    }

    func hasSeed(_ identity: SongIdentity) -> Bool {
        seeds.contains { $0.key == RadioSeed.key(for: identity) }
    }

    // MARK: Codable (stations saved before seeds, names and pins existed still load)

    private enum CodingKeys: String, CodingKey {
        case id, seeds, seedArtist, seedTitle, seedVideoID, artworkURL, name, isPinned, pinnedAt, artworkID
        case createdAt, lastPlayedAt, playCount, override, recent, exclusions, position
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        if let stored = try c.decodeIfPresent([RadioSeed].self, forKey: .seeds), !stored.isEmpty {
            seeds = stored
        } else {
            let artist = try c.decode(String.self, forKey: .seedArtist)
            let title = try c.decode(String.self, forKey: .seedTitle)
            let videoID = try c.decode(String.self, forKey: .seedVideoID)
            seeds = [RadioSeed(artist: artist, title: title, videoID: videoID,
                               artworkURL: try c.decodeIfPresent(URL.self, forKey: .artworkURL), addedAt: createdAt)]
        }
        name = try c.decodeIfPresent(String.self, forKey: .name)
        isPinned = try c.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        pinnedAt = try c.decodeIfPresent(Date.self, forKey: .pinnedAt)
        artworkID = try c.decodeIfPresent(UUID.self, forKey: .artworkID)
        lastPlayedAt = try c.decodeIfPresent(Date.self, forKey: .lastPlayedAt)
        playCount = try c.decodeIfPresent(Int.self, forKey: .playCount) ?? 0
        override = try c.decodeIfPresent(RadioTuning.self, forKey: .override)
        recent = try c.decodeIfPresent([RadioPlayedSong].self, forKey: .recent) ?? []
        exclusions = try c.decodeIfPresent(RadioExclusions.self, forKey: .exclusions) ?? RadioExclusions()
        position = try c.decodeIfPresent(RadioResumePosition.self, forKey: .position)
    }

    /// Also writes the first-version keys, so a file saved by this version still opens in an older build.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(seeds, forKey: .seeds)
        try c.encode(seedArtist, forKey: .seedArtist)
        try c.encode(seedTitle, forKey: .seedTitle)
        try c.encode(seedVideoID, forKey: .seedVideoID)
        try c.encodeIfPresent(artworkURL, forKey: .artworkURL)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encode(isPinned, forKey: .isPinned)
        try c.encodeIfPresent(pinnedAt, forKey: .pinnedAt)
        try c.encodeIfPresent(artworkID, forKey: .artworkID)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encodeIfPresent(lastPlayedAt, forKey: .lastPlayedAt)
        try c.encode(playCount, forKey: .playCount)
        try c.encodeIfPresent(override, forKey: .override)
        try c.encode(recent, forKey: .recent)
        try c.encode(exclusions, forKey: .exclusions)
        try c.encodeIfPresent(position, forKey: .position)
    }
}

/// Reads what it can: one station that no longer decodes costs that station, not the whole file.
private struct LossyStation: Decodable {
    let station: RadioStation?
    init(from decoder: Decoder) throws { station = try? RadioStation(from: decoder) }
}

@MainActor
final class RadioStationStore: ObservableObject {
    static let shared = RadioStationStore()
    static let defaultsKey = "shaudi.radio.defaults"
    /// 1: the original file (no version key). 2: seeds, names, pins, artwork, exclusions, resume position.
    static let schemaVersion = 2

    private struct Snapshot: Codable {
        var version: Int?
        var stations: [RadioStation] = []

        init(stations: [RadioStation]) { version = RadioStationStore.schemaVersion; self.stations = stations }

        private enum CodingKeys: String, CodingKey { case version, stations }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = try c.decodeIfPresent(Int.self, forKey: .version)
            stations = try c.decode([LossyStation].self, forKey: .stations).compactMap(\.station)
        }
    }

    @Published private(set) var stations: [RadioStation] = []
    @Published private(set) var defaults: RadioTuning
    /// A short confirmation for the app to show ("Added to …"); cleared by whoever shows it.
    @Published var notice: String?
    /// Ask the Radio tab to open this station. The token makes a repeated request for the same station count.
    @Published private(set) var openRequest: (id: UUID, token: Int)?

    /// Told whenever the tuning a station plays with may have changed, so a playing station can follow.
    var tuningDidChange: ((UUID, RadioTuning) -> Void)?
    /// Told when a station's seeds or exclusions change, so a playing station can follow without restarting.
    var contentDidChange: ((UUID) -> Void)?

    private let fileURL: URL?
    private let userDefaults: UserDefaults
    /// Keeps Resume's second up to date for as long as the app runs; set by `connect(to:)`.
    var positionTracker: RadioPositionTracker?

    init(fileURL: URL? = RadioStationStore.defaultFileURL, userDefaults: UserDefaults = .standard) {
        self.fileURL = fileURL
        self.userDefaults = userDefaults
        defaults = userDefaults.data(forKey: Self.defaultsKey)
            .flatMap { try? JSONDecoder().decode(RadioTuning.self, from: $0) }?.clamped ?? .standard
        guard let fileURL, let data = try? Data(contentsOf: fileURL), !data.isEmpty else { return }
        guard let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) else {
            // Unreadable: keep the file exactly as it is, so a later save cannot be the end of it.
            Self.keepCopy(of: fileURL, as: "stations.unreadable.json")
            return
        }
        // Saved by an older version: keep that file once, before this version writes over it.
        if (snapshot.version ?? 1) < Self.schemaVersion { Self.keepCopy(of: fileURL, as: "stations.v\(snapshot.version ?? 1).backup.json") }
        stations = snapshot.stations.map { station in
            var copy = station
            copy.override = station.override?.clamped
            return copy
        }
    }

    private static func keepCopy(of file: URL, as name: String) {
        let copy = file.deletingLastPathComponent().appendingPathComponent(name)
        guard !FileManager.default.fileExists(atPath: copy.path) else { return }
        try? FileManager.default.copyItem(at: file, to: copy)
    }

    nonisolated static var defaultFileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Shaudi/Radio/stations.json")
    }

    // MARK: Reading

    func station(_ id: UUID) -> RadioStation? { stations.first { $0.id == id } }

    func tuning(for station: RadioStation) -> RadioTuning { station.override ?? defaults }

    /// Pinned stations first, then most recently played; stations never played follow by creation date.
    var sorted: [RadioStation] {
        func when(_ station: RadioStation) -> Date { station.lastPlayedAt ?? station.createdAt }
        return stations.sorted { first, second in
            if first.isPinned != second.isPinned { return first.isPinned }
            return when(first) > when(second)
        }
    }

    // MARK: Stations

    /// Creates the station for a song, or returns the one that already exists for it.
    @discardableResult
    func station(seededBy identity: SongIdentity, videoID: String, artworkURL: URL?) -> RadioStation {
        if let existing = stations.first(where: { $0.isSeededBy(identity) }) { return existing }
        let station = RadioStation(seedArtist: identity.artist, seedTitle: identity.title, seedVideoID: videoID, artworkURL: artworkURL)
        stations.append(station)
        save()
        return station
    }

    /// A station built on several songs (up to the limit). The same songs make the same station.
    @discardableResult
    func station(seededBy seeds: [RadioSeed], name: String? = nil) -> RadioStation? {
        var unique: [RadioSeed] = []
        for seed in seeds where !unique.contains(where: { $0.key == seed.key }) { unique.append(seed) }
        unique = Array(unique.prefix(RadioStation.maximumSeeds))
        guard !unique.isEmpty else { return nil }
        if let existing = stations.first(where: { Set($0.seeds.map(\.key)) == Set(unique.map(\.key)) }) { return existing }
        let station = RadioStation(seeds: unique, name: name)
        stations.append(station)
        save()
        return station
    }

    func delete(_ id: UUID) {
        if let artworkID = station(id)?.artworkID { ArtworkStorage.deletePlaylistImage(for: artworkID) }
        stations.removeAll { $0.id == id }
        save()
    }

    @discardableResult
    func duplicate(_ id: UUID) -> RadioStation? {
        guard let original = station(id) else { return nil }
        var copy = RadioStation(seeds: original.seeds, name: "\(original.displayName) Copy")
        copy.override = original.override
        copy.exclusions = original.exclusions
        if let artworkID = original.artworkID, let newID = Self.copyArtwork(artworkID) { copy.artworkID = newID }
        stations.append(copy)
        save()
        return copy
    }

    private static func copyArtwork(_ artworkID: UUID) -> UUID? {
        let newID = UUID()
        do {
            if let gif = ArtworkStorage.playlistGIFData(for: artworkID) {
                try ArtworkStorage.savePlaylistGIF(gif, crop: ArtworkStorage.playlistCrop(for: artworkID) ?? .default, for: newID)
            } else if let image = ArtworkStorage.playlistImage(for: artworkID) {
                try ArtworkStorage.savePlaylistImage(image, for: newID)
            } else { return nil }
            return newID
        } catch { return nil }
    }

    func rename(_ id: UUID, to name: String?) {
        update(id) { $0.name = name?.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60).description.nilIfEmpty }
    }

    func setPinned(_ pinned: Bool, for id: UUID) {
        update(id) { $0.isPinned = pinned; $0.pinnedAt = pinned ? Date() : nil }
    }

    /// Uses artwork the listener chose, saved by the shared artwork storage under `artworkID`.
    func setArtwork(_ artworkID: UUID, for id: UUID) {
        guard let previous = station(id)?.artworkID, previous != artworkID else { return update(id) { $0.artworkID = artworkID } }
        update(id) { $0.artworkID = artworkID }
        ArtworkStorage.deletePlaylistImage(for: previous)
    }

    /// Goes back to the artwork generated from the station's songs.
    func restoreAutomaticArtwork(for id: UUID) {
        guard let artworkID = station(id)?.artworkID else { return }
        update(id) { $0.artworkID = nil }
        ArtworkStorage.deletePlaylistImage(for: artworkID)
    }

    func recordPlayed(stationID: UUID, identity: SongIdentity, videoID: String, artworkURL: URL?, at date: Date = Date()) {
        guard let index = stations.firstIndex(where: { $0.id == stationID }) else { return }
        var station = stations[index]
        station.recent.removeAll { $0.videoID == videoID }
        station.recent.insert(RadioPlayedSong(artist: identity.artist, title: identity.title, videoID: videoID, artworkURL: artworkURL, playedAt: date), at: 0)
        if station.recent.count > RadioStation.recentLimit { station.recent.removeLast(station.recent.count - RadioStation.recentLimit) }
        station.lastPlayedAt = date
        if videoID == station.seedVideoID || station.recent.count == 1 { station.playCount += 1 }
        // A resumed song keeps the second it was resumed at; any other song starts from its beginning.
        if station.position?.videoID != videoID { station.position = nil }
        stations[index] = station
        save()
    }

    /// Where the station's current song is now. Cheap to call often; written to disk soon after the last change.
    func recordPosition(
        stationID: UUID,
        videoID: String,
        seconds: TimeInterval,
        duration: TimeInterval?,
        persist: Bool = true
    ) {
        guard seconds.isFinite, seconds >= 0, let index = stations.firstIndex(where: { $0.id == stationID }) else { return }
        guard stations[index].resumePoint?.videoID == videoID else { return }
        stations[index].position = RadioResumePosition(videoID: videoID, seconds: seconds, duration: duration)
        isDirty = true
        if persist { save() }
    }

    func forgetPosition(for id: UUID) { update(id) { $0.position = nil } }

    // MARK: Seeds

    /// Adds a song to a station for good. False when the station is full or already has it.
    @discardableResult
    func addSeed(_ seed: RadioSeed, to id: UUID) -> Bool {
        guard let station = station(id), station.seeds.count < RadioStation.maximumSeeds, !station.hasSeed(seed.identity) else { return false }
        update(id) { $0.seeds.append(seed) }
        contentDidChange?(id)
        return true
    }

    /// A station always keeps at least one song.
    @discardableResult
    func removeSeed(key: String, from id: UUID) -> Bool {
        guard let station = station(id), station.seeds.count > 1, station.seeds.contains(where: { $0.key == key }) else { return false }
        update(id) { $0.seeds.removeAll { $0.key == key } }
        contentDidChange?(id)
        return true
    }

    @discardableResult
    func replaceSeed(key: String, with seed: RadioSeed, in id: UUID) -> Bool {
        guard let station = station(id), let index = station.seeds.firstIndex(where: { $0.key == key }) else { return false }
        if seed.key != key, station.hasSeed(seed.identity) { return false }
        update(id) { $0.seeds[index] = seed }
        contentDidChange?(id)
        return true
    }

    // MARK: Exclusions (this station only; the listener's taste is never touched)

    func exclude(song identity: SongIdentity, from id: UUID) {
        guard station(id)?.exclusions.excludes(identity) == false else { return }
        update(id) { $0.exclusions.songs.append(.init(artist: identity.artist, title: identity.title)) }
        contentDidChange?(id)
    }

    func exclude(artist: String, from id: UUID) {
        let key = RecommendationEngine.leadArtistKey(artist)
        guard !key.isEmpty, station(id)?.exclusions.artistKeys.contains(key) == false else { return }
        update(id) { $0.exclusions.artists.append(RecommendationEngine.leadArtist(artist)) }
        contentDidChange?(id)
    }

    func removeExclusion(song key: String, from id: UUID) {
        update(id) { $0.exclusions.songs.removeAll { $0.id == key } }
        contentDidChange?(id)
    }

    func removeExclusion(artist: String, from id: UUID) {
        let key = RecommendationEngine.leadArtistKey(artist)
        update(id) { $0.exclusions.artists.removeAll { RecommendationEngine.leadArtistKey($0) == key } }
        contentDidChange?(id)
    }

    // MARK: App-level requests

    private var openToken = 0
    func requestOpen(_ id: UUID) { openToken += 1; openRequest = (id, openToken) }

    /// The station the app asked the Radio tab to open, once: whichever of "Radio appeared" or "the request
    /// arrived" happens second picks it up.
    func consumeOpenRequest() -> UUID? {
        defer { openRequest = nil }
        return openRequest.flatMap { station($0.id) != nil ? $0.id : nil }
    }

    private func update(_ id: UUID, _ change: (inout RadioStation) -> Void) {
        guard let index = stations.firstIndex(where: { $0.id == id }) else { return }
        change(&stations[index])
        save()
    }

    // MARK: Settings

    /// Sets this station's own settings; they stop following the defaults until reset.
    func setOverride(_ tuning: RadioTuning?, for id: UUID) {
        guard let index = stations.firstIndex(where: { $0.id == id }) else { return }
        stations[index].override = tuning?.clamped
        save()
        tuningDidChange?(id, tuning?.clamped ?? defaults)
    }

    func setDefaults(_ tuning: RadioTuning) {
        let clamped = tuning.clamped
        guard clamped != defaults else { return }
        defaults = clamped
        if let data = try? JSONEncoder().encode(clamped) { userDefaults.set(data, forKey: Self.defaultsKey) }
        for station in stations where station.override == nil { tuningDidChange?(station.id, clamped) }
    }

    /// Makes a station's own settings the defaults for every station that does not override them.
    func promoteToDefaults(_ id: UUID) {
        guard let station = station(id) else { return }
        setDefaults(tuning(for: station))
        setOverride(nil, for: id)
    }

    // MARK: Persistence

    private var saveTask: Task<Void, Never>?
    private var isDirty = false

    /// Writes soon after the last change, so dragging a slider is one write, not hundreds.
    private func save() {
        isDirty = true
        guard fileURL != nil else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    func flushIfDirty() {
        guard isDirty else { return }
        flush()
    }

    func flush() {
        saveTask?.cancel()
        saveTask = nil
        guard let fileURL else { isDirty = false; return }
        do {
            let data = try JSONEncoder().encode(Snapshot(stations: stations))
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            isDirty = false
        } catch {
            notice = "Couldn’t save your stations. Free up some space and try again."
        }
    }

    /// Replaces all saved stations and global Radio tuning defaults (used by backup restore).
    func replaceAll(stations incoming: [RadioStation], defaults incomingDefaults: RadioTuning) {
        stations = incoming.map { station in
            var copy = station
            copy.override = station.override?.clamped
            return copy
        }
        defaults = incomingDefaults.clamped
        if let data = try? JSONEncoder().encode(defaults) {
            userDefaults.set(data, forKey: Self.defaultsKey)
        }
        flush()
    }

    /// Merges backup stations by UUID without overwriting existing local stations; optionally updates defaults.
    @discardableResult
    func mergeFromBackup(stations incoming: [RadioStation], defaults incomingDefaults: RadioTuning?) -> Int {
        let existingIDs = Set(stations.map(\.id))
        var added = 0
        for station in incoming where !existingIDs.contains(station.id) {
            var copy = station
            copy.override = station.override?.clamped
            stations.append(copy)
            added += 1
        }
        if let incomingDefaults, userDefaults.data(forKey: Self.defaultsKey) == nil {
            defaults = incomingDefaults.clamped
            if let data = try? JSONEncoder().encode(defaults) {
                userDefaults.set(data, forKey: Self.defaultsKey)
            }
        }
        if added > 0 {
            flush()
        }
        return added
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: - Songs and where a station is

/// A song as Radio needs to know it: who it is, which video plays it and what it looks like.
struct RadioSongRef: Equatable {
    var identity: SongIdentity
    var videoID: String
    var artworkURL: URL?

    init(identity: SongIdentity, videoID: String, artworkURL: URL?) {
        self.identity = identity
        self.videoID = videoID
        self.artworkURL = artworkURL
    }

    /// Nil when the song has no usable artist and title (Radio cannot find neighbours for it).
    init?(seed: RecommendationSeed, artworkURL: URL?) {
        guard !seed.cleanedArtist.isEmpty, !seed.cleanedTitle.isEmpty else { return nil }
        self.init(identity: seed.songIdentity, videoID: seed.youtubeVideoID, artworkURL: artworkURL)
    }

    init?(track: Track) {
        self.init(seed: RecommendationSeed(persistedTrack: track), artworkURL: track.thumbnailURL)
    }

    var radioSeed: RadioSeed {
        RadioSeed(artist: identity.artist, title: identity.title, videoID: videoID, artworkURL: artworkURL)
    }
}

/// Notes the playing station's second periodically while a Radio station is actively playing,
/// and flushes immediately when playback pauses or the app leaves the foreground.
/// When idle, paused, or playing non-Radio audio, no timer runs at all.
@MainActor
final class RadioPositionTracker {
    static let captureInterval: TimeInterval = 15
    private static let ticksPerFlush = 4 // persist periodic checkpoints every 60s; pause/background flush immediately

    private var timer: Timer?
    private var ticksSinceFlush = 0
    private var cancellables = Set<AnyCancellable>()

    var isTimerActiveForTesting: Bool { timer != nil }

    init(store: RadioStationStore, playback: PlaybackManager) {
        func capture(persist: Bool) {
            guard let now = playback.radioPositionSnapshot else { return }
            store.recordPosition(
                stationID: now.stationID,
                videoID: now.videoID,
                seconds: now.seconds,
                duration: now.duration,
                persist: persist
            )
        }

        func updateTimer() {
            let shouldRun = playback.activeRadioStationID != nil && playback.state == .playing
            if shouldRun, timer == nil {
                ticksSinceFlush = 0
                timer = Timer.scheduledTimer(withTimeInterval: Self.captureInterval, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.ticksSinceFlush += 1
                        let shouldPersist = self.ticksSinceFlush >= Self.ticksPerFlush
                        if shouldPersist { self.ticksSinceFlush = 0 }
                        capture(persist: shouldPersist)
                    }
                }
                timer?.tolerance = 2.0
            } else if !shouldRun, let active = timer {
                active.invalidate()
                timer = nil
                ticksSinceFlush = 0
            }
        }

        playback.$state.removeDuplicates().sink { _ in
            capture(persist: true)
            store.flushIfDirty()
            updateTimer()
        }.store(in: &cancellables)
        playback.$activeRadioStationID.removeDuplicates().sink { _ in
            updateTimer()
        }.store(in: &cancellables)
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
            NotificationCenter.default.publisher(for: name).sink { _ in
                capture(persist: true)
                store.flushIfDirty()
            }.store(in: &cancellables)
        }
        updateTimer()
    }

    deinit { timer?.invalidate() }
}
