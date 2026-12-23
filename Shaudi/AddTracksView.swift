//
//  AddTracksView.swift
//  Shaudi
//

import SwiftUI
import SwiftData

/// Picks songs from the Library for one playlist, or brings a new one in from a link.
struct AddTracksView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    @Query(sort: \Track.dateAdded, order: .reverse)
    private var libraryTracks: [Track]
    @Query(sort: \Playlist.dateCreated, order: .reverse)
    private var playlists: [Playlist]

    let playlist: Playlist

    @StateObject private var search = LocalSearchModel()
    @State private var selection: Set<PersistentIdentifier> = []
    @State private var isShowingNewTrack = false

    var body: some View {
        let present = Set(playlist.tracks.map(\.persistentModelID))
        let shown = search.matching(libraryTracks)
        NavigationStack {
            List {
                LibrarySearchField(model: search, prompt: "Search your Library")
                    .pageRow(top: 8, bottom: 10)

                Button { isShowingNewTrack = true } label: {
                    HStack(spacing: 14) {
                        Image(systemName: "link")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(ShaudiTheme.accentText)
                            .frame(width: 50, height: 50)
                            .background(ShaudiTheme.dashboardCard, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        Text("Add from a YouTube link")
                            .font(ShaudiTheme.bodyFont(size: 17, relativeTo: .headline))
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .pageRow(top: 7, bottom: 7)

                if libraryTracks.isEmpty {
                    QuietNote(
                        systemImage: "music.note", title: "Your Library is empty",
                        message: "Songs you save from Search appear here. You can also add one from a link."
                    )
                    .pageRow()
                } else if shown.isEmpty {
                    QuietNote(systemImage: "magnifyingglass", title: "Nothing in your Library matches", message: "Try another title or artist.")
                        .pageRow()
                }

                ForEach(shown) { track in
                    let isPresent = present.contains(track.persistentModelID)
                    let isChosen = selection.contains(track.persistentModelID)
                    Button { toggle(track) } label: {
                        HStack(spacing: 4) {
                            SongRowLabel(track: track, note: isPresent ? "Already in this playlist" : nil)
                            Image(systemName: isPresent || isChosen ? "checkmark.circle.fill" : "circle")
                                .font(.title2)
                                .foregroundStyle(isChosen ? ShaudiTheme.accentText : ShaudiTheme.dashboardSecondaryText)
                                .accessibilityHidden(true)
                        }
                        .opacity(isPresent ? 0.6 : 1)
                    }
                    .buttonStyle(.plain)
                    .disabled(isPresent)
                    .accessibilityAddTraits(isChosen ? .isSelected : [])
                    .pageRow()
                }
            }
            .listStyle(.plain)
            .scrollDismissesKeyboard(.immediately)
            .bottomAction {
                Button(selection.count == 1 ? "Add 1 Song" : (selection.isEmpty ? "Add Songs" : "Add \(selection.count) Songs")) {
                    addSelectedTracks()
                    dismiss()
                }
                .buttonStyle(MainButtonStyle())
                .disabled(selection.isEmpty)
            }
            .sensoryFeedback(.selection, trigger: selection)
            .shaudiSheet()
            .shaudiTitle("Add songs")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .onAppear {
                LocalSearchIndexCache.shared.update(
                    tracks: libraryTracks, playlists: playlists, stations: RadioStationStore.shared.stations
                )
            }
            .sheet(isPresented: $isShowingNewTrack) {
                TrackEditorView(title: "From a link", actionTitle: "Add Song", onSave: create)
            }
        }
    }

    private func create(_ request: TrackEditorView.SaveRequest) -> String? {
        if let existingTrack = libraryTracks.first(where: { $0.youtubeVideoID == request.youtubeVideo.id }) {
            guard !isAlreadyAdded(existingTrack) else {
                return "This song is already in the playlist."
            }

            add(existingTrack)
            return nil
        }

        guard let metadata = request.metadata else {
            return "Shaudi hasn’t found this video yet. Check the link and try again."
        }

        let track = Track(
            title: metadata.title,
            youtubeURL: request.youtubeVideo.url,
            youtubeVideoID: request.youtubeVideo.id,
            channelTitle: metadata.channelTitle,
            thumbnailURL: metadata.thumbnailURL,
            duration: metadata.duration,
            metadataLastRefreshed: .now
        )

        modelContext.insert(track)
        add(track)
        return nil
    }

    private func isAlreadyAdded(_ track: Track) -> Bool {
        playlist.tracks.contains { $0 === track }
    }

    private func toggle(_ track: Track) {
        if selection.remove(track.persistentModelID) == nil { selection.insert(track.persistentModelID) }
    }

    private func addSelectedTracks() {
        for track in libraryTracks where selection.contains(track.persistentModelID) {
            add(track)
        }
    }

    private func add(_ track: Track) {
        guard !isAlreadyAdded(track) else {
            return
        }

        playlist.tracks.append(track)
    }
}
