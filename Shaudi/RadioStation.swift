//
//  RadioStation.swift
//  Shaudi
//

import Combine
import Foundation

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

nonisolated struct RadioStation: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var seedArtist: String
    var seedTitle: String
    var seedVideoID: String
    var artworkURL: URL?
    var createdAt = Date()
    var lastPlayedAt: Date?
    var playCount = 0
    /// nil: the station follows the Radio defaults.
    var override: RadioTuning?
    /// Newest first.
    var recent: [RadioPlayedSong] = []

    static let recentLimit = 40

    var seedIdentity: SongIdentity { SongIdentity(artist: seedArtist, title: seedTitle) }

    /// Where Resume begins: the last song heard, or the seed for a station not yet played.
    var resumePoint: RadioPlayedSong? { recent.first }

    /// The same song is the same station.
    func isSeededBy(_ identity: SongIdentity) -> Bool {
        SongNormalization.text(seedArtist) == SongNormalization.text(identity.artist)
            && GraphTitle.key(seedTitle) == GraphTitle.key(identity.title)
    }
}

@MainActor
final class RadioStationStore: ObservableObject {
    static let shared = RadioStationStore()
    static let defaultsKey = "shaudi.radio.defaults"

    private struct Snapshot: Codable {
        var stations: [RadioStation] = []
    }

    @Published private(set) var stations: [RadioStation] = []
    @Published private(set) var defaults: RadioTuning

    /// Told whenever the tuning a station plays with may have changed, so a playing station can follow.
    var tuningDidChange: ((UUID, RadioTuning) -> Void)?

    private let fileURL: URL?
    private let userDefaults: UserDefaults

    init(fileURL: URL? = RadioStationStore.defaultFileURL, userDefaults: UserDefaults = .standard) {
        self.fileURL = fileURL
        self.userDefaults = userDefaults
        defaults = userDefaults.data(forKey: Self.defaultsKey)
            .flatMap { try? JSONDecoder().decode(RadioTuning.self, from: $0) }?.clamped ?? .standard
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) {
            stations = snapshot.stations.map { station in
                var copy = station
                copy.override = station.override?.clamped
                return copy
            }
        }
    }

    nonisolated static var defaultFileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Shaudi/Radio/stations.json")
    }

    // MARK: Reading

    func station(_ id: UUID) -> RadioStation? { stations.first { $0.id == id } }

    func tuning(for station: RadioStation) -> RadioTuning { station.override ?? defaults }

    /// Most recently played first; stations never played follow by creation date.
    var sorted: [RadioStation] {
        stations.sorted { first, second in
            let lhs: Date = first.lastPlayedAt ?? first.createdAt
            let rhs: Date = second.lastPlayedAt ?? second.createdAt
            return lhs > rhs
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

    func delete(_ id: UUID) {
        stations.removeAll { $0.id == id }
        save()
    }

    func recordPlayed(stationID: UUID, identity: SongIdentity, videoID: String, artworkURL: URL?, at date: Date = Date()) {
        guard let index = stations.firstIndex(where: { $0.id == stationID }) else { return }
        var station = stations[index]
        station.recent.removeAll { $0.videoID == videoID }
        station.recent.insert(RadioPlayedSong(artist: identity.artist, title: identity.title, videoID: videoID, artworkURL: artworkURL, playedAt: date), at: 0)
        if station.recent.count > RadioStation.recentLimit { station.recent.removeLast(station.recent.count - RadioStation.recentLimit) }
        station.lastPlayedAt = date
        if videoID == station.seedVideoID || station.recent.count == 1 { station.playCount += 1 }
        stations[index] = station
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

    /// Writes soon after the last change, so dragging a slider is one write, not hundreds.
    private func save() {
        guard fileURL != nil else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    func flush() {
        saveTask?.cancel()
        guard let fileURL, let data = try? JSONEncoder().encode(Snapshot(stations: stations)) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
