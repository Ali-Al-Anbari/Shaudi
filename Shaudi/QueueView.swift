//
//  QueueView.swift
//  Shaudi
//

import SwiftUI

struct QueueView: View {
    @ObservedObject var playbackManager: PlaybackManager
    @Environment(\.dismiss) private var dismiss
    @State private var explanation: RadioExplanation?

    var body: some View {
        NavigationStack {
            ZStack {
                ShaudiTheme.dashboardBackground.ignoresSafeArea()

                if playbackManager.currentPlayableTrack == nil {
                    ContentUnavailableView(
                        "Nothing Playing",
                        systemImage: "music.note",
                        description: Text("Start playing a track to see the queue.")
                    )
                } else {
                    queueList
                }
            }
            .navigationTitle("Up Next")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                    .foregroundStyle(ShaudiTheme.accentText)
                }
            }
        }
        .tint(ShaudiTheme.accentText)
        .sheet(item: $explanation) { RadioWhyView(explanation: $0) }
    }

    // MARK: - List

    private var queueList: some View {
        List {
            // Currently Playing section
            if let current = playbackManager.currentPlayableTrack {
                let source = playbackManager.currentTrack
                Section("Now Playing") {
                    queueRow(
                        title: current.title,
                        artist: source?.displayArtist ?? current.channelTitle,
                        artworkRequest: ArtworkLookupRequest(playable: current, track: source),
                        customCoverID: source?.customCoverID,
                        persistedTrack: source,
                        priority: .critical,
                        isCurrentTrack: true,
                        feedbackIdentity: playbackManager.currentRecommendationIdentity,
                        videoID: current.youtubeVideoID,
                        radioSong: playbackManager.radioSong(for: current, source: source)
                    )
                    .listRowBackground(ShaudiTheme.accent.opacity(0.14))
                }
            }

            // Upcoming section
            let upcoming = playbackManager.upcomingQueueTracks
            if !upcoming.isEmpty {
                Section("Up Next") {
                    ForEach(Array(upcoming.enumerated()), id: \.offset) { offset, track in
                        queueRow(
                            title: track.displayTitle,
                            artist: track.displayArtist,
                            artworkRequest: ArtworkLookupRequest(track: track),
                            customCoverID: track.customCoverID,
                            persistedTrack: track,
                            priority: offset == 0 ? .high : .normal,
                            isCurrentTrack: false,
                            feedbackIdentity: playbackManager.recommendationIdentity(for: track),
                            videoID: track.youtubeVideoID,
                            radioSong: playbackManager.recommendationIdentity(for: track).map {
                                RadioSongRef(identity: $0, videoID: track.youtubeVideoID, artworkURL: track.thumbnailURL)
                            } ?? RadioSongRef(track: track)
                        )
                        .contentShape(Rectangle())
                        .onTapGesture {
                            playbackManager.jumpToQueueItem(upcomingIndex: offset)
                            dismiss()
                        }
                        .listRowBackground(ShaudiTheme.dashboardCard)
                    }
                    .onDelete { offsets in
                        for index in offsets.sorted().reversed() {
                            playbackManager.removeFromQueue(upcomingIndex: index)
                        }
                    }
                    .onMove { source, destination in
                        playbackManager.moveQueue(from: source, to: destination)
                    }
                }
            } else {
                Section("Up Next") {
                    Text("No upcoming tracks")
                        .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                        .foregroundStyle(.secondary)
                        .listRowBackground(ShaudiTheme.dashboardCard)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(ShaudiTheme.dashboardBackground)
        .environment(\.editMode, .constant(.active))
    }

    // MARK: - Row

    private func queueRow(
        title: String,
        artist: String?,
        artworkRequest: ArtworkLookupRequest,
        customCoverID: UUID?,
        persistedTrack: Track?,
        priority: ArtworkPriority,
        isCurrentTrack: Bool,
        feedbackIdentity: SongIdentity?,
        videoID: String,
        radioSong: RadioSongRef?
    ) -> some View {
        HStack(spacing: 12) {
            artwork(
                request: artworkRequest,
                customCoverID: customCoverID,
                persistedTrack: persistedTrack,
                priority: priority
            )

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(
                        isCurrentTrack
                            ? ShaudiTheme.bodyFont(size: 16, relativeTo: .headline).weight(.semibold)
                            : ShaudiTheme.bodyFont(size: 16, relativeTo: .headline)
                    )
                    .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                    .lineLimit(2)

                if let artist, !artist.isEmpty {
                    Text(artist)
                        .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .subheadline))
                        .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            if isCurrentTrack {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.caption)
                    .foregroundStyle(ShaudiTheme.accentText)
            }

            if feedbackIdentity != nil || radioSong != nil {
                Menu {
                    if let feedbackIdentity {
                        RecommendationFeedbackButtons(identity: feedbackIdentity) { action in
                            playbackManager.recordRecommendationFeedback(
                                action,
                                for: feedbackIdentity
                            )
                        }
                    }
                    if let why = playbackManager.radioExplanation(forVideoID: videoID) {
                        Button { explanation = why } label: { Label("Why This Song?", systemImage: "questionmark.circle") }
                    }
                    if let radioSong {
                        Divider()
                        RadioSongMenuItems(resolve: { radioSong }, includesExclusions: true)
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.headline)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Song actions")
            }
        }
        .padding(.vertical, 4)
    }

    private func artwork(
        request: ArtworkLookupRequest,
        customCoverID: UUID?,
        persistedTrack: Track?,
        priority: ArtworkPriority
    ) -> some View {
        SongArtworkView(
            request: request,
            customCoverID: customCoverID,
            persistedTrack: persistedTrack,
            tier: .thumbnail,
            priority: priority
        ) {
            artworkPlaceholder
        }
        .frame(width: 44, height: 44)
        .background(ShaudiTheme.accent.opacity(0.16))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var artworkPlaceholder: some View {
        Image(systemName: "music.note")
            .font(.headline)
            .foregroundStyle(ShaudiTheme.accentText)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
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
            Label("Don't Recommend This Artist", systemImage: "person.crop.circle.badge.xmark")
        }
    }
}
