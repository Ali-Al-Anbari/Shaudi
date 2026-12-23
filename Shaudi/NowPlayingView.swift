//
//  NowPlayingView.swift
//  Shaudi
//

import PhotosUI
import SwiftData
import SwiftUI

private struct NowPlayingControlFrameKey: PreferenceKey {
    static var defaultValue: [CGRect] = []

    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) {
        value.append(contentsOf: nextValue())
    }
}

private extension View {
    func nowPlayingControlRegion() -> some View {
        background {
            GeometryReader { proxy in
                Color.clear.preference(
                    key: NowPlayingControlFrameKey.self,
                    value: [proxy.frame(in: .named("NowPlayingGestureSurface"))]
                )
            }
        }
    }
}

struct NowPlayingView: View {
    private enum DragAxis {
        case horizontal
        case vertical
    }

    private struct PageContent {
        let title: String
        let artist: String
        let request: ArtworkLookupRequest
        let persistedTrack: Track?
        let coverMedia: TrackCoverMedia?
        let priority: ArtworkPriority
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var appearanceSettings: AppearanceSettings
    @ObservedObject var playbackManager: PlaybackManager
    /// Closes the player and shows the station that is playing; nil where that is not possible.
    var onOpenStation: ((UUID) -> Void)?
    @Query(sort: \Playlist.dateCreated, order: .reverse)
    private var playlists: [Playlist]
    @State private var isScrubbing = false
    @State private var isShowingCoverPicker = false
    @State private var isShowingPlaylistPicker = false
    @State private var selectedCover: PhotosPickerItem?
    @State private var radioExplanation: RadioExplanation?
    @State private var customCoverMedia: TrackCoverMedia?
    @State private var previousPage: PageContent?
    @State private var nextPage: PageContent?
    @State private var dragAxis: DragAxis?
    @State private var horizontalOffset: CGFloat = 0
    @State private var dismissOffset: CGFloat = 0
    @State private var isGestureSettling = false
    @State private var isGestureSuppressed = false
    @State private var controlFrames: [CGRect] = []
    @State private var isShowingQueue = false
    @State private var isShowingLyrics = false
    @State private var lyricsSeekToken = 0
    /// The current cover's own colour; nil until it is known, or when the cover has none.
    @State private var light: Color?
    @State private var coverRevision = 0
    @State private var didCoverFail = false
    /// The player shows an artist in a window of its own, so closing it leads back to the song.
    @State private var route = CatalogRoute()

    private let margin: CGFloat = 24
    private let gestureDeadZone: CGFloat = 10
    private let trackSwipeDistance: CGFloat = 80
    private let trackSwipePredictedDistance: CGFloat = 160
    private let dismissDistance: CGFloat = 120
    private let dismissPredictedDistance: CGFloat = 260

    var body: some View {
        ZStack {
            SongRoom(
                light: ShaudiTheme.roomLight(light ?? appearanceSettings.primaryColor),
                strength: (isResting ? 0.5 : 1) * (isShowingLyrics ? 0.6 : 1)
            )

            GeometryReader { geometry in
                let isWide = verticalSizeClass == .compact
                let pageWidth = isWide ? geometry.size.width * 0.44 : geometry.size.width

                Group {
                    if isWide { wideLayout(pageWidth: pageWidth) } else { tallLayout }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .coordinateSpace(name: "NowPlayingGestureSurface")
                .onPreferenceChange(NowPlayingControlFrameKey.self) { frames in
                    controlFrames = frames
                }
                .simultaneousGesture(
                    playerSwipeGesture(
                        pageWidth: pageWidth,
                        dismissalHeight: geometry.size.height
                    )
                )
            }
        }
        .offset(y: dismissOffset)
        .tint(ShaudiTheme.accentText)
        .photosPicker(
            isPresented: $isShowingCoverPicker,
            selection: $selectedCover,
            matching: .images
        )
        .sheet(isPresented: $isShowingPlaylistPicker) {
            AddToPlaylistSheet(track: currentTrack, playable: playbackManager.currentPlayableTrack)
        }
        .onAppear {
            resetGestureState()
            reloadCustomCover()
            reloadAdjacentPages()
        }
        .task(id: "\(currentPlaybackVideoID ?? "") \(currentTrack?.customCoverID?.uuidString ?? "") \(coverRevision)") {
            await loadLight()
        }
        .onChange(of: playbackManager.currentPlayableTrack?.id) { _, _ in
            reloadCustomCover()
            reloadAdjacentPages()
        }
        .onChange(of: playbackManager.isShuffleEnabled) { _, _ in
            reloadAdjacentPages()
        }
        .onChange(of: playbackManager.repeatMode) { _, _ in
            reloadAdjacentPages()
        }
        .onChange(of: queuePreviewSignature) { _, _ in
            reloadAdjacentPages()
        }
        .onChange(of: selectedCover) { _, selection in
            saveSelectedCover(selection)
        }
        .alert("Couldn’t use this picture", isPresented: $didCoverFail) {
        } message: {
            Text("The song keeps its cover. Try another picture.")
        }
        .sheet(item: $radioExplanation) { RadioWhyView(explanation: $0) }
        .sheet(isPresented: $isShowingQueue) {
            QueueView(playbackManager: playbackManager)
        }
        .environment(route)
        .sheet(item: $route.artist) { ArtistSheet(credit: $0) }
    }

    /// While the song is on its way its line says so, and leads nowhere.
    private var currentArtists: [ArtistCredit] {
        guard !isFindingSong else { return [] }
        if let currentTrack { return ArtistCredit.all(of: currentTrack) }
        guard let identity = playbackManager.currentPlayableTrack.flatMap({ playbackManager.radioSong(for: $0, source: nil)?.identity }) else { return [] }
        return ArtistCredit.all(in: identity.artist, song: identity.title)
    }

    /// Neither sounding nor about to.
    private var isResting: Bool {
        switch playbackManager.state {
        case .paused, .idle, .failed: true
        default: false
        }
    }

    private var isFindingSong: Bool { playbackManager.state.isStarting }

    // MARK: Layout

    private var tallLayout: some View {
        VStack(spacing: 0) {
            topBar
                .padding(.horizontal, 10)
                .padding(.top, 4)

            if isShowingLyrics {
                lyricsHeader
                    .padding(.horizontal, margin)
                    .padding(.top, 8)
                lyricsPanel
                    .padding(.horizontal, margin)
                    .padding(.vertical, 6)
            } else {
                pagingArea(pageWidth: nil, showsCaptions: true)
                    .padding(.top, 10)
                    .transition(.opacity)
            }

            deck
                .padding(.horizontal, margin)
        }
        .padding(.bottom, 6)
    }

    /// Lying on its side the picture stands beside the controls, and the words take the picture's place.
    private func wideLayout(pageWidth: CGFloat) -> some View {
        HStack(spacing: 0) {
            Group {
                if isShowingLyrics {
                    lyricsPanel.padding(.horizontal, 12)
                } else {
                    pagingArea(pageWidth: pageWidth, showsCaptions: false)
                        .padding(.vertical, 18)
                        .clipShape(Rectangle().inset(by: -margin))
                }
            }
            .frame(width: pageWidth)

            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 0)
                if let currentPageContent {
                    SongCaption(title: currentPageContent.title, artist: currentArtistLine(currentPageContent), artists: currentArtists, maximumLines: 1)
                }
                Spacer(minLength: 0)
                deck
            }
            .padding(.horizontal, margin)
        }
        .padding(.vertical, 4)
    }

    private var lyricsPanel: some View {
        LyricsPanel(
            playback: playbackManager,
            controller: playbackManager.lyricsController,
            videoID: currentPlaybackVideoID,
            isPlaying: playbackManager.state == .playing,
            seekToken: lyricsSeekToken,
            request: playbackManager.currentLyricsLookupRequest
        )
        .nowPlayingControlRegion()
        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98)))
    }

    /// Everything that is pressed: the song's line, the transport, and what belongs to the song.
    private var deck: some View {
        VStack(spacing: 0) {
            NowPlayingProgress(playbackManager: playbackManager, isScrubbing: $isScrubbing) { lyricsSeekToken &+= 1 }
                .nowPlayingControlRegion()

            if case .failed(let reason) = playbackManager.state {
                Text("Couldn’t play this song. \(reason)")
                    .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(ShaudiTheme.dangerText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 10)
            }

            playbackControls
                .padding(.top, 18)
            companions
                .padding(.top, 14)
        }
        .frame(maxWidth: 480)
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            Button {
                dismiss()
            } label: {
                topBarSymbol("chevron.down")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss Now Playing")
            .nowPlayingControlRegion()

            // Without a source to name, the room stays, or the buttons would meet in the middle.
            ZStack { source }
                .frame(maxWidth: .infinity)

            Menu {
                if let identity = playbackManager.currentRecommendationIdentity {
                    RecommendationFeedbackButtons(identity: identity) { action in
                        playbackManager.recordRecommendationFeedback(
                            action,
                            for: identity
                        )
                    }

                    Divider()
                }

                if let playable = playbackManager.currentPlayableTrack {
                    if let why = playbackManager.radioExplanation(forVideoID: playable.youtubeVideoID) {
                        Button { radioExplanation = why } label: { Label("Why This Song?", systemImage: "questionmark.circle") }
                    }
                    RadioSongMenuItems(
                        resolve: {
                            let track = playbackManager.currentTrack
                            return await CatalogActions.radioSong(playbackManager.radioSong(for: playable, source: track), of: track)
                        },
                        identity: { playbackManager.radioSong(for: playable, source: playbackManager.currentTrack)?.identity },
                        includesExclusions: true, artists: { currentArtists }
                    )

                    Divider()
                }

                Button {
                    isShowingCoverPicker = true
                } label: {
                    Label("Change Cover", systemImage: "photo.on.rectangle")
                }
                .disabled(currentTrack == nil)

                if customCoverMedia != nil {
                    Button(role: .destructive) {
                        removeCustomCover()
                    } label: {
                        Label("Remove Custom Cover", systemImage: "trash")
                    }
                }
            } label: {
                topBarSymbol("ellipsis")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Now Playing options")
            .nowPlayingControlRegion()
        }
        .foregroundStyle(.white)
    }

    private func topBarSymbol(_ systemImage: String) -> some View {
        Image(systemName: systemImage)
            .font(.system(size: 19, weight: .semibold))
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }

    /// Where the song comes from: the station that is playing, or the playlist.
    @ViewBuilder
    private var source: some View {
        if let station = playbackManager.activeRadioStationID.flatMap({ RadioStationStore.shared.station($0) }) {
            RadioStationChip(name: station.displayName, isLarge: true) {
                dismiss()
                onOpenStation?(station.id)
            }
            .disabled(onOpenStation == nil)
            .nowPlayingControlRegion()
        } else if let name = playlists.first(where: { playbackManager.hasActivePlaylistQueue(for: $0.persistentModelID) })?.name ?? catalogSource {
            Text(name)
                .font(ShaudiTheme.scriptFont(size: 21, relativeTo: .headline, for: name))
                .foregroundStyle(.white.opacity(0.8))
                .lineLimit(1)
                .accessibilityLabel("Playing from \(name)")
        }
    }

    /// The album or artist whose page the song was started on.
    private var catalogSource: String? {
        guard let song = playbackManager.currentTrack?.catalogSong else { return nil }
        if let album = song.albumID, playbackManager.isPlayingCatalog(album) { return song.albumTitle }
        return song.artists.first { $0.artist.map { playbackManager.isPlayingCatalog($0.id) } == true }?.name
    }

    // MARK: Pages

    /// The song, with its neighbours in the queue waiting beyond the edges. `pageWidth` is nil where a page is as wide as
    /// the screen.
    private func pagingArea(pageWidth: CGFloat?, showsCaptions: Bool) -> some View {
        GeometryReader { proxy in
            let width = pageWidth ?? proxy.size.width
            ZStack {
                if horizontalOffset > 0, let previousPage {
                    nowPlayingPage(previousPage, showsCaptions: showsCaptions)
                        .offset(x: horizontalOffset - width)
                }

                if horizontalOffset < 0, let nextPage {
                    nowPlayingPage(nextPage, showsCaptions: showsCaptions)
                        .offset(x: horizontalOffset + width)
                }

                if let currentPageContent {
                    nowPlayingPage(currentPageContent, showsCaptions: showsCaptions, artist: currentArtistLine(currentPageContent), artists: currentArtists)
                        .offset(x: horizontalOffset)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .contentShape(Rectangle())
    }

    private func nowPlayingPage(_ content: PageContent, showsCaptions: Bool, artist: String? = nil, artists: [ArtistCredit] = []) -> some View {
        VStack(spacing: 22) {
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay { artwork(content) }
                .background(ShaudiTheme.dashboardPlaceholder)
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .shadow(color: (light ?? appearanceSettings.primaryColor).opacity(isResting ? 0.18 : 0.42), radius: 36)
                .frame(maxWidth: 440, maxHeight: .infinity)
                .accessibilityHidden(true)

            if showsCaptions {
                ZStack(alignment: .top) {
                    // Room for two lines of a name and one of an artist, so the line below stays put from song to song.
                    SongCaption(title: "A\nA", artist: "A").hidden()
                    SongCaption(title: content.title, artist: artist ?? content.artist, artists: artists)
                }
            }
        }
        .padding(.horizontal, margin)
        .frame(maxWidth: .infinity)
    }

    /// While the song is on its way, the artist's line says so.
    private func currentArtistLine(_ content: PageContent) -> String {
        isFindingSong ? "Finding the song…" : content.artist
    }

    private func artwork(_ content: PageContent) -> some View {
        SongArtworkView(
            request: content.request,
            customCoverID: content.persistedTrack?.customCoverID,
            customCoverMedia: content.coverMedia,
            persistedTrack: content.persistedTrack,
            tier: .large,
            priority: content.priority
        ) {
            artworkPlaceholder
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Controls

    private var playbackControls: some View {
        let control = playbackManager.state.primaryControl
        return HStack(spacing: 0) {
            modeButton(
                "shuffle",
                label: "Shuffle \(playbackManager.isShuffleEnabled ? "on" : "off")",
                isOn: playbackManager.isShuffleEnabled,
                action: playbackManager.toggleShuffle
            )
            Spacer(minLength: 0)
            skipButton("backward.fill", label: "Previous", isEnabled: playbackManager.hasPreviousTrack, action: playbackManager.previousTrack)
            Spacer(minLength: 0)

            Button(action: playbackManager.togglePlayback) {
                Image(systemName: control.systemImage)
                    .font(.system(size: isFindingSong ? 22 : 33, weight: .semibold))
                    .contentTransition(.symbolEffect(.replace))
                    .foregroundStyle(ShaudiTheme.onAccent)
                    .frame(width: 78, height: 78)
                    .background(ShaudiTheme.accent.opacity(isFindingSong ? 0.45 : 1), in: Circle())
                    .overlay { if isFindingSong { LoadingRing(lineWidth: 4).padding(2) } }
                    .contentShape(Circle())
            }
            .buttonStyle(RadioPressStyle())
            .disabled(playbackManager.currentPlayableTrack == nil)
            .accessibilityLabel(control.label)

            Spacer(minLength: 0)
            skipButton("forward.fill", label: "Next", isEnabled: playbackManager.hasNextTrack, action: playbackManager.nextTrack)
            Spacer(minLength: 0)
            modeButton(
                playbackManager.repeatMode == .one ? "repeat.1" : "repeat",
                label: "Repeat \(repeatDescription)",
                isOn: playbackManager.repeatMode != .off,
                action: playbackManager.toggleRepeatMode
            )
        }
        .nowPlayingControlRegion()
    }

    private func skipButton(_ systemImage: String, label: String, isEnabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 62, height: 62)
                .contentShape(Rectangle())
        }
        .buttonStyle(RadioPressStyle())
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.35)
        .accessibilityLabel(label)
    }

    /// Shuffle and repeat. On is coloured and carries a dot, so it does not depend on the colour alone.
    private func modeButton(_ systemImage: String, label: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(isOn ? ShaudiTheme.accentText : .white.opacity(0.75))
                .frame(width: 48, height: 48)
                .overlay(alignment: .bottom) {
                    Circle().fill(ShaudiTheme.accentText).frame(width: 5, height: 5).padding(.bottom, 4).opacity(isOn ? 1 : 0)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(RadioPressStyle())
        .sensoryFeedback(.selection, trigger: isOn)
        .accessibilityLabel(label)
    }

    /// What belongs to the song, under the thumb: its words, what follows it, and the playlists it is in.
    private var companions: some View {
        let next = playbackManager.nextQueueTrack.map { MusicMetadataText.nameAndDetail($0.displayTitle).name }
        return HStack(alignment: .top, spacing: 8) {
            companion("Lyrics", systemImage: isShowingLyrics ? "quote.bubble.fill" : "quote.bubble", isOn: isShowingLyrics) {
                withAnimation(.smooth(duration: 0.4)) { isShowingLyrics.toggle() }
            }
            .sensoryFeedback(.impact(weight: .light), trigger: isShowingLyrics)
            .accessibilityLabel(isShowingLyrics ? "Hide lyrics" : "Show lyrics")

            companion(next.map { "Next: \($0)" } ?? "Queue", systemImage: "list.bullet") { isShowingQueue = true }
                .accessibilityLabel("View Queue")
                .accessibilityValue(next.map { "Next: \($0)" } ?? "")

            companion("Playlists", systemImage: isCurrentTrackInAPlaylist ? "checkmark.rectangle.stack" : "rectangle.stack.badge.plus") {
                isShowingPlaylistPicker = true
            }
            .accessibilityLabel(isCurrentTrackInAPlaylist ? "Manage playlists" : "Add to playlist")
            // A song from an artist's page can be kept once its video is found.
            .disabled(playbackManager.currentPlayableTrack?.youtubeVideoID.isEmpty == true)
        }
        .disabled(playbackManager.currentPlayableTrack == nil)
        // Like the tabs: three names share one line, and holding one shows it large.
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .nowPlayingControlRegion()
    }

    private func companion(
        _ title: String, systemImage: String, isOn: Bool = false, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 20, weight: .medium))
                    .frame(height: 24)
                Text(title)
                    .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote).weight(isOn ? .semibold : .regular))
                    .lineLimit(1)
            }
            .foregroundStyle(isOn ? ShaudiTheme.accentText : .white.opacity(0.82))
            .frame(maxWidth: .infinity, minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(RadioPressStyle())
        .accessibilityShowsLargeContentViewer { Label(title, systemImage: systemImage) }
    }

    /// A compact line above the lyrics: the song stays identified while the artwork steps aside.
    @ViewBuilder
    private var lyricsHeader: some View {
        if let content = currentPageContent {
            HStack(spacing: 14) {
                artwork(content)
                    .frame(width: 54, height: 54)
                    .background(ShaudiTheme.dashboardPlaceholder)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text(MusicMetadataText.nameAndDetail(content.title).name)
                        .font(ShaudiTheme.scriptFont(size: 25, relativeTo: .title3, for: content.title))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                    Text(currentArtistLine(content))
                        .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .subheadline))
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private var artworkPlaceholder: some View {
        Image(systemName: "music.note")
            .font(.largeTitle)
            .foregroundStyle(ShaudiTheme.accentText)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var currentTrack: Track? {
        playbackManager.currentTrack
    }

    private var currentPlaybackVideoID: String? {
        let videoID = playbackManager.currentPlayableTrack?.youtubeVideoID
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return videoID.isEmpty ? nil : videoID
    }

    private var isCurrentTrackInAPlaylist: Bool {
        guard let currentPlaybackVideoID else {
            return false
        }

        return playlists.contains { playlist in
            playlist.tracks.contains {
                $0.youtubeVideoID.trimmingCharacters(in: .whitespacesAndNewlines)
                    == currentPlaybackVideoID
            }
        }
    }

    private var queuePreviewSignature: [String] {
        playbackManager.queue.map(\.youtubeVideoID)
            + ["index:\(playbackManager.currentIndex ?? -1)"]
    }

    private var currentPageContent: PageContent? {
        guard let track = playbackManager.currentPlayableTrack else {
            return nil
        }

        return PageContent(
            title: currentTrack?.displayTitle ?? track.title,
            artist: currentTrack?.displayArtist ?? track.channelTitle ?? "Unknown artist",
            request: ArtworkLookupRequest(playable: track, track: currentTrack),
            persistedTrack: currentTrack,
            coverMedia: customCoverMedia,
            priority: .critical
        )
    }

    private func pageContent(for track: Track?) -> PageContent? {
        guard let track else {
            return nil
        }

        let coverMedia = track.customCoverID.flatMap {
            ArtworkStorage.cachedTrackCover(for: $0)
        }

        return PageContent(
            title: track.displayTitle,
            artist: track.displayArtist ?? "Unknown artist",
            request: ArtworkLookupRequest(track: track),
            persistedTrack: track,
            coverMedia: coverMedia,
            priority: .high
        )
    }

    private func loadLight() async {
        guard let playable = playbackManager.currentPlayableTrack else { return }
        let color = if let track = currentTrack {
            await RadioPalette.shared.color(for: track)
        } else {
            await RadioPalette.shared.color(for: ArtworkLookupRequest(playable: playable, track: nil))
        }
        guard !Task.isCancelled else { return }
        light = color
    }

    private func reloadAdjacentPages() {
        previousPage = pageContent(for: playbackManager.previousQueueTrack)
        nextPage = pageContent(for: playbackManager.nextQueueTrack)
    }

    private func reloadCustomCover() {
        guard let coverID = currentTrack?.customCoverID else {
            customCoverMedia = nil
            return
        }

        if let cached = ArtworkStorage.cachedTrackCover(for: coverID) {
            customCoverMedia = cached
            return
        }

        customCoverMedia = nil
        Task {
            let decoded = await ArtworkStorage.loadTrackCover(for: coverID)
            guard currentTrack?.customCoverID == coverID else { return }
            customCoverMedia = decoded
        }
    }

    private func saveSelectedCover(_ selection: PhotosPickerItem?) {
        guard let selection else {
            return
        }

        Task { @MainActor in
            defer { selectedCover = nil }
            guard let data = try? await selection.loadTransferable(type: Data.self) else {
                didCoverFail = true
                return
            }

            do {
                guard let track = currentTrack else {
                    return
                }

                let coverID = track.customCoverID ?? UUID()
                try await Task.detached(priority: .userInitiated) {
                    try ArtworkStorage.saveTrackCover(data: data, for: coverID)
                }.value
                track.customCoverID = coverID
                coverRevision += 1
                reloadCustomCover()
                reloadAdjacentPages()
            } catch {
                didCoverFail = true
#if DEBUG
                print("[Artwork] Track cover save failed: \(error.localizedDescription)")
#endif
            }
        }
    }

    private func removeCustomCover() {
        guard let track = currentTrack, let coverID = track.customCoverID else {
            return
        }

        ArtworkStorage.deleteTrackCover(for: coverID)
        track.customCoverID = nil
        customCoverMedia = nil
        reloadAdjacentPages()
    }

    private func playerSwipeGesture(
        pageWidth: CGFloat,
        dismissalHeight: CGFloat
    ) -> some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                guard !isGestureSettling else {
                    return
                }

                if dragAxis == nil,
                    (isScrubbing || controlFrames.contains(where: { $0.contains(value.startLocation) }))
                {
                    isGestureSuppressed = true
                }
                guard !isGestureSuppressed, !isScrubbing else {
                    return
                }

                let horizontalDistance = abs(value.translation.width)
                let verticalDistance = abs(value.translation.height)

                if dragAxis == nil {
                    guard max(horizontalDistance, verticalDistance) >= gestureDeadZone else {
                        return
                    }

                    dragAxis = horizontalDistance > verticalDistance
                        ? .horizontal
                        : .vertical
                }

                switch dragAxis {
                case .horizontal:
                    // With lyrics open there are no pages to turn; a sideways swipe must not skip the song.
                    guard !isShowingLyrics else { break }
                    dismissOffset = 0
                    let translation = value.translation.width
                    let hasDestination = translation < 0
                        ? nextPage != nil
                        : previousPage != nil
                    horizontalOffset = hasDestination
                        ? translation
                        : resistedHorizontalOffset(translation)
                case .vertical:
                    horizontalOffset = 0
                    dismissOffset = max(0, value.translation.height)
                case nil:
                    break
                }
            }
            .onEnded { value in
                if isGestureSuppressed || isScrubbing {
                    resetGestureState()
                    return
                }
                guard !isGestureSettling else {
                    return
                }

                switch dragAxis {
                case .horizontal where isShowingLyrics:
                    resetGestureState()
                case .horizontal:
                    finishHorizontalDrag(value, pageWidth: pageWidth)
                case .vertical:
                    finishVerticalDrag(value, dismissalHeight: dismissalHeight)
                case nil:
                    springBackToRest()
                }
            }
    }

    private func finishHorizontalDrag(
        _ value: DragGesture.Value,
        pageWidth: CGFloat
    ) {
        let translation = value.translation.width
        let predictedTranslation = value.predictedEndTranslation.width
        let direction = abs(translation) >= gestureDeadZone
            ? translation
            : predictedTranslation
        let destinationExists = direction < 0
            ? nextPage != nil
            : previousPage != nil
        let shouldComplete = destinationExists
            && (abs(translation) >= trackSwipeDistance
                || abs(predictedTranslation) >= trackSwipePredictedDistance)

        guard shouldComplete else {
            springBackToRest()
            return
        }

        isGestureSettling = true
        let isMovingToNext = direction < 0
        let destinationOffset = isMovingToNext ? -pageWidth : pageWidth

        withAnimation(
            .easeInOut(duration: 0.22),
            completionCriteria: .logicallyComplete
        ) {
            horizontalOffset = destinationOffset
        } completion: {
            if isMovingToNext {
                playbackManager.nextTrack()
            } else {
                playbackManager.previousTrack()
            }

            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                horizontalOffset = 0
                dismissOffset = 0
                dragAxis = nil
                isGestureSettling = false
                isGestureSuppressed = false
            }
        }
    }

    private func finishVerticalDrag(
        _ value: DragGesture.Value,
        dismissalHeight: CGFloat
    ) {
        let downwardTranslation = value.translation.height
        let predictedTranslation = value.predictedEndTranslation.height
        let shouldDismiss = downwardTranslation > 0
            && (downwardTranslation >= dismissDistance
                || predictedTranslation >= dismissPredictedDistance)

        guard shouldDismiss else {
            springBackToRest()
            return
        }

        isGestureSettling = true
        withAnimation(
            .easeOut(duration: 0.22),
            completionCriteria: .logicallyComplete
        ) {
            dismissOffset = max(dismissalHeight + 80, dismissOffset)
        } completion: {
            dismiss()
        }
    }

    private func springBackToRest() {
        isGestureSettling = true
        withAnimation(
            .spring(response: 0.36, dampingFraction: 0.84),
            completionCriteria: .logicallyComplete
        ) {
            horizontalOffset = 0
            dismissOffset = 0
        } completion: {
            dragAxis = nil
            isGestureSettling = false
            isGestureSuppressed = false
        }
    }

    private func resistedHorizontalOffset(_ translation: CGFloat) -> CGFloat {
        translation * 0.16
    }

    private func resetGestureState() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            horizontalOffset = 0
            dismissOffset = 0
            dragAxis = nil
            isGestureSettling = false
            isGestureSuppressed = false
        }
    }

    private var repeatDescription: String {
        switch playbackManager.repeatMode {
        case .off:
            return "off"
        case .playlist:
            return "playlist"
        case .one:
            return "one"
        }
    }
}

/// The night around the song. Its cover is the lamp, and the lamp goes down while the music rests.
private struct SongRoom: View {
    let light: Color
    let strength: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ShaudiTheme.dashboardBackground
            .overlay {
                ZStack {
                    EllipticalGradient(
                        stops: [
                            .init(color: light, location: 0), .init(color: light.opacity(0.8), location: 0.45),
                            .init(color: light.opacity(0), location: 1)
                        ],
                        center: UnitPoint(x: 0.5, y: 0.36), startRadiusFraction: 0, endRadiusFraction: 0.8
                    )
                    .id(light)
                    .transition(.opacity)
                }
                .opacity(strength)
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.8), value: light)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.8), value: strength)
            .ignoresSafeArea()
    }
}

/// A song's name written under its picture, the way one labels a photograph.
private struct SongCaption: View {
    let title: String
    let artist: String
    /// Whose pages the artist's name leads to.
    var artists: [ArtistCredit] = []
    var maximumLines = 2

    var body: some View {
        let (name, detail) = MusicMetadataText.nameAndDetail(title)
        VStack(spacing: 3) {
            Text(name)
                .font(ShaudiTheme.scriptFont(size: 38, relativeTo: .title, for: name))
                .foregroundStyle(.white)
                .lineLimit(maximumLines)
                .minimumScaleFactor(0.65)
            if let detail {
                Text(detail)
                    .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .subheadline).italic())
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
            }
            Group {
                if artists.isEmpty { Text(artist) } else { ArtistLine(text: artist, artists: artists).nowPlayingControlRegion() }
            }
            .font(ShaudiTheme.bodyFont(size: 18, relativeTo: .body))
            .foregroundStyle(.white.opacity(0.78))
            .lineLimit(1)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: artists.isEmpty ? .combine : .contain)
    }
}
