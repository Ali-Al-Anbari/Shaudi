//
//  ShaudiWrappedView.swift
//  Shaudi
//

import SwiftUI

/// A year of listening as a photo album with black pages: covers stuck in like photographs, written on by hand.
struct ShaudiWrappedView: View {
    private enum Page: Hashable {
        case cover, days, songs, months, artists, genres, personality, last, noData
    }

    let entries: [ListeningHistoryEntry]
    let tracks: [Track]
    var now = Date.now
    var calendar = Calendar.current

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var playbackManager: PlaybackManager
    @State private var years: [Int] = []
    @State private var period: WrappedPeriod?
    /// Worked out once for each period, not each time the page behind this one changes.
    @State private var summary: WrappedSummary?
    @State private var saved: [String: Track] = [:]
    @State private var selectedPage = Page.cover
    @State private var light: Color?

    private func pages(of summary: WrappedSummary) -> [Page] {
        guard summary.hasData else { return [.cover, .noData] }
        var pages: [Page] = [.cover, .days]
        if summary.topSong != nil { pages.append(.songs) }
        if !summary.monthSongs.isEmpty { pages.append(.months) }
        if !summary.topArtists.isEmpty { pages.append(.artists) }
        if !summary.favoriteGenres.isEmpty { pages.append(.genres) }
        if summary.personality != nil { pages.append(.personality) }
        return pages + [.last]
    }

    var body: some View {
        ZStack {
            ShaudiTheme.dashboardPlaceholder.ignoresSafeArea()
            if let summary {
                let pages = pages(of: summary)
                TabView(selection: $selectedPage) {
                    ForEach(pages, id: \.self) { page in
                        AlbumPage(light: page == .cover || page == .songs ? light : nil) { size in
                            content(of: page, summary: summary, size: size)
                        }
                        .environment(\.isTabVisible, page == selectedPage)
                        .tag(page)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .ignoresSafeArea()
                .overlay(alignment: .bottom) { position(in: pages) }
            }
        }
        .overlay(alignment: .top) { controls }
        .font(ShaudiTheme.bodyFont(size: 17))
        .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
        .preferredColorScheme(.dark)
        .onAppear {
            guard period == nil else { return }
            saved = tracks.byVideoID
            years = Set(entries.lazy.filter(\.confirmedPlay).map { calendar.component(.year, from: $0.startedAt) }).sorted(by: >)
            period = .latest(among: years, now: now, calendar: calendar)
        }
        .onChange(of: period) { _, period in
            guard let period else { return }
            summary = WrappedStatsBuilder.build(entries: entries, tracks: tracks, period: period, now: now, calendar: calendar)
            selectedPage = .cover
        }
        .task(id: summary?.topSong) {
            guard let song = summary?.topSong else { light = nil; return }
            light = if let track = saved[song.videoID] { await RadioPalette.shared.color(for: track) }
                else { await RadioPalette.shared.color(for: song.artworkRequest) }
        }
    }

    // MARK: Around the pages

    private var controls: some View {
        HStack {
            if let period {
                Menu {
                    Picker("Year", selection: $period) {
                        ForEach(choices, id: \.self) { Text($0.title).tag(Optional($0)) }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(period.title)
                        Image(systemName: "chevron.down").font(.caption.weight(.bold))
                    }
                    .font(ShaudiTheme.bodyFont(size: 17, relativeTo: .headline).weight(.semibold))
                    .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .background(ShaudiTheme.dashboardPlaceholder.opacity(0.7), in: Capsule())
                    .background(.white.opacity(0.12), in: Capsule())
                    .contentShape(Capsule())
                }
                .accessibilityLabel("Year")
                .accessibilityValue(period.title)
            }
            Spacer()
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                    .frame(width: 44, height: 44)
                    .background(ShaudiTheme.dashboardPlaceholder.opacity(0.7), in: Circle())
                    .background(.white.opacity(0.12), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(RadioPressStyle())
            .accessibilityLabel("Close Shaudi Wrapped")
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .padding(.horizontal, ShaudiTheme.margin)
        .padding(.top, 6)
    }

    /// Every year with music in it, the one being looked at, and all of them together.
    private var choices: [WrappedPeriod] {
        var all = years
        if case .year(let year) = period, !all.contains(year) { all.insert(year, at: 0) }
        return all.map(WrappedPeriod.year) + [.allTime]
    }

    /// The heart marks the open page, as it marks the open tab.
    private func position(in pages: [Page]) -> some View {
        HStack(spacing: 9) {
            ForEach(pages, id: \.self) { page in
                let isOpen = page == selectedPage
                Image(systemName: isOpen ? "heart.fill" : "circle.fill")
                    .font(.system(size: isOpen ? 13 : 5))
                    .foregroundStyle(isOpen ? ShaudiTheme.accentText : .white.opacity(0.32))
            }
        }
        .frame(height: 30)
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: selectedPage)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Page \((pages.firstIndex(of: selectedPage) ?? 0) + 1) of \(pages.count)")
    }

    // MARK: Pages

    @ViewBuilder
    private func content(of page: Page, summary: WrappedSummary, size: CGSize) -> some View {
        switch page {
        case .cover: coverPage(summary, size: size)
        case .days: daysPage(summary)
        case .songs: songsPage(summary, size: size)
        case .months: monthsPage(summary)
        case .artists: artistsPage(summary)
        case .genres: genresPage(summary, size: size)
        case .personality: personalityPage(summary)
        case .last: lastPage(summary)
        case .noData: noDataPage
        }
    }

    private func coverPage(_ summary: WrappedSummary, size: CGSize) -> some View {
        let side = photoSide(in: size, share: 0.6)
        return VStack(spacing: 14) {
            ZStack {
                if summary.topSongs.isEmpty { AlbumPrint(side: side, tilt: -3) }
                ForEach(Array(summary.topSongs.prefix(3).enumerated().reversed()), id: \.element.id) { index, song in
                    photo(of: song, side: side, tilt: [-3, 8, -11][index], hasMounts: false)
                        .offset(x: [0, side * 0.13, -side * 0.13][index], y: [0, side * 0.03, side * 0.05][index])
                }
            }
            .padding(.bottom, side * 0.16)
            .accessibilityHidden(true)

            Text("Your Shaudi Wrapped")
                .font(ShaudiTheme.scriptFont(size: 52, relativeTo: .largeTitle))
                .accessibilityAddTraits(.isHeader)
            Text(summary.periodTitle)
                .font(ShaudiTheme.bodyFont(size: 23, relativeTo: .title3).weight(.semibold))
            Text("A little portrait of the music you made time for.")
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
        }
        .multilineTextAlignment(.center)
    }

    private func daysPage(_ summary: WrappedSummary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(summary.totalListenedDuration.listeningTimeInWords)
                .font(ShaudiTheme.scriptFont(size: 42, relativeTo: .largeTitle))
                .minimumScaleFactor(0.7)
                .lineLimit(3)
                .accessibilityAddTraits(.isHeader)
            Text("of actual listening, in \(plays(summary.playCount)) of \(summary.songCount == 1 ? "1 song" : "\(summary.songCount) songs")")
                .font(ShaudiTheme.bodyFont(size: 19, relativeTo: .title3))
            ListeningDots(rows: summary.rows)
                .padding(.vertical, 20)
            Group {
                if let day = summary.longestDay {
                    Text("\(summary.monthSongs.isEmpty ? "A dot is a month" : "A dot is a day"), larger the more you listened. The longest day was \(day.date.formatted(.dateTime.month(.wide).day())), with \(day.duration.listeningTimeInWords).")
                }
                Text("Only the seconds Shaudi recorded while your music was playing are counted. Every count began with confirmed playback in Shaudi.")
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            }
            .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func songsPage(_ summary: WrappedSummary, size: CGSize) -> some View {
        VStack(spacing: 18) {
            heading(summary.period == .allTime ? "Your song of all time" : "Your song of the year")
            if let song = summary.topSong {
                photo(of: song, side: photoSide(in: size, share: 0.66), tilt: -2)
                VStack(spacing: 2) {
                    Text(song.title)
                        .font(ShaudiTheme.scriptFont(size: 38, relativeTo: .title, for: song.title))
                        .lineLimit(2)
                        .minimumScaleFactor(0.6)
                    Text(song.artist)
                    Text("\(plays(song.playCount)), \(song.listenedDuration.listeningTime)")
                        .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                }
            }
            if let song = summary.mostReplayedSong {
                Text("You came back \(song.playCount) times to “\(song.title)”, more often than to any other.")
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            }
            if summary.topSongs.count > 1 {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(Array(summary.topSongs.dropFirst().enumerated()), id: \.element.id) { index, song in
                        caption(song.title, song.listenedDuration.listeningTime) {
                            photo(of: song, side: 72, tilt: [2, -3, 1.5, -2][index % 4], hasMounts: false)
                        }
                    }
                }
                .padding(.top, 4)
            }
        }
        .multilineTextAlignment(.center)
    }

    private func monthsPage(_ summary: WrappedSummary) -> some View {
        VStack(spacing: 18) {
            heading("A song for every month")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 14, alignment: .top)], spacing: 16) {
                ForEach(Array(zip(calendar.standaloneMonthSymbols, summary.monthSongs).enumerated()), id: \.offset) { index, month in
                    caption(month.0, month.1?.title ?? " ") {
                        if let song = month.1 {
                            photo(of: song, side: 96, tilt: [-2, 1.5, -1, 2.5, -1.5][index % 5])
                        } else {
                            AlbumPrint(side: 96)
                        }
                    }
                }
            }
        }
    }

    private func artistsPage(_ summary: WrappedSummary) -> some View {
        VStack(spacing: 22) {
            heading("Your artists")
            // Signed one below the other, the most played with the widest pen.
            ForEach(Array(summary.topArtists.enumerated()), id: \.element.id) { index, artist in
                VStack(spacing: 6) {
                    Text(artist.displayArtist)
                        .font(ShaudiTheme.scriptFont(size: [43, 38, 34, 31, 29][min(index, 4)], relativeTo: .title, for: artist.displayArtist))
                        .lineLimit(2)
                        .minimumScaleFactor(0.6)
                        .rotationEffect(.degrees([-3, 1.5, -1.5, 2, -2][min(index, 4)]))
                        .frame(maxWidth: .infinity, alignment: index.isMultiple(of: 2) ? .leading : .trailing)
                    Rectangle().fill(ShaudiTheme.lavenderText.opacity(0.35)).frame(height: 1)
                    Text("\(plays(artist.eventCount)), \(artist.listenedDuration.listeningTime)")
                        .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                        .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                        .frame(maxWidth: .infinity, alignment: index.isMultiple(of: 2) ? .trailing : .leading)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func genresPage(_ summary: WrappedSummary, size: CGSize) -> some View {
        VStack(spacing: 18) {
            heading("Your genres")
            PressedFlowers(genres: Array(summary.favoriteGenres.prefix(5)), height: min(430, max(260, size.height - 230)))
            Text(GenreShare.note(for: summary.favoriteGenres))
                .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                .multilineTextAlignment(.center)
        }
    }

    private func personalityPage(_ summary: WrappedSummary) -> some View {
        let paper = RoundedRectangle(cornerRadius: 6, style: .continuous)
        return VStack(alignment: .leading, spacing: 18) {
            Text("Your listening personality")
                .font(ShaudiTheme.bodyFont(size: 17, relativeTo: .headline).italic())
                .foregroundStyle(ShaudiTheme.lavenderText)
            Text(summary.personality?.title ?? "")
                .font(ShaudiTheme.scriptFont(size: 46, relativeTo: .largeTitle))
                .accessibilityAddTraits(.isHeader)
            Text(summary.personality?.detail ?? "")
                .font(ShaudiTheme.bodyFont(size: 21, relativeTo: .title3))
                .lineSpacing(6)
            Spacer(minLength: 10)
            Image(systemName: "heart.fill")
                .font(.title2)
                .foregroundStyle(ShaudiTheme.accentText)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityHidden(true)
        }
        .padding(30)
        .frame(minHeight: 430)
        .background {
            // Folded once, as a letter is.
            VStack(spacing: 0) {
                Rectangle().fill(.white.opacity(0.05))
                Rectangle().fill(.black.opacity(0.08))
            }
            .background(ShaudiTheme.lavender.mix(with: ShaudiTheme.dashboardPlaceholder, by: 0.72))
            .clipShape(paper)
            .shadow(color: .black.opacity(0.5), radius: 16, y: 8)
        }
        .rotationEffect(.degrees(-1.5))
    }

    private func lastPage(_ summary: WrappedSummary) -> some View {
        VStack(spacing: 20) {
            heading(summary.period == .allTime ? "That was everything so far" : "That was your \(summary.periodTitle)")
            VStack(spacing: 14) {
                line("Listening", summary.totalListenedDuration.listeningTime)
                line("Plays", summary.playCount.formatted())
                if let song = summary.topSong { line("Top song", song.title) }
                if let artist = summary.topArtist { line("Top artist", artist.displayArtist) }
                if let genre = summary.favoriteGenre { line("Favorite genre", genre.name) }
            }
            HStack(spacing: -14) {
                ForEach(Array(summary.topSongs.enumerated()), id: \.element.id) { index, song in
                    photo(of: song, side: 84, tilt: [-7, 4, -3, 6, -5][index % 5], hasMounts: false)
                        .offset(y: index.isMultiple(of: 2) ? 0 : 8)
                }
            }
            .padding(.vertical, 18)
            .accessibilityHidden(true)
            Text("made with all my love, for you.")
                .font(ShaudiTheme.scriptFont(size: 30, relativeTo: .title2))
                .multilineTextAlignment(.center)
            Image(systemName: "heart.fill")
                .foregroundStyle(ShaudiTheme.accentText)
                .accessibilityHidden(true)
        }
    }

    private var noDataPage: some View {
        VStack(spacing: 18) {
            AlbumPrint(side: 220, tilt: -2)
                .padding(.bottom, 16)
                .accessibilityHidden(true)
            Text("Your story is just getting started.")
                .font(ShaudiTheme.scriptFont(size: 40, relativeTo: .largeTitle))
            Text("Keep listening in Shaudi and your real recap will take shape here.")
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
        }
        .multilineTextAlignment(.center)
    }

    // MARK: Parts

    private func heading(_ text: String) -> some View {
        Text(text)
            .font(ShaudiTheme.scriptFont(size: 34, relativeTo: .title))
            .foregroundStyle(ShaudiTheme.lavenderText)
            .multilineTextAlignment(.center)
            .accessibilityAddTraits(.isHeader)
    }

    private func photoSide(in size: CGSize, share: CGFloat) -> CGFloat {
        min(300, size.width * share, max(170, size.height * 0.42))
    }

    /// A photograph that plays its song.
    private func photo(of song: WrappedSong, side: CGFloat, tilt: Double, hasMounts: Bool = true) -> some View {
        let track = saved[song.videoID]
        return Button {
            playbackManager.playAgain(
                videoID: song.videoID, title: song.title, artist: song.isKnown ? song.artist : "", artworkURL: song.artworkURL,
                saved: track
            )
        } label: {
            AlbumPrint(
                request: song.artworkRequest, track: track, side: side, tilt: tilt, hasMounts: hasMounts,
                isPlaying: playbackManager.isCurrentPlayable(song.videoID) ? playbackManager.state == .playing : nil
            )
        }
        .buttonStyle(RadioPressStyle())
        .accessibilityLabel("Play \(song.title), \(song.artist)")
    }

    /// What is written under a small photograph.
    private func caption(_ title: String, _ detail: String, @ViewBuilder photo: () -> some View) -> some View {
        VStack(spacing: 4) {
            photo().padding(.bottom, 6)
            Text(title).font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline)).lineLimit(1)
            Text(detail)
                .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote))
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }

    /// A label and its value on one dotted line, or below each other when they need the room.
    private func line(_ label: String, _ value: String) -> some View {
        let label = Text(label).foregroundStyle(ShaudiTheme.dashboardSecondaryText)
        let value = Text(value).fontWeight(.semibold)
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                label.fixedSize()
                Line()
                    .stroke(ShaudiTheme.dashboardSecondaryText.opacity(0.6), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [0.1, 5]))
                    .frame(height: 1.5)
                    .frame(minWidth: 24)
                value.fixedSize()
            }
            VStack(alignment: .leading, spacing: 0) { label; value }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(ShaudiTheme.bodyFont(size: 18, relativeTo: .headline))
        .accessibilityElement(children: .combine)
    }

    private func plays(_ count: Int) -> String { count == 1 ? "1 play" : "\(count.formatted()) plays" }
}

extension WrappedSong {
    /// False when the history never learned who sings it or what it is called.
    var isKnown: Bool { identityKey.hasPrefix("song:") }

    var artworkRequest: ArtworkLookupRequest {
        ArtworkLookupRequest(
            artist: isKnown ? artist : nil, title: isKnown ? title : nil, videoID: videoID, fallbackThumbnailURL: artworkURL
        )
    }
}

/// One black page: its own ground, so it can be turned like a leaf, and room for what is on it between the buttons above and
/// the heart below.
private struct AlbumPage<Content: View>: View {
    let light: Color?
    @ViewBuilder let content: (CGSize) -> Content
    @ObservedObject private var appearance = AppearanceSettings.shared

    var body: some View {
        GeometryReader { page in
            let size = CGSize(width: page.size.width - 2 * ShaudiTheme.margin, height: page.size.height - 96)
            ScrollView {
                content(size)
                    // Its natural height: offered the page's, it would shrink names that have all the room they need.
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, ShaudiTheme.margin)
                    .padding(.vertical, 12)
                    .frame(maxWidth: 560, minHeight: size.height)
                    .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)
            .mask {
                VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 12)
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 24)
                }
            }
            .padding(.top, 58)
            .padding(.bottom, 38)
        }
        .background {
            ShaudiTheme.dashboardPlaceholder
                .overlay(alignment: .top) {
                    LinearGradient(
                        colors: [ShaudiTheme.roomLight(light ?? appearance.secondaryColor).opacity(light == nil ? 0.6 : 1), .clear],
                        startPoint: .top, endPoint: .bottom
                    )
                    .frame(height: 460)
                }
                .overlay(alignment: .leading) {
                    // The fold where the page is bound.
                    LinearGradient(colors: [.black.opacity(0.5), .clear], startPoint: .leading, endPoint: .trailing).frame(width: 26)
                }
                .ignoresSafeArea()
        }
    }
}

/// Listening time as dots, one for each day or month, larger the longer the music played.
private struct ListeningDots: View {
    let rows: [WrappedRow]
    @ObservedObject private var appearance = AppearanceSettings.shared
    @ScaledMetric(relativeTo: .footnote) private var labelWidth = 42.0

    var body: some View {
        let longest = rows.flatMap(\.durations).max() ?? 0
        let columns = rows.map(\.durations.count).max() ?? 1
        VStack(spacing: 0) {
            ForEach(rows, id: \.label) { row in
                HStack(spacing: 0) {
                    Text(row.label)
                        .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote))
                        .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                        .frame(width: labelWidth, alignment: .leading)
                    Canvas { context, size in
                        let step = size.width / CGFloat(columns)
                        for (index, duration) in row.durations.enumerated() {
                            let share = longest > 0 ? duration / longest : 0
                            // The area grows with the time, not the width.
                            let side = share > 0 ? max(5, min(step, size.height) * share.squareRoot()) : 2.5
                            let dot = CGRect(
                                x: (CGFloat(index) + 0.5) * step - side / 2, y: (size.height - side) / 2, width: side, height: side
                            )
                            context.fill(
                                Path(ellipseIn: dot),
                                with: .color(share > 0 ? ShaudiTheme.accentText.opacity(0.65 + 0.35 * share) : .white.opacity(0.22))
                            )
                        }
                    }
                    .frame(height: columns > 12 ? 24 : 30)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// The genres as flowers pressed between the pages. All stems start on one line, and their height is the genre's part of the
/// listening, so the flowers can be compared like bars.
private struct PressedFlowers: View {
    let genres: [FavoriteGenre]
    let height: CGFloat
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject private var appearance = AppearanceSettings.shared

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(spacing: 18) { ForEach(genres) { GenreShare(genre: $0) } }
        } else {
            let tallest = CGFloat(max(1, genres.first?.percentage ?? 1))
            VStack(spacing: 0) {
                HStack(alignment: .bottom, spacing: 0) {
                    ForEach(Array(genres.enumerated()), id: \.element.id) { index, genre in
                        VStack(spacing: 6) {
                            Text("\(genre.percentage)%")
                                .font(ShaudiTheme.bodyFont(size: 18, relativeTo: .headline).weight(.semibold))
                            Flower(petals: [8, 6, 10, 5, 7][index % 5], blend: [0, 0.75, 0.35, 1, 0.55][index % 5], lean: [-9, 8, -5, 10, -7][index % 5])
                                .frame(height: height * CGFloat(genre.percentage) / tallest)
                        }
                        .frame(maxWidth: .infinity)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(genre.name), \(genre.percentage) percent")
                    }
                }
                Rectangle().fill(ShaudiTheme.lavenderText.opacity(0.35)).frame(height: 1)
                    .padding(.bottom, 10)
                HStack(alignment: .top, spacing: 0) {
                    ForEach(genres) { genre in
                        Text(genre.name)
                            .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .minimumScaleFactor(0.75)
                            .frame(maxWidth: .infinity)
                    }
                }
                .accessibilityHidden(true)
            }
        }
    }
}

/// A dried flower, drawn from the listener's two colours: petals as thin as paper, a bent stem and two leaves.
private struct Flower: View {
    let petals: Int
    /// 0 is the first colour, 1 the second.
    let blend: Double
    let lean: CGFloat

    var body: some View {
        let colour = ShaudiTheme.accentText.mix(with: ShaudiTheme.lavenderText, by: blend)
        Canvas { context, size in
            let radius = min(size.width * 0.4, 28)
            let head = CGPoint(x: size.width / 2, y: radius)
            let foot = CGPoint(x: size.width / 2 + lean, y: size.height)
            let bend = CGPoint(x: size.width / 2 - lean, y: size.height * 0.55)
            let green = Color(red: 0.42, green: 0.47, blue: 0.40)

            var stem = Path()
            stem.move(to: foot)
            stem.addQuadCurve(to: head, control: bend)
            context.stroke(stem, with: .color(green), style: StrokeStyle(lineWidth: 2, lineCap: .round))

            for (place, side) in [(0.3, 1.0), (0.52, -1.0)] {
                guard let start = stem.trimmedPath(from: 0, to: place).currentPoint else { continue }
                let tip = CGPoint(x: start.x + side * radius * 0.95, y: start.y - radius * 0.8)
                var leaf = Path()
                leaf.move(to: start)
                leaf.addQuadCurve(to: tip, control: CGPoint(x: start.x + side * radius * 0.15, y: start.y - radius * 0.8))
                leaf.addQuadCurve(to: start, control: CGPoint(x: start.x + side * radius * 0.9, y: start.y - radius * 0.05))
                context.fill(leaf, with: .color(green.opacity(0.75)))
            }

            for ring in 0..<2 {
                let length = radius * (ring == 0 ? 1 : 0.62)
                for petal in 0..<petals {
                    var layer = context
                    layer.translateBy(x: head.x, y: head.y)
                    layer.rotate(by: .degrees((Double(petal) + Double(ring) * 0.5) * 360 / Double(petals)))
                    let shape = Path(ellipseIn: CGRect(x: -length * 0.26, y: -length, width: length * 0.52, height: length * 0.94))
                    layer.fill(shape, with: .color(colour.opacity(ring == 0 ? 0.5 : 0.6)))
                }
            }
            let core = radius * 0.2
            context.fill(
                Path(ellipseIn: CGRect(x: head.x - core, y: head.y - core, width: core * 2, height: core * 2)),
                with: .color(Color(red: 0.93, green: 0.80, blue: 0.55))
            )
        }
    }
}

private struct Line: Shape {
    func path(in rect: CGRect) -> Path {
        Path { $0.move(to: CGPoint(x: rect.minX, y: rect.midY)); $0.addLine(to: CGPoint(x: rect.maxX, y: rect.midY)) }
    }
}
