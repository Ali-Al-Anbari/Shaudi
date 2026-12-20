//
//  MiniPlayerView.swift
//  Shaudi
//

import SwiftUI

struct MiniPlayerView: View {
    private enum DragAxis: Equatable {
        case horizontal
        case vertical
    }

    private struct PageContent {
        let title: String
        let artist: String?
        let request: ArtworkLookupRequest
        let customCoverID: UUID?
        let persistedTrack: Track?
        let priority: ArtworkPriority
    }

    @ObservedObject var playbackManager: PlaybackManager
    @ObservedObject private var radioStore: RadioStationStore
    let onOpen: () -> Void
    /// Opens the Radio station that is playing; nil where the bar cannot navigate.
    var onOpenStation: ((UUID) -> Void)?

    init(
        playbackManager: PlaybackManager,
        radioStore: RadioStationStore = .shared,
        onOpen: @escaping () -> Void,
        onOpenStation: ((UUID) -> Void)? = nil
    ) {
        self.playbackManager = playbackManager
        _radioStore = ObservedObject(wrappedValue: radioStore)
        self.onOpen = onOpen
        self.onOpenStation = onOpenStation
    }
    @State private var dragAxis: DragAxis?
    @State private var horizontalOffset: CGFloat = 0
    @State private var isGestureSettling = false

    private let gestureDeadZone: CGFloat = 10
    private let swipeDistance: CGFloat = 64
    private let swipePredictedDistance: CGFloat = 120

    var body: some View {
        HStack(spacing: 8) {
            GeometryReader { geometry in
                let pageWidth = max(1, geometry.size.width)

                ZStack {
                    if horizontalOffset > 0, let previousPage {
                        miniPlayerPage(previousPage)
                            .offset(x: horizontalOffset - pageWidth)
                    }

                    if horizontalOffset < 0, let nextPage {
                        miniPlayerPage(nextPage)
                            .offset(x: horizontalOffset + pageWidth)
                    }

                    if let currentPage {
                        miniPlayerPage(currentPage, showsFailure: playbackManager.state.hasFailed, station: activeStation)
                            .offset(x: horizontalOffset)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .clipped()
                .onTapGesture {
                    guard !isGestureSettling, dragAxis == nil else {
                        return
                    }
                    onOpen()
                }
                .simultaneousGesture(miniPlayerSwipeGesture(pageWidth: pageWidth))
            }
            .frame(height: 48)
            .accessibilityLabel("Open Now Playing")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { onOpen() }
            .accessibilityAction(named: activeStation.map { "Open \($0.displayName) Radio" } ?? "Open station") {
                if let station = activeStation { onOpenStation?(station.id) }
            }
            .accessibilityAction(named: "Previous track") {
                if playbackManager.hasPreviousTrack {
                    playbackManager.previousTrack()
                }
            }
            .accessibilityAction(named: "Next track") {
                if playbackManager.hasNextTrack {
                    playbackManager.nextTrack()
                }
            }

            miniPlayerControl(
                systemImage: playbackManager.state.primaryControl.systemImage,
                label: playbackManager.state.primaryControl.label,
                isEnabled: playbackManager.currentPlayableTrack != nil
            ) {
                playbackManager.togglePlayback()
            }

        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .shaudiGlassSurface(
            in: RoundedRectangle(cornerRadius: 22, style: .continuous)
        )
        .onChange(of: playbackManager.currentPlayableTrack?.id) { _, _ in
            resetMiniPlayerGesture()
#if DEBUG
            if let content = currentPage {
                let artist = miniPlayerArtist(content.artist) ?? ""
                print("[MiniPlayer] title=\"\(content.title)\"")
                print("[MiniPlayer] artist=\"\(artist)\"")
                print("[MiniPlayer] artistEmpty=\(artist.isEmpty)")
            }
#endif
        }
    }

    private func miniPlayerControl(
        systemImage: String,
        label: String,
        isEnabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(
                    isEnabled
                        ? ShaudiTheme.accent
                        : ShaudiTheme.accent.opacity(0.35)
                )
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .accessibilityLabel(label)
    }

    private var currentPage: PageContent? {
        guard let track = playbackManager.currentPlayableTrack else {
            return nil
        }
        let source = playbackManager.currentTrack
        return PageContent(
            title: source?.displayTitle ?? track.title,
            // A saved Track can carry an explicit artist override. Prefer that
            // display identity over the transient playback channel value.
            artist: source?.displayArtist ?? track.channelTitle,
            request: ArtworkLookupRequest(playable: track, track: source),
            customCoverID: source?.customCoverID,
            persistedTrack: source,
            priority: .critical
        )
    }

    /// The station that is playing, if any. Search-started Radio and everything else has none.
    private var activeStation: RadioStation? {
        playbackManager.activeRadioStationID.flatMap { radioStore.station($0) }
    }

    private var previousPage: PageContent? {
        pageContent(for: playbackManager.previousQueueTrack)
    }

    private var nextPage: PageContent? {
        pageContent(for: playbackManager.nextQueueTrack)
    }

    private func pageContent(for track: Track?) -> PageContent? {
        guard let track else {
            return nil
        }
        return PageContent(
            title: track.displayTitle,
            artist: track.displayArtist,
            request: ArtworkLookupRequest(track: track),
            customCoverID: track.customCoverID,
            persistedTrack: track,
            priority: .high
        )
    }

    private func miniPlayerPage(_ content: PageContent, showsFailure: Bool = false, station: RadioStation? = nil) -> some View {
        HStack(spacing: 12) {
            artwork(for: content)

            VStack(alignment: .leading, spacing: 2) {
                Text(content.title)
                    .font(.custom("SnellRoundhand", size: 17, relativeTo: .headline))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                if showsFailure {
                    Text("Couldn't play this song")
                        .font(ShaudiTheme.bodyFont(size: 12, relativeTo: .caption))
                        .foregroundStyle(.red)
                        .lineLimit(1)
                } else if let artist = miniPlayerArtist(content.artist) {
                    HStack(spacing: 6) {
                        Text(artist)
                            .font(ShaudiTheme.bodyFont(size: 12, relativeTo: .caption))
                            .foregroundStyle(Color.white.opacity(0.84))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .minimumScaleFactor(0.85)
                            .frame(minWidth: 36, alignment: .leading)
                        if let station, let onOpenStation {
                            // The station's name yields first when it is long; the artist keeps at least a few letters.
                            RadioStationChip(name: station.displayName) { onOpenStation(station.id) }
                                .frame(maxWidth: 150)
                                .layoutPriority(1)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)

            Spacer(minLength: 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func miniPlayerArtist(_ artist: String?) -> String? {
        let trimmed = artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private func artwork(for content: PageContent) -> some View {
        SongArtworkView(
            request: content.request,
            customCoverID: content.customCoverID,
            persistedTrack: content.persistedTrack,
            tier: .thumbnail,
            priority: content.priority
        ) {
            artworkPlaceholder
        }
        .frame(width: 44, height: 44)
        .background(ShaudiTheme.accent.opacity(0.16))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func miniPlayerSwipeGesture(pageWidth: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: gestureDeadZone)
            .onChanged { value in
                guard !isGestureSettling else {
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
                guard dragAxis == .horizontal else {
                    return
                }

                let translation = value.translation.width
                let hasDestination = translation < 0
                    ? nextPage != nil
                    : previousPage != nil
                horizontalOffset = hasDestination
                    ? translation
                    : translation * 0.16
            }
            .onEnded { value in
                guard !isGestureSettling else {
                    return
                }
                guard dragAxis == .horizontal else {
                    resetMiniPlayerGesture()
                    return
                }

                let translation = value.translation.width
                let predicted = value.predictedEndTranslation.width
                let direction = abs(translation) >= gestureDeadZone ? translation : predicted
                let destinationExists = direction < 0
                    ? nextPage != nil
                    : previousPage != nil
                let shouldComplete = destinationExists
                    && (abs(translation) >= swipeDistance
                        || abs(predicted) >= swipePredictedDistance)

                guard shouldComplete else {
                    springMiniPlayerBack()
                    return
                }

                isGestureSettling = true
                let movesToNext = direction < 0
                withAnimation(
                    .easeInOut(duration: 0.22),
                    completionCriteria: .logicallyComplete
                ) {
                    horizontalOffset = movesToNext ? -pageWidth : pageWidth
                } completion: {
                    if movesToNext {
                        playbackManager.nextTrack()
                    } else {
                        playbackManager.previousTrack()
                    }
                    resetMiniPlayerGesture()
                }
            }
    }

    private func springMiniPlayerBack() {
        isGestureSettling = true
        withAnimation(
            .spring(response: 0.34, dampingFraction: 0.84),
            completionCriteria: .logicallyComplete
        ) {
            horizontalOffset = 0
        } completion: {
            dragAxis = nil
            isGestureSettling = false
        }
    }

    private func resetMiniPlayerGesture() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            horizontalOffset = 0
            dragAxis = nil
            isGestureSettling = false
        }
    }

    private var artworkPlaceholder: some View {
        Image(systemName: "music.note")
            .font(.headline)
            .foregroundStyle(ShaudiTheme.accent)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension PlaybackManager.PlaybackState {
    /// What the primary button does in `PlaybackManager.togglePlayback()`.
    var primaryControl: (systemImage: String, label: String) {
        switch self {
        case .playing: ("pause.fill", "Pause")
        case .resolving, .loading: ("xmark", "Cancel loading")
        case .failed: ("arrow.clockwise", "Retry")
        case .idle, .paused: ("play.fill", "Play")
        }
    }

    var hasFailed: Bool {
        if case .failed = self { true } else { false }
    }
}
