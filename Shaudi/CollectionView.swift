//
//  CollectionView.swift
//  Shaudi
//

import SwiftData
import SwiftUI

struct CollectionView: View {
    private enum FilterOption: String, CaseIterable, Identifiable {
        case allSongs = "All Songs"
        case played = "Played"
        case neverPlayed = "Never Played"

        var id: Self { self }

        func phrase(count: Int) -> String {
            let songs = count == 1 ? "1 song" : "\(count) songs"
            return switch self {
            case .allSongs: songs
            case .played: "\(songs) you have played"
            case .neverPlayed: "\(songs) you haven’t played yet"
            }
        }
    }

    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var playbackManager: PlaybackManager
    @StateObject private var viewport = PreResolutionViewport(owner: "collection", context: .artist, priority: .background)

    @Query(sort: \Track.dateAdded, order: .reverse)
    private var tracks: [Track]
    @Query(sort: \Playlist.dateCreated, order: .reverse)
    private var playlists: [Playlist]

    @StateObject private var search = LocalSearchModel()
    @State private var router = SongRouter()
    @State private var isSelecting = false
    @State private var selection: Set<PersistentIdentifier> = []
    @State private var isShowingDeleteConfirmation = false
    @AppStorage(LibrarySort.defaultsKey) private var sortOption: LibrarySort = .mostPlayed
    @State private var filterOption: FilterOption = .allSongs
    /// So a search that was emptied stays empty after a visit to a song's page.
    @State private var hasAppeared = false
    private let initialSearch: String

    init(initialSearch: String = "") {
        self.initialSearch = initialSearch
    }

    /// The collection as sorted and filtered. Searching narrows what is shown, but playback goes on through all of this.
    private var arrangedTracks: [Track] {
        sortOption.sorted(tracks.filter(matchesFilter))
    }

    var body: some View {
        let arranged = arrangedTracks
        let shown = search.matching(arranged)
        List {
            PageTitle(title: "My Collection") {
                if !tracks.isEmpty {
                    Button(isSelecting ? "Done" : "Select") {
                        withAnimation(.easeOut(duration: 0.18)) { isSelecting.toggle() }
                        selection.removeAll()
                    }
                    .buttonStyle(HeadingButtonStyle())
                }
            }
            .pageRow(bottom: 6)

            LibrarySearchField(model: search, prompt: "Title or artist")
                .pageRow(bottom: 4)

            if tracks.isEmpty {
                QuietNote(
                    systemImage: "music.note", title: "Your Library is empty",
                    message: "Songs you save from Search are collected here."
                )
                .pageRow()
            } else {
                // Stays when nothing is found: a filter may be what hides the song.
                arrangement(count: search.isActive ? shown.count : arranged.count)
                    .pageRow(bottom: 4)

                if shown.isEmpty {
                    QuietNote(
                        systemImage: "magnifyingglass",
                        title: search.isActive ? "Nothing here matches “\(search.trimmed)”" : "No songs to show",
                        message: search.isActive ? "Try another title or artist." : "Another choice above brings them back."
                    )
                    .pageRow()
                }

                ForEach(Array(shown.enumerated()), id: \.element.id) { index, track in
                    SongRow(
                        track: track, router: router, origin: .library, queue: { arrangedTracks },
                        note: note(for: track), selection: isSelecting ? $selection : nil
                    )
                    .preResolvesWhileVisible(track.youtubeVideoID, order: index, in: viewport)
                    .pageRow()
                }
            }
        }
        .listStyle(.plain)
        .environment(\.defaultMinListRowHeight, 1)
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.immediately)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if isSelecting {
                BottomAction(ground: ShaudiTheme.dashboardBackground) {
                    Button(deleteTitle) { isShowingDeleteConfirmation = true }
                        .buttonStyle(MainButtonStyle())
                        .disabled(selection.isEmpty)
                }
                .transition(.opacity)
            }
        }
        .pageRoom()
        .onAppear {
            viewport.attach(playbackManager)
            if !hasAppeared { search.query = initialSearch }
            hasAppeared = true
            updateSearchIndex()
            search.run()
        }
        .onChange(of: search.isActive) { updateSearchIndex() }
        .onChange(of: tracks.count) { updateSearchIndex() }
        .onDisappear { viewport.reset() }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
        .songRoutes(router, origin: .library) { arrangedTracks }
        .alert("\(deleteTitle)?", isPresented: $isShowingDeleteConfirmation) {
            Button("Delete", role: .destructive, action: deleteSelectedTracks)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("They leave your Library and every playlist they are in.")
        }
    }

    private var deleteTitle: String {
        switch selection.count {
        case 0: "Delete Songs"
        case 1: "Delete 1 Song"
        default: "Delete \(selection.count) Songs"
        }
    }

    /// What is shown and in which order, as one sentence that opens the choices.
    private func arrangement(count: Int) -> some View {
        Menu {
            Picker("Order", selection: $sortOption) {
                ForEach(LibrarySort.allCases) { Text($0.displayName).tag($0) }
            }
            Picker("Show", selection: $filterOption) {
                ForEach(FilterOption.allCases) { Text($0.rawValue).tag($0) }
            }
        } label: {
            HStack(spacing: 6) {
                Text("\(filterOption.phrase(count: count)), \(sortOption.phrase)")
                    .multilineTextAlignment(.leading)
                Image(systemName: "chevron.down").font(.caption.weight(.bold))
            }
            .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .subheadline))
            .foregroundStyle(ShaudiTheme.accentText)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Order and filter")
        .accessibilityValue("\(filterOption.phrase(count: count)), \(sortOption.phrase)")
        // The list reports the whole row as the button; the words are at its beginning.
        .accessibilityActivationPoint(UnitPoint(x: 0.2, y: 0.5))
    }

    /// The figure the list is sorted by, so the order explains itself.
    private func note(for track: Track) -> String? {
        switch sortOption {
        case .mostPlayed where track.playCount > 0:
            track.playCount == 1 ? "Played once" : "Played \(track.playCount) times"
        case .mostListened where track.totalListenedDuration >= 60:
            Duration.seconds(track.totalListenedDuration)
                .formatted(.units(allowed: [.hours, .minutes], width: .wide)) + " of listening"
        default: nil
        }
    }

    private func updateSearchIndex() {
        guard search.isActive else { return }
        LocalSearchIndexCache.shared.update(tracks: tracks, playlists: playlists, stations: RadioStationStore.shared.stations)
    }

    private func endTrackSelection() {
        isSelecting = false
        selection.removeAll()
    }

    private func deleteSelectedTracks() {
        let tracksToDelete = tracks.filter {
            selection.contains($0.persistentModelID)
        }
        tracksToDelete.forEach { track in
            deleteTrackFromLibrary(track, in: modelContext)
        }
        endTrackSelection()
    }

    private func matchesFilter(_ track: Track) -> Bool {
        let hasListeningHistory = track.playCount > 0
            || track.totalListenedDuration > 0
            || track.lastPlayedAt != nil

        switch filterOption {
        case .allSongs:
            return true
        case .played:
            return hasListeningHistory
        case .neverPlayed:
            return !hasListeningHistory
        }
    }
}
