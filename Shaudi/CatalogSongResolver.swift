//
//  CatalogSongResolver.swift
//  Shaudi
//

import Foundation

/// Finds the YouTube video of one exact recording, at the moment it is about to be heard or saved and never earlier. When
/// nothing is certain to be that recording it says so: silence is better than the wrong song.
@MainActor
final class CatalogSongResolver {
    static let shared = CatalogSongResolver()

    enum Failure: LocalizedError, Equatable {
        case noMatch, unavailable

        var errorDescription: String? {
            switch self {
            case .noMatch: "This exact recording isn’t on YouTube."
            case .unavailable: "YouTube can’t be asked for songs right now. Wait a moment, then try again."
            }
        }
    }

    struct Video: Codable, Equatable {
        let id: String
        let title: String
        let channel: String
        let duration: TimeInterval?
        let thumbnailURL: URL?
    }

    typealias Search = (String) async throws -> YouTubeRecommendationResolver.WebSearchOutcome

    private let searchSongs: Search
    private let searchVideos: Search
    private let cache: ArtistCatalogCache
    private let known: any YouTubeResolutionCaching
    private let aliases: (String) async -> [String]
    private let details: (CatalogSong) async -> CatalogSong
    private var running: [UUID: Task<Video, Error>] = [:]
    private var withoutMatch = Set<UUID>()
    private var dead = Set<String>()

    /// Both searches go through the breaker that Radio and Search obey: when YouTube asks for less, all of them stop.
    init() {
        let client = YouTubeStructuredSearchClient(session: .shared)
        func resolver(_ kind: YouTubeStructuredSearchClient.Kind) -> YouTubeRecommendationResolver {
            YouTubeRecommendationResolver(
                primarySearch: { try await client.search(query: $0, kind: kind).map(\.searchResult) }, dataAPISearch: { _ in [] },
                circuitStateFileURL: YouTubeRecommendationResolver.defaultCircuitStateFileURL()
            )
        }
        let songs = resolver(.songs), videos = resolver(.videos)
        searchSongs = { try await songs.primaryOutcome(query: $0) }
        searchVideos = { try await videos.primaryOutcome(query: $0) }
        cache = ArtistCatalogCache(folder: .cachesDirectory.appending(path: "CatalogVideos", directoryHint: .isDirectory), maximumFiles: 1_000)
        known = PersistentYouTubeResolutionCache.shared
        aliases = { name in await RecommendationBundleManager.shared.activeBundle()?.aliases(forNames: [name])[name] ?? [] }
        details = { song in (try? await ArtistCatalog.shared.detailed([song], isUrgent: true))?.first ?? song }
    }

    init(
        searchSongs: @escaping Search, searchVideos: @escaping Search, cache: ArtistCatalogCache, known: any YouTubeResolutionCaching,
        aliases: @escaping (String) async -> [String] = { _ in [] }, details: @escaping (CatalogSong) async -> CatalogSong = { $0 }
    ) {
        self.searchSongs = searchSongs
        self.searchVideos = searchVideos
        self.cache = cache
        self.known = known
        self.aliases = aliases
        self.details = details
    }

    /// YouTube no longer plays this video; next time another upload of the recording is looked for.
    func forget(_ videoID: String, of song: CatalogSong) {
        dead.insert(videoID)
        cache.remove("video \(song.id)")
    }

    /// The player, its preparation of the next song and a save may all ask for the same song; YouTube is asked once.
    func video(for song: CatalogSong) async throws -> Video {
        if withoutMatch.contains(song.id) { throw Failure.noMatch }
        if let kept: Video = cache.value("video \(song.id)", maximumAge: 90 * 86_400) { return kept }
        if let same = running[song.id] { return try await same.value }
        let task = Task { try await find(song) }
        running[song.id] = task
        defer { if running[song.id] == task { running[song.id] = nil } }
        do {
            let video = try await task.value
            cache.store(video, "video \(song.id)")
            return video
        } catch Failure.noMatch {
            withoutMatch.insert(song.id)
            throw Failure.noMatch
        }
    }

    private func find(_ song: CatalogSong) async throws -> Video {
        // The songs of the offline catalog have no length, and without one a longer cut could pass for the song.
        let song = song.length == nil ? await details(song) : song
        if let heard = await known.peek(for: song.identity, now: .now), !dead.contains(heard.youtubeVideoID), CatalogSongMatch.score(heard, for: song) != nil { return Video(heard) }
        let names = await aliases(song.leadArtist)
        let query = CatalogSongMatch.query(for: song)
        for (search, isVideo) in [(searchSongs, false), (searchVideos, true)] {
            guard case .results(let results) = try await search(query) else { throw Failure.unavailable }
            let best = results.enumerated().filter { !dead.contains($0.element.youtubeVideoID) }.compactMap { place, result in
                CatalogSongMatch.score(result, for: song, aliases: names, isVideo: isVideo).map { (result, $0 - place) }
            }.max { $0.1 < $1.1 }
            if let best { return Video(best.0) }
        }
        // MusicBrainz' editors have linked the recording themselves.
        if let id = song.videoIDs?.first(where: { !dead.contains($0) }) { return Video(id: id, title: song.title, channel: song.artistLine, duration: song.length, thumbnailURL: nil) }
        throw Failure.noMatch
    }
}

private extension CatalogSongResolver.Video {
    init(_ result: YouTubeSearchResult) {
        self.init(id: result.youtubeVideoID, title: result.title, channel: result.channelTitle, duration: result.duration, thumbnailURL: result.thumbnailURL)
    }
}

/// Whether a YouTube result is this very recording.
nonisolated enum CatalogSongMatch {
    static func query(for song: CatalogSong) -> String {
        let title = SongNormalization.removingFeaturedArtistCredit(from: song.title).replacingOccurrences(of: "/", with: " ")
        let live = song.isLive == true ? " live \(song.albumTitle ?? "")" : ""
        return "\(song.leadArtist) \(title)\(live)"
    }

    /// nil when the result is something else, or may be.
    static func score(_ result: YouTubeSearchResult, for song: CatalogSong, aliases: [String] = [], isVideo: Bool = false) -> Int? {
        let lead = SongNormalization.text(song.leadArtist)
        let leads = Set([lead] + aliases.map(SongNormalization.text))
        // "Artist - Title" on anybody's channel names the artist itself.
        let named = result.title.firstMatch(of: /^(.+?)\s[-–—]\s/).map { String($0.1) }
            .flatMap { name in leads.contains { " \(SongNormalization.text(name)) ".contains(" \($0) ") } ? name : nil }
        let found = ArtworkIdentityMatcher.cleanedIdentity(artist: named ?? result.channelTitle, title: result.title)
        let offBy = song.length.flatMap { length in result.duration.map { abs($0 - length) } }
        if let offBy, offBy > (isVideo ? 5 : 10) { return nil }

        // The same words in the title, apart from guests and remasters.
        let key = GraphTitle.key(found.title), wanted = GraphTitle.key(song.title)
        let isSameTitle = !wanted.isEmpty && (key == wanted || key.replacing(" ", with: "") == wanted.replacing(" ", with: ""))
        let isSameBase = found.baseTitleKey == ArtworkIdentityMatcher.baseTitleForMatching(song.title) && !found.baseTitleKey.isEmpty
        guard isSameTitle || (isSameBase && (offBy ?? 99) <= 3) else { return nil }

        // The same kind of take.
        var kinds = kinds(result.title), wantedKinds = Self.kinds(song.title)
        if song.isLive == true {
            // An equal length is no proof: the studio version is often as long.
            guard kinds.remove("live") != nil else { return nil }
            wantedKinds.remove("live")
        }
        guard kinds == wantedKinds else { return nil }
        if kinds.contains("remix"), !isSameTitle, SongNormalization.text(result.title) != SongNormalization.text(song.title) { return nil }

        // The same artist: named by the channel, or in front of the title.
        let credited = Set(ArtworkIdentityMatcher.primaryArtistParts(found.artist) + [found.artistKey, SongNormalization.text(result.channelTitle)])
        // "Official Arctic Monkeys" is the band; "Queen Tribute Band" is somebody else.
        let own = found.artistKey.split(separator: " ").filter { !["official", "music", "channel", "tv"].contains($0) }.joined(separator: " ")
        let isLead = !credited.union([own]).isDisjoint(with: leads)
        let isGuest = song.artists.dropFirst().contains { credited.contains(SongNormalization.text($0.name)) }
        guard isLead || (isGuest && (offBy ?? 99) <= 3) else { return nil }
        // Anyone may upload a video. Without a length to compare, only the artist's own channel counts.
        if isVideo, offBy == nil, !leads.contains(SongNormalization.text(SongNormalization.artist(result.channelTitle))) { return nil }

        var score = isLead ? 100 : 80
        if isSameTitle { score += 20 }
        if let offBy { score += offBy <= 2 ? 40 : offBy <= 4 ? 25 : 0 }
        if song.videoIDs?.contains(result.youtubeVideoID) == true { score += 60 }
        return score
    }

    /// The words that make it another recording of the same song. A remaster is the same one.
    private static func kinds(_ title: String) -> Set<String> {
        var found = Set(ArtworkIdentityMatcher.versionFlags(of: title).subtracting([.remaster]).map(\.rawValue))
        let words = Set(SongNormalization.text(title).split(separator: " ").map(String.init))
        found.formUnion(words.intersection(["demo", "unreleased", "snippet", "leak", "leaked", "alternate", "reverb", "reprise", "edit", "extended", "cover", "acapella", "reaction", "rehearsal"]))
        if words.isSuperset(of: ["radio", "edit"]) || words.isSuperset(of: ["single", "edit"]) { found.remove("edit") }
        return found
    }
}

extension Track {
    /// A song from an artist's page, waiting in the queue. It has no video yet; the player looks for it when its turn comes.
    convenience init(_ song: CatalogSong) {
        self.init(
            title: song.title, youtubeURL: URL(string: "https://www.youtube.com/")!, youtubeVideoID: "", channelTitle: song.artistLine, duration: song.length,
            authoritativeRecommendationTitle: song.title, authoritativeRecommendationArtist: song.leadArtist
        )
        // The catalog's own spelling; nothing in it needs cleaning.
        normalizedTitle = song.title
        normalizedArtist = song.artistLine
        officialArtworkURL = song.coverURL
        officialArtworkSource = song.coverURL == nil ? nil : OfficialArtworkProviderID.caa.rawValue
        catalogSong = song
    }

    func use(_ video: CatalogSongResolver.Video) {
        youtubeVideoID = video.id
        youtubeURL = URL(string: "https://www.youtube.com/watch?v=\(video.id)") ?? youtubeURL
        thumbnailURL = video.thumbnailURL ?? thumbnailURL
        // The length of what is heard: the end of the song is measured by it.
        duration = video.duration
        metadataLastRefreshed = .now
    }
}
