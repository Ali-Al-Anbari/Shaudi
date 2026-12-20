//
//  OpenGenreTagService.swift
//  Shaudi
//

import Foundation
import SwiftData

/// Genre tags for Listening Stats and Wrapped from ListenBrainz and MusicBrainz, replacing Last.fm.
/// ListenBrainz places the song and returns its artist's tags, marking the curated genres. When it
/// cannot place the song, MusicBrainz is asked for the artist's curated genres instead.
nonisolated struct OpenGenreTagService: GenreTagFetching {
    struct Services: Sendable {
        var searchRecordings: @Sendable (String) async throws -> [ListenBrainzSimilarRecording]
        var recordingMetadata: @Sendable ([UUID]) async throws -> [UUID: ListenBrainzRecordingMetadata]
        var artistProfile: @Sendable (String) async throws -> MusicBrainzArtistProfile?
        var artistGenres: @Sendable (UUID) async throws -> [GenreTag]

        static func live() -> Services {
            let listenBrainz = ListenBrainzRecommendationService(session: RecommendationNetwork.speculativeSession)
            let musicBrainz = MusicBrainzRecommendationService(session: RecommendationNetwork.speculativeSession)
            return Services(
                searchRecordings: { try await listenBrainz.searchRecordings($0) },
                recordingMetadata: { try await listenBrainz.recordingMetadata($0) },
                artistProfile: { try await musicBrainz.artistProfile(named: $0) },
                artistGenres: { try await musicBrainz.artistGenres(mbid: $0) }
            )
        }
    }

    let services: Services

    init(services: Services = .live()) {
        self.services = services
    }

    func topTags(artist: String, title: String) async throws -> [GenreTag] {
        if let genres = try await listenBrainzGenres(artist: artist, title: title), !genres.isEmpty {
            return genres
        }
        // A thrown error is retried tomorrow; a genuinely untagged artist is cached as empty.
        guard let profile = try await services.artistProfile(artist) else { return [] }
        let curated = try await services.artistGenres(profile.mbid)
        return curated.isEmpty ? profile.tags.map { GenreTag(name: $0, weight: 1) } : curated
    }

    private func listenBrainzGenres(artist: String, title: String) async throws -> [GenreTag]? {
        let rows = try await services.searchRecordings("\(artist) \(title)")
        let matches = RecommendationEngine.matching(rows, artists: [artist], title: title)
        let mbids = matches.compactMap(\.recordingMBID)
        guard !mbids.isEmpty else { return nil }
        let metadata = try await services.recordingMetadata(mbids)
        return mbids.lazy.compactMap { metadata[$0]?.genres }.first { !$0.isEmpty }
            ?? mbids.lazy.compactMap { metadata[$0]?.tags }.first { !$0.isEmpty }?.map { GenreTag(name: $0, weight: 1) }
    }
}

/// Fills in genres for songs that were listened to before genre lookup worked. Runs when the
/// stats screen opens: a small batch, one song at a time, most-listened first, and each song
/// is looked up at most once a day however often the screen is opened.
@MainActor
enum GenreBackfill {
    static let batchSize = 20
    static let cellularBatchSize = 5

    static func run(
        tracks: [Track],
        fetcher: any GenreTagFetching = OpenGenreTagService(),
        coordinator: GenreLookupCoordinator = GenreLookupCoordinator(),
        allowsWork: @escaping () -> Bool = {
            RecommendationResourcePolicy.current.allowsOptionalChannels
                && !RecommendationPlaybackActivity.isAudioCritical
                && RecommendationNetworkConditions.current.allowsOptionalNetwork
        },
        isCellular: @escaping () -> Bool = {
            RecommendationNetworkConditions.current.isCellularOrExpensive
        }
    ) async {
        guard allowsWork() else { return }
        let limit = isCellular() ? cellularBatchSize : batchSize
        let due = tracks
            .filter {
                $0.totalListenedDuration >= GenreStatsPolicy.meaningfulListeningThreshold
                    && $0.genreTagCacheState.lookupDecision() == .lookup
            }
            .sorted { $0.totalListenedDuration > $1.totalListenedDuration }
            .prefix(limit)
        for track in due {
            guard !Task.isCancelled, track.modelContext != nil, allowsWork() else { return }
            let identity = RecommendationSeed(persistedTrack: track).songIdentity
            guard !identity.artist.isEmpty, !identity.title.isEmpty else { continue }
            let result = await coordinator.lookup(
                cacheState: track.genreTagCacheState,
                cacheKey: identity.cacheKey,
                artist: identity.artist,
                title: identity.title,
                fetcher: fetcher
            )
            guard !Task.isCancelled, track.modelContext != nil else { return }
            switch result {
            case .success(let genres): track.storeGenreTags(genres)
            case .failed: track.genreTagsLastAttemptAt = .now
            case .cached, .retryDeferred, .inFlight: break
            }
        }
    }
}
