//
//  LibraryTracks.swift
//  Shaudi
//

import Foundation
import SwiftData

func mostPlayedTracks(from tracks: [Track]) -> [Track] {
    tracks.sorted { first, second in
        if first.playCount != second.playCount {
            return first.playCount > second.playCount
        }

        if first.totalListenedDuration != second.totalListenedDuration {
            return first.totalListenedDuration > second.totalListenedDuration
        }

        switch (first.lastPlayedAt, second.lastPlayedAt) {
        case let (firstDate?, secondDate?) where firstDate != secondDate:
            return firstDate > secondDate
        case (.some, .none):
            return true
        case (.none, .some):
            return false
        default:
            break
        }

        return titleComesBefore(first, second)
    }
}

func titleComesBefore(_ first: Track, _ second: Track) -> Bool {
    let titleOrder = first.title.localizedCaseInsensitiveCompare(second.title)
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
