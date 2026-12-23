//
//  Models.swift
//  Shaudi
//

import Foundation
import SwiftData

@Model
final class Track {
    var title: String
    var youtubeURL: URL
    var youtubeVideoID: String
    var dateAdded: Date
    var channelTitle: String?
    var userArtistOverride: String? = nil
    var thumbnailURL: URL?
    var duration: TimeInterval?
    var metadataLastRefreshed: Date?
    var playCount: Int = 0
    var totalListenedDuration: TimeInterval = 0
    var lastPlayedAt: Date? = nil
    var genreTagsStorage: String = ""
    var genreTagsFetchedAt: Date? = nil
    var genreTagsLastAttemptAt: Date? = nil
    var playbackStartTime: Double? = nil
    var playbackEndTime: Double? = nil
    var customCoverID: UUID? = nil
    var officialArtworkURL: URL? = nil
    var officialArtworkSource: String? = nil
    var officialArtworkISRC: String? = nil
    var officialArtworkResolvedAt: Date? = nil
    var playlists: [Playlist]
    var authoritativeRecommendationTitle: String? = nil
    var authoritativeRecommendationArtist: String? = nil
    /// Cleaned presentation of `title` / `channelTitle` (see MusicMetadataNormalizer). The originals above are never
    /// rewritten: identification, artwork and recommendations keep reading them. Each cleaned value remembers the
    /// original it came from, so an edit made afterwards (or a changed channel) is never overwritten or shown stale.
    var normalizedTitle: String? = nil
    var normalizedArtist: String? = nil
    var normalizedSourceTitle: String? = nil
    var normalizedSourceChannel: String? = nil
    var metadataNormalizationVersion: Int = 0
    /// Set while the app runs, for a song that was started from an artist's page: which recording it is.
    @Transient var catalogSong: CatalogSong? = nil

    init(
        title: String,
        youtubeURL: URL,
        youtubeVideoID: String,
        dateAdded: Date = .now,
        channelTitle: String? = nil,
        userArtistOverride: String? = nil,
        thumbnailURL: URL? = nil,
        duration: TimeInterval? = nil,
        metadataLastRefreshed: Date? = nil,
        playCount: Int = 0,
        totalListenedDuration: TimeInterval = 0,
        lastPlayedAt: Date? = nil,
        playbackStartTime: Double? = nil,
        playbackEndTime: Double? = nil,
        customCoverID: UUID? = nil,
        playlists: [Playlist] = [],
        authoritativeRecommendationTitle: String? = nil,
        authoritativeRecommendationArtist: String? = nil
    ) {
        self.title = title
        self.youtubeURL = youtubeURL
        self.youtubeVideoID = youtubeVideoID
        self.dateAdded = dateAdded
        self.channelTitle = channelTitle
        self.userArtistOverride = userArtistOverride
        self.thumbnailURL = thumbnailURL
        self.duration = duration
        self.metadataLastRefreshed = metadataLastRefreshed
        self.playCount = playCount
        self.totalListenedDuration = totalListenedDuration
        self.lastPlayedAt = lastPlayedAt
        self.playbackStartTime = playbackStartTime
        self.playbackEndTime = playbackEndTime
        self.customCoverID = customCoverID
        self.playlists = playlists
        self.authoritativeRecommendationTitle = authoritativeRecommendationTitle
        self.authoritativeRecommendationArtist = authoritativeRecommendationArtist
        refreshNormalizedMetadata()
    }
}

extension Track {
    /// The cleaned title, unless the title was edited (or replaced) after it was cleaned.
    var displayTitle: String {
        if metadataNormalizationVersion > 0, normalizedSourceTitle == title, let normalizedTitle, !normalizedTitle.isEmpty {
            return normalizedTitle
        }
        return MusicMetadataText.decoded(title)
    }

    /// The user's own artist first, then the cleaned artist, then the channel as YouTube names it.
    var displayArtist: String? {
        let override = userArtistOverride?.trimmingCharacters(in: .whitespacesAndNewlines)
        if override?.isEmpty == false { return override.map(MusicMetadataText.decoded) }
        if metadataNormalizationVersion > 0, normalizedSourceChannel == channelTitle, let normalizedArtist, !normalizedArtist.isEmpty {
            return normalizedArtist
        }
        return channelTitle.map(MusicMetadataText.decoded)
    }

    /// True when the stored cleaning is current for the title and channel the track has now.
    var hasCurrentNormalizedMetadata: Bool {
        metadataNormalizationVersion == MusicMetadataNormalizer.version
            && normalizedSourceTitle == title && normalizedSourceChannel == channelTitle
    }

    /// Cleans from the original title and channel. Local, deterministic, no network. Returns whether anything changed.
    @discardableResult
    func refreshNormalizedMetadata() -> Bool {
        let result = MusicMetadataNormalizer.normalize(title: title, channel: channelTitle)
        let changed = normalizedTitle != result.title || normalizedArtist != result.artist
            || normalizedSourceTitle != title || normalizedSourceChannel != channelTitle
            || metadataNormalizationVersion != MusicMetadataNormalizer.version
        guard changed else { return false }
        normalizedTitle = result.title
        normalizedArtist = result.artist
        normalizedSourceTitle = title
        normalizedSourceChannel = channelTitle
        metadataNormalizationVersion = MusicMetadataNormalizer.version
        return true
    }

    var cachedGenreTags: [String] {
        genreTagsStorage
            .split(separator: "|")
            .map(String.init)
    }

    var genreTagCacheState: GenreTagCacheState {
        GenreTagCacheState(
            genres: cachedGenreTags,
            fetchedAt: genreTagsFetchedAt,
            lastAttemptAt: genreTagsLastAttemptAt
        )
    }

    func storeGenreTags(_ genres: [String], fetchedAt: Date = .now) {
        genreTagsStorage = genres.joined(separator: "|")
        genreTagsFetchedAt = fetchedAt
        genreTagsLastAttemptAt = fetchedAt
    }

    func clearResolvedOfficialArtwork() {
        officialArtworkURL = nil
        officialArtworkSource = nil
        officialArtworkISRC = nil
        officialArtworkResolvedAt = nil
    }
}

@Model
final class Playlist {
    var name: String
    var dateCreated: Date
    var lastPlayedAt: Date? = nil
    var artworkID: UUID? = nil
    var recommendationPoolData: Data? = nil
    /// Stable identifier used for portable backup/restore matching (lightweight migration default nil).
    var backupID: UUID? = nil
    /// The video IDs of a saved album in the album's order, divided by "|". Empty for every other playlist, whose newest
    /// songs come first.
    var songOrder: String = ""
    /// The album it was saved from, by its catalog ID.
    var catalogAlbumID: String? = nil

    @Relationship(inverse: \Track.playlists)
    var tracks: [Track]

    init(
        name: String,
        dateCreated: Date = .now,
        lastPlayedAt: Date? = nil,
        artworkID: UUID? = nil,
        backupID: UUID? = UUID(),
        tracks: [Track] = []
    ) {
        self.name = name
        self.dateCreated = dateCreated
        self.lastPlayedAt = lastPlayedAt
        self.artworkID = artworkID
        self.backupID = backupID
        self.tracks = tracks
    }

    func ensureBackupID() -> UUID {
        if let backupID { return backupID }
        let created = UUID()
        backupID = created
        return created
    }
}

extension Playlist {
    private static func isOrderedBefore(_ first: Track, _ second: Track) -> Bool {
        if first.dateAdded != second.dateAdded {
            return first.dateAdded > second.dateAdded
        }

        if first.youtubeVideoID != second.youtubeVideoID {
            return first.youtubeVideoID < second.youtubeVideoID
        }

        return first.title.localizedStandardCompare(second.title) == .orderedAscending
    }

    /// An album keeps its order; songs added to it later follow at the end.
    private var albumPlaces: [String: Int]? {
        songOrder.isEmpty ? nil : Dictionary(songOrder.split(separator: "|").enumerated().map { (String($1), $0) }, uniquingKeysWith: { first, _ in first })
    }

    private static func isOrderedBefore(_ first: Track, _ second: Track, in places: [String: Int]) -> Bool {
        switch (places[first.youtubeVideoID], places[second.youtubeVideoID]) {
        case let (a?, b?): a < b
        case (_?, nil): true
        case (nil, _?): false
        case (nil, nil): isOrderedBefore(second, first)
        }
    }

    var tracksInPlaybackOrder: [Track] {
        guard let places = albumPlaces else { return tracks.sorted(by: Self.isOrderedBefore) }
        return tracks.sorted { Self.isOrderedBefore($0, $1, in: places) }
    }

    /// O(N) lead track without copying or sorting the playlist.
    var leadTrackInPlaybackOrder: Track? {
        guard let places = albumPlaces else { return tracks.min(by: Self.isOrderedBefore) }
        return tracks.min { Self.isOrderedBefore($0, $1, in: places) }
    }
}
