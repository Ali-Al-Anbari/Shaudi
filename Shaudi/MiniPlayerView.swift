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

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var dragAxis: DragAxis?
    @State private var horizontalOffset: CGFloat = 0
    @State private var isGestureSettling = false
    @State private var pageWidth: CGFloat = 1

    private let gestureDeadZone: CGFloat = 10
    private let swipeDistance: CGFloat = 64
    private let swipePredictedDistance: CGFloat = 120

    var body: some View {
        let control = playbackManager.state.primaryControl
        HStack(spacing: 0) {
            pages
            transportButton(control.systemImage, label: control.label, action: playbackManager.togglePlayback)
                .overlay {
                    if playbackManager.state.isStarting {
                        LoadingRing(lineWidth: 2.5).frame(width: 40, height: 40).allowsHitTesting(false)
                    }
                }
            transportButton("forward.fill", label: "Next song", action: playbackManager.nextTrack)
                .disabled(!playbackManager.hasNextTrack)
                .opacity(playbackManager.hasNextTrack ? 1 : 0.35)
        }
        .sensoryFeedback(.impact(weight: .light), trigger: playbackManager.state == .playing)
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

    /// The current song, and its neighbours while a swipe pulls one of them in.
    private var pages: some View {
        ZStack {
            if let currentPage {
                miniPlayerPage(currentPage, showsFailure: playbackManager.state.hasFailed, station: activeStation)
                    .offset(x: horizontalOffset)
            }
        }
        .overlay {
            if horizontalOffset > 0, let previousPage {
                miniPlayerPage(previousPage).offset(x: horizontalOffset - pageWidth)
            }
            if horizontalOffset < 0, let nextPage {
                miniPlayerPage(nextPage).offset(x: horizontalOffset + pageWidth)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { pageWidth = max(1, $0) }
        .contentShape(Rectangle())
        .clipped()
        .onTapGesture {
            guard !isGestureSettling, dragAxis == nil else { return }
            onOpen()
        }
        .simultaneousGesture(miniPlayerSwipeGesture(pageWidth: pageWidth))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([currentPage?.title, currentPage?.artist].compactMap { $0 }.joined(separator: ", "))
        .accessibilityValue(playbackManager.state.hasFailed ? "Couldn’t play this song" : "")
        .accessibilityHint("Opens Now Playing")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onOpen() }
        .accessibilityAction(named: activeStation.map { "Open \($0.displayName) Radio" } ?? "Open station") {
            if let station = activeStation { onOpenStation?(station.id) }
        }
        .accessibilityAction(named: "Previous song") {
            if playbackManager.hasPreviousTrack {
                playbackManager.previousTrack()
            }
        }
        .accessibilityAction(named: "Next song") {
            if playbackManager.hasNextTrack {
                playbackManager.nextTrack()
            }
        }
    }

    private func transportButton(_ systemImage: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: systemImage == "stop.fill" ? 15 : 21, weight: .semibold))
                .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 46, height: 48)
                .contentShape(Rectangle())
        }
        .buttonStyle(RadioPressStyle())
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

            VStack(alignment: .leading, spacing: 0) {
                title(content.title)
                    .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                    .lineLimit(1)
                    // With very large text little of a name would be left; there it may shrink a bit first.
                    .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 0.6 : 1)

                if showsFailure {
                    Text("Couldn’t play this song")
                        .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .subheadline))
                        .foregroundStyle(ShaudiTheme.dangerText)
                        .lineLimit(1)
                } else if let artist = miniPlayerArtist(content.artist) {
                    HStack(spacing: 6) {
                        Text(artist)
                            .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .subheadline))
                            .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                            .lineLimit(1)
                        if let station, let onOpenStation {
                            // Each takes what it needs; only two long names share the line half and half.
                            RadioStationChip(name: station.displayName) { onOpenStation(station.id) }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
    }

    /// The song's name by hand, "(Live at Wembley)" small behind it.
    private func title(_ title: String) -> Text {
        let (name, detail) = MusicMetadataText.nameAndDetail(title)
        let script = Text(name).font(ShaudiTheme.scriptFont(size: 21, relativeTo: .headline, for: name))
        guard let detail else { return script }
        return Text("\(script)  \(Text(detail).font(ShaudiTheme.bodyFont(size: 14, relativeTo: .subheadline).italic()))")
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
        .frame(width: 48, height: 48)
        .background(ShaudiTheme.dashboardPlaceholder)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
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
            .foregroundStyle(ShaudiTheme.accentText)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The line between the song and the tabs is the song itself: it fills as the song plays.
struct SongLine: View {
    @ObservedObject var playbackManager: PlaybackManager
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isTabVisible) private var isVisible
    @State private var progress = 0.0

    private var isRunning: Bool { playbackManager.state == .playing && scenePhase == .active && isVisible }

    var body: some View {
        Rectangle()
            .fill(.white.opacity(0.12))
            .overlay {
                Rectangle()
                    .fill(ShaudiTheme.accentText)
                    // A scale of exactly zero is ignored, which would draw the whole line.
                    .scaleEffect(x: max(progress, 0.001), anchor: .leading)
            }
            .frame(height: 2)
            .clipShape(Capsule())
            .accessibilityHidden(true)
            .onAppear(perform: update)
            .onChange(of: playbackManager.currentPlayableTrack?.id) { update() }
            // A paused song may have been moved in the player.
            .onChange(of: isVisible) { update() }
            .task(id: isRunning) {
                update()
                while isRunning, !Task.isCancelled {
                    // The line is short: once a second moves it by a point or two.
                    try? await Task.sleep(for: .seconds(1), tolerance: .milliseconds(200))
                    update()
                }
            }
    }

    private func update() {
        let duration = playbackManager.currentEffectivePlaybackDuration ?? 0
        progress = duration > 0 ? min(1, max(0, (playbackManager.currentPlaybackProgressTime ?? 0) / duration)) : 0
    }
}

extension PlaybackManager.PlaybackState {
    /// What the primary button does in `PlaybackManager.togglePlayback()`.
    var primaryControl: (systemImage: String, label: String) {
        switch self {
        case .playing: ("pause.fill", "Pause")
        case .resolving, .loading: ("stop.fill", "Stop")
        case .failed: ("arrow.clockwise", "Try Again")
        case .idle, .paused: ("play.fill", "Play")
        }
    }

    var hasFailed: Bool {
        if case .failed = self { true } else { false }
    }

    /// The song is on its way: found and loaded, but not heard yet.
    var isStarting: Bool {
        switch self {
        case .resolving, .loading: true
        default: false
        }
    }
}
