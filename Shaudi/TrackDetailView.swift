//
//  TrackDetailView.swift
//  Shaudi
//

import SwiftData
import SwiftUI

/// Everything about one saved song: its cover and light, what can be changed about it, and the playlists it is on.
struct TrackDetailView: View {
    let track: Track
    let queue: [Track]
    let playbackOrigin: PlaybackOrigin

    @EnvironmentObject private var playbackManager: PlaybackManager
    @Environment(\.modelContext) private var modelContext
    @Environment(AppNavigator.self) private var navigator: AppNavigator?
    @Query(sort: \Playlist.dateCreated, order: .reverse) private var playlists: [Playlist]
    @State private var router = SongRouter()
    @State private var isChangingLink = false
    @State private var light: Color?

    private var isCurrent: Bool { playbackManager.isCurrent(track) }

    var body: some View {
        // It may have been deleted on another tab, where this page still stands open.
        let _ = navigator?.tab
        if track.isGone { GonePage() } else { page }
    }

    private var page: some View {
        let title = MusicMetadataText.nameAndDetail(track.displayTitle)
        return CoverPage(name: title.name, light: light) {
            cover
        } details: {
            VStack(alignment: .leading, spacing: 1) {
                if let artist = track.displayArtist {
                    Text(artist).font(ShaudiTheme.bodyFont(size: 19, relativeTo: .headline))
                }
                if let detail = title.detail {
                    Text(detail).font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                }
            }
            .foregroundStyle(ShaudiTheme.dashboardPrimaryText.opacity(0.8))
        } controls: {
            SongControls(track: track, start: play)
        } barButton: {
            RoundPlayButton(name: title.name, isActive: isCurrent, size: 36, start: play)
        } rows: {
            changes.pageRow(top: 8, bottom: 26)
            playlistRows
            Text(story)
                .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                .pageRow(top: 24, bottom: 8)
        }
        .tint(ShaudiTheme.accentText)
        .songRoutes(router, origin: playbackOrigin) { queue }
        .sheet(isPresented: $isChangingLink) {
            TrackEditorView(
                title: "Change the link", actionTitle: "Save", initialTrackTitle: track.title, initialYouTubeURL: track.youtubeURL,
                onSave: changeLink
            )
        }
        .task(id: [track.customCoverID?.uuidString, track.officialArtworkURL?.absoluteString]) {
            light = await RadioPalette.shared.color(for: track)
        }
        .onAppear { playbackManager.preResolve([track.youtubeVideoID], owner: "trackDetail", context: .trackDetail, priority: .immediate) }
        .onDisappear { playbackManager.cancelPreResolution(owner: "trackDetail") }
        .toolbar {
            Menu {
                Button("Edit Song", systemImage: "pencil") { router.sheet = .edit(track) }
                Button("Trim Song", systemImage: "scissors") { router.sheet = .trim(track) }
                Button("Change YouTube Link", systemImage: "link") { isChangingLink = true }

                Divider()

                RadioSongMenuItems { RadioSongRef(track: track) }

                if isCurrent {
                    Divider()
                    Button("Stop Playing", systemImage: "stop") { playbackManager.stop() }
                }
            } label: {
                Label("Song Actions", systemImage: "ellipsis")
            }
            // Untinted, the symbol turns dark by itself when the cover behind it is bright.
            .tint(.primary)
        }
    }

    private var cover: some View {
        // The page asks for a picture that is not quite square; a cover is, so its edges are cut.
        Color.clear
            .overlay {
                SongArtworkView(
                    request: ArtworkLookupRequest(track: track), customCoverID: track.customCoverID, persistedTrack: track,
                    tier: .large, priority: .high
                ) {
                    Image(systemName: "music.note")
                        .font(.system(size: 60, weight: .light))
                        .foregroundStyle(ShaudiTheme.lavenderText)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(ShaudiTheme.dashboardPlaceholder)
                }
            }
            .clipped()
    }

    private var changes: some View {
        RowCard {
            Button { router.sheet = .edit(track) } label: {
                CardRow(title: "Name and cover", note: "Title, artist and a picture of your own", verb: "Edit")
            }
            Button { router.sheet = .trim(track) } label: {
                CardRow(title: "What plays", note: whatPlays, verb: "Trim")
            }
            Button { isChangingLink = true } label: {
                CardRow(title: "YouTube link", note: track.youtubeURL.absoluteString.replacing(/^https?:\/\/(www\.)?/, with: ""), verb: "Change")
            }
        }
        .buttonStyle(.plain)
    }

    private var whatPlays: String {
        guard let duration = track.duration, duration.isFinite, duration > 0 else { return "Its length isn’t known yet" }
        if track.playbackStartTime == nil, track.playbackEndTime == nil {
            return "The whole song, \(YouTubeDuration.formatted(duration))"
        }
        return "From \(YouTubeDuration.formatted(track.playbackStartTime ?? 0)) to \(YouTubeDuration.formatted(track.playbackEndTime ?? duration))"
    }

    @ViewBuilder
    private var playlistRows: some View {
        SectionTitle("Playlists").pageRow(bottom: 4)
        if playlists.isEmpty {
            QuietNote(
                systemImage: "music.note.list", title: "No playlists yet", message: "Start one with this song.",
                actionTitle: "New Playlist"
            ) { router.sheet = .addToPlaylist(track) }
                .pageRow()
        }
        ForEach(playlists) { playlist in
            let isOn = track.playlists.contains { $0 === playlist }
            Button {
                if isOn { track.playlists.removeAll { $0 === playlist } } else { track.playlists.append(playlist) }
            } label: {
                PlaylistChoice(playlist: playlist, isChosen: isOn)
            }
            .buttonStyle(.plain)
            .accessibilityHint(isOn ? "Takes the song out" : "Adds the song")
            .sensoryFeedback(.selection, trigger: isOn)
            .pageRow(top: 6, bottom: 6)
        }
    }

    private var story: String {
        var text = "In your Library since \(track.dateAdded.formatted(date: .long, time: .omitted)). "
        if track.playCount == 0 {
            text += "Not played yet."
        } else {
            text += "Played \(track.playCount.counted("time", "times"))"
            text += track.lastPlayedAt.map { ", most recently \($0.howLongAgo)." } ?? "."
        }
        if let refreshed = track.metadataLastRefreshed {
            text += " Its details came from YouTube on \(refreshed.formatted(date: .long, time: .shortened))."
        }
        return text
    }

    private func play() { playbackManager.play(track, in: queue, origin: playbackOrigin) }

    /// Returns what is wrong, or nil once the song uses the new link.
    private func changeLink(_ request: TrackEditorView.SaveRequest) -> String? {
        let newID = request.youtubeVideo.id
        let isChangingVideo = newID != track.youtubeVideoID
        let sameVideo = FetchDescriptor<Track>(predicate: #Predicate { $0.youtubeVideoID == newID })
        if isChangingVideo, let count = try? modelContext.fetchCount(sameVideo), count > 0 {
            return "This video is already in your Library."
        }
        guard track.youtubeURL != request.youtubeVideo.url else { return nil }
        guard let metadata = request.metadata else { return "The video hasn’t been looked up yet. Please try again." }

        track.youtubeURL = request.youtubeVideo.url
        track.youtubeVideoID = newID
        track.channelTitle = metadata.channelTitle
        track.thumbnailURL = metadata.thumbnailURL
        track.duration = metadata.duration
        track.metadataLastRefreshed = .now
        track.playbackStartTime = nil
        track.playbackEndTime = nil
        track.authoritativeRecommendationTitle = nil
        track.authoritativeRecommendationArtist = nil
        track.clearResolvedOfficialArtwork()
        if isChangingVideo { track.refreshNormalizedMetadata() }
        return nil
    }
}

/// Play or pause the song, or put it behind the one that is playing. Only this part watches the player.
private struct SongControls: View {
    let track: Track
    let start: () -> Void
    @EnvironmentObject private var playbackManager: PlaybackManager

    var body: some View {
        let isCurrent = playbackManager.isCurrent(track)
        let control = isCurrent ? playbackManager.state.primaryControl : (systemImage: "play.fill", label: "Play")
        VStack(alignment: .leading, spacing: 12) {
            Button {
                if isCurrent { playbackManager.togglePlayback() } else { start() }
            } label: {
                Label(control.label, systemImage: control.systemImage)
            }
            .buttonStyle(MainButtonStyle())

            if isCurrent, case .failed(let message) = playbackManager.state {
                Text(message)
                    .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .subheadline))
                    .foregroundStyle(ShaudiTheme.dangerText)
            }

            if playbackManager.currentPlayableTrack != nil {
                HStack(spacing: 10) { QueueMenuItems { track } }
                    .labelStyle(.titleOnly)
                    .buttonStyle(QuietButtonStyle(fillsWidth: true))
            }
        }
    }
}

extension PlaybackManager {
    /// Whether this song is the one in the player, from the Library or from Radio.
    func isCurrent(_ track: Track) -> Bool { isCurrentTrack(track) || isCurrentPlayable(track.youtubeVideoID) }
}
