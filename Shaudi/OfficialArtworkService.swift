//
//  OfficialArtworkService.swift
//  Shaudi
//

import Foundation
import ImageIO
import UIKit

// Unified official cover artwork resolution system.
// Separates preferred official release artwork from the YouTube playback source, reuses
// Deezer / ISRC lookups from acoustic intelligence, deduplicates in-flight requests globally,
// enforces bounded concurrency and playback-critical protection, and falls back gracefully
// to YouTube thumbnails whenever an official release cannot be identified with confidence.

// MARK: - Request & Result Models

nonisolated enum ArtworkResolutionTier: String, Sendable, Hashable {
    /// List rows, MiniPlayer, Queue, History, Radio seed rows (max 240 px decoded).
    case thumbnail
    /// Now Playing, Radio station hero, Lock Screen media artwork (max 1000 px decoded).
    case large

    var maxPixelSize: Int {
        switch self {
        case .thumbnail: 240
        case .large: 1_000
        }
    }
}

nonisolated enum ArtworkPriority: Int, Sendable, Comparable {
    case normal = 0
    case high = 1
    case critical = 2

    static func < (lhs: ArtworkPriority, rhs: ArtworkPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

nonisolated enum OfficialArtworkProviderID: String, Codable, Sendable, Equatable {
    case deezer
    case itunes
    case caa
}

nonisolated struct ArtworkLookupRequest: Sendable, Hashable {
    let artist: String?
    let title: String?
    let isrc: String?
    let videoID: String
    let fallbackThumbnailURL: URL?
    let persistedOfficialURL: URL?

    init(
        artist: String?,
        title: String?,
        isrc: String? = nil,
        videoID: String = "",
        fallbackThumbnailURL: URL? = nil,
        persistedOfficialURL: URL? = nil
    ) {
        self.artist = artist
        self.title = title
        self.isrc = AcousticIdentity.normalizedISRC(isrc)
        self.videoID = videoID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.fallbackThumbnailURL = fallbackThumbnailURL
        self.persistedOfficialURL = persistedOfficialURL
    }

    /// Stable canonical deduplication key shared across Search, Library, Radio, Queue, MiniPlayer and Now Playing.
    var canonicalKey: String {
        let cleaned = ArtworkIdentityMatcher.cleanedIdentity(artist: artist, title: title)
        if !cleaned.artistKey.isEmpty, !cleaned.titleKey.isEmpty {
            return cleaned.artistKey + "\u{1F}" + cleaned.titleKey
        }
        if let isrc {
            return "isrc:" + isrc
        }
        if !videoID.isEmpty {
            return "vid:" + videoID
        }
        return "url:" + (fallbackThumbnailURL?.absoluteString ?? "")
    }

    /// Key used by SwiftUI `.task(id:)` to guarantee stale responses never overwrite a different song.
    var stableViewKey: String {
        "\(canonicalKey)|\(videoID)|\(persistedOfficialURL?.absoluteString ?? "")|\(fallbackThumbnailURL?.absoluteString ?? "")"
    }

    var canResolveOfficially: Bool {
        if isrc != nil { return true }
        let cleaned = ArtworkIdentityMatcher.cleanedIdentity(artist: artist, title: title)
        return !cleaned.artistKey.isEmpty && !cleaned.baseTitleKey.isEmpty
    }
}

nonisolated struct OfficialArtworkMatch: Codable, Sendable, Equatable {
    let artworkURL: URL
    let largeArtworkURL: URL
    let provider: OfficialArtworkProviderID
    let isrc: String?
    let matchedArtist: String
    let matchedTitle: String
    let albumTitle: String?
    let score: Double

    func url(for tier: ArtworkResolutionTier) -> URL {
        switch tier {
        case .thumbnail: artworkURL
        case .large: largeArtworkURL
        }
    }
}

nonisolated struct ResolvedArtworkImage: Sendable {
    let image: UIImage
    let isOfficial: Bool
    let source: OfficialArtworkProviderID?
    let match: OfficialArtworkMatch?
}

// MARK: - Strict Identity & Version Matching

nonisolated enum ArtworkIdentityMatcher {
    struct CleanedIdentity: Sendable, Equatable {
        let artist: String
        let title: String
        let artistKey: String
        let baseTitleKey: String
        let titleKey: String
        let versionFlags: Set<VersionFlag>
    }

    enum VersionFlag: String, Sendable, Hashable {
        case live
        case remix
        case acoustic
        case remaster
        case derivative
    }

    private static let compilationPattern = #"(?i)\b(greatest hits|best of|now that'?s what i call|anthology|collection|hits of|essential|ultimate|compilation|various artists|party hits|top hits|workout|karaoke|tribute|lullaby|piano cover|8-bit|ringtone|instrumental cover|made famous|top 40|chart hits|super hits|songs you need to|before you die|number ones|this is it|original soundtrack|songs from the|motion picture|road trip|throwback|golden oldies|rock classics|pop classics|party anthems|love songs|chillout|mega hits|definitive|100 hits|50 years|now\s+\d+)\b"#
    private static let soundtrackSuffixPattern = #"(?i)\s*(?:[\(\[](?:from\s+["“]?[^)\]]+|spider-man:[^)\]]+|motion picture[^)\]]*|original soundtrack[^)\]]*)[\)\]]|\s+(?:furious\s+\d+\s+)?soundtrack)\s*$"#
    private static let extraYouTubeNoisePattern = #"(?i)\s*[\(\[]\s*(?:official\s*(?:music\s*)?(?:video|audio|lyric\s*video|visualizer|hd|4k)|music\s*video|lyric\s*video|lyrics?|audio|full\s*song|explicit|clean|hq|hd|4k|video\s*clip|clip\s*officiel|video\s*oficial)\s*[\)\]]"#

    /// Extracts clean artist and recording title from YouTube/Library metadata while preserving version markers.
    static func cleanedIdentity(artist: String?, title: String?) -> CleanedIdentity {
        var rawArtist = SongNormalization.humanReadable(artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var rawTitle = SongNormalization.humanReadable(title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        // Clean YouTube "- Topic" and VEVO channel names (splitting "DaftPunkVEVO" -> "Daft Punk").
        if let vevo = SongNormalization.vevoArtist(rawArtist) {
            rawArtist = vevo
        } else {
            rawArtist = SongNormalization.artist(rawArtist)
        }

        // Remove common YouTube video/audio tags cleanly.
        rawTitle = SongNormalization.displayTitle(rawTitle)
        rawTitle = rawTitle.replacingOccurrences(of: extraYouTubeNoisePattern, with: "", options: .regularExpression)
        rawTitle = SongNormalization.removingTrailingProductionCredit(from: rawTitle)
        rawTitle = rawTitle.replacingOccurrences(of: soundtrackSuffixPattern, with: "", options: .regularExpression)
        rawTitle = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)

        // Handle YouTube titles formatted as "Artist - Song Title".
        if let sep = rawTitle.range(of: #"\s[-–—]\s"#, options: .regularExpression) {
            let left = String(rawTitle[..<sep.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let right = String(rawTitle[sep.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !left.isEmpty, !right.isEmpty {
                let leftCompact = SongNormalization.text(left).replacingOccurrences(of: " ", with: "")
                let artistCompact = SongNormalization.text(rawArtist).replacingOccurrences(of: " ", with: "")
                if artistCompact.isEmpty || leftCompact == artistCompact || rawArtist.lowercased().contains("vevo")
                    || rawArtist.lowercased().contains("records") || rawArtist.lowercased().contains("music")
                {
                    rawArtist = left
                    rawTitle = right
                } else if artistMatchesWithoutAliases(left, rawArtist) >= 0.85 {
                    rawTitle = right
                }
            }
        }

        let flags = versionFlags(of: rawTitle)
        let strippedBase = baseTitleForMatching(rawTitle)
        let artistKey = SongNormalization.text(rawArtist)
        let titleKey = SongNormalization.text(rawTitle)
        return CleanedIdentity(
            artist: rawArtist,
            title: rawTitle,
            artistKey: artistKey,
            baseTitleKey: strippedBase,
            titleKey: titleKey,
            versionFlags: flags
        )
    }

    static func baseTitleForMatching(_ title: String) -> String {
        var s = SongNormalization.removingFeaturedArtistCredit(from: title)
        s = s.replacingOccurrences(of: #"\s*[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?i)\s*[-–—]\s*(?:remaster(?:ed)?|live|acoustic|remix|radio edit|single version|album version|mono|stereo).*$"#, with: "", options: .regularExpression)
        return SongNormalization.text(s)
    }

    static func versionFlags(of text: String) -> Set<VersionFlag> {
        let low = SongNormalization.text(text)
        guard !low.isEmpty else { return [] }
        var flags = Set<VersionFlag>()
        if low.range(of: #"\b(live|unplugged|alive 2007|concert|in concert|bbc session|tiny desk|mtv unplugged)\b"#, options: .regularExpression) != nil {
            flags.insert(.live)
        }
        // Notice: "radio edit" and "single edit" are standard studio releases, NOT remixes.
        let withoutRadioEdit = low.replacingOccurrences(of: #"\b(radio|single|album|video)\s+edit\b"#, with: "", options: .regularExpression)
        if withoutRadioEdit.range(of: #"\b(remix|club mix|extended mix|dub mix|rework|vip mix|vip|bootleg|mashup)\b"#, options: .regularExpression) != nil {
            flags.insert(.remix)
        }
        if low.range(of: #"\b(acoustic|stripped|piano version)\b"#, options: .regularExpression) != nil {
            flags.insert(.acoustic)
        }
        if low.range(of: #"\b(remaster|remastered)\b"#, options: .regularExpression) != nil {
            flags.insert(.remaster)
        }
        if low.range(of: #"\b(instrumental|karaoke|sped up|speed up|slowed|nightcore|tribute|lullaby|8 bit|ringtone|cover version|made famous|piano cover)\b"#, options: .regularExpression) != nil {
            flags.insert(.derivative)
        }
        return flags
    }

    static func primaryArtistParts(_ artist: String) -> [String] {
        let split = artist.replacingOccurrences(of: #"(?i)\s*(?:&|,|feat\.?|ft\.?|featuring|\bx\b|\+|/|;)\s*"#, with: "|", options: .regularExpression)
        return split.split(separator: "|").map { SongNormalization.text(String($0)) }.filter { !$0.isEmpty }
    }

    static func isCompilationAlbum(_ albumTitle: String?) -> Bool {
        guard let albumTitle, !albumTitle.isEmpty else { return false }
        return albumTitle.range(of: compilationPattern, options: .regularExpression) != nil
    }

    /// Builds a clean search query string tailored to whether a version marker was requested.
    static func searchQuery(for cleaned: CleanedIdentity, alternateArtist: String? = nil) -> String {
        let lead = alternateArtist ?? primaryArtistParts(cleaned.artist).first ?? cleaned.artist
        let coreFlags: Set<VersionFlag> = [.live, .remix, .acoustic]
        if !cleaned.versionFlags.isDisjoint(with: coreFlags) {
            let trimmedTitle = SongNormalization.removingFeaturedArtistCredit(from: cleaned.title)
            return "\(lead) \(trimmedTitle)".trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let baseRaw = SongNormalization.removingFeaturedArtistCredit(from: cleaned.title)
            .replacingOccurrences(of: #"\s*[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let titlePart = baseRaw.isEmpty ? cleaned.title : baseRaw
        return "\(lead) \(titlePart)".trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func scoreCandidate(
        query: CleanedIdentity,
        artistAliases: Set<String> = [],
        candidateArtist: String,
        candidateTitle: String,
        candidateAlbum: String?,
        isCompilationHint: Bool = false,
        rankBonus: Double = 0
    ) -> Double? {
        let aScore = artistMatchScore(query.artist, candidateArtist, aliases: artistAliases)
        guard aScore > 0 else { return nil }

        let qBase = query.baseTitleKey
        let cBase = baseTitleForMatching(candidateTitle)
        guard !qBase.isEmpty, !cBase.isEmpty else { return nil }

        let tScore: Double
        if qBase == cBase {
            tScore = 1.0
        } else if qBase.contains(cBase) || cBase.contains(qBase) {
            let ratio = Double(min(qBase.count, cBase.count)) / Double(max(qBase.count, cBase.count))
            guard ratio >= 0.55 else { return nil }
            tScore = 0.86
        } else {
            return nil
        }

        let qFlags = query.versionFlags
        let cFlags = versionFlags(of: candidateTitle)

        // Never match karaoke/tribute/slowed/sped-up/instrumental unless explicitly asked for.
        if cFlags.contains(.derivative) && !qFlags.contains(.derivative) { return nil }
        if qFlags.contains(.derivative) && !cFlags.contains(.derivative) { return nil }

        // Strict distinction between studio, live, remix, and acoustic recordings.
        let strictKinds: Set<VersionFlag> = [.live, .remix, .acoustic]
        let qStrict = qFlags.intersection(strictKinds)
        let cStrict = cFlags.intersection(strictKinds)
        if qStrict != cStrict {
            // Allow an "Acoustic Live" query to match a "Live" or "Acoustic" recording of the same song.
            guard !qStrict.isEmpty, !cStrict.isEmpty, !qStrict.isDisjoint(with: cStrict) else {
                return nil
            }
        }

        // For remixes, require the remixer's name tokens to agree so different remixes don't cross-match.
        if qStrict.contains(.remix) {
            let stop: Set<String> = ["remix", "mix", "edit", "club", "extended", "dub", "version", "radio", "vip", "rework", "feat", "ft"]
            let qBaseTokens = Set(qBase.split(separator: " ").map(String.init))
            let cBaseTokens = Set(cBase.split(separator: " ").map(String.init))
            let qExtra = Set(SongNormalization.text(query.title).split(separator: " ").map(String.init))
                .subtracting(qBaseTokens).subtracting(stop)
            let cExtra = Set(SongNormalization.text(candidateTitle).split(separator: " ").map(String.init))
                .subtracting(cBaseTokens)
            if !qExtra.isEmpty && qExtra.isDisjoint(with: cExtra) {
                return nil
            }
        }

        var score = aScore * 50.0 + tScore * 40.0 + rankBonus
        if qFlags.contains(.remaster) == cFlags.contains(.remaster) {
            score += 4.0
        }
        if isCompilationHint || isCompilationAlbum(candidateAlbum) {
            score -= 22.0
        }
        // Reject uncertain matches rather than displaying wrong artwork.
        return score >= 72.0 ? score : nil
    }

    private static func artistMatchScore(_ queryArtist: String, _ candidateArtist: String, aliases: Set<String>) -> Double {
        let base = artistMatchesWithoutAliases(queryArtist, candidateArtist)
        if base > 0 { return base }
        guard !aliases.isEmpty else { return 0 }
        let cNorm = SongNormalization.text(candidateArtist)
        if aliases.contains(cNorm) { return 0.94 }
        for part in primaryArtistParts(candidateArtist) where aliases.contains(part) {
            return 0.90
        }
        return 0
    }

    private static func artistMatchesWithoutAliases(_ queryArtist: String, _ candidateArtist: String) -> Double {
        let qa = SongNormalization.text(queryArtist)
        let ca = SongNormalization.text(candidateArtist)
        guard !qa.isEmpty, !ca.isEmpty else { return 0 }
        if qa == ca { return 1.0 }
        if qa.replacingOccurrences(of: " ", with: "") == ca.replacingOccurrences(of: " ", with: "") { return 0.98 }
        let qParts = primaryArtistParts(queryArtist)
        let cParts = primaryArtistParts(candidateArtist)
        if let qFirst = qParts.first, let cFirst = cParts.first {
            if qFirst == cFirst || cParts.contains(qFirst) || qParts.contains(cFirst) {
                return 0.90
            }
            if abs(qFirst.count - cFirst.count) <= 2, qFirst.count >= 4, cFirst.count >= 4 {
                let dice = bigramDice(qFirst, cFirst)
                if dice >= 0.78 { return 0.80 }
            }
        }
        return 0
    }

    private static func bigramDice(_ a: String, _ b: String) -> Double {
        let charsA = Array(a), charsB = Array(b)
        guard charsA.count >= 2, charsB.count >= 2 else { return 0 }
        var setA = Set<String>(), setB = Set<String>()
        for i in 0..<(charsA.count - 1) { setA.insert(String([charsA[i], charsA[i + 1]])) }
        for i in 0..<(charsB.count - 1) { setB.insert(String([charsB[i], charsB[i + 1]])) }
        let inter = setA.intersection(setB).count
        return Double(2 * inter) / Double(max(1, setA.count + setB.count))
    }
}

// MARK: - Provider Protocol & Implementations

nonisolated enum ArtworkProviderError: Error, Equatable {
    case rateLimited
    case unavailable
    case malformed
}

nonisolated protocol OfficialArtworkProviding: Sendable {
    var id: OfficialArtworkProviderID { get }
    func resolve(
        cleaned: ArtworkIdentityMatcher.CleanedIdentity,
        isrc: String?,
        artistAliases: [String]
    ) async throws -> OfficialArtworkMatch?
}

/// Primary provider (#1 by measured coverage: 89.2% standalone, p50 ~450 ms, 100% ISRC + 1000 px cover).
/// Shares `DeezerRequestGuard.shared` with `DeezerRecommendationClient` and `AcousticFeatureService`.
nonisolated struct DeezerArtworkProvider: OfficialArtworkProviding {
    let id: OfficialArtworkProviderID = .deezer
    var session: URLSession = RecommendationNetwork.speculativeSession
    var guardrail: DeezerRequestGuard = .shared

    func resolve(
        cleaned: ArtworkIdentityMatcher.CleanedIdentity,
        isrc: String?,
        artistAliases: [String]
    ) async throws -> OfficialArtworkMatch? {
        let normalizedISRC = AcousticIdentity.normalizedISRC(isrc)
        let aliasSet = Set(artistAliases.map(SongNormalization.text).filter { !$0.isEmpty })

        // 1. Track search first (returns top releases ordered by popularity so the original single/album
        //    beats streaming-era re-licensed compilations that share the same ISRC). When an ISRC is
        //    known, rows matching that exact ISRC receive a strong identity boost inside `bestMatch`.
        var queries = [ArtworkIdentityMatcher.searchQuery(for: cleaned)]
        for alias in artistAliases.prefix(1) {
            let alt = ArtworkIdentityMatcher.searchQuery(for: cleaned, alternateArtist: alias)
            if !alt.isEmpty, !queries.contains(alt) { queries.append(alt) }
        }

        for q in queries where !q.isEmpty {
            let rows = try await searchRows(query: q)
            if let match = Self.bestMatch(in: rows, cleaned: cleaned, artistAliases: aliasSet, expectedISRC: normalizedISRC) {
                return match
            }
        }

        // 2. Direct ISRC fallback when search didn't find a match (e.g., non-Latin / missing title).
        //    Still rejects obvious streaming-era compilation albums unless nothing else exists.
        if let normalizedISRC, let exact = try await lookupByISRC(normalizedISRC) {
            if !ArtworkIdentityMatcher.isCompilationAlbum(exact.albumTitle) {
                return exact
            }
        }
        return nil
    }

    private func lookupByISRC(_ isrc: String) async throws -> OfficialArtworkMatch? {
        try Task.checkCancellation()
        guard await guardrail.allows() else { throw ArtworkProviderError.unavailable }
        guard let url = URL(string: "https://api.deezer.com/track/isrc:\(isrc)") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        request.setValue(RecommendationProviderUserAgent.value, forHTTPHeaderField: "User-Agent")
        try await guardrail.waitForPermit()
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            await guardrail.recordFailure()
            throw ArtworkProviderError.unavailable
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let row = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        if let error = row["error"] as? [String: Any] {
            if (error["code"] as? Int) == 800 { return nil } // no data for ISRC
            if (error["code"] as? Int) == 4 { throw ArtworkProviderError.rateLimited }
            return nil
        }
        await guardrail.recordSuccess()
        guard let urls = Self.coverURLs(from: row) else { return nil }
        let artistName = (row["artist"] as? [String: Any])?["name"] as? String ?? ""
        let title = [row["title"] as? String, row["title_version"] as? String].compactMap { $0 }.joined(separator: " ")
        let albumTitle = (row["album"] as? [String: Any])?["title"] as? String
        return OfficialArtworkMatch(
            artworkURL: urls.standard,
            largeArtworkURL: urls.large,
            provider: .deezer,
            isrc: AcousticIdentity.normalizedISRC(row["isrc"] as? String) ?? isrc,
            matchedArtist: artistName,
            matchedTitle: title,
            albumTitle: albumTitle,
            score: 100.0
        )
    }

    private func searchRows(query: String, retry: Bool = true) async throws -> [[String: Any]] {
        try Task.checkCancellation()
        guard await guardrail.allows() else { throw ArtworkProviderError.unavailable }
        var components = URLComponents(string: "https://api.deezer.com/search/track")!
        components.queryItems = [
            URLQueryItem(name: "limit", value: "10"),
            URLQueryItem(name: "q", value: query)
        ]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 5.5
        request.setValue(RecommendationProviderUserAgent.value, forHTTPHeaderField: "User-Agent")
        try await guardrail.waitForPermit()
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            await guardrail.recordFailure()
            throw ArtworkProviderError.unavailable
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw ArtworkProviderError.malformed }
        guard http.statusCode == 200 else {
            await guardrail.recordFailure()
            throw http.statusCode == 429 ? ArtworkProviderError.rateLimited : ArtworkProviderError.unavailable
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            await guardrail.recordFailure()
            throw ArtworkProviderError.malformed
        }
        if let error = obj["error"] as? [String: Any] {
            if (error["code"] as? Int) == 4, retry {
                try await Task.sleep(nanoseconds: 700_000_000)
                return try await searchRows(query: query, retry: false)
            }
            await guardrail.recordFailure()
            throw ArtworkProviderError.rateLimited
        }
        await guardrail.recordSuccess()
        return obj["data"] as? [[String: Any]] ?? []
    }

    static func bestMatch(
        in rows: [[String: Any]],
        cleaned: ArtworkIdentityMatcher.CleanedIdentity,
        artistAliases: Set<String> = [],
        expectedISRC: String? = nil
    ) -> OfficialArtworkMatch? {
        var best: OfficialArtworkMatch?
        for (index, row) in rows.enumerated() {
            guard let artist = (row["artist"] as? [String: Any])?["name"] as? String,
                  let rawTitle = row["title"] as? String,
                  let urls = coverURLs(from: row)
            else { continue }
            let version = (row["title_version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let fullTitle = version.isEmpty || rawTitle.localizedCaseInsensitiveContains(version)
                ? rawTitle
                : "\(rawTitle) \(version)"
            let albumTitle = (row["album"] as? [String: Any])?["title"] as? String
            let rowISRC = AcousticIdentity.normalizedISRC(row["isrc"] as? String)
            let isrcBonus = (expectedISRC != nil && rowISRC == expectedISRC) ? 12.0 : 0.0
            let rank = max(1, row["rank"] as? Int ?? 1)
            let rankBonus = min(6.0, log10(Double(rank))) - Double(index) * 0.2 + isrcBonus
            guard let score = ArtworkIdentityMatcher.scoreCandidate(
                query: cleaned,
                artistAliases: artistAliases,
                candidateArtist: artist,
                candidateTitle: fullTitle,
                candidateAlbum: albumTitle,
                rankBonus: rankBonus
            ) else { continue }
            if best == nil || score > best!.score {
                best = OfficialArtworkMatch(
                    artworkURL: urls.standard,
                    largeArtworkURL: urls.large,
                    provider: .deezer,
                    isrc: rowISRC,
                    matchedArtist: artist,
                    matchedTitle: fullTitle,
                    albumTitle: albumTitle,
                    score: score
                )
            }
        }
        return best
    }

    static func coverURLs(from row: [String: Any]) -> (standard: URL, large: URL)? {
        guard let album = row["album"] as? [String: Any] else { return nil }
        // Thumbnail tier decodes to max 240 px: prefer cover_medium (250x250, ~17 KB) over cover_big (500x500, ~53 KB).
        let thumbStr = (album["cover_medium"] as? String) ?? (album["cover_big"] as? String)
        let xlStr = (album["cover_xl"] as? String) ?? (album["cover_big"] as? String) ?? thumbStr
        guard let s1 = thumbStr, let s2 = xlStr,
              !s1.contains("images/cover//"), !s2.contains("images/cover//"),
              let standard = URL(string: s1), let large = URL(string: s2)
        else { return nil }
        return (standard, large)
    }
}

/// Secondary fallback provider (#2: 84.6% standalone, 10/10 on version-sensitive tracks, p50 ~485 ms).
nonisolated struct ITunesArtworkProvider: OfficialArtworkProviding {
    let id: OfficialArtworkProviderID = .itunes
    var session: URLSession = RecommendationNetwork.speculativeSession
    var guardrail: PoliteProviderGuard = .itunes

    func resolve(
        cleaned: ArtworkIdentityMatcher.CleanedIdentity,
        isrc: String?,
        artistAliases: [String]
    ) async throws -> OfficialArtworkMatch? {
        try Task.checkCancellation()
        guard await guardrail.allows() else { throw ArtworkProviderError.unavailable }
        let term = ArtworkIdentityMatcher.searchQuery(for: cleaned)
        guard !term.isEmpty else { return nil }
        var components = URLComponents(string: "https://itunes.apple.com/search")!
        components.queryItems = [
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: "10"),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "term", value: term)
        ]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 5.5
        request.setValue(RecommendationProviderUserAgent.value, forHTTPHeaderField: "User-Agent")
        try await guardrail.waitForPermit()
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            await guardrail.recordFailure()
            throw ArtworkProviderError.unavailable
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw ArtworkProviderError.malformed }
        if http.statusCode == 403 || http.statusCode == 429 {
            await guardrail.tripRateLimit()
            throw ArtworkProviderError.rateLimited
        }
        guard http.statusCode == 200 else {
            await guardrail.recordFailure()
            throw ArtworkProviderError.unavailable
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = obj["results"] as? [[String: Any]]
        else {
            await guardrail.recordFailure()
            throw ArtworkProviderError.malformed
        }
        await guardrail.recordSuccess()
        let aliasSet = Set(artistAliases.map(SongNormalization.text).filter { !$0.isEmpty })
        return Self.bestMatch(in: rows, cleaned: cleaned, artistAliases: aliasSet)
    }

    static func bestMatch(
        in rows: [[String: Any]],
        cleaned: ArtworkIdentityMatcher.CleanedIdentity,
        artistAliases: Set<String> = []
    ) -> OfficialArtworkMatch? {
        var best: OfficialArtworkMatch?
        for (index, row) in rows.enumerated() {
            guard let artist = row["artistName"] as? String,
                  let title = row["trackName"] as? String,
                  let art100 = row["artworkUrl100"] as? String, !art100.isEmpty
            else { continue }
            let standardStr = art100.replacingOccurrences(of: #"\d+x\d+bb"#, with: "300x300bb", options: .regularExpression)
            let largeStr = art100.replacingOccurrences(of: #"\d+x\d+bb"#, with: "1000x1000bb", options: .regularExpression)
            guard let standardURL = URL(string: standardStr), let largeURL = URL(string: largeStr) else { continue }
            let albumTitle = row["collectionName"] as? String
            let rankBonus = max(0, 4.0 - Double(index) * 0.4)
            guard let score = ArtworkIdentityMatcher.scoreCandidate(
                query: cleaned,
                artistAliases: artistAliases,
                candidateArtist: artist,
                candidateTitle: title,
                candidateAlbum: albumTitle,
                rankBonus: rankBonus
            ) else { continue }
            if best == nil || score > best!.score {
                best = OfficialArtworkMatch(
                    artworkURL: standardURL,
                    largeArtworkURL: largeURL,
                    provider: .itunes,
                    isrc: nil,
                    matchedArtist: artist,
                    matchedTitle: title,
                    albumTitle: albumTitle,
                    score: score
                )
            }
        }
        return best
    }
}

/// Strictly rate-limited tertiary fallback (#3: MusicBrainz + Cover Art Archive).
/// Only invoked when BOTH Deezer and iTunes miss (e.g. Arabic-script or niche releases).
nonisolated struct MusicBrainzCAAArtworkProvider: OfficialArtworkProviding {
    let id: OfficialArtworkProviderID = .caa
    var session: URLSession = RecommendationNetwork.speculativeSession
    var guardrail: PoliteProviderGuard = .musicBrainz

    func resolve(
        cleaned: ArtworkIdentityMatcher.CleanedIdentity,
        isrc: String?,
        artistAliases: [String]
    ) async throws -> OfficialArtworkMatch? {
        try Task.checkCancellation()
        guard await guardrail.allows() else { throw ArtworkProviderError.unavailable }
        let lead = ArtworkIdentityMatcher.primaryArtistParts(cleaned.artist).first ?? cleaned.artist
        let titleBase = SongNormalization.removingFeaturedArtistCredit(from: cleaned.title)
            .replacingOccurrences(of: #"\s*[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lead.isEmpty, !titleBase.isEmpty else { return nil }

        let escapedTitle = titleBase.replacingOccurrences(of: "\"", with: "")
        let escapedArtist = lead.replacingOccurrences(of: "\"", with: "")
        var components = URLComponents(string: "https://musicbrainz.org/ws/2/recording")!
        components.queryItems = [
            URLQueryItem(name: "fmt", value: "json"),
            URLQueryItem(name: "limit", value: "5"),
            URLQueryItem(name: "query", value: "recording:\"\(escapedTitle)\" AND artist:\"\(escapedArtist)\"")
        ]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 7
        request.setValue(RecommendationProviderUserAgent.value, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        try await guardrail.waitForPermit()
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            await guardrail.recordFailure()
            throw ArtworkProviderError.unavailable
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw ArtworkProviderError.malformed }
        if http.statusCode == 503 || http.statusCode == 429 {
            await guardrail.tripRateLimit()
            throw ArtworkProviderError.rateLimited
        }
        guard http.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let recordings = obj["recordings"] as? [[String: Any]]
        else {
            await guardrail.recordFailure()
            throw ArtworkProviderError.unavailable
        }
        await guardrail.recordSuccess()

        let aliasSet = Set(artistAliases.map(SongNormalization.text).filter { !$0.isEmpty })
        var best: (score: Double, artist: String, title: String, album: String?, releaseID: String?, releaseGroupID: String?)?
        for rec in recordings {
            let recTitle = rec["title"] as? String ?? ""
            let credits = rec["artist-credit"] as? [[String: Any]] ?? []
            let recArtist = credits.map { credit -> String in
                let name = (credit["name"] as? String) ?? ((credit["artist"] as? [String: Any])?["name"] as? String) ?? ""
                return name + (credit["joinphrase"] as? String ?? "")
            }.joined()
            for release in (rec["releases"] as? [[String: Any]] ?? []).prefix(4) {
                let album = release["title"] as? String
                let rg = release["release-group"] as? [String: Any]
                let secondary = (rg?["secondary-types"] as? [String] ?? []).map { $0.lowercased() }
                let isComp = secondary.contains("compilation")
                guard let score = ArtworkIdentityMatcher.scoreCandidate(
                    query: cleaned,
                    artistAliases: aliasSet,
                    candidateArtist: recArtist,
                    candidateTitle: recTitle,
                    candidateAlbum: album,
                    isCompilationHint: isComp
                ) else { continue }
                let relID = release["id"] as? String
                let rgID = rg?["id"] as? String
                guard relID != nil || rgID != nil else { continue }
                if best == nil || score > best!.score {
                    best = (score, recArtist, recTitle, album, relID, rgID)
                }
            }
        }
        guard let best else { return nil }

        // Probe Cover Art Archive front-250 (prefer release, fall back to release-group).
        let candidates: [(URL, URL)] = [
            best.releaseID.flatMap { id in
                guard let s = URL(string: "https://coverartarchive.org/release/\(id)/front-250"),
                      let l = URL(string: "https://coverartarchive.org/release/\(id)/front-1200") else { return nil }
                return (s, l)
            },
            best.releaseGroupID.flatMap { id in
                guard let s = URL(string: "https://coverartarchive.org/release-group/\(id)/front-250"),
                      let l = URL(string: "https://coverartarchive.org/release-group/\(id)/front-1200") else { return nil }
                return (s, l)
            }
        ].compactMap { $0 }

        for (standard, large) in candidates {
            try Task.checkCancellation()
            var head = URLRequest(url: standard)
            head.httpMethod = "HEAD"
            head.timeoutInterval = 5
            head.setValue(RecommendationProviderUserAgent.value, forHTTPHeaderField: "User-Agent")
            if let (_, resp) = try? await session.data(for: head),
               let h = resp as? HTTPURLResponse,
               (200..<300).contains(h.statusCode)
            {
                return OfficialArtworkMatch(
                    artworkURL: standard,
                    largeArtworkURL: large,
                    provider: .caa,
                    isrc: isrc,
                    matchedArtist: best.artist,
                    matchedTitle: best.title,
                    albumTitle: best.album,
                    score: best.score
                )
            }
        }
        return nil
    }
}

actor PoliteProviderGuard {
    static let itunes = PoliteProviderGuard(interval: 0.35, failureLimit: 3, cooldown: 600)
    static let musicBrainz = PoliteProviderGuard(interval: 1.5, failureLimit: 2, cooldown: 900)

    private let interval: TimeInterval
    private let failureLimit: Int
    private let cooldown: TimeInterval
    private var nextAllowed = Date.distantPast
    private var failures = 0
    private var openUntil = Date.distantPast

    init(interval: TimeInterval, failureLimit: Int, cooldown: TimeInterval) {
        self.interval = interval
        self.failureLimit = failureLimit
        self.cooldown = cooldown
    }

    func allows() -> Bool { Date() >= openUntil }

    func waitForPermit() async throws {
        let now = Date()
        let reserved = max(now, nextAllowed)
        nextAllowed = reserved.addingTimeInterval(interval)
        let delay = reserved.timeIntervalSince(now)
        if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        try Task.checkCancellation()
    }

    func recordSuccess() { failures = 0 }

    func recordFailure() {
        failures += 1
        if failures >= failureLimit {
            openUntil = Date().addingTimeInterval(cooldown)
            failures = 0
        }
    }

    func tripRateLimit() {
        openUntil = Date().addingTimeInterval(cooldown)
        failures = 0
    }
}

// MARK: - Persistent Bounded Metadata Cache (Respects Provider TTLs)

nonisolated struct OfficialArtworkCache: Sendable {
    struct Entry: Codable, Sendable, Equatable {
        var match: OfficialArtworkMatch?
        var at: TimeInterval
        enum CodingKeys: String, CodingKey { case match = "m", at }
    }

    /// 14 days for commercial API URLs (Deezer / iTunes), 30 days for Cover Art Archive, 3 days negative cache.
    static let commercialTTL: TimeInterval = 14 * 86_400
    static let archiveTTL: TimeInterval = 30 * 86_400
    static let negativeTTL: TimeInterval = 3 * 86_400
    static let byteLimit = 2_000_000

    var entries: [String: Entry] = [:]

    func ttl(for entry: Entry) -> TimeInterval {
        guard let provider = entry.match?.provider else { return Self.negativeTTL }
        return provider == .caa ? Self.archiveTTL : Self.commercialTTL
    }

    func isFresh(_ entry: Entry, now: Date) -> Bool {
        now.timeIntervalSince1970 - entry.at < ttl(for: entry)
    }

    func entry(for key: String, now: Date) -> Entry? {
        guard let item = entries[key], isFresh(item, now: now) else { return nil }
        return item
    }

    mutating func store(key: String, match: OfficialArtworkMatch?, now: Date) {
        entries[key] = Entry(match: match, at: now.timeIntervalSince1970)
    }

    mutating func encoded(now: Date) -> Data? {
        entries = entries.filter { isFresh($0.value, now: now) }
        let encoder = JSONEncoder()
        while true {
            guard let data = try? encoder.encode(entries) else { return nil }
            if data.count <= Self.byteLimit { return data }
            let drop = max(entries.count / 10, 1)
            for key in entries.sorted(by: { $0.value.at < $1.value.at }).prefix(drop).map(\.key) {
                entries[key] = nil
            }
        }
    }

    static func load(from data: Data) -> OfficialArtworkCache {
        guard data.count <= byteLimit * 2,
              let decoded = try? JSONDecoder().decode([String: Entry].self, from: data)
        else { return .init() }
        return OfficialArtworkCache(entries: decoded)
    }
}

// MARK: - Bounded Concurrency & Metadata Resolver Actor

actor OfficialArtworkResolver {
    static let shared = OfficialArtworkResolver()

    struct Metrics: Sendable, Equatable {
        var metadataCacheHits = 0
        var negativeCacheHits = 0
        var providerHits: [OfficialArtworkProviderID: Int] = [:]
        var providerMisses = 0
        var deduplicatedRequests = 0
        var isrcFastPathHits = 0
        var cancelledInFlight = 0
        var externallyHarvested = 0
    }

    private struct InFlightEntry {
        let task: Task<OfficialArtworkMatch?, Never>
        var waiters: Set<UUID>
    }

    private let fileURL: URL?
    private let providers: [any OfficialArtworkProviding]
    private let maxNormalConcurrency: Int
    private let isAudioCritical: @Sendable () -> Bool
    private let allowsOptionalWork: @Sendable () -> Bool
    private let allowsOptionalNetwork: @Sendable () -> Bool
    private let aliasLookup: @Sendable (String) async -> [String]
    private let acousticISRCLookup: @Sendable (String) async -> String?
    private let now: @Sendable () -> Date

    private var cache = OfficialArtworkCache()
    private var loaded = false
    private var dirty = false
    private var persistTask: Task<Void, Never>?
    private var inFlight: [String: InFlightEntry] = [:]
    private var activeNormalSlots = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    private(set) var metrics = Metrics()

    init(
        fileURL: URL? = OfficialArtworkResolver.defaultFileURL,
        providers: [any OfficialArtworkProviding] = [
            DeezerArtworkProvider(),
            ITunesArtworkProvider(),
            MusicBrainzCAAArtworkProvider()
        ],
        maxNormalConcurrency: Int = 4,
        isAudioCritical: @escaping @Sendable () -> Bool = { RecommendationPlaybackActivity.isAudioCritical },
        allowsOptionalWork: @escaping @Sendable () -> Bool = { RecommendationResourcePolicy.current.allowsOptionalChannels },
        allowsOptionalNetwork: @escaping @Sendable () -> Bool = { RecommendationNetworkConditions.current.allowsOptionalNetwork },
        aliasLookup: @escaping @Sendable (String) async -> [String] = { name in
            guard let bundle = await RecommendationBundleManager.shared.activeBundle(),
                  let artist = bundle.artist(name: name),
                  !artist.name.isEmpty,
                  SongNormalization.text(artist.name) != SongNormalization.text(name)
            else { return [] }
            return [artist.name]
        },
        acousticISRCLookup: @escaping @Sendable (String) async -> String? = { key in
            await AcousticFeatureService.shared.cachedISRC(for: key)
        },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.fileURL = fileURL
        self.providers = providers
        self.maxNormalConcurrency = max(1, maxNormalConcurrency)
        self.isAudioCritical = isAudioCritical
        self.allowsOptionalWork = allowsOptionalWork
        self.allowsOptionalNetwork = allowsOptionalNetwork
        self.aliasLookup = aliasLookup
        self.acousticISRCLookup = acousticISRCLookup
        self.now = now
    }

    nonisolated static let defaultFileURL: URL? = {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Shaudi/Artwork/official-artwork-cache.json")
    }()

    func warm() {
        guard !loaded else { return }
        loaded = true
        if let fileURL, let data = try? Data(contentsOf: fileURL) {
            cache = .load(from: data)
        }
    }

    func cachedEntry(for key: String) -> OfficialArtworkCache.Entry? {
        warm()
        return cache.entry(for: key, now: now())
    }

    /// Reuses an ISRC discovered during artwork lookup inside AcousticFeatureService with zero extra network calls.
    func cachedISRC(artist: String, title: String) -> String? {
        warm()
        let req = ArtworkLookupRequest(artist: artist, title: title)
        return cache.entry(for: req.canonicalKey, now: now())?.match?.isrc
    }

    /// Feeds a Deezer track search result obtained by AcousticFeatureService into the artwork cache for free.
    func recordExternalDeezerMatch(artist: String, title: String, match: OfficialArtworkMatch) {
        recordExternalDeezerMatches([(artist: artist, title: title, match: match)])
    }

    /// Batch-feeds verified non-compilation Deezer covers discovered during Radio/acoustic responses with zero extra requests.
    func recordExternalDeezerMatches(_ items: [(artist: String, title: String, match: OfficialArtworkMatch)]) {
        guard !items.isEmpty else { return }
        warm()
        let date = now()
        var changed = false
        for item in items {
            guard !ArtworkIdentityMatcher.isCompilationAlbum(item.match.albumTitle) else { continue }
            let req = ArtworkLookupRequest(artist: item.artist, title: item.title, isrc: item.match.isrc)
            guard req.canResolveOfficially else { continue }
            let key = req.canonicalKey
            if let existing = cache.entry(for: key, now: date), let existingMatch = existing.match {
                // Keep existing positive match unless the new one adds a previously missing ISRC.
                if existingMatch.isrc != nil || item.match.isrc == nil { continue }
            }
            cache.store(key: key, match: item.match, now: date)
            metrics.externallyHarvested += 1
            changed = true
        }
        if changed { schedulePersist() }
    }

    func clearCache() {
        cache = .init()
        metrics = Metrics()
        if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
    }

    /// Resolves official artwork metadata for a song, with global deduplication, caller-aware cancellation,
    /// priority lanes, bounded concurrency, negative caching, and playback-critical yielding.
    func resolve(_ request: ArtworkLookupRequest, priority: ArtworkPriority = .normal) async -> OfficialArtworkMatch? {
        warm()
        guard request.canResolveOfficially else { return nil }
        let key = request.canonicalKey

        if let hit = cache.entry(for: key, now: now()) {
            if let match = hit.match {
                metrics.metadataCacheHits += 1
                return match
            } else {
                metrics.negativeCacheHits += 1
                return nil
            }
        }

        let waiterID = UUID()
        let task: Task<OfficialArtworkMatch?, Never>
        if var existing = inFlight[key] {
            metrics.deduplicatedRequests += 1
            existing.waiters.insert(waiterID)
            inFlight[key] = existing
            task = existing.task
        } else {
            let created = Task<OfficialArtworkMatch?, Never>(priority: priority == .critical ? .userInitiated : .utility) {
                await self.performResolution(request, key: key, priority: priority)
            }
            inFlight[key] = InFlightEntry(task: created, waiters: [waiterID])
            task = created
        }

        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { await self.releaseWaiter(for: key, waiterID: waiterID, cancelled: true) }
        }
        releaseWaiter(for: key, waiterID: waiterID, cancelled: false)
        return result
    }

    private func releaseWaiter(for key: String, waiterID: UUID, cancelled: Bool) {
        guard var entry = inFlight[key], entry.waiters.remove(waiterID) != nil else { return }
        if entry.waiters.isEmpty {
            if cancelled {
                entry.task.cancel()
                metrics.cancelledInFlight += 1
            }
            inFlight.removeValue(forKey: key)
        } else {
            inFlight[key] = entry
        }
    }

    private func performResolution(
        _ request: ArtworkLookupRequest,
        key: String,
        priority: ArtworkPriority
    ) async -> OfficialArtworkMatch? {
        // Non-critical resolutions yield while playback is starting, buffering, or seeking,
        // respect constrained/offline networks without tripping provider circuit breakers, and obey bounded concurrency.
        let needsSlot = priority != .critical
        if needsSlot {
            let maxWait: TimeInterval = priority == .high ? 2.0 : 3.0
            guard await waitForPlaybackCalm(maxWait: maxWait) else { return nil }
            guard allowsOptionalWork(), allowsOptionalNetwork() else { return nil }
            guard await acquireNormalSlot() else { return nil }
        }
        defer {
            if needsSlot { releaseNormalSlot() }
        }
        if Task.isCancelled { return nil }

        let cleaned = ArtworkIdentityMatcher.cleanedIdentity(artist: request.artist, title: request.title)
        let acousticKey = SongNormalization.text(cleaned.artist) + "\u{1F}" + SongNormalization.baseTitle(cleaned.title)
        let knownISRC: String?
        if let provided = request.isrc {
            knownISRC = provided
        } else {
            knownISRC = await acousticISRCLookup(acousticKey)
        }
        let aliases = cleaned.artist.isEmpty ? [] : await aliasLookup(cleaned.artist)

        var sawTransientFailure = false
        for provider in providers {
            if Task.isCancelled { return nil }
            if needsSlot, (isAudioCritical() || !allowsOptionalNetwork()) { return nil }
            do {
                if let match = try await provider.resolve(cleaned: cleaned, isrc: knownISRC, artistAliases: aliases) {
                    if knownISRC != nil, provider.id == .deezer, match.score == 100.0 {
                        metrics.isrcFastPathHits += 1
                    }
                    metrics.providerHits[provider.id, default: 0] += 1
                    cache.store(key: key, match: match, now: now())
                    schedulePersist()
                    return match
                }
            } catch is CancellationError {
                return nil
            } catch {
                sawTransientFailure = true
            }
        }

        metrics.providerMisses += 1
        // Negative-cache definitive misses (3 days), never transient network/rate-limit errors.
        if !sawTransientFailure {
            cache.store(key: key, match: nil, now: now())
            schedulePersist()
        }
        return nil
    }

    private func waitForPlaybackCalm(maxWait: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(maxWait)
        while isAudioCritical() {
            if Task.isCancelled || Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return !Task.isCancelled
    }

    private func acquireNormalSlot() async -> Bool {
        if Task.isCancelled { return false }
        if activeNormalSlots < maxNormalConcurrency {
            activeNormalSlots += 1
            return true
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    waiters.append((waiterID, continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelSlotWaiter(waiterID) }
        }
    }

    private func cancelSlotWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(returning: false)
    }

    private func releaseNormalSlot() {
        while !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume(returning: true)
            return
        }
        activeNormalSlots = max(0, activeNormalSlots - 1)
    }

    private func schedulePersist() {
        dirty = true
        guard persistTask == nil else { return }
        persistTask = Task(priority: .background) { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await self?.flushToDisk()
        }
    }

    func flushToDisk() {
        persistTask = nil
        guard dirty, let fileURL, let data = cache.encoded(now: now()) else { return }
        dirty = false
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
        DeviceBackupExclusion.exclude(fileURL)
    }
}

// MARK: - MainActor Image Coordinator & Decoded Tiered Cache

@MainActor
final class OfficialArtworkService {
    static let shared = OfficialArtworkService()

    private let resolver: OfficialArtworkResolver
    private let imageSession: URLSession
    private let decodedCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 32 * 1_024 * 1_024
        return cache
    }()
    private static let maxKeyToURLCacheEntries = 1_000
    private var keyToURLCache: [String: URL] = [:]
    private var keyToURLOrder: [String] = []
    private var inFlightImages: [String: Task<UIImage?, Never>] = [:]
    private var prefetchTasks: [String: Task<Void, Never>] = [:]

    init(resolver: OfficialArtworkResolver = .shared, imageSession: URLSession = OfficialArtworkService.makeImageSession()) {
        self.resolver = resolver
        self.imageSession = imageSession
    }

    nonisolated static func makeImageSession() -> URLSession {
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 4
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 15
        config.waitsForConnectivity = false
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.urlCache = URLCache(
            memoryCapacity: 16 * 1_024 * 1_024,
            diskCapacity: 64 * 1_024 * 1_024,
            diskPath: "ShaudiArtworkURLCache"
        )
        return URLSession(configuration: config)
    }

    /// Rewrites known full-size provider URLs (Deezer 1000px, iTunes 1000px, CAA front-1200) to
    /// lightweight thumbnail variants (~70-90% fewer bytes) when fetching for list rows (max 240 px).
    nonisolated static func thumbnailVariantURL(for url: URL) -> URL {
        let raw = url.absoluteString
        if let host = url.host?.lowercased() {
            if host.contains("dzcdn.net") || host.contains("deezer.com") {
                let smaller = raw
                    .replacingOccurrences(of: "/1000x1000-", with: "/250x250-")
                    .replacingOccurrences(of: "/500x500-", with: "/250x250-")
                if let candidate = URL(string: smaller) { return candidate }
            } else if host.contains("mzstatic.com") {
                let smaller = raw.replacingOccurrences(of: #"\d+x\d+bb"#, with: "300x300bb", options: .regularExpression)
                if let candidate = URL(string: smaller) { return candidate }
            } else if host.contains("coverartarchive.org") {
                let smaller = raw
                    .replacingOccurrences(of: "/front-1200", with: "/front-250")
                    .replacingOccurrences(of: "/front-500", with: "/front-250")
                if let candidate = URL(string: smaller) { return candidate }
            }
        }
        return url
    }

    /// Synchronous zero-latency memory cache lookup so SwiftUI views render on frame 1 with zero flicker.
    /// Reuses an already-decoded `.large` image for `.thumbnail` requests and caches trimmed fallbacks.
    func cachedImage(for request: ArtworkLookupRequest, tier: ArtworkResolutionTier) -> UIImage? {
        if let persisted = request.persistedOfficialURL {
            let target = tier == .thumbnail ? Self.thumbnailVariantURL(for: persisted) : persisted
            if let hit = decodedCache.object(forKey: decodedKey(url: target, tier: tier)) {
                return hit
            }
            if target != persisted, let hit = decodedCache.object(forKey: decodedKey(url: persisted, tier: tier)) {
                return hit
            }
            if tier == .thumbnail, let largeHit = decodedCache.object(forKey: decodedKey(url: persisted, tier: .large)) {
                return largeHit
            }
        }
        if let url = keyToURLCache[cacheMappingKey(request.canonicalKey, tier: tier)],
           let hit = decodedCache.object(forKey: decodedKey(url: url, tier: tier))
        {
            return hit
        }
        if tier == .thumbnail,
           let largeURL = keyToURLCache[cacheMappingKey(request.canonicalKey, tier: .large)],
           let largeHit = decodedCache.object(forKey: decodedKey(url: largeURL, tier: .large))
        {
            return largeHit
        }
        if !request.videoID.isEmpty,
           let fallbackHit = decodedCache.object(forKey: fallbackCacheKey(videoID: request.videoID, tier: tier, trimmed: true))
        {
            return fallbackHit
        }
        return nil
    }

    /// Resolves and decodes official artwork; falls back cleanly to YouTube thumbnail when unavailable.
    func resolveImage(
        for request: ArtworkLookupRequest,
        tier: ArtworkResolutionTier,
        priority: ArtworkPriority = .normal,
        trimFallbackLetterbox: Bool = true
    ) async -> ResolvedArtworkImage? {
        if let hit = cachedImage(for: request, tier: tier) {
            let isFallback = !request.videoID.isEmpty
                && decodedCache.object(forKey: fallbackCacheKey(videoID: request.videoID, tier: tier, trimmed: trimFallbackLetterbox)) === hit
            return ResolvedArtworkImage(image: hit, isOfficial: !isFallback, source: nil, match: nil)
        }

        // 1. If the Track already persisted a verified official cover URL, fetch the tier-appropriate size first.
        if let persistedURL = request.persistedOfficialURL {
            let targetURL = tier == .thumbnail ? Self.thumbnailVariantURL(for: persistedURL) : persistedURL
            if let image = await fetchDecodedImage(url: targetURL, tier: tier) {
                recordURLMapping(targetURL, forKey: cacheMappingKey(request.canonicalKey, tier: tier))
                return ResolvedArtworkImage(image: image, isOfficial: true, source: nil, match: nil)
            }
            if targetURL != persistedURL,
               let image = await fetchDecodedImage(url: persistedURL, tier: tier)
            {
                recordURLMapping(persistedURL, forKey: cacheMappingKey(request.canonicalKey, tier: tier))
                return ResolvedArtworkImage(image: image, isOfficial: true, source: nil, match: nil)
            }
        }

        // 2. Resolve official release via Deezer -> iTunes -> MusicBrainz/CAA (deduplicated & cached).
        if let match = await resolver.resolve(request, priority: priority) {
            if Task.isCancelled { return nil }
            let targetURL = match.url(for: tier)
            if let image = await fetchDecodedImage(url: targetURL, tier: tier) {
                recordURLMapping(targetURL, forKey: cacheMappingKey(request.canonicalKey, tier: tier))
                return ResolvedArtworkImage(image: image, isOfficial: true, source: match.provider, match: match)
            }
            // If preferred tier URL failed, fall back to the alternate tier URL.
            let alternateURL = targetURL == match.artworkURL ? match.largeArtworkURL : match.artworkURL
            if alternateURL != targetURL,
               let image = await fetchDecodedImage(url: alternateURL, tier: tier)
            {
                recordURLMapping(alternateURL, forKey: cacheMappingKey(request.canonicalKey, tier: tier))
                return ResolvedArtworkImage(image: image, isOfficial: true, source: match.provider, match: match)
            }
        }

        if Task.isCancelled { return nil }

        // 3. Final fallback: tier-matched YouTube thumbnail (letterbox-trimmed & cached so scrolls never redo CPU work).
        let fbKey = fallbackCacheKey(videoID: request.videoID, tier: tier, trimmed: trimFallbackLetterbox)
        if !request.videoID.isEmpty, let cachedFallback = decodedCache.object(forKey: fbKey) {
            return ResolvedArtworkImage(image: cachedFallback, isOfficial: false, source: nil, match: nil)
        }
        guard let fallback = await YouTubeArtwork.shared.image(
            videoID: request.videoID,
            fallback: request.fallbackThumbnailURL,
            tier: tier
        ) else {
            return nil
        }
        if Task.isCancelled { return nil }
        let finalImage: UIImage
        if trimFallbackLetterbox {
            finalImage = await Task.detached(priority: .utility) { RadioArtworkLoader.trimLetterbox(fallback) }.value
        } else {
            finalImage = fallback
        }
        if !request.videoID.isEmpty {
            let cost = Int(finalImage.size.width * finalImage.scale * finalImage.size.height * finalImage.scale) * 4
            decodedCache.setObject(finalImage, forKey: fbKey, cost: cost)
        }
        return ResolvedArtworkImage(image: finalImage, isOfficial: false, source: nil, match: nil)
    }

    /// Non-blocking prefetch for currently playing or prepared-next songs.
    /// Skips speculative prefetch in Low Data Mode or offline to preserve cellular bandwidth.
    func prefetch(_ request: ArtworkLookupRequest, tier: ArtworkResolutionTier = .large, priority: ArtworkPriority = .high) {
        guard priority == .critical || RecommendationNetworkConditions.current.allowsOptionalNetwork else { return }
        let key = cacheMappingKey(request.canonicalKey, tier: tier)
        guard cachedImage(for: request, tier: tier) == nil, prefetchTasks[key] == nil else { return }
        prefetchTasks[key] = Task(priority: priority == .critical ? .userInitiated : .utility) { [weak self] in
            defer { self?.prefetchTasks[key] = nil }
            _ = await self?.resolveImage(for: request, tier: tier, priority: priority)
        }
    }

    func cancelPrefetch(for request: ArtworkLookupRequest, tier: ArtworkResolutionTier = .large) {
        let key = cacheMappingKey(request.canonicalKey, tier: tier)
        prefetchTasks[key]?.cancel()
        prefetchTasks[key] = nil
    }

    /// Gradually persists resolved official artwork onto a saved SwiftData Track when it becomes visible or plays.
    func applyResolvedArtwork(_ match: OfficialArtworkMatch, to track: Track) {
        guard track.officialArtworkURL != match.largeArtworkURL
                || track.officialArtworkSource != match.provider.rawValue
                || track.officialArtworkISRC != match.isrc
        else { return }
        track.officialArtworkURL = match.largeArtworkURL
        track.officialArtworkSource = match.provider.rawValue
        if let isrc = match.isrc { track.officialArtworkISRC = isrc }
        track.officialArtworkResolvedAt = Date()
    }

    func clearMemoryCaches() {
        decodedCache.removeAllObjects()
        keyToURLCache.removeAll()
        keyToURLOrder.removeAll()
    }

    private func recordURLMapping(_ url: URL, forKey key: String) {
        if keyToURLCache[key] == nil {
            keyToURLOrder.append(key)
        }
        keyToURLCache[key] = url
        if keyToURLOrder.count > Self.maxKeyToURLCacheEntries {
            let overflow = keyToURLOrder.count - Self.maxKeyToURLCacheEntries
            for evicted in keyToURLOrder.prefix(overflow) {
                keyToURLCache.removeValue(forKey: evicted)
            }
            keyToURLOrder.removeFirst(overflow)
        }
    }

    private func fetchDecodedImage(url: URL, tier: ArtworkResolutionTier) async -> UIImage? {
        let dKey = decodedKey(url: url, tier: tier)
        if let hit = decodedCache.object(forKey: dKey) { return hit }
        let flightKey = dKey as String
        if let existing = inFlightImages[flightKey] { return await existing.value }

        let session = imageSession
        let maxPixels = tier.maxPixelSize
        let task = Task.detached(priority: .utility) { () -> UIImage? in
            var req = URLRequest(url: url)
            req.setValue(RecommendationProviderUserAgent.value, forHTTPHeaderField: "User-Agent")
            await RecommendationPlaybackActivity.waitUntilCalm(unlessCached: [req], in: session.configuration.urlCache)
            do {
                let (data, response) = try await session.data(for: req)
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      data.count > 1_000
                else { return nil }
                return Self.decode(data, maxPixelSize: maxPixels)
            } catch {
                return nil
            }
        }
        inFlightImages[flightKey] = task
        let image = await task.value
        inFlightImages[flightKey] = nil
        if let image {
            let cost = Int(image.size.width * image.scale * image.size.height * image.scale) * 4
            decodedCache.setObject(image, forKey: dKey, cost: cost)
        }
        return image
    }

    nonisolated private static func decode(_ data: Data, maxPixelSize: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
              ] as CFDictionary),
              cgImage.width >= 60, cgImage.height >= 60
        else { return nil }
        return UIImage(cgImage: cgImage)
    }

    private func decodedKey(url: URL, tier: ArtworkResolutionTier) -> NSString {
        "\(tier.rawValue)|\(url.absoluteString)" as NSString
    }

    private func cacheMappingKey(_ canonicalKey: String, tier: ArtworkResolutionTier) -> String {
        "\(tier.rawValue)|\(canonicalKey)"
    }

    private func fallbackCacheKey(videoID: String, tier: ArtworkResolutionTier, trimmed: Bool) -> NSString {
        "fallback|\(tier.rawValue)|\(trimmed ? 1 : 0)|\(videoID)" as NSString
    }
}

// MARK: - Request Convenience Initializers

extension ArtworkLookupRequest {
    init(track: Track) {
        let artist = track.authoritativeRecommendationArtist ?? track.displayArtist
        let title = track.authoritativeRecommendationTitle ?? track.displayTitle
        self.init(
            artist: artist,
            title: title,
            isrc: track.officialArtworkISRC,
            videoID: track.youtubeVideoID,
            fallbackThumbnailURL: track.thumbnailURL,
            persistedOfficialURL: track.officialArtworkURL
        )
    }

    init(playable: PlayableTrack, track: Track? = nil) {
        let artist = track?.authoritativeRecommendationArtist ?? track?.displayArtist ?? playable.channelTitle
        let title = track?.authoritativeRecommendationTitle ?? track?.displayTitle ?? playable.title
        self.init(
            artist: artist,
            title: title,
            isrc: track?.officialArtworkISRC,
            videoID: playable.youtubeVideoID,
            fallbackThumbnailURL: playable.thumbnailURL ?? track?.thumbnailURL,
            persistedOfficialURL: track?.officialArtworkURL
        )
    }

    init(searchResult: YouTubeSearchResult) {
        self.init(
            artist: searchResult.channelTitle,
            title: searchResult.title,
            videoID: searchResult.youtubeVideoID,
            fallbackThumbnailURL: searchResult.thumbnailURL
        )
    }

    init(recommendation: ResolvedRecommendation) {
        self.init(
            artist: recommendation.artist,
            title: recommendation.title,
            videoID: recommendation.youtubeResult.youtubeVideoID,
            fallbackThumbnailURL: recommendation.youtubeResult.thumbnailURL
        )
    }

    init(historyEntry: ListeningHistoryEntry) {
        self.init(
            artist: historyEntry.canonicalArtist.isEmpty ? nil : historyEntry.canonicalArtist,
            title: historyEntry.canonicalTitle.isEmpty ? nil : historyEntry.canonicalTitle,
            videoID: historyEntry.youtubeVideoID,
            fallbackThumbnailURL: historyEntry.artworkURL
        )
    }

    init(seed: RadioSeed) {
        self.init(
            artist: seed.artist,
            title: seed.title,
            videoID: seed.videoID,
            fallbackThumbnailURL: seed.artworkURL
        )
    }

    init(playedSong: RadioPlayedSong) {
        self.init(
            artist: playedSong.artist,
            title: playedSong.title,
            videoID: playedSong.videoID,
            fallbackThumbnailURL: playedSong.artworkURL
        )
    }
}
