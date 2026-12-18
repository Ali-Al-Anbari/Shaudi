import Foundation

nonisolated struct ListenBrainzSimilarRecording: Decodable, Equatable, Sendable {
    let recordingMBID: UUID?
    let title: String?
    let artist: String?
    let artistMBIDs: [UUID]?
    let score: Int?

    enum CodingKeys: String, CodingKey {
        case recordingMBID = "recording_mbid"
        case title = "recording_name"
        case artist = "artist_credit_name"
        case artistMBIDs = "artist_credit_mbids"
        case score
    }
}

nonisolated struct ListenBrainzRecommendationService: Sendable {
    enum SimilarError: LocalizedError {
        case invalidResponse
        case httpStatus(Int)
        case malformedResponse
        case transport(URLError.Code)

        var errorDescription: String? {
            switch self {
            case .invalidResponse: "invalid HTTP response"
            case .httpStatus(let status): "HTTP \(status)"
            case .malformedResponse: "malformed ListenBrainz response"
            case .transport(.timedOut): "ListenBrainz timeout"
            case .transport(let code): "ListenBrainz transport error \(code.rawValue)"
            }
        }
    }

    // These are currently published Labs dataset identifiers, not permanent API versions.
    // The recent window is the only one that knows 2024-2026 releases; the wider ones
    // add depth for older catalogue. A window that stops existing is skipped, not fatal.
    static let algorithm = "session_based_days_9000_session_300_contribution_5_threshold_15_limit_50_skip_30"
    static let recordingWindows: [(label: String, algorithm: String)] = [
        ("lb_rec_180", "session_based_days_180_session_300_contribution_5_threshold_15_limit_50_skip_30"),
        ("lb_rec_7500", "session_based_days_7500_session_300_contribution_5_threshold_15_limit_50_skip_30"),
        ("lb_rec_9000", algorithm),
        ("lb_rec_mlhd", "session_based_mlhd_session_300_contribution_5_threshold_15_limit_50_skip_30")
    ]
    private let session: URLSession
    private let rateLimiter: ListenBrainzRequestRateLimiter?
    private let retryDelayNanoseconds: UInt64

    init(
        session: URLSession = .shared,
        rateLimiter: ListenBrainzRequestRateLimiter? = .shared,
        retryDelayNanoseconds: UInt64 = 500_000_000
    ) {
        self.session = session
        self.rateLimiter = rateLimiter
        self.retryDelayNanoseconds = retryDelayNanoseconds
    }

    func similarRecordings(
        to recordingMBID: UUID,
        algorithm: String = ListenBrainzRecommendationService.algorithm
    ) async throws -> [ListenBrainzSimilarRecording] {
        try await labsRecords("similar-recordings", [
            URLQueryItem(name: "recording_mbids", value: recordingMBID.uuidString.lowercased()),
            URLQueryItem(name: "algorithm", value: algorithm)
        ])
    }

    // Recordings of artists listeners of this artist also play, popularity-banded so the
    // list is not only the biggest hits. Rows carry MBIDs only; names come from metadata.
    func artistRadio(artistMBID: UUID) async throws -> [ListenBrainzRadioRecording] {
        var components = URLComponents(
            string: "https://api.listenbrainz.org/1/lb-radio/artist/\(artistMBID.uuidString.lowercased())"
        )!
        components.queryItems = [
            URLQueryItem(name: "mode", value: "medium"),
            URLQueryItem(name: "max_similar_artists", value: "8"),
            URLQueryItem(name: "max_recordings_per_artist", value: "4"),
            URLQueryItem(name: "pop_begin", value: "15"),
            URLQueryItem(name: "pop_end", value: "85")
        ]
        let data = try await get(components.url!, dataset: "lb-radio")
        guard let groups = try? JSONDecoder().decode([String: [ListenBrainzRadioRecording]].self, from: data) else {
            throw SimilarError.malformedResponse
        }
        // Interleave artists so a truncated list still spans the neighbourhood.
        let columns = groups.filter { $0.key.lowercased() != artistMBID.uuidString.lowercased() }
            .sorted { $0.key < $1.key }.map(\.value)
        var rows: [ListenBrainzRadioRecording] = []
        for index in 0..<(columns.map(\.count).max() ?? 0) {
            rows += columns.compactMap { $0.indices.contains(index) ? $0[index] : nil }
        }
        return rows
    }

    // Titles, artists, country, start year and tags for recordings, with no account needed.
    func recordingMetadata(_ mbids: [UUID]) async throws -> [UUID: ListenBrainzRecordingMetadata] {
        guard !mbids.isEmpty else { return [:] }
        var components = URLComponents(string: "https://api.listenbrainz.org/1/metadata/recording/")!
        components.queryItems = [
            URLQueryItem(name: "recording_mbids", value: mbids.map { $0.uuidString.lowercased() }.joined(separator: ",")),
            URLQueryItem(name: "inc", value: "artist tag")
        ]
        let data = try await get(components.url!, dataset: "metadata-recording")
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SimilarError.malformedResponse
        }
        var result: [UUID: ListenBrainzRecordingMetadata] = [:]
        for (key, value) in object {
            guard let mbid = UUID(uuidString: key), let row = value as? [String: Any],
                  let metadata = ListenBrainzRecordingMetadata(json: row) else { continue }
            result[mbid] = metadata
        }
        return result
    }

    private func get(_ url: URL, dataset: String) async throws -> Data {
        try Task.checkCancellation()
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue(RecommendationProviderUserAgent.value, forHTTPHeaderField: "User-Agent")
        for attempt in 1...2 {
            do {
                try await rateLimiter?.waitForPermit()
                let (data, response) = try await session.data(for: request)
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse else { throw SimilarError.invalidResponse }
                guard http.statusCode == 200 else { throw SimilarError.httpStatus(http.statusCode) }
                return data
            } catch let error as URLError {
                try Task.checkCancellation()
                if error.code == .cancelled { throw CancellationError() }
                let mapped = SimilarError.transport(error.code)
                guard attempt == 1, Self.isTransient(mapped) else { throw mapped }
                try await Task.sleep(nanoseconds: retryDelayNanoseconds)
            } catch {
                try Task.checkCancellation()
                guard attempt == 1, Self.isTransient(error) else { throw error }
                try await Task.sleep(nanoseconds: retryDelayNanoseconds)
            }
        }
        throw SimilarError.invalidResponse
    }

    // Labs' canonical recording index. Its rows use the same keys as similar recordings.
    func searchRecordings(_ query: String) async throws -> [ListenBrainzSimilarRecording] {
        try await labsRecords("recording-search", [URLQueryItem(name: "query", value: query)])
    }

    private func labsRecords(
        _ dataset: String,
        _ queryItems: [URLQueryItem]
    ) async throws -> [ListenBrainzSimilarRecording] {
        try Task.checkCancellation()
        var components = URLComponents(string: "https://labs.api.listenbrainz.org/\(dataset)/json")!
        components.queryItems = queryItems
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 8
        request.setValue(RecommendationProviderUserAgent.value, forHTTPHeaderField: "User-Agent")
#if DEBUG
        print("[ListenBrainz] request dataset=\(dataset)")
#endif
        for attempt in 1...2 {
            do {
                let decoded = try await fetch(request)
#if DEBUG
                print("[ListenBrainz] \(dataset) rows=\(decoded.count)")
#endif
                return decoded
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
        return []
    }

    private func fetch(_ request: URLRequest) async throws -> [ListenBrainzSimilarRecording] {
        do {
            try await rateLimiter?.waitForPermit()
            let (data, response) = try await session.data(for: request)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else { throw SimilarError.invalidResponse }
            guard http.statusCode == 200 else { throw SimilarError.httpStatus(http.statusCode) }
            do {
                return try JSONDecoder().decode([ListenBrainzSimilarRecording].self, from: data)
            } catch {
#if DEBUG
                print("[ListenBrainz] decode failed reason=\(error)")
#endif
                throw SimilarError.malformedResponse
            }
        } catch let error as URLError {
            try Task.checkCancellation()
            if error.code == .cancelled { throw CancellationError() }
            throw SimilarError.transport(error.code)
        }
    }

    private static func isTransient(_ error: Error) -> Bool {
        guard let error = error as? SimilarError else { return false }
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
        case SimilarError.httpStatus(let status): detail = "status=\(status)"
        case SimilarError.transport(.timedOut): detail = "timeout"
        case SimilarError.transport(let code): detail = "transport=\(code.rawValue)"
        default: detail = "reason=\(error.localizedDescription)"
        }
        print("[ListenBrainz] similar request failed \(detail) attempt=\(attempt) retrying=\(retrying)")
    }
#endif

    static func candidates(
        from recordings: [ListenBrainzSimilarRecording],
        limit: Int,
        baseMatch: Double
    ) -> [LastFMSimilarTrack] {
        var seenMBIDs = Set<UUID>()
        var seenSongs = Set<SongIdentity>()
        var result: [LastFMSimilarTrack] = []
        for recording in recordings {
            guard result.count < limit else { break }
            let artist = SongNormalization.humanReadable(recording.artist ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let title = SongNormalization.humanReadable(recording.title ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !artist.isEmpty, !title.isEmpty else { continue }
            if let mbid = recording.recordingMBID, !seenMBIDs.insert(mbid).inserted { continue }
            guard seenSongs.insert(SongIdentity(artist: artist, title: title)).inserted else { continue }
            // The Labs score has a different scale from the legacy match. Rank is only a
            // tiny tie breaker here; the engine fuses the real per-window ranks.
            let rankAdjustment = Double(result.count) * 0.0001
            result.append(LastFMSimilarTrack(
                artist: artist,
                title: title,
                match: max(0, baseMatch - rankAdjustment),
                url: nil
            ))
        }
#if DEBUG
        print("[ListenBrainz] mapped candidates=\(result.count)")
#endif
        return result
    }
}

// ListenBrainz allows 30 calls per 10 seconds. A burst of five fits a Radio seed lookup;
// beyond that requests are spaced to the sustained rate.
actor ListenBrainzRequestRateLimiter {
    static let shared = ListenBrainzRequestRateLimiter()
    private let capacity: Double
    private let refillPerSecond: Double
    private var tokens: Double
    private var updated = Date()

    init(burst: Double = 5, perSecond: Double = 3) {
        capacity = burst
        refillPerSecond = perSecond
        tokens = burst
    }

    func waitForPermit() async throws {
        let now = Date()
        tokens = min(capacity, tokens + now.timeIntervalSince(updated) * refillPerSecond)
        updated = now
        tokens -= 1
        guard tokens < 0 else { return }
        let delay = -tokens / refillPerSecond
        if delay > 0 {
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
        try Task.checkCancellation()
    }
}

@MainActor
struct RadioListenBrainzFallback {
    typealias RecordingLookup = (String, String) async throws -> MusicBrainzRecordingIdentity?
    typealias SimilarLookup = (UUID) async throws -> [ListenBrainzSimilarRecording]
    typealias RecordingSearch = (String) async throws -> [ListenBrainzSimilarRecording]

    private let recordingSearch: RecordingSearch
    private let recordingLookup: RecordingLookup
    private let similarLookup: SimilarLookup

    init() {
        let musicBrainz = MusicBrainzRecommendationService()
        let listenBrainz = ListenBrainzRecommendationService()
        recordingSearch = { query in
            try await listenBrainz.searchRecordings(query)
        }
        recordingLookup = { artist, title in
            try await musicBrainz.recording(artist: artist, title: title)
        }
        similarLookup = { mbid in
            try await listenBrainz.similarRecordings(to: mbid)
        }
    }

    init(
        recordingSearch: @escaping RecordingSearch = { _ in [] },
        recordingLookup: @escaping RecordingLookup,
        similarLookup: @escaping SimilarLookup
    ) {
        self.recordingSearch = recordingSearch
        self.recordingLookup = recordingLookup
        self.similarLookup = similarLookup
    }

    func candidates(
        for seed: RecommendationSeed,
        baseMatch: Double,
        limit: Int
    ) async throws -> [LastFMSimilarTrack] {
        // A medium-confidence parse is safe here: a recording must still match artist and title.
        guard seed.identityConfidence >= .medium else {
#if DEBUG
            print("[MusicBrainz] rejected seed reason=no usable artist identity")
#endif
            return []
        }
        let artist = seed.cleanedArtist
        let title = Self.lookupTitle(seed.cleanedTitle, artist: artist)
        var searched: [UUID] = []
        do {
            searched = try await searchedRecordings(artist: artist, title: title)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
#if DEBUG
            print("[ListenBrainz] recording search unavailable reason=\(error.localizedDescription)")
#endif
        }
        for mbid in searched {
            let found = try await similarCandidates(to: mbid, baseMatch: baseMatch, limit: limit)
            if !found.isEmpty { return found }
        }
        guard
            let identity = try await recordingLookup(artist, title),
            !searched.contains(identity.recordingMBID)
        else {
            return []
        }
        return try await similarCandidates(to: identity.recordingMBID, baseMatch: baseMatch, limit: limit)
    }

    private func similarCandidates(
        to mbid: UUID,
        baseMatch: Double,
        limit: Int
    ) async throws -> [LastFMSimilarTrack] {
        try Task.checkCancellation()
        let recordings = try await similarLookup(mbid)
        try Task.checkCancellation()
        return ListenBrainzRecommendationService.candidates(
            from: recordings, limit: limit, baseMatch: baseMatch
        )
    }

    private func searchedRecordings(artist: String, title: String) async throws -> [UUID] {
        let leadArtist = Self.leadArtist(artist)
        let artistKey = SongNormalization.text(artist)
        let leadKey = SongNormalization.text(leadArtist)
        let titleKey = SongNormalization.text(title)
        for name in leadArtist == artist ? [artist] : [artist, leadArtist] {
            let rows = try await recordingSearch("\(name) \(title)").filter {
                SongNormalization.text(SongNormalization.displayTitle($0.title ?? "")) == titleKey
            }
            // The full credit outranks a match on the first-named artist alone.
            let fullCredit = rows.filter { SongNormalization.text($0.artist ?? "") == artistKey }
            let leadCredit = rows.filter {
                SongNormalization.text(Self.leadArtist($0.artist ?? "")) == leadKey
            }
            var seen = Set<UUID>()
            let mbids = (fullCredit + leadCredit).compactMap(\.recordingMBID)
                .filter { seen.insert($0).inserted }
            if !mbids.isEmpty { return Array(mbids.prefix(3)) }
        }
        return []
    }

    // YouTube titles keep upload noise that no catalogue title has.
    private static func lookupTitle(_ title: String, artist: String) -> String {
        let stripped = SongNormalization.displayTitle(title).replacingOccurrences(
            of: #"(?i)\s*[\(\[][^\(\)\[\]]*\b(?:official|remaster(?:ed)?|lyrics?|video|audio|live|4k|hd)\b[^\(\)\[\]]*[\)\]]"#,
            with: "",
            options: .regularExpression
        )
        return SongNormalization.displayTitle(
            SongNormalization.removingFeaturedArtistCredit(from: stripped),
            removingArtist: artist
        )
    }

    private static func leadArtist(_ artist: String) -> String {
        artist.replacingOccurrences(
            of: #"(?i)(?:\s+(?:feat\.?|ft\.?|featuring|x)\s+|\s*[,&]\s*).*$"#,
            with: "",
            options: .regularExpression
        )
    }
}


nonisolated struct ListenBrainzRadioRecording: Decodable, Equatable, Sendable {
    let recordingMBID: UUID
    let artistMBID: UUID?
    let artistName: String?
    let listenCount: Int?

    enum CodingKeys: String, CodingKey {
        case recordingMBID = "recording_mbid"
        case artistMBID = "similar_artist_mbid"
        case artistName = "similar_artist_name"
        case listenCount = "total_listen_count"
    }
}

nonisolated struct ListenBrainzRecordingMetadata: Equatable, Sendable {
    let title: String
    let artist: String
    let artistMBIDs: [UUID]
    let country: String?
    let beginYear: Int?
    let tags: [String]
    /// Artist tags that MusicBrainz lists as genres, strongest first.
    let genres: [GenreTag]

    nonisolated init?(json: [String: Any]) {
        guard
            let recording = json["recording"] as? [String: Any],
            let title = recording["name"] as? String,
            let credit = json["artist"] as? [String: Any],
            let artist = credit["name"] as? String,
            !title.isEmpty, !artist.isEmpty
        else { return nil }
        let artists = credit["artists"] as? [[String: Any]] ?? []
        self.title = title
        self.artist = artist
        artistMBIDs = artists.compactMap { ($0["artist_mbid"] as? String).flatMap(UUID.init(uuidString:)) }
        country = artists.compactMap { $0["area"] as? String }.first
        beginYear = artists.compactMap { $0["begin_year"] as? Int }.first
        let tagObject = json["tag"] as? [String: Any]
        let rows = (tagObject?["recording"] as? [[String: Any]] ?? [])
            + (tagObject?["artist"] as? [[String: Any]] ?? [])
        tags = rows.sorted { ($0["count"] as? Int ?? 0) > ($1["count"] as? Int ?? 0) }
            .compactMap { $0["tag"] as? String }
        genres = rows.compactMap { row in
            guard let name = row["tag"] as? String, row["genre_mbid"] != nil else { return nil }
            return GenreTag(name: name, weight: row["count"] as? Int ?? 0, isCurated: true)
        }
        .sorted { $0.weight > $1.weight }
    }
}
