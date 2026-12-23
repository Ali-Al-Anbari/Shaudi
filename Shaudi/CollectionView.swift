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
    }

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
    @AppStorage("shaudi.collection.sortOption") private var sortOption: SortOption = .mostPlayed
    @State private var filterOption: FilterOption = .allSongs
    private let initialSearch: String

    init(initialSearch: String = "") {
        self.initialSearch = initialSearch
    }

    /// The collection as sorted and filtered. Searching narrows what is shown, but playback goes on through all of this.
    private var arrangedTracks: [Track] {
        sortedTracks(tracks.filter(matchesFilter), by: sortOption)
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
                    .font(ShaudiTheme.bodyFont(size: 17).weight(.semibold))
                    .foregroundStyle(ShaudiTheme.accentText)
                    .frame(minHeight: 44)
                    .buttonStyle(.plain)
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
                if !(search.isActive && shown.isEmpty) {
                    arrangement(count: search.isActive ? shown.count : arranged.count)
                        .pageRow(bottom: 4)
                }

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
            if search.query.isEmpty, !initialSearch.isEmpty { search.query = initialSearch }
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
                ForEach(SortOption.allCases) { Text($0.displayName).tag($0) }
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
