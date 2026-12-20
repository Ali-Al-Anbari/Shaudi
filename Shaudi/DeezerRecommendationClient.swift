import Foundation

// Deezer's public catalogue API needs no key. It is the global/Arabic/recent-release channel:
// ListenBrainz scrobblers skew Western, Deezer's related-artist graph does not. Queries are
// on demand for the current Radio seed only; nothing here is stored beyond a short cache.
nonisolated struct DeezerRecommendationClient: Sendable {
    struct Artist: Equatable, Sendable {
        let id: Int
        let name: String
    }

    enum DeezerError: LocalizedError {
        case unavailable
        case httpStatus(Int)
        case malformedResponse

        var errorDescription: String? {
            switch self {
            case .unavailable: "Deezer temporarily unavailable"
            case .httpStatus(let status): "Deezer HTTP \(status)"
            case .malformedResponse: "malformed Deezer response"
            }
        }
    }

    private let session: URLSession
    private let guardrail: DeezerRequestGuard

    init(session: URLSession = RecommendationNetwork.speculativeSession, guardrail: DeezerRequestGuard = .shared) {
        self.session = session
        self.guardrail = guardrail
    }

    // Finds the seed artist. A track search is tried first because it disambiguates artists
    // that share a name; every alias is tried so a native-script name still resolves.
    // Harvests the matching track's cover artwork and ISRC from the same response for free.
    func resolveArtist(names: [String], title: String) async throws -> Artist? {
        let keys = Set(names.map(SongNormalization.text).filter { !$0.isEmpty })
        for name in names.prefix(3) {
            let rows = try await rows(path: "search/track", query: ["q": "\(name) \(title)", "limit": "6"])
            let cleaned = ArtworkIdentityMatcher.cleanedIdentity(artist: name, title: title)
            if let match = DeezerArtworkProvider.bestMatch(in: rows, cleaned: cleaned) {
                await OfficialArtworkResolver.shared.recordExternalDeezerMatch(artist: name, title: title, match: match)
            }
            for row in rows {
                guard let artist = Self.artist(in: row) else { continue }
                if keys.contains(SongNormalization.text(artist.name)) { return artist }
            }
        }
        for name in names.prefix(3) {
            let rows = try await rows(path: "search/artist", query: ["q": name, "limit": "4"])
            for row in rows {
                guard let id = row["id"] as? Int, let found = row["name"] as? String else { continue }
                if keys.contains(SongNormalization.text(found)) { return Artist(id: id, name: found) }
            }
        }
        return nil
    }

    // The ISRC of one named recording, for the acoustic feature service. Only a search hit whose artist and
    // title both agree counts (AcousticIdentity); anything else is "unknown". Any matching cover art from
    // the same Deezer response is shared with OfficialArtworkResolver to avoid a second network request.
    func isrc(artist: String, title: String) async throws -> String? {
        if let cached = await OfficialArtworkResolver.shared.cachedISRC(artist: artist, title: title) {
            return cached
        }
        let rows = try await rows(path: "search/track", query: ["q": "\(artist) \(title)", "limit": "8"])
        let cleaned = ArtworkIdentityMatcher.cleanedIdentity(artist: artist, title: title)
        if let artMatch = DeezerArtworkProvider.bestMatch(in: rows, cleaned: cleaned) {
            await OfficialArtworkResolver.shared.recordExternalDeezerMatch(artist: artist, title: title, match: artMatch)
        }
        return AcousticIdentity.isrc(in: rows, artist: artist, title: title)
    }

    // The artist's own radio over-represents the artist, so the seed artist is dropped here
    // and what remains is the neighbourhood. Also harvests verified covers from the same rows for free.
    func radio(for artist: Artist, excluding keys: Set<String>) async throws -> [RecommendationChannelItem] {
        let fetched = try await rows(path: "artist/\(artist.id)/radio", query: ["limit": "40"])
        let harvested = Self.harvestableArtworkMatches(from: fetched)
        if !harvested.isEmpty {
            await OfficialArtworkResolver.shared.recordExternalDeezerMatches(harvested)
        }
        return fetched.compactMap { row in
            guard let item = Self.item(from: row), !keys.contains(SongNormalization.text(item.artist)) else { return nil }
            return item
        }
    }

    /// The artist's own most played songs, for stations whose listener wants more of their seed artists.
    /// Harvests verified covers and ISRCs from the same response for free.
    func topTracks(for artist: Artist, limit: Int = 100) async throws -> [RecommendationChannelItem] {
        let fetched = try await rows(path: "artist/\(artist.id)/top", query: ["limit": String(limit)])
        let harvested = Self.harvestableArtworkMatches(from: fetched)
        if !harvested.isEmpty {
            await OfficialArtworkResolver.shared.recordExternalDeezerMatches(harvested)
        }
        return fetched.compactMap(Self.item(from:))
    }

    private struct HarvestedArtwork: Sendable {
        let artist: String
        let title: String
        let match: OfficialArtworkMatch
    }

    private enum RelatedFetchEvent: Sendable {
        case batch(index: Int, items: [RecommendationChannelItem], covers: [HarvestedArtwork])
        case deadline
    }

    // Tracks two to four of each related artist: the top track is usually the hit everyone
    // already knows, and Radio is meant to find the next ones. The artists are queried
    // together and whatever has arrived when the deadline passes is returned, so a slow
    // network trims this source instead of stalling Radio.
    func relatedTracks(for artist: Artist, relatedLimit: Int = 6, deadline: TimeInterval = 0.8) async throws -> [RecommendationChannelItem] {
        let related = try await rows(path: "artist/\(artist.id)/related", query: ["limit": "12"])
        let ids = related.prefix(relatedLimit).compactMap { $0["id"] as? Int }
        let (items, harvested) = await withTaskGroup(of: RelatedFetchEvent.self) { group in
            for (index, id) in ids.enumerated() {
                group.addTask(priority: .utility) {
                    let top = (try? await self.rows(path: "artist/\(id)/top", query: ["limit": "5"])) ?? []
                    let picked = Array(top.dropFirst().prefix(3))
                    let covers = Self.harvestableArtworkMatches(from: picked).map {
                        HarvestedArtwork(artist: $0.artist, title: $0.title, match: $0.match)
                    }
                    return .batch(index: index, items: picked.compactMap(Self.item(from:)), covers: covers)
                }
            }
            group.addTask(priority: .utility) {
                try? await Task.sleep(nanoseconds: UInt64(deadline * 1_000_000_000))
                return .deadline
            }
            var byRank: [Int: [RecommendationChannelItem]] = [:]
            var allHarvested: [HarvestedArtwork] = []
            for await event in group {
                switch event {
                case .deadline:
                    group.cancelAll()
                case .batch(let index, let items, let covers):
                    byRank[index] = items
                    allHarvested.append(contentsOf: covers)
                    if byRank.count == ids.count { group.cancelAll() }
                }
                if case .deadline = event { break }
            }
            return (byRank.sorted { $0.key < $1.key }.flatMap(\.value), allHarvested)
        }
        if !harvested.isEmpty {
            await OfficialArtworkResolver.shared.recordExternalDeezerMatches(
                harvested.map { (artist: $0.artist, title: $0.title, match: $0.match) }
            )
        }
        return items
    }

    static func harvestableArtworkMatches(from rows: [[String: Any]]) -> [(artist: String, title: String, match: OfficialArtworkMatch)] {
        rows.compactMap { row in
            guard let artist = Self.artist(in: row)?.name,
                  let rawTitle = row["title"] as? String,
                  let urls = DeezerArtworkProvider.coverURLs(from: row)
            else { return nil }
            let albumTitle = (row["album"] as? [String: Any])?["title"] as? String
            guard !ArtworkIdentityMatcher.isCompilationAlbum(albumTitle) else { return nil }
            let version = (row["title_version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let fullTitle = version.isEmpty || rawTitle.localizedCaseInsensitiveContains(version)
                ? rawTitle
                : "\(rawTitle) \(version)"
            let match = OfficialArtworkMatch(
                artworkURL: urls.standard,
                largeArtworkURL: urls.large,
                provider: .deezer,
                isrc: AcousticIdentity.normalizedISRC(row["isrc"] as? String),
                matchedArtist: artist,
                matchedTitle: fullTitle,
                albumTitle: albumTitle,
                score: 90.0
            )
            return (artist: artist, title: fullTitle, match: match)
        }
    }

    private func rows(path: String, query: [String: String], retry: Bool = true) async throws -> [[String: Any]] {
        try Task.checkCancellation()
        guard await guardrail.allows() else { throw DeezerError.unavailable }
        var components = URLComponents(string: "https://api.deezer.com/\(path)")!
        components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 6
        request.setValue(RecommendationProviderUserAgent.value, forHTTPHeaderField: "User-Agent")
        do {
            try await guardrail.waitForPermit()
            let (data, response) = try await session.data(for: request)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else { throw DeezerError.malformedResponse }
            guard http.statusCode == 200 else {
                await guardrail.recordFailure()
                throw DeezerError.httpStatus(http.statusCode)
            }
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                await guardrail.recordFailure()
                throw DeezerError.malformedResponse
            }
            // Deezer reports quota and not-found problems as 200 with an "error" object.
            if let error = object["error"] as? [String: Any] {
                // Code 4 is a momentary quota hit: back off briefly and ask once more.
                if (error["code"] as? Int) == 4, retry {
                    try await Task.sleep(nanoseconds: 700_000_000)
                    return try await rows(path: path, query: query, retry: false)
                }
                await guardrail.recordFailure()
                throw DeezerError.unavailable
            }
            await guardrail.recordSuccess()
            return object["data"] as? [[String: Any]] ?? []
        } catch let error as URLError {
            try Task.checkCancellation()
            if error.code == .cancelled { throw CancellationError() }
            await guardrail.recordFailure()
            throw error
        }
    }

    private static func artist(in row: [String: Any]) -> Artist? {
        guard let artist = row["artist"] as? [String: Any], let id = artist["id"] as? Int,
              let name = artist["name"] as? String else { return nil }
        return Artist(id: id, name: name)
    }

    private static func item(from row: [String: Any]) -> RecommendationChannelItem? {
        guard let title = row["title"] as? String, let artist = artist(in: row) else { return nil }
        return RecommendationChannelItem(artist: artist.name, title: title)
    }
}

// Polite spacing (four requests a second at most) plus a circuit breaker: after repeated
// failures Deezer is left alone for a while and Radio runs on the other channels.
actor DeezerRequestGuard {
    static let shared = DeezerRequestGuard()

    private let interval: TimeInterval
    private let failureLimit: Int
    private let cooldown: TimeInterval
    private var nextAllowed = Date.distantPast
    private var failures = 0
    private var openUntil = Date.distantPast

    init(interval: TimeInterval = 0.15, failureLimit: Int = 4, cooldown: TimeInterval = 300) {
        self.interval = interval
        self.failureLimit = failureLimit
        self.cooldown = cooldown
    }

    func allows() -> Bool {
        Date() >= openUntil
    }

    func waitForPermit() async throws {
        let now = Date()
        let reserved = max(now, nextAllowed)
        nextAllowed = reserved.addingTimeInterval(interval)
        let delay = reserved.timeIntervalSince(now)
        if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        try Task.checkCancellation()
    }

    func recordSuccess() {
        failures = 0
    }

    func recordFailure() {
        failures += 1
        if failures >= failureLimit {
            openUntil = Date().addingTimeInterval(cooldown)
            failures = 0
        }
    }
}
