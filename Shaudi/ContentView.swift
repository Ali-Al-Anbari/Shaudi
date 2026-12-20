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

private enum RootTab: Hashable {
    case library
    case search
    case radio
    case playlists
    case settings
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

private struct TabVisibilityKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// True when the enclosing root tab is currently on screen and not covered by Now Playing.
    var isTabVisible: Bool {
        get { self[TabVisibilityKey.self] }
        set { self[TabVisibilityKey.self] = newValue }
    }
}

struct ContentView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var playbackManager: PlaybackManager
    @EnvironmentObject private var appearanceSettings: AppearanceSettings
    @State private var selectedTab: RootTab = .library
    @State private var isShowingNowPlaying = false
    @StateObject private var loveLetterCoordinator = AmbientLoveLetterCoordinator()

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
            TabView(selection: $selectedTab) {
                LibraryView()
                    .environment(\.isTabVisible, selectedTab == .library && !isShowingNowPlaying)
                    .tag(RootTab.library)

                SearchView()
                    .environment(\.isTabVisible, selectedTab == .search && !isShowingNowPlaying)
                    .tag(RootTab.search)

                RadioView()
                    .environment(\.isTabVisible, selectedTab == .radio && !isShowingNowPlaying)
                    .tag(RootTab.radio)

                PlaylistsView()
                    .environment(\.isTabVisible, selectedTab == .playlists && !isShowingNowPlaying)
                    .tag(RootTab.playlists)

                SettingsView()
                    .environment(\.isTabVisible, selectedTab == .settings && !isShowingNowPlaying)
                    .tag(RootTab.settings)
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if playbackManager.currentPlayableTrack != nil {
                MiniPlayerView(
                    playbackManager: playbackManager,
                    onOpen: { isShowingNowPlaying = true },
                    onOpenStation: { id in
                        selectedTab = .radio
                        RadioStationStore.shared.requestOpen(id)
                    }
                )
                .padding(.horizontal, 8)
                .padding(.top, 6)
                .padding(.bottom, 6)
            }

            RootTabBar(selectedTab: $selectedTab)
            }

            AmbientLoveLetterOverlay(
                coordinator: loveLetterCoordinator,
                isEnabled: appearanceSettings.loveLettersEnabled,
                isAppActive: scenePhase == .active,
                accentColor: appearanceSettings.primaryColor
            )

            // Confirmations for Radio actions taken from any song menu, just above the playback bar.
            RadioNoticeToast()
                .frame(maxHeight: .infinity, alignment: .bottom)
                .padding(.bottom, 150)
        }
        .fullScreenCover(isPresented: $isShowingNowPlaying) {
            ZStack {
                NowPlayingView(playbackManager: playbackManager)

                AmbientLoveLetterOverlay(
                    coordinator: loveLetterCoordinator,
                    isEnabled: appearanceSettings.loveLettersEnabled,
                    isAppActive: scenePhase == .active,
                    accentColor: appearanceSettings.primaryColor
                )
            }
            .overlay(alignment: .bottom) { RadioNoticeToast().padding(.bottom, 110) }
            .presentationBackground(.clear)
        }
        // This is the surface behind every tab and its NavigationStack.  Keeping it
        // safe-area-filling prevents transparent navigation regions from revealing
        // the system's default black window background.
        .background(ShaudiTheme.dashboardBackground.ignoresSafeArea())
        .tint(appearanceSettings.primaryColor)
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
            guard let playlist = modelContext.registeredModel(for: playlistID) as Playlist?
                ?? (modelContext.model(for: playlistID) as? Playlist)
            else {
                return
            }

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

private struct RootTabBar: View {
    @Binding var selectedTab: RootTab
    @EnvironmentObject private var appearanceSettings: AppearanceSettings

    var body: some View {
        HStack(spacing: 4) {
            tabButton(.library, title: "Library", systemImage: "music.note.house")
            tabButton(.search, title: "Search", systemImage: "magnifyingglass")
            tabButton(.radio, title: "Radio", systemImage: "dot.radiowaves.left.and.right")
            tabButton(.playlists, title: "Playlists", systemImage: "music.note.list")
            tabButton(.settings, title: "Settings", systemImage: "gearshape.fill")
        }
        .padding(6)
        .shaudiGlassSurface(in: Capsule())
        .padding(.horizontal, 12)
        .padding(.top, 2)
        .safeAreaPadding(.bottom, 8)
    }

    private func tabButton(
        _ tab: RootTab,
        title: String,
        systemImage: String
    ) -> some View {
        Button {
            selectedTab = tab
        } label: {
            VStack(spacing: 3) {
                Image(systemName: systemImage)
                    .font(.system(size: 17, weight: .semibold))

                Text(title)
                    .font(.caption2.weight(.medium))
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
            .background {
                if selectedTab == tab {
                    Color.clear
                        .shaudiGlassSurface(
                            in: Capsule(),
                            tint: appearanceSettings.primaryColor,
                            isInteractive: true
                        )
                }
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(
            selectedTab == tab
                ? Color.black
                : Color.white.opacity(0.72)
        )
        .accessibilityAddTraits(selectedTab == tab ? .isSelected : [])
    }
}

#Preview {
    ContentView()
        .environmentObject(PlaybackManager())
        .modelContainer(for: [Track.self, Playlist.self], inMemory: true)
}
