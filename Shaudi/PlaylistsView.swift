//
//  PlaylistsView.swift
//  Shaudi
//

import SwiftData
import SwiftUI

struct PlaylistsView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var appearanceSettings: AppearanceSettings

    @Query(sort: \Playlist.dateCreated, order: .reverse)
    private var playlists: [Playlist]

    @State private var openPlaylist: Playlist?
    @State private var playlistToDelete: Playlist?
    /// Kept apart, because the question is still drawn while the playlist is already gone.
    @State private var nameToDelete = ""
    @State private var isAskingToDelete = false
    @State private var isShowingNewPlaylist = false
    @State private var isShowingYouTubePlaylistImport = false
    @State private var didPruneOrphanedRejections = false
    @Namespace private var covers

    /// The playlist played last lies on top; the others follow, newest first.
    private var shelf: [Playlist] {
        guard let last = playlists.max(by: { ($0.lastPlayedAt ?? .distantPast) < ($1.lastPlayedAt ?? .distantPast) }),
              last.lastPlayedAt != nil
        else { return playlists }
        return [last] + playlists.filter { $0 !== last }
    }

    var body: some View {
        NavigationStack {
            shelfList
                .pageRoom()
                .toolbarVisibility(.hidden, for: .navigationBar)
                .navigationDestination(item: $openPlaylist) { playlist in
                    PlaylistDetailView(playlist: playlist)
                        .navigationTransition(.zoom(sourceID: playlist.persistentModelID, in: covers))
                }
        }
        .onAppear {
            guard !didPruneOrphanedRejections else { return }
            didPruneOrphanedRejections = true
            let validKeys = Set(playlists.map(PlaylistRejectionStore.playlistKey))
            PlaylistRejectionStore.shared.pruneOrphanedRejections(keeping: validKeys)
        }
        .sheet(isPresented: $isShowingNewPlaylist) {
            NameSheet(title: "New playlist", actionTitle: "Create") { name in
                modelContext.insert(Playlist(name: name))
            }
        }
        .sheet(isPresented: $isShowingYouTubePlaylistImport) {
            YouTubePlaylistImportView()
        }
        .alert(
            "Delete “\(nameToDelete)”?",
            isPresented: $isAskingToDelete, presenting: playlistToDelete
        ) { playlist in
            Button("Delete", role: .destructive) { withAnimation { deletePlaylist(playlist, in: modelContext) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Its songs stay in your Library.")
        }
        .tint(appearanceSettings.primaryTextColor)
    }

    private var shelfList: some View {
        List {
            PageTitle(title: "Playlists") {
                Menu {
                    Button("New Playlist", systemImage: "plus") { isShowingNewPlaylist = true }
                    Button("Import YouTube Playlist", systemImage: "square.and.arrow.down") { isShowingYouTubePlaylistImport = true }
                } label: {
                    PageAction(title: "New Playlist or Import", systemImage: "plus")
                }
            }
            .pageRow(bottom: 5)

            if playlists.isEmpty {
                VStack(spacing: 0) {
                    QuietNote(
                        systemImage: "heart",
                        title: "No playlists yet",
                        message: "Give one a name, put songs in it, add a picture you both know.",
                        actionTitle: "New Playlist"
                    ) { isShowingNewPlaylist = true }
                    Button("Import YouTube Playlist") { isShowingYouTubePlaylistImport = true }
                        .buttonStyle(QuietButtonStyle())
                }
                .padding(.top, 60)
                .pageRow(top: 5, bottom: 5)
            }

            ForEach(Array(shelf.enumerated()), id: \.element.persistentModelID) { index, playlist in
                PlaylistShelfRow(playlist: playlist, isOpen: index == 0, covers: covers) { openPlaylist = playlist }
                    .pageRow(top: 5, bottom: 5)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        // Not marked destructive: that role would take the row away before the question is answered.
                        Button("Delete", systemImage: "trash") { askToDelete(playlist) }
                            .tint(ShaudiTheme.danger)
                    }
                    .contextMenu {
                        Button("Delete Playlist", systemImage: "trash", role: .destructive) { askToDelete(playlist) }
                    }
            }
        }
        .listStyle(.plain)
        .environment(\.defaultMinListRowHeight, 1)
    }

    private func askToDelete(_ playlist: Playlist) {
        playlistToDelete = playlist
        nameToDelete = playlist.name
        isAskingToDelete = true
    }
}
