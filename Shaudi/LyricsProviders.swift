//
//  LyricsProviders.swift
//  Shaudi
//
//  Modular lyrics and timing providers:
//  - LRCLIBLyricsProvider (primary, open-source, word-sync YAML + line LRC + plain + instrumental)
//  - YouTubeCaptionLyricsProvider (zero-extra-/player-call fallback using cached manual captionTracks)
//  - SponsorBlockTimingProvider (privacy hash-prefix music_offtopic segments for YouTube MV alignment)
//

import CryptoKit
import Foundation
import YouTubeKit

// MARK: - Dedicated Ephemeral Network Session & Guardrail

nonisolated enum LyricsNetwork {
    static let userAgent = "Shaudi/1.0 (iOS; https://github.com/Ali-Al-Anbari/Shaudi)"

    /// Dedicated small-pool ephemeral session so lyrics traffic never competes with playback streams.
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 2
        config.allowsConstrainedNetworkAccess = false
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 15
        config.urlCache = nil
        return URLSession(configuration: config)
    }()
}

nonisolated struct LyricsNetworkUsage: Equatable, Sendable {
    var requests: Int = 0
    var bytesReceived: Int = 0
}

/// Per-provider rate-limit and backoff guardrail honoring HTTP 429 `Retry-After` headers.
actor LyricsProviderGuardrail {
    private let minSpacing: TimeInterval
    private let maxBackoff: TimeInterval
    private var lastRequestAt: Date?
    private var openUntil: Date?
    private var consecutiveFailures = 0
    private var usage = LyricsNetworkUsage()

    init(minSpacing: TimeInterval = 0.08, maxBackoff: TimeInterval = 300) {
        self.minSpacing = minSpacing
        self.maxBackoff = maxBackoff
    }

    func checkAllowed(now: Date = .now) throws {
        if let openUntil, now < openUntil {
            throw LyricsProviderError.rateLimited(retryAfter: openUntil.timeIntervalSince(now))
        }
    }

    func waitForSpacing(now: () -> Date = Date.init) async throws {
        try checkAllowed(now: now())
        if let lastRequestAt {
            let elapsed = now().timeIntervalSince(lastRequestAt)
            if elapsed < minSpacing {
                let waitNs = UInt64((minSpacing - elapsed) * 1_000_000_000)
                try await Task.sleep(nanoseconds: waitNs)
            }
        }
        lastRequestAt = now()
    }

    func recordSuccess(bytes: Int) {
        consecutiveFailures = 0
        openUntil = nil
        usage.requests += 1
        usage.bytesReceived += max(0, bytes)
    }

    func recordNotFound(bytes: Int) {
        consecutiveFailures = 0
        usage.requests += 1
        usage.bytesReceived += max(0, bytes)
    }

    func recordRateLimit(retryAfterHeader: String?, now: Date = .now) -> TimeInterval {
        usage.requests += 1
        consecutiveFailures += 1
        let parsed = retryAfterHeader.flatMap(Double.init)
        let backoff = min(
            maxBackoff,
            max(parsed ?? (15.0 * pow(2.0, Double(min(consecutiveFailures - 1, 4)))), 5.0)
        )
        openUntil = now.addingTimeInterval(backoff)
        return backoff
    }

    func recordTransientFailure(now: Date = .now) {
        usage.requests += 1
        consecutiveFailures += 1
        if consecutiveFailures >= 3 {
            let backoff = min(maxBackoff, 10.0 * pow(2.0, Double(min(consecutiveFailures - 3, 4))))
            openUntil = now.addingTimeInterval(backoff)
        }
    }

    func snapshotUsage() -> LyricsNetworkUsage { usage }

    func reset() {
        lastRequestAt = nil
        openUntil = nil
        consecutiveFailures = 0
        usage = LyricsNetworkUsage()
    }
}

// MARK: - In-Memory Cache of Zero-Cost YouTube Caption Tracks

/// Stores `YouTubeCaptionTrack` metadata harvested directly from `YouTubeKit`'s already-decoded
/// `.visionOS` `/player` payload during stream resolution. Zero extra YouTube requests.
actor LyricsCaptionTrackStore {
    static let shared = LyricsCaptionTrackStore()

    private struct Entry {
        let tracks: [YouTubeCaptionTrack]
        let recordedAt: Date
    }

    private let maxEntries = 128
    private var entries: [String: Entry] = [:]
    private var order: [String] = []

    func record(_ tracks: [YouTubeCaptionTrack], forVideoID videoID: String, now: Date = .now) {
        guard !videoID.isEmpty, !tracks.isEmpty else { return }
        entries[videoID] = Entry(tracks: tracks, recordedAt: now)
        order.removeAll { $0 == videoID }
        order.append(videoID)
        while order.count > maxEntries {
            let evicted = order.removeFirst()
            entries.removeValue(forKey: evicted)
        }
    }

    func tracks(forVideoID videoID: String) -> [YouTubeCaptionTrack] {
        entries[videoID]?.tracks ?? []
    }

    func clear() {
        entries.removeAll()
        order.removeAll()
    }
}

// MARK: - Provider 1: LRCLIB (Primary)

nonisolated struct LRCLIBLyricsProvider: LyricsProvider {
    let id: LyricsProviderID = .lrclib

    private let session: URLSession
    private let guardrail: LyricsProviderGuardrail
    private let baseURL: String
    private let canonicalAliasLookup: (@Sendable (String, String, TimeInterval?) async -> (artist: String, title: String)?)?

    init(
        session: URLSession = LyricsNetwork.session,
        guardrail: LyricsProviderGuardrail = LyricsProviderGuardrail(),
        baseURL: String = "https://lrclib.net",
        canonicalAliasLookup: (@Sendable (String, String, TimeInterval?) async -> (artist: String, title: String)?)? = nil
    ) {
        self.session = session
        self.guardrail = guardrail
        self.baseURL = baseURL
        self.canonicalAliasLookup = canonicalAliasLookup
    }

    func usageSnapshot() async -> LyricsNetworkUsage {
        await guardrail.snapshotUsage()
    }

    func fetchLyrics(for context: LyricsProviderContext) async throws -> LyricsProviderResult {
        try Task.checkCancellation()

        let queryArtist = context.canonicalArtworkMatch?.matchedArtist
            ?? (!context.cleaned.artist.isEmpty ? context.cleaned.artist : (context.request.displayArtist ?? ""))
        let queryTitle = context.canonicalArtworkMatch?.matchedTitle
            ?? (!context.cleaned.title.isEmpty ? context.cleaned.title : (context.request.displayTitle ?? context.request.title))
        let albumName = context.canonicalArtworkMatch?.albumTitle
        let duration = context.request.duration
        let looksLikeMV = Self.looksLikeMusicVideo(
            rawTitle: context.request.title,
            rawChannel: context.request.artist
        )

        guard !queryTitle.isEmpty else { return .notFound }

        let normArtist = LyricsTextNormalizer.normalizeArabic(queryArtist)
        let normTitle = LyricsTextNormalizer.normalizeArabic(queryTitle)

        // 1. Exact /api/get fast path (fastest, smallest payload when duration matches studio or MV).
        if !normArtist.isEmpty, let exactRecord = try await fetchExactGet(
            artist: normArtist,
            title: normTitle,
            album: albumName,
            duration: duration
        ) {
            if let result = buildValidatedResult(
                from: [exactRecord],
                context: context,
                primaryArtist: queryArtist,
                primaryTitle: queryTitle,
                altArtist: context.cleaned.artist,
                altTitle: context.cleaned.title,
                allowRelaxedMVDuration: looksLikeMV
            ) {
                return result
            }
        }

        try Task.checkCancellation()

        // 2. Normalized /api/search (handles Arabic orthography, MV duration differences, and best word-sync pick).
        var candidates = try await fetchSearch(artist: normArtist, title: normTitle)

        // If structured artist+title search came back empty and text contains Arabic or alternate cleaned forms,
        // try free-text q= search which matches mixed-script LRCLIB entries (e.g., "Wegz - البخت").
        if candidates.isEmpty {
            try Task.checkCancellation()
            let combinedQ = [normArtist, normTitle].filter { !$0.isEmpty }.joined(separator: " ")
            candidates = try await fetchFreeTextSearch(query: combinedQ)
        }

        if let result = buildValidatedResult(
            from: candidates,
            context: context,
            primaryArtist: queryArtist,
            primaryTitle: queryTitle,
            altArtist: context.cleaned.artist,
            altTitle: context.cleaned.title,
            allowRelaxedMVDuration: looksLikeMV
        ) {
            return result
        }

        // 3. Bidirectional cross-script rescue:
        //    (a) If primary used a canonical artwork match (e.g., Latin) that differed from original cleaned script (e.g., Arabic),
        //        try normalized original cleaned script.
        //    (b) If query contains Arabic and still missed, try a verified canonical Latin alias
        //        (from OfficialArtworkMatch or duration-gated iTunes Search API).
        let rawHasArabic = LyricsTextNormalizer.containsArabic(context.request.title)
            || LyricsTextNormalizer.containsArabic(context.request.artist ?? "")
            || LyricsTextNormalizer.containsArabic(queryTitle)

        if let artMatch = context.canonicalArtworkMatch,
           (!context.cleaned.title.isEmpty && context.cleaned.title != artMatch.matchedTitle) {
            try Task.checkCancellation()
            let origArtist = LyricsTextNormalizer.normalizeArabic(context.cleaned.artist)
            let origTitle = LyricsTextNormalizer.normalizeArabic(context.cleaned.title)
            var origCands = try await fetchSearch(artist: origArtist, title: origTitle)
            if origCands.isEmpty {
                origCands = try await fetchFreeTextSearch(query: [origArtist, origTitle].filter { !$0.isEmpty }.joined(separator: " "))
            }
            if let result = buildValidatedResult(
                from: origCands,
                context: context,
                primaryArtist: context.cleaned.artist,
                primaryTitle: context.cleaned.title,
                altArtist: artMatch.matchedArtist,
                altTitle: artMatch.matchedTitle,
                allowRelaxedMVDuration: true
            ) {
                return result
            }
        }

        if rawHasArabic {
            try Task.checkCancellation()
            var aliasPair: (artist: String, title: String)? = nil
            if let artMatch = context.canonicalArtworkMatch,
               !LyricsTextNormalizer.containsArabic(artMatch.matchedTitle),
               artMatch.matchedTitle != queryTitle {
                aliasPair = (artMatch.matchedArtist, artMatch.matchedTitle)
            } else if let lookup = canonicalAliasLookup {
                aliasPair = await lookup(queryArtist, queryTitle, duration)
            } else if context.allowsOptionalNetwork && context.priority >= .normal {
                aliasPair = await Self.fetchDurationVerifiedITunesAlias(
                    artist: queryArtist,
                    title: queryTitle,
                    expectedDuration: duration,
                    session: session
                )
            }

            if let alias = aliasPair, !alias.title.isEmpty {
                try Task.checkCancellation()
                var rescued = try await fetchSearch(artist: alias.artist, title: alias.title)
                if rescued.isEmpty {
                    rescued = try await fetchFreeTextSearch(query: "\(alias.artist) \(alias.title)")
                }
                if let result = buildValidatedResult(
                    from: rescued,
                    context: context,
                    primaryArtist: alias.artist,
                    primaryTitle: alias.title,
                    altArtist: queryArtist,
                    altTitle: queryTitle,
                    allowRelaxedMVDuration: true
                ) {
                    return result
                }
            }
        }

        return .notFound
    }

    // MARK: LRCLIB HTTP Helpers

    private struct WireRecord: Decodable {
        let id: Int?
        let name: String?
        let trackName: String?
        let artistName: String?
        let albumName: String?
        let duration: Double?
        let instrumental: Bool?
        let hasWordSync: Bool?
        let plainLyrics: String?
        let syncedLyrics: String?
        let lyricsfile: String?

        var resolvedTrackName: String { trackName ?? name ?? "" }
        var resolvedArtistName: String { artistName ?? "" }
    }

    private func fetchExactGet(
        artist: String,
        title: String,
        album: String?,
        duration: TimeInterval?
    ) async throws -> WireRecord? {
        guard var components = URLComponents(string: "\(baseURL)/api/get") else { return nil }
        var items = [
            URLQueryItem(name: "artist_name", value: artist),
            URLQueryItem(name: "track_name", value: title)
        ]
        if let album, !album.isEmpty, !ArtworkIdentityMatcher.isCompilationAlbum(album) {
            items.append(URLQueryItem(name: "album_name", value: album))
        }
        if let duration, duration >= 15 {
            items.append(URLQueryItem(name: "duration", value: String(Int(duration.rounded()))))
        }
        components.queryItems = items
        guard let url = components.url else { return nil }
        guard let data = try await performGET(url) else { return nil }
        return try? JSONDecoder().decode(WireRecord.self, from: data)
    }

    private func fetchSearch(artist: String, title: String) async throws -> [WireRecord] {
        guard var components = URLComponents(string: "\(baseURL)/api/search") else { return [] }
        var items = [URLQueryItem(name: "track_name", value: title)]
        if !artist.isEmpty {
            items.insert(URLQueryItem(name: "artist_name", value: artist), at: 0)
        }
        components.queryItems = items
        guard let url = components.url else { return [] }
        guard let data = try await performGET(url) else { return [] }
        return (try? JSONDecoder().decode([WireRecord].self, from: data)) ?? []
    }

    private func fetchFreeTextSearch(query: String) async throws -> [WireRecord] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var components = URLComponents(string: "\(baseURL)/api/search") else { return [] }
        components.queryItems = [URLQueryItem(name: "q", value: trimmed)]
        guard let url = components.url else { return [] }
        guard let data = try await performGET(url) else { return [] }
        return (try? JSONDecoder().decode([WireRecord].self, from: data)) ?? []
    }

    private func performGET(_ url: URL) async throws -> Data? {
        try Task.checkCancellation()
        try await guardrail.waitForSpacing()

        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue(LyricsNetwork.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError where error.code == .notConnectedToInternet || error.code == .networkConnectionLost || error.code == .dataNotAllowed {
            throw LyricsProviderError.networkUnavailable
        } catch {
            await guardrail.recordTransientFailure()
            throw LyricsProviderError.transientFailure
        }

        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else {
            await guardrail.recordTransientFailure()
            throw LyricsProviderError.malformedResponse
        }
        switch http.statusCode {
        case 200:
            await guardrail.recordSuccess(bytes: data.count)
            return data
        case 404:
            await guardrail.recordNotFound(bytes: data.count)
            return nil
        case 429:
            let retry = await guardrail.recordRateLimit(retryAfterHeader: http.value(forHTTPHeaderField: "Retry-After"))
            throw LyricsProviderError.rateLimited(retryAfter: retry)
        default:
            await guardrail.recordTransientFailure()
            throw LyricsProviderError.transientFailure
        }
    }

    private func buildValidatedResult(
        from records: [WireRecord],
        context: LyricsProviderContext,
        primaryArtist: String,
        primaryTitle: String,
        altArtist: String?,
        altTitle: String?,
        allowRelaxedMVDuration: Bool
    ) -> LyricsProviderResult? {
        var bestResult: (score: Double, result: LyricsProviderResult)? = nil

        for record in records {
            let parsed = parseWireRecord(record)
            let syncKind: LyricsSyncKind
            if record.instrumental == true {
                syncKind = .instrumental
            } else if let parsed {
                syncKind = parsed.syncKind
            } else {
                continue
            }

            let rawSampleText = record.plainLyrics ?? record.syncedLyrics ?? ""
            let candidate = LyricsCandidateMatcher.Candidate(
                artist: record.resolvedArtistName,
                title: record.resolvedTrackName,
                album: record.albumName,
                duration: record.duration,
                syncKind: syncKind,
                isInstrumental: record.instrumental == true,
                isCensored: LyricsCandidateMatcher.looksCensoredLyricsText(rawSampleText)
            )

            guard let decision = LyricsCandidateMatcher.evaluate(
                queryArtist: primaryArtist,
                queryTitle: primaryTitle,
                queryDuration: context.request.duration,
                queryFlags: context.cleaned.versionFlags,
                alternateQueryArtist: altArtist,
                alternateQueryTitle: altTitle,
                candidate: candidate,
                allowRelaxedMVDuration: allowRelaxedMVDuration
            ) else { continue }

            let doc: LyricsDocument
            let result: LyricsProviderResult
            if syncKind == .instrumental {
                doc = LyricsDocument(
                    videoID: context.request.videoID,
                    canonicalKey: context.request.canonicalKey,
                    provider: .lrclib,
                    syncKind: .instrumental,
                    lines: [],
                    matchedArtist: record.resolvedArtistName,
                    matchedTitle: record.resolvedTrackName,
                    matchedAlbum: record.albumName,
                    lyricsDuration: record.duration,
                    languageCode: parsed?.languageCode,
                    isRTL: false,
                    isNativeVideoTimeline: false,
                    isStudioFallbackForAlternateVersion: false,
                    lrcOffsetSeconds: 0,
                    fetchedAt: .now,
                    attributionText: "Marked instrumental via LRCLIB"
                )
                result = .instrumental(doc)
            } else if let parsed {
                doc = LyricsDocument(
                    videoID: context.request.videoID,
                    canonicalKey: context.request.canonicalKey,
                    provider: .lrclib,
                    syncKind: parsed.syncKind,
                    lines: parsed.lines,
                    matchedArtist: record.resolvedArtistName,
                    matchedTitle: record.resolvedTrackName,
                    matchedAlbum: record.albumName,
                    lyricsDuration: record.duration,
                    languageCode: parsed.languageCode,
                    isRTL: parsed.isRTL,
                    isNativeVideoTimeline: false,
                    isStudioFallbackForAlternateVersion: decision.isStudioFallbackForAlternateVersion,
                    lrcOffsetSeconds: parsed.lrcOffsetSeconds,
                    fetchedAt: .now,
                    attributionText: "Lyrics via LRCLIB"
                )
                result = .matched(doc)
            } else {
                continue
            }

            if bestResult == nil || decision.score > bestResult!.score {
                bestResult = (decision.score, result)
            }
        }

        return bestResult?.result
    }

    private func parseWireRecord(_ record: WireRecord) -> LyricsParser.ParsedLyrics? {
        if record.instrumental == true {
            return LyricsParser.ParsedLyrics(syncKind: .instrumental, lines: [], languageCode: nil, lrcOffsetSeconds: 0, isRTL: false)
        }
        // Only treat lyricsfile as word-synced when LRCLIB explicitly sets `hasWordSync == true` AND parsed words exist.
        if record.hasWordSync == true, let lf = record.lyricsfile, !lf.isEmpty,
           let parsed = LyricsParser.parseLRCLIBLyricsfile(lf), parsed.syncKind == .wordSynced {
            return parsed
        }
        if let synced = record.syncedLyrics, !synced.isEmpty,
           let parsed = LyricsParser.parseLRC(synced) {
            return parsed
        }
        if let lf = record.lyricsfile, !lf.isEmpty,
           let parsed = LyricsParser.parseLRCLIBLyricsfile(lf) {
            return parsed
        }
        if let plain = record.plainLyrics, !plain.isEmpty,
           let parsed = LyricsParser.parsePlain(plain) {
            return parsed
        }
        return nil
    }

    /// Official free Apple iTunes Search API cross-script alias rescue for Arabic-script songs
    /// (strictly gated by duration match so unrelated songs are never substituted).
    private static func fetchDurationVerifiedITunesAlias(
        artist: String,
        title: String,
        expectedDuration: TimeInterval?,
        session: URLSession
    ) async -> (artist: String, title: String)? {
        guard var components = URLComponents(string: "https://itunes.apple.com/search") else { return nil }
        components.queryItems = [
            URLQueryItem(name: "term", value: "\(artist) \(title)"),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: "5")
        ]
        guard let url = components.url else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        req.setValue(LyricsNetwork.userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = root["results"] as? [[String: Any]]
        else { return nil }

        for row in results {
            guard let candArtist = row["artistName"] as? String,
                  let candTitle = row["trackName"] as? String,
                  !candArtist.isEmpty, !candTitle.isEmpty
            else { continue }
            // Skip cover/karaoke/piano tribute aliases.
            if candTitle.range(of: #"(?i)\b(karaoke|piano|tribute|cover|instrumental)\b"#, options: .regularExpression) != nil {
                continue
            }
            // Require duration match whenever expectedDuration is available (prevents wrong-song substitutions).
            if let expected = expectedDuration, expected > 15, expected < 600,
               let millis = row["trackTimeMillis"] as? Double {
                let candDur = millis / 1000.0
                if abs(candDur - expected) > 25.0 { continue }
            }
            if !LyricsTextNormalizer.containsArabic(candTitle) || !LyricsTextNormalizer.containsArabic(candArtist) {
                return (candArtist, candTitle)
            }
        }
        return nil
    }

    static func looksLikeMusicVideo(rawTitle: String, rawChannel: String?) -> Bool {
        let channel = (rawChannel ?? "").lowercased()
        if channel.hasSuffix("- topic") { return false }
        if channel.contains("vevo") { return true }
        return rawTitle.range(
            of: #"(?i)\b(official\s*(music\s*)?video|music\s*video|video\s*clip|clip\s*officiel|video\s*oficial|m/v|\bmv\b)\b"#,
            options: .regularExpression
        ) != nil
    }
}

// MARK: - Provider 2: YouTube Manual Captions (Zero Extra /player Calls)

/// Uses `YouTubeCaptionTrack` metadata ALREADY returned inside YouTubeKit's `.visionOS` `/player` payload.
/// Fetches `fmt=json3` ONLY on demand when primary providers miss and YouTube's rate-limit breaker is closed.
nonisolated struct YouTubeCaptionLyricsProvider: LyricsProvider {
    let id: LyricsProviderID = .youtubeCaptions

    private let session: URLSession
    private let guardrail: LyricsProviderGuardrail

    init(
        session: URLSession = LyricsNetwork.session,
        guardrail: LyricsProviderGuardrail = LyricsProviderGuardrail(minSpacing: 0.15, maxBackoff: 300)
    ) {
        self.session = session
        self.guardrail = guardrail
    }

    func usageSnapshot() async -> LyricsNetworkUsage {
        await guardrail.snapshotUsage()
    }

    func fetchLyrics(for context: LyricsProviderContext) async throws -> LyricsProviderResult {
        try Task.checkCancellation()
        guard context.allowsYouTubeNetworkFallback else { return .notFound }

        let manualTracks = context.cachedCaptionTracks.filter { !$0.isAutoGenerated }
        guard let chosen = Self.selectBestManualTrack(from: manualTracks, request: context.request) else {
            return .notFound
        }

        try await guardrail.waitForSpacing()

        guard let json3URL = Self.json3URL(from: chosen.baseURL) else { return .notFound }
        var req = URLRequest(url: json3URL)
        req.timeoutInterval = 7
        req.setValue(LyricsNetwork.userAgent, forHTTPHeaderField: "User-Agent")

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: req)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError where error.code == .notConnectedToInternet || error.code == .networkConnectionLost {
            throw LyricsProviderError.networkUnavailable
        } catch {
            await guardrail.recordTransientFailure()
            throw LyricsProviderError.transientFailure
        }

        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else {
            await guardrail.recordTransientFailure()
            throw LyricsProviderError.malformedResponse
        }
        if http.statusCode == 429 {
            let retry = await guardrail.recordRateLimit(retryAfterHeader: http.value(forHTTPHeaderField: "Retry-After"))
            throw LyricsProviderError.rateLimited(retryAfter: retry)
        }
        guard http.statusCode == 200 else {
            await guardrail.recordNotFound(bytes: data.count)
            return .notFound
        }
        await guardrail.recordSuccess(bytes: data.count)

        guard let parsed = LyricsParser.parseYouTubeJSON3(data, languageCode: chosen.languageCode) else {
            return .notFound
        }

        let doc = LyricsDocument(
            videoID: context.request.videoID,
            canonicalKey: context.request.canonicalKey,
            provider: .youtubeCaptions,
            syncKind: parsed.syncKind,
            lines: parsed.lines,
            matchedArtist: context.cleaned.artist.isEmpty ? (context.request.displayArtist ?? "") : context.cleaned.artist,
            matchedTitle: context.cleaned.title.isEmpty ? context.request.title : context.cleaned.title,
            matchedAlbum: context.canonicalArtworkMatch?.albumTitle,
            lyricsDuration: context.request.duration,
            languageCode: chosen.languageCode,
            isRTL: parsed.isRTL,
            isNativeVideoTimeline: true,
            isStudioFallbackForAlternateVersion: false,
            lrcOffsetSeconds: 0,
            fetchedAt: .now,
            attributionText: "Captions via YouTube"
        )
        return .matched(doc)
    }

    static func selectBestManualTrack(
        from tracks: [YouTubeCaptionTrack],
        request: LyricsLookupRequest
    ) -> YouTubeCaptionTrack? {
        let manual = tracks.filter { !$0.isAutoGenerated }
        guard !manual.isEmpty else { return nil }
        let queryHasArabic = LyricsTextNormalizer.containsArabic(request.title)
            || LyricsTextNormalizer.containsArabic(request.artist ?? "")
            || LyricsTextNormalizer.containsArabic(request.displayTitle ?? "")

        if queryHasArabic {
            if let ar = manual.first(where: { $0.languageCode.lowercased().hasPrefix("ar") }) {
                return ar
            }
        }
        if let original = manual.first(where: { ($0.name ?? "").lowercased().contains("original") }) {
            return original
        }
        if let en = manual.first(where: { $0.languageCode.lowercased() == "en" || $0.languageCode.lowercased().hasPrefix("en-") }) {
            return en
        }
        return manual.first
    }

    static func json3URL(from baseURL: URL) -> URL? {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return nil }
        var items = components.queryItems ?? []
        items.removeAll { $0.name == "fmt" }
        items.append(URLQueryItem(name: "fmt", value: "json3"))
        components.queryItems = items
        return components.url
    }
}

// MARK: - Timing Provider: SponsorBlock `music_offtopic` (Privacy Hash-Prefix API)

/// Queries SponsorBlock's open, privacy-preserving 4-hex SHA-256 hash-prefix endpoint for `music_offtopic`
/// segments (CC BY-NC-SA 4.0) so official YouTube music video intros and mid-song skits auto-align to studio lyrics.
nonisolated struct SponsorBlockTimingProvider: LyricsTimingProvider {
    private let session: URLSession
    private let guardrail: LyricsProviderGuardrail
    private let baseURL: String

    init(
        session: URLSession = LyricsNetwork.session,
        guardrail: LyricsProviderGuardrail = LyricsProviderGuardrail(minSpacing: 0.1, maxBackoff: 300),
        baseURL: String = "https://sponsor.ajay.app"
    ) {
        self.session = session
        self.guardrail = guardrail
        self.baseURL = baseURL
    }

    func usageSnapshot() async -> LyricsNetworkUsage {
        await guardrail.snapshotUsage()
    }

    func fetchOffTopicSegments(
        videoID: String,
        videoDuration: TimeInterval?
    ) async throws -> [LyricsTimingSegment] {
        try Task.checkCancellation()
        guard !videoID.isEmpty else { return [] }
        try await guardrail.waitForSpacing()

        let prefix = Self.hashPrefix(forVideoID: videoID)
        guard var components = URLComponents(string: "\(baseURL)/api/skipSegments/\(prefix)") else {
            return []
        }
        components.queryItems = [
            URLQueryItem(name: "categories", value: #"["music_offtopic"]"#)
        ]
        guard let url = components.url else { return [] }

        var request = URLRequest(url: url)
        request.timeoutInterval = 6
        request.setValue(LyricsNetwork.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError where error.code == .notConnectedToInternet || error.code == .networkConnectionLost {
            throw LyricsProviderError.networkUnavailable
        } catch {
            await guardrail.recordTransientFailure()
            throw LyricsProviderError.transientFailure
        }

        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else {
            await guardrail.recordTransientFailure()
            throw LyricsProviderError.malformedResponse
        }
        switch http.statusCode {
        case 200:
            await guardrail.recordSuccess(bytes: data.count)
            return Self.parseSegments(from: data, videoID: videoID)
        case 404:
            await guardrail.recordNotFound(bytes: data.count)
            return []
        case 429:
            let retry = await guardrail.recordRateLimit(retryAfterHeader: http.value(forHTTPHeaderField: "Retry-After"))
            throw LyricsProviderError.rateLimited(retryAfter: retry)
        default:
            await guardrail.recordTransientFailure()
            throw LyricsProviderError.transientFailure
        }
    }

    static func hashPrefix(forVideoID videoID: String) -> String {
        let digest = SHA256.hash(data: Data(videoID.utf8))
        let hex = digest.prefix(2).map { String(format: "%02x", $0) }.joined()
        return hex
    }

    static func parseSegments(from data: Data, videoID: String) -> [LyricsTimingSegment] {
        struct WireVideo: Decodable {
            let videoID: String
            let segments: [WireSegment]
        }
        struct WireSegment: Decodable {
            let category: String
            let segment: [Double]
            let votes: Int?
            let locked: Int?
        }

        guard let list = try? JSONDecoder().decode([WireVideo].self, from: data),
              let entry = list.first(where: { $0.videoID == videoID })
        else { return [] }

        let raw: [LyricsTimingSegment] = entry.segments.compactMap { seg in
            guard seg.category == "music_offtopic", seg.segment.count == 2 else { return nil }
            let votes = seg.votes ?? 0
            let locked = seg.locked ?? 0
            guard votes >= 0 || locked == 1 else { return nil }
            return LyricsTimingSegment(
                startTime: seg.segment[0],
                endTime: seg.segment[1],
                category: seg.category
            )
        }
        return LyricsTimingAdjustment.sanitizedSegments(raw)
    }
}
