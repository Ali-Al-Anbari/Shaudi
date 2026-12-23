//
//  ContentView.swift
//  Shaudi
//
//  Created by Ali Al Anbari on 9/10/26.
//

import Combine
import SwiftUI
import SwiftData
import PhotosUI
import UIKit

enum RootTab: Hashable, CaseIterable {
    case library
    case search
    case radio
    case playlists
    case settings

    /// The middle of the tab's place in the tray, from 0 to 1.
    var position: CGFloat {
        (CGFloat(Self.allCases.firstIndex(of: self) ?? 0) + 0.5) / CGFloat(Self.allCases.count)
    }
}

struct ShaudiGlassSurface<SurfaceShape: Shape>: ViewModifier {
    let shape: SurfaceShape
    let tint: Color?
    let isInteractive: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            if let tint {
                content.glassEffect(
                    isInteractive
                        ? .regular.tint(tint).interactive()
                        : .regular.tint(tint),
                    in: shape
                )
            } else {
                content.glassEffect(
                    isInteractive ? .regular.interactive() : .regular,
                    in: shape
                )
            }
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .background((tint ?? .clear).opacity(0.12), in: shape)
                .overlay {
                    shape.stroke(.white.opacity(0.24), lineWidth: 1)
                }
                .shadow(color: .black.opacity(0.16), radius: 12, y: 5)
        }
    }
}

extension View {
    func shaudiGlassSurface<SurfaceShape: Shape>(
        in shape: SurfaceShape,
        tint: Color? = nil,
        isInteractive: Bool = false
    ) -> some View {
        modifier(
            ShaudiGlassSurface(
                shape: shape,
                tint: tint,
                isInteractive: isInteractive
            )
        )
    }
}

extension EnvironmentValues {
    /// The tab a page belongs to. It never changes, unlike what `AppNavigator` holds.
    @Entry var rootTab: RootTab?

    /// True when the enclosing root tab is currently on screen and not covered by Now Playing. Set by `clearsTray()`.
    @Entry var isTabVisible = true
}

/// Where the listener is, and what covers the edges of the page they see. An object, not environment values: pages already
/// on a navigation stack are never told when such a value changes, nor does a safe area set around the stack reach them.
@MainActor @Observable
final class AppNavigator {
    var tab: RootTab = .library
    var isPlayerOpen = false
    /// How much of a page's lower edge the tray covers.
    var trayHeight: CGFloat = 0
    /// The space the notch takes at either side in landscape. Pages run on behind it; their content stays clear.
    var sideInset: CGFloat = 0
    /// The system's text size, which pages already open would not hear of either.
    var textSize: DynamicTypeSize?
    /// Words the Library could not find, to be looked for on YouTube. Search takes them over and clears them.
    var youTubeQuery: String?
    /// Counts taps on the tab that is already open: its pages close, and the first one goes back to its top.
    private(set) var returns = 0

    func select(_ chosen: RootTab) {
        if chosen == tab { returns += 1 } else { tab = chosen }
    }

    func searchYouTube(for words: String) {
        youTubeQuery = words
        tab = .search
    }
}

struct ContentView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var textSize
    @EnvironmentObject private var playbackManager: PlaybackManager
    @EnvironmentObject private var appearanceSettings: AppearanceSettings
    @State private var navigator = AppNavigator()
    @StateObject private var loveLetterCoordinator = AmbientLoveLetterCoordinator()
    @State private var bottomSafeArea: CGFloat = 0

    var body: some View {
        ZStack(alignment: .bottom) {
            TabView(selection: $navigator.tab) {
                page(.library) { LibraryView() }
                page(.search) { SearchView() }
                page(.radio) { RadioView() }
                page(.playlists) { PlaylistsView() }
                page(.settings) { SettingsView() }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .environment(navigator)
            // Pages run on behind the clock, the notch and the bars instead of being cut off beside them.
            // The keyboard too: each page makes room for it itself. If this did as well, the pages would slide up under
            // the Dynamic Island.
            .ignoresSafeArea()

            bars

            AmbientLoveLetterOverlay(
                coordinator: loveLetterCoordinator,
                isEnabled: appearanceSettings.loveLettersEnabled,
                isAppActive: scenePhase == .active,
                heart: (navigator.tab.position, navigator.trayHeight)
            )

            // Confirmations for actions taken from any song menu, just above the bars.
            RadioNoticeToast(isActive: !navigator.isPlayerOpen)
                .padding(.bottom, navigator.trayHeight + 12)
        }
        .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: {
            bottomSafeArea = $0.bottom
            navigator.sideInset = max($0.leading, $0.trailing)
        }
        .onChange(of: textSize, initial: true) { navigator.textSize = textSize }
        .accessibilityHidden(navigator.isPlayerOpen)
        .fullScreenCover(isPresented: $navigator.isPlayerOpen) {
            ZStack {
                NowPlayingView(playbackManager: playbackManager, onOpenStation: openStation)

                AmbientLoveLetterOverlay(
                    coordinator: loveLetterCoordinator,
                    isEnabled: appearanceSettings.loveLettersEnabled,
                    isAppActive: scenePhase == .active
                )
            }
            .overlay(alignment: .bottom) { RadioNoticeToast().padding(.bottom, 110) }
            .accessibilityAddTraits(.isModal)
            .presentationBackground(.clear)
        }
        // This is the surface behind every tab and its NavigationStack.  Keeping it
        // safe-area-filling prevents transparent navigation regions from revealing
        // the system's default black window background.
        .background(ShaudiTheme.dashboardBackground.ignoresSafeArea())
        .tint(appearanceSettings.primaryTextColor)
        .onAppear {
            playbackManager.configureListeningHistory(modelContext: modelContext)
            RadioStationStore.shared.connect(to: playbackManager)
        }
        .task(priority: .utility) {
            // Wait for launch and initial playback to settle before checking weekly automatic backup.
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled else { return }
            await ShaudiBackupService.shared.runAutomaticBackupIfDue(modelContext: modelContext)
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard newPhase == .active else { return }
            Task(priority: .utility) {
                await ShaudiBackupService.shared.runAutomaticBackupIfDue(modelContext: modelContext)
            }
        }
        .onChange(of: playbackManager.playbackStartEvent) { _, event in
            recordRecentlyPlayedPlaylist(for: event)
        }
    }

    private func page(_ tab: RootTab, @ViewBuilder content: () -> some View) -> some View {
        content()
            .environment(\.rootTab, tab)
            .tag(tab)
    }

    private var bars: some View {
        BottomTray(
            playbackManager: playbackManager,
            selectedTab: navigator.tab,
            onSelect: navigator.select,
            onOpenPlayer: { navigator.isPlayerOpen = true },
            onOpenStation: openStation,
            letterID: loveLetterCoordinator.visibleLetter?.id
        )
        .environment(\.isTabVisible, !navigator.isPlayerOpen)
        // It reaches down a little beside the home indicator, like the system's own floating bars.
        .padding(.bottom, bottomSafeArea > 0 ? -12 : 8)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { navigator.trayHeight = $0 }
        .background(alignment: .bottom) {
            // The last lines of a page sink into the night instead of being cut by the tray's edge.
            LinearGradient(
                stops: [
                    .init(color: ShaudiTheme.dashboardBackground.opacity(0), location: 0),
                    .init(color: ShaudiTheme.dashboardBackground.opacity(0.9), location: 0.5),
                    .init(color: ShaudiTheme.dashboardBackground, location: 1)
                ],
                startPoint: .top, endPoint: .bottom
            )
            .padding(.top, -28)
            .ignoresSafeArea(edges: [.bottom, .horizontal])
            .allowsHitTesting(false)
        }
        // The keyboard covers the bars; it does not push them up the page.
        .frame(maxHeight: .infinity, alignment: .bottom)
        .ignoresSafeArea(.keyboard, edges: .bottom)
    }

    private func openStation(_ id: UUID) {
        navigator.tab = .radio
        RadioStationStore.shared.requestOpen(id)
    }

    private func recordRecentlyPlayedPlaylist(
        for event: PlaybackManager.PlaybackStartEvent?
    ) {
        guard
            let event,
            case .playlist(let playlistID) = event.origin
        else {
            return
        }

        do {
            // Asked of the store: a playlist deleted while it plays is gone there, but not yet from memory.
            let saved = FetchDescriptor<Playlist>(predicate: #Predicate { $0.persistentModelID == playlistID })
            guard let playlist = try modelContext.fetch(saved).first else { return }

            playlist.lastPlayedAt = .now
            try modelContext.save()

#if DEBUG
            print("[RecentlyPlayed] updated playlist=\(playlistID) track=\(event.trackID)")
#endif
        } catch {
#if DEBUG
            print("[RecentlyPlayed] update failed: \(error.localizedDescription)")
#endif
        }
    }
}

/// The song that is playing and the five tabs, on one surface. The launch screen's heart marks the open tab.
private struct BottomTray: View {
    @ObservedObject var playbackManager: PlaybackManager
    let selectedTab: RootTab
    let onSelect: (RootTab) -> Void
    let onOpenPlayer: () -> Void
    let onOpenStation: (UUID) -> Void
    /// The heart beats once when it sends a letter.
    let letterID: UUID?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Namespace private var heart

    private let shape = RoundedRectangle(cornerRadius: 28, style: .continuous)

    var body: some View {
        // Side by side where height is scarce, as in landscape.
        let layout = verticalSizeClass == .compact ? AnyLayout(HStackLayout(spacing: 14)) : AnyLayout(VStackLayout(spacing: 0))
        layout {
            if playbackManager.currentPlayableTrack != nil {
                VStack(spacing: 8) {
                    MiniPlayerView(
                        playbackManager: playbackManager,
                        onOpen: onOpenPlayer,
                        onOpenStation: onOpenStation
                    )
                    SongLine(playbackManager: playbackManager)
                        .padding(.horizontal, 2)
                }
                .padding(.leading, 12)
                .padding(.trailing, 6)
                .padding(.top, 10)
            }

            HStack(spacing: 0) {
                tabButton(.library, title: "Library", systemImage: "music.note.house")
                tabButton(.search, title: "Search", systemImage: "magnifyingglass")
                tabButton(.radio, title: "Radio", systemImage: "dot.radiowaves.left.and.right")
                tabButton(.playlists, title: "Playlists", systemImage: "music.note.list")
                tabButton(.settings, title: "Settings", systemImage: "gearshape.fill")
            }
            .padding(.horizontal, 6)
            .animation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.82), value: selectedTab)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isTabBar)
        }
        .background(ShaudiTheme.dashboardCard, in: shape)
        .overlay { shape.strokeBorder(ShaudiTheme.hairline, lineWidth: 1) }
        .frame(maxWidth: verticalSizeClass == .compact ? .infinity : 560)
        .padding(.horizontal, 10)
        .sensoryFeedback(.selection, trigger: selectedTab)
    }

    private func tabButton(_ tab: RootTab, title: String, systemImage: String) -> some View {
        let isSelected = selectedTab == tab
        return Button {
            onSelect(tab)
        } label: {
            VStack(spacing: 3) {
                Image(systemName: systemImage)
                    .font(.system(size: 19, weight: .semibold))
                    .frame(height: 22)

                Text(title)
                    .font(ShaudiTheme.bodyFont(size: 13, relativeTo: .caption).weight(isSelected ? .semibold : .regular))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)

                ZStack {
                    if isSelected {
                        Image(systemName: "heart.fill")
                            .font(.system(size: 8))
                            .symbolEffect(.bounce, value: reduceMotion ? nil : letterID)
                            .matchedGeometryEffect(id: "heart", in: heart)
                    }
                }
                .frame(height: 8)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 10)
            .padding(.bottom, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(isSelected ? ShaudiTheme.accentText : ShaudiTheme.dashboardSecondaryText)
        // Five names share one line, as in every tab bar: they stop growing here, and holding one shows it large.
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .accessibilityShowsLargeContentViewer {
            Label(title, systemImage: systemImage)
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

#Preview {
    ContentView()
        .environmentObject(PlaybackManager())
        .modelContainer(for: [Track.self, Playlist.self], inMemory: true)
}
