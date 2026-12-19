//
//  RadioActions.swift
//  Shaudi
//

import SwiftUI
import UIKit

@MainActor
enum RadioActions {
    /// Starts a station from the song and plays it now. The same song is the same station, so this reopens it.
    static func start(_ song: RadioSongRef, store: RadioStationStore = .shared, playback: PlaybackManager) {
        let station = store.station(seededBy: song.identity, videoID: song.videoID, artworkURL: song.artworkURL)
        RadioLauncher.play(station, resume: false, store: store, playback: playback)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    /// Makes the song a permanent seed of the station; a playing station follows without restarting.
    static func add(_ song: RadioSongRef, to station: RadioStation, store: RadioStationStore = .shared) {
        let name = station.displayName
        if station.hasSeed(song.identity) {
            store.notice = "“\(song.identity.title)” is already part of \(name)"
        } else if station.seeds.count >= RadioStation.maximumSeeds {
            store.notice = "\(name) already has \(RadioStation.maximumSeeds) songs"
        } else if store.addSeed(song.radioSeed, to: station.id) {
            store.notice = "Added to \(name)"
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
    }

    /// A station for a playlist: its representative songs, one per musical direction the playlist has.
    @discardableResult
    static func station(for playlist: Playlist, store: RadioStationStore = .shared) -> RadioStation? {
        let tracks = playlist.tracksInPlaybackOrder
        let anchors = PlaylistVibeProfile.build(from: tracks).representativeAnchors
        let artwork = Dictionary(tracks.map { ($0.youtubeVideoID, $0.thumbnailURL) }, uniquingKeysWith: { first, _ in first })
        let seeds = anchors.map { anchor in
            RadioSeed(artist: anchor.cleanedArtist, title: anchor.cleanedTitle, videoID: anchor.youtubeVideoID,
                      artworkURL: artwork[anchor.youtubeVideoID] ?? nil)
        }
        return store.station(seededBy: seeds, name: "\(playlist.name) Radio")
    }
}
