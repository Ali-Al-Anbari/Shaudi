//
//  QueryCorrection.swift
//  Shaudi
//

import Foundation

/// A correction applied to an online search before it is sent: "radiohed" is searched as "Radiohead". The search is
/// still one request, and the listener can always search exactly what they typed.
nonisolated struct QueryCorrection: Equatable, Sendable {
    let original: String
    let corrected: String
}

nonisolated struct QueryLexiconEntry: Sendable {
    let folded: String
    let display: String
    let weight: Int
}

/// Corrects a misspelled artist name inside a search query, and only when that is nearly certain:
/// - the words are not already a name we know (the user's library, or any of the 150,000 catalog artists, aliases too),
///   so obscure artists and unusual queries are left alone;
/// - exactly one popular artist is a single typo away (one letter wrong, missing, extra or swapped), the same first
///   letter, and clearly better known than any other candidate;
/// - the query is not just an unfinished name ("radioh" is left as typed), and has no quotes, link or Arabic.
nonisolated enum QueryCorrector {
    static let minimumListeners = 500
    static let libraryWeight = 100_000

    static func correct(_ raw: String, entries: [Character: [QueryLexiconEntry]], isKnown: (String) -> Bool) -> QueryCorrection? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 6, trimmed.count <= 80, !trimmed.contains("\""), !trimmed.contains("://"),
              !trimmed.contains("“"), !SearchFold.hasArabic(trimmed) else { return nil }
        let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        // A token that folds to nothing or to several words ("Jay-Z") is a wall: no span crosses it.
        let folded: [String?] = tokens.map { token in
            let words = SearchFold.words(SearchFold.fold(token))
            return words.count == 1 ? words[0] : nil
        }
        var covered = Set<Int>()
        var best: (start: Int, length: Int, entry: QueryLexiconEntry)?
        for length in stride(from: min(4, tokens.count), through: 1, by: -1) {
            for start in 0...(tokens.count - length) {
                let range = start..<(start + length)
                guard range.allSatisfy({ folded[$0] != nil && !covered.contains($0) }) else { continue }
                let span = range.map { folded[$0]! }.joined(separator: " ")
                if isKnown(span) { covered.formUnion(range); continue }
                let letters = span.replacingOccurrences(of: " ", with: "").count
                guard letters >= (length == 1 ? 7 : 6), let first = span.first, let bucket = entries[first] else { continue }
                if let entry = candidate(for: span, in: bucket), best == nil || length > best!.length || (length == best!.length && entry.weight > best!.entry.weight) {
                    best = (start, length, entry)
                }
            }
        }
        guard let best else { return nil }
        var corrected = tokens
        corrected.replaceSubrange(best.start..<(best.start + best.length), with: [best.entry.display])
        let result = corrected.joined(separator: " ")
        return result == trimmed ? nil : QueryCorrection(original: trimmed, corrected: result)
    }

    /// The one clearly best-known artist a single typo away from `span`, if there is exactly that.
    private static func candidate(for span: String, in bucket: [QueryLexiconEntry]) -> QueryLexiconEntry? {
        let target = span.unicodeScalars.map(\.value)
        var matches: [QueryLexiconEntry] = []
        for entry in bucket where abs(entry.folded.utf8.count - span.utf8.count) <= 1 && entry.folded != span {
            // Still typing: a name that merely continues what was typed is not a typo.
            if entry.folded.hasPrefix(span) { continue }
            if SearchFold.distance(target, entry.folded.unicodeScalars.map(\.value), limit: 1) <= 1 { matches.append(entry) }
        }
        let ranked = matches.sorted { $0.weight > $1.weight }
        guard let top = ranked.first else { return nil }
        // A different name that is nearly as well known makes the typo ambiguous.
        if let second = ranked.dropFirst().first(where: { $0.folded != top.folded }), second.weight * 5 > top.weight { return nil }
        return top
    }
}

/// Library artists must never be "corrected" away; they also count as correction targets.
/// Fed cheaply by the Library screen; never touched at launch.
nonisolated final class QueryProtectedNames: @unchecked Sendable {
    static let shared = QueryProtectedNames()
    private let lock = NSLock()
    private var names: [String: String] = [:]   // folded → as written

    func update(artistCredits: Set<String>) {
        var found: [String: String] = [:]
        for credit in artistCredits {
            for name in LocalSearchIndex.artistNames(in: credit) {
                let key = SearchFold.fold(name)
                if key.count >= 2 { found[key] = name }
            }
        }
        lock.lock(); names = found; lock.unlock()
    }

    var all: [String: String] { lock.lock(); defer { lock.unlock() }; return names }
}

/// Loads the correction lexicon once per installed catalog bundle and answers corrections off the main thread.
actor QueryLexiconStore {
    static let shared = QueryLexiconStore()
    private var bundleID: ObjectIdentifier?
    private var catalog: [Character: [QueryLexiconEntry]] = [:]

    func correction(for raw: String) async -> QueryCorrection? {
        guard let bundle = await RecommendationBundleManager.shared.activeBundle() else { return nil }
        if bundleID != ObjectIdentifier(bundle) {
            var buckets: [Character: [QueryLexiconEntry]] = [:]
            for artist in bundle.popularArtists(minimumListeners: QueryCorrector.minimumListeners) where artist.norm.count >= 6 {
                guard let first = artist.norm.first else { continue }
                buckets[first, default: []].append(QueryLexiconEntry(folded: artist.norm, display: artist.name, weight: artist.listeners))
            }
            catalog = buckets
            bundleID = ObjectIdentifier(bundle)
        }
        let library = QueryProtectedNames.shared.all
        var entries = catalog
        for (folded, display) in library where folded.count >= 6 {
            guard let first = folded.first else { continue }
            entries[first, default: []].append(QueryLexiconEntry(folded: folded, display: display, weight: QueryCorrector.libraryWeight))
        }
        return QueryCorrector.correct(raw, entries: entries) { span in
            library[span] != nil || bundle.artist(name: span) != nil
        }
    }
}

import SwiftUI

/// "Showing results for Radiohead · Search instead for radiohed": the correction is always visible and always undoable.
struct SearchCorrectionNotice: View {
    let correction: QueryCorrection
    let searchOriginal: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Showing results for \(Text(correction.corrected).fontWeight(.semibold).foregroundStyle(ShaudiTheme.dashboardPrimaryText))")
                .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote))
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            Button(action: searchOriginal) {
                Text("Search instead for “\(correction.original)”")
                    .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote).weight(.semibold))
                    .foregroundStyle(ShaudiTheme.accentText)
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
