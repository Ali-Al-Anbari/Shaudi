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
    /// Who sings it, as far as is known without looking anything up.
    let identity: () -> SongIdentity?
    /// Offered where a song is already part of what a station is playing (Now Playing, Queue).
    var includesExclusions = false
    /// Everyone on the song, where more is known than its lead artist.
    var artists: (() -> [ArtistCredit])?

    @EnvironmentObject private var playbackManager: PlaybackManager
    @ObservedObject private var store = RadioStationStore.shared

    private var activeStation: RadioStation? { playbackManager.activeRadioStationID.flatMap { store.station($0) } }

    var body: some View {
        GoToArtistItems(artists: artists?() ?? identity().map { ArtistCredit.all(in: $0.artist, song: $0.title) } ?? [])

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

        NeverShowArtistButton(identity: identity)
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

extension RadioSongMenuItems {
    /// For a saved song.
    init(track: Track) {
        self.init(
            resolve: { RadioSongRef(track: track) }, identity: { RadioSongRef(track: track)?.identity }, artists: { ArtistCredit.all(of: track) }
        )
    }
}

/// Keeps an artist out of everything Shaudi picks by itself: the automatic queue, every station, playlist suggestions.
/// The listener's own songs, searches and queue stay. Settings lists these artists under Suggestions.
struct NeverShowArtistButton: View {
    let identity: () -> SongIdentity?
    @EnvironmentObject private var playbackManager: PlaybackManager
    @ObservedObject private var feedback = RecommendationFeedbackStore.shared

    var body: some View {
        if let identity = identity(), !identity.artist.isEmpty {
            if feedback.snapshot.isArtistExcluded(identity.artist) {
                Button("Allow This Artist Again", systemImage: "person.crop.circle.badge.checkmark") {
                    feedback.removeExcludedArtist(identity.artist)
                    RadioStationStore.shared.notice = "\(RecommendationFeedbackSnapshot.artistToExclude(from: identity.artist)) may be suggested again"
                }
            } else {
                Button("Never Show This Artist", systemImage: "person.crop.circle.badge.xmark", role: .destructive) {
                    playbackManager.recordRecommendationFeedback(.dontRecommendArtist, for: identity)
                    RadioStationStore.shared.notice = "\(RecommendationFeedbackSnapshot.artistToExclude(from: identity.artist)) won’t be suggested any more"
                }
            }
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
                VStack(alignment: .leading, spacing: 18) {
                    SectionTitle(explanation.headline)
                    ForEach(explanation.reasons, id: \.self) { reason in
                        HStack(alignment: .firstTextBaseline, spacing: 14) {
                            RadioSignalMark(size: 18, tint: ShaudiTheme.accentText)
                            Text(reason)
                                .font(ShaudiTheme.bodyFont(size: 18, relativeTo: .body))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if let footnote = explanation.footnote {
                        Text(footnote)
                            .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                            .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                            .padding(.top, 4)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, ShaudiTheme.margin)
                .padding(.bottom, ShaudiTheme.margin)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .shaudiSheet()
        }
        .presentationDetents([.medium, .large])
    }
}
