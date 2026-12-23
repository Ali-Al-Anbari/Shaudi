//
//  ListeningStatsView.swift
//  Shaudi
//

import SwiftData
import SwiftUI

/// What all the listening adds up to: one sentence, the year's album, and the songs, artists and genres behind it. The song
/// that played most lights the page.
struct ListeningStatsView: View {
    private enum Ranking: String, CaseIterable { case plays = "Plays", time = "Time" }

    @EnvironmentObject private var playbackManager: PlaybackManager
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @StateObject private var viewport = PreResolutionViewport(owner: "stats", context: .topTracks, priority: .background)

    @Query(sort: \Track.dateAdded, order: .reverse)
    private var tracks: [Track]
    @Query(sort: \ListeningHistoryEntry.startedAt, order: .reverse)
    private var history: [ListeningHistoryEntry]

    @State private var ranking = Ranking.plays
    /// Adding up every play takes a moment, so it happens once per new play and not each time the page is drawn.
    @State private var artists: [ListeningHistoryStats.TopArtist] = []
    @State private var totals = ListeningHistoryStats.Totals()
    @State private var light: Color?
    @State private var router = SongRouter()
    @State private var isShowingWrapped = false
    @State private var isShowingHistory = false
    @State private var openArtist: String?
    @Namespace private var covers

    // Song rankings use Track counters; artists and recent plays use events; the totals use both.
    var body: some View {
        let ranked = rankedTracks
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                PageTitle(title: "Listening stats") {
                    Button { isShowingHistory = true } label: {
                        PageAction(title: "Listening history", systemImage: "clock.arrow.circlepath")
                    }
                    .padding(.trailing, -10)
                }

                if ranked.isEmpty && history.isEmpty {
                    QuietNote(
                        systemImage: "music.note.list", title: "Nothing played yet",
                        message: "Listen to a few songs, and this page fills up by itself."
                    )
                    .padding(.top, 24)
                } else if totals.plays > 0 {
                    Text(total)
                        .font(ShaudiTheme.bodyFont(size: 21, relativeTo: .title3))
                        .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                        .lineSpacing(3)
                        .padding(.top, 8)
                }

                wrappedEntry(photos: Array(ranked.prefix(3)))
                    .padding(.top, 24)

                if let first = ranked.first { songs(first: first, others: ranked.dropFirst().prefix(4)) }
                if !artists.isEmpty { artistNames }
                if !history.isEmpty { recentlyPlayed }
                if !ranked.isEmpty { genres }
            }
            .padding(.horizontal, ShaudiTheme.margin)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .pageRoom(light: light.map(ShaudiTheme.roomLight))
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
        .navigationDestination(isPresented: $isShowingHistory) { ListeningHistoryView() }
        .navigationDestination(item: $openArtist) { CollectionView(initialSearch: $0) }
        .songRoutes(router, origin: .library) { rankedTracks }
        .task { await GenreBackfill.run(tracks: tracks) }
        .task(id: ranked.first?.youtubeVideoID) {
            if let first = ranked.first { light = await RadioPalette.shared.color(for: first) }
        }
        .onChange(of: history.count, initial: true) { addUp() }
        // By then the song before has its full time.
        .onChange(of: playbackManager.currentPlayableTrack?.id) { addUp() }
        .onAppear { viewport.attach(playbackManager) }
        .onDisappear { viewport.reset() }
        .fullScreenCover(isPresented: $isShowingWrapped) { ShaudiWrappedView(entries: history, tracks: tracks) }
    }

    // MARK: Totals

    private func addUp() {
        artists = ListeningHistoryStats.topArtists(from: history)
        totals = ListeningHistoryStats.totals(tracks: tracks, history: history)
    }

    private var total: String {
        let (plays, songs, time) = (totals.plays, totals.songs, totals.time.listeningTimeInWords)
        return "You have listened for \(time): \(plays == 1 ? "1 play" : "\(plays.formatted()) plays") of \(songs == 1 ? "1 song" : "\(songs.formatted()) songs")."
    }

    private func wrappedEntry(photos: [Track]) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout(spacing: 20))
        return Button { isShowingWrapped = true } label: {
            layout {
                ZStack {
                    if photos.isEmpty { AlbumPrint(side: 84, tilt: -4) }
                    ForEach(Array(photos.enumerated().reversed()), id: \.element.persistentModelID) { index, track in
                        AlbumPrint(request: ArtworkLookupRequest(track: track), track: track, side: 84, tilt: [-4, 9, -13][index], hasMounts: false)
                            .offset(x: [0, 15, -15][index], y: [0, 5, 7][index])
                    }
                }
                .frame(width: 124, height: 108)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Shaudi Wrapped")
                        .font(ShaudiTheme.scriptFont(size: 30, relativeTo: .title2))
                        .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                    Text("Your listening story, made from real Shaudi history.")
                        .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .subheadline))
                        .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                }
                .multilineTextAlignment(.leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 16)
            .padding(.horizontal, 18)
            .background(ShaudiTheme.dashboardPlaceholder, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(ShaudiTheme.hairline) }
            .contentShape(Rectangle())
        }
        .buttonStyle(RadioPressStyle())
        .accessibilityHint("Opens your listening recap")
    }

    // MARK: Songs

    private var rankedTracks: [Track] {
        tracks
            .filter { $0.playCount > 0 || $0.totalListenedDuration > 0 }
            .sorted { first, second in
                let byPlays = (first.playCount, second.playCount)
                let byTime = (first.totalListenedDuration, second.totalListenedDuration)
                if ranking == .plays, byPlays.0 != byPlays.1 { return byPlays.0 > byPlays.1 }
                if byTime.0 != byTime.1 { return byTime.0 > byTime.1 }
                if byPlays.0 != byPlays.1 { return byPlays.0 > byPlays.1 }
                return first.title.localizedStandardCompare(second.title) == .orderedAscending
            }
    }

    private func songs(first: Track, others: ArraySlice<Track>) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            let heading = SectionTitle("Your songs")
            let choice = WordSwitch(title: "Rank songs by", selection: $ranking)
            ViewThatFits(in: .horizontal) {
                HStack { heading.fixedSize(); Spacer(); choice }
                VStack(alignment: .leading, spacing: 4) { heading; choice }
            }
            .padding(.bottom, 14)

            PageLead(name: first.displayTitle, id: first.persistentModelID, covers: covers) {
                router.info = first
            } cover: {
                SongArtworkView(
                    request: ArtworkLookupRequest(track: first), customCoverID: first.customCoverID, persistedTrack: first,
                    tier: .large, priority: .high
                ) { ShaudiTheme.dashboardPlaceholder }
            } details: {
                VStack(alignment: .leading, spacing: 2) {
                    if let artist = first.displayArtist, !artist.isEmpty { Text(artist).lineLimit(2) }
                    Text(figures(for: first))
                }
                .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .subheadline))
            } playButton: {
                HStack(spacing: 8) {
                    RoundPlayButton(name: first.displayTitle, isActive: playbackManager.isCurrentTrack(first), size: 52) {
                        playbackManager.play(first, in: rankedTracks, origin: .library)
                    }
                    Menu { SongMenuItems(track: first, router: router) } label: { SongMenuDots(song: first.displayTitle) }
                }
            }
            .preResolvesWhileVisible(first.youtubeVideoID, order: 0, in: viewport)
            .padding(.bottom, 14)

            ForEach(Array(others.enumerated()), id: \.element.persistentModelID) { index, track in
                SongRow(track: track, router: router, origin: .library, queue: { rankedTracks }, note: figures(for: track))
                    .preResolvesWhileVisible(track.youtubeVideoID, order: index + 1, in: viewport)
            }
        }
        .padding(.top, 34)
    }

    private func figures(for track: Track) -> String {
        "\(track.playCount == 1 ? "1 play" : "\(track.playCount) plays"), \(track.totalListenedDuration.listeningTime)"
    }

    // MARK: Artists

    private var artistNames: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionTitle("Your artists").padding(.bottom, 6)
            ForEach(artists) { artist in
                Button { openArtist = artist.displayArtist } label: {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(artist.displayArtist)
                            .font(ShaudiTheme.scriptFont(size: 27, relativeTo: .title2, for: artist.displayArtist))
                            .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                            .lineLimit(2)
                        Text("\(artist.eventCount == 1 ? "1 play" : "\(artist.eventCount) plays"), \(artist.listenedDuration.listeningTime)")
                            .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                            .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                    }
                    .multilineTextAlignment(.leading)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(RadioPressStyle())
                .accessibilityHint("Shows their songs in your Library")
            }
        }
        .padding(.top, 34)
    }

    // MARK: Recently played

    private var recentlyPlayed: some View {
        let saved = tracks.byVideoID
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                SectionTitle("Recently played")
                Spacer()
                Button("Show all") { isShowingHistory = true }
                    .buttonStyle(HeadingButtonStyle())
            }
            .padding(.bottom, 2)
            ForEach(Array(history.prefix(5).enumerated()), id: \.element.id) { index, entry in
                HistorySongRow(entry: entry, track: saved[entry.youtubeVideoID], when: entry.startedAt.timeAndDay, router: router)
                    .preResolvesWhileVisible(entry.youtubeVideoID, order: 200 + index, in: viewport)
            }
        }
        .padding(.top, 34)
    }

    // MARK: Genres

    private var genres: some View {
        let all = FavoriteGenreCalculator.favorites(
            from: tracks.map { (genres: $0.cachedGenreTags, listeningDuration: $0.totalListenedDuration) }
        )
        return VStack(alignment: .leading, spacing: 18) {
            SectionTitle("Your genres")
            ForEach(all.prefix(5)) { GenreShare(genre: $0) }
            Text(GenreShare.note(for: all))
                .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
        }
        .padding(.top, 34)
    }
}

/// A genre and its part of everything heard: the whole width of the bar is all the listening.
struct GenreShare: View {
    let genre: FavoriteGenre

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline) {
                Text(genre.name)
                Spacer(minLength: 8)
                Text("\(genre.percentage)%").foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            }
            .font(ShaudiTheme.bodyFont(size: 17, relativeTo: .headline))
            .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
            Capsule()
                .fill(ShaudiTheme.accent.opacity(0.18))
                .frame(height: 8)
                .overlay(alignment: .leading) {
                    GeometryReader { bar in
                        Capsule().fill(ShaudiTheme.accent).frame(width: max(8, bar.size.width * CGFloat(genre.percentage) / 100))
                    }
                }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(genre.name), \(genre.percentage) percent")
    }

    /// What the five bars leave out, and how a song with several genres is counted.
    static func note(for all: [FavoriteGenre]) -> String {
        guard !all.isEmpty else { return "Listen to more music to discover your favorite genres." }
        let rule = "A song’s time is shared equally among its genres."
        let others = all.count - 5
        guard others > 0 else { return rule }
        let rest = max(1, 100 - all.prefix(5).reduce(0) { $0 + $1.percentage })
        return "\(others == 1 ? "One more genre makes" : "\(others) more genres make") up the other \(rest)%. \(rule)"
    }
}

extension TimeInterval {
    /// "1 h 35 min". No line ends between a number and its unit.
    var listeningTime: String {
        let minutes = self > 0 ? Swift.max(1, Int((self / 60).rounded())) : 0
        let text = minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h" + (minutes % 60 == 0 ? "" : " \(minutes % 60) min")
        return text.replacing(" ", with: "\u{A0}")
    }

    /// "23 hours and 33 minutes"
    var listeningTimeInWords: String {
        let minutes = self > 0 ? Swift.max(1, Int((self / 60).rounded())) : 0
        let hours = minutes / 60, rest = minutes % 60
        let restInWords = rest == 1 ? "1\u{A0}minute" : "\(rest)\u{A0}minutes"
        guard hours > 0 else { return restInWords }
        return (hours == 1 ? "1\u{A0}hour" : "\(hours)\u{A0}hours") + (rest == 0 ? "" : " and \(restInWords)")
    }
}
