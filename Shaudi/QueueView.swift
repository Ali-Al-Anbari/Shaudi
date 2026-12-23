//
//  QueueView.swift
//  Shaudi
//

import SwiftUI

/// The song that is playing and everything that follows it. A tap plays from there, the grips change the order.
struct QueueView: View {
    @ObservedObject var playbackManager: PlaybackManager
    @Environment(\.dismiss) private var dismiss
    @State private var explanation: RadioExplanation?

    var body: some View {
        NavigationStack {
            Group {
                if let current = playbackManager.currentPlayableTrack {
                    queue(current)
                } else {
                    QuietNote(
                        systemImage: "music.note", title: "Nothing is playing",
                        message: "Start a song, and what follows it is listed here."
                    )
                    .frame(maxHeight: .infinity)
                }
            }
            .shaudiTitle("Up next")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .shaudiSheet()
        }
        .tint(ShaudiTheme.accentText)
        .sheet(item: $explanation) { RadioWhyView(explanation: $0) }
    }

    private func queue(_ current: PlayableTrack) -> some View {
        let source = playbackManager.currentTrack
        let upcoming = playbackManager.upcomingSongs
        return List {
            HStack(spacing: 4) {
                SongRowLabel(
                    title: source?.displayTitle ?? current.title,
                    artist: source?.displayArtist ?? current.channelTitle,
                    request: ArtworkLookupRequest(playable: current, track: source),
                    customCoverID: source?.customCoverID,
                    track: source,
                    isPlaying: playbackManager.state == .playing
                )
                menu(
                    title: source?.displayTitle ?? current.title, videoID: current.youtubeVideoID, feedback: playbackManager.currentRecommendationIdentity,
                    song: playbackManager.radioSong(for: current, source: source)
                )
            }
            .padding(.leading, 12)
            .background(ShaudiTheme.accent.opacity(0.18), in: RoundedRectangle(cornerRadius: ShaudiTheme.cardRadius, style: .continuous))
            .padding(.horizontal, -12)
            .pageRow(top: 10, bottom: 14)

            if upcoming.isEmpty {
                Text("Nothing follows this song. “Play Next” and “Add to Queue” in a song’s menu put one here.")
                    .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .body))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                    .pageRow(top: 4)
            }

            ForEach(upcoming) { song in
                HStack(spacing: 4) {
                    Button { jump(to: song) } label: { SongRowLabel(track: song.track) }
                        .buttonStyle(.plain)
                        .accessibilityHint("Plays from here")
                    menu(
                        title: song.track.displayTitle, videoID: song.track.youtubeVideoID, feedback: playbackManager.recommendationIdentity(for: song.track),
                        song: playbackManager.recommendationIdentity(for: song.track).map {
                            RadioSongRef(identity: $0, videoID: song.track.youtubeVideoID, artworkURL: song.track.thumbnailURL)
                        } ?? RadioSongRef(track: song.track),
                        remove: { remove(song) }
                    )
                }
                .pageRow()
            }
            .onMove { source, destination in
                playbackManager.moveQueue(from: source, to: destination)
            }
        }
        .listStyle(.plain)
        .environment(\.defaultMinListRowHeight, 1)
        // Shows the grips. Taking a song out is in its menu, where it is not hit by accident.
        .environment(\.editMode, .constant(.active))
    }

    private func menu(
        title: String, videoID: String, feedback: SongIdentity?, song: RadioSongRef?, remove: (() -> Void)? = nil
    ) -> some View {
        Menu {
            if let feedback {
                RecommendationFeedbackButtons(identity: feedback) { action in
                    playbackManager.recordRecommendationFeedback(action, for: feedback)
                }
            }
            if let why = playbackManager.radioExplanation(forVideoID: videoID) {
                Button("Why This Song?", systemImage: "questionmark.circle") { explanation = why }
            }
            if let song {
                Divider()
                RadioSongMenuItems(resolve: { song }, includesExclusions: true)
            }
            if let remove {
                Divider()
                Button("Remove from Queue", systemImage: "minus.circle", role: .destructive, action: remove)
            }
        } label: {
            SongMenuDots(song: title)
        }
    }

    private func jump(to song: PlaybackManager.UpcomingSong) {
        guard let index = playbackManager.upcomingSongs.firstIndex(where: { $0.id == song.id }) else { return }
        playbackManager.jumpToQueueItem(upcomingIndex: index)
        dismiss()
    }

    private func remove(_ song: PlaybackManager.UpcomingSong) {
        guard let index = playbackManager.upcomingSongs.firstIndex(where: { $0.id == song.id }) else { return }
        withAnimation { playbackManager.removeFromQueue(upcomingIndex: index) }
    }
}

struct RecommendationFeedbackButtons: View {
    let identity: SongIdentity
    let action: (RecommendationFeedbackAction) -> Void

    var body: some View {
        Button {
            action(.moreLikeThis)
        } label: {
            Label("More Like This", systemImage: "hand.thumbsup")
        }

        Button {
            action(.lessLikeThis)
        } label: {
            Label("Less Like This", systemImage: "hand.thumbsdown")
        }

        Button(role: .destructive) {
            action(.dontRecommendArtist)
        } label: {
            Label("Don’t Recommend This Artist", systemImage: "person.crop.circle.badge.xmark")
        }
    }
}
