import Foundation
import SwiftData

enum ListeningHistoryPlaybackSource: String, CaseIterable {
    case library
    case playlist
    case search
    case recommendations

    init(_ origin: PlaybackOrigin) {
        switch origin {
        case .library:
            self = .library
        case .playlist:
            self = .playlist
        case .search, .catalog:
            self = .search
        case .recommendations:
            self = .recommendations
        }
    }
}

enum ListeningHistoryCompletionOutcome: String, Codable {
    case naturalCompletion
    case manualNext
}

/// Circumstances that make an early skip say nothing about taste: the song was not
/// really heard, or the user was not really judging it.
nonisolated struct ListeningHistorySignalHygiene: OptionSet, Sendable {
    let rawValue: Int
    static let hadPlaybackError = ListeningHistorySignalHygiene(rawValue: 1)
    static let hadStallRecovery = ListeningHistorySignalHygiene(rawValue: 2)
    static let hadAudioInterruption = ListeningHistorySignalHygiene(rawValue: 4)
    static let wasRapidNavigationBurst = ListeningHistorySignalHygiene(rawValue: 8)
    static let wasUnattendedUnplayableSkip = ListeningHistorySignalHygiene(rawValue: 16)
    /// A Radio station the listener told not to learn from. The play stays in the history and the stats;
    /// it is left out of the taste profile and personalization.
    static let excludedFromLearning = ListeningHistorySignalHygiene(rawValue: 32)
}

@Model
final class ListeningHistoryEntry {
    @Attribute(.unique) var id: UUID
    var youtubeVideoID: String
    var canonicalArtist: String
    var canonicalTitle: String
    var canonicalIdentityKey: String
    var artworkURL: URL?
    var playbackSourceRawValue: String
    var startedAt: Date
    var endedAt: Date?
    var lastUpdatedAt: Date
    var listenedDuration: TimeInterval
    var confirmedPlay: Bool
    var genreTagsStorage: String
    var authoritativeDuration: TimeInterval?
    var completionOutcomeRawValue: String?
    // Added after release; the default lets existing stores migrate in place.
    var signalHygieneFlagsRawValue: Int = 0

    init(
        id: UUID = UUID(),
        youtubeVideoID: String,
        canonicalArtist: String,
        canonicalTitle: String,
        canonicalIdentityKey: String,
        artworkURL: URL? = nil,
        playbackSourceRawValue: String,
        startedAt: Date = .now,
        endedAt: Date? = nil,
        lastUpdatedAt: Date? = nil,
        listenedDuration: TimeInterval = 0,
        confirmedPlay: Bool = true,
        genreTagsStorage: String = "",
        authoritativeDuration: TimeInterval? = nil,
        completionOutcomeRawValue: String? = nil
    ) {
        self.id = id
        self.youtubeVideoID = youtubeVideoID
        self.canonicalArtist = canonicalArtist
        self.canonicalTitle = canonicalTitle
        self.canonicalIdentityKey = canonicalIdentityKey
        self.artworkURL = artworkURL
        self.playbackSourceRawValue = playbackSourceRawValue
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.lastUpdatedAt = lastUpdatedAt ?? startedAt
        self.listenedDuration = listenedDuration
        self.confirmedPlay = confirmedPlay
        self.genreTagsStorage = genreTagsStorage
        self.authoritativeDuration = authoritativeDuration
        self.completionOutcomeRawValue = completionOutcomeRawValue
    }

    var playbackSource: ListeningHistoryPlaybackSource? {
        ListeningHistoryPlaybackSource(rawValue: playbackSourceRawValue)
    }

    var cachedGenreTags: [String] {
        genreTagsStorage.split(separator: "|").map(String.init)
    }

    var completionOutcome: ListeningHistoryCompletionOutcome? {
        completionOutcomeRawValue.flatMap(ListeningHistoryCompletionOutcome.init(rawValue:))
    }
}

struct ListeningHistorySnapshot: Equatable {
    let youtubeVideoID: String
    let canonicalArtist: String
    let canonicalTitle: String
    let canonicalIdentityKey: String
    let artworkURL: URL?
    let playbackSourceRawValue: String
    let genreTagsStorage: String
    let authoritativeDuration: TimeInterval?

    init(
        youtubeVideoID: String,
        identity: SongIdentity,
        artworkURL: URL?,
        source: ListeningHistoryPlaybackSource,
        genres: [String] = [],
        authoritativeDuration: TimeInterval? = nil
    ) {
        self.youtubeVideoID = youtubeVideoID.trimmingCharacters(in: .whitespacesAndNewlines)
        canonicalArtist = identity.artist
        canonicalTitle = identity.title
        canonicalIdentityKey = identity.cacheKey
        self.artworkURL = artworkURL
        playbackSourceRawValue = source.rawValue
        genreTagsStorage = genres.joined(separator: "|")
        self.authoritativeDuration = authoritativeDuration.flatMap {
            $0.isFinite && $0 > 0 ? $0 : nil
        }
    }
}

enum ListeningHistoryPolicy {
    static let checkpointInterval: TimeInterval = 30
    static let fullHistoryBatchSize = 100
}

@MainActor
final class ListeningHistoryRecorder {
    private struct ActiveEvent {
        let requestID: UUID
        let entry: ListeningHistoryEntry
        var segmentStartedAtMediaTime: TimeInterval?
    }

    /// What the last finalized play looked like, for Radio's live steering.
    struct FinalizedPlay: Equatable {
        let identity: SongIdentity
        let source: ListeningHistoryPlaybackSource?
        let listenedDuration: TimeInterval
        let authoritativeDuration: TimeInterval?
        let outcome: ListeningHistoryCompletionOutcome?
        let signalHygiene: ListeningHistorySignalHygiene
    }

    private let modelContext: ModelContext
    private var activeEvent: ActiveEvent?
    private(set) var lastFinalized: FinalizedPlay?
    // Flags noted before the play was confirmed (a startup error, say) wait for their entry.
    private var pendingHygiene: [UUID: ListeningHistorySignalHygiene] = [:]

    /// Marks the play for this request as affected by a fault, interruption or rapid
    /// navigation, so a skip that follows is never read as dislike.
    func noteSignalHygiene(_ flag: ListeningHistorySignalHygiene, requestID: UUID) {
        if let event = activeEvent, event.requestID == requestID {
            event.entry.signalHygieneFlagsRawValue |= flag.rawValue
        } else {
            pendingHygiene[requestID, default: []].insert(flag)
            if pendingHygiene.count > 8 { pendingHygiene.removeValue(forKey: pendingHygiene.keys.first!) }
        }
    }

    init(modelContext: ModelContext) {
        self.modelContext = modelContext
    }

    @discardableResult
    func confirmPlayback(
        requestID: UUID,
        snapshot: ListeningHistorySnapshot,
        mediaTime: TimeInterval,
        now: Date = .now
    ) -> ListeningHistoryEntry? {
        guard mediaTime.isFinite, mediaTime >= 0 else {
            return nil
        }
        if activeEvent?.requestID == requestID {
            beginSegment(requestID: requestID, mediaTime: mediaTime)
            return activeEvent?.entry
        }

        finalize(now: now)
        let entry = ListeningHistoryEntry(
            youtubeVideoID: snapshot.youtubeVideoID,
            canonicalArtist: snapshot.canonicalArtist,
            canonicalTitle: snapshot.canonicalTitle,
            canonicalIdentityKey: snapshot.canonicalIdentityKey,
            artworkURL: snapshot.artworkURL,
            playbackSourceRawValue: snapshot.playbackSourceRawValue,
            startedAt: now,
            genreTagsStorage: snapshot.genreTagsStorage,
            authoritativeDuration: snapshot.authoritativeDuration
        )
        entry.signalHygieneFlagsRawValue = pendingHygiene.removeValue(forKey: requestID)?.rawValue ?? 0
        modelContext.insert(entry)
        activeEvent = ActiveEvent(
            requestID: requestID,
            entry: entry,
            segmentStartedAtMediaTime: mediaTime
        )
        save()
        return entry
    }

    func beginSegment(requestID: UUID, mediaTime: TimeInterval) {
        guard
            mediaTime.isFinite,
            mediaTime >= 0,
            var event = activeEvent,
            event.requestID == requestID,
            event.segmentStartedAtMediaTime == nil
        else {
            return
        }
        event.segmentStartedAtMediaTime = mediaTime
        activeEvent = event
    }

    func closeSegment(requestID: UUID, mediaTime: TimeInterval, now: Date = .now) {
        guard
            var event = activeEvent,
            event.requestID == requestID,
            let segmentStart = event.segmentStartedAtMediaTime
        else {
            return
        }
        event.segmentStartedAtMediaTime = nil
        activeEvent = event
        guard mediaTime.isFinite, mediaTime >= segmentStart else {
            return
        }
        event.entry.listenedDuration += mediaTime - segmentStart
        event.entry.lastUpdatedAt = now
        save()
    }

    func checkpoint(requestID: UUID, mediaTime: TimeInterval, now: Date = .now) {
        guard
            let event = activeEvent,
            event.requestID == requestID,
            event.segmentStartedAtMediaTime != nil
        else {
            return
        }
        closeSegment(requestID: requestID, mediaTime: mediaTime, now: now)
        beginSegment(requestID: requestID, mediaTime: mediaTime)
    }

    @discardableResult
    func finalize(
        requestID: UUID? = nil,
        mediaTime: TimeInterval? = nil,
        outcome: ListeningHistoryCompletionOutcome? = nil,
        now: Date = .now
    ) -> Bool {
        guard let event = activeEvent else {
            return false
        }
        if let requestID, event.requestID != requestID {
            return false
        }
        if let mediaTime {
            closeSegment(requestID: event.requestID, mediaTime: mediaTime, now: now)
        }
        event.entry.endedAt = now
        event.entry.lastUpdatedAt = now
        event.entry.completionOutcomeRawValue = outcome?.rawValue
        // Under three seconds nobody can judge a song; it is navigation, not a verdict.
        if outcome == .manualNext, event.entry.listenedDuration < 3 {
            event.entry.signalHygieneFlagsRawValue |= ListeningHistorySignalHygiene.wasRapidNavigationBurst.rawValue
        }
        lastFinalized = FinalizedPlay(
            identity: ListeningHistoryStats.identity(for: event.entry),
            source: event.entry.playbackSource,
            listenedDuration: event.entry.listenedDuration,
            authoritativeDuration: event.entry.authoritativeDuration,
            outcome: outcome,
            signalHygiene: ListeningHistorySignalHygiene(rawValue: event.entry.signalHygieneFlagsRawValue)
        )
        activeEvent = nil
        save()
        return true
    }

    func personalizationProfile(now: Date = .now) -> RecommendationPersonalizationProfile {
        RecommendationPersonalizationProfile(events: listeningEvents(), now: now)
    }

    func listeningEvents() -> [RecommendationListeningEvent] {
        let entries: [ListeningHistoryEntry]
        do {
            entries = try modelContext.fetch(FetchDescriptor<ListeningHistoryEntry>())
        } catch {
#if DEBUG
            print("[Recommendations] personalization profile fetch failed: \(error.localizedDescription)")
#endif
            return []
        }
        return entries.filter {
            $0.signalHygieneFlagsRawValue & ListeningHistorySignalHygiene.excludedFromLearning.rawValue == 0
        }.map { entry in
            RecommendationListeningEvent(
                identity: ListeningHistoryStats.identity(for: entry),
                listenedDuration: entry.listenedDuration,
                authoritativeDuration: entry.authoritativeDuration,
                startedAt: entry.startedAt,
                completionOutcome: entry.completionOutcome,
                confirmedPlay: entry.confirmedPlay,
                signalHygiene: ListeningHistorySignalHygiene(rawValue: entry.signalHygieneFlagsRawValue),
                source: entry.playbackSource
            )
        }
    }

    private func save() {
        do {
            try modelContext.save()
        } catch {
#if DEBUG
            print("[ListeningHistory] save failed: \(error.localizedDescription)")
#endif
        }
    }
}

enum ListeningHistoryStats {
    struct TopArtist: Identifiable, Equatable {
        let normalizedArtist: String
        let displayArtist: String
        let listenedDuration: TimeInterval
        let eventCount: Int

        var id: String { normalizedArtist }
    }

    static func recentDescriptor(limit: Int) -> FetchDescriptor<ListeningHistoryEntry> {
        var descriptor = FetchDescriptor<ListeningHistoryEntry>(
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)]
        )
        descriptor.fetchLimit = max(0, limit)
        return descriptor
    }

    static func displayCutoff(
        now: Date = .now,
        calendar: Calendar = .current
    ) -> Date {
        let startOfToday = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: -4, to: startOfToday) ?? startOfToday
    }

    static func recentDisplayDescriptor(
        since cutoff: Date,
        limit: Int
    ) -> FetchDescriptor<ListeningHistoryEntry> {
        let predicate = #Predicate<ListeningHistoryEntry> { entry in
            entry.startedAt >= cutoff
        }
        var descriptor = FetchDescriptor<ListeningHistoryEntry>(
            predicate: predicate,
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)]
        )
        descriptor.fetchLimit = max(0, limit)
        return descriptor
    }

    static func identity(for entry: ListeningHistoryEntry) -> SongIdentity {
        SongIdentity(artist: entry.canonicalArtist, title: entry.canonicalTitle)
    }

    struct Totals: Equatable {
        var plays = 0
        var songs = 0
        var time: TimeInterval = 0
    }

    /// Everything that was played, from wherever. A song's own counters miss what Radio and Search played before it was
    /// saved, and the history misses what was played before there was one, so each song counts with the larger of the two.
    static func totals(tracks: [Track], history: [ListeningHistoryEntry]) -> Totals {
        func key(_ videoID: String) -> String { videoID.trimmingCharacters(in: .whitespacesAndNewlines) }
        var saved: [String: (plays: Int, time: TimeInterval)] = [:], played = saved
        for track in tracks {
            let sum = saved[key(track.youtubeVideoID)] ?? (0, 0)
            saved[key(track.youtubeVideoID)] = (sum.plays + track.playCount, sum.time + track.totalListenedDuration)
        }
        for entry in history where entry.confirmedPlay {
            let sum = played[key(entry.youtubeVideoID)] ?? (0, 0)
            played[key(entry.youtubeVideoID)] = (sum.plays + 1, sum.time + entry.listenedDuration)
        }
        return saved.merging(played) { (max($0.plays, $1.plays), max($0.time, $1.time)) }.values.reduce(into: Totals()) {
            $0.plays += $1.plays
            $0.songs += $1.plays > 0 || $1.time > 0 ? 1 : 0
            $0.time += $1.time
        }
    }

    static func topArtists(
        from entries: [ListeningHistoryEntry],
        limit: Int = 5
    ) -> [TopArtist] {
        struct Accumulator {
            var displayArtist: String
            var listenedDuration: TimeInterval
            var eventCount: Int
        }

        var artists: [String: Accumulator] = [:]
        for entry in entries where entry.confirmedPlay && entry.listenedDuration > 0 {
            let displayArtist = MusicMetadataText.decoded(entry.canonicalArtist)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedArtist = SongNormalization.text(displayArtist)
            guard !normalizedArtist.isEmpty else {
                continue
            }

            if var artist = artists[normalizedArtist] {
                artist.listenedDuration += entry.listenedDuration
                artist.eventCount += 1
                artists[normalizedArtist] = artist
            } else {
                artists[normalizedArtist] = Accumulator(
                    displayArtist: displayArtist,
                    listenedDuration: entry.listenedDuration,
                    eventCount: 1
                )
            }
        }

        return artists.map { normalizedArtist, artist in
            TopArtist(
                normalizedArtist: normalizedArtist,
                displayArtist: artist.displayArtist,
                listenedDuration: artist.listenedDuration,
                eventCount: artist.eventCount
            )
        }
        .sorted { first, second in
            if first.listenedDuration != second.listenedDuration {
                return first.listenedDuration > second.listenedDuration
            }
            if first.eventCount != second.eventCount {
                return first.eventCount > second.eventCount
            }
            return first.displayArtist.localizedStandardCompare(second.displayArtist)
                == .orderedAscending
        }
        .prefix(max(0, limit))
        .map { $0 }
    }
}
