//
//  IntelligentSearch.swift
//  Shaudi
//

import Foundation
import SwiftData

// One search engine for every music search bar. Pure, local, no network, and cheap enough to run on every keystroke.
//
// How a query is matched, strongest first (the numbers are the score out of 100):
//   exact name 100 · name starts with the query 95 · whole words 85 · the same letters without spaces ("tameimpala") 96/88
//   · a word typed in part ("impa") 88 · a word typed with a typo ("dracla") 78 · letters that sound alike across scripts
//   ("amr diab" / "عمرو دياب") 62 · a known alias of the artist ("Ye" for Kanye West) 85 · anything inside a word 60.
// Exact matches therefore always outrank fuzzy ones. Fuzzy and phonetic matching only run when too few strong hits exist,
// and never on one- or two-letter tokens, so short queries stay precise and fast.

nonisolated enum SearchFold {
    /// Lower case, no diacritics, Arabic letter variants unified (alef, yeh, heh, kaf), Arabic-Indic digits as digits,
    /// punctuation as spaces, "don't" as "dont", "&" as "and", ligatures and width forms flattened.
    static func fold(_ value: String) -> String {
        let scalars = Array(value.precomposedStringWithCompatibilityMapping.unicodeScalars)
        var out = String.UnicodeScalarView()
        out.reserveCapacity(scalars.count + 4)
        for (index, scalar) in scalars.enumerated() {
            switch scalar.value {
            case 0x200B...0x200F, 0x202A...0x202E, 0x2060, 0xFEFF: continue
            case 0x0660...0x0669: out.append(Unicode.Scalar(0x30 + scalar.value - 0x0660)!)
            case 0x06F0...0x06F9: out.append(Unicode.Scalar(0x30 + scalar.value - 0x06F0)!)
            case 0x0624: out.append("\u{0648}")                       // hamza on waw
            case 0x0626: out.append("\u{064A}")                       // hamza on yeh
            case 0x00DF: out.append(contentsOf: "ss".unicodeScalars)
            case 0x00C6, 0x00E6: out.append(contentsOf: "ae".unicodeScalars)
            case 0x0152, 0x0153: out.append(contentsOf: "oe".unicodeScalars)
            case 0x00D8, 0x00F8: out.append("o")
            case 0x0110, 0x0111, 0x00D0, 0x00F0: out.append("d")
            case 0x0141, 0x0142: out.append("l")
            case 0x00DE, 0x00FE: out.append(contentsOf: "th".unicodeScalars)
            case 0x26: out.append(contentsOf: " and ".unicodeScalars)
            case 0x27, 0x2019, 0x02BC, 0x60, 0xB4:
                let before = index > 0 && CharacterSet.letters.contains(scalars[index - 1])
                let after = index + 1 < scalars.count && CharacterSet.letters.contains(scalars[index + 1])
                if !(before && after) { out.append(" ") }
            default: out.append(scalar)
            }
        }
        return SongNormalization.text(String(out))
    }

    static func words(_ folded: String) -> [String] {
        folded.split(separator: " ").map(String.init)
    }

    private static let arabic: [UInt32: String] = [
        0x0627: "a", 0x0628: "b", 0x062A: "t", 0x062B: "th", 0x062C: "j", 0x062D: "h", 0x062E: "kh", 0x062F: "d", 0x0630: "dh",
        0x0631: "r", 0x0632: "z", 0x0633: "s", 0x0634: "sh", 0x0635: "s", 0x0636: "d", 0x0637: "t", 0x0638: "z", 0x0639: "a",
        0x063A: "gh", 0x0641: "f", 0x0642: "q", 0x0643: "k", 0x0644: "l", 0x0645: "m", 0x0646: "n", 0x0647: "h", 0x0648: "w",
        0x064A: "y", 0x0621: "a", 0x067E: "b", 0x0686: "ch", 0x0698: "j", 0x06AF: "g", 0x06A4: "f"
    ]

    /// A sound-alike key that Arabic and Latin spellings of the same name share: Arabic letters become Latin, digraphs
    /// collapse ("kh"/"sh"/"ch" → x, "th"/"dh" → t/d), vowels and w/y drop out, doubled letters merge.
    /// "Amr Diab" and "عمرو دياب" both become "mr db".
    static func skeleton(_ word: String) -> String {
        var latin = ""
        for scalar in word.unicodeScalars {
            if let mapped = arabic[scalar.value] { latin += mapped } else if scalar.value < 0x250 { latin.unicodeScalars.append(scalar) } else if CharacterSet.letters.contains(scalar) { return "" }
        }
        guard !latin.isEmpty else { return "" }
        for (digraph, replacement) in [("kh", "x"), ("sh", "x"), ("ch", "x"), ("th", "t"), ("dh", "d"), ("gh", "g"), ("ph", "f"), ("ck", "k")] {
            latin = latin.replacingOccurrences(of: digraph, with: replacement)
        }
        var out = "", last: Character?
        for character in latin {
            let mapped: Character
            switch character {
            case "a", "e", "i", "o", "u", "y", "w": continue
            case "c", "q": mapped = "k"
            case "p": mapped = "b"
            case "v": mapped = "f"
            case "z": mapped = "s"
            default: mapped = character
            }
            if mapped != last { out.append(mapped) }
            last = mapped
        }
        if out.count > 2, out.hasSuffix("h") { out.removeLast() }   // a final heh is usually just a vowel marker
        return out
    }

    static func hasArabic(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x0600...0x06FF).contains($0.value) }
    }

    /// Optimal string alignment distance (adjacent swaps count as one typo). Returns `limit + 1` once it is certain to exceed `limit`.
    static func distance(_ a: [UInt32], _ b: [UInt32], limit: Int) -> Int {
        let (n, m) = (a.count, b.count)
        if abs(n - m) > limit { return limit + 1 }
        if n == 0 { return m }
        if m == 0 { return n }
        var previous2 = [Int](repeating: 0, count: m + 1)
        var previous = Array(0...m)
        var current = [Int](repeating: 0, count: m + 1)
        for i in 1...n {
            current[0] = i
            var rowMinimum = current[0]
            for j in 1...m {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                var value = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] { value = min(value, previous2[j - 2] + 1) }
                current[j] = value
                rowMinimum = min(rowMinimum, value)
            }
            if rowMinimum > limit { return limit + 1 }
            (previous2, previous, current) = (previous, current, previous2)
        }
        return previous[m]
    }
}

// MARK: - Prepared text

nonisolated enum SearchBytes {
    /// One bit per letter or digit (others share bits). A word can only contain a query word if it has all of its bits,
    /// so most non-matches are rejected with one AND, before any string work.
    static func mask(_ bytes: [UInt8]) -> UInt64 {
        var mask: UInt64 = 0
        for byte in bytes where byte != 32 {
            let bit: UInt64
            switch byte {
            case 97...122: bit = UInt64(byte - 97)
            case 48...57: bit = UInt64(byte - 48) + 26
            default: bit = 36 + UInt64(byte) % 28
            }
            mask |= 1 << bit
        }
        return mask
    }

    static func contains(_ haystack: [UInt8], _ needle: [UInt8]) -> Bool {
        let (n, m) = (haystack.count, needle.count)
        if m == 0 { return true }
        if m > n { return false }
        return haystack.withUnsafeBufferPointer { h in
            needle.withUnsafeBufferPointer { q in
                let first = q[0]
                var i = 0
                while i <= n - m {
                    if h[i] == first {
                        var j = 1
                        while j < m, h[i + j] == q[j] { j += 1 }
                        if j == m { return true }
                    }
                    i += 1
                }
                return false
            }
        }
    }
}

nonisolated struct PreparedWord: Sendable {
    let bytes: [UInt8]
    let mask: UInt64
    let scalars: [UInt32]
    let skeleton: String
    let isArabic: Bool

    init(_ text: String) {
        isArabic = SearchFold.hasArabic(text)
        bytes = Array(text.utf8)
        mask = SearchBytes.mask(bytes)
        let count = text.unicodeScalars.count
        scalars = count >= 3 ? text.unicodeScalars.map(\.value) : []
        skeleton = count >= 3 ? SearchFold.skeleton(text) : ""
    }
}

nonisolated struct PreparedField: Sendable {
    let folded: [UInt8]
    let squashed: [UInt8]
    let squashedScalars: [UInt32]
    let padded: [UInt8]
    let words: [PreparedWord]
    let mask: UInt64
    let weight: Double

    init(_ text: String, weight: Double = 1) {
        let folded = SearchFold.fold(text)
        self.folded = Array(folded.utf8)
        padded = [32] + self.folded + [32]
        let squashed = folded.replacingOccurrences(of: " ", with: "")
        self.squashed = Array(squashed.utf8)
        squashedScalars = squashed.unicodeScalars.map(\.value)
        words = SearchFold.words(folded).map(PreparedWord.init)
        mask = SearchBytes.mask(self.folded)
        self.weight = weight
    }

    var isEmpty: Bool { folded.isEmpty }
}

nonisolated struct PreparedQuery: Sendable {
    struct Token: Sendable {
        let bytes: [UInt8]
        let mask: UInt64
        let scalars: [UInt32]
        let skeleton: String
        let isArabic: Bool
        /// Typos allowed: none for short words, one from four letters, two from eight.
        let edits: Int
        let count: Int
    }

    let folded: [UInt8]
    let padded: [UInt8]
    let squashed: [UInt8]
    let squashedScalars: [UInt32]
    let mask: UInt64
    let tokens: [Token]

    init(_ raw: String) {
        let folded = SearchFold.fold(raw)
        self.folded = Array(folded.utf8)
        padded = [32] + self.folded + [32]
        let squashed = folded.replacingOccurrences(of: " ", with: "")
        self.squashed = Array(squashed.utf8)
        squashedScalars = squashed.unicodeScalars.map(\.value)
        mask = SearchBytes.mask(self.folded)
        tokens = SearchFold.words(folded).map { word in
            let scalars = word.unicodeScalars.map(\.value)
            let skeleton = scalars.count >= 3 ? SearchFold.skeleton(word) : ""
            let bytes = Array(word.utf8)
            return Token(bytes: bytes, mask: SearchBytes.mask(bytes), scalars: scalars, skeleton: skeleton,
                         isArabic: SearchFold.hasArabic(word),
                         edits: scalars.count >= 8 ? 2 : (scalars.count >= 4 ? 1 : 0), count: scalars.count)
        }
    }

    var isEmpty: Bool { tokens.isEmpty }
}

// MARK: - Matching

nonisolated enum SearchMatcher {
    /// How well one query word matches one field (0 when it does not).
    static func tokenScore(_ token: PreparedQuery.Token, in field: PreparedField, fuzzy: Bool) -> Int {
        var best = 0
        let missing = (token.mask & ~field.mask).nonzeroBitCount
        if missing == 0 {
            for word in field.words {
                if word.bytes == token.bytes { return 100 }
                if word.bytes.count > token.bytes.count, word.bytes.starts(with: token.bytes) { best = 88 }
            }
            if best >= 88 || token.count < 3 { return best }
            if SearchBytes.contains(field.folded, token.bytes) { best = 60 }
        } else if token.count < 3 { return 0 }
        guard fuzzy else { return best }
        for word in field.words {
            if token.edits > 0, !word.scalars.isEmpty, (token.mask & ~word.mask).nonzeroBitCount <= token.edits {
                let whole = SearchFold.distance(token.scalars, word.scalars, limit: token.edits)
                if whole <= token.edits { best = max(best, 78 - 12 * whole) }
                if token.count >= 4, word.scalars.count > token.count {
                    let partial = SearchFold.distance(token.scalars, Array(word.scalars.prefix(token.count)), limit: token.edits)
                    if partial <= token.edits { best = max(best, 70 - 10 * partial) }
                }
            }
            // Sound-alike keys let "Amr Diab" find "عمرو دياب" and "Mohamed" find "Muhammad".
            // Two letters of skeleton are only trusted across scripts ("علي" / "Ali"); within one script they are noise.
            if !word.skeleton.isEmpty, token.skeleton.count >= (token.isArabic != word.isArabic ? 2 : 3) {
                if word.skeleton == token.skeleton { best = max(best, 62) } else if token.skeleton.count >= 4, word.skeleton.hasPrefix(token.skeleton) {
                    best = max(best, 54)
                }
            }
        }
        return best
    }

    /// The whole query against the whole field: names, prefixes, and the same letters with the spaces moved.
    static func phraseScore(_ query: PreparedQuery, in field: PreparedField, fuzzy: Bool) -> Int {
        guard !field.folded.isEmpty else { return 0 }
        if field.folded == query.folded { return 100 }
        let missing = (query.mask & ~field.mask).nonzeroBitCount
        var best = 0
        if missing == 0 {
            if field.folded.starts(with: query.folded) { return 95 }
            if SearchBytes.contains(field.padded, query.padded) { best = 85 }
            if query.squashed.count >= 3 {
                if field.squashed == query.squashed { best = max(best, 96) } else if field.squashed.starts(with: query.squashed) { best = max(best, 88) } else if query.squashed.count >= 4, SearchBytes.contains(field.squashed, query.squashed) { best = max(best, 72) }
            }
            if best == 0, query.folded.count >= 3, SearchBytes.contains(field.folded, query.folded) { best = 70 }
        }
        if fuzzy, best == 0, query.squashed.count >= 6 {
            let limit = query.squashed.count >= 10 ? 2 : 1
            if missing <= limit {
                let candidate = Array(field.squashedScalars.prefix(query.squashedScalars.count))
                let d = SearchFold.distance(query.squashedScalars, candidate, limit: limit)
                if d <= limit { best = 66 - 10 * d }
            }
        }
        return best
    }

    /// A document is a set of weighted fields (title, artist, aliases…). The query may be matched inside one field or
    /// spread across several ("dracula tame" = title + artist); every word must be found somewhere.
    static func score(_ query: PreparedQuery, fields: [PreparedField], fuzzy: Bool) -> Int {
        guard !query.isEmpty else { return 0 }
        var best = 0.0
        for field in fields {
            best = max(best, Double(phraseScore(query, in: field, fuzzy: fuzzy)) * field.weight)
        }
        if query.tokens.count > 1 || best < 85 {
            var total = 0.0
            for token in query.tokens {
                var tokenBest = 0.0
                for field in fields { tokenBest = max(tokenBest, Double(tokenScore(token, in: field, fuzzy: fuzzy)) * field.weight) }
                if tokenBest == 0 { total = 0; break }
                total += tokenBest
            }
            if total > 0 { best = max(best, 0.94 * total / Double(query.tokens.count)) }
        }
        return Int(best.rounded())
    }

    /// Up to 0.8 of a hit for a query word that is close to, but not exactly in, the text. 0 when nothing is close.
    static func partialCredit(_ query: PreparedQuery, in field: PreparedField) -> Double {
        guard let token = query.tokens.first else { return 0 }
        return Double(tokenScore(token, in: field, fuzzy: true)) / 100 * 0.8
    }

    /// 0...1: how many of the query's words a piece of text covers, forgiving typos. Used to rank online results
    /// without changing the request that found them.
    static func coverage(of query: PreparedQuery, in text: String) -> Double {
        guard !query.tokens.isEmpty else { return 0 }
        let field = PreparedField(text)
        let hits = query.tokens.reduce(0.0) { sum, token in
            let score = tokenScore(token, in: field, fuzzy: true)
            return sum + (score >= 60 ? 1 : Double(score) / 100 * 0.8)
        }
        return hits / Double(query.tokens.count)
    }
}

// MARK: - Index

nonisolated enum SearchRef: Hashable, Sendable {
    case song(PersistentIdentifier)
    case artist(String)
    case playlist(PersistentIdentifier)
    case station(UUID)

    enum Kind: Int, CaseIterable, Sendable { case artist, song, playlist, station }
    var kind: Kind {
        switch self {
        case .artist: .artist
        case .song: .song
        case .playlist: .playlist
        case .station: .station
        }
    }
}

nonisolated struct SearchHit: Hashable, Sendable {
    let ref: SearchRef
    let title: String
    let subtitle: String
    let score: Int
    /// A song that can stand in for an artist's artwork.
    let artworkTrack: PersistentIdentifier?
}

nonisolated struct SearchTrackInput: Sendable {
    let id: PersistentIdentifier
    let title: String
    let artist: String?
    let playlistNames: [String]
    let playCount: Int
}

nonisolated struct SearchPlaylistInput: Sendable {
    let id: PersistentIdentifier
    let name: String
    let songCount: Int
}

nonisolated struct SearchStationInput: Sendable {
    let id: UUID
    let name: String
    let seedTitles: [String]
    let songCount: Int
}

nonisolated struct LocalSearchIndex: Sendable {
    private struct Document: Sendable {
        let ref: SearchRef
        let title: String
        let subtitle: String
        let fields: [PreparedField]
        var popularity: Double
        let artworkTrack: PersistentIdentifier?
        var nameLength: Int { fields.first?.folded.count ?? 0 }
    }

    private var documents: [Document]
    let signature: Int

    var count: Int { documents.count }

    /// Refreshes song and artist popularity tie-breakers in O(N) without rebuilding folded search tokens.
    mutating func updatePopularity(
        trackPlayCounts: [PersistentIdentifier: Int],
        artistPlayCounts: [String: Int]
    ) {
        for index in documents.indices {
            switch documents[index].ref {
            case let .song(id):
                if let plays = trackPlayCounts[id] {
                    documents[index].popularity = Double(plays)
                }
            case let .artist(key):
                if let plays = artistPlayCounts[key] {
                    documents[index].popularity = Double(plays)
                }
            case .playlist, .station:
                break
            }
        }
    }

    /// `aliases` maps a folded artist name to other names the same artist is known by (a local dataset, never the network).
    init(
        tracks: [SearchTrackInput], playlists: [SearchPlaylistInput], stations: [SearchStationInput],
        aliases: [String: [String]] = [:], signature: Int = 0
    ) {
        self.signature = signature
        var documents: [Document] = []
        documents.reserveCapacity(tracks.count + playlists.count + stations.count + tracks.count / 4)

        struct ArtistAccumulator { var name: String; var songs = 0; var artwork: PersistentIdentifier?; var plays = 0 }
        var artists: [String: ArtistAccumulator] = [:]
        for track in tracks {
            var fields = [PreparedField(track.title, weight: 1)]
            if let artist = track.artist, !artist.isEmpty {
                fields.append(PreparedField(artist, weight: 0.9))
                for name in Self.artistNames(in: artist) {
                    let key = SearchFold.fold(name)
                    guard !key.isEmpty else { continue }
                    var accumulator = artists[key] ?? ArtistAccumulator(name: name)
                    accumulator.songs += 1; accumulator.plays += track.playCount
                    if accumulator.artwork == nil { accumulator.artwork = track.id }
                    artists[key] = accumulator
                    for alias in aliases[key] ?? [] { fields.append(PreparedField(alias, weight: 0.85)) }
                }
            }
            for name in track.playlistNames { fields.append(PreparedField(name, weight: 0.45)) }
            documents.append(Document(
                ref: .song(track.id), title: track.title, subtitle: track.artist ?? "", fields: fields,
                popularity: Double(track.playCount), artworkTrack: track.id
            ))
        }
        for (key, artist) in artists {
            var fields = [PreparedField(artist.name, weight: 1)]
            for alias in aliases[key] ?? [] { fields.append(PreparedField(alias, weight: 0.9)) }
            documents.append(Document(
                ref: .artist(key), title: artist.name, subtitle: artist.songs == 1 ? "1 song" : "\(artist.songs) songs",
                fields: fields, popularity: Double(artist.plays), artworkTrack: artist.artwork
            ))
        }
        for playlist in playlists {
            documents.append(Document(
                ref: .playlist(playlist.id), title: playlist.name, subtitle: playlist.songCount == 1 ? "Playlist · 1 song" : "Playlist · \(playlist.songCount) songs",
                fields: [PreparedField(playlist.name, weight: 1)], popularity: Double(playlist.songCount), artworkTrack: nil
            ))
        }
        for station in stations {
            var fields = [PreparedField(station.name, weight: 1)]
            for seed in station.seedTitles { fields.append(PreparedField(seed, weight: 0.6)) }
            documents.append(Document(
                ref: .station(station.id), title: station.name, subtitle: "Radio", fields: fields,
                popularity: 0, artworkTrack: nil
            ))
        }
        self.documents = documents
    }

    /// "A & B", "A feat. B", "A x B" count as each artist; a comma is left alone ("Tyler, The Creator").
    static func artistNames(in credit: String) -> [String] {
        var names = [credit]
        let parts = credit
            .replacingOccurrences(of: #"(?i)\s+(?:feat\.?|ft\.?|featuring|with|x|×|vs\.?)\s+|\s*[&+]\s*"#, with: "|", options: .regularExpression)
            .split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if parts.count > 1 { names += parts }
        return names
    }

    /// Ranked hits per kind. Strong matches first; typo and sound-alike matching only when strong ones are scarce.
    func search(_ raw: String, limitPerKind: Int = 60) -> [SearchRef.Kind: [SearchHit]] {
        let query = PreparedQuery(raw)
        guard !query.isEmpty else { return [:] }
        // One- and two-letter queries stay on prefixes: no substrings, no fuzz.
        let strict = query.tokens.allSatisfy { $0.count <= 2 }
        var scores = documents.map { Self.score($0, query, fuzzy: false) }
        if !strict {
            let strong = scores.filter { $0 >= 70 }.count
            if strong < 6 {
                for index in documents.indices where scores[index] < 70 {
                    scores[index] = max(scores[index], Self.score(documents[index], query, fuzzy: true))
                }
            }
        }
        var grouped: [SearchRef.Kind: [(Int, Document)]] = [:]
        for (index, score) in scores.enumerated() where score >= (strict ? 85 : 50) {
            grouped[documents[index].ref.kind, default: []].append((score, documents[index]))
        }
        var result: [SearchRef.Kind: [SearchHit]] = [:]
        for (kind, items) in grouped {
            let sorted = items.sorted {
                if $0.0 != $1.0 { return $0.0 > $1.0 }
                // Equal scores: the name closest in length to what was typed ("Dracula" before "Dracula (Remix)").
                let first = abs($0.1.nameLength - query.folded.count), second = abs($1.1.nameLength - query.folded.count)
                if first != second { return first < second }
                if $0.1.popularity != $1.1.popularity { return $0.1.popularity > $1.1.popularity }
                return $0.1.title.localizedStandardCompare($1.1.title) == .orderedAscending
            }.prefix(limitPerKind)
            result[kind] = sorted.map {
                SearchHit(ref: $0.1.ref, title: $0.1.title, subtitle: $0.1.subtitle, score: $0.0, artworkTrack: $0.1.artworkTrack)
            }
        }
        return result
    }

    private static func score(_ document: Document, _ query: PreparedQuery, fuzzy: Bool) -> Int {
        SearchMatcher.score(query, fields: document.fields, fuzzy: fuzzy)
    }
}
