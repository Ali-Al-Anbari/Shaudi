//
//  ArtistCatalogModels.swift
//  Shaudi
//

import Foundation

// What Shaudi knows about an artist's work. Everything is identified by MusicBrainz IDs, never by a name: two artists may
// share a name, and two recordings may share a title.

/// An artist who has been told apart from everyone with the same name.
nonisolated struct ArtistRef: Codable, Hashable, Identifiable, Sendable {
    let id: UUID
    let name: String
    /// What tells this artist from others of that name: "UK drum & bass producer".
    var note: String?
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
}

nonisolated struct CatalogArtistCredit: Codable, Hashable, Sendable {
    let id: UUID
    let name: String
    /// What stands between this name and the next: " feat. ".
    let join: String

    var ref: ArtistRef { ArtistRef(id: id, name: name) }
}

nonisolated extension [CatalogArtistCredit] {
    var line: String { map { $0.name + $0.join }.joined().trimmingCharacters(in: .whitespaces) }
}

/// One recording: this studio take, this live version, this remix.
nonisolated struct CatalogSong: Codable, Hashable, Identifiable, Sendable {
    /// The MusicBrainz recording.
    let id: UUID
    let title: String
    let artists: [CatalogArtistCredit]
    var length: TimeInterval?
    /// The album (release group) it is shown with.
    var albumID: UUID?
    var albumTitle: String?
    var date: String?
    /// Set for a song on a live record, whose title does not say so.
    var isLive: Bool?
    /// YouTube Music entries MusicBrainz links to exactly this recording.
    var videoIDs: [String]?

    var artistLine: String { artists.line }
    var leadArtist: String { artists.first?.name ?? "" }
    var coverURL: URL? { albumID.map(CatalogAlbum.coverURL) }
    var identity: SongIdentity { SongIdentity(artist: leadArtist, title: title) }
}

nonisolated enum CatalogKind: String, CaseIterable, Codable, Sendable {
    case albums = "Albums"
    case singles = "Singles & EPs"
    case compilations = "Compilations"
    case live = "Live"

    init(primary: String?, secondary: [String]) {
        if secondary.contains("Live") || primary == "Broadcast" {
            self = .live
        } else if secondary.contains(where: ["Compilation", "Interview", "Audiobook", "Spokenword", "Audio drama"].contains) {
            self = .compilations
        } else {
            switch primary {
            case "Album": self = .albums
            case "Single", "EP": self = .singles
            default: self = .compilations
            }
        }
    }
}

/// A release group: the album itself, whatever its editions.
nonisolated struct CatalogAlbum: Codable, Hashable, Identifiable, Sendable {
    let id: UUID
    let title: String
    let artists: [CatalogArtistCredit]
    let kind: CatalogKind
    /// "Album", "EP", "Single".
    let type: String?
    /// First release: "2020-03-20", "1973-03" or "1973".
    let date: String?

    var year: String? { date.flatMap { $0.count >= 4 ? String($0.prefix(4)) : nil } }
    var coverURL: URL { Self.coverURL(id) }

    static func coverURL(_ id: UUID) -> URL {
        URL(string: "https://coverartarchive.org/release-group/\(id.uuidString.lowercased())/front-500")!
    }
}

/// One track list the album was released with.
nonisolated struct CatalogEdition: Codable, Hashable, Identifiable, Sendable {
    /// The MusicBrainz release.
    let id: UUID
    let title: String
    let note: String?
    let date: String?
    let country: String?
    let discs: [[CatalogSong]]

    var songs: [CatalogSong] { discs.flatMap(\.self) }
    var year: String? { date.flatMap { $0.count >= 4 ? String($0.prefix(4)) : nil } }
}

nonisolated struct ArtistPhoto: Codable, Hashable, Sendable {
    let url: URL
    /// Who took it and under which licence; shown wherever the photo is.
    let author: String?
    let license: String?
    let page: URL?

    var credit: String { [author.map { "Photo by \($0)" } ?? "Photo", license].compactMap(\.self).joined(separator: ", ") }

    /// Wikimedia keeps ready-made widths; a small picture need not load the large one.
    var smallURL: URL { URL(string: url.absoluteString.replacingOccurrences(of: "/960px-", with: "/330px-")) ?? url }
}
