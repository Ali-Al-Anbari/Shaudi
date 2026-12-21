//
//  MusicMetadataNormalizer.swift
//  Shaudi
//

import Foundation

// Deterministic, local clean-up of YouTube titles and channel names into what a music service would show:
//   "Tame Impala - Dracula (Official Video)" / "Tame Impala"  ->  "Dracula" / "Tame Impala"
//   "Ice Cube - It Was A Good Day" / "IceCubeVEVO"            ->  "It Was A Good Day" / "Ice Cube"
//
// Conservative by design. It only removes text that is entirely promotional (a bracketed group, or a tail after a
// separator, made of nothing but words like Official Video, Lyrics, HD, 4K in many languages), it only splits
// "Artist - Title" when the channel confirms which side is the artist (or the channel cannot be trusted to be the
// artist), and it never touches subtitles, parentheses, featured artists, remixes, live/acoustic/remaster/cover
// markers or punctuation that belongs to the song. The original title and channel are always kept by the caller.
// Pure, no I/O, no network: safe to run on any thread, and f(f(x)) == f(x).

nonisolated struct NormalizedMusicMetadata: Equatable, Sendable {
    var title: String
    var artist: String?
}

nonisolated enum MusicMetadataNormalizer {
    /// Bump when the rules change so the Settings clean-up knows an older result can be recomputed.
    static let version = 1

    static func normalize(title rawTitle: String, channel rawChannel: String?) -> NormalizedMusicMetadata {
        let original = cleanText(rawTitle)
        let channel = rawChannel.map(cleanText).flatMap { $0.isEmpty ? nil : $0 }
        guard !original.isEmpty else { return NormalizedMusicMetadata(title: rawTitle, artist: channel.map { classify($0).name }) }

        var title = stripPromotion(original)
        if title.isEmpty { title = original }

        // Stylised all-caps titles (HUMBLE., SICKO MODE) are left alone; only a whole title that is shouting is softened.
        let shouting = isShouting(title)
        let source = channel.map(classify)
        var artist = source?.name
        if let split = splitArtistAndTitle(title, channel: source) {
            title = split.title
            artist = split.artist
            // Only "ARTIST - TITLE" in capitals is softened; a lone all-caps title is the artist's own styling.
            if shouting { title = restoreCase(title) }
        }
        title = unwrapQuotes(title)
        title = trimEdges(title)
        if title.isEmpty { title = original }
        let cleanArtist = artist.map(trimEdges).flatMap { $0.isEmpty ? nil : $0 }
        return NormalizedMusicMetadata(title: title, artist: cleanArtist)
    }

    // MARK: Text hygiene

    static func cleanText(_ value: String) -> String {
        let text = MusicMetadataText.decoded(value).precomposedStringWithCanonicalMapping
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x200B, 0x200E, 0x200F, 0x202A...0x202E, 0x2060, 0xFEFF: continue
            case 0x00A0, 0x2000...0x200A, 0x202F, 0x205F, 0x3000: scalars.append(" ")
            default:
                if scalar.properties.generalCategory == .control { scalars.append(" ") } else { scalars.append(scalar) }
            }
        }
        return String(scalars).replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    private static func isArabicMark(_ scalar: Unicode.Scalar) -> Bool {
        (0x064B...0x065F).contains(scalar.value) || scalar.value == 0x0670 || scalar.value == 0x0640
    }

    private static func foldedBase(_ value: String) -> String {
        let base = value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        return String(String.UnicodeScalarView(base.unicodeScalars.filter { !isArabicMark($0) }))
    }

    /// Letters and digits only, case, width, accents and Arabic marks folded away: for comparing, never for display.
    static func fold(_ value: String) -> String {
        String(String.UnicodeScalarView(foldedBase(value).unicodeScalars.filter {
            CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0)
        }))
    }

    private static func words(_ value: String) -> [String] {
        foldedBase(value).replacingOccurrences(of: #"[^\p{L}\p{N}]+"#, with: " ", options: .regularExpression)
            .split(separator: " ").map(String.init)
    }

    private static func trimEdges(_ value: String) -> String {
        value.replacingOccurrences(of: #"^[\s\-–—|｜:•·]+|[\s\-–—|｜:•·]+$"#, with: "", options: .regularExpression)
    }

    // MARK: Promotion

    /// Phrases that only ever mean "this is the video / audio / lyrics / quality of the song", in several languages.
    private static let spacedPhrases: [String] = [
        "official music video", "official lyric video", "official lyrics video", "official video clip", "official visualizer",
        "official visualiser", "official audio", "official video", "official hd video", "official 4k video", "official mv",
        "official m v", "official clip", "official lyrics", "official", "music video", "lyric video", "lyrics video", "lyrical video",
        "lyrical", "with lyrics", "lyrics", "lyric", "video clip", "videoclip", "full video song", "video song", "full song",
        "audio song", "visualizer", "visualiser", "video", "audio", "hd", "hq", "uhd", "4k", "8k", "full hd", "m v", "mv",
        "out now", "premiere", "world premiere", "exclusive",
        "clip officiel", "video officielle", "vidéo officielle", "video officiel", "paroles", "avec paroles", "audio officiel",
        "video oficial", "videoclip oficial", "audio oficial", "letra", "con letra", "lyrics oficial", "clip oficial", "oficial",
        "video ufficiale", "videoclip ufficiale", "testo", "con testo", "ufficiale", "audio ufficiale",
        "offizielles video", "offizielles musikvideo", "musikvideo", "songtext", "mit text", "offiziell", "audio offiziell",
        "video klip", "klip resmi", "lirik", "video musik", "videoclipe oficial", "letra oficial",
        "официальное видео", "официальный клип", "официальное аудио", "клип", "текст", "текст песни", "премьера", "официальная премьера",
        "كليب رسمي", "الكليب الرسمي", "فيديو كليب", "فيديو كليب رسمي", "الفيديو الرسمي", "فيديو رسمي", "رسمي", "الرسمي",
        "كلمات", "بالكلمات", "مع الكلمات", "بكلمات", "حصريا", "حصري", "جودة عالية", "بجودة عالية", "الكليب", "كليب"
    ]
    /// CJK scripts have no spaces, so these match anywhere inside a segment.
    private static let unspacedPhrases: [String] = [
        "公式", "公式mv", "ミュージックビデオ", "歌詞付き", "歌詞", "リリックビデオ", "官方", "官方mv", "官方版", "歌词", "完整版", "高清",
        "공식", "뮤직비디오", "가사"
    ]

    private static func foldPhrase(_ phrase: String) -> String {
        foldedBase(phrase).replacingOccurrences(of: #"[^\p{L}\p{N}]+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    private static let promoExpression: NSRegularExpression = {
        func alternation(_ phrases: [String]) -> String {
            phrases.map(foldPhrase).sorted { $0.count > $1.count }.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        }
        let quality = #"\d{3,4}p|\d{2,3}fps|\d{1,2}k"#
        return try! NSRegularExpression(
            pattern: "(?<![\\p{L}\\p{N}])(?:\(alternation(spacedPhrases))|\(quality))(?![\\p{L}\\p{N}])|\(alternation(unspacedPhrases))"
        )
    }()

    /// True when nothing but promotional words, quality tags and punctuation is left in the segment.
    static func isPromotional(_ segment: String) -> Bool {
        let text = foldPhrase(segment)
        guard !text.isEmpty else { return false }
        let rest = promoExpression.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
        return rest.rangeOfCharacter(from: CharacterSet.letters.union(.decimalDigits)) == nil
    }

    private static let bracketExpression = try! NSRegularExpression(
        pattern: #"\(([^()]*)\)|\[([^\[\]]*)\]|\{([^{}]*)\}|（([^（）]*)）|［([^［］]*)］|【([^【】]*)】|〔([^〔〕]*)〕|「([^「」]*)」|『([^『』]*)』|《([^《》]*)》"#
    )
    private static let tailExpression = try! NSRegularExpression(pattern: #"\s+[-–—‐|｜•·/]\s+"#)
    /// A tail this strong is promotion even without a separator or brackets in front of it.
    private static let strongBare: Set<String> = [
        "music video", "lyric video", "lyrics video", "lyrical video", "with lyrics", "video clip", "full video song",
        "video song", "visualizer", "visualiser", "lyrics"
    ]

    static func stripPromotion(_ value: String) -> String {
        var text = value
        var previous = ""
        var passes = 0
        while text != previous, passes < 8 {
            previous = text
            passes += 1
            // 1. Bracketed groups that are entirely promotion.
            let range = NSRange(text.startIndex..., in: text)
            for match in bracketExpression.matches(in: text, range: range).reversed() {
                var inner: String?
                for group in 1..<match.numberOfRanges where match.range(at: group).location != NSNotFound {
                    inner = Range(match.range(at: group), in: text).map { String(text[$0]) }
                }
                if let inner, isPromotional(inner), let full = Range(match.range, in: text) {
                    text.replaceSubrange(full, with: " ")
                }
            }
            text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
            // 2. A promotional tail after the last separator ("Title | Official Video", "Title - Lyrics").
            let tailRange = NSRange(text.startIndex..., in: text)
            if let last = tailExpression.matches(in: text, range: tailRange).last, let separator = Range(last.range, in: text) {
                let head = String(text[..<separator.lowerBound]).trimmingCharacters(in: .whitespaces)
                if !head.isEmpty, isPromotional(String(text[separator.upperBound...])) { text = head }
            }
            // 3. Hashtags at the end.
            text = text.replacingOccurrences(of: #"(?:\s+#[\p{L}\p{N}_]+)+$"#, with: "", options: .regularExpression)
            // 4. Strong promotional words at the very end, with the title still in front of them.
            let parts = text.split(separator: " ").map(String.init)
            for count in stride(from: min(5, parts.count - 1), through: 1, by: -1) {
                let suffix = parts.suffix(count).joined(separator: " ")
                let folded = words(suffix).joined(separator: " ")
                if isPromotional(suffix), folded.hasPrefix("official") || strongBare.contains(folded) {
                    text = parts.dropLast(count).joined(separator: " ")
                    break
                }
            }
            text = trimEdges(text)
        }
        // Leading / trailing decoration such as a flame or a note, only when real text remains.
        let stripped = text.replacingOccurrences(of: #"^[\s\p{So}\p{Sk}]+|[\s\p{So}\p{Sk}]+$"#, with: "", options: .regularExpression)
        return stripped.isEmpty ? text : stripped
    }

    // MARK: Channels

    private enum ChannelKind { case topic, vevo, plain, unreliable }
    private struct Channel { let name: String; let kind: ChannelKind }

    private static let unreliableWords: Set<String> = [
        "lyrics", "lyric", "lyrical", "records", "record", "recordings", "entertainment", "label", "network", "nation", "tv",
        "media", "uploads", "music", "mix", "hits", "radio", "channel", "studio", "studios", "productions", "vibes", "tracks",
        "songs", "audio", "video", "videos", "clips", "tunes", "beats", "كلمات", "اغاني"
    ]

    private static func classify(_ channel: String) -> Channel {
        var name = channel
        if let range = name.range(of: #"(?i)\s*[-–—]\s*topic$"#, options: .regularExpression) {
            name.removeSubrange(range)
            return Channel(name: trimEdges(name), kind: .topic)
        }
        if let vevo = SongNormalization.vevoArtist(name) { return Channel(name: vevo, kind: .vevo) }
        if let range = name.range(of: #"(?i)\s*vevo$"#, options: .regularExpression), name.count > 5 {
            name.removeSubrange(range)
            return Channel(name: trimEdges(name), kind: .vevo)
        }
        let before = name
        name = name.replacingOccurrences(
            of: #"(?i)\s*(?:[-–—|]\s*)?official(?:\s+(?:artist|music|youtube))?(?:\s+channel)?$"#, with: "", options: .regularExpression
        )
        name = name.replacingOccurrences(of: #"(?<=\p{Ll})Official$"#, with: "", options: .regularExpression)
        name = trimEdges(name)
        if name.isEmpty { name = before }
        return Channel(name: name, kind: Set(words(name)).isDisjoint(with: unreliableWords) ? .plain : .unreliable)
    }

    // MARK: Artist / title

    private static let separatorExpression = try! NSRegularExpression(pattern: #"\s[-–—‐−]\s"#)

    private static func sameArtist(_ lhs: String, _ rhs: String) -> Bool {
        let (a, b) = (fold(lhs), fold(rhs))
        return !a.isEmpty && a == b
    }

    private static func containsCollaborator(_ credit: String, _ artist: String) -> Bool {
        let parts = credit
            .replacingOccurrences(of: #"(?i)\s+(?:feat\.?|ft\.?|featuring|x|with|and|vs\.?|w\.)\s+|\s+w/\s*|\s*[,&+×،]\s*"#, with: "|", options: .regularExpression)
            .split(separator: "|").map(String.init)
        return parts.count > 1 && parts.contains { sameArtist($0, artist) }
    }

    private static func plausibleArtist(_ value: String) -> Bool {
        guard value.count >= 1, value.count <= 60, value.split(separator: " ").count <= 7 else { return false }
        if value.hasSuffix(")") || value.hasSuffix("]") { return false }
        let blocked: Set<String> = ["official", "full", "album", "playlist", "compilation", "mix", "best", "top", "live"]
        return blocked.isDisjoint(with: words(value)) && !isPromotional(value)
    }

    private static func splitArtistAndTitle(_ title: String, channel: Channel?) -> (artist: String, title: String)? {
        guard let match = separatorExpression.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
              let separator = Range(match.range, in: title) else { return nil }
        let left = String(title[..<separator.lowerBound]).trimmingCharacters(in: .whitespaces)
        let right = String(title[separator.upperBound...]).trimmingCharacters(in: .whitespaces)
        guard !left.isEmpty, !right.isEmpty else { return nil }

        // The title's own spelling wins, unless it is shouting or whispering and the channel spells it properly.
        func spelled(_ side: String, _ channel: Channel) -> String {
            let letters = side.filter(\.isLetter)
            let flat = !letters.isEmpty && (letters == letters.uppercased() || letters == letters.lowercased())
            return flat && channel.name != side && (channel.kind == .vevo || channel.kind == .topic) ? channel.name : side
        }

        guard let channel, channel.kind != .unreliable else {
            // No channel to confirm the artist, or a label / lyrics uploader: trust the usual "Artist - Title" order.
            return plausibleArtist(left) ? (left, right) : nil
        }
        if sameArtist(left, channel.name) || containsCollaborator(left, channel.name) { return (spelled(left, channel), right) }
        if sameArtist(right, channel.name) || containsCollaborator(right, channel.name) { return (spelled(right, channel), left) }
        return nil
    }

    // MARK: Presentation

    private static let quotePairs: [(Character, Character)] = [("\"", "\""), ("“", "”"), ("‘", "’"), ("«", "»"), ("「", "」"), ("『", "』"), ("„", "“")]

    private static func unwrapQuotes(_ value: String) -> String {
        guard value.count > 2, let first = value.first, let last = value.last,
              quotePairs.contains(where: { $0.0 == first && $0.1 == last }) else { return value }
        let inner = String(value.dropFirst().dropLast())
        return inner.contains(first) || inner.contains(last) ? value : inner.trimmingCharacters(in: .whitespaces)
    }

    private static func isShouting(_ value: String) -> Bool {
        let letters = value.filter(\.isLetter)
        return letters.count >= 4 && letters == letters.uppercased() && letters != letters.lowercased()
    }

    private static let smallWords: Set<String> = ["a", "an", "the", "and", "or", "of", "in", "on", "to", "for", "with", "at", "by", "vs", "feat", "ft", "but", "as", "from"]
    private static let acronyms: Set<String> = ["DJ", "MC", "UK", "USA", "US", "NYC", "LA", "TV", "OK", "BBC", "UFO", "ID", "VIP", "XO", "DNA", "AM", "PM", "ABC", "EP", "LP", "OST"]

    /// ALL-CAPS Latin titles become Title Case. Anything with a lowercase letter, or any other script, is left alone.
    private static func restoreCase(_ value: String) -> String {
        let letters = value.filter(\.isLetter)
        guard letters.count >= 4, letters == letters.uppercased(), letters != letters.lowercased(),
              value.unicodeScalars.filter({ CharacterSet.letters.contains($0) }).allSatisfy({ $0.value < 0x250 }) else { return value }
        let tokens = value.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        return tokens.enumerated().map { index, token in
            let bare = token.trimmingCharacters(in: .punctuationCharacters)
            if acronyms.contains(bare) || bare.range(of: #"^[IVX]{2,}$"#, options: .regularExpression) != nil { return token }
            if bare.contains(where: \.isNumber), bare.count <= 4 { return token }
            if index > 0, index < tokens.count - 1, smallWords.contains(bare.lowercased()) { return token.lowercased() }
            var out = "", capitalizeNext = true
            for character in token.lowercased() {
                if capitalizeNext, character.isLetter { out += String(character).uppercased(); capitalizeNext = false } else { out.append(character) }
                if "-(/\"".contains(character) { capitalizeNext = true }
            }
            return out
        }.joined(separator: " ")
    }
}
