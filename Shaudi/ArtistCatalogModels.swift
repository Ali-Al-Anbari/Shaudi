//
//  ArtistCatalogModels.swift
//  Shaudi
//

import Foundation

// What Shaudi knows about an artist's work. IDs name their source: "dz:" Deezer, "it:" iTunes, "mb:" the catalog on the
// device. Nothing is identified by a name alone: two artists may share one.

nonisolated struct ArtistRef: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let name: String
    /// What tells this artist from others of that name: "1.2K fans, 5 releases".
    var note: String?
    var photo: URL?
    var fans: Int?

    init(deezerID: Int, name: String, note: String? = nil, photo: URL? = nil, fans: Int? = nil) {
        id = "dz:\(deezerID)"
        self.name = name
        self.note = note
        self.photo = photo
        self.fans = fans
    }

    init(mbid: UUID, name: String) {
        id = "mb:\(mbid.uuidString.lowercased())"
        self.name = name
    }

    var deezerID: Int? { id.hasPrefix("dz:") ? Int(id.dropFirst(3)) : nil }
    var mbid: UUID? { id.hasPrefix("mb:") ? UUID(uuidString: String(id.dropFirst(3))) : nil }
}

/// An artist as a song names them. `song` helps to find the right one of several with that name.
nonisolated struct ArtistCredit: Hashable, Identifiable, Sendable {
    let name: String
    var song: String?
    var artist: ArtistRef?
    var id: Self { self }

    init(name: String, song: String? = nil) {
        self.name = name
        self.song = song
    }

    init(_ artist: ArtistRef) {
        name = artist.name
        self.artist = artist
    }

    init(_ credit: CatalogArtistCredit, song: String?) {
        name = credit.name
        artist = credit.artist
        self.song = credit.artist == nil ? song : nil
    }
}

nonisolated struct CatalogArtistCredit: Codable, Hashable, Sendable {
    /// nil when only the name is known.
    let artist: ArtistRef?
    let name: String
    /// What stands between this name and the next: " feat. ".
    var join = ""

    init(_ artist: ArtistRef) {
        self.artist = artist
        name = artist.name
    }

    init(name: String) {
        artist = nil
        self.name = name
    }

    /// "Future & Metro Boomin feat. Kendrick Lamar"
    static func credits(main: [CatalogArtistCredit], guests: [CatalogArtistCredit]) -> [CatalogArtistCredit] {
        func joined(_ list: [CatalogArtistCredit], last: String) -> [CatalogArtistCredit] {
            list.enumerated().map { index, credit in
                var credit = credit
                credit.join = index == list.count - 1 ? last : index == list.count - 2 ? " & " : ", "
                return credit
            }
        }
        return joined(main, last: guests.isEmpty ? "" : " feat. ") + joined(guests, last: "")
    }

    /// The guests a title names in brackets.
    static func guests(in title: String) -> [String] {
        guard let match = title.firstMatch(of: /(?i)[\(\[]\s*(?:feat\.?|ft\.?|featuring|with)\s+([^\)\]]+)[\)\]]/) else { return [] }
        return String(match.1).replacing(/(?i)tyler, the creator/, with: "Tyler\u{1F}The Creator")
            .split(separator: /\s*(?:,|&)\s*/).map { $0.replacing("\u{1F}", with: ", ").trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}

nonisolated extension [CatalogArtistCredit] {
    var line: String { map { $0.name + $0.join }.joined().trimmingCharacters(in: .whitespaces) }
}

/// One recording: this studio take, this live version, this remix.
nonisolated struct CatalogSong: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let title: String
    let artists: [CatalogArtistCredit]
    var length: TimeInterval?
    /// The album it is shown with.
    var albumID: String?
    var albumTitle: String?
    var coverURL: URL?
    var date: String?
    /// Set for a song on a live record, whose title may not say so.
    var isLive: Bool?
    var isrc: String?

    var artistLine: String { artists.line }
    var leadArtist: String { artists.first?.name ?? "" }
    var identity: SongIdentity { SongIdentity(artist: leadArtist, title: title) }

    /// Without words that name the pressing and not the recording: "That's All" for "That's All (Platinum Collection Version)".
    static func plain(_ title: String) -> String {
        let pattern = #"(?i)\s*[\(\[](?:[^\)\]]*\bcollection version|(?:explicit|clean|album) version|bonus track|(?:music )?from [^\)\]]*|(?:19|20)\d{2} (?:(?:stereo |mono )?mix|master))[\)\]]"#
        let plain = GraphTitle.display(title.replacingOccurrences(of: pattern, with: "", options: .regularExpression))
        return plain.isEmpty ? title : plain
    }
}

nonisolated enum CatalogKind: String, CaseIterable, Codable, Sendable {
    case albums = "Albums"
    case singles = "Singles & EPs"
    case compilations = "Compilations"
    case live = "Live"

    /// Deezer files live records, archives and best-ofs under "album"; their titles tell them apart.
    init(type: String?, title: String) {
        switch type {
        case "single", "ep": self = .singles
        case _ where Self.isLive(title): self = .live
        case "compile": self = .compilations
        default: self = Self.isCollection(title) ? .compilations : .albums
        }
    }

    /// "Genesis Live" and "Seconds Out (Live)", not "Long Live" or "Live Your Life".
    static func isLive(_ title: String) -> Bool {
        title.range(
            of: #"(?i)[\(\[][^\)\]]*\blive\b|\blive (?:at|from|over|on|recordings?|sessions?|versions?)\b|(?:^|[:,\-–] )live in\b|(?<!long )(?<!\bi )(?<!\bwe )(?<!\bto )\blive(?: [\(\[].*)?$|^live\b[^a-z]*$|\bunplugged\b|\bin concert\b"#,
            options: .regularExpression
        ) != nil
    }

    private static func isCollection(_ title: String) -> Bool {
        ArtworkIdentityMatcher.isCompilationAlbum(title) || title.contains(
            /(?i)\b(?:archive|box ?set|the (?:early|later) years|demos|rarities|b-sides|8-tracks|platinum collection|r-kive|the highlights|the hits|backtracks|bonfire|great dance songs)\b|\w\/ation\b/
        )
    }
}

nonisolated struct CatalogAlbum: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let title: String
    let artists: [CatalogArtistCredit]
    let kind: CatalogKind
    /// "Album", "EP", "Single".
    var type: String?
    /// "2020-03-20"; nil when the catalog gives none that can be true.
    var date: String?
    var coverURL: URL?
    var fans = 0
    var isExplicit = false
    /// All editions with this one first, once they are grouped; empty when there is only this one.
    var editions: [CatalogAlbum] = []

    var deezerID: Int? { id.hasPrefix("dz:") ? Int(id.dropFirst(3)) : nil }
    var year: String? { date.flatMap { $0.count >= 4 ? String($0.prefix(4)) : nil } }

    // MARK: Editions

    private nonisolated static let editionPattern = #"(?i)\s*(?:[\(\[]\s*(?:[^\)\]]*\b(?:deluxe|expanded|anniversary|remaster(?:ed)?|bonus|collector'?s|special|complete|tour|commentary|instrumentals?|sped up|slowed|explicit|clean|edited|alternate world|og version|original)\b[^\)\]]*|(?:19|20)\d{2} (?:stereo |mono )?(?:re)?mix|(?:19|20)\d{2} master)\s*[\)\]]|\s[-–]\s(?:super )?(?:deluxe|expanded|remastered)(?: edition| version)?$)"#

    /// The album whatever its edition: "After Hours" for "After Hours (Deluxe)".
    var baseTitle: String {
        let base = title.replacingOccurrences(of: Self.editionPattern, with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        return base.isEmpty ? title : base
    }

    /// "Deluxe", "2007 Remaster"; nil for the plain album.
    var edition: String? {
        guard baseTitle != title, let range = title.range(of: Self.editionPattern, options: .regularExpression) else { return nil }
        let text = title[range].trimmingCharacters(in: CharacterSet(charactersIn: " ()[]-–"))
        return text.isEmpty ? nil : text
    }

    private var isDerived: Bool { title.contains(/(?i)\b(?:commentary|instrumentals?|sped up|slowed|karaoke|clean|edited)\b/) }

    /// One entry for each album, newest first; its other editions are chosen on its page. The plain album stands for the
    /// others and dates them, so that a new remaster is not taken for new music.
    static func grouped(_ all: [CatalogAlbum]) -> [CatalogAlbum] {
        Dictionary(grouping: all) { "\($0.kind.rawValue)\u{1F}\(SongNormalization.text($0.baseTitle))" }.values.map { group in
            let sorted = group.sorted { a, b in
                if a.isDerived != b.isDerived { return b.isDerived }
                if (a.edition == nil) != (b.edition == nil) { return a.edition == nil }
                if a.isExplicit != b.isExplicit { return a.isExplicit }
                return (a.fans, b.id) > (b.fans, a.id)
            }
            var seen = Set<String>()
            let editions = sorted.filter { seen.insert(SongNormalization.text($0.edition ?? "")).inserted }
            var album = editions[0]
            album.date = group.compactMap(\.date).min()
            album.editions = editions.count > 1 ? editions : []
            return album
        }
        .sorted { ($0.date ?? "", $0.fans, $0.id) > ($1.date ?? "", $1.fans, $1.id) }
    }

    /// The songs of the newest singles beside `latest`, named by the singles themselves; nothing more is asked for until one plays.
    static func recentSongs(in albums: [CatalogAlbum], besides latest: CatalogAlbum?, now: Date = .now) -> [CatalogSong] {
        let format = Date.ISO8601FormatStyle().year().month().day()
        let today = now.formatted(format), since = now.addingTimeInterval(-548 * 86_400).formatted(format)
        return albums.filter { album in
            album.type == "Single" && album.isNewMusic && album.id != latest?.id && album.date.map { $0 >= since && $0 <= today } == true && !album.title.contains(" / ")
        }
        .map { album in
            let guests = CatalogArtistCredit.guests(in: album.title)
            return CatalogSong(
                id: "single:" + album.id, title: guests.isEmpty ? album.title : SongNormalization.removingFeaturedArtistCredit(from: album.title),
                artists: CatalogArtistCredit.credits(main: album.artists, guests: guests.map(CatalogArtistCredit.init(name:))),
                albumID: album.id, albumTitle: album.title, coverURL: album.coverURL, date: album.date
            )
        }
    }

    /// Neither an old recording once more nor another cut of a song.
    private var isNewMusic: Bool {
        (kind == .albums || kind == .singles) && !title.contains(
            /(?i)\b(?:remaster(?:ed)?|anniversary|live|tour|(?:re)?mix(?:es)?|demo|edit|early version|instrumentals?|sped up|slowed|nightcore|chopped)\b/
        )
    }

    /// The newest music: nothing announced, and of one week's releases the largest.
    static func latest(in albums: [CatalogAlbum], today: String = Date.now.formatted(.iso8601.year().month().day())) -> CatalogAlbum? {
        let new = albums.filter { album in album.isNewMusic && album.date.map { $0 <= today } == true }
        guard let newest = new.max(by: { ($0.date ?? "") < ($1.date ?? "") }), let day = newest.date?.day else { return nil }
        let sizes = ["Album": 2, "EP": 1]
        return new.filter { $0.date?.day.map { day.timeIntervalSince($0) < 7 * 86_400 } == true }
            .max { (sizes[$0.type ?? ""] ?? 0, $0.date ?? "") < (sizes[$1.type ?? ""] ?? 0, $1.date ?? "") }
    }
}

private nonisolated extension String {
    var day: Date? { try? Date(self, strategy: .iso8601.year().month().day()) }
}
