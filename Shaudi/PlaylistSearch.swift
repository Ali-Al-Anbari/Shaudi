//
//  PlaylistSearch.swift
//  Shaudi
//

import Foundation

/// Finds songs within one playlist by title or artist. It has nothing to do with the Library's search or YouTube's: it looks
/// at the songs it is given, at once and on the device, and leaves them in their order.
final class PlaylistSearch {
    /// Each song's words, prepared once for the page instead of with every letter.
    private var prepared: [String: [PreparedField]] = [:]

    func songs(in tracks: [Track], matching text: String) -> [Track] {
        let query = PreparedQuery(text)
        guard !query.isEmpty else { return tracks }
        let songs = tracks.map { ($0, fields(of: $0)) }
        func matches(fuzzy: Bool) -> [Track] {
            songs.filter { SearchMatcher.score(query, fields: $0.1, fuzzy: fuzzy) >= 50 }.map(\.0)
        }
        // Typing errors are forgiven only when nothing is spelled that way.
        let exact = matches(fuzzy: false)
        return exact.isEmpty ? matches(fuzzy: true) : exact
    }

    private func fields(of track: Track) -> [PreparedField] {
        let title = track.displayTitle, artist = track.displayArtist ?? ""
        let key = title + "\u{1F}" + artist
        if let known = prepared[key] { return known }
        let fields = [PreparedField(title), PreparedField(artist)]
        prepared[key] = fields
        return fields
    }
}
