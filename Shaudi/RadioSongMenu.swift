//
//  RadioSongMenu.swift
//  Shaudi
//

import SwiftUI

// What every song menu in Shaudi offers for Radio, in one place: start a station, add the song to one, and, while a
// station plays, add it to that station's songs or keep it (or its artist) off that station for good.

/// The Radio items of a song's menu. `resolve` is asked for the song only when an item is chosen, so a menu costs nothing
/// to build and a search result can look its identity up first.
struct RadioSongMenuItems: View {
    let resolve: () async -> RadioSongRef?
    /// Offered where a song is already part of what a station is playing (Now Playing, Queue).
    var includesExclusions = false

    @EnvironmentObject private var playbackManager: PlaybackManager
    @ObservedObject private var store = RadioStationStore.shared

    private var activeStation: RadioStation? { playbackManager.activeRadioStationID.flatMap { store.station($0) } }

    var body: some View {
        Button { run { RadioActions.start($0, store: store, playback: playbackManager) } } label: {
            Label("Start a Radio", systemImage: "dot.radiowaves.left.and.right")
        }

        Menu {
            if store.sorted.isEmpty {
                Text("No stations yet")
            } else {
                ForEach(store.sorted) { station in
                    Button { run { RadioActions.add($0, to: station, store: store) } } label: {
                        Label(station.displayName, systemImage: station.isPinned ? "pin" : "dot.radiowaves.left.and.right")
                    }
                }
            }
        } label: {
            Label("Add to Radio Station", systemImage: "plus.circle")
        }

        if let station = activeStation {
            Button { run { RadioActions.add($0, to: station, store: store) } } label: {
                Label("Add to Station Seeds", systemImage: "waveform.badge.plus")
            }
            if includesExclusions {
                Button(role: .destructive) {
                    run { song in
                        store.exclude(song: song.identity, from: station.id)
                        store.notice = "“\(song.identity.title)” won’t play on \(station.displayName)"
                    }
                } label: {
                    Label("Never Play This Song Here", systemImage: "nosign")
                }
                Button(role: .destructive) {
                    run { song in
                        store.exclude(artist: song.identity.artist, from: station.id)
                        store.notice = "\(RecommendationEngine.leadArtist(song.identity.artist)) won’t play on \(station.displayName)"
                    }
                } label: {
                    Label("Never Play This Artist Here", systemImage: "person.fill.xmark")
                }
            }
        }
    }

    private func run(_ action: @escaping @MainActor (RadioSongRef) -> Void) {
        Task { @MainActor in
            guard let song = await resolve() else {
                store.notice = "Radio can’t build a station from this one"
                return
            }
            action(song)
        }
    }
}

// MARK: - Why this song?

struct RadioWhyView: View {
    let explanation: RadioExplanation
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(explanation.headline)
                        .font(ShaudiTheme.scriptFont(size: 28, relativeTo: .title))
                        .foregroundStyle(ShaudiTheme.accentText)
                    ForEach(explanation.reasons, id: \.self) { reason in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            RadioSignalMark(size: 16)
                            Text(reason)
                                .font(ShaudiTheme.bodyFont(size: 18, relativeTo: .body))
                                .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if let footnote = explanation.footnote {
                        Text(footnote)
                            .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote))
                            .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                            .padding(.top, 6)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            .background(ShaudiTheme.dashboardBackground)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(ShaudiTheme.dashboardBackground)
    }
}
