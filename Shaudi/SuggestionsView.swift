//
//  SuggestionsView.swift
//  Shaudi
//

import SwiftUI

/// What Shaudi goes by when it picks songs by itself. The models ship inside the app; only "Sound and feel" goes online.
struct SuggestionsView: View {
    @AppStorage(RecommendationHybridMode.defaultsKey) private var tasteMode = RecommendationHybridMode.off.rawValue
    @AppStorage(RecommendationAcousticMode.defaultsKey) private var soundMode = RecommendationAcousticMode.off.rawValue
    @AppStorage(RecommendationGraphMode.defaultsKey) private var graphMode = RecommendationGraphMode.off.rawValue
    @ObservedObject private var feedback = RecommendationFeedbackStore.shared

    @State private var learnedArtists = 0
    @State private var installed = "Checking…"
    @State private var isInstalling = false
    @State private var isShowingInstalled = false
    @State private var isAskingToAllowAll = false
    @State private var isAskingToForget = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                PageTitle("Suggestions")
                Text("What Shaudi goes by when a single song has ended and it picks the next one. These switches leave Radio as it is: stations go by their own dial, and by the sliders under it.")
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                    .padding(.top, 4)

                RowCard {
                    Toggle(isOn: isTasteOn) { CardRow(title: "Learn my taste", note: tasteNote, systemImage: "heart.text.square") }
                    Toggle(isOn: isGraphOn) {
                        CardRow(
                            title: "Songs people play together", note: "Adds songs that listeners of the current one also play. Works without internet.",
                            systemImage: "person.2"
                        )
                    }
                    Toggle(isOn: isSoundOn) {
                        CardRow(
                            title: "Sound and feel",
                            note: "Prefers a similar energy, mood and tempo. Sends song names and codes to ReccoBeats and Deezer, never sound or what you listened to. Radio does so too, until “Sound and feel” is off in its advanced options.",
                            systemImage: "waveform"
                        )
                    }
                }
                .tint(ShaudiTheme.accent)
                .padding(.top, 20)

                leftOut
                startOver

                DisclosureGroup("What is installed", isExpanded: $isShowingInstalled) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(installed)
                            .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                            .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                        Button(isInstalling ? "Checking…" : "Check and Reinstall", action: reinstall)
                            .buttonStyle(QuietButtonStyle())
                            .disabled(isInstalling)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .disclosureGroupStyle(FoldStyle())
                .padding(.top, 26)
            }
            .font(ShaudiTheme.bodyFont(size: 17))
            .padding(.horizontal, ShaudiTheme.margin)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .pageRoom()
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
        .task { await refresh() }
    }

    // MARK: Switches

    private var isTasteOn: Binding<Bool> {
        Binding(
            get: { tasteMode == RecommendationHybridMode.hybrid.rawValue },
            set: { tasteMode = ($0 ? RecommendationHybridMode.hybrid : .off).rawValue }
        )
    }

    private var isSoundOn: Binding<Bool> {
        Binding(
            get: { soundMode == RecommendationAcousticMode.on.rawValue },
            set: { soundMode = ($0 ? RecommendationAcousticMode.on : .off).rawValue }
        )
    }

    private var isGraphOn: Binding<Bool> {
        Binding(
            get: { graphMode == RecommendationGraphMode.on.rawValue },
            set: { value in
                graphMode = (value ? RecommendationGraphMode.on : .off).rawValue
                if value { Task { _ = await RecommendationGraphManager.shared.installBundledGraphIfNeeded(); await refresh() } }
            }
        )
    }

    private var tasteNote: String {
        let learned = learnedArtists == 0 ? "" : learnedArtists == 1 ? " So far: 1 artist." : " So far: \(learnedArtists.formatted()) artists."
        return "Learns which artists you love and knows which ones go together. Playlist suggestions use it too, and “Your taste” on Radio learns nothing new without it. Nothing leaves this iPhone.\(learned)"
    }

    // MARK: Artists to leave out

    @ViewBuilder
    private var leftOut: some View {
        let artists = feedback.snapshot.excludedArtistNames
        SectionTitle("Artists to leave out")
            .padding(.top, 34)
        if artists.isEmpty {
            Text("None. “Never Show This Artist” in a song’s menu keeps an artist out of suggestions, stations and what plays next.")
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                .padding(.top, 4)
        } else {
            RowCard {
                ForEach(artists, id: \.self) { artist in
                    HStack {
                        Text(artist)
                        Spacer(minLength: 12)
                        Button("Allow Again") { feedback.removeExcludedArtist(artist) }
                            .buttonStyle(HeadingButtonStyle())
                            .accessibilityLabel("Allow \(artist) again")
                    }
                    .frame(minHeight: 52)
                }
            }
            .padding(.top, 8)
            if artists.count > 1 {
                Button("Allow All of Them Again") { isAskingToAllowAll = true }
                    .buttonStyle(QuietButtonStyle())
                    .padding(.top, 12)
                    .confirmationDialog("Allow all \(artists.count) artists again?", isPresented: $isAskingToAllowAll, titleVisibility: .visible) {
                        Button("Allow All") { feedback.clearExcludedArtists() }
                    } message: {
                        Text("Shaudi may suggest \(artists.formatted(.list(type: .and))) again.")
                    }
            }
        }
    }

    // MARK: Starting over

    /// A like is kept twice: with the song, and as part of the learned taste. Forgetting it means both.
    @ViewBuilder
    private var startOver: some View {
        SectionTitle("A fresh start")
            .padding(.top, 34)
        Text("Forgets every “More Like This” and “Less Like This” and allows every artist again. What you play still counts.")
            .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            .padding(.top, 4)
        Button("Forget My Likes and Dislikes") { isAskingToForget = true }
            .buttonStyle(QuietButtonStyle())
            .disabled(feedback.snapshot.isEmpty && learnedArtists == 0)
            .padding(.top, 12)
            .confirmationDialog("Forget your likes and dislikes?", isPresented: $isAskingToForget, titleVisibility: .visible) {
                Button("Forget Them", role: .destructive) {
                    feedback.clearAll()
                    Task { await RecommendationTasteStore.shared.reset(); await refresh() }
                }
            } message: {
                Text("This can’t be undone. Your songs, playlists, stations and listening history stay.")
            }
    }

    // MARK: Installed models

    private func reinstall() {
        isInstalling = true
        Task {
            let outcome = await RecommendationBundleManager.shared.installBundledModelIfNeeded(force: true)
            await refresh(lastOutcome: outcome)
            isInstalling = false
        }
    }

    private func refresh(lastOutcome: RecommendationBundleUpdateOutcome? = nil) async {
        let manager = RecommendationBundleManager.shared
        let size = ByteCountFormatter.string(fromByteCount: Int64(await manager.diskUsage()), countStyle: .file)
        var lines = [await manager.installedManifest().map { "150,000 artists, version \($0.version), \(size)" } ?? "The artists are still being installed."]
        switch lastOutcome {
        case .skipped(let reason): lines.append("Not installed again: \(reason)")
        case .failed: lines.append("Installing didn’t work. Shaudi uses its standard suggestions instead.")
        default: break
        }
        if let graph = await RecommendationGraphManager.shared.installedManifest() {
            lines.append("\(graph.dimensions.nRecordings.formatted()) songs people play together, version \(graph.version)")
        } else if graphMode == RecommendationGraphMode.on.rawValue {
            lines.append("The songs people play together are still being installed.")
        }
        installed = lines.joined(separator: "\n")
        learnedArtists = await RecommendationTasteStore.shared.artistCount
    }
}
