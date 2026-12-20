//
//  LyricsParsingAndMatching.swift
//  Shaudi
//
//  Parsers for LRCLIB YAML `lyricsfile` (word-level), standard/enhanced LRC, and YouTube `fmt=json3` captions,
//  plus Arabic orthographic normalization, RTL detection, and strict recording matching.
//

import Foundation

// MARK: - Arabic Normalization & Script Detection

nonisolated enum LyricsTextNormalizer {
    private static let arabicDiacriticsAndTatweel = CharacterSet(
        charactersIn: ("\u{064B}"..."\u{065F}")
    ).union(CharacterSet(charactersIn: "\u{0670}\u{0640}"))

    /// True if the string contains any Arabic script scalar (`U+0600...U+06FF`, Presentation Forms).
    static func containsArabic(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            if isArabicScalar(scalar) { return true }
        }
        return false
    }

    /// True when RTL characters (Arabic/Hebrew/Syriac/Thaana) make up at least 35% of alphabetic characters
    /// in the line, supporting accurate per-line RTL alignment in bilingual Arabic+English songs.
    static func isRTLDominant(_ text: String) -> Bool {
        var rtlCount = 0
        var ltrCount = 0
        for scalar in text.unicodeScalars {
            if isRTLScalar(scalar) {
                rtlCount += 1
            } else if CharacterSet.letters.contains(scalar) {
                ltrCount += 1
            }
        }
        let total = rtlCount + ltrCount
        guard total > 0 else { return false }
        return Double(rtlCount) / Double(total) >= 0.35
    }

    /// Normalizes Arabic orthographic variations (strip tashkeel/tatweel, unify Alef variants, Teh Marbuta, Alef Maksura)
    /// while preserving non-Arabic scripts intact.
    static func normalizeArabic(_ text: String) -> String {
        var output = String.UnicodeScalarView()
        output.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.unicodeScalars {
            if arabicDiacriticsAndTatweel.contains(scalar) { continue }
            switch scalar {
            case "\u{0622}", "\u{0623}", "\u{0625}", "\u{0671}": // آ أ إ ٱ -> ا
                output.append("\u{0627}")
            case "\u{0649}": // ى -> ي
                output.append("\u{064A}")
            case "\u{0629}": // ة -> ه
                output.append("\u{0647}")
            case "\u{0624}": // ؤ -> و
                output.append("\u{0648}")
            case "\u{0626}": // ئ -> ي
                output.append("\u{064A}")
            default:
                output.append(scalar)
            }
        }
        return String(output)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Language-aware token set for strict candidate matching (preserves Arabic, CJK, Hangul, Latin).
    static func matchTokens(_ text: String) -> Set<String> {
        let folded = normalizeArabic(text)
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .lowercased()
        let cleaned = folded.replacingOccurrences(
            of: #"[\(\[\{][^\)\]\}]*[\)\]\}]"#,
            with: " ",
            options: .regularExpression
        )
        let tokens = cleaned
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        return Set(tokens)
    }

    static func tokenOverlap(_ lhs: String, _ rhs: String) -> Double {
        let a = matchTokens(lhs)
        let b = matchTokens(rhs)
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        let shared = a.intersection(b).count
        let dice = Double(2 * shared) / Double(a.count + b.count)
        let subset = Double(shared) / Double(min(a.count, b.count))
        return max(dice, subset * 0.92)
    }

    static func isDocumentRTL(_ lines: [LyricsLine]) -> Bool {
        let nonEmpty = lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !nonEmpty.isEmpty else { return false }
        let rtlCount = nonEmpty.filter(\.isRTL).count
        return Double(rtlCount) / Double(nonEmpty.count) >= 0.45
    }

    private static func isArabicScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x0600...0x06FF, 0x0750...0x077F, 0x08A0...0x08FF, 0xFB50...0xFDFF, 0xFE70...0xFEFF:
            return true
        default:
            return false
        }
    }

    private static func isRTLScalar(_ scalar: UnicodeScalar) -> Bool {
        if isArabicScalar(scalar) { return true }
        return (0x0590...0x05FF).contains(scalar.value) // Hebrew
    }
}

// MARK: - Strict Candidate Recording Matcher

nonisolated enum LyricsCandidateMatcher {
    struct Candidate: Sendable {
        let artist: String
        let title: String
        let album: String?
        let duration: TimeInterval?
        let syncKind: LyricsSyncKind
        let isInstrumental: Bool
        let isCensored: Bool
    }

    struct MatchDecision: Sendable, Equatable {
        let score: Double
        let isStudioFallbackForAlternateVersion: Bool
        let durationDelta: TimeInterval?
    }

    private static let censoredMarkerPattern = #"(?i)\b(clean|censored|radio\s*edit|edited|kidz\s*bop)\b"#
    private static let karaokeOrCoverPattern = #"(?i)\b(karaoke|tribute|instrumental\s*version|made\s*famous|piano\s*cover|lullaby|8-bit|ringtone|sped\s*up|slowed|reverb|nightcore|parody)\b"#

    /// Evaluates whether a candidate lyrics record genuinely identifies the requested recording.
    /// Returns `nil` when uncertain so Shaudi prioritizes accuracy over false matches.
    static func evaluate(
        queryArtist: String,
        queryTitle: String,
        queryDuration: TimeInterval?,
        queryFlags: Set<ArtworkIdentityMatcher.VersionFlag>,
        alternateQueryArtist: String? = nil,
        alternateQueryTitle: String? = nil,
        candidate: Candidate,
        allowRelaxedMVDuration: Bool = false
    ) -> MatchDecision? {
        // Never match karaoke, parody, sped-up, or cover versions unless explicitly requested.
        let queryCombined = "\(queryArtist) \(queryTitle)"
        let candCombined = "\(candidate.artist) \(candidate.title) \(candidate.album ?? "")"
        if candCombined.range(of: karaokeOrCoverPattern, options: .regularExpression) != nil,
           queryCombined.range(of: karaokeOrCoverPattern, options: .regularExpression) == nil {
            return nil
        }

        // Strict version flag check: distinguish studio, live, remix, acoustic, derivative.
        let candFlags = ArtworkIdentityMatcher.versionFlags(of: candidate.title)
        let strictFlags: Set<ArtworkIdentityMatcher.VersionFlag> = [.live, .remix, .acoustic, .derivative]
        let qStrict = queryFlags.intersection(strictFlags)
        let cStrict = candFlags.intersection(strictFlags)

        var studioFallback = false
        if qStrict != cStrict {
            // Reject studio query matching live/remix/acoustic/derivative lyrics.
            if qStrict.isEmpty && !cStrict.isEmpty {
                return nil
            }
            // Reject conflicting non-studio versions (e.g., live vs remix).
            if !qStrict.isEmpty && !cStrict.isEmpty {
                return nil
            }
            // Live/acoustic query falling back to studio lyrics: allow ONLY plain lyrics (never misaligned studio sync)
            // unless durations closely match within 6s.
            if !qStrict.isEmpty && cStrict.isEmpty {
                if candidate.syncKind.isSynced {
                    if let qd = queryDuration, let cd = candidate.duration, abs(qd - cd) <= 6.0 {
                        studioFallback = true
                    } else {
                        return nil
                    }
                } else {
                    studioFallback = true
                }
            }
        }

        // Reject clean/radio-edit lyrics unless explicitly requested.
        let queryWantsClean = queryCombined.range(of: censoredMarkerPattern, options: .regularExpression) != nil
        let candLooksClean = candidate.isCensored
            || candidate.title.range(of: censoredMarkerPattern, options: .regularExpression) != nil

        // Evaluate title and artist similarity against primary AND optional canonical cross-script query.
        let primaryTitleScore = bestTitleSimilarity(queryTitle, candidate.title)
        let altTitleScore = alternateQueryTitle.map { bestTitleSimilarity($0, candidate.title) } ?? 0
        let titleScore = max(primaryTitleScore, altTitleScore)

        let primaryArtistScore = bestArtistSimilarity(queryArtist, candidate.artist)
        let altArtistScore = alternateQueryArtist.map { bestArtistSimilarity($0, candidate.artist) } ?? 0
        let artistScore = max(primaryArtistScore, altArtistScore)

        // Strict identity thresholds.
        if !queryArtist.isEmpty {
            // Allow mixed-script entries where title is exact (>= 0.90) and candidate artist contains title/artist cues,
            // otherwise enforce strong match on BOTH artist and title.
            if titleScore < 0.72 { return nil }
            if artistScore < 0.55 {
                // Only permit cross-script artist mismatch if canonical alternate artist wasn't provided AND
                // title is a very strong multi-token exact match with close duration.
                let titleTokens = LyricsTextNormalizer.matchTokens(queryTitle)
                let closeDuration = (queryDuration != nil && candidate.duration != nil)
                    ? abs(queryDuration! - candidate.duration!) <= 5.0 : false
                guard titleScore >= 0.92, titleTokens.count >= 2, closeDuration,
                      LyricsTextNormalizer.containsArabic(queryArtist) != LyricsTextNormalizer.containsArabic(candidate.artist)
                else { return nil }
            }
        } else {
            // No artist available: require near-exact multi-word title + duration verification.
            guard titleScore >= 0.90 else { return nil }
        }

        // Duration gating.
        var durationDelta: TimeInterval? = nil
        if let qd = queryDuration, let cd = candidate.duration, qd > 10, cd > 10 {
            let delta = abs(qd - cd)
            durationDelta = delta
            // Long classical/Arabic epics (e.g., Umm Kulthum 45-60 min) need percentage tolerance.
            let maxAllowed: TimeInterval
            if qd >= 600 {
                maxAllowed = max(60, qd * 0.15)
            } else if allowRelaxedMVDuration {
                // Official MVs often have intros/outros/skits (video longer than studio recording).
                // Only allow large positive video-minus-studio delta; never match a studio song much longer than the video.
                if qd >= cd {
                    maxAllowed = 95
                } else {
                    maxAllowed = 15
                }
            } else {
                maxAllowed = 20
            }
            if delta > maxAllowed {
                return nil
            }
        }

        // Composite ranking score: identity + sync fidelity + duration closeness - clean penalty.
        var score = titleScore * 50.0 + artistScore * 40.0
        switch candidate.syncKind {
        case .wordSynced: score += 16.0
        case .lineSynced: score += 10.0
        case .plain: score += 3.0
        case .instrumental: score += 12.0
        }
        if let delta = durationDelta {
            score -= min(18.0, delta * 0.35)
        }
        if candLooksClean && !queryWantsClean {
            score -= 14.0
        }
        if studioFallback {
            score -= 8.0
        }
        // Prefer lyrics matching the user's requested script slightly when both Arabic & transliterated exist.
        if LyricsTextNormalizer.containsArabic(queryTitle) && LyricsTextNormalizer.containsArabic(candidate.title) {
            score += 3.0
        }

        return MatchDecision(
            score: score,
            isStudioFallbackForAlternateVersion: studioFallback,
            durationDelta: durationDelta
        )
    }

    static func looksCensoredLyricsText(_ text: String) -> Bool {
        text.range(of: #"(?i)\b(?:f\*+k|f\*+ing|sh\*+t|b\*+ch|n\*+ga|a\*+hole)\b"#, options: .regularExpression) != nil
    }

    private static func bestTitleSimilarity(_ query: String, _ candidate: String) -> Double {
        let qClean = ArtworkIdentityMatcher.baseTitleForMatching(query)
        let cClean = ArtworkIdentityMatcher.baseTitleForMatching(candidate)
        let base = max(
            LyricsTextNormalizer.tokenOverlap(query, candidate),
            LyricsTextNormalizer.tokenOverlap(qClean, cClean)
        )
        // Handle dual-script YouTube titles stored in LRCLIB like "Sherine - Masha'er | شيرين - مشاعر"
        if candidate.contains("|") || candidate.contains(" - ") {
            let parts = candidate.components(separatedBy: CharacterSet(charactersIn: "|"))
                .flatMap { $0.components(separatedBy: " - ") }
            let partBest = parts.map { LyricsTextNormalizer.tokenOverlap(query, $0) }.max() ?? 0
            return max(base, partBest)
        }
        return base
    }

    private static func bestArtistSimilarity(_ query: String, _ candidate: String) -> Double {
        let base = LyricsTextNormalizer.tokenOverlap(query, candidate)
        let qParts = ArtworkIdentityMatcher.primaryArtistParts(query)
        let cParts = ArtworkIdentityMatcher.primaryArtistParts(candidate)
        var best = base
        for qp in qParts {
            for cp in cParts {
                best = max(best, LyricsTextNormalizer.tokenOverlap(qp, cp))
            }
        }
        return best
    }
}

// MARK: - Parsers (LRCLIB YAML lyricsfile, LRC/ELRC, YouTube json3 Captions)

nonisolated enum LyricsParser {
    struct ParsedLyrics: Equatable, Sendable {
        let syncKind: LyricsSyncKind
        let lines: [LyricsLine]
        let languageCode: String?
        let lrcOffsetSeconds: TimeInterval
        let isRTL: Bool
    }

    // MARK: 1. LRCLIB YAML `lyricsfile` Parser (Word-Level & Line-Level)

    /// Parses LRCLIB's YAML 1.0 `lyricsfile` format (including single/double-quoted YAML strings,
    /// doubled-quote `''` escapes, omitted word `end_ms`, and trailing whitespace inside word tokens).
    static func parseLRCLIBLyricsfile(_ yaml: String) -> ParsedLyrics? {
        let rawLines = yaml.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard !rawLines.isEmpty else { return nil }

        struct BuilderWord {
            var rawText: String = ""
            var startMs: Double? = nil
            var endMs: Double? = nil
        }
        struct BuilderLine {
            var text: String = ""
            var startMs: Double? = nil
            var endMs: Double? = nil
            var words: [BuilderWord] = []
        }

        enum Section { case root, metadata, lines }
        var section: Section = .root
        var inWords = false
        var language: String? = nil
        var isInstrumental = false
        var builders: [BuilderLine] = []

        func applyLineField(key: String, value: String, to line: inout BuilderLine) {
            switch key {
            case "text": line.text = unquoteYAMLScalar(value)
            case "start_ms": line.startMs = Double(unquoteYAMLScalar(value))
            case "end_ms": line.endMs = Double(unquoteYAMLScalar(value))
            default: break
            }
        }

        func applyWordField(key: String, value: String, to word: inout BuilderWord) {
            switch key {
            case "text": word.rawText = unquoteYAMLScalar(value)
            case "start_ms": word.startMs = Double(unquoteYAMLScalar(value))
            case "end_ms": word.endMs = Double(unquoteYAMLScalar(value))
            default: break
            }
        }

        func flushWord(_ w: BuilderWord, into line: inout BuilderLine) {
            guard !w.rawText.isEmpty || w.startMs != nil else { return }
            line.words.append(w)
        }

        var currentLine: BuilderLine? = nil
        var currentWord: BuilderWord? = nil

        func finalizeCurrentLine() {
            if var line = currentLine {
                if let word = currentWord {
                    flushWord(word, into: &line)
                    currentWord = nil
                }
                builders.append(line)
                currentLine = nil
            }
            inWords = false
        }

        for sub in rawLines {
            let lineStr = String(sub)
            let trimmed = lineStr.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }

            let indent = lineStr.prefix(while: { $0 == " " }).count

            if indent == 0 {
                if trimmed == "metadata:" {
                    finalizeCurrentLine()
                    section = .metadata
                    continue
                } else if trimmed == "lines:" {
                    finalizeCurrentLine()
                    section = .lines
                    continue
                } else if trimmed.hasPrefix("- ") && section == .lines {
                    // Start of a new line item at indent 0 (`- text: ...`)
                    finalizeCurrentLine()
                    var b = BuilderLine()
                    let remainder = String(trimmed.dropFirst(2))
                    if let (k, v) = parseYAMLKeyValue(remainder) {
                        applyLineField(key: k, value: v, to: &b)
                    }
                    currentLine = b
                    continue
                } else {
                    if section == .lines { finalizeCurrentLine() }
                    section = .root
                    continue
                }
            }

            switch section {
            case .root:
                continue
            case .metadata:
                if let (k, v) = parseYAMLKeyValue(trimmed) {
                    if k == "language" {
                        let unquoted = unquoteYAMLScalar(v)
                        if !unquoted.isEmpty { language = unquoted }
                    } else if k == "instrumental" {
                        isInstrumental = (unquoteYAMLScalar(v).lowercased() == "true")
                    }
                }
            case .lines:
                if trimmed == "words:" {
                    inWords = true
                    continue
                }
                if trimmed.hasPrefix("- ") {
                    let remainder = String(trimmed.dropFirst(2))
                    if inWords && indent >= 2 {
                        // New word inside current line
                        if var line = currentLine, let word = currentWord {
                            flushWord(word, into: &line)
                            currentLine = line
                        }
                        var w = BuilderWord()
                        if let (k, v) = parseYAMLKeyValue(remainder) {
                            applyWordField(key: k, value: v, to: &w)
                        }
                        currentWord = w
                    } else {
                        // Indented new line entry
                        finalizeCurrentLine()
                        var b = BuilderLine()
                        if let (k, v) = parseYAMLKeyValue(remainder) {
                            applyLineField(key: k, value: v, to: &b)
                        }
                        currentLine = b
                    }
                } else if let (k, v) = parseYAMLKeyValue(trimmed) {
                    if inWords, var w = currentWord, indent >= 4 {
                        applyWordField(key: k, value: v, to: &w)
                        currentWord = w
                    } else if var line = currentLine {
                        inWords = false
                        applyLineField(key: k, value: v, to: &line)
                        currentLine = line
                    }
                }
            }
        }
        finalizeCurrentLine()

        if isInstrumental && builders.isEmpty {
            return ParsedLyrics(syncKind: .instrumental, lines: [], languageCode: language, lrcOffsetSeconds: 0, isRTL: false)
        }
        guard !builders.isEmpty else { return nil }

        // Materialize LyricsLine and infer missing word/line end times monotonically.
        var outputLines: [LyricsLine] = []
        outputLines.reserveCapacity(builders.count)
        var anyWordSynced = false
        var anyLineSynced = false

        for (index, builder) in builders.enumerated() {
            let lineStart = builder.startMs.map { $0 / 1000.0 }
            let nextLineStart: TimeInterval? = (index + 1 < builders.count) ? builders[index + 1].startMs.map { $0 / 1000.0 } : nil
            let lineEnd: TimeInterval?
            if let explicitEnd = builder.endMs {
                lineEnd = explicitEnd / 1000.0
            } else if let nextLineStart, let lineStart, nextLineStart >= lineStart {
                lineEnd = nextLineStart
            } else if let lineStart {
                lineEnd = lineStart + 4.0
            } else {
                lineEnd = nil
            }
            if lineStart != nil { anyLineSynced = true }

            var parsedWords: [LyricsWord] = []
            if !builder.words.isEmpty {
                let validWords = builder.words.filter { $0.startMs != nil }
                if !validWords.isEmpty {
                    anyWordSynced = true
                    for (wIdx, w) in validWords.enumerated() {
                        let wStart = (w.startMs ?? 0) / 1000.0
                        let wEnd: TimeInterval
                        if let explicitWEnd = w.endMs {
                            wEnd = explicitWEnd / 1000.0
                        } else if wIdx + 1 < validWords.count, let nextWStart = validWords[wIdx + 1].startMs {
                            wEnd = nextWStart / 1000.0
                        } else if let lineEnd, lineEnd >= wStart {
                            wEnd = lineEnd
                        } else {
                            wEnd = wStart + 0.45
                        }
                        let (core, trailing) = splitTrailingWhitespace(w.rawText)
                        if core.isEmpty && trailing.isEmpty { continue }
                        parsedWords.append(
                            LyricsWord(
                                id: parsedWords.count,
                                text: core,
                                trailingWhitespace: trailing,
                                startTime: wStart,
                                endTime: wEnd
                            )
                        )
                    }
                }
            }

            let resolvedText: String
            if !builder.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                resolvedText = builder.text.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                resolvedText = parsedWords.map { $0.text + $0.trailingWhitespace }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !resolvedText.isEmpty else { continue }

            outputLines.append(
                LyricsLine(
                    id: outputLines.count,
                    text: resolvedText,
                    startTime: lineStart ?? parsedWords.first?.startTime,
                    endTime: lineEnd ?? parsedWords.last?.endTime,
                    words: parsedWords,
                    isRTL: LyricsTextNormalizer.isRTLDominant(resolvedText)
                )
            )
        }

        guard !outputLines.isEmpty else { return nil }
        let kind: LyricsSyncKind = anyWordSynced ? .wordSynced : (anyLineSynced ? .lineSynced : .plain)
        return ParsedLyrics(
            syncKind: kind,
            lines: outputLines,
            languageCode: language,
            lrcOffsetSeconds: 0,
            isRTL: LyricsTextNormalizer.isDocumentRTL(outputLines)
        )
    }

    // MARK: 2. Standard & Enhanced LRC Parser

    /// Parses standard LRC (`[mm:ss.xx]`, multi-timestamp repeated choruses `[00:12.00][01:45.00]Text`,
    /// `[offset:+/-ms]`) and Enhanced LRC inline word timestamps (`<mm:ss.xx>word`).
    static func parseLRC(_ lrc: String) -> ParsedLyrics? {
        let rawLines = lrc.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard !rawLines.isEmpty else { return nil }

        var lrcOffsetSeconds: TimeInterval = 0
        var entries: [(time: TimeInterval, rawText: String)] = []

        let tagRegex = try? NSRegularExpression(pattern: #"\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]"#)
        let offsetRegex = try? NSRegularExpression(pattern: #"(?i)^\[offset:\s*([+-]?\d+)\s*\]$"#)

        for sub in rawLines {
            let line = String(sub).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }

            let nsLine = line as NSString
            if let offsetMatch = offsetRegex?.firstMatch(in: line, range: NSRange(location: 0, length: nsLine.length)),
               offsetMatch.numberOfRanges >= 2 {
                let rawMs = Double(nsLine.substring(with: offsetMatch.range(at: 1))) ?? 0
                // Standard LRC `[offset:+500]` means shift timestamps earlier by 500ms -> matches our +offset convention!
                lrcOffsetSeconds = rawMs / 1000.0
                continue
            }

            guard let matches = tagRegex?.matches(in: line, range: NSRange(location: 0, length: nsLine.length)),
                  !matches.isEmpty else {
                continue
            }

            // Extract text after the last timestamp tag on this line.
            let lastMatchEnd = matches.last!.range.location + matches.last!.range.length
            let textPart = nsLine.substring(from: lastMatchEnd).trimmingCharacters(in: .whitespaces)
            guard !textPart.isEmpty else { continue }

            for match in matches {
                let mins = Double(nsLine.substring(with: match.range(at: 1))) ?? 0
                let secs = Double(nsLine.substring(with: match.range(at: 2))) ?? 0
                let frac: TimeInterval
                if match.range(at: 3).location != NSNotFound {
                    let fracStr = nsLine.substring(with: match.range(at: 3))
                    if fracStr.count == 2 {
                        frac = (Double(fracStr) ?? 0) / 100.0
                    } else if fracStr.count == 3 {
                        frac = (Double(fracStr) ?? 0) / 1000.0
                    } else {
                        frac = (Double(fracStr) ?? 0) / 10.0
                    }
                } else {
                    frac = 0
                }
                entries.append((mins * 60.0 + secs + frac, textPart))
            }
        }

        guard !entries.isEmpty else { return nil }
        entries.sort { $0.time < $1.time }

        let wordTagRegex = try? NSRegularExpression(pattern: #"<(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?>"#)
        var anyWordSynced = false
        var lines: [LyricsLine] = []
        lines.reserveCapacity(entries.count)

        for (idx, entry) in entries.enumerated() {
            let lineEnd: TimeInterval = (idx + 1 < entries.count) ? max(entry.time, entries[idx + 1].time) : entry.time + 4.5
            let parsedWords = parseEnhancedLRCWords(entry.rawText, lineEnd: lineEnd, regex: wordTagRegex)
            let displayText: String
            if !parsedWords.isEmpty {
                anyWordSynced = true
                displayText = parsedWords.map { $0.text + $0.trailingWhitespace }.joined().trimmingCharacters(in: .whitespaces)
            } else {
                displayText = entry.rawText
            }
            guard !displayText.isEmpty else { continue }

            lines.append(
                LyricsLine(
                    id: lines.count,
                    text: displayText,
                    startTime: entry.time,
                    endTime: lineEnd,
                    words: parsedWords,
                    isRTL: LyricsTextNormalizer.isRTLDominant(displayText)
                )
            )
        }

        guard !lines.isEmpty else { return nil }
        return ParsedLyrics(
            syncKind: anyWordSynced ? .wordSynced : .lineSynced,
            lines: lines,
            languageCode: nil,
            lrcOffsetSeconds: lrcOffsetSeconds,
            isRTL: LyricsTextNormalizer.isDocumentRTL(lines)
        )
    }

    // MARK: 3. Plain Lyrics Parser

    static func parsePlain(_ plain: String) -> ParsedLyrics? {
        let rawLines = plain.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var lines: [LyricsLine] = []
        for sub in rawLines {
            let cleaned = String(sub).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            lines.append(
                LyricsLine(
                    id: lines.count,
                    text: cleaned,
                    startTime: nil,
                    endTime: nil,
                    words: [],
                    isRTL: LyricsTextNormalizer.isRTLDominant(cleaned)
                )
            )
        }
        guard !lines.isEmpty else { return nil }
        return ParsedLyrics(
            syncKind: .plain,
            lines: lines,
            languageCode: nil,
            lrcOffsetSeconds: 0,
            isRTL: LyricsTextNormalizer.isDocumentRTL(lines)
        )
    }

    // MARK: 4. YouTube `fmt=json3` Manual Captions Parser

    // Match bracketed/parenthesized SFX tags like `[Music]` or `(Applause)`, never sung lines wrapped in `♪ ... ♪`.
    private static let nonLyricCuePattern = #"^\s*[\[\(].*[\]\)]\s*$"#
    private static let leadingMusicSymbols = CharacterSet(charactersIn: "♪♫♬♩•· \t\r\n")

    /// Parses YouTube timedtext `fmt=json3` payloads into clean line-synced lyrics,
    /// stripping sound-effect cues (`[Music]`, `[Applause]`, `(Cheers)`) and empty events.
    static func parseYouTubeJSON3(_ data: Data, languageCode: String?) -> ParsedLyrics? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let events = root["events"] as? [[String: Any]]
        else { return nil }

        struct RawEvent {
            let startTime: TimeInterval
            let endTime: TimeInterval?
            let text: String
        }

        var rawEvents: [RawEvent] = []
        for event in events {
            guard let tStartMs = event["tStartMs"] as? Double ?? (event["tStartMs"] as? Int).map(Double.init),
                  let segs = event["segs"] as? [[String: Any]]
            else { continue }

            let joined = segs
                .compactMap { $0["utf8"] as? String }
                .joined()
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)

            guard !joined.isEmpty else { continue }
            if joined.range(of: nonLyricCuePattern, options: .regularExpression) != nil { continue }

            // Strip decorative leading/trailing music notes (`♪ Hello ♪` -> `Hello`).
            let cleaned = joined.trimmingCharacters(in: leadingMusicSymbols)
            guard cleaned.count >= 2 else { continue }

            let start = max(0, tStartMs / 1000.0)
            let dMs = event["dDurationMs"] as? Double ?? (event["dDurationMs"] as? Int).map(Double.init)
            let end = dMs.map { start + max(0, $0 / 1000.0) }

            // Deduplicate identical consecutive caption lines (common in YouTube roll-up captions).
            if let last = rawEvents.last, last.text == cleaned, abs(last.startTime - start) < 0.75 {
                continue
            }
            rawEvents.append(RawEvent(startTime: start, endTime: end, text: cleaned))
        }

        // Require at least 4 genuine lyric lines so a video with only 1-2 spoken intro subtitles isn't treated as lyrics.
        guard rawEvents.count >= 4 else { return nil }
        rawEvents.sort { $0.startTime < $1.startTime }

        var lines: [LyricsLine] = []
        lines.reserveCapacity(rawEvents.count)
        for (idx, ev) in rawEvents.enumerated() {
            let nextStart = (idx + 1 < rawEvents.count) ? rawEvents[idx + 1].startTime : nil
            let resolvedEnd: TimeInterval
            if let explicit = ev.endTime, let nextStart {
                resolvedEnd = min(explicit, nextStart)
            } else if let explicit = ev.endTime {
                resolvedEnd = explicit
            } else if let nextStart {
                resolvedEnd = nextStart
            } else {
                resolvedEnd = ev.startTime + 4.0
            }
            lines.append(
                LyricsLine(
                    id: lines.count,
                    text: ev.text,
                    startTime: ev.startTime,
                    endTime: max(ev.startTime, resolvedEnd),
                    words: [],
                    isRTL: LyricsTextNormalizer.isRTLDominant(ev.text)
                )
            )
        }

        return ParsedLyrics(
            syncKind: .lineSynced,
            lines: lines,
            languageCode: languageCode,
            lrcOffsetSeconds: 0,
            isRTL: LyricsTextNormalizer.isDocumentRTL(lines)
        )
    }

    // MARK: - Private YAML / ELRC Helpers

    private static func parseYAMLKeyValue(_ line: String) -> (String, String)? {
        guard let colonIndex = line.firstIndex(of: ":") else { return nil }
        let key = String(line[..<colonIndex]).trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty else { return nil }
        let afterColon = line.index(after: colonIndex)
        let value = String(line[afterColon...]).trimmingCharacters(in: .whitespaces)
        return (key, value)
    }

    private static func unquoteYAMLScalar(_ raw: String) -> String {
        guard raw.count >= 2 else { return raw }
        if raw.hasPrefix("'") && raw.hasSuffix("'") {
            let inner = String(raw.dropFirst().dropLast())
            return inner.replacingOccurrences(of: "''", with: "'")
        }
        if raw.hasPrefix("\"") && raw.hasSuffix("\"") {
            let inner = String(raw.dropFirst().dropLast())
            return unescapeDoubleQuotedYAML(inner)
        }
        return raw
    }

    private static func unescapeDoubleQuotedYAML(_ s: String) -> String {
        var result = ""
        result.reserveCapacity(s.count)
        var idx = s.startIndex
        while idx < s.endIndex {
            let ch = s[idx]
            if ch == "\\", let next = s.index(idx, offsetBy: 1, limitedBy: s.index(before: s.endIndex)) {
                let esc = s[next]
                switch esc {
                case "\"": result.append("\"")
                case "\\": result.append("\\")
                case "n": result.append("\n")
                case "t": result.append("\t")
                case "r": result.append("\r")
                case "u":
                    let hexStart = s.index(after: next)
                    if let hexEnd = s.index(hexStart, offsetBy: 4, limitedBy: s.endIndex),
                       let code = UInt32(s[hexStart..<hexEnd], radix: 16),
                       let scalar = UnicodeScalar(code) {
                        result.append(Character(scalar))
                        idx = hexEnd
                        continue
                    }
                    result.append(esc)
                default:
                    result.append(esc)
                }
                idx = s.index(after: next)
            } else {
                result.append(ch)
                idx = s.index(after: idx)
            }
        }
        return result
    }

    private static func splitTrailingWhitespace(_ raw: String) -> (core: String, trailing: String) {
        guard !raw.isEmpty else { return ("", "") }
        var end = raw.endIndex
        while end > raw.startIndex {
            let prev = raw.index(before: end)
            if raw[prev].isWhitespace {
                end = prev
            } else {
                break
            }
        }
        return (String(raw[..<end]), String(raw[end...]))
    }

    private static func parseEnhancedLRCWords(
        _ lineText: String,
        lineEnd: TimeInterval,
        regex: NSRegularExpression?
    ) -> [LyricsWord] {
        guard let regex else { return [] }
        let ns = lineText as NSString
        let matches = regex.matches(in: lineText, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return [] }

        var rawTokens: [(start: TimeInterval, rawText: String)] = []
        for (i, match) in matches.enumerated() {
            let mins = Double(ns.substring(with: match.range(at: 1))) ?? 0
            let secs = Double(ns.substring(with: match.range(at: 2))) ?? 0
            let frac: TimeInterval
            if match.range(at: 3).location != NSNotFound {
                let f = ns.substring(with: match.range(at: 3))
                frac = (Double(f) ?? 0) / (f.count == 3 ? 1000.0 : (f.count == 2 ? 100.0 : 10.0))
            } else {
                frac = 0
            }
            let textStart = match.range.location + match.range.length
            let textEnd = (i + 1 < matches.count) ? matches[i + 1].range.location : ns.length
            let chunk = ns.substring(with: NSRange(location: textStart, length: max(0, textEnd - textStart)))
            rawTokens.append((mins * 60.0 + secs + frac, chunk))
        }

        var words: [LyricsWord] = []
        for (idx, tok) in rawTokens.enumerated() {
            let trimmedLeading = String(tok.rawText.drop(while: { $0 == "\r" || $0 == "\n" }))
            let (core, trailing) = splitTrailingWhitespace(trimmedLeading)
            guard !core.isEmpty else { continue }
            let end = (idx + 1 < rawTokens.count) ? max(tok.start, rawTokens[idx + 1].start) : max(tok.start, lineEnd)
            words.append(
                LyricsWord(
                    id: words.count,
                    text: core,
                    trailingWhitespace: trailing,
                    startTime: tok.start,
                    endTime: end
                )
            )
        }
        return words
    }
}
