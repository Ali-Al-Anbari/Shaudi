//
//  ShaudiApp.swift
//  Shaudi
//
//  Created by Ali Al Anbari on 9/10/26.
//

import SwiftUI
import SwiftData

@main
struct ShaudiApp: App {
    @StateObject private var playbackManager = PlaybackManager()
    @StateObject private var appearanceSettings = AppearanceSettings.shared
    @State private var isShowingLaunchScreen = true

    var body: some Scene {
        WindowGroup {
            ZStack {
                ContentView()
                    .environmentObject(playbackManager)
                    .environmentObject(appearanceSettings)

                if isShowingLaunchScreen {
                    ShaudiLaunchView()
                        .transition(.opacity)
                }
            }
            .task(priority: .background) {
                // Ensure existing unpacked models and regenerable caches stay excluded from iCloud device backups.
                DeviceBackupExclusion.excludeExistingRegenerableFiles()
                // Warm lightweight local caches first so early artwork/acoustic lookups share ISRCs immediately.
                await OfficialArtworkResolver.shared.warm()
                if RecommendationAcousticMode.current == .on { await AcousticFeatureService.shared.warm() }
                // Unpacks and verifies the models shipped in the app, off the main actor, after launch settles.
                try? await Task.sleep(for: .seconds(5))
                await RecommendationBundleManager.shared.ensureBundledModel()
                if RecommendationGraphMode.current == .on { await RecommendationGraphManager.shared.ensureBundledGraph() }
            }
            .task {
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 0.45)) {
                    isShowingLaunchScreen = false
                }
            }
        }
        .modelContainer(for: [Track.self, Playlist.self, ListeningHistoryEntry.self])
    }
}

/// The greeting: the name, and who it is for. It lies in the same night as every page, so it only has to fade away.
private struct ShaudiLaunchView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHeartGlowing = false

    var body: some View {
        VStack(spacing: 10) {
            Text("Shaudi")
                .font(ShaudiTheme.scriptFont(size: 96, relativeTo: .largeTitle))
                .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                .shadow(color: ShaudiTheme.accent.opacity(0.5), radius: 18)

            Text("made with all my love, for you.")
                .font(ShaudiTheme.scriptFont(size: 27, relativeTo: .title2))
                .foregroundStyle(ShaudiTheme.lavenderText)

            Image(systemName: "heart.fill")
                .font(.system(size: 20))
                .foregroundStyle(ShaudiTheme.accentText)
                .scaleEffect(isHeartGlowing ? 1.14 : 0.92)
                .opacity(isHeartGlowing ? 1 : 0.62)
                .padding(.top, 14)
        }
        .multilineTextAlignment(.center)
        .minimumScaleFactor(0.5)
        .padding(.horizontal, ShaudiTheme.margin)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { PageBackground() }
        .onAppear {
            // A heart that stands still is lit all the time.
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.75).repeatForever(autoreverses: true)) {
                isHeartGlowing = true
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Shaudi. Made with all my love, for you.")
    }
}
