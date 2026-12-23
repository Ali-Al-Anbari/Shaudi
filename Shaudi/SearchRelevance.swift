//
//  SearchRelevance.swift
//  Shaudi
//

import Foundation

// Zero-network search filtering and ranking for YouTube search results.
// Uses only metadata already returned by the single YouTube `search.list` (`part=snippet`) call
// plus optional already-loaded local music catalogs (`RecommendationBundle`, `RecommendationGraph`).
//
// Design principles:
//   - Zero additional API calls, zero latency regression (< 1 ms), no automatic replacement searches.
//   - Precision-first deny filtering: only hide clear non-music videos or clean/censored recordings.
//   - Never penalize unreleased, underground, obscure, or naturally non-explicit music for absence
//     from official catalogs or VEVO/Topic channels.
//   - Retain all filtered items with their reason so users (and Search UI) can reveal them instantly
//     without triggering another search.

nonisolated enum SearchFilterReason: String, Codable, Hashable, Sendable {
    case nonMusic
    case cleanVersion
    case longVideo

    var label: String {
        switch self {
        case .longVideo: "Longer than ten minutes"
        case .nonMusic: "Doesn’t look like music"
        case .cleanVersion: "Clean version"
        }
    }
}

nonisolated struct FilteredSearchResult: Identifiable, Hashable, Sendable {
    let result: YouTubeSearchResult
    let reason: SearchFilterReason

    var id: String { result.id }
}

nonisolated struct SearchRelevanceOutcome: Equatable, Sendable {
    let rankedResults: [YouTubeSearchResult]
    let filteredResults: [FilteredSearchResult]

    var hasFilteredResults: Bool { !filteredResults.isEmpty }

    var nonMusicCount: Int {
        filteredResults.reduce(0) { $0 + ($1.reason == .nonMusic ? 1 : 0) }
    }

    var cleanVersionCount: Int {
        filteredResults.reduce(0) { $0 + ($1.reason == .cleanVersion ? 1 : 0) }
    }
}

/// Optional zero-network local catalog hints (read only when already installed/loaded; never triggers I/O installs).
nonisolated struct SearchLocalKnowledge: Sendable {
    var isKnownArtist: @Sendable (String) -> Bool
    var isKnownRecording: @Sendable (String, String) -> Bool

    static let none = SearchLocalKnowledge(
        isKnownArtist: { _ in false },
        isKnownRecording: { _, _ in false }
    )

    static func live() async -> SearchLocalKnowledge {
        let bundle = await RecommendationBundleManager.shared.activeBundle()
        let graph = await RecommendationGraphManager.shared.activeGraph()
        guard bundle != nil || graph != nil else { return .none }
        return SearchLocalKnowledge(
            isKnownArtist: { channel in
                guard let bundle else { return false }
                let cleaned = SongNormalization.vevoArtist(channel) ?? SongNormalization.artist(channel)
                guard cleaned.count >= 2 else { return false }
                return bundle.artist(name: cleaned) != nil
            },
            isKnownRecording: { artist, title in
                guard let graph else { return false }
                let cleanedArtist = SongNormalization.vevoArtist(artist) ?? SongNormalization.artist(artist)
                guard !cleanedArtist.isEmpty, !title.isEmpty else { return false }
                return graph.row(artistNames: [cleanedArtist], title: title) != nil
            }
        )
    }
}

nonisolated enum SearchRelevanceFilter {
    // MARK: Compiled Regex Patterns

    // Clean / censored / radio-edit version markers.
    // Deliberately avoids matching bare "clean" or "radio" song titles (e.g. "Taylor Swift - Clean", "Lana Del Rey - Radio").
    private static let cleanTitleRegex = try! NSRegularExpression(
        pattern: #"(?:[\(\[\{\|]\s*(?:clean(?:\s+(?:version|edit|lyrics?|radio|mix|audio|hq|hd))?|censored(?:\s+version)?|edited(?:\s+version)?|radio\s+(?:edit|version|clean)|kidz\s+bop|family\s+friendly|no\s+swears?|no\s+cursing|bleeped)\s*[\)\]\}\|])|\b(?:clean\s+(?:version|edit|lyrics?|radio\s+edit|mix|audio)|censored\s+(?:version|edit|lyrics?)|edited\s+version|album\s+version\s*\(\s*edited\s*\)|radio\s+edit|clean\s*-\s*lyrics?|lyrics?\s*-\s*clean|kidz\s+bop|no\s+swearing|no\s+cursing)\b"#,
        options: [.caseInsensitive]
    )
    private static let cleanChannelRegex = try! NSRegularExpression(
        pattern: #"\b(?:clean\s+(?:rap|hip\s*hop|music|songs?|edits?|versions?|lyrics?)|kidz\s+bop)\b"#,
        options: [.caseInsensitive]
    )
    private static let cleanDescriptionRegex = try! NSRegularExpression(
        pattern: #"\b(?:clean\s+(?:version|edit|lyrics?|mix)|censored\s+version|edited\s+version|edit\s+songs?\s+into\s+clean|request\s+a\s+song\s+for\s+me\s+to\s+clean|radio\s+edit\s+version|no\s+profanity|family\s+friendly\s+version)\b"#,
        options: [.caseInsensitive]
    )
    private static let queryAllowsCleanRegex = try! NSRegularExpression(
        pattern: #"\b(?:clean|censored|edited|radio\s+edit|kidz\s+bop)\b"#,
        options: [.caseInsensitive]
    )
    private static let queryWantsCleanVersionRegex = try! NSRegularExpression(
        pattern: #"\b(?:clean\s+(?:version|edit|lyrics?)|censored|radio\s+edit|kidz\s+bop)\b"#,
        options: [.caseInsensitive]
    )

    // Non-music patterns (reactions, reviews, interviews, podcasts, tutorials, explainers, gossip/commentary).
    private static let nonMusicTitleRegex = try! NSRegularExpression(
        pattern: #"\b(?:reaction|reacts?\s+to|first\s+time\s+hearing|first\s+listen\s+reaction|album\s+review|track\s+review|song\s+review|music\s+review|\breview\b|explained|line\s+by\s+line|meaning\s+explained|breakdown|sample\s+breakdown|deconstructed|tutorial|how\s+to\s+play|piano\s+lesson|guitar\s+lesson|drum\s+lesson|chords?\s+tutorial|tabs?\s+tutorial|podcast|full\s+episode|interview|talks?\s+about|speaks?\s+on|addresses|documentary|biography|the\s+story\s+of|the\s+rise\s+of|history\s+of|iceberg|tier\s+list|top\s+\d+\s+(?:best|worst|songs?|moments?|facts?)|ranking\s+every|every\s+.+\s+ranked|gameplay|walkthrough|playthrough|unboxing|vlog|behind\s+the\s+scenes|making\s+of|movie\s+clip|official\s+trailer|teaser\s+trailer|ending\s+explained|news\s+update|vocal\s+coach\s+reacts?|producer\s+reacts?|musician\s+reacts?)\b"#,
        options: [.caseInsensitive]
    )
    private static let nonMusicChannelRegex = try! NSRegularExpression(
        pattern: #"\b(?:reacts?|reactions?|reviews?|rankings?|podcast|tv\s+plus|news|interviews?|tutorial|lessons?|tracklib)\b"#,
        options: [.caseInsensitive]
    )
    private static let nonMusicDescriptionRegex = try! NSRegularExpression(
        pattern: #"\b(?:first\s+reaction|react\s+to|full\s+album\s+review|album\s+review|how\s+to\s+play|this\s+episode|full\s+episode|podcast\s+episode|sample\s+breakdown|subscribe\s+for\s+more\s+reactions?|watch\s+.+\s+react\s+to|piano\s+tutorial|guitar\s+tutorial|not\s+personalized\s+advice)\b"#,
        options: [.caseInsensitive]
    )
    private static let gossipHeadlineRegex = try! NSRegularExpression(
        pattern: #"(?:🚨|\b(?:goes\s+berserk|won'?t\s+believe|pay\s+attention|dark\s+past|coming\s+back\s+to\s+haunt|just\s+(?:ai\s+)?cloned|just\s+knelt|just\s+worship|just\s+showed\s+us|creepy\s+and\s+evil|drops\s+\d+(?:nd|rd|th)?\s+nuke|this\s+fight\s+is\s+over|breaking\s+news|caught\s+on\s+camera|what\s+happened\s+to|why\s+.+\s+(?:left|quit|failed|destroyed)|찾는\s*팁)\b)"#,
        options: [.caseInsensitive]
    )
    private static let queryNonMusicIntentRegex = try! NSRegularExpression(
        pattern: #"\b(?:reaction|reacts?|review|interview|podcast|tutorial|lesson|how\s+to\s+play|explained|breakdown|documentary|behind\s+the\s+scenes|making\s+of)\b"#,
        options: [.caseInsensitive]
    )

    // Positive music authenticity & ranking cues.
    private static let topicChannelRegex = try! NSRegularExpression(pattern: #"\s*-\s*Topic$"#, options: [.caseInsensitive])
    private static let vevoChannelRegex = try! NSRegularExpression(pattern: #"VEVO$"#, options: [.caseInsensitive])
    private static let providedDescRegex = try! NSRegularExpression(
        pattern: #"(?:Provided to YouTube by|Auto-generated by YouTube)"#,
        options: [.caseInsensitive]
    )
    private static let officialAudioRegex = try! NSRegularExpression(
        pattern: #"[\(\[]\s*(?:official\s+)?audio\s*[\)\]]|\bofficial\s+audio\b"#,
        options: [.caseInsensitive]
    )
    private static let officialVideoRegex = try! NSRegularExpression(
        pattern: #"[\(\[]\s*official\s+(?:music\s+)?video\s*[\)\]]|\bofficial\s+(?:music\s+)?video\b|\bvisualizer\b"#,
        options: [.caseInsensitive]
    )
    private static let explicitMarkerRegex = try! NSRegularExpression(
        pattern: #"[\(\[]\s*(?:explicit(?:\s+version)?|dirty(?:\s+version)?|uncensored)\s*[\)\]]|\bexplicit\s+version\b"#,
        options: [.caseInsensitive]
    )
    private static let lyricReuploadRegex = try! NSRegularExpression(
        pattern: #"(?:[\(\[]\s*lyrics?\s*[\)\]]|\blyrics?\s+video\b|\bsub(?:titulada)?\s*(?:en\s+)?español\b|\blirik\b|\btraduci|\bthaisub\b|\bمترجمة\b|\bçeviri\b|\b가사\s*해석\b|\btransliteration\b)"#,
        options: [.caseInsensitive]
    )
    private static let derivativeRegex = try! NSRegularExpression(
        pattern: #"\b(?:slowed(?:\s*\+?\s*reverb|\s+and\s+reverb)?|sped\s+up|nightcore|hardstyle|8d\s+audio|karaoke|instrumental\s+cover|cover\s+by|piano\s+cover|mashup|perfect\s+transition|remake)\b"#,
        options: [.caseInsensitive]
    )
    private static let liveVersionRegex = try! NSRegularExpression(
        pattern: #"\b(?:live\s+(?:at|on|from|in)|mtv\s+unplugged|unplugged|concert|halftime\s+show|oscars|lollapalooza|multicam|pro\s+shot|acl|performing)\b"#,
        options: [.caseInsensitive]
    )
    private static let acousticVersionRegex = try! NSRegularExpression(
        pattern: #"\b(?:acoustic|stripped|instrumental|acapella|a\s+cappella)\b"#,
        options: [.caseInsensitive]
    )
    private static let remixVersionRegex = try! NSRegularExpression(
        pattern: #"\b(?:remix|extended\s+edit|club\s+mix|dub\s+mix)\b"#,
        options: [.caseInsensitive]
    )
    private static let snippetRegex = try! NSRegularExpression(
        pattern: #"\b(?:snippet|preview|teaser)\b"#,
        options: [.caseInsensitive]
    )
    private static let unreleasedRegex = try! NSRegularExpression(
        pattern: #"\b(?:unreleased|leak(?:ed)?|demo|vault|og\s+version)\b"#,
        options: [.caseInsensitive]
    )

    /// Longer than this is never a song to search for.
    static let maximumSongDuration: TimeInterval = 600

    // MARK: Filter & Rank Entry Point

    static func process(
        query: String,
        results: [YouTubeSearchResult],
        knowledge: SearchLocalKnowledge = .none
    ) -> SearchRelevanceOutcome {
        guard !results.isEmpty else {
            return SearchRelevanceOutcome(rankedResults: [], filteredResults: [])
        }

        let queryNorm = SongNormalization.text(query)
        let queryTokens = queryNorm.split(separator: " ").map(String.init).filter { $0.count >= 2 }

        // Intent flags: honor explicit user queries so we never filter what the user explicitly asked for.
        let queryAllowsClean = matches(queryAllowsCleanRegex, in: queryNorm)
        let queryWantsCleanVersion = queryAllowsClean && (
            matches(queryWantsCleanVersionRegex, in: queryNorm)
            || (queryTokens.count >= 3 && queryTokens.last == "clean")
        )
        let queryAllowsNonMusic = matches(queryNonMusicIntentRegex, in: query)
        let queryWantsLive = matches(liveVersionRegex, in: query)
        let queryWantsAcoustic = matches(acousticVersionRegex, in: query)
        let queryWantsRemix = matches(remixVersionRegex, in: query)
        let queryWantsDerivative = matches(derivativeRegex, in: query)
        let queryWantsSnippet = matches(snippetRegex, in: query)
        let queryWantsUnreleased = matches(unreleasedRegex, in: query)

        var scoredKept: [(result: YouTubeSearchResult, score: Double, originalIndex: Int)] = []
        scoredKept.reserveCapacity(results.count)
        var filtered: [FilteredSearchResult] = []

        for (index, item) in results.enumerated() {
            // Anything over ten minutes is a mix, a full album or a stream, whatever the query or classification.
            if let duration = item.duration, duration > maximumSongDuration {
                filtered.append(FilteredSearchResult(result: item, reason: .longVideo))
                continue
            }
            let title = item.title
            let channel = item.channelTitle
            let desc = item.snippetDescription ?? ""

            let isTopic = matches(topicChannelRegex, in: channel) || (!desc.isEmpty && matches(providedDescRegex, in: desc))
            let isVevo = matches(vevoChannelRegex, in: channel)
            let isKnownArtist = knowledge.isKnownArtist(channel)

            let (candidateArtist, candidateTitle) = splitArtistAndTitle(channel: channel, title: title)
            let isKnownRecording = knowledge.isKnownRecording(candidateArtist, candidateTitle)

            // 1. Clean / censored version check.
            let hasCleanMarker = matches(cleanTitleRegex, in: title)
                || matches(cleanChannelRegex, in: channel)
                || (!desc.isEmpty && matches(cleanDescriptionRegex, in: desc))
            let filterAsClean = hasCleanMarker && !queryAllowsClean

            // 2. Non-music check (never filters official - Topic or VEVO music tracks).
            var filterAsNonMusic = false
            if !queryAllowsNonMusic, !isTopic, !isVevo {
                if item.isLiveBroadcast {
                    filterAsNonMusic = true
                } else if matches(nonMusicTitleRegex, in: title) {
                    filterAsNonMusic = true
                } else if matches(gossipHeadlineRegex, in: title), !isKnownArtist {
                    filterAsNonMusic = true
                } else if !desc.isEmpty, matches(nonMusicDescriptionRegex, in: desc), !isKnownArtist, !isKnownRecording {
                    filterAsNonMusic = true
                } else if matches(nonMusicChannelRegex, in: channel),
                          !isKnownArtist,
                          !matches(officialAudioRegex, in: title),
                          !matches(officialVideoRegex, in: title),
                          !title.contains(" - ") {
                    filterAsNonMusic = true
                }
            }

            if filterAsNonMusic {
                filtered.append(FilteredSearchResult(result: item, reason: .nonMusic))
                continue
            }
            if filterAsClean {
                filtered.append(FilteredSearchResult(result: item, reason: .cleanVersion))
                continue
            }

            // 3. Ranking score: YouTube relevance prior + query match + authentic song boosts.
            //    Unreleased / underground / obscure uploads receive ZERO penalty for missing official signals.
            var score = max(0.0, 15.0 - Double(index) * 0.85)

            let combinedNorm = SongNormalization.text("\(title) \(channel)")
            if !queryTokens.isEmpty {
                // A word that is not there exactly may still be a typo of one that is; that earns part of the credit.
                // This only orders results already fetched: the request is never changed or repeated.
                var combinedField: PreparedField?
                let hitCount = queryTokens.reduce(0.0) { sum, token in
                    if combinedNorm.contains(token) { return sum + 1 }
                    combinedField = combinedField ?? PreparedField(combinedNorm)
                    return sum + SearchMatcher.partialCredit(PreparedQuery(token), in: combinedField!)
                }
                score += 18.0 * (hitCount / Double(queryTokens.count))
            }

            if isTopic {
                score += 20.0
            } else if isVevo {
                score += 18.0
            } else if isKnownArtist {
                score += 16.0
            }

            if isKnownRecording {
                score += 8.0
            }
            if matches(officialAudioRegex, in: title) {
                score += 12.0
            } else if matches(officialVideoRegex, in: title) {
                score += 7.0
            }
            if matches(explicitMarkerRegex, in: title) {
                score += 6.0
            }

            if queryWantsCleanVersion && (hasCleanMarker || SongNormalization.text(title).contains("clean")) {
                score += 24.0
            }
            if queryWantsUnreleased && matches(unreleasedRegex, in: title) {
                score += 10.0
            }

            // Soft demotions (kept visible in results, ranked below authentic studio matches).
            if matches(lyricReuploadRegex, in: title), !isTopic, !isVevo, !isKnownArtist {
                score -= 10.0
            }
            if matches(derivativeRegex, in: title), !queryWantsDerivative {
                score -= 14.0
            }
            if matches(liveVersionRegex, in: title), !queryWantsLive {
                score -= 9.0
            }
            if matches(acousticVersionRegex, in: title), !queryWantsAcoustic {
                score -= 10.0
            }
            if matches(remixVersionRegex, in: title), !queryWantsRemix {
                score -= 8.0
            }
            if matches(snippetRegex, in: title), !queryWantsSnippet {
                score -= 8.0
            }

            scoredKept.append((item, score, index))
        }

        scoredKept.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.originalIndex < rhs.originalIndex
        }

        return SearchRelevanceOutcome(
            rankedResults: scoredKept.map(\.result),
            filteredResults: filtered
        )
    }

    private static func matches(_ regex: NSRegularExpression, in text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    private static func splitArtistAndTitle(channel: String, title: String) -> (String, String) {
        if let sep = title.range(of: #"\s[-–—]\s"#, options: .regularExpression) {
            let left = String(title[..<sep.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let right = String(title[sep.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !left.isEmpty, !right.isEmpty {
                return (left, right)
            }
        }
        return (channel, title)
    }
}
