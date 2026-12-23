//
//  PlaylistDetailView.swift
//  Shaudi
//

import PhotosUI
import SwiftData
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct PlaylistRecommendationRequestState {
    private(set) var activeID: UUID?
    private(set) var signature: [String] = []

    mutating func begin(signature: [String]) -> UUID {
        let id = UUID()
        activeID = id
        self.signature = signature
        return id
    }

    mutating func invalidate() {
        activeID = nil
    }

    func matches(_ id: UUID, signature currentSignature: [String]) -> Bool {
        activeID == id && signature == currentSignature
    }
}

enum PlaylistRecommendationMembershipSignature {
    static func value(for tracks: [Track]) -> [String] {
        tracks.map { track in
            "\(track.youtubeVideoID)\u{1F}\(track.persistentModelID)"
        }
    }
}

struct PlaylistDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppNavigator.self) private var navigator: AppNavigator?
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var playbackManager: PlaybackManager
    @ObservedObject private var feedbackStore = RecommendationFeedbackStore.shared

    let playlist: Playlist

    @Query(sort: \Track.dateAdded, order: .reverse)
    private var libraryTracks: [Track]

    @State private var isShowingRename = false
    @State private var isShowingAddTracks = false
    @State private var isShowingPhotoPicker = false
    @State private var selectedPhoto: PhotosPickerItem?
    @State private var editingArtworkImage: UIImage?
    @State private var pendingGIFData: Data?
    @State private var isShowingArtworkCropper = false
    @State private var artworkErrorMessage: String?
    @State private var isPlaylistVisible = false
    @State private var router = SongRouter()
    @State private var light: Color?
    @State private var isAskingToDelete = false

    @State private var recommendationResult = PlaylistRecommendationResult(
        visibleRecommendations: [],
        spareResolved: [],
        deferredCandidates: []
    )
    @State private var isRecommendationsLoading = false
    @State private var isFindingMore = false
    @State private var recommendationsErrorMessage: String?
    @State private var recommendationTask: Task<Void, Never>?
    @State private var findMoreTask: Task<Void, Never>?
    @State private var recommendationRequest = PlaylistRecommendationRequestState()
    @State private var recommendationRotation = 0
    @State private var quickAddErrorMessage: String?
    @StateObject private var recommendationViewport = PreResolutionViewport(
        owner: "playlist.recommendations", context: .playlistRecommendations, priority: .background, limit: { $0.isConstrained ? 0 : 1 }
    )

    private var tracks: [Track] {
        playlist.tracksInPlaybackOrder
    }

    private var trackOrderSignature: [String] {
        PlaylistRecommendationMembershipSignature.value(for: tracks)
    }

    var body: some View {
        // It may have been deleted on another tab, where this page still stands open.
        let _ = navigator?.tab
        if playlist.isGone { GonePage() } else { page }
    }

    private var page: some View {
        // Sorting a playlist is not free, so it happens once each time the page is drawn.
        let tracks = tracks
        return CoverPage(name: playlist.name, light: light, hasCover: playlist.artworkID != nil || !tracks.isEmpty) {
            PlaylistArtworkView(playlist: playlist)
        } details: {
            details
        } controls: {
            if !tracks.isEmpty {
                PlaylistControls(playlist: playlist, hasPlayableTrack: tracks.contains(where: Self.isPlayable))
            }
        } barButton: {
            if tracks.contains(where: Self.isPlayable) { PlaylistPlayButton(playlist: playlist, size: 36) }
        } rows: {
            if tracks.isEmpty {
                QuietNote(
                    systemImage: "music.note",
                    title: "Nothing in here yet",
                    message: "Put in the first song. Suggestions that would fit follow from there.",
                    actionTitle: "Add Songs"
                ) { isShowingAddTracks = true }
                    .pageRow()
            } else {
                ForEach(tracks) { track in
                    SongRow(
                        track: track, router: router, origin: .playlist(playlist.persistentModelID), queue: { self.tracks },
                        removeFromPlaylist: { withAnimation { playlist.tracks.removeAll { $0 === track } } }
                    )
                    .pageRow()
                }

                PlaylistSuggestions(
                    result: recommendationResult,
                    isLoading: isRecommendationsLoading,
                    isFindingMore: isFindingMore,
                    errorMessage: recommendationsErrorMessage,
                    viewport: recommendationViewport,
                    onRefresh: handleRefreshRecommendations,
                    onRetry: loadRecommendations,
                    onFindMore: handleFindMore,
                    onPlay: handlePlayRecommendation,
                    onAdd: handleAddRecommendation,
                    onAddToPlaylist: { router.sheet = .addToPlaylist(TrackPersistence.transientTrack(for: $0)) },
                    onReject: handleRejectRecommendation
                )
                .pageRow()
            }
        }
        .tint(ShaudiTheme.accentText)
        .songRoutes(router, origin: .playlist(playlist.persistentModelID)) { self.tracks }
        .task(id: PlaylistLightKey(playlist)) { light = await RadioPalette.shared.color(for: playlist) }
        .onAppear {
            isPlaylistVisible = true
            recommendationViewport.attach(playbackManager)
            updatePlaylistWarmup()
            loadRecommendations()
        }
        .onDisappear {
            isPlaylistVisible = false
            playbackManager.releasePlaylistPreResolution()
            recommendationViewport.reset()
            invalidateRecommendationRequests()
        }
        .onChange(of: trackOrderSignature) { _, _ in
            updatePlaylistWarmup()
            handleTrackSignatureChange()
        }
        .onChange(of: feedbackStore.snapshot.excludedArtistNames) {
            invalidateRecommendationRequests()
            recommendationResult = PlaylistRecommendationService.shared.savedPool(for: playlist)
            if recommendationResult.visibleRecommendations.isEmpty { loadRecommendations() }
        }
        .onChange(of: playlist.recommendationPoolData) {
            guard isPlaylistVisible else { return }
            recommendationResult = PlaylistRecommendationService.shared.savedPool(for: playlist)
            if recommendationResult.visibleRecommendations.isEmpty { loadRecommendations() }
        }
        .onChange(of: playbackManager.isShuffleEnabled) {
            updatePlaylistWarmup()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                updatePlaylistWarmup()
            } else if isPlaylistVisible {
                playbackManager.releasePlaylistPreResolution()
            }
        }
        .toolbar {
            Menu {
                Button("Add Songs", systemImage: "plus") { isShowingAddTracks = true }

                Button("Play from the Start", systemImage: "arrow.uturn.backward") { handlePlaylistPlayButton() }
                    .disabled(playlist.tracks.isEmpty)

                Button("Start Radio from Playlist", systemImage: "dot.radiowaves.left.and.right") {
                    if let station = RadioActions.station(for: playlist) {
                        RadioLauncher.play(station, resume: false, store: .shared, playback: playbackManager)
                        RadioStationStore.shared.notice = "Radio from \(playlist.name) is on"
                    } else {
                        RadioStationStore.shared.notice = "This playlist has no songs Radio can use yet"
                    }
                }
                .disabled(playlist.tracks.isEmpty)

                Divider()

                Button("Rename", systemImage: "pencil") { isShowingRename = true }
                Button("Change Cover", systemImage: "photo") { isShowingPhotoPicker = true }
                if playlist.artworkID != nil {
                    Button("Remove Cover", systemImage: "minus.circle", role: .destructive) {
                        removePlaylistArtwork()
                    }
                }

                Divider()

                Button("Delete Playlist", systemImage: "trash", role: .destructive) { isAskingToDelete = true }
            } label: {
                Label("Playlist Actions", systemImage: "ellipsis")
            }
            // Untinted, the symbol turns dark by itself when the cover behind it is bright.
            .tint(.primary)
        }
        .alert("Delete “\(playlist.name)”?", isPresented: $isAskingToDelete) {
            Button("Delete", role: .destructive) {
                // The page goes first: nothing may still be drawing the playlist when it disappears.
                dismiss()
                Task {
                    try? await Task.sleep(for: .milliseconds(600))
                    deletePlaylist(playlist, in: modelContext)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Its songs stay in your Library.")
        }
        .photosPicker(
            isPresented: $isShowingPhotoPicker,
            selection: $selectedPhoto,
            matching: .images
        )
        .onChange(of: selectedPhoto) { _, photo in
            prepareSelectedArtwork(photo)
        }
        .alert(
            "Couldn’t Change the Cover",
            isPresented: Binding(
                get: { artworkErrorMessage != nil },
                set: { if !$0 { artworkErrorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(artworkErrorMessage ?? "Please choose a different image.")
        }
        .alert(
            "Couldn’t Add to Playlist",
            isPresented: Binding(
                get: { quickAddErrorMessage != nil },
                set: { if !$0 { quickAddErrorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                quickAddErrorMessage = nil
            }
        } message: {
            Text(quickAddErrorMessage ?? "Please try again.")
        }
        .sheet(isPresented: $isShowingRename) {
            NameSheet(title: "Rename playlist", actionTitle: "Save", initialName: playlist.name) { name in
                playlist.name = name
            }
        }
        .sheet(isPresented: $isShowingAddTracks) {
            AddTracksView(playlist: playlist)
        }
        .sheet(
            isPresented: $isShowingArtworkCropper,
            onDismiss: {
                editingArtworkImage = nil
                pendingGIFData = nil
            }
        ) {
            if let editingArtworkImage {
                ImageCropEditor(
                    image: editingArtworkImage,
                    title: "Playlist cover",
                    cropAspectRatio: 1,
                    outputSize: ArtworkStorage.playlistOutputSize,
                    cornerRadius: 18,
                    onSave: { croppedImage in
                        savePlaylistArtwork(croppedImage)
                    },
                    onSaveCrop: pendingGIFData != nil ? { crop in
                        if let pendingGIFData {
                            savePlaylistGIFArtwork(pendingGIFData, crop: crop)
                        }
                    } : nil
                )
            }
        }
    }

    /// "14 songs, 56 minutes" and the day it was started.
    private var details: some View {
        VStack(alignment: .leading, spacing: 1) {
            PlaylistLength(playlist: playlist)
            Text("Since \(playlist.dateCreated.formatted(date: .long, time: .omitted))")
                .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
        }
        .foregroundStyle(ShaudiTheme.dashboardPrimaryText.opacity(0.8))
    }

    private static func isPlayable(_ track: Track) -> Bool {
        !track.youtubeVideoID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func handlePlayRecommendation(_ item: ResolvedRecommendation) {
        let playable = PlayableTrack(
            youtubeVideoID: item.youtubeResult.youtubeVideoID,
            title: item.title,
            channelTitle: item.artist,
            thumbnailURL: item.youtubeResult.thumbnailURL,
            duration: item.youtubeResult.duration
        )
        playbackManager.play(playable, canonicalIdentity: item.songIdentity)
    }

    private func loadRecommendations() {
        let service = PlaylistRecommendationService.shared
        let saved = service.savedPool(for: playlist)
        if !saved.visibleRecommendations.isEmpty {
            invalidateRecommendationRequests()
            recommendationResult = saved
            recommendationsErrorMessage = nil
#if DEBUG
            print("[PlaylistRecommendations] skip generation reason=savedPoolExists")
#endif
            return
        }
        guard !tracks.isEmpty else {
            invalidateRecommendationRequests()
            recommendationResult = PlaylistRecommendationResult(
                visibleRecommendations: [],
                spareResolved: [],
                deferredCandidates: []
            )
            isRecommendationsLoading = false
            recommendationsErrorMessage = nil
            return
        }
        guard !isRecommendationsLoading else { return }

        invalidateRecommendationRequests()
        let signature = trackOrderSignature
        let requestID = recommendationRequest.begin(signature: signature)
        isRecommendationsLoading = true
        recommendationsErrorMessage = nil

        recommendationTask = Task { @MainActor in
            do {
                let results = try await service.generateIfPoolEmpty(for: playlist)
                guard !Task.isCancelled, isPlaylistVisible,
                      recommendationRequest.matches(requestID, signature: trackOrderSignature)
                else { return }
                recommendationResult = results
                isRecommendationsLoading = false
            } catch is CancellationError {
                guard recommendationRequest.matches(requestID, signature: trackOrderSignature) else { return }
                isRecommendationsLoading = false
            } catch {
                guard !Task.isCancelled, isPlaylistVisible,
                      recommendationRequest.matches(requestID, signature: trackOrderSignature)
                else { return }
                recommendationsErrorMessage = error.localizedDescription
                isRecommendationsLoading = false
            }
        }
    }

    private func handleFindMore() {
        guard !isFindingMore, recommendationResult.canFindMore else { return }
        invalidateRecommendationRequests()
        let currentTracks = tracks
        let signature = trackOrderSignature
        let requestID = recommendationRequest.begin(signature: signature)
        let playlistID = String(describing: playlist.persistentModelID)
        let startingResult = recommendationResult
        isFindingMore = true

        findMoreTask = Task { @MainActor in
            do {
                let updated = try await PlaylistRecommendationService.shared.findMore(
                    for: currentTracks,
                    playlistID: playlistID,
                    currentResult: startingResult,
                    currentTracks: { tracks },
                    isCurrent: {
                        isPlaylistVisible && recommendationRequest.matches(
                            requestID, signature: trackOrderSignature
                        )
                    }
                )
                guard !Task.isCancelled, isPlaylistVisible,
                      recommendationRequest.matches(requestID, signature: trackOrderSignature)
                else { return }
                _ = try PlaylistRecommendationService.shared.saveExplicitExpansion(
                    updated, for: playlist, expectedCurrent: startingResult
                )
                withAnimation(.easeInOut(duration: 0.2)) {
                    recommendationResult = updated
                }
                isFindingMore = false
            } catch is CancellationError {
                guard recommendationRequest.matches(requestID, signature: trackOrderSignature) else { return }
                isFindingMore = false
            } catch {
                guard !Task.isCancelled, isPlaylistVisible,
                      recommendationRequest.matches(requestID, signature: trackOrderSignature)
                else { return }
                isFindingMore = false
            }
        }
    }

    private func invalidateRecommendationRequests() {
        recommendationRequest.invalidate()
        recommendationTask?.cancel()
        findMoreTask?.cancel()
        recommendationTask = nil
        findMoreTask = nil
        isRecommendationsLoading = false
        isFindingMore = false
    }

    private func handleRefreshRecommendations() {
        guard !isRecommendationsLoading, !isFindingMore else { return }
        recommendationRotation += 1
        invalidateRecommendationRequests()
        let signature = trackOrderSignature
        let requestID = recommendationRequest.begin(signature: signature)
        isRecommendationsLoading = true
        recommendationsErrorMessage = nil
        recommendationTask = Task { @MainActor in
            do {
                let replacement = try await PlaylistRecommendationService.shared.refreshPool(
                    for: playlist, rotation: recommendationRotation
                )
                guard !Task.isCancelled, isPlaylistVisible,
                      recommendationRequest.matches(requestID, signature: trackOrderSignature)
                else { return }
                recommendationResult = replacement
                isRecommendationsLoading = false
            } catch is CancellationError {
                guard recommendationRequest.matches(requestID, signature: trackOrderSignature) else { return }
                isRecommendationsLoading = false
            } catch {
                guard !Task.isCancelled, isPlaylistVisible,
                      recommendationRequest.matches(requestID, signature: trackOrderSignature)
                else { return }
                recommendationsErrorMessage = error.localizedDescription
                isRecommendationsLoading = false
            }
        }
    }

    private func handleAddRecommendation(_ item: ResolvedRecommendation) {
        let videoID = item.youtubeResult.youtubeVideoID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !videoID.isEmpty else { return }

        guard let _ = PlaylistRecommendationService.shared.addRecommendation(
            item,
            to: playlist,
            in: modelContext,
            existingLibraryTracks: libraryTracks
        ) else {
            #if DEBUG
            print("[PlaylistRecommendations] Quick add failed for videoID: \(videoID)")
            #endif
            quickAddErrorMessage = "Couldn’t add song to playlist. Please try again."
            return
        }

        invalidateRecommendationRequests()
        do {
            let remaining = try PlaylistRecommendationService.shared.removeSavedRecommendation(
                item, from: playlist, reason: "addedToPlaylist"
            )
            withAnimation(.easeInOut(duration: 0.2)) { recommendationResult = remaining }
            if remaining.visibleRecommendations.isEmpty { loadRecommendations() }
        } catch {
            quickAddErrorMessage = "The song is in the playlist, but the suggestions couldn’t be saved."
        }
    }

    private func handleRejectRecommendation(_ item: ResolvedRecommendation) {
        invalidateRecommendationRequests()
        do {
            let remaining = try PlaylistRecommendationService.shared.removeSavedRecommendation(
                item, from: playlist, reason: "rejected", reject: true
            )
            withAnimation(.easeInOut(duration: 0.2)) { recommendationResult = remaining }
            if remaining.visibleRecommendations.isEmpty { loadRecommendations() }
        } catch {
            recommendationsErrorMessage = error.localizedDescription
        }
    }

    private func handleTrackSignatureChange() {
        invalidateRecommendationRequests()
        recommendationResult = PlaylistRecommendationService.shared.savedPool(for: playlist)
        if recommendationResult.visibleRecommendations.isEmpty { loadRecommendations() }
    }

    private func handlePlaylistPlayButton() {
        playbackManager.restartPlaylist(
            tracks,
            playlistID: playlist.persistentModelID
        )
    }

    private func updatePlaylistWarmup() {
        guard isPlaylistVisible, scenePhase == .active else {
            return
        }

        playbackManager.preResolvePlaylistHeads(tracks, playlistID: playlist.persistentModelID)
    }

    private func prepareSelectedArtwork(_ selectedPhoto: PhotosPickerItem?) {
        guard let selectedPhoto else {
            return
        }

        Task { @MainActor in
            defer { self.selectedPhoto = nil }
            do {
                let picked = try await PickedArtwork.load(selectedPhoto)
                pendingGIFData = picked.gifData
                editingArtworkImage = picked.image
                isShowingArtworkCropper = true
            } catch {
                artworkErrorMessage = error.localizedDescription
            }
        }
    }

    private func savePlaylistArtwork(_ image: UIImage) {
        replacePlaylistArtwork { artworkID in
            try ArtworkStorage.savePlaylistImage(image, for: artworkID)
        }
    }

    private func savePlaylistGIFArtwork(_ data: Data, crop: ArtworkCrop) {
        replacePlaylistArtwork { artworkID in
            try ArtworkStorage.savePlaylistGIF(data, crop: crop, for: artworkID)
        }
    }

    private func replacePlaylistArtwork(
        using save: (UUID) throws -> Void
    ) {
        let previousArtworkID = playlist.artworkID
        let newArtworkID = UUID()

        do {
            try save(newArtworkID)
            playlist.artworkID = newArtworkID

            do {
                try modelContext.save()
            } catch {
                playlist.artworkID = previousArtworkID
                ArtworkStorage.deletePlaylistImage(for: newArtworkID)
                throw error
            }

            if let previousArtworkID {
                ArtworkStorage.deletePlaylistImage(for: previousArtworkID)
            }
        } catch {
            artworkErrorMessage = error.localizedDescription
#if DEBUG
            print("[Artwork] Playlist save failed: \(error.localizedDescription)")
#endif
        }
    }

    private func removePlaylistArtwork() {
        guard let artworkID = playlist.artworkID else {
            return
        }

        playlist.artworkID = nil
        do {
            try modelContext.save()
            ArtworkStorage.deletePlaylistImage(for: artworkID)
        } catch {
            playlist.artworkID = artworkID
            artworkErrorMessage = error.localizedDescription
        }
    }
}
