//
//  CollectionView.swift
//  Shaudi
//

import SwiftData
import SwiftUI

struct CollectionView: View {
    private enum SortOption: String, CaseIterable, Identifiable {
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
    }

    private enum FilterOption: String, CaseIterable, Identifiable {
        case allSongs = "All Songs"
        case played = "Played"
        case neverPlayed = "Never Played"

        var id: Self { self }
    }

    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var playbackManager: PlaybackManager
    @StateObject private var viewport = PreResolutionViewport(owner: "collection", context: .artist, priority: .background)

    @Query(sort: \Track.dateAdded, order: .reverse)
    private var tracks: [Track]

    @State private var isSelectingTracks = false
    @State private var selectedTrackIDs: Set<PersistentIdentifier> = []
    @State private var isShowingDeleteConfirmation = false
    @State private var infoTrack: Track?
    @State private var editingTrack: Track?
    @State private var trimmingTrack: Track?
    @State private var playlistTrack: Track?
    @State private var searchText: String
    @StateObject private var songSearch = LocalSearchModel()
    @Query(sort: \Playlist.dateCreated, order: .reverse) private var playlists: [Playlist]
    @AppStorage("shaudi.collection.sortOption") private var sortOption: SortOption = .mostPlayed
    @State private var filterOption: FilterOption = .allSongs

    init(initialSearch: String = "") {
        _searchText = State(initialValue: initialSearch)
    }

    private var displayedTracks: [Track] {
        // Typo-tolerant ranked matches from the shared search; until its first answer, nothing is hidden.
        let scores = searchIsFiltering ? songSearch.songScores : nil
        let filteredTracks = tracks.filter { track in
            matchesFilter(track) && (scores.map { $0[track.persistentModelID] != nil } ?? true)
        }
        let sorted = sortedTracks(filteredTracks, by: sortOption)
        guard let scores else { return sorted }
        // Exact and prefix matches come first, each group in the chosen sort order.
        let strong = sorted.filter { (scores[$0.persistentModelID] ?? 0) >= 85 }
        return strong + sorted.filter { (scores[$0.persistentModelID] ?? 0) < 85 }
    }

    private var searchIsFiltering: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !songSearch.resultsQuery.isEmpty
    }

    private func updateSearch() {
        songSearch.query = searchText
        guard songSearch.isActive else { songSearch.run(); return }
        LocalSearchIndexCache.shared.update(tracks: tracks, playlists: playlists, stations: RadioStationStore.shared.stations)
        songSearch.run()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                searchField
                collectionControls

                if tracks.isEmpty {
                    ContentUnavailableView(
                        "Your Library Is Quiet",
                        systemImage: "music.note.list",
                        description: Text("Add a track to start your collection.")
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                } else if displayedTracks.isEmpty {
                    ContentUnavailableView(
                        "No Matching Songs",
                        systemImage: "magnifyingglass",
                        description: Text("Try a different search, filter, or sort option.")
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                } else {
                    LazyVStack(spacing: 10) {
                        ForEach(Array(displayedTracks.enumerated()), id: \.element.id) { index, track in
                            trackRow(track)
                                .preResolvesWhileVisible(track.youtubeVideoID, order: index, in: viewport)
                        }
                    }
                }
            }
            .padding()
        }
        .scrollIndicators(.hidden)
        .background(ShaudiTheme.dashboardBackground)
        .onAppear { viewport.attach(playbackManager); updateSearch() }
        .onChange(of: searchText) { updateSearch() }
        .onChange(of: tracks.count) { updateSearch() }
        .scrollDismissesKeyboard(.interactively)
        .onDisappear { viewport.reset() }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: Binding(
            get: { infoTrack != nil },
            set: { if !$0 { infoTrack = nil } }
        )) {
            if let infoTrack {
                TrackDetailView(
                    track: infoTrack,
                    queue: tracks,
                    playbackOrigin: .library
                )
            }
        }
        .sheet(isPresented: Binding(
            get: { editingTrack != nil },
            set: { if !$0 { editingTrack = nil } }
        )) {
            if let editingTrack {
                SongEditorView(track: editingTrack)
            }
        }
        .sheet(isPresented: Binding(
            get: { trimmingTrack != nil },
            set: { if !$0 { trimmingTrack = nil } }
        )) {
            if let trimmingTrack {
                TrackTrimEditorView(track: trimmingTrack)
            }
        }
        .overlay {
            if let playlistTrack {
                ShaudiAddToPlaylistModal(
                    isPresented: Binding(
                        get: { self.playlistTrack != nil },
                        set: { if !$0 { self.playlistTrack = nil } }
                    ),
                    transientTrack: playlistTrack
                )
            }
        }
        .alert(
            "Delete \(selectedTrackIDs.count) \(selectedTrackIDs.count == 1 ? "Song" : "Songs")?",
            isPresented: $isShowingDeleteConfirmation
        ) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                deleteSelectedTracks()
            }
        } message: {
            Text("These songs will be removed from your Library and any playlists containing them.")
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text("My Collection")
                .font(ShaudiTheme.scriptFont(size: 34, relativeTo: .title))
                .foregroundStyle(ShaudiTheme.accentText)
                .accessibilityAddTraits(.isHeader)

            Spacer(minLength: 8)

            if isSelectingTracks {
                Button("Delete") {
                    isShowingDeleteConfirmation = true
                }
                .disabled(selectedTrackIDs.isEmpty)

                Button("Done") {
                    endTrackSelection()
                }
            } else {
                Button("Select") {
                    isSelectingTracks = true
                }
            }
        }
        .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .headline).weight(.semibold))
        .foregroundStyle(ShaudiTheme.accentText)
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)

            TextField("Search title or artist", text: $searchText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            ShaudiTheme.dashboardCard,
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
    }

    private var collectionControls: some View {
        HStack(spacing: 12) {
            Menu {
                ForEach(SortOption.allCases) { option in
                    Button {
                        sortOption = option
                    } label: {
                        if sortOption == option {
                            Label(option.displayName, systemImage: "checkmark")
                        } else {
                            Text(option.displayName)
                        }
                    }
                }
            } label: {
                Label(sortOption.displayName, systemImage: "arrow.up.arrow.down")
                    .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .subheadline).weight(.semibold))
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Menu {
                ForEach(FilterOption.allCases) { option in
                    Button {
                        filterOption = option
                    } label: {
                        if filterOption == option {
                            Label(option.rawValue, systemImage: "checkmark")
                        } else {
                            Text(option.rawValue)
                        }
                    }
                }
            } label: {
                Label(filterOption.rawValue, systemImage: "line.3.horizontal.decrease.circle")
                    .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .subheadline).weight(.semibold))
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .foregroundStyle(ShaudiTheme.accentText)
    }

    private func trackRow(_ track: Track) -> some View {
        let isCurrentlyPlaying = playbackManager.isCurrentTrack(track)
            || playbackManager.isCurrentPlayable(track.youtubeVideoID)
        let isSelected = selectedTrackIDs.contains(track.persistentModelID)

        return LibraryTrackRow(
            track: track,
            isCurrentlyPlaying: isCurrentlyPlaying,
            isSelected: isSelected,
            isSelectionMode: isSelectingTracks,
            play: {
                playbackManager.play(track, in: tracks, origin: .library)
            },
            toggleSelection: {
                toggleTrackSelection(track)
            },
            showInfo: {
                infoTrack = track
            },
            trim: {
                trimmingTrack = track
            },
            edit: {
                editingTrack = track
            },
            addToPlaylist: {
                playlistTrack = track
            },
            playNext: {
                playbackManager.playNext(track)
            },
            addToQueue: {
                playbackManager.addToQueue(track)
            },
            delete: {
                deleteTrackFromLibrary(track, in: modelContext)
            }
        )
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            isSelected
                ? ShaudiTheme.accent.opacity(0.26)
                : (isCurrentlyPlaying ? ShaudiTheme.accent.opacity(0.14) : ShaudiTheme.dashboardCard),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
    }

    private func toggleTrackSelection(_ track: Track) {
        if selectedTrackIDs.contains(track.persistentModelID) {
            selectedTrackIDs.remove(track.persistentModelID)
        } else {
            selectedTrackIDs.insert(track.persistentModelID)
        }
    }

    private func endTrackSelection() {
        isSelectingTracks = false
        selectedTrackIDs.removeAll()
    }

    private func deleteSelectedTracks() {
        let tracksToDelete = tracks.filter {
            selectedTrackIDs.contains($0.persistentModelID)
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

    private func sortedTracks(_ tracks: [Track], by option: SortOption) -> [Track] {
        tracks.sorted { first, second in
            switch option {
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
