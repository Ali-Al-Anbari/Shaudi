//
//  SongMenu.swift
//  Shaudi
//

import SwiftData
import SwiftUI

// What can be done with a saved song is the same wherever it is listed: one menu, and one place that opens what the menu
// leads to.

@MainActor @Observable
final class SongRouter {
    enum Sheet: Identifiable {
        case edit(Track), trim(Track), addToPlaylist(Track)

        var id: String {
            switch self {
            case .edit(let track): "edit \(track.youtubeVideoID)"
            case .trim(let track): "trim \(track.youtubeVideoID)"
            case .addToPlaylist(let track): "playlists \(track.youtubeVideoID)"
            }
        }
    }

    var info: Track?
    var sheet: Sheet?
    var isAskingToDelete = false
    private(set) var songToDelete: Track?
    /// Kept apart, because the question is still drawn while the song is already gone.
    private(set) var nameToDelete = ""

    func askToDelete(_ track: Track) {
        songToDelete = track
        nameToDelete = track.displayTitle
        isAskingToDelete = true
    }
}

/// The menu of a saved song.
struct SongMenuItems: View {
    let track: Track
    let router: SongRouter
    /// Set inside a playlist, where the last entry takes the song out instead of deleting it.
    var removeFromPlaylist: (() -> Void)?

    var body: some View {
        Button("Show Info", systemImage: "info.circle") { router.info = track }
        Button("Trim Song", systemImage: "scissors") { router.sheet = .trim(track) }
        Button("Edit Song", systemImage: "pencil") { router.sheet = .edit(track) }
        Button("Add to Playlist", systemImage: "text.badge.plus") { router.sheet = .addToPlaylist(track) }
        QueueMenuItems { track }

        Divider()

        RadioSongMenuItems(track: track)

        Divider()

        if let removeFromPlaylist {
            Button("Remove from Playlist", systemImage: "minus.circle", role: .destructive, action: removeFromPlaylist)
        } else {
            Button("Delete from Library", systemImage: "trash", role: .destructive) { router.askToDelete(track) }
        }
    }
}

/// "Play Next" and "Add to Queue" for any song. Both need a current song to queue behind, and both say what they did.
struct QueueMenuItems: View {
    let track: () -> Track
    @EnvironmentObject private var playbackManager: PlaybackManager

    var body: some View {
        Group {
            Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
                let song = track()
                playbackManager.playNext(song)
                RadioStationStore.shared.notice = "“\(song.displayTitle)” plays next"
            }
            Button("Add to Queue", systemImage: "text.line.last.and.arrowtriangle.forward") {
                let song = track()
                playbackManager.addToQueue(song)
                RadioStationStore.shared.notice = "“\(song.displayTitle)” is in the queue"
            }
        }
        .disabled(playbackManager.currentPlayableTrack == nil)
    }
}

private struct SongRoutes: ViewModifier {
    @Bindable var router: SongRouter
    let queue: () -> [Track]
    let origin: PlaybackOrigin
    let here: ArtistRef?
    @Environment(\.modelContext) private var modelContext

    func body(content: Content) -> some View {
        content
            .modifier(CatalogRoutes(here: here))
            .navigationDestination(item: $router.info) { track in
                TrackDetailView(track: track, queue: queue(), playbackOrigin: origin)
            }
            .sheet(item: $router.sheet) { sheet in
                switch sheet {
                case .edit(let track): SongEditorView(track: track)
                case .trim(let track): TrackTrimEditorView(track: track)
                case .addToPlaylist(let track): AddToPlaylistSheet(track: track)
                }
            }
            .alert(
                "Delete “\(router.nameToDelete)”?",
                isPresented: $router.isAskingToDelete, presenting: router.songToDelete
            ) { track in
                Button("Delete", role: .destructive) { deleteTrackFromLibrary(track, in: modelContext) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("The song leaves your Library and every playlist it is in.")
            }
    }
}

extension View {
    /// Everything a song's menu can open, for a screen that lists songs.
    func songRoutes(_ router: SongRouter, origin: PlaybackOrigin, here: ArtistRef? = nil, queue: @escaping () -> [Track]) -> some View {
        modifier(SongRoutes(router: router, queue: queue, origin: origin, here: here))
    }
}
