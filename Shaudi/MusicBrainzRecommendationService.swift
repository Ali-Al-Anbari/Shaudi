import Foundation

nonisolated struct MusicBrainzRecordingIdentity: Codable, Equatable, Sendable {
    let recordingMBID: UUID
    let artistMBID: UUID
    let searchScore: Int
    let confidence: String
    let source: String
    let resolvedAt: Date
}

actor MusicBrainzRecordingCache {
    static let shared = MusicBrainzRecordingCache()

    private let fileURL: URL
    private var entries: [String: MusicBrainzRecordingIdentity]?

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
                .first ?? FileManager.default.temporaryDirectory
            self.fileURL = base.appendingPathComponent("Shaudi", isDirectory: true)
                .appendingPathComponent("musicbrainz-recording-cache.json")
        }
    }

    func identity(for key: String) -> MusicBrainzRecordingIdentity? {
        loadIfNeeded()
        guard let identity = entries?[key], identity.confidence == "high" else { return nil }
        return identity
    }

    func store(_ identity: MusicBrainzRecordingIdentity, for key: String) throws {
        guard identity.confidence == "high" else { return }
        loadIfNeeded()
        var updated = entries ?? [:]
        updated[key] = identity
        if updated.count > 500,
           let oldest = updated.min(by: { $0.value.resolvedAt < $1.value.resolvedAt })?.key {
            updated.removeValue(forKey: oldest)
        }
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try JSONEncoder().encode(updated).write(to: fileURL, options: .atomic)
            DeviceBackupExclusion.exclude(fileURL)
            entries = updated
        } catch {
#if DEBUG
            print("[MusicBrainz] cache write failed reason=\(error.localizedDescription)")
#endif
            throw error
        }
    }

    private func loadIfNeeded() {
        guard entries == nil else { return }
        entries = (try? Data(contentsOf: fileURL)).flatMap {
            try? JSONDecoder().decode([String: MusicBrainzRecordingIdentity].self, from: $0)
        } ?? [:]
    }
}

actor MusicBrainzArtistProfileCache {
    static let shared = MusicBrainzArtistProfileCache()

    private struct Entry {
        let profile: MusicBrainzArtistProfile?
        let storedAt: Date
    }

    private let positiveTTL: TimeInterval
    private let negativeTTL: TimeInterval
    private let entryLimit: Int
    private var entries: [String: Entry] = [:]

    init(positiveTTL: TimeInterval = 24 * 3_600, negativeTTL: TimeInterval = 3_600, entryLimit: Int = 256) {
        self.positiveTTL = positiveTTL
        self.negativeTTL = negativeTTL
        self.entryLimit = entryLimit
    }

    enum Lookup {
        case hit(MusicBrainzArtistProfile?)
        case miss
    }

    func value(for key: String, now: Date = .now) -> Lookup {
        guard let entry = entries[key] else { return .miss }
        let ttl = entry.profile == nil ? negativeTTL : positiveTTL
        if now.timeIntervalSince(entry.storedAt) >= ttl {
            entries.removeValue(forKey: key)
            return .miss
        }
        return .hit(entry.profile)
    }

    func store(_ profile: MusicBrainzArtistProfile?, for key: String, now: Date = .now) {
        entries[key] = Entry(profile: profile, storedAt: now)
        if entries.count > entryLimit,
           let oldest = entries.min(by: { $0.value.storedAt < $1.value.storedAt })?.key {
            entries.removeValue(forKey: oldest)
        }
    }

    func clear() {
        entries.removeAll()
    }
}

nonisolated struct MusicBrainzRecommendationService {
    private struct SearchResponse: Decodable {
        let recordings: [Recording]
    }

    private struct Recording: Decodable {
        let id: UUID
        let score: Int
        let title: String
        let video: Bool?
        let firstReleaseDate: String?
        let artistCredit: [ArtistCredit]

        enum CodingKeys: String, CodingKey {
            case id, score, title, video
            case firstReleaseDate = "first-release-date"
            case artistCredit = "artist-credit"
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(UUID.self, forKey: .id)
            title = try values.decode(String.self, forKey: .title)
            video = try values.decodeIfPresent(Bool.self, forKey: .video)
            firstReleaseDate = try values.decodeIfPresent(String.self, forKey: .firstReleaseDate)
            artistCredit = try values.decode([ArtistCredit].self, forKey: .artistCredit)
            if let numeric = try? values.decode(Int.self, forKey: .score) {
                score = numeric
            } else {
                let text = try values.decode(String.self, forKey: .score)
                guard let numeric = Int(text) else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .score, in: values, debugDescription: "Invalid MusicBrainz score"
                    )
                }
                score = numeric
            }
        }
    }

    private struct ArtistCredit: Decodable {
        let name: String?
        let artist: Artist?

        init(from decoder: Decoder) throws {
            // MusicBrainz inserts join phrases such as " feat. " as strings here.
            if let single = try? decoder.singleValueContainer(),
               (try? single.decode(String.self)) != nil {
                name = nil
                artist = nil
                return
            }
            let keyed = try decoder.container(keyedBy: CodingKeys.self)
            name = try keyed.decodeIfPresent(String.self, forKey: .name)
            artist = try keyed.decodeIfPresent(Artist.self, forKey: .artist)
        }

        private enum CodingKeys: String, CodingKey { case name, artist }
    }

    private struct Artist: Decodable {
        let id: UUID
        let name: String
        let aliases: [Alias]?
    }

    private struct Alias: Decodable {
        let name: String
        let type: String?
    }

    enum LookupError: LocalizedError {
        case invalidResponse
        case httpStatus(Int)
        case malformedResponse
        case transport(URLError.Code)

        var errorDescription: String? {
            switch self {
            case .invalidResponse: "invalid HTTP response"
            case .httpStatus(let status): "HTTP \(status)"
            case .malformedResponse: "malformed MusicBrainz response"
            case .transport(.timedOut): "MusicBrainz timeout"
            case .transport(let code): "MusicBrainz transport error \(code.rawValue)"
            }
        }
    }

    private let session: URLSession
    private let cache: MusicBrainzRecordingCache
    private let artistCache: MusicBrainzArtistProfileCache?
    private let rateLimiter: MusicBrainzRequestRateLimiter?
    private let retryDelayNanoseconds: UInt64

    init(
        session: URLSession = .shared,
        cache: MusicBrainzRecordingCache = .shared,
        artistCache: MusicBrainzArtistProfileCache? = .shared,
        rateLimiter: MusicBrainzRequestRateLimiter? = .shared,
        retryDelayNanoseconds: UInt64 = 500_000_000
    ) {
        self.session = session
        self.cache = cache
        self.artistCache = artistCache
        self.rateLimiter = rateLimiter
        self.retryDelayNanoseconds = retryDelayNanoseconds
    }

    func recording(artist: String, title: String) async throws -> MusicBrainzRecordingIdentity? {
        try Task.checkCancellation()
        // SongIdentity.cacheKey removes version markers, so it cannot identify a recording version.
        let cacheKey = SongNormalization.text(SongNormalization.artist(artist)) + "\u{1F}"
            + SongNormalization.text(SongNormalization.displayTitle(title))
        if let cached = await cache.identity(for: cacheKey) {
#if DEBUG
            print("[MusicBrainz] cache hit mbid=\(cached.recordingMBID)")
#endif
            return cached
        }

        let cleanedArtist = SongNormalization.artist(artist)
        let cleanedTitle = SongNormalization.displayTitle(title)
        guard !cleanedArtist.isEmpty, !cleanedTitle.isEmpty else { return nil }
#if DEBUG
        print("[MusicBrainz] lookup artist=\(cleanedArtist) title=\(cleanedTitle)")
#endif
        // Quoting the escaped Lucene terms keeps punctuation from becoming query syntax.
        let query = "recording:\"\(Self.luceneQuoted(cleanedTitle))\" AND artist:\"\(Self.luceneQuoted(cleanedArtist))\""
        var components = URLComponents(string: "https://musicbrainz.org/ws/2/recording/")!
        components.queryItems = [
            URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "fmt", value: "json"),
            URLQueryItem(name: "limit", value: "10")
        ]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 8
        request.setValue(RecommendationProviderUserAgent.value, forHTTPHeaderField: "User-Agent")
        for attempt in 1...2 {
            do {
                let result = try await fetch(request)
                guard let match = Self.highConfidenceMatch(
                    result.recordings,
                    artist: cleanedArtist,
                    title: cleanedTitle
                ) else {
#if DEBUG
                    print("[MusicBrainz] rejected match reason=no unique high-confidence recording")
#endif
                    return nil
                }
                try Task.checkCancellation()
                try await cache.store(match, for: cacheKey)
                try Task.checkCancellation()
#if DEBUG
                print("[MusicBrainz] match mbid=\(match.recordingMBID) score=\(match.searchScore) confidence=high")
#endif
                return match
            } catch {
                try Task.checkCancellation()
                let retry = attempt == 1 && Self.isTransient(error)
#if DEBUG
                Self.logFailure(error, attempt: attempt, retrying: retry)
#endif
                guard retry else { throw error }
                try await Task.sleep(nanoseconds: retryDelayNanoseconds)
            }
        }
        return nil
    }

    // One artist search gives the MBID, every alias (so an Arabic or Cyrillic name reaches
    // services that only know the Latin one), the country and the community tags.
    func artistProfile(named name: String) async throws -> MusicBrainzArtistProfile? {
        try Task.checkCancellation()
        let cleaned = SongNormalization.artist(name)
        let cacheKey = SongNormalization.text(cleaned)
        guard !cleaned.isEmpty, !cacheKey.isEmpty else { return nil }
        if let artistCache, case .hit(let cached) = await artistCache.value(for: cacheKey) {
            return cached
        }
        var components = URLComponents(string: "https://musicbrainz.org/ws/2/artist/")!
        components.queryItems = [
            URLQueryItem(name: "query", value: "artist:\"\(Self.luceneQuoted(cleaned))\""),
            URLQueryItem(name: "fmt", value: "json"),
            URLQueryItem(name: "limit", value: "5")
        ]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 8
        request.setValue(RecommendationProviderUserAgent.value, forHTTPHeaderField: "User-Agent")
        for attempt in 1...2 {
            do {
                try await rateLimiter?.waitForPermit()
                let (data, response) = try await session.data(for: request)
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse else { throw LookupError.invalidResponse }
                guard http.statusCode == 200 else { throw LookupError.httpStatus(http.statusCode) }
                guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw LookupError.malformedResponse
                }
                let profile = MusicBrainzArtistProfile.best(
                    from: object["artists"] as? [[String: Any]] ?? [],
                    matching: cleaned
                )
                await artistCache?.store(profile, for: cacheKey)
                return profile
            } catch let error as URLError {
                try Task.checkCancellation()
                if error.code == .cancelled { throw CancellationError() }
                guard attempt == 1, Self.isTransient(LookupError.transport(error.code)) else {
                    throw LookupError.transport(error.code)
                }
                try await Task.sleep(nanoseconds: retryDelayNanoseconds)
            } catch {
                try Task.checkCancellation()
                guard attempt == 1, Self.isTransient(error) else { throw error }
                try await Task.sleep(nanoseconds: retryDelayNanoseconds)
            }
        }
        return nil
    }

    /// MusicBrainz's curated genres for an artist, strongest first. One attempt: callers are
    /// background enrichment that simply asks again later.
    func artistGenres(mbid: UUID) async throws -> [GenreTag] {
        try Task.checkCancellation()
        var components = URLComponents(string: "https://musicbrainz.org/ws/2/artist/\(mbid.uuidString.lowercased())")!
        components.queryItems = [URLQueryItem(name: "inc", value: "genres"), URLQueryItem(name: "fmt", value: "json")]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 8
        request.setValue(RecommendationProviderUserAgent.value, forHTTPHeaderField: "User-Agent")
        try await rateLimiter?.waitForPermit()
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw LookupError.invalidResponse }
        guard http.statusCode == 200 else { throw LookupError.httpStatus(http.statusCode) }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LookupError.malformedResponse
        }
        return (object["genres"] as? [[String: Any]] ?? []).compactMap { row in
            (row["name"] as? String).map { GenreTag(name: $0, weight: row["count"] as? Int ?? 0, isCurated: true) }
        }
        .sorted { $0.weight > $1.weight }
    }

    private func fetch(_ request: URLRequest) async throws -> SearchResponse {
        do {
            try await rateLimiter?.waitForPermit()
            let (data, response) = try await session.data(for: request)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else { throw LookupError.invalidResponse }
            guard http.statusCode == 200 else { throw LookupError.httpStatus(http.statusCode) }
            do {
                return try JSONDecoder().decode(SearchResponse.self, from: data)
            } catch {
#if DEBUG
                print("[MusicBrainz] decode failed reason=\(error)")
#endif
                throw LookupError.malformedResponse
            }
        } catch let error as URLError {
            try Task.checkCancellation()
            if error.code == .cancelled { throw CancellationError() }
            throw LookupError.transport(error.code)
        }
    }

    private static func isTransient(_ error: Error) -> Bool {
        guard let error = error as? LookupError else { return false }
        switch error {
        case .httpStatus(let status): return (500...599).contains(status)
        case .transport(let code):
            return [.timedOut, .networkConnectionLost, .cannotConnectToHost,
                    .cannotFindHost, .dnsLookupFailed].contains(code)
        case .invalidResponse, .malformedResponse: return false
        }
    }

#if DEBUG
    private static func logFailure(_ error: Error, attempt: Int, retrying: Bool) {
        let detail: String
        switch error {
        case LookupError.httpStatus(let status): detail = "status=\(status)"
        case LookupError.transport(.timedOut): detail = "timeout"
        case LookupError.transport(let code): detail = "transport=\(code.rawValue)"
        default: detail = "reason=\(error.localizedDescription)"
        }
        print("[MusicBrainz] lookup failed \(detail) attempt=\(attempt) retrying=\(retrying)")
    }
#endif

    private static func highConfidenceMatch(
        _ recordings: [Recording], artist: String, title: String
    ) -> MusicBrainzRecordingIdentity? {
        let artistKey = SongNormalization.text(artist)
        let titleKey = SongNormalization.text(title)
        let matches: [(Recording, Artist)] = recordings.compactMap { recording in
            guard
                recording.score >= 95,
                recording.video != true,
                SongNormalization.text(SongNormalization.displayTitle(recording.title)) == titleKey
            else { return nil }
            // A featured guest alone is not strong evidence for the seed's artist.
            guard let matchedArtist = recording.artistCredit.compactMap(\.artist).first else {
                return nil
            }
            let creditedNameMatches = SongNormalization.text(matchedArtist.name) == artistKey
                || recording.artistCredit.contains(where: {
                    SongNormalization.text($0.name ?? "") == artistKey
                        && $0.artist?.id == matchedArtist.id
                })
                || (matchedArtist.aliases ?? []).contains(where: {
                    ($0.type == nil || $0.type == "Artist name")
                        && SongNormalization.text($0.name) == artistKey
                })
            guard creditedNameMatches else { return nil }
            return (recording, matchedArtist)
        }
        // Different artists with the same exact name are genuinely ambiguous. Several
        // recordings by one artist (studio, live, video re-uploads, regional releases)
        // are not: take the earliest release, which is the original, and break ties by
        // score and then MBID so the choice is stable between launches.
        guard Set(matches.map(\.1.id)).count == 1 else { return nil }
        guard let (recording, artist) = matches.min(by: { lhs, rhs in
            let left = lhs.0.firstReleaseDate.flatMap { $0.isEmpty ? nil : $0 } ?? "9999"
            let right = rhs.0.firstReleaseDate.flatMap { $0.isEmpty ? nil : $0 } ?? "9999"
            if left != right { return left < right }
            if lhs.0.score != rhs.0.score { return lhs.0.score > rhs.0.score }
            return lhs.0.id.uuidString < rhs.0.id.uuidString
        }) else { return nil }
        return MusicBrainzRecordingIdentity(
            recordingMBID: recording.id,
            artistMBID: artist.id,
            searchScore: recording.score,
            confidence: "high",
            source: "musicbrainz-search",
            resolvedAt: .now
        )
    }

    private static func luceneQuoted(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}

actor MusicBrainzRequestRateLimiter {
    static let shared = MusicBrainzRequestRateLimiter()
    private var nextAllowed = Date.distantPast

    func waitForPermit() async throws {
        let now = Date()
        let reserved = max(now, nextAllowed)
        let slotEnd = reserved.addingTimeInterval(1)
        nextAllowed = slotEnd
        let delay = reserved.timeIntervalSince(now)
        do {
            if delay > 0 {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            try Task.checkCancellation()
        } catch {
            // A request that never goes out gives its slot back if nobody queued behind it.
            if nextAllowed == slotEnd { nextAllowed = reserved }
            throw error
        }
    }
}

nonisolated enum RecommendationProviderUserAgent {
    static let value: String = {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        return "Shaudi/\(version) (https://github.com/Ali-Al-Anbari/Shaudi/issues)"
    }()
}


nonisolated struct MusicBrainzArtistProfile: Codable, Equatable, Sendable {
    let mbid: UUID
    let name: String
    let aliases: [String]
    let country: String?
    let tags: [String]

    // Accepts a result only when the query is the artist's name or one of its aliases;
    // a fuzzy search hit for a different artist would send Radio to the wrong scene.
    nonisolated static func best(from artists: [[String: Any]], matching query: String) -> MusicBrainzArtistProfile? {
        let key = SongNormalization.text(query)
        for artist in artists {
            let score = (artist["score"] as? Int) ?? Int(artist["score"] as? String ?? "") ?? 0
            guard
                score >= 90,
                let id = (artist["id"] as? String).flatMap(UUID.init(uuidString:)),
                let name = artist["name"] as? String
            else { continue }
            let aliasNames = (artist["aliases"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            guard ([name] + aliasNames).contains(where: { SongNormalization.text($0) == key }) else { continue }
            var seen = Set<String>()
            let names = ([name] + aliasNames).filter { seen.insert(SongNormalization.text($0)).inserted }
            let tags = (artist["tags"] as? [[String: Any]] ?? [])
                .sorted { ($0["count"] as? Int ?? 0) > ($1["count"] as? Int ?? 0) }
                .compactMap { $0["name"] as? String }
            let area = artist["area"] as? [String: Any]
            return MusicBrainzArtistProfile(
                mbid: id, name: name, aliases: names,
                country: (artist["country"] as? String) ?? (area?["name"] as? String),
                tags: tags
            )
        }
        return nil
    }
}
