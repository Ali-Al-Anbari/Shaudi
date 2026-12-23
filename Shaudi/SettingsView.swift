//
//  SettingsView.swift
//  Shaudi
//

import SwiftUI

/// Dressing Shaudi up: a small Library on top, and under it everything that can be chosen, shown as what it is. What needs
/// more than a choice opens a page of its own.
struct SettingsView: View {
    private enum Page: Hashable { case stats, suggestions, backup }

    @EnvironmentObject private var appearanceSettings: AppearanceSettings
    @State private var openPage: Page?
    @State private var isChoosingPicture = false
    private let backup = ShaudiBackupService.shared

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    PageTitle("Settings")
                    LookPreview { isChoosingPicture = true }
                        .padding(.top, 6)
                    LookChoices()
                        .padding(.top, 18)

                    RowCard {
                        Toggle(isOn: $appearanceSettings.loveLettersEnabled) {
                            CardRow(title: "Love letters", note: "Little notes that drift by while Shaudi is open.", systemImage: "heart")
                        }
                        .tint(ShaudiTheme.accent)
                        link(.stats, CardRow(title: "Listening stats", note: "What you play, and your Shaudi Wrapped.", systemImage: "chart.bar", opensPage: true))
                        MetadataCleanupSection()
                        link(.suggestions, CardRow(title: "Suggestions", note: "What plays next, and artists to leave out.", systemImage: "music.quarternote.3", opensPage: true))
                        link(.backup, CardRow(title: "Backup", note: backup.status.shortNote, systemImage: "archivebox", opensPage: true))
                    }
                    .padding(.top, 30)

                    Text("made with all my love, for you.")
                        .font(ShaudiTheme.scriptFont(size: 24, relativeTo: .title3))
                        .foregroundStyle(ShaudiTheme.lavenderText)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 40)
                        .padding(.bottom, 32)
                }
                .padding(.horizontal, ShaudiTheme.margin)
            }
            .scrollIndicators(.hidden)
            .pageRoom()
            .toolbarVisibility(.hidden, for: .navigationBar)
            .navigationDestination(item: $openPage) { page in
                switch page {
                case .stats: ListeningStatsView()
                case .suggestions: SuggestionsView()
                case .backup: ShaudiBackupView()
                }
            }
        }
        .bannerPicker(isPresented: $isChoosingPicture)
        .tint(appearanceSettings.primaryTextColor)
    }

    private func link(_ page: Page, _ row: CardRow) -> some View {
        Button { openPage = page } label: { row }
            .buttonStyle(.plain)
    }
}
