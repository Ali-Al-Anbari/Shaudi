//
//  LibraryTracks.swift
//  Shaudi
//

import Foundation
import SwiftData

/// The order the listener chose for their Library: how the Collection is shown, and how the Library plays on from a song.
enum LibrarySort: String, CaseIterable, Identifiable {
    case mostPlayed = "mostPlayed"
    case mostListened = "mostListened"
    case recentlyPlayed = "recentlyPlayed"
    case dateAdded = "dateAdded"
    case alphabetical = "alphabetical"

    var id: Self { self }

    var displayName: String {
        switch self {
        case .mostPlayed: return "Most Played"
        case .mostListened: return "Most Listened"
        case .recentlyPlayed: return "Recently Played"
        case .dateAdded: return "Date Added"
        case .alphabetical: return "A–Z"
        }
    }

    /// How the order reads after a number of songs.
    var phrase: String {
        switch self {
        case .mostPlayed: "most played first"
        case .mostListened: "most listened first"
        case .recentlyPlayed: "last played first"
        case .dateAdded: "newest first"
        case .alphabetical: "from A to Z"
        }
    }

    init?(rawValue: String) {
        switch rawValue {
        case "mostPlayed", "Most Played":
            self = .mostPlayed
        case "mostListened", "Most Listened":
            self = .mostListened
        case "recentlyPlayed", "Recently Played":
            self = .recentlyPlayed
        case "dateAdded", "Date Added":
            self = .dateAdded
        case "alphabetical", "A–Z":
            self = .alphabetical
        default:
            self = .mostPlayed
        }
    }

    static let defaultsKey = "shaudi.collection.sortOption"

    static var selected: Self {
        UserDefaults.standard.string(forKey: defaultsKey).flatMap(Self.init(rawValue:)) ?? .mostPlayed
    }

    func sorted(_ tracks: [Track]) -> [Track] {
        tracks.sorted { first, second in
            switch self {
            case .mostPlayed:
                if first.playCount != second.playCount {
                    return first.playCount > second.playCount
                }
                if first.totalListenedDuration != second.totalListenedDuration {
                    return first.totalListenedDuration > second.totalListenedDuration
                }
                if let lastPlayedComparison = sortLastPlayedDate(first, second) {
                    return lastPlayedComparison
                }
            case .mostListened:
                if first.totalListenedDuration != second.totalListenedDuration {
                    return first.totalListenedDuration > second.totalListenedDuration
                }
                if first.playCount != second.playCount {
                    return first.playCount > second.playCount
                }
                if let lastPlayedComparison = sortLastPlayedDate(first, second) {
                    return lastPlayedComparison
                }
            case .recentlyPlayed:
                if let lastPlayedComparison = sortLastPlayedDate(first, second) {
                    return lastPlayedComparison
                }
                if first.playCount != second.playCount {
                    return first.playCount > second.playCount
                }
            case .dateAdded:
                if first.dateAdded != second.dateAdded {
                    return first.dateAdded > second.dateAdded
                }
            case .alphabetical:
                break
            }

            return titleComesBefore(first, second)
        }
    }

    private func sortLastPlayedDate(_ first: Track, _ second: Track) -> Bool? {
        switch (first.lastPlayedAt, second.lastPlayedAt) {
        case let (firstDate?, secondDate?) where firstDate != secondDate:
            return firstDate > secondDate
        case (.some, .none):
            return true
        case (.none, .some):
            return false
        default:
            return nil
        }
    }
}

func titleComesBefore(_ first: Track, _ second: Track) -> Bool {
    let titleOrder = first.displayTitle.localizedCaseInsensitiveCompare(second.displayTitle)
    if titleOrder != .orderedSame {
        return titleOrder == .orderedAscending
    }

    return first.youtubeVideoID < second.youtubeVideoID
}

func deleteTrackFromLibrary(_ track: Track, in modelContext: ModelContext) {
    if let coverID = track.customCoverID {
        ArtworkStorage.deleteTrackCover(for: coverID)
    }

    let containingPlaylists = track.playlists
    for playlist in containingPlaylists {
        playlist.tracks.removeAll { $0 === track }
    }

    modelContext.delete(track)
}

extension PersistentModel {
    /// Deleted: nothing of it may be read any more.
    var isGone: Bool { isDeleted || modelContext == nil }
}
