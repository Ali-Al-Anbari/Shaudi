//
//  ListeningHistoryView.swift
//  Shaudi
//

import SwiftData
import SwiftUI

/// Every play of the last five days, day by day: the place to find the song that was on yesterday evening.
struct ListeningHistoryView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var playbackManager: PlaybackManager
    @StateObject private var viewport = PreResolutionViewport(
        owner: "history.all", context: .history, priority: .background, limit: { $0.listTargets + 1 }
    )
    @Query private var tracks: [Track]
    @State private var router = SongRouter()
    @State private var entries: [ListeningHistoryEntry] = []
    @State private var reachedEnd = false
    private let displayCutoff = ListeningHistoryStats.displayCutoff()

    var body: some View {
        let saved = tracks.byVideoID
        let order = Dictionary(uniqueKeysWithValues: entries.enumerated().map { ($0.element.id, $0.offset) })
        let days = Dictionary(grouping: entries) { Calendar.current.startOfDay(for: $0.startedAt) }
        List {
            PageTitle("Listening history")
                .pageRow()

            ForEach(days.keys.sorted(by: >), id: \.self) { day in
                SectionTitle(day.dayName)
                    .pageRow(top: 16, bottom: 4)
                ForEach(days[day] ?? []) { entry in
                    HistorySongRow(
                        entry: entry, track: saved[entry.youtubeVideoID],
                        when: entry.startedAt.formatted(date: .omitted, time: .shortened), router: router
                    )
                    .preResolvesWhileVisible(entry.youtubeVideoID, order: order[entry.id] ?? 0, in: viewport)
                    .onAppear { if entry.id == entries.last?.id { loadNextBatch() } }
                    .pageRow()
                }
            }

            if reachedEnd {
                if entries.isEmpty {
                    QuietNote(
                        systemImage: "clock.arrow.circlepath", title: "Nothing in the last five days",
                        message: "Songs you play appear here. Older plays still count in your stats."
                    )
                    .pageRow(top: 24)
                } else {
                    Text("Older plays still count in your stats.")
                        .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                        .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                        .pageRow(top: 18, bottom: 24)
                }
            }
        }
        .listStyle(.plain)
        .environment(\.defaultMinListRowHeight, 1)
        .scrollIndicators(.hidden)
        .pageRoom()
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
        .songRoutes(router, origin: .library) { [] }
        .task { if entries.isEmpty, !reachedEnd { loadNextBatch() } }
        .onAppear { viewport.attach(playbackManager) }
        .onDisappear { viewport.reset() }
    }

    private func loadNextBatch() {
        guard !reachedEnd else {
            return
        }
        var descriptor = ListeningHistoryStats.recentDisplayDescriptor(
            since: displayCutoff,
            limit: ListeningHistoryPolicy.fullHistoryBatchSize
        )
        descriptor.fetchOffset = entries.count
        do {
            let batch = try modelContext.fetch(descriptor)
            // A song that started meanwhile moves the older plays down by one, so the last of them comes a second time.
            let known = Set(entries.map(\.id))
            entries.append(contentsOf: batch.filter { !known.contains($0.id) })
            reachedEnd = batch.count < ListeningHistoryPolicy.fullHistoryBatchSize
        } catch {
            reachedEnd = true
        }
    }
}

/// A song from the past: a tap plays it again. One that is still in the Library shows its own cover and has its full menu.
struct HistorySongRow: View {
    let entry: ListeningHistoryEntry
    let track: Track?
    let when: String
    let router: SongRouter
    @EnvironmentObject private var playbackManager: PlaybackManager
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        // Only the play that has not ended yet can be the one sounding now.
        let isCurrent = entry.endedAt == nil && playbackManager.isCurrentPlayable(entry.youtubeVideoID)
        let isLarge = dynamicTypeSize.isAccessibilitySize
        HStack(spacing: 4) {
            Button(action: play) {
                HStack(spacing: 10) {
                    SongRowLabel(
                        title: entry.canonicalTitle, artist: entry.canonicalArtist, note: isLarge ? when : nil,
                        request: ArtworkLookupRequest(historyEntry: entry), customCoverID: track?.customCoverID, track: track,
                        isPlaying: isCurrent ? playbackManager.state == .playing : nil
                    )
                    if !isLarge {
                        Text(when)
                            .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                            .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                            .fixedSize()
                    }
                }
                .contentShape(Rectangle())
                .accessibilityElement(children: .combine)
            }
            .buttonStyle(.plain)

            if track != nil || !entry.canonicalArtist.isEmpty && !entry.canonicalTitle.isEmpty {
                Menu {
                    if let track {
                        SongMenuItems(track: track, router: router)
                    } else {
                        RadioSongMenuItems(
                            resolve: {
                                RadioSongRef(
                                    identity: ListeningHistoryStats.identity(for: entry), videoID: entry.youtubeVideoID,
                                    artworkURL: entry.artworkURL
                                )
                            },
                            identity: { ListeningHistoryStats.identity(for: entry) }
                        )
                    }
                } label: {
                    SongMenuDots(song: entry.canonicalTitle)
                }
                .padding(.trailing, -12)
            }
        }
    }

    private func play() {
        playbackManager.playAgain(
            videoID: entry.youtubeVideoID, title: entry.canonicalTitle, artist: entry.canonicalArtist,
            artworkURL: entry.artworkURL, duration: entry.authoritativeDuration, saved: track
        )
    }
}

extension PlaybackManager {
    /// Plays something from the past: the saved song if there still is one, otherwise straight from YouTube.
    func playAgain(
        videoID: String, title: String, artist: String, artworkURL: URL?, duration: TimeInterval? = nil, saved track: Track?
    ) {
        if let track { return play(track) }
        play(
            PlayableTrack(youtubeVideoID: videoID, title: title, channelTitle: artist, thumbnailURL: artworkURL, duration: duration),
            canonicalIdentity: artist.isEmpty ? nil : SongIdentity(artist: artist, title: title)
        )
    }
}

extension [Track] {
    var byVideoID: [String: Track] {
        Dictionary(map { ($0.youtubeVideoID, $0) }, uniquingKeysWith: { first, _ in first })
    }
}

extension Date {
    /// "Today", "Yesterday", "Sunday", and further back the date.
    var dayName: String {
        let calendar = Calendar.current
        if calendar.isDateInToday(self) { return "Today" }
        if calendar.isDateInYesterday(self) { return "Yesterday" }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: self), to: calendar.startOfDay(for: .now)).day ?? 7
        return formatted(days < 7 ? .dateTime.weekday(.wide) : .dateTime.month(.wide).day())
    }

    /// "9:41 PM", "Yesterday, 9:41 PM", "March 3, 9:41 PM"
    var timeAndDay: String {
        let time = formatted(date: .omitted, time: .shortened)
        return Calendar.current.isDateInToday(self) ? time : "\(dayName), \(time)"
    }
}
