//
//  LyricsModels.swift
//  Shaudi
//
//  Public contract types, timing mapper, and modular provider protocols for Shaudi's lyrics backend.
//  See docs/lyrics/backend-interface-contract.md for the UI integration contract.
//

import Foundation
import YouTubeKit

// MARK: - Provider & Sync Identifiers

/// Extensible identifier for modular lyrics providers so new sources can be added without breaking UI switches.
nonisolated struct LyricsProviderID: RawRepresentable, Codable, Hashable, Sendable {
    let rawValue: String

    init(rawValue: String) {
        self.rawValue = rawValue
    }

    static let lrclib = LyricsProviderID(rawValue: "lrclib")
    static let youtubeCaptions = LyricsProviderID(rawValue: "youtube_captions")

    var displayName: String {
        switch rawValue {
        case Self.lrclib.rawValue: return "LRCLIB"
        case Self.youtubeCaptions.rawValue: return "YouTube Captions"
        default: return rawValue.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}

nonisolated enum LyricsSyncKind: String, Codable, Hashable, Sendable, Comparable {
    case instrumental
    case plain
    case lineSynced
    case wordSynced

    private var rank: Int {
        switch self {
        case .instrumental: 0
        case .plain: 1
        case .lineSynced: 2
        case .wordSynced: 3
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rank < rhs.rank
    }

    var isSynced: Bool {
        self == .lineSynced || self == .wordSynced
    }
}

nonisolated enum LyricsPriority: Int, Comparable, Sendable {
    case background = 0
    case normal = 1
    case userInitiated = 2

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

// MARK: - Lyric Content Models

nonisolated struct LyricsWord: Identifiable, Codable, Hashable, Sendable {
    let id: Int
    let text: String
    let trailingWhitespace: String
    let startTime: TimeInterval
    let endTime: TimeInterval

    init(
        id: Int,
        text: String,
        trailingWhitespace: String = "",
        startTime: TimeInterval,
        endTime: TimeInterval
    ) {
        self.id = id
        self.text = text
        self.trailingWhitespace = trailingWhitespace
        let safeStart = max(0, startTime.isFinite ? startTime : 0)
        self.startTime = safeStart
        self.endTime = max(safeStart, endTime.isFinite ? endTime : safeStart)
    }

    /// Clamped 0...1 interpolation progress for word-by-word highlight animations.
    func progress(atLyricTime time: TimeInterval) -> Double {
        guard time.isFinite else { return 0 }
        if time < startTime { return 0 }
        let span = endTime - startTime
        if span <= 0.001 { return time >= startTime ? 1 : 0 }
        if time >= endTime { return 1 }
        return min(1, max(0, (time - startTime) / span))
    }
}

nonisolated struct LyricsLine: Identifiable, Codable, Hashable, Sendable {
    let id: Int
    let text: String
    let startTime: TimeInterval?
    let endTime: TimeInterval?
    let words: [LyricsWord]
    let isRTL: Bool

    init(
        id: Int,
        text: String,
        startTime: TimeInterval? = nil,
        endTime: TimeInterval? = nil,
        words: [LyricsWord] = [],
        isRTL: Bool = false
    ) {
        self.id = id
        self.text = text
        let safeStart = startTime.flatMap { $0.isFinite ? max(0, $0) : nil }
        self.startTime = safeStart
        if let endTime, endTime.isFinite {
            self.endTime = safeStart.map { max($0, endTime) } ?? max(0, endTime)
        } else {
            self.endTime = nil
        }
        self.words = words
        self.isRTL = isRTL
    }

    var hasWordTimings: Bool { !words.isEmpty }
    var isSynced: Bool { startTime != nil }
}

nonisolated struct LyricsDocument: Codable, Hashable, Sendable {
    let videoID: String
    let canonicalKey: String
    let provider: LyricsProviderID
    let syncKind: LyricsSyncKind
    let lines: [LyricsLine]
    let matchedArtist: String
    let matchedTitle: String
    let matchedAlbum: String?
    let lyricsDuration: TimeInterval?
    let languageCode: String?
    let isRTL: Bool
    /// True when timestamps already sit on the YouTube video's native timeline (e.g., YouTube captions),
    /// so external studio-vs-MV intro offsets (SponsorBlock) must NOT be applied.
    let isNativeVideoTimeline: Bool
    /// True when an alternate version (such as a live recording) fell back to plain studio lyrics.
    let isStudioFallbackForAlternateVersion: Bool
    /// Optional embedded LRC `[offset:...]` tag in seconds (already normalized to our sign convention).
    let lrcOffsetSeconds: TimeInterval
    let fetchedAt: Date
    let attributionText: String?

    var isEmpty: Bool { lines.isEmpty }
    var isInstrumental: Bool { syncKind == .instrumental }
}

// MARK: - Timing Adjustment & Piecewise Mapper

nonisolated struct LyricsTimingSegment: Codable, Hashable, Sendable {
    let startTime: TimeInterval
    let endTime: TimeInterval
    let category: String

    init(startTime: TimeInterval, endTime: TimeInterval, category: String = "music_offtopic") {
        let s = max(0, startTime.isFinite ? startTime : 0)
        self.startTime = s
        self.endTime = max(s, endTime.isFinite ? endTime : s)
        self.category = category
    }

    var duration: TimeInterval { max(0, endTime - startTime) }
}

nonisolated enum LyricsTimingSource: String, Codable, Hashable, Sendable {
    case none
    case nativeVideoTimeline
    case sponsorBlock
    case lrcOffsetTag
}

nonisolated enum LyricsAutoSyncConfidence: String, Codable, Hashable, Sendable {
    case exact
    case high
    case uncertain
}

nonisolated struct LyricsTimingAdjustment: Codable, Hashable, Sendable {
    let source: LyricsTimingSource
    /// Sorted, non-overlapping off-topic video segments (e.g., SponsorBlock `music_offtopic`).
    let skippedSegments: [LyricsTimingSegment]
    /// Static offset from lyric metadata (e.g., LRC `[offset:]`), in seconds.
    let staticOffsetSeconds: TimeInterval
    /// User-adjusted per-video offset in seconds.
    /// Sign convention: `lyricTime = mappedVideoTime + manualOffsetSeconds`.
    /// Positive shifts lyrics earlier (use when lyrics feel late); negative shifts lyrics later (use when lyrics feel early).
    let manualOffsetSeconds: TimeInterval
    let autoSyncConfidence: LyricsAutoSyncConfidence

    init(
        source: LyricsTimingSource = .none,
        skippedSegments: [LyricsTimingSegment] = [],
        staticOffsetSeconds: TimeInterval = 0,
        manualOffsetSeconds: TimeInterval = 0,
        autoSyncConfidence: LyricsAutoSyncConfidence = .exact
    ) {
        self.source = source
        self.skippedSegments = Self.sanitizedSegments(skippedSegments)
        self.staticOffsetSeconds = staticOffsetSeconds.isFinite ? staticOffsetSeconds : 0
        self.manualOffsetSeconds = manualOffsetSeconds.isFinite ? manualOffsetSeconds : 0
        self.autoSyncConfidence = autoSyncConfidence
    }

    var totalSkippedDuration: TimeInterval {
        skippedSegments.reduce(0) { $0 + $1.duration }
    }

    var hasUserManualOffset: Bool {
        abs(manualOffsetSeconds) >= 0.005
    }

    func withManualOffset(_ offset: TimeInterval) -> LyricsTimingAdjustment {
        LyricsTimingAdjustment(
            source: source,
            skippedSegments: skippedSegments,
            staticOffsetSeconds: staticOffsetSeconds,
            manualOffsetSeconds: offset,
            autoSyncConfidence: autoSyncConfidence
        )
    }

    /// Merges overlapping/unsorted off-topic segments so forward and inverse timeline mappings remain monotonic.
    static func sanitizedSegments(_ raw: [LyricsTimingSegment]) -> [LyricsTimingSegment] {
        let valid = raw
            .filter { $0.duration > 0.05 }
            .sorted { $0.startTime < $1.startTime }
        var merged: [LyricsTimingSegment] = []
        for seg in valid {
            if let last = merged.last, seg.startTime <= last.endTime {
                merged[merged.count - 1] = LyricsTimingSegment(
                    startTime: last.startTime,
                    endTime: max(last.endTime, seg.endTime),
                    category: last.category
                )
            } else {
                merged.append(seg)
            }
        }
        return merged
    }
}

nonisolated struct LyricsPlaybackSnapshot: Equatable, Sendable {
    let videoTime: TimeInterval
    let lyricTime: TimeInterval
    let activeLineIndex: Int?
    let activeWordIndex: Int?
    let activeWordProgress: Double
    let isInOffTopicSegment: Bool
    let isBeforeFirstLine: Bool
    let isAfterLastLine: Bool
}

/// Pure, allocation-free timeline mapper converting between raw YouTube video time (`PlaybackManager.currentPlaybackTime`)
/// and lyric/studio time, including piecewise SponsorBlock intros/skits and exact inverse mapping for tap-to-seek.
nonisolated struct LyricsTimelineMapper: Equatable, Sendable {
    let timing: LyricsTimingAdjustment
    let isNativeVideoTimeline: Bool

    init(timing: LyricsTimingAdjustment, isNativeVideoTimeline: Bool = false) {
        self.timing = timing
        self.isNativeVideoTimeline = isNativeVideoTimeline
    }

    /// Maps raw YouTube video playback time to lyric timeline seconds.
    func lyricTime(forVideoTime videoTime: TimeInterval) -> TimeInterval {
        guard videoTime.isFinite else { return 0 }
        let safeVideo = max(0, videoTime)
        if isNativeVideoTimeline {
            return safeVideo + timing.manualOffsetSeconds
        }
        var skipped: TimeInterval = 0
        for segment in timing.skippedSegments {
            if safeVideo >= segment.endTime {
                skipped += segment.duration
            } else if safeVideo > segment.startTime {
                skipped += (safeVideo - segment.startTime)
                break
            } else {
                break
            }
        }
        let musicTime = max(0, safeVideo - skipped)
        return musicTime + timing.staticOffsetSeconds + timing.manualOffsetSeconds
    }

    /// Exact inverse of `lyricTime(forVideoTime:)` for tap-any-line-to-seek.
    func videoTime(forLyricTime lyricTime: TimeInterval) -> TimeInterval {
        guard lyricTime.isFinite else { return 0 }
        if isNativeVideoTimeline {
            return max(0, lyricTime - timing.manualOffsetSeconds)
        }
        var video = max(0, lyricTime - timing.staticOffsetSeconds - timing.manualOffsetSeconds)
        for segment in timing.skippedSegments {
            if video >= segment.startTime {
                video += segment.duration
            } else {
                break
            }
        }
        return max(0, video)
    }

    /// True while playback sits inside a non-music SponsorBlock intro, skit, or outro segment.
    func isInOffTopicSegment(atVideoTime videoTime: TimeInterval) -> Bool {
        guard !isNativeVideoTimeline, videoTime.isFinite else { return false }
        for segment in timing.skippedSegments {
            if videoTime >= segment.startTime && videoTime < segment.endTime {
                return true
            }
            if videoTime < segment.startTime { break }
        }
        return false
    }

    /// Computes the exact manual offset needed so `line.startTime` aligns with `videoTime` right now.
    func manualOffsetNeeded(toAlignLine line: LyricsLine, toVideoTime videoTime: TimeInterval) -> TimeInterval? {
        guard let lineStart = line.startTime, videoTime.isFinite else { return nil }
        let baseLyricTime = lyricTime(forVideoTime: videoTime) - timing.manualOffsetSeconds
        return lineStart - baseLyricTime
    }

    /// O(log N) binary-search snapshot for driving SwiftUI line and word highlight views with minimal overhead.
    func snapshot(atVideoTime videoTime: TimeInterval, in document: LyricsDocument) -> LyricsPlaybackSnapshot {
        let mapped = lyricTime(forVideoTime: videoTime)
        let inOffTopic = isInOffTopicSegment(atVideoTime: videoTime)
        guard document.syncKind.isSynced, !document.lines.isEmpty else {
            return LyricsPlaybackSnapshot(
                videoTime: videoTime,
                lyricTime: mapped,
                activeLineIndex: nil,
                activeWordIndex: nil,
                activeWordProgress: 0,
                isInOffTopicSegment: inOffTopic,
                isBeforeFirstLine: false,
                isAfterLastLine: false
            )
        }

        let lines = document.lines
        if let firstStart = lines.first?.startTime, mapped < firstStart {
            return LyricsPlaybackSnapshot(
                videoTime: videoTime,
                lyricTime: mapped,
                activeLineIndex: nil,
                activeWordIndex: nil,
                activeWordProgress: 0,
                isInOffTopicSegment: inOffTopic,
                isBeforeFirstLine: true,
                isAfterLastLine: false
            )
        }

        // Binary search for the last line with startTime <= mapped.
        var low = 0
        var high = lines.count - 1
        var candidate: Int? = nil
        while low <= high {
            let mid = low + (high - low) / 2
            let start = lines[mid].startTime ?? .greatestFiniteMagnitude
            if start <= mapped {
                candidate = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }

        guard let lineIndex = candidate else {
            return LyricsPlaybackSnapshot(
                videoTime: videoTime,
                lyricTime: mapped,
                activeLineIndex: nil,
                activeWordIndex: nil,
                activeWordProgress: 0,
                isInOffTopicSegment: inOffTopic,
                isBeforeFirstLine: true,
                isAfterLastLine: false
            )
        }

        let line = lines[lineIndex]
        // Check if we passed the end of the final line.
        let isAfterLast: Bool
        if lineIndex == lines.count - 1, let lastEnd = line.endTime, mapped > lastEnd + 0.35 {
            isAfterLast = true
        } else {
            isAfterLast = false
        }

        // If the current line has an explicit endTime and we're in a long interlude before the next line,
        // keep activeLineIndex nil during instrumental gaps (> 5s after line end) for clean breathing room,
        // while keeping normal short pauses attached to the line just sung.
        var resolvedLineIndex: Int? = isAfterLast ? nil : lineIndex
        if let endTime = line.endTime, !isAfterLast, lineIndex + 1 < lines.count,
           let nextStart = lines[lineIndex + 1].startTime,
           nextStart - endTime > 5.0,
           mapped > endTime + 0.5 {
            resolvedLineIndex = nil
        }

        var activeWordIndex: Int? = nil
        var activeWordProgress: Double = 0
        if let activeIdx = resolvedLineIndex, !lines[activeIdx].words.isEmpty {
            let words = lines[activeIdx].words
            var wLow = 0
            var wHigh = words.count - 1
            var wCand: Int? = nil
            while wLow <= wHigh {
                let wMid = wLow + (wHigh - wLow) / 2
                if words[wMid].startTime <= mapped {
                    wCand = wMid
                    wLow = wMid + 1
                } else {
                    wHigh = wMid - 1
                }
            }
            if let wIdx = wCand {
                activeWordIndex = wIdx
                activeWordProgress = words[wIdx].progress(atLyricTime: mapped)
            }
        }

        return LyricsPlaybackSnapshot(
            videoTime: videoTime,
            lyricTime: mapped,
            activeLineIndex: resolvedLineIndex,
            activeWordIndex: activeWordIndex,
            activeWordProgress: activeWordProgress,
            isInOffTopicSegment: inOffTopic,
            isBeforeFirstLine: false,
            isAfterLastLine: isAfterLast
        )
    }
}

// MARK: - Lookup Request & Resolution State

nonisolated struct LyricsLookupRequest: Hashable, Sendable {
    let videoID: String
    let title: String
    let artist: String?
    let displayTitle: String?
    let displayArtist: String?
    let duration: TimeInterval?
    let isrc: String?

    init(
        videoID: String,
        title: String,
        artist: String? = nil,
        displayTitle: String? = nil,
        displayArtist: String? = nil,
        duration: TimeInterval? = nil,
        isrc: String? = nil
    ) {
        self.videoID = videoID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.artist = artist?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.displayTitle = displayTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.displayArtist = displayArtist?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.duration = duration.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        self.isrc = AcousticIdentity.normalizedISRC(isrc)
    }

    /// Stable recording-level deduplication key shared across identical studio tracks.
    var canonicalKey: String {
        let cleaned = ArtworkIdentityMatcher.cleanedIdentity(artist: artist ?? displayArtist, title: title)
        if !cleaned.artistKey.isEmpty, !cleaned.titleKey.isEmpty {
            return cleaned.artistKey + "\u{1F}" + cleaned.titleKey
        }
        if let isrc {
            return "isrc:" + isrc
        }
        return "vid:" + videoID
    }

    var canAttemptLookup: Bool {
        !videoID.isEmpty && (!title.isEmpty || !(displayTitle ?? "").isEmpty)
    }
}

extension LyricsLookupRequest {
    @MainActor
    init(playable: PlayableTrack, track: Track? = nil) {
        let resolvedArtist: String?
        if let override = track?.userArtistOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            resolvedArtist = override
        } else {
            resolvedArtist = playable.sourceChannel ?? track?.channelTitle ?? playable.channelTitle
        }
        self.init(
            videoID: playable.youtubeVideoID,
            title: playable.sourceTitle,
            artist: resolvedArtist,
            displayTitle: track?.displayTitle ?? playable.title,
            displayArtist: track?.displayArtist ?? playable.channelTitle,
            duration: playable.duration ?? track?.duration,
            isrc: track?.officialArtworkISRC
        )
    }
}

nonisolated struct LyricsResolvedPayload: Equatable, Sendable {
    let document: LyricsDocument
    let timing: LyricsTimingAdjustment
    let mapper: LyricsTimelineMapper
    let fromCache: Bool

    init(document: LyricsDocument, timing: LyricsTimingAdjustment, fromCache: Bool) {
        self.document = document
        self.timing = timing
        self.mapper = LyricsTimelineMapper(
            timing: timing,
            isNativeVideoTimeline: document.isNativeVideoTimeline
        )
        self.fromCache = fromCache
    }

    func withManualOffset(_ offset: TimeInterval) -> LyricsResolvedPayload {
        LyricsResolvedPayload(
            document: document,
            timing: timing.withManualOffset(offset),
            fromCache: fromCache
        )
    }
}

nonisolated enum LyricsUnavailableReason: Equatable, Sendable {
    case notFound
    case offline
    case rateLimited(retryAfter: TimeInterval?)
    case cancelled
    case insufficientMetadata
}

nonisolated enum LyricsResolutionState: Equatable, Sendable {
    case idle
    case loading(videoID: String)
    case loaded(LyricsResolvedPayload)
    case instrumental(LyricsDocument)
    case unavailable(videoID: String, reason: LyricsUnavailableReason)

    var videoID: String? {
        switch self {
        case .idle: nil
        case .loading(let id): id
        case .loaded(let payload): payload.document.videoID
        case .instrumental(let doc): doc.videoID
        case .unavailable(let id, _): id
        }
    }

    var payload: LyricsResolvedPayload? {
        if case .loaded(let payload) = self { return payload }
        return nil
    }
}

// MARK: - Modular Provider Protocols

nonisolated struct LyricsProviderContext: Sendable {
    let request: LyricsLookupRequest
    let cleaned: ArtworkIdentityMatcher.CleanedIdentity
    let canonicalArtworkMatch: OfficialArtworkMatch?
    let cachedCaptionTracks: [YouTubeCaptionTrack]
    let allowsYouTubeNetworkFallback: Bool
    let allowsOptionalNetwork: Bool
    let priority: LyricsPriority
}

nonisolated enum LyricsProviderResult: Sendable, Equatable {
    case matched(LyricsDocument)
    case instrumental(LyricsDocument)
    case notFound
}

nonisolated enum LyricsProviderError: Error, Equatable, Sendable {
    case rateLimited(retryAfter: TimeInterval?)
    case networkUnavailable
    case transientFailure
    case malformedResponse
}

/// Modular provider contract. Each source implements this independently so providers can be
/// added, reordered, mocked, or removed without touching callers or the UI contract.
nonisolated protocol LyricsProvider: Sendable {
    var id: LyricsProviderID { get }
    func fetchLyrics(for context: LyricsProviderContext) async throws -> LyricsProviderResult
}

/// Modular timing-offset provider contract (implemented by SponsorBlock `music_offtopic`).
nonisolated protocol LyricsTimingProvider: Sendable {
    func fetchOffTopicSegments(
        videoID: String,
        videoDuration: TimeInterval?
    ) async throws -> [LyricsTimingSegment]
}
