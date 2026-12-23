import Foundation

/// A calendar year, or everything there is.
enum WrappedPeriod: Hashable {
    case year(Int)
    case allTime

    var title: String {
        switch self {
        case .year(let year): String(year)
        case .allTime: "All Time"
        }
    }

    func contains(_ date: Date, calendar: Calendar) -> Bool {
        guard case .year(let year) = self else { return true }
        return calendar.component(.year, from: date) == year
    }

    /// The year to look back on: the present one, and through January still the one that just ended.
    static func latest(among years: [Int], now: Date, calendar: Calendar) -> WrappedPeriod {
        let year = calendar.component(.year, from: now)
        let isJanuary = calendar.component(.month, from: now) == 1
        return .year(isJanuary && years.contains(year - 1) ? year - 1 : year)
    }
}

struct WrappedSong: Identifiable, Equatable {
    let identityKey: String
    let title: String
    let artist: String
    let videoID: String
    let artworkURL: URL?
    let listenedDuration: TimeInterval
    let playCount: Int

    var id: String { identityKey }
}

/// Listening time side by side: a month's days, or a year's months.
struct WrappedRow: Equatable {
    let label: String
    var durations: [TimeInterval]
}

struct WrappedDay: Equatable {
    let date: Date
    let duration: TimeInterval
}

enum WrappedPersonality: String, Equatable {
    case explorer
    case loyalist
    case repeatOffender
    case deepListener

    var title: String {
        switch self {
        case .explorer: "The Explorer"
        case .loyalist: "The Loyalist"
        case .repeatOffender: "The Repeat Offender"
        case .deepListener: "The Deep Listener"
        }
    }

    var detail: String {
        switch self {
        case .explorer:
            "Your listening crosses artists freely. Curiosity keeps the next song close."
        case .loyalist:
            "When an artist feels right, you stay awhile and make their catalog feel like home."
        case .repeatOffender:
            "Some songs deserve another spin. And another. You know exactly what hits."
        case .deepListener:
            "You settle into songs and let them unfold instead of rushing to what comes next."
        }
    }
}

struct WrappedSummary: Equatable {
    let period: WrappedPeriod
    let periodTitle: String
    let totalListenedDuration: TimeInterval
    let playCount: Int
    let songCount: Int
    let rows: [WrappedRow]
    let longestDay: WrappedDay?
    /// The song heard longest in each month, nil for a month without music. Empty for all time.
    let monthSongs: [WrappedSong?]
    let topSongs: [WrappedSong]
    let topArtists: [ListeningHistoryStats.TopArtist]
    let favoriteGenres: [FavoriteGenre]
    let mostReplayedSong: WrappedSong?
    let personality: WrappedPersonality?

    var hasData: Bool {
        totalListenedDuration > 0 && playCount > 0
    }

    var topSong: WrappedSong? { topSongs.first }
    var topArtist: ListeningHistoryStats.TopArtist? { topArtists.first }
    var favoriteGenre: FavoriteGenre? { favoriteGenres.first }
}

@MainActor
enum WrappedStatsBuilder {
    private struct SongAccumulator {
        var identityKey: String
        var title: String
        var artist: String
        var videoID: String
        var artworkURL: URL?
        var artworkDate: Date?
        var listenedDuration: TimeInterval
        var playCount: Int
    }

    static func build(
        entries: [ListeningHistoryEntry],
        tracks: [Track] = [],
        period: WrappedPeriod,
        now: Date = .now,
        calendar: Calendar = .current
    ) -> WrappedSummary {
        // Wrapped uses confirmed listening-history events; Stats' library totals use Track counters.
        let qualifying = entries.filter { entry in
            entry.confirmedPlay && entry.startedAt <= now && period.contains(entry.startedAt, calendar: calendar)
        }
        let listenedEntries = qualifying.filter {
            $0.listenedDuration.isFinite && $0.listenedDuration > 0
        }
        let totalDuration = listenedEntries.reduce(0) { $0 + $1.listenedDuration }

        let allTopArtists = ListeningHistoryStats.topArtists(
            from: qualifying,
            limit: Int.max
        )
        let songs = aggregatedSongs(from: qualifying)
        let topSongs = Array(songs.sorted(by: topSongOrder).prefix(5))
        let replayed = songs
            .filter { $0.playCount > 1 }
            .sorted(by: replayOrder)
            .first
        let mostReplayed = replayed?.identityKey == topSongs.first?.identityKey
            ? nil
            : replayed

        let genresByVideoID = trackGenresByVideoID(tracks)
        let favoriteGenres = FavoriteGenreCalculator.favorites(
            from: listenedEntries.map { entry in
                let videoID = casePreservedVideoID(entry.youtubeVideoID)
                let genres = entry.cachedGenreTags.isEmpty
                    ? genresByVideoID[videoID] ?? []
                    : entry.cachedGenreTags
                return (genres: genres, listeningDuration: entry.listenedDuration)
            }
        )

        return WrappedSummary(
            period: period,
            periodTitle: period.title,
            totalListenedDuration: totalDuration,
            playCount: qualifying.count,
            songCount: songs.count,
            rows: rows(from: listenedEntries, period: period, calendar: calendar),
            longestDay: longestDay(in: listenedEntries, calendar: calendar),
            monthSongs: period == .allTime ? [] : monthSongs(from: qualifying, calendar: calendar),
            topSongs: topSongs,
            topArtists: Array(allTopArtists.prefix(5)),
            favoriteGenres: favoriteGenres,
            mostReplayedSong: mostReplayed,
            personality: personality(
                entries: listenedEntries,
                songs: songs,
                artists: allTopArtists,
                totalDuration: totalDuration
            )
        )
    }

    private static func rows(from entries: [ListeningHistoryEntry], period: WrappedPeriod, calendar: Calendar) -> [WrappedRow] {
        let months = calendar.shortMonthSymbols
        switch period {
        case .year(let year):
            var rows = months.enumerated().map { index, name in
                let first = calendar.date(from: DateComponents(year: year, month: index + 1)) ?? .now
                let days = calendar.range(of: .day, in: .month, for: first)?.count ?? 31
                return WrappedRow(label: name, durations: Array(repeating: 0, count: days))
            }
            for entry in entries {
                let date = calendar.dateComponents([.month, .day], from: entry.startedAt)
                guard let month = date.month, let day = date.day, rows.indices.contains(month - 1),
                      rows[month - 1].durations.indices.contains(day - 1) else { continue }
                rows[month - 1].durations[day - 1] += entry.listenedDuration
            }
            return rows
        case .allTime:
            let years = Dictionary(grouping: entries) { calendar.component(.year, from: $0.startedAt) }
            return years.keys.sorted().map { year in
                var row = WrappedRow(label: String(year), durations: Array(repeating: 0, count: months.count))
                for entry in years[year] ?? [] {
                    let month = calendar.component(.month, from: entry.startedAt) - 1
                    if row.durations.indices.contains(month) { row.durations[month] += entry.listenedDuration }
                }
                return row
            }
        }
    }

    private static func longestDay(in entries: [ListeningHistoryEntry], calendar: Calendar) -> WrappedDay? {
        Dictionary(grouping: entries) { calendar.startOfDay(for: $0.startedAt) }
            .map { WrappedDay(date: $0.key, duration: $0.value.reduce(0) { $0 + $1.listenedDuration }) }
            .max { ($0.duration, $1.date) < ($1.duration, $0.date) }
    }

    private static func monthSongs(from entries: [ListeningHistoryEntry], calendar: Calendar) -> [WrappedSong?] {
        let months = Dictionary(grouping: entries) { calendar.component(.month, from: $0.startedAt) }
        return calendar.shortMonthSymbols.indices.map { index in
            months[index + 1].flatMap { aggregatedSongs(from: $0).min(by: topSongOrder) }
        }
    }

    private static func aggregatedSongs(
        from entries: [ListeningHistoryEntry]
    ) -> [WrappedSong] {
        var accumulators: [String: SongAccumulator] = [:]

        for entry in entries {
            let identity = ListeningHistoryStats.identity(for: entry)
            let normalizedTitle = SongNormalization.baseTitle(identity.title)
            let normalizedArtist = SongNormalization.text(identity.artist)
            let fallbackID = casePreservedVideoID(entry.youtubeVideoID)
            let identityKey: String
            if !normalizedArtist.isEmpty, !normalizedTitle.isEmpty {
                identityKey = "song:\(normalizedArtist)\u{1F}\(normalizedTitle)"
            } else if !fallbackID.isEmpty {
                identityKey = "video:\(fallbackID)"
            } else if !normalizedTitle.isEmpty {
                identityKey = "title:\(normalizedTitle)"
            } else {
                identityKey = "entry:\(entry.id.uuidString)"
            }

            let displayTitle = identity.title.isEmpty ? "Unknown Song" : identity.title
            let displayArtist = identity.artist.isEmpty ? "Unknown Artist" : identity.artist
            let listenedDuration = entry.listenedDuration.isFinite
                ? max(0, entry.listenedDuration)
                : 0

            if var song = accumulators[identityKey] {
                song.listenedDuration += listenedDuration
                song.playCount += 1
                if let artworkURL = entry.artworkURL,
                   song.artworkDate.map({ entry.startedAt > $0 }) ?? true
                {
                    song.artworkURL = artworkURL
                    song.artworkDate = entry.startedAt
                }
                accumulators[identityKey] = song
            } else {
                accumulators[identityKey] = SongAccumulator(
                    identityKey: identityKey,
                    title: displayTitle,
                    artist: displayArtist,
                    videoID: fallbackID,
                    artworkURL: entry.artworkURL,
                    artworkDate: entry.artworkURL == nil ? nil : entry.startedAt,
                    listenedDuration: listenedDuration,
                    playCount: 1
                )
            }
        }

        return accumulators.values
            .filter { $0.listenedDuration > 0 }
            .map {
                WrappedSong(
                    identityKey: $0.identityKey,
                    title: $0.title,
                    artist: $0.artist,
                    videoID: $0.videoID,
                    artworkURL: $0.artworkURL,
                    listenedDuration: $0.listenedDuration,
                    playCount: $0.playCount
                )
            }
    }

    private static func topSongOrder(_ first: WrappedSong, _ second: WrappedSong) -> Bool {
        if first.listenedDuration != second.listenedDuration {
            return first.listenedDuration > second.listenedDuration
        }
        if first.playCount != second.playCount {
            return first.playCount > second.playCount
        }
        if first.artist != second.artist {
            return first.artist.localizedStandardCompare(second.artist) == .orderedAscending
        }
        let titleOrder = first.title.localizedStandardCompare(second.title)
        if titleOrder != .orderedSame {
            return titleOrder == .orderedAscending
        }
        return first.identityKey < second.identityKey
    }

    private static func replayOrder(_ first: WrappedSong, _ second: WrappedSong) -> Bool {
        if first.playCount != second.playCount {
            return first.playCount > second.playCount
        }
        return topSongOrder(first, second)
    }

    private static func personality(
        entries: [ListeningHistoryEntry],
        songs: [WrappedSong],
        artists: [ListeningHistoryStats.TopArtist],
        totalDuration: TimeInterval
    ) -> WrappedPersonality? {
        let engagedPlayCount = entries.count
        guard engagedPlayCount > 0, totalDuration > 0 else {
            return nil
        }

        let uniqueSongCount = songs.count
        let repeatShare = Double(max(0, engagedPlayCount - uniqueSongCount))
            / Double(engagedPlayCount)
        let maximumSongPlays = songs.map(\.playCount).max() ?? 0
        if engagedPlayCount >= 6, maximumSongPlays >= 3, repeatShare >= 0.35 {
            return .repeatOffender
        }

        let artistDiversity = Double(artists.count) / Double(engagedPlayCount)
        let topArtistShare = (artists.first?.listenedDuration ?? 0) / totalDuration
        if engagedPlayCount >= 5,
           artists.count >= 5,
           artistDiversity >= 0.60,
           topArtistShare < 0.45
        {
            return .explorer
        }

        let ratioEntries = entries.compactMap { entry -> Double? in
            guard
                let duration = entry.authoritativeDuration,
                duration.isFinite,
                duration > 0
            else {
                return nil
            }
            return min(max(entry.listenedDuration / duration, 0), 1)
        }
        let deepCount = ratioEntries.count { $0 >= 0.60 }
        if ratioEntries.count >= 3,
           Double(deepCount) / Double(ratioEntries.count) >= 0.70
        {
            return .deepListener
        }

        if engagedPlayCount >= 4,
           (artists.first?.eventCount ?? 0) >= 3,
           topArtistShare >= 0.50
        {
            return .loyalist
        }

        return nil
    }

    private static func trackGenresByVideoID(_ tracks: [Track]) -> [String: [String]] {
        var result: [String: Set<String>] = [:]
        for track in tracks {
            let videoID = casePreservedVideoID(track.youtubeVideoID)
            guard !videoID.isEmpty, !track.cachedGenreTags.isEmpty else {
                continue
            }
            result[videoID, default: []].formUnion(track.cachedGenreTags)
        }
        return result.mapValues { $0.sorted() }
    }

    private static func casePreservedVideoID(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
