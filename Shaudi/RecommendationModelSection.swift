//
//  RecommendationModelSection.swift
//  Shaudi
//

import SwiftUI

// Settings for the optional on-device recommendation model. The model ships inside the app and is
// installed locally; nothing here uses the network.
struct RecommendationModelSection: View {
    @AppStorage(RecommendationHybridMode.defaultsKey) private var modeRaw = RecommendationHybridMode.off.rawValue
    @AppStorage(RecommendationAcousticMode.defaultsKey) private var acousticRaw = RecommendationAcousticMode.off.rawValue
    @AppStorage(RecommendationGraphMode.defaultsKey) private var graphRaw = RecommendationGraphMode.off.rawValue
    @State private var status = "Checking…"
    @State private var isInstalling = false
    @State private var learned = ""

    private var isOn: Binding<Bool> {
        Binding(get: { modeRaw == RecommendationHybridMode.hybrid.rawValue }, set: { modeRaw = ($0 ? RecommendationHybridMode.hybrid : .off).rawValue })
    }

    var body: some View {
        Toggle("Use On-Device Model", isOn: isOn)
        Text("Adds a 150,000-artist taste model, included with the app, to Radio and playlist suggestions. It works offline and your listening never leaves this device. Off keeps the standard recommendations.")
            .font(.footnote)
            .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
        Toggle("Song Graph (Experimental)", isOn: Binding(
            get: { graphRaw == RecommendationGraphMode.on.rawValue },
            set: { value in
                graphRaw = (value ? RecommendationGraphMode.on : .off).rawValue
                if value { Task { _ = await RecommendationGraphManager.shared.installBundledGraphIfNeeded(); await refresh() } }
            }
        ))
        Text("Adds songs that listeners of the current song also play, from a 200,000-song graph included with the app. Works offline and uses no listening history. Radio only. Off by default.")
            .font(.footnote)
            .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
        Toggle("Acoustic Matching (Experimental)", isOn: Binding(
            get: { acousticRaw == RecommendationAcousticMode.on.rawValue },
            set: { acousticRaw = ($0 ? RecommendationAcousticMode.on : .off).rawValue }
        ))
        Text("Lets Radio prefer songs that sound similar (energy, mood, tempo). Looks up song names and codes on ReccoBeats and Deezer in the background, never while a song is starting or buffering, and never sends audio or your listening history. Off by default.")
            .font(.footnote)
            .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
        Divider()
        Text(status)
            .font(.footnote)
            .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
        if !learned.isEmpty {
            Text(learned).font(.footnote).foregroundStyle(ShaudiTheme.dashboardSecondaryText)
        }
        Button(isInstalling ? "Verifying…" : "Verify and Reinstall Model") {
            isInstalling = true
            Task {
                let outcome = await RecommendationBundleManager.shared.installBundledModelIfNeeded(force: true)
                await refresh(lastOutcome: outcome)
                isInstalling = false
            }
        }
        .disabled(isInstalling)
        Button("Reset Learned Taste", role: .destructive) {
            Task { await RecommendationTasteStore.shared.reset(); await refresh() }
        }
        .task { await refresh() }
    }

    private func refresh(lastOutcome: RecommendationBundleUpdateOutcome? = nil) async {
        let manager = RecommendationBundleManager.shared
        let manifest = await manager.installedManifest()
        let bytes = await manager.diskUsage()
        var text = manifest.map { "Model \($0.version) installed on this device (\(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)))" }
            ?? "Model is installing in the background"
        switch lastOutcome {
        case .skipped(let reason): text += " — not installed now (\(reason))"
        case .failed: text += " — could not be installed, using the standard recommendations"
        default: break
        }
        if let graph = await RecommendationGraphManager.shared.installedManifest() {
            text += "\nSong graph \(graph.version) installed (\(graph.dimensions.nRecordings.formatted()) songs)"
        } else if graphRaw == RecommendationGraphMode.on.rawValue {
            text += "\nSong graph is installing in the background"
        }
        status = text
        let taste = RecommendationTasteStore.shared
        let artists = await taste.artistCount
        learned = artists > 0 ? "Learned from \(artists) artists." : ""
    }
}
