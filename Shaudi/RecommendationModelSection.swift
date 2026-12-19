//
//  RecommendationModelSection.swift
//  Shaudi
//

import SwiftUI

// Settings for the optional on-device recommendation model. Everything here is local; the only
// network use is downloading the model file, and only on an unmetered connection.
struct RecommendationModelSection: View {
    @AppStorage(RecommendationHybridMode.defaultsKey) private var modeRaw = RecommendationHybridMode.off.rawValue
    @State private var status = "Checking…"
    @State private var isUpdating = false
    @State private var learned = ""

    private var isOn: Binding<Bool> {
        Binding(get: { modeRaw == RecommendationHybridMode.hybrid.rawValue }, set: { modeRaw = ($0 ? RecommendationHybridMode.hybrid : .off).rawValue })
    }

    var body: some View {
        Toggle("Use On-Device Model", isOn: isOn)
        Text("Adds a 150,000-artist taste model to Radio and playlist suggestions. Your listening never leaves this device. Off keeps the standard recommendations.")
            .font(.footnote)
            .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
        Divider()
        Text(status)
            .font(.footnote)
            .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
        if !learned.isEmpty {
            Text(learned).font(.footnote).foregroundStyle(ShaudiTheme.dashboardSecondaryText)
        }
        Button(isUpdating ? "Updating…" : "Update Model on Wi-Fi") {
            isUpdating = true
            Task {
                let outcome = await RecommendationBundleManager.shared.update()
                await refresh(lastOutcome: outcome)
                isUpdating = false
            }
        }
        .disabled(isUpdating)
        Button("Reset Learned Taste", role: .destructive) {
            Task { await RecommendationTasteStore.shared.reset(); await refresh() }
        }
        .task { await refresh() }
    }

    private func refresh(lastOutcome: RecommendationBundleUpdateOutcome? = nil) async {
        let manager = RecommendationBundleManager.shared
        let manifest = await manager.installedManifest()
        let bytes = await manager.diskUsage()
        var text = manifest.map { "Model \($0.version), \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))" } ?? "No model installed"
        switch lastOutcome {
        case .upToDate: text += " — up to date"
        case .installed: text += " — installed"
        case .skipped(let reason): text += " — not updated (\(reason))"
        case .failed: text += " — update failed, using the standard recommendations"
        case nil: break
        }
        status = text
        let taste = RecommendationTasteStore.shared
        let artists = await taste.artistCount
        learned = artists > 0 ? "Learned from \(artists) artists." : ""
    }
}
