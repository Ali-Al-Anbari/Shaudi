//
//  PlaybackManager.swift
//  Shaudi
//

import AVFoundation
import Combine
import Foundation
import Network
import os
import SwiftData
#if os(iOS)
import MediaPlayer
import UIKit
#endif
import YouTubeKit

enum PlaybackOrigin: Equatable {
    case playlist(PersistentIdentifier)
    case library
    case search
    case recommendations
    /// An album or an artist's songs, by the ID of either.
    case catalog(String)

    /// A list with a beginning and an end that the listener chose as a whole: it can be shuffled and repeated.
    var isList: Bool {
        switch self {
        case .playlist, .catalog: true
        case .library, .search, .recommendations: false
        }
    }
}

enum RecommendationSessionValidity {
    static func accepts(
        expectedToken: UUID,
        activeToken: UUID?,
        origin: PlaybackOrigin?
    ) -> Bool {
        guard expectedToken == activeToken else {
            return false
        }
        return origin == .search || origin == .recommendations
    }
}

private final class WeakReference<Value: AnyObject>: @unchecked Sendable {
    weak var value: Value?

    // Works around a Swift 6.3 optimiser crash (EarlyPerfInliner) that breaks Release builds.
    @inline(never) deinit {}

    init(_ value: Value) {
        self.value = value
    }
}

enum SignedStreamURLPolicy {
    // Googlevideo URLs observed in diagnostics commonly last about six hours.
    // Leave 15 minutes for startup and later range requests; when expiry is
    // absent, cap reuse at four hours instead of assuming an unlimited lifetime.
    static let expirySafetyMargin: TimeInterval = 15 * 60
    static let maximumAgeWithoutExpiration: TimeInterval = 4 * 60 * 60

    enum Rejection: String {
        case expired
        case nearExpiry
        case tooOld
    }

    static func expirationDate(in url: URL) -> Date? {
        // HLS URLs carry `/expire/<seconds>/` in the path instead of a query item.
        let path = url.pathComponents
        guard let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "expire" })?.value
            ?? path.firstIndex(of: "expire").flatMap({ path.dropFirst($0 + 1).first }),
            let seconds = TimeInterval(raw), seconds.isFinite, seconds > 0
        else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    static func rejection(
        resolvedAt: Date,
        expiresAt: Date?,
        now: Date = .now
    ) -> Rejection? {
        if let expiresAt {
            if now >= expiresAt { return .expired }
            if now.addingTimeInterval(expirySafetyMargin) >= expiresAt { return .nearExpiry }
            return nil
        }
        return now.timeIntervalSince(resolvedAt) >= maximumAgeWithoutExpiration
            ? .tooOld : nil
    }
}

/// YouTube's segmented AAC audio. AVPlayer starts it after a few segments, but
/// has to walk the whole of the fragmented M4A before it is ready.
enum YouTubeHLSAudio {
    static func isStream(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "m3u8"
    }

    static func isStream(_ item: AVPlayerItem) -> Bool {
        (item.asset as? AVURLAsset).map { isStream($0.url) } ?? false
    }

    /// Nil means "play the M4A", including whenever the choice is not certain.
    static func renditionURL(for youtube: YouTube, session: URLSession = .shared) async -> URL? {
        guard !Task.isCancelled else { return nil }
        guard let master = try? await youtube.livestreams.first(where: { $0.streamType == .hls })?.url
        else { return nil }
        guard !Task.isCancelled else { return nil }
        var request = URLRequest(url: master)
        request.timeoutInterval = 5
        guard let (data, response) = try? await session.data(for: request),
              !Task.isCancelled,
              (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return renditionURL(inMaster: String(decoding: data, as: UTF8.self))
    }

    /// Group 234 is the ~128 kbps AAC. Dubbed videos list every language with
    /// none marked default; the name is the rule YouTubeKit applies to the M4A.
    static func renditionURL(inMaster master: String) -> URL? {
        let audio = master.split(whereSeparator: \.isNewline)
            .filter { $0.hasPrefix("#EXT-X-MEDIA:") }
            .map { line in
                var attributes: [String: String] = [:]
                for match in line.matches(of: #/([A-Z0-9-]+)=(?:"([^"]*)"|([^,]*))/#) {
                    attributes[String(match.1)] = String(match.2 ?? match.3 ?? "")
                }
                return attributes
            }
            .filter { $0["TYPE"] == "AUDIO" && $0["GROUP-ID"] == "234" }
        let onlyUntagged = audio.count == 1 && audio[0]["YT-EXT-AUDIO-CONTENT-ID"] == nil
        let choice = audio.first { $0["NAME"]?.hasSuffix("original") == true }
            ?? (onlyUntagged ? audio[0] : nil)
        guard let uri = choice?["URI"], let url = URL(string: uri),
              url.scheme == "https", isStream(url)
        else { return nil }
        return url
    }
}

nonisolated enum PlaybackNetworkRoute: String, Codable, Equatable, Sendable {
    case unavailable, wifi, cellular, other

    static func shouldInvalidateSpeculativeURLs(from old: Self, to new: Self) -> Bool {
        (old == .wifi && new == .cellular)
            || (old == .cellular && new == .wifi)
            || (old == .unavailable && (new == .wifi || new == .cellular))
    }
}

/// Preserves full active-playback stall resistance (`0` = AVFoundation automatic on Wi-Fi and cellular)
/// while preventing paused prepared-next items from downloading entire multi-minute upcoming tracks
/// beyond a comfortable startup cushion (3+ HLS segments on Wi-Fi/cellular).
nonisolated enum PlaybackBufferPolicy {
    static func preparedNextForwardBuffer(for conditions: PreResolutionConditions) -> TimeInterval {
        if conditions.isConstrained { return 10 }
        return 15
    }

    static func activeForwardBuffer(for conditions: PreResolutionConditions) -> TimeInterval {
        // Never restrict active playback buffering on cellular: stall resistance takes precedence.
        if conditions.isConstrained { return 20 }
        return 0
    }
}

struct PlayableTrack: Identifiable, Hashable {
    let youtubeVideoID: String
    let title: String
    let channelTitle: String?
    let thumbnailURL: URL?
    let duration: TimeInterval?
    let playbackStartTime: TimeInterval?
    let playbackEndTime: TimeInterval?
    /// What YouTube called it, when `title` / `channelTitle` above are the cleaned presentation. Identification,
    /// recommendations and saving to the library keep reading these.
    let originalTitle: String?
    let originalChannel: String?

    var id: String {
        youtubeVideoID
    }

    var sourceTitle: String { originalTitle ?? title }
    var sourceChannel: String? { originalChannel ?? channelTitle }

    /// A song straight from YouTube metadata: shown the way a music service would, identified by the original.
    init(
        youtubeVideoID: String,
        youtubeTitle: String,
        youtubeChannel: String?,
        thumbnailURL: URL?,
        duration: TimeInterval?
    ) {
        let cleaned = MusicMetadataNormalizer.normalize(title: youtubeTitle, channel: youtubeChannel)
        self.init(
            youtubeVideoID: youtubeVideoID, title: cleaned.title, channelTitle: cleaned.artist ?? youtubeChannel,
            thumbnailURL: thumbnailURL, duration: duration,
            originalTitle: MusicMetadataText.decoded(youtubeTitle), originalChannel: youtubeChannel.map(MusicMetadataText.decoded)
        )
    }

    init(
        youtubeVideoID: String,
        title: String,
        channelTitle: String?,
        thumbnailURL: URL?,
        duration: TimeInterval?,
        playbackStartTime: TimeInterval? = nil,
        playbackEndTime: TimeInterval? = nil,
        originalTitle: String? = nil,
        originalChannel: String? = nil
    ) {
        self.originalTitle = originalTitle
        self.originalChannel = originalChannel
        self.youtubeVideoID = youtubeVideoID
        self.title = MusicMetadataText.decoded(title)
        self.channelTitle = channelTitle.map(MusicMetadataText.decoded)
        self.thumbnailURL = thumbnailURL
        self.duration = duration
        self.playbackStartTime = playbackStartTime
        self.playbackEndTime = playbackEndTime
    }

    init(track: Track) {
        self.init(
            youtubeVideoID: track.youtubeVideoID,
            title: track.displayTitle,
            channelTitle: track.displayArtist,
            thumbnailURL: track.thumbnailURL,
            duration: track.duration,
            playbackStartTime: track.playbackStartTime,
            playbackEndTime: track.playbackEndTime,
            originalTitle: MusicMetadataText.decoded(track.title),
            originalChannel: track.channelTitle.map(MusicMetadataText.decoded)
        )
    }
}

@MainActor
final class PlaybackManager: ObservableObject {
    /// Current plus the next songs that eviction protects; the scheduler resolves the same window (PreResolutionConditions.queueLookahead).
    private let streamLookaheadCount = 3
    private let recommendationUpcomingLimit = RecommendationRadioPolicy.upcomingQueueLimit
    private let recommendationHistoryLimit = RecommendationRadioPolicy.historyQueueLimit
    private let recommendationUpcomingWatermark = RecommendationRadioPolicy.targetUpcomingCount
    private let recommendationService = RecommendationService()
    private let recommendationFeedbackStore = RecommendationFeedbackStore.shared
    private let recommendationPersonalizationStore = RecommendationPersonalizationStore.shared
    private let metadataClient = YouTubeMetadataClient()
    private let genreTagService = OpenGenreTagService()
    private let genreLookupCoordinator = GenreLookupCoordinator()
    /// UI-facing lyrics backend controller (cache-first, on-demand; never delays playback).
    let lyricsController = LyricsController()

    enum PlaybackState: Equatable {
        case idle
        case resolving
        case loading
        case playing
        case paused
        case failed(String)
    }

    enum RepeatMode: String {
        case off
        case playlist
        case one
    }

    private enum QueueTrackIdentity: Hashable {
        case videoID(String)
        case object(ObjectIdentifier)
    }

    private enum PlaybackAdvanceReason {
        case manualNext
        case naturalCompletion

        var logLabel: String {
            switch self {
            case .manualNext: "Next"
            case .naturalCompletion: "Natural"
            }
        }

        var historyOutcome: ListeningHistoryCompletionOutcome {
            switch self {
            case .manualNext: .manualNext
            case .naturalCompletion: .naturalCompletion
            }
        }
    }

    struct StartupMetrics {
        let videoID: String
        var streamSource: String
        var streamResolutionTime: TimeInterval? = nil
        var playerStartTime: TimeInterval? = nil
        var totalStartTime: TimeInterval? = nil
    }

    struct PlaybackStartEvent: Equatable {
        let id: UUID
        let origin: PlaybackOrigin
        let trackID: String
    }

    struct DashboardWarmupCandidate: Equatable {
        let playlistID: PersistentIdentifier
        let videoID: String
    }

    private enum StreamResolutionError: Error {
        case noPlayableStream
        case timedOut
        /// YouTubeKit said age-restricted, but the watch page does not carry the age tag.
        case refusedByYouTube
    }

    /// Release builds log nothing else; read with Console or `log collect` from the iPhone.
    private static let failureLogger = Logger(subsystem: "Shaudi", category: "PlaybackFailure")
    /// Songs reached by natural completion that may be skipped in a row when proven unplayable.
    private static let unattendedSkipLimit = 3
    /// Longest an ended Radio queue waits for new songs before staying paused.
    private static let radioContinuationLimit: TimeInterval = 30

    /// Longest one playback attempt may stay resolving or loading. Generous so
    /// slow cellular media loads are not cut off.
    private static let startupDeadline: TimeInterval = 60
    // A mid-song wait counts as stalled only while less than a second of new audio arrives.
    private static let stallLimitTicks = 15
    private static let offlineStallLimitTicks = 60
    // HLS buffers in whole ~5 s segments, so progress shows up far less often.
    private static let hlsStallLimitTicks = 30
    /// An HLS stream with nothing buffered after this long gives way to the M4A.
    private static let hlsStartupLimit: TimeInterval = 20
    private static let healthyPlaybackInterval: TimeInterval = 30
    /// Longest foreground playback waits on a single extraction.
    private static let extractionTimeout: TimeInterval = 30

    private enum StreamResolutionSource: String {
        case foreground = "normal foreground extraction"
        case preResolution = "pre-resolution"
        case speculative = "pre-resolution scheduler"
        case memoryCache = "in-memory cache"
    }

    private struct StreamDiagnostics {
        let fileExtension: String
        let audioBitrate: Int?
#if DEBUG
        let itag: Int?
        let mimeType: String
        let codec: String
        let contentLength: Int64?
        let approximateDuration: TimeInterval?
        let resolvedAt: Date
        let expiresAt: Date?
        let source: StreamResolutionSource
        let resolutionID: UUID
#endif
    }

    private struct CachedStream {
        let url: URL
        let resolvedAt: Date
        let expiresAt: Date?
        let route: PlaybackNetworkRoute
        let source: StreamResolutionSource
        let diagnostics: StreamDiagnostics
    }

    private struct PersistedStreamCacheEntry: Codable {
        let videoID: String
        let url: URL
        let resolvedAt: Date
        let expiresAt: Date?
        let route: PlaybackNetworkRoute
        let fileExtension: String
        let audioBitrate: Int?
        let isSpeculative: Bool
    }

    private enum RecoveryKind: String {
        case startup
        case m4aFallback
        case midTrackStall
        case midTrackFailedToEnd
        case midTrackItemFailed
    }

    private struct RecoveryAttempt {
        let requestID: UUID
        let kind: RecoveryKind
        let resumeAt: TimeInterval
        let shouldPlay: Bool
    }

    private struct InFlightResolution {
        let id: UUID
        var source: StreamResolutionSource
        let task: Task<URL, Error>
    }

    private struct EffectivePlaybackRange: Equatable {
        let startTime: TimeInterval
        let endTime: TimeInterval?
    }

    // The auxiliary player drives loading/preroll and becomes the current player on handoff.
    private struct PreparedNextPlayback {
        let preparationID: UUID
        let queueIndex: Int
        let track: Track
        let videoID: String
        let streamURL: URL
        let route: PlaybackNetworkRoute
        let resolvedAt: Date
        let expiresAt: Date?
        let item: AVPlayerItem
        let player: AVPlayer
        let playbackRange: EffectivePlaybackRange
        let preparationStartedAt: TimeInterval
        var readyAt: TimeInterval?
    }

    private enum QueueProvenance {
        case automatic
        case manual
    }

    private struct QueueEntry: Identifiable {
        let id: UUID
        let track: Track
        let provenance: QueueProvenance

        init(
            id: UUID = UUID(),
            track: Track,
            provenance: QueueProvenance
        ) {
            self.id = id
            self.track = track
            self.provenance = provenance
        }
    }

    private struct ActiveListeningPeriod {
        let requestID: UUID
        let track: Track?
        let player: AVPlayer
        let startedAt: TimeInterval
    }

    private struct SuspendedPlaybackContext {
        let currentTrack: Track?
        let currentPlayableTrack: PlayableTrack?
    }

    @Published private(set) var currentTrack: Track?
    @Published private(set) var currentPlayableTrack: PlayableTrack?
    @Published private(set) var state: PlaybackState = .idle {
        didSet {
            updateStartupDeadline()
            RecommendationPlaybackActivity.set(.starting, state == .resolving || state == .loading)
            if case .failed(let message) = state {
                Self.failureLogger.error("failed videoID=\(self.currentPlayableTrack?.youtubeVideoID ?? "none", privacy: .public) message=\(message, privacy: .public)")
            }
        }
    }
    @Published private(set) var startupMetrics: StartupMetrics?
    @Published private var queueEntries: [QueueEntry] = []
    @Published private(set) var currentIndex: Int?
    @Published private(set) var playbackStartEvent: PlaybackStartEvent?
    /// The Radio station that is playing, or nil for anything else (Search-started Radio included).
    @Published private(set) var activeRadioStationID: UUID?
    /// Called when a song on a station is confirmed playing, so the station can remember it for resuming.
    var radioSongStartedHandler: ((UUID, SongIdentity, String, URL?) -> Void)?
    @Published private(set) var isShuffleEnabled: Bool
    @Published private(set) var repeatMode: RepeatMode
    @Published private(set) var isTrimPreviewActive = false
    @Published private(set) var trimPreviewTime: TimeInterval?

    /// Compatibility view for existing queue UI and playback callers. Ownership
    /// lives on each queue occurrence in `queueEntries`.
    var queue: [Track] {
        queueEntries.map(\.track)
    }

    /// Number of upcoming queue occurrences added through Play Next or Add to
    /// Queue. Manual entries may be interleaved with automatic entries after a
    /// user reorder, so this is derived rather than stored as a prefix length.
    var manualQueueCount: Int {
        upcomingQueueEntries.count { $0.provenance == .manual }
    }

    private var player: AVPlayer?
    private var playbackNetworkMonitor: NWPathMonitor?
    private var activeNetworkRoute: PlaybackNetworkRoute?
    private var startupDeadlineTask: Task<Void, Never>?
    private var midTrackStallTask: Task<Void, Never>?
    private var hlsStartupTask: Task<Void, Never>?
    /// Set once a request has given up on HLS; its later extractions stay on M4A.
    private var m4aOnlyRequestID: UUID?
    private var activeItemHasPlayed = false
    private var healthyPlaybackTask: Task<Void, Never>?
    private var retriedPlaybackRequestID: UUID?
    /// Where an interrupted song should continue; nil means its normal start.
    private var resumePosition: TimeInterval?
    private var recoveryAttempt: RecoveryAttempt?
    private var activePlaybackStartTime: TimeInterval = 0
    private var activeRequestStartedAt: TimeInterval = 0
    private var playbackTask: Task<Void, Never>?
    private var preResolutionTask: Task<Void, Never>?
    private var nextItemPrerollTask: Task<Void, Never>?
    private var recommendationTasks: [String: Task<Void, Never>] = [:]
    private var recommendationRefillTask: Task<Void, Never>?
    private var recommendationRefillID: UUID?
    private var itemStatusObservation: NSKeyValueObservation?
    private var timeControlStatusObservation: NSKeyValueObservation?
#if DEBUG
    private var playbackDiagnosticTimeObserver: (player: AVPlayer, token: Any)?
    private var itemLoadedTimeRangesObservation: NSKeyValueObservation?
    private var playbackDiagnosticLogObservers: [NSObjectProtocol] = []
    private var diagnosticNetworkPath = "unavailable"
    private struct PlaybackTrace {
        let requestID: UUID
        let videoID: String
        let startedAt: TimeInterval
        var urlAvailableAt: TimeInterval?
        var playRequestedAt: TimeInterval?
        var firstBufferedAt: TimeInterval?
        var playingAt: TimeInterval?
        var firstAdvanceAt: TimeInterval?
        var playPosition: TimeInterval?
        var lastSnapshotAt: TimeInterval = 0
    }
    private var playbackTrace: PlaybackTrace?
#endif
    private var nextItemStatusObservation: NSKeyValueObservation?
    private var playbackEndObserver: NSObjectProtocol?
    private var playbackFailedToEndObserver: NSObjectProtocol?
    private var playbackStalledObserver: NSObjectProtocol?
    private var playbackBoundaryObserver: Any?
    private var trimPreviewTimeObserver: (player: AVPlayer, token: Any)?
    private var activeRequestID: UUID?
    private var lastReportedPlaybackRequestID: UUID?
    private var playbackOrigin: PlaybackOrigin?
    private var playlistQueueInNormalOrder: [Track] = []
    private var shuffledPlaylistID: PersistentIdentifier?
    private var shuffledPlaylistOrder: [Track] = []
    /// Predetermined shuffled orders for playlists that were opened, so Shuffle plays exactly what was pre-resolved.
    private var playlistShufflePlans: [PersistentIdentifier: [Track]] = [:]
    private var playlistShufflePlanKeys: [PersistentIdentifier] = []
    private var activePreResolutionID: UUID?
    private var lastRecordedTrackPlaybackRequestID: UUID?
    private var activeListeningPeriod: ActiveListeningPeriod?
    private var listeningHistoryRecorder: ListeningHistoryRecorder?
    private var pendingListeningHistoryOutcome: ListeningHistoryCompletionOutcome?
    private var recentManualNextTimes: [Date] = []
    /// Only a request started by natural completion, until it plays, may skip itself.
    private var unattendedRequestID: UUID?
    private var unattendedSkipCount = 0
    /// Set only while the queue has ended and Radio may still add a next song.
    private var radioContinuationTask: Task<Void, Never>?
    private var failedDuringInterruptionRequestID: UUID?
#if os(iOS)
    private var radioContinuationBackgroundTask: UIBackgroundTaskIdentifier = .invalid
#endif
    private var personalizationProfileNeedsRefresh = true
    private var preparedNextVideoID: String?
    private var preparedNextPlayback: PreparedNextPlayback?
    private let appearanceSettings: AppearanceSettings

    struct InterruptionContext: Equatable {
        let requestID: UUID
        var wasPlaying: Bool
    }
    private(set) var activeInterruptionContext: InterruptionContext?

    var isAudioInterrupted: Bool {
        activeInterruptionContext != nil
    }

    var wasPlayingBeforeInterruption: Bool {
        activeInterruptionContext?.wasPlaying == true
    }

    enum PlaybackCompletionSource: String {
        case normalEnd = "normalEnd"
        case boundary = "boundary"
        case failedToEnd = "failedToEnd"
        case stalledFallback = "stalledFallback"
        case timingFallback = "timingFallback"
    }

    /// Completion gate: ensures the active playback request completes natural completion at most once.
    private var completedPlaybackRequestID: UUID?

    /// Conservative tolerance (seconds) to distinguish genuine near-EOF failures/stalls from mid-song ones.
    private let nearEOFTolerance: TimeInterval = 2.0

    /// Grace period (seconds) before an unrecovered stall near EOF triggers natural completion fallback.
    private let stallGracePeriod: TimeInterval = 2.5

    /// Grace period (seconds) before a near-end paused/waiting state triggers timing safety net completion.
    private let timingFallbackGracePeriod: TimeInterval = 1.5

    private var stallFallbackTask: Task<Void, Never>?
    private var timingFallbackTask: Task<Void, Never>?

    private struct MetadataHydrationFlight {
        let task: Task<Void, Never>
        var tracks: [Track]
        var playbackRequestIDs: Set<UUID>
    }
    /// One authoritative metadata request per video, shared across playback attempts.
    private var metadataHydrationFlights: [String: MetadataHydrationFlight] = [:]
    private var authoritativeMetadataByVideoID: [String: YouTubeMetadata] = [:]
    private var authoritativeMetadataOrder: [String] = []

    /// Temporary validated UI fallback duration when Track.duration is missing.
    /// Strictly kept in-memory and NEVER persisted to Track.duration.
    private var temporaryValidatedUIDuration: TimeInterval?

#if DEBUG
    var testMetadataProvider: ((String) async throws -> YouTubeMetadata)?
    var testStreamURLProvider: ((String) async throws -> URL)?
    var testCatalogVideo: ((CatalogSong) async throws -> CatalogSongResolver.Video)?
    var testRadioRefill: (() -> Void)?
    var testRadioContinuationLimit: TimeInterval?
    var testRecoveryPlaybackSink: ((URL, TimeInterval?, Bool, UUID) -> Void)?
    var testStartupDeadline: TimeInterval?
    var testExtractionTimeout: TimeInterval?
    var testStallTick: TimeInterval?
    var testHealthyPlaybackInterval: TimeInterval?
    var testHLSStartupLimit: TimeInterval?
    private(set) var resolutionAllowedHLSForTesting: [Bool] = []
#endif

    private var trimPreviewRange: (track: Track, range: EffectivePlaybackRange)?
    private var pendingTrimPreviewStartTime: (track: Track, time: TimeInterval)?
    private var suspendedPlaybackContext: SuspendedPlaybackContext?
    private var recommendationSessionID: UUID?
    private var recommendationSeenVideoIDs: Set<String> = []
    private var recommendationSeenVideoIDOrder: [String] = []
    private var recommendationSeenSongIdentities: Set<RecommendationSongIdentity> = []
    private var recommendationTransportMetadata: [String: RecommendationTransportMetadata] = [:]
    private var recommendationManualSeeds: [String: RecommendationSeed] = [:]
    private var recommendationRadioSession: RecommendationRadioSession?
    /// True while Seed Artist Preference is at 100% and the station's artists have no more songs to offer.
    @Published private(set) var radioSeedArtistsExhausted = false
    private var radioTuningTask: Task<Void, Never>?
    private var resolvedStreamCache: [String: CachedStream] = [:]
    private let streamCacheFileURL: URL?
    private let breakerFileURL: URL?
    private let streamResolutionSession: URLSession
    private var streamCachePersistTask: Task<Void, Never>?
    private var inFlightResolutions: [String: InFlightResolution] = [:]
    private var nonSpeculativeStreamIDs: Set<String> = []
    private var speculativeStreamIDs: Set<String> = []
    private var preResolutionNetworkCost = (isExpensive: false, isConstrained: false)
    private var isAppBackgrounded = false
    private var preResolutionObservers: [NSObjectProtocol] = []
#if DEBUG
    /// Unit tests pin the conditions: the real ones include process-wide playback leases other tests may hold.
    var testPreResolutionConditions: PreResolutionConditions?
#endif
    private lazy var preResolver = PreResolutionScheduler(
        backend: .init(
            isReady: { [weak self] in self?.reusableCachedStream(for: $0) != nil },
            resolve: { [weak self] videoID in
                guard let self else { throw CancellationError() }
                _ = try await resolutionTask(for: videoID, source: .speculative).value
            },
            cancel: { [weak self] in self?.cancelSpeculativeResolution($0) },
            conditions: { [weak self] in self?.preResolutionConditions ?? PreResolutionConditions(route: .unavailable) }
        ),
        breakerFileURL: breakerFileURL,
        backgroundSpacing: 0.75
    )
#if os(iOS)
    private var remoteCommandTargets: [Any] = []
    private var artworkTask: Task<Void, Never>?
    private var cachedArtworkKey: String?
    private var cachedArtwork: MPMediaItemArtwork?
    private var audioSessionInterruptionObserver: NSObjectProtocol?
    private var audioSessionRouteChangeObserver: NSObjectProtocol?
    private var audioSessionResetObserver: NSObjectProtocol?
    private var audioSessionLostObserver: NSObjectProtocol?
#endif

    private static func defaultStreamCacheFileURL() -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Shaudi/resolved-stream-cache.json")
    }

    init(
        appearanceSettings: AppearanceSettings? = nil,
        streamCacheFileURL: URL? = nil,
        breakerFileURL: URL? = nil,
        streamResolutionSession: URLSession = .shared
    ) {
        let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        self.streamCacheFileURL = streamCacheFileURL ?? (isRunningTests ? nil : Self.defaultStreamCacheFileURL())
        self.breakerFileURL = breakerFileURL ?? (isRunningTests ? nil : PreResolutionScheduler.defaultBreakerFileURL())
        self.streamResolutionSession = streamResolutionSession

        let appearanceSettings = appearanceSettings ?? .playback
        self.appearanceSettings = appearanceSettings
        isShuffleEnabled = appearanceSettings.shuffleEnabled
        repeatMode = RepeatMode(rawValue: appearanceSettings.repeatMode) ?? .off
        restorePersistedStreamCache()
#if os(iOS)
        configureNetworkPathMonitoring()
        configurePreResolutionObservers()
        configureRemoteCommands()
        configureAudioSessionDiagnostics()
#endif
        queueLog("restored shuffle=\(isShuffleEnabled) repeatMode=\(repeatMode.rawValue)")
    }

    deinit {
        playbackNetworkMonitor?.cancel()
        for observer in preResolutionObservers {
            NotificationCenter.default.removeObserver(observer)
        }
#if os(iOS)
        if let audioSessionInterruptionObserver {
            NotificationCenter.default.removeObserver(audioSessionInterruptionObserver)
        }
        if let audioSessionRouteChangeObserver {
            NotificationCenter.default.removeObserver(audioSessionRouteChangeObserver)
        }
        if let audioSessionResetObserver {
            NotificationCenter.default.removeObserver(audioSessionResetObserver)
        }
        if let audioSessionLostObserver {
            NotificationCenter.default.removeObserver(audioSessionLostObserver)
        }
#endif
    }

    func configureListeningHistory(modelContext: ModelContext) {
        guard listeningHistoryRecorder == nil else {
            return
        }
        listeningHistoryRecorder = ListeningHistoryRecorder(modelContext: modelContext)
        refreshRecommendationPersonalizationIfNeeded(force: true)
    }

    var hasPreviousTrack: Bool {
        guard let currentIndex else {
            return false
        }

        return previousQueueIndex(before: currentIndex) != nil
    }

    var hasNextTrack: Bool {
        guard let currentIndex else {
            return false
        }

        return nextQueueIndex(after: currentIndex) != nil
    }

    // Read-only queue neighbors for transient Now Playing previews. These use the
    // same repeat-aware indexing as the actual transport actions and never mutate
    // playback state.
    var previousQueueTrack: Track? {
        guard
            let currentIndex,
            let previousIndex = previousQueueIndex(before: currentIndex)
        else {
            return nil
        }

        return queue[previousIndex]
    }

    var nextQueueTrack: Track? {
        guard
            let currentIndex,
            let nextIndex = nextQueueIndex(after: currentIndex)
        else {
            return nil
        }

        return queue[nextIndex]
    }

    func play(
        _ track: Track,
        in orderedQueue: [Track],
        origin: PlaybackOrigin
    ) {
        endActiveTrimPreviewIfNeeded()

        if origin != .recommendations {
            endRecommendationSession(
                reason: playlistID(from: origin) == nil
                    ? "manual playback"
                    : "playlist playback"
            )
        }

        pauseSpeculativeWarmupsForPlayback(
            requestedVideoID: normalizedVideoID(track.youtubeVideoID)
        )
        cancelUpcomingPreResolutionObservation()
        playbackOrigin = origin

        if origin.isList {
            playlistQueueInNormalOrder = uniquePlaylistQueue(
                orderedQueue,
                prioritizing: track
            )

            if isShuffleEnabled {
                let playlistID: PersistentIdentifier?
                if case let .playlist(originPlaylistID) = origin {
                    playlistID = originPlaylistID
                } else {
                    playlistID = nil
                }
                let stableOrder = playlistID.map {
                    effectivePlaylistOrder(
                        playlistQueueInNormalOrder,
                        playlistID: $0
                    )
                } ?? playlistQueueInNormalOrder.shuffled()
                queueEntries = automaticQueueEntries(
                    queueStartingWithSelectedTrack(track, in: stableOrder)
                )
                if let playlistID { consumePlaylistPlan(playlistID) }
                shuffledPlaylistOrder = queue
                currentIndex = queue.startIndex
                queueLog("shuffled order rebuilt count=\(queue.count)")
            } else if let selectedIndex = playlistQueueInNormalOrder.firstIndex(
                where: { $0 === track }
            ) {
                queueEntries = automaticQueueEntries(playlistQueueInNormalOrder)
                currentIndex = selectedIndex
            } else {
                queueEntries = automaticQueueEntries([track])
                currentIndex = queue.startIndex
            }

        } else {
            playlistQueueInNormalOrder = []
            if let selectedIndex = orderedQueue.firstIndex(where: { $0 === track }) {
                queueEntries = automaticQueueEntries(orderedQueue)
                currentIndex = selectedIndex
            } else {
                queueEntries = automaticQueueEntries([track])
                currentIndex = queue.startIndex
            }
        }

#if os(iOS)
        updateRemoteQueueCommands()
#endif
        startCurrentQueueTrack()
    }

    func play(_ track: Track) {
        play(track, in: [track], origin: .library)
    }

    func restartPlaylist(
        _ orderedQueue: [Track],
        playlistID: PersistentIdentifier
    ) {
        guard let firstPlayableTrack = orderedQueue.first(where: {
            !normalizedVideoID($0.youtubeVideoID).isEmpty
        }) else {
            return
        }

        let normalOrder = uniquePlaylistQueue(
            orderedQueue,
            prioritizing: firstPlayableTrack
        )

        if isShuffleEnabled {
            // The order that was pre-resolved when the playlist opened; a fresh one only if none exists yet.
            let freshShuffledOrder = predeterminedShuffleOrder(normalOrder, playlistID: playlistID)
            guard let firstShuffledPlayableTrack = freshShuffledOrder.first(where: {
                !normalizedVideoID($0.youtubeVideoID).isEmpty
            }) else {
                return
            }

            shuffledPlaylistID = playlistID
            shuffledPlaylistOrder = freshShuffledOrder
            play(
                firstShuffledPlayableTrack,
                in: normalOrder,
                origin: .playlist(playlistID)
            )
            releasePlaylistPreResolution(keepingShuffle: true)
            return
        }

        play(firstPlayableTrack, in: normalOrder, origin: .playlist(playlistID))
        releasePlaylistPreResolution(keepingShuffle: false)
    }

    func play(
        _ track: PlayableTrack,
        canonicalIdentity: SongIdentity? = nil,
        searchQuery: String? = nil,
        resumeAt: TimeInterval? = nil
    ) {
        endActiveTrimPreviewIfNeeded()

        let manualSeed: RecommendationSeed
        if let canonicalIdentity {
            manualSeed = RecommendationSeed(
                youtubeVideoID: normalizedVideoID(track.youtubeVideoID),
                canonicalIdentity: canonicalIdentity,
                youtubeTitle: track.title,
                youtubeChannel: track.channelTitle ?? "",
                authoritativeSource: .learnedCache
            )
        } else {
            manualSeed = RecommendationSeed(
                youtubeVideoID: normalizedVideoID(track.youtubeVideoID),
                // The originals: cleaning strips the very evidence ("Artist - Title", "- Topic", "VEVO") that names the artist,
                // and a seed without an artist gets no recommendations.
                rawTitle: track.sourceTitle,
                displayedArtist: track.channelTitle,
                sourceChannel: track.sourceChannel,
                userArtistOverride: nil,
                searchQuery: searchQuery
            )
        }
        startRecommendationSession(anchor: manualSeed)
        recommendationManualSeeds[normalizedVideoID(track.youtubeVideoID)] = manualSeed

        pauseSpeculativeWarmupsForPlayback(
            requestedVideoID: normalizedVideoID(track.youtubeVideoID)
        )
        cancelUpcomingPreResolutionObservation()
        playbackOrigin = .search
        playlistQueueInNormalOrder = []
        queueEntries = []
        currentIndex = nil
#if os(iOS)
        updateRemoteQueueCommands()
#endif
        let displayTrack = PlayableTrack(
            youtubeVideoID: track.youtubeVideoID,
            title: manualSeed.cleanedTitle,
            channelTitle: manualSeed.cleanedArtist.isEmpty ? track.channelTitle : manualSeed.cleanedArtist,
            thumbnailURL: track.thumbnailURL,
            duration: track.duration,
            playbackStartTime: track.playbackStartTime,
            playbackEndTime: track.playbackEndTime,
            originalTitle: track.originalTitle,
            originalChannel: track.originalChannel
        )
        startPlaybackContext(displayTrack, persistentTrack: nil, resumeAt: resumeAt)
    }

    func prepareForManualSearchPlayback() {
        endRecommendationSession(reason: "new Search selection")
    }

    // MARK: Radio stations

    /// Starts (or resumes) a station. Playback begins exactly as it does for any song; the station's tuning only
    /// shapes which songs are queued after it, and is read when the queue is filled, never while audio starts.
    func playRadioStation(
        stationID: UUID,
        seed: SongIdentity,
        seedVideoID: String,
        start track: PlayableTrack,
        startIdentity: SongIdentity,
        tuning: RadioTuning,
        recentlyPlayed: [SongIdentity],
        seeds: [RadioSeed] = [],
        exclusions: RadioExclusions = RadioExclusions(),
        resumeAt: TimeInterval? = nil
    ) {
        play(track, canonicalIdentity: startIdentity, resumeAt: resumeAt)
        let anchor = RecommendationSeed(
            youtubeVideoID: seedVideoID,
            canonicalIdentity: seed,
            youtubeTitle: seed.title,
            youtubeChannel: seed.artist,
            authoritativeSource: .learnedCache
        )
        guard var session = recommendationRadioSession else { return }
        session.attach(
            station: RadioSessionContext(
                stationID: stationID, tuning: tuning.clamped, seed: anchor,
                seeds: seeds.map(\.recommendationSeed), exclusions: exclusions
            ),
            recentlyPlayed: recentlyPlayed
        )
        recommendationRadioSession = session
        recommendationSeenSongIdentities = session.globalPlayedSongIdentities
        radioSeedArtistsExhausted = false
        activeRadioStationID = stationID
        recommendationLog("radio station started id=\(stationID) seeds=\(max(seeds.count, 1)) pinned=\(tuning.pinsAnchorToSeed)")
    }

#if DEBUG
    func setActiveRadioStationForTesting(_ id: UUID?) { activeRadioStationID = id }
#endif

    /// Applies new settings to the playing station. What is playing and what is prepared next are never touched;
    /// the songs queued after them are re-chosen once the listener stops adjusting.
    func updateRadioTuning(_ tuning: RadioTuning, for stationID: UUID) {
        guard
            activeRadioStationID == stationID,
            var session = recommendationRadioSession,
            session.station?.stationID == stationID
        else { return }
        let previous = session.station?.tuning
        if previous?.seedArtistPreference != tuning.seedArtistPreference { radioSeedArtistsExhausted = false }
        session.updateTuning(tuning.clamped)
        recommendationRadioSession = session
        guard previous?.sameRanking(as: tuning) != true else { return }
        scheduleRadioReplan(after: .milliseconds(700))
    }

    /// The playing station's songs or exclusions were edited. Nothing restarts: excluded songs leave the queue
    /// (except the prepared-next one and anything the listener queued), and changed songs re-plan what follows.
    func updateRadioStation(_ station: RadioStation) {
        guard
            activeRadioStationID == station.id,
            var session = recommendationRadioSession,
            let context = session.station
        else { return }
        let before = context.allSeeds.map(\.songIdentity)
        let seeds = station.seeds.map(\.recommendationSeed)
        session.updateStation(seeds: seeds, exclusions: station.exclusions)
        recommendationRadioSession = session
        let exclusions = station.exclusions
        if !exclusions.isEmpty {
            removeUpcomingAutomaticRecommendations(preservingNext: true, forgetRemoved: false, refill: true) { exclusions.excludes($0) }
        }
        if before != seeds.map(\.songIdentity) {
            radioSeedArtistsExhausted = false
            scheduleRadioReplan(after: .milliseconds(900))
        }
    }

    /// Chooses the upcoming songs again, keeping the playing song, the prepared-next song and everything the
    /// listener queued. False when there is no station to refresh.
    @discardableResult
    func refreshRadioUpcoming() -> Bool {
        guard activeRadioStationID != nil, recommendationRadioSession?.station != nil else { return false }
        scheduleRadioReplan(after: .milliseconds(50), forgetRemoved: false)
        return true
    }

    /// Replans once the listener stops adjusting, and never while audio is at a delicate moment (starting,
    /// buffering, seeking, retrying): it waits and tries again instead of competing with the stream.
    private func scheduleRadioReplan(after delay: Duration, forgetRemoved: Bool = true, attempt: Int = 0) {
        radioTuningTask?.cancel()
        radioTuningTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            if RecommendationPlaybackActivity.isAudioCritical, attempt < 12 {
                scheduleRadioReplan(after: .seconds(2.5), forgetRemoved: forgetRemoved, attempt: attempt + 1)
                return
            }
            replanRadioUpcoming(forgetRemoved: forgetRemoved)
        }
    }

    private func replanRadioUpcoming(forgetRemoved: Bool = true) {
        guard
            RecommendationResourcePolicy.current.allowsMicroRefresh,
            !RecommendationPlaybackActivity.isAudioCritical,
            let sessionID = recommendationSessionID,
            var session = recommendationRadioSession,
            session.station != nil,
            let playableTrack = currentPlayableTrack,
            RecommendationSessionValidity.accepts(expectedToken: sessionID, activeToken: recommendationSessionID, origin: playbackOrigin)
        else { return }
        let videoID = normalizedVideoID(playableTrack.youtubeVideoID)
        let anchor = recommendationSeed(
            videoID: videoID,
            playableTrack: playableTrack,
            sourceTrack: currentTrack.flatMap { normalizedVideoID($0.youtubeVideoID) == videoID ? $0 : nil }
        )
        for task in recommendationTasks.values { task.cancel() }
        recommendationTasks = [:]
        recommendationRefillTask?.cancel()
        recommendationRefillTask = nil
        recommendationRefillID = nil
        let epochID = session.restartEpoch(anchor: anchor)
        recommendationRadioSession = session
        // Songs queued after the prepared-next one return to the pool so the new settings can choose again.
        removeUpcomingAutomaticRecommendations(preservingNext: true, forgetRemoved: forgetRemoved, refill: false) { _ in true }
        recommendationLog("radio settings changed; replanning epoch=\(epochID)")
        beginRecommendationEpoch(
            anchor: recommendationRadioSession?.epoch.anchor ?? anchor,
            epochID: epochID,
            sessionID: sessionID,
            seedTrack: playableTrack
        )
    }

    // MARK: Radio: resume position and "Why this song?"

    /// Where the station that is playing has got to, for Resume. Nil unless a station song is playing or paused.
    var radioPositionSnapshot: (stationID: UUID, videoID: String, seconds: TimeInterval, duration: TimeInterval?)? {
        guard
            let stationID = activeRadioStationID,
            state == .playing || state == .paused,
            let track = currentPlayableTrack,
            let seconds = currentPlaybackTime
        else { return nil }
        return (stationID, normalizedVideoID(track.youtubeVideoID), seconds, validDuration(track.duration) ?? currentEffectivePlaybackDuration)
    }

    /// What Radio knew about a song it chose, in words. Nil for songs the listener picked or queued.
    func radioExplanation(forVideoID videoID: String) -> RadioExplanation? {
        let id = normalizedVideoID(videoID)
        guard
            let session = recommendationRadioSession, let station = session.station,
            let identity = recommendationTransportMetadata[id]?.canonicalIdentity
        else { return nil }
        return RadioExplanation.make(
            song: identity, features: session.features(for: identity),
            anchor: session.anchorTitle(for: identity) ?? session.epoch.anchor.cleanedTitle, seeds: station.allSeeds.map(\.cleanedTitle),
            steering: session.steeringAdjustment(for: identity)
        )
    }

    /// A song that is playing, queued or in the library, as a Radio seed: the identity Radio itself would use.
    func radioSong(for playable: PlayableTrack, source: Track? = nil) -> RadioSongRef? {
        let videoID = normalizedVideoID(playable.youtubeVideoID)
        let seed = recommendationSeed(videoID: videoID, playableTrack: playable, sourceTrack: source)
        return RadioSongRef(seed: seed, artworkURL: playable.thumbnailURL)
    }

    /// The station that is playing, for quick actions that need to know it.
    var radioSeedCount: Int { recommendationRadioSession?.station?.allSeeds.count ?? 0 }

    // MARK: Unified pre-resolution (contract: docs/playback/unified-preresolution.md)

    /// Conditions the scheduler is working under; screens use it to size their lists.
    var preResolutionConditions: PreResolutionConditions {
#if DEBUG
        if let testPreResolutionConditions { return testPreResolutionConditions }
#endif
        return PreResolutionConditions.current(
            route: activeNetworkRoute ?? .wifi,
            isExpensive: preResolutionNetworkCost.isExpensive,
            isConstrained: preResolutionNetworkCost.isConstrained,
            audioCritical: RecommendationPlaybackActivity.isAudioCritical,
            foregroundBusy: inFlightResolutions.values.contains { $0.source == .foreground || $0.source == .preResolution },
            memoryPressure: false,
            isAppBackgrounded: isAppBackgrounded
        )
    }

    /// Replaces everything `owner` asked for before; `videoIDs` in priority order. Stream URLs and metadata only.
    func preResolve(
        _ videoIDs: [String],
        owner: String,
        context: PreResolutionContext,
        priority: PreResolutionPriority,
        debounce: Duration = .zero
    ) {
        preResolver.submit(
            owner: owner,
            context: context,
            ids: videoIDs.map(normalizedVideoID),
            priority: priority,
            debounce: debounce
        )
    }

    /// Navigation away, a new query or scrolling past: drop what the owner asked for.
    func cancelPreResolution(owner: String) {
        preResolver.release(owner: owner)
    }

    func promotePreResolution(for videoID: String) {
        let id = normalizedVideoID(videoID)
        guard !id.isEmpty else { return }
        markStreamAsNonSpeculative(id)
        preResolver.promote(id)
    }

    func preResolutionStats() -> [String: PreResolutionScheduler.Counters] { preResolver.statsSnapshot() }
    func preResolutionStatsReset() { preResolver.resetStats() }

    private func cancelSpeculativeResolution(_ videoID: String) {
        guard !nonSpeculativeStreamIDs.contains(videoID),
              !isNeededByActivePlayback(videoID),
              inFlightResolutions[videoID]?.source == .speculative
        else { return }
        inFlightResolutions[videoID]?.task.cancel()
    }

    private func configurePreResolutionObservers() {
        let center = NotificationCenter.default
#if os(iOS)
        preResolutionObservers.append(
            center.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.preResolver.noteMemoryPressure()
                    self.trimResolvedStreamCache(maximum: 0)
                    OfficialArtworkService.shared.clearMemoryCaches()
                    YouTubeArtwork.shared.clearMemoryCache()
                    RadioArtworkLoader.shared.clearMemoryCache()
                    ArtworkStorage.clearMemoryCaches()
                }
            }
        )
        preResolutionObservers.append(
            center.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isAppBackgrounded = true
                    self.preResolver.conditionsChanged()
                    if let player = self.player,
                       let requestID = self.activeRequestID,
                       self.activeListeningPeriod?.requestID == requestID {
                        self.finishActiveListeningPeriod()
                        if player.timeControlStatus == .playing {
                            self.beginActiveListeningPeriod(for: player, requestID: requestID)
                        }
                    }
                    self.flushPersistedStreamCache()
                    PersistentYouTubeResolutionCache.shared.flush()
                    Task(priority: .utility) {
                        await OfficialArtworkResolver.shared.flushToDisk()
                        await RecommendationTasteStore.shared.flush()
                        await RecommendationChannelCache.shared.flush()
                        await RecommendationCooldownStore.shared.flush()
                    }
                }
            }
        )
        preResolutionObservers.append(
            center.addObserver(
                forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isAppBackgrounded = false
                    self.preResolver.conditionsChanged()
                }
            }
        )
#endif
        for name in [ProcessInfo.thermalStateDidChangeNotification, Notification.Name.NSProcessInfoPowerStateDidChange] {
            preResolutionObservers.append(
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.applyPlaybackBufferPolicies()
                        self.preResolver.conditionsChanged()
                    }
                }
            )
        }
    }

    private func applyPlaybackBufferPolicies() {
        let conditions = preResolutionConditions
        player?.currentItem?.preferredForwardBufferDuration =
            PlaybackBufferPolicy.activeForwardBuffer(for: conditions)
        preparedNextPlayback?.item.preferredForwardBufferDuration =
            PlaybackBufferPolicy.preparedNextForwardBuffer(for: conditions)
    }

    /// Bounded cache: speculative entries are capped, then the whole cache; whatever playback needs is never evicted.
    private static let maximumSpeculativeStreams = 24
    private static let maximumCachedStreams = 64

    private func trimResolvedStreamCache(maximum: Int? = nil) {
        func evict(_ ids: [String], keeping limit: Int) {
            var remaining = ids.count
            for id in ids where remaining > limit {
                guard !isNeededByActivePlayback(id) else { continue }
                removeCachedStream(for: id)
                remaining -= 1
            }
        }
        let oldestFirst: ([String]) -> [String] = { $0.sorted { (self.resolvedStreamCache[$0]?.resolvedAt ?? .distantPast) < (self.resolvedStreamCache[$1]?.resolvedAt ?? .distantPast) } }
        evict(oldestFirst(speculativeStreamIDs.filter { resolvedStreamCache[$0] != nil }), keeping: maximum ?? Self.maximumSpeculativeStreams)
        evict(oldestFirst(Array(resolvedStreamCache.keys)), keeping: maximum ?? Self.maximumCachedStreams)
    }

    // MARK: Playlist plans

    /// The shuffled order for a playlist, decided when it is first asked for (opening the playlist) and kept until a shuffle
    /// playback consumes it. Songs removed since are dropped, songs added since are appended in random order; nothing else
    /// moves, so what was pre-resolved is what plays. Never touches the active queue.
    func predeterminedShuffleOrder(_ tracks: [Track], playlistID: PersistentIdentifier) -> [Track] {
        let unique = uniqueQueue(tracks)
        var order: [Track]
        if let planned = playlistShufflePlans[playlistID] {
            let current = Dictionary(unique.map { (queueIdentity(for: $0), $0) }, uniquingKeysWith: { first, _ in first })
            let kept = planned.compactMap { current[queueIdentity(for: $0)] }
            let keptIdentities = Set(kept.map { queueIdentity(for: $0) })
            order = kept + unique.filter { !keptIdentities.contains(queueIdentity(for: $0)) }.shuffled()
        } else {
            order = unique.shuffled()
        }
        playlistShufflePlans[playlistID] = order
        playlistShufflePlanKeys.removeAll { $0 == playlistID }
        playlistShufflePlanKeys.append(playlistID)
        if playlistShufflePlanKeys.count > 8 {
            playlistShufflePlans.removeValue(forKey: playlistShufflePlanKeys.removeFirst())
        }
        return order
    }

    private func consumePlaylistPlan(_ playlistID: PersistentIdentifier) {
        playlistShufflePlans.removeValue(forKey: playlistID)
        playlistShufflePlanKeys.removeAll { $0 == playlistID }
    }

    /// A playlist was opened (or changed): resolve the first two songs of the regular order and of the
    /// predetermined shuffled order (at most four unique) on both Wi-Fi and cellular so Play and Shuffle
    /// are both fast. Only explicit Low Data Mode (`isConstrained`) trims to the active mode's first song.
    func preResolvePlaylistHeads(_ tracks: [Track], playlistID: PersistentIdentifier) {
        guard !hasActivePlaylistQueue(for: playlistID) else {
            releasePlaylistPreResolution()
            return
        }
        func heads(_ order: [Track], limit: Int) -> [String] {
            Array(order.map { normalizedVideoID($0.youtubeVideoID) }.filter { !$0.isEmpty }.prefix(limit))
        }
        if preResolutionConditions.isConstrained {
            if isShuffleEnabled {
                cancelPreResolution(owner: "playlist.regular")
                let shuffled = heads(predeterminedShuffleOrder(tracks, playlistID: playlistID), limit: 1)
                preResolve(shuffled, owner: "playlist.shuffle", context: .playlistShuffle, priority: .visibleTarget)
            } else {
                cancelPreResolution(owner: "playlist.shuffle")
                let regular = heads(uniqueQueue(tracks), limit: 1)
                preResolve(regular, owner: "playlist.regular", context: .playlist, priority: .visibleTarget)
            }
            return
        }
        let regular = heads(uniqueQueue(tracks), limit: 2)
        let shuffled = heads(predeterminedShuffleOrder(tracks, playlistID: playlistID), limit: 2)
        // The mode that is on gets the better rank; the other is still ready if the user flips Shuffle before pressing Play.
        let submissions = [
            (owner: "playlist.regular", context: PreResolutionContext.playlist, ids: regular),
            (owner: "playlist.shuffle", context: PreResolutionContext.playlistShuffle, ids: shuffled)
        ]
        for submission in isShuffleEnabled ? submissions.reversed() : submissions {
            preResolve(submission.ids, owner: submission.owner, context: submission.context, priority: .visibleTarget)
        }
    }

    /// Leaving the playlist, or a playback mode was chosen: the other mode's speculative requests are no longer relevant.
    func releasePlaylistPreResolution(keepingShuffle: Bool? = nil) {
        if keepingShuffle != true { cancelPreResolution(owner: "playlist.shuffle") }
        if keepingShuffle != false { cancelPreResolution(owner: "playlist.regular") }
    }

    func effectivePlaylistOrder(
        _ normalOrder: [Track],
        playlistID: PersistentIdentifier
    ) -> [Track] {
        let uniqueNormalOrder = uniqueQueue(normalOrder)
        guard isShuffleEnabled else {
            return uniqueNormalOrder
        }

        let normalIdentities = Set(uniqueNormalOrder.map { queueIdentity(for: $0) })
        if shuffledPlaylistID != playlistID, playlistShufflePlans[playlistID] != nil {
            shuffledPlaylistID = playlistID
            shuffledPlaylistOrder = predeterminedShuffleOrder(uniqueNormalOrder, playlistID: playlistID)
        }
        if shuffledPlaylistID == playlistID {
            let retainedOrder = shuffledPlaylistOrder.filter {
                normalIdentities.contains(queueIdentity(for: $0))
            }
            let retainedIdentities = Set(retainedOrder.map { queueIdentity(for: $0) })
            let additions = uniqueNormalOrder.filter {
                !retainedIdentities.contains(queueIdentity(for: $0))
            }
            shuffledPlaylistOrder = retainedOrder + additions.shuffled()
        } else {
            shuffledPlaylistID = playlistID
            shuffledPlaylistOrder = uniqueNormalOrder.shuffled()
            queueLog("shuffled order rebuilt count=\(shuffledPlaylistOrder.count)")
        }

        return shuffledPlaylistOrder
    }

    func hasActivePlaylistQueue(for playlistID: PersistentIdentifier) -> Bool {
        guard
            case let .playlist(activePlaylistID) = playbackOrigin,
            activePlaylistID == playlistID,
            let currentIndex,
            queue.indices.contains(currentIndex)
        else {
            return false
        }

        return currentPlayableTrack != nil
    }

    func nextTrack() {
        guard !isTrimPreviewActive else {
            return
        }

        advanceToNextTrack(reason: .manualNext)
    }

    func toggleShuffle() {
        isShuffleEnabled.toggle()
        appearanceSettings.shuffleEnabled = isShuffleEnabled

        guard
            playbackOrigin?.isList == true,
            let currentIndex,
            queue.indices.contains(currentIndex)
        else {
            shuffledPlaylistID = nil
            shuffledPlaylistOrder = []
            queueLog(isShuffleEnabled ? "shuffle enabled" : "shuffle disabled")
            return
        }

        let currentTrack = queue[currentIndex]
        // Play Next / Add to Queue songs are not in the playlist order; keep them next.
        let manualUpcoming = queueEntries[(currentIndex + 1)...].filter { $0.provenance == .manual }
        if isShuffleEnabled {
            let history = Array(queueEntries[queueEntries.startIndex...currentIndex])
            let consumedIdentities = Set(history.map { queueIdentity(for: $0.track) })
            let remainingTracks = playlistQueueInNormalOrder.filter {
                !consumedIdentities.contains(queueIdentity(for: $0))
            }
            queueEntries = history + manualUpcoming + automaticQueueEntries(remainingTracks.shuffled())
            self.currentIndex = history.count - 1
            if case let .playlist(playlistID) = playbackOrigin {
                shuffledPlaylistID = playlistID
                shuffledPlaylistOrder = queue
            }
            queueLog("shuffle enabled count=\(queue.count)")
            queueLog("shuffled order rebuilt")
        } else {
            queueEntries = automaticQueueEntries(playlistQueueInNormalOrder)
            if let restoredIndex = queue.firstIndex(where: { $0 === currentTrack })
                ?? queue.firstIndex(where: {
                    queueIdentity(for: $0) == queueIdentity(for: currentTrack)
                })
            {
                self.currentIndex = restoredIndex
            } else {
                queueEntries.append(
                    QueueEntry(track: currentTrack, provenance: .automatic)
                )
                self.currentIndex = queue.count - 1
            }
            queueEntries.insert(contentsOf: manualUpcoming, at: (self.currentIndex ?? 0) + 1)
            shuffledPlaylistID = nil
            shuffledPlaylistOrder = []
            queueLog("shuffle disabled")
        }

        refreshQueuePredictionsAfterMutation()
    }

    func toggleRepeatMode() {
        let wasRepeatingOne = repeatMode == .one
        switch repeatMode {
        case .off:
            repeatMode = .playlist
        case .playlist:
            repeatMode = .one
        case .one:
            repeatMode = .off
        }
        appearanceSettings.repeatMode = repeatMode.rawValue
        queueLog("repeatMode=\(repeatMode.rawValue)")

        // Entering or leaving Repeat One changes what comes next everywhere; Repeat Playlist only within a playlist.
        if playbackOrigin?.isList != true, !wasRepeatingOne, repeatMode != .one { return }
        refreshQueuePredictionsAfterMutation()
    }

    // MARK: - User-manageable queue

    private var upcomingQueueEntries: [QueueEntry] {
        guard let currentIndex, queueEntries.indices.contains(currentIndex) else {
            return []
        }
        let nextIndex = currentIndex + 1
        guard nextIndex < queueEntries.endIndex else {
            return []
        }
        return Array(queueEntries[nextIndex...])
    }

    private func automaticQueueEntries(_ tracks: [Track]) -> [QueueEntry] {
        tracks.map { QueueEntry(track: $0, provenance: .automatic) }
    }

    /// Insert `track` as the very next item after the currently playing track.
    func playNext(_ track: Track) {
        guard currentPlayableTrack != nil else {
            return
        }

        let insertionIndex: Int
        if let currentIndex, queue.indices.contains(currentIndex) {
            insertionIndex = currentIndex + 1
        } else {
            return
        }

        queueEntries.insert(
            QueueEntry(track: track, provenance: .manual),
            at: insertionIndex
        )
        queueLog("playNext count=\(manualQueueCount) total=\(queue.count)")
        refreshQueuePredictionsAfterMutation()
    }

    /// Append `track` after the last upcoming manual occurrence. If there are no
    /// manual items, insert it immediately after the current track.
    func addToQueue(_ track: Track) {
        guard currentPlayableTrack != nil else {
            return
        }

        let insertionIndex: Int
        if let currentIndex, queue.indices.contains(currentIndex) {
            let upcomingIndices = queueEntries.indices.dropFirst(currentIndex + 1)
            insertionIndex = upcomingIndices.last(where: {
                queueEntries[$0].provenance == .manual
            }).map { $0 + 1 } ?? (currentIndex + 1)
        } else {
            return
        }

        let safeIndex = min(insertionIndex, queue.endIndex)
        queueEntries.insert(
            QueueEntry(track: track, provenance: .manual),
            at: safeIndex
        )
        queueLog("addToQueue count=\(manualQueueCount) total=\(queue.count)")
        refreshQueuePredictionsAfterMutation()
    }

    /// Build a transient Track from a PlayableTrack (for Search-result queue actions).
    func makeTransientTrack(from playableTrack: PlayableTrack) -> Track {
        var components = URLComponents(string: "https://www.youtube.com/watch")!
        components.queryItems = [URLQueryItem(name: "v", value: playableTrack.youtubeVideoID)]
        return Track(
            title: playableTrack.sourceTitle,
            youtubeURL: components.url!,
            youtubeVideoID: playableTrack.youtubeVideoID,
            channelTitle: playableTrack.sourceChannel,
            thumbnailURL: playableTrack.thumbnailURL,
            duration: playableTrack.duration,
            metadataLastRefreshed: .now,
            playbackStartTime: playableTrack.playbackStartTime,
            playbackEndTime: playableTrack.playbackEndTime
        )
    }

    /// Jump to an item in the upcoming queue by its index within the upcoming slice.
    /// `upcomingIndex` is 0-based relative to the track *after* the current one.
    func jumpToQueueItem(upcomingIndex: Int) {
        guard
            let currentIndex,
            queue.indices.contains(currentIndex)
        else {
            return
        }

        let absoluteIndex = currentIndex + 1 + upcomingIndex
        guard queue.indices.contains(absoluteIndex) else {
            return
        }

        let requestedAt = currentTime
        let track = queue[absoluteIndex]
        let videoID = track.youtubeVideoID.trimmingCharacters(in: .whitespacesAndNewlines)
        log("Queue jump requested for \(videoID)")
        cancelUpcomingPreResolutionObservation()
        self.currentIndex = absoluteIndex
#if os(iOS)
        updateRemoteQueueCommands()
#endif
        startCurrentQueueTrack(requestStartedAt: requestedAt)
    }

    /// Remove an upcoming item by its 0-based index in the upcoming slice.
    func removeFromQueue(upcomingIndex: Int) {
        guard
            let currentIndex,
            queue.indices.contains(currentIndex)
        else {
            return
        }

        let absoluteIndex = currentIndex + 1 + upcomingIndex
        guard queue.indices.contains(absoluteIndex) else {
            return
        }

        queueEntries.remove(at: absoluteIndex)
        queueLog("removeFromQueue upcomingIndex=\(upcomingIndex) manualCount=\(manualQueueCount) total=\(queue.count)")
        refreshQueuePredictionsAfterMutation()
    }

    /// Reorder items within the upcoming queue. Indices are 0-based within the upcoming slice.
    func moveQueue(from source: IndexSet, to destination: Int) {
        guard
            let currentIndex,
            queue.indices.contains(currentIndex)
        else {
            return
        }

        guard currentIndex + 1 < queue.endIndex else {
            return
        }

        var upcomingSlice = Array(queueEntries[(currentIndex + 1)...])

        guard destination >= 0, destination <= upcomingSlice.count else {
            return
        }

        let validSource = source.filter { upcomingSlice.indices.contains($0) }
        guard !validSource.isEmpty else {
            return
        }

        // Manual reorder: collect moved elements, remove them, then insert at destination.
        let movedElements = validSource.map { upcomingSlice[$0] }
        var remaining = upcomingSlice.indices
            .filter { !validSource.contains($0) }
            .map { upcomingSlice[$0] }

        // Adjust destination for removed elements before it
        let removedBeforeDestination = validSource.filter { $0 < destination }.count
        let insertAt = max(0, min(destination - removedBeforeDestination, remaining.count))
        remaining.insert(contentsOf: movedElements, at: insertAt)
        upcomingSlice = remaining

        queueEntries = Array(queueEntries[...currentIndex]) + upcomingSlice

        queueLog("moveQueue manualCount=\(manualQueueCount) total=\(queue.count)")
        refreshQueuePredictionsAfterMutation()
    }

    /// The tracks currently upcoming (everything after the current track).
    /// A place in the queue. The same song may wait there twice, so its identity is the place, not the song.
    struct UpcomingSong: Identifiable {
        let id: UUID
        let track: Track
    }

    var upcomingSongs: [UpcomingSong] {
        guard let currentIndex, queue.indices.contains(currentIndex) else {
            return []
        }
        let nextIdx = currentIndex + 1
        guard nextIdx < queue.endIndex else {
            return []
        }
        return queueEntries[nextIdx...].map { UpcomingSong(id: $0.id, track: $0.track) }
    }

    var upcomingQueueTracks: [Track] { upcomingSongs.map(\.track) }

    var currentRecommendationIdentity: SongIdentity? {
        guard
            playbackOrigin == .recommendations,
            let videoID = currentPlayableTrack?.youtubeVideoID
                .trimmingCharacters(in: .whitespacesAndNewlines)
        else {
            return nil
        }
        return recommendationTransportMetadata[videoID]?.canonicalIdentity
    }

    func recommendationIdentity(for track: Track) -> SongIdentity? {
        let videoID = normalizedVideoID(track.youtubeVideoID)
        return recommendationTransportMetadata[videoID]?.canonicalIdentity
    }

    // Faults, interruptions and rapid tapping keep a skip from counting as dislike, in
    // both history and Radio's live steering.
    private func noteSignalHygiene(_ flag: ListeningHistorySignalHygiene) {
        guard let activeRequestID else { return }
        listeningHistoryRecorder?.noteSignalHygiene(flag, requestID: activeRequestID)
    }

    /// Turns a finished Radio play into a steering signal. Only clean, genuine outcomes
    /// count: anything affected by a fault, interruption or rapid tapping is ignored.
    private func steerRadio(afterPlay play: ListeningHistoryRecorder.FinalizedPlay) {
        guard
            play.source == .recommendations,
            play.signalHygiene.subtracting(.excludedFromLearning).isEmpty,
            recommendationRadioSession != nil
        else { return }
        let listened = play.listenedDuration
        let ratio = play.authoritativeDuration.flatMap { $0 > 0 ? listened / $0 : nil }
        let outcome: RecommendationSessionSteering.Outcome?
        if play.outcome == .manualNext {
            if listened < 3 {
                outcome = nil
            } else if listened < 20 || (ratio ?? 1) < 0.12 {
                outcome = .genuineEarlySkip
            } else if (ratio ?? 1) < 0.45 {
                outcome = .softSkip
            } else if (ratio ?? 0) < 0.80 {
                outcome = .meaningfulListen
            } else {
                outcome = .strongListen
            }
        } else {
            outcome = (ratio ?? 0) >= 0.80 || play.outcome == .naturalCompletion ? .strongListen : .meaningfulListen
        }
        guard let outcome else { return }
        applyRadioSteering(outcome, for: play.identity)
    }

    /// The same clean outcome that steers this session also teaches the long-term taste, locally.
    private func learnTaste(_ outcome: RecommendationSessionSteering.Outcome, for identity: SongIdentity) {
        // Only explicit reactions are recorded live; plays and skips reach the profile from the
        // listening history, which is rebuilt off the main actor.
        guard RecommendationHybridMode.current == .hybrid, outcome == .moreLikeThis || outcome == .lessLikeThis else { return }
        guard recommendationRadioSession?.station?.tuning.learnFromStation != false else { return }
        Task(priority: .utility) {
            await RecommendationTasteStore.shared.record(outcome, artist: identity.artist)
        }
    }

    private func applyRadioSteering(_ outcome: RecommendationSessionSteering.Outcome, for identity: SongIdentity) {
        guard recommendationRadioSession?.recordSteering(outcome, for: identity) == true else { return }
        microRefreshRadioQueue()
    }

    /// After two clear early skips: drop queued automatic songs that now look wrong and let
    /// the re-ranked reservoir refill them. The song prepared to play next stays untouched.
    private func microRefreshRadioQueue() {
        guard
            RecommendationResourcePolicy.current.allowsMicroRefresh,
            let session = recommendationRadioSession
        else { return }
        recommendationRadioSession?.acknowledgeMicroRefresh()
        removeUpcomingAutomaticRecommendations(preservingNext: true) {
            session.steeringAdjustment(for: $0) <= -0.15
        }
    }

    func recordRecommendationFeedback(
        _ action: RecommendationFeedbackAction,
        for identity: SongIdentity
    ) {
        recommendationFeedbackStore.record(action, identity: identity)

        switch action {
        case .moreLikeThis:
            learnTaste(.moreLikeThis, for: identity)
            applyRadioSteering(.moreLikeThis, for: identity)
        case .lessLikeThis:
            learnTaste(.lessLikeThis, for: identity)
            applyRadioSteering(.lessLikeThis, for: identity)
            removeUpcomingAutomaticRecommendations { $0 == identity }
        case .dontRecommendArtist:
            learnTaste(.lessLikeThis, for: identity)
            let feedback = recommendationFeedbackStore.snapshot
            removeUpcomingAutomaticRecommendations { feedback.isArtistExcluded($0.artist) }
        }
    }

    func previousTrack() {
        guard !isTrimPreviewActive else {
            return
        }

        guard
            let currentIndex,
            let previousIndex = previousQueueIndex(before: currentIndex)
        else {
            return
        }

        let requestedAt = currentTime
        let videoID = queue[previousIndex].youtubeVideoID
            .trimmingCharacters(in: .whitespacesAndNewlines)
        log("Previous requested for \(videoID)")
        cancelUpcomingPreResolutionObservation()
        self.currentIndex = previousIndex
#if os(iOS)
        updateRemoteQueueCommands()
#endif
        startCurrentQueueTrack(requestStartedAt: requestedAt)
    }

    private func advanceToNextTrack(reason: PlaybackAdvanceReason) {
        advanceLog("advanceToNextTrack(reason: \(reason.logLabel)) requested, currentIndex=\(String(describing: currentIndex)), queueCount=\(queue.count), manualQueueCount=\(manualQueueCount)")
        guard
            let currentIndex,
            let nextIndex = nextQueueIndex(after: currentIndex)
        else {
            advanceLog("advanceToNextTrack aborted: currentIndex=\(String(describing: currentIndex)), nextQueueIndex=\(String(describing: currentIndex.flatMap { nextQueueIndex(after: $0) }))")
            return
        }

        let requestedAt = currentTime
        let nextTrack = queue[nextIndex]
        let videoID = nextTrack.youtubeVideoID.trimmingCharacters(in: .whitespacesAndNewlines)
        if nextIndex == queue.startIndex, currentIndex == queue.index(before: queue.endIndex) {
            queueLog("wrapped to start")
        }
        log("\(reason.logLabel) advance requested for \(videoID)")

        let preparedPlayback = takePreparedNextPlayback(
            queueIndex: nextIndex,
            track: nextTrack,
            videoID: videoID
        )
        cancelUpcomingPreResolutionObservation()
        advanceLog("advancing from index=\(currentIndex) to index=\(nextIndex) (\(videoID)), preparedPlayback=\(preparedPlayback != nil)")
        self.currentIndex = nextIndex
        queueLog("manualQueueCount remaining=\(manualQueueCount)")
        pendingListeningHistoryOutcome = reason.historyOutcome
        if reason == .manualNext {
            // Three or more Next taps within twelve seconds is browsing, not rejecting.
            let now = Date()
            recentManualNextTimes = recentManualNextTimes.filter { now.timeIntervalSince($0) < 12 } + [now]
            if recentManualNextTimes.count >= 3 {
                noteSignalHygiene(.wasRapidNavigationBurst)
            }
        }
#if os(iOS)
        updateRemoteQueueCommands()
#endif
        startCurrentQueueTrack(
            preparedPlayback: preparedPlayback,
            requestStartedAt: requestedAt
        )
        unattendedRequestID = reason == .naturalCompletion ? activeRequestID : nil
    }

    private func nextQueueIndex(after index: Int) -> Int? {
        guard queue.indices.contains(index) else {
            return nil
        }

        let nextIndex = index + 1
        if queue.indices.contains(nextIndex) {
            return nextIndex
        }

        guard
            repeatMode == .playlist,
            playbackOrigin?.isList == true,
            !queue.isEmpty
        else {
            return nil
        }

        return queue.startIndex
    }

    /// What plays when the song at `index` ends by itself: that song again while it repeats.
    private func followingQueueIndex(after index: Int) -> Int? {
        repeatMode == .one && queue.indices.contains(index) ? index : nextQueueIndex(after: index)
    }

    private func previousQueueIndex(before index: Int) -> Int? {
        guard queue.indices.contains(index) else {
            return nil
        }

        if index > queue.startIndex {
            return index - 1
        }

        guard
            repeatMode == .playlist,
            playbackOrigin?.isList == true,
            !queue.isEmpty
        else {
            return nil
        }

        return queue.index(before: queue.endIndex)
    }

    private func upcomingQueueIndices(after index: Int, limit: Int) -> [Int] {
        guard limit > 0, queue.indices.contains(index) else {
            return []
        }

        var indices: [Int] = []
        var visitedIndices: Set<Int> = [index]
        var cursor = index

        while indices.count < limit {
            guard
                let nextIndex = nextQueueIndex(after: cursor),
                visitedIndices.insert(nextIndex).inserted
            else {
                break
            }

            indices.append(nextIndex)
            cursor = nextIndex
        }

        return indices
    }

    private func uniquePlaylistQueue(
        _ orderedQueue: [Track],
        prioritizing selectedTrack: Track
    ) -> [Track] {
        let selectedIdentity = queueIdentity(for: selectedTrack)
        var seenIdentities: Set<QueueTrackIdentity> = []
        var uniqueTracks: [Track] = []

        for track in orderedQueue {
            let identity = queueIdentity(for: track)
            guard seenIdentities.insert(identity).inserted else {
                continue
            }

            uniqueTracks.append(identity == selectedIdentity ? selectedTrack : track)
        }

        if seenIdentities.insert(selectedIdentity).inserted {
            uniqueTracks.append(selectedTrack)
        }

        return uniqueTracks
    }

    private func uniqueQueue(_ orderedQueue: [Track]) -> [Track] {
        var seenIdentities: Set<QueueTrackIdentity> = []
        return orderedQueue.filter {
            seenIdentities.insert(queueIdentity(for: $0)).inserted
        }
    }

    private func queueStartingWithSelectedTrack(
        _ selectedTrack: Track,
        in stableOrder: [Track]
    ) -> [Track] {
        let selectedIdentity = queueIdentity(for: selectedTrack)
        let remainingTracks = stableOrder.filter {
            queueIdentity(for: $0) != selectedIdentity
        }
        return [selectedTrack] + remainingTracks
    }

    private func queueIdentity(for track: Track) -> QueueTrackIdentity {
        let videoID = normalizedVideoID(track.youtubeVideoID)
        if !videoID.isEmpty {
            return .videoID(videoID)
        }

        return .object(ObjectIdentifier(track))
    }

    private func refreshQueuePredictionsAfterMutation() {
        cancelUpcomingPreResolutionObservation()
#if os(iOS)
        updateRemoteQueueCommands()
#endif

        switch state {
        case .playing, .paused, .loading:
            beginPreResolvingNextTrack()
        case .idle, .resolving, .failed:
            break
        }
    }

    private func startCurrentQueueTrack(
        preparedPlayback: PreparedNextPlayback? = nil,
        requestStartedAt: TimeInterval? = nil,
        resumeAt: TimeInterval? = nil
    ) {
        guard let currentIndex, queue.indices.contains(currentIndex) else {
            stop()
            return
        }

        let track = queue[currentIndex]
        startPlaybackContext(
            PlayableTrack(track: track),
            persistentTrack: track,
            preparedPlayback: preparedPlayback,
            requestStartedAt: requestStartedAt,
            resumeAt: resumeAt
        )
    }

    private func startPlaybackContext(
        _ playableTrack: PlayableTrack,
        persistentTrack: Track?,
        preparedPlayback: PreparedNextPlayback? = nil,
        requestStartedAt: TimeInterval? = nil,
        resumeAt: TimeInterval? = nil
    ) {
        endRadioContinuationWait()
        invalidateCurrentRequest()
        clearPlayer()
        resumePosition = resumeAt
        retriedPlaybackRequestID = nil
        recoveryAttempt = nil

        let requestID = UUID()
        let requestStartedAt = requestStartedAt ?? currentTime
        let videoID = playableTrack.youtubeVideoID
            .trimmingCharacters(in: .whitespacesAndNewlines)

        activeRequestID = requestID
        activeRequestStartedAt = requestStartedAt
#if DEBUG
        playbackTrace = PlaybackTrace(
            requestID: requestID,
            videoID: videoID,
            startedAt: requestStartedAt
        )
        playbackDiagnostic("request.start origin=\(String(describing: playbackOrigin))", requestID: requestID)
#endif
        completedPlaybackRequestID = nil
        currentTrack = persistentTrack
        currentPlayableTrack = playableTrack
        lifecycleLog("startPlaybackContext videoID=\(videoID) title=\"\(playableTrack.title)\" origin=\(String(describing: playbackOrigin)) duration=\(playableTrack.duration.map { "\($0)s" } ?? "nil") requestID=\(requestID)")
#if os(iOS)
        if !isTrimPreviewActive {
            publishNowPlaying(playableTrack, requestID: requestID)
        }
#endif

        hydrateTrackDurationIfNeeded(
            for: persistentTrack,
            playableTrack: playableTrack,
            requestID: requestID
        )

        guard !videoID.isEmpty else {
            if let preparedPlayback {
                discard(preparedPlayback)
            }
            startupMetrics = nil
            if let persistentTrack, let song = persistentTrack.catalogSong {
                findVideo(of: song, for: persistentTrack, requestID: requestID, requestStartedAt: requestStartedAt, resumeAt: resumeAt)
                return
            }
            state = .failed("It has no YouTube link. Delete it and save it again from Search.")
#if os(iOS)
            clearNowPlaying()
#endif
            return
        }

        var preparedPlayback = preparedPlayback
        if let prepared = preparedPlayback {
            let routeMismatch: String? = {
                guard let currentRoute = activeNetworkRoute,
                      currentRoute != .unavailable,
                      prepared.route != currentRoute
                else { return nil }
                return "route-mismatch(\(prepared.route.rawValue)->\(currentRoute.rawValue))"
            }()
            let rejectionReason = SignedStreamURLPolicy.rejection(
                resolvedAt: prepared.resolvedAt,
                expiresAt: prepared.expiresAt
            )?.rawValue ?? routeMismatch
            if let rejectionReason {
                recoveryLog("prepared item discarded videoID=\(videoID) reason=\(rejectionReason)")
                if resolvedStreamCache[videoID]?.url == prepared.streamURL {
                    removeCachedStream(for: videoID)
                }
                discard(prepared)
                preparedPlayback = nil
            }
        }

        if
            let preparedPlayback,
            preparedPlayback.queueIndex == currentIndex,
            // A song played from Search has no track of its own; its queue entry stands in for it.
            persistentTrack == nil || preparedPlayback.track === persistentTrack,
            preparedPlayback.videoID == videoID
        {
#if DEBUG
            playbackDiagnosticURLAvailable(
                preparedPlayback.streamURL,
                videoID: videoID,
                requestID: requestID,
                source: preparedPlayback.readyAt == nil ? "prepared-item-pending" : "prepared-item-prerolled"
            )
            playbackDiagnostic(
                "prepared.handoff prepID=\(preparedPlayback.preparationID) itemStatus=\(preparedPlayback.item.status.rawValue) "
                    + "prepAge=\(String(format: "%.3f", currentTime - preparedPlayback.preparationStartedAt))s "
                    + "readyAge=\(preparedPlayback.readyAt.map { String(format: "%.3f", currentTime - $0) } ?? "none")s",
                requestID: requestID
            )
#endif
            let wasFullyPrepared = preparedPlayback.readyAt != nil
            startupMetrics = StartupMetrics(
                videoID: videoID,
                streamSource: wasFullyPrepared
                    ? "Prepared next item"
                    : "Cached URL, item preparation in progress"
            )
            state = .loading

            if wasFullyPrepared {
                log("Using prepared item for \(videoID)")
            } else {
                log("Using cached URL but unprepared item for \(videoID)")
            }

            startPlayback(
                with: preparedPlayback.item,
                player: preparedPlayback.player,
                videoID: videoID,
                requestID: requestID,
                requestStartedAt: requestStartedAt,
                playerPreparationStartedAt: requestStartedAt,
                usedCachedStream: true,
                playbackRange: preparedPlayback.playbackRange,
                playbackStartTime: preparedPlayback.playbackRange.startTime
            )
            return
        }

        if let preparedPlayback {
            discard(preparedPlayback)
        }

        if let cachedStream = reusableCachedStream(for: videoID) {
            let cachedURL = cachedStream.url
#if DEBUG
            playbackDiagnosticURLAvailable(
                cachedURL,
                videoID: videoID,
                requestID: requestID,
                source: "in-memory-cache"
            )
#endif
            markStreamAsNonSpeculative(videoID)
            preResolver.promote(videoID)
            startupMetrics = StartupMetrics(
                videoID: videoID,
                streamSource: "In-memory cache"
            )
            state = .loading
            log("Cache hit for \(videoID); skipping YouTubeKit resolution")
            log("Using cached URL but unprepared item for \(videoID)")
            logSelectedStream(
                videoID: videoID,
                diagnostics: cachedStream.diagnostics,
                source: .memoryCache
            )
            startPlayback(
                with: cachedURL,
                videoID: videoID,
                requestID: requestID,
                requestStartedAt: requestStartedAt,
                playerPreparationStartedAt: currentTime,
                usedCachedStream: true
            )
        } else {
            let isJoiningInFlightResolution = inFlightResolutions[videoID] != nil
            if isJoiningInFlightResolution { markStreamAsNonSpeculative(videoID); preResolver.promote(videoID) }
            startupMetrics = StartupMetrics(
                videoID: videoID,
                streamSource: isJoiningInFlightResolution
                    ? "In-flight pre-resolution"
                    : "Fresh YouTubeKit resolution"
            )
            if isJoiningInFlightResolution {
                log("Joining in-flight resolution for \(videoID)")
            } else {
                log("Using normal foreground extraction for \(videoID)")
            }
            resolveAndStartPlayback(
                videoID: videoID,
                requestID: requestID,
                requestStartedAt: requestStartedAt,
                isJoiningInFlightResolution: isJoiningInFlightResolution
            )
        }
    }

    func pause() {
#if DEBUG
        if let activeRequestID {
            playbackDiagnosticSnapshot("userPause", requestID: activeRequestID, item: player?.currentItem, player: player)
        }
#endif
        activeInterruptionContext = nil
        cancelPendingCompletionFallbacks(reason: "user paused")

        if isTrimPreviewActive {
            pauseActiveTrimPreview()
            return
        }

        guard case .playing = state else {
            return
        }

        finishActiveListeningPeriod()
        player?.pause()
        state = .paused
#if os(iOS)
        synchronizeNowPlayingPlaybackState()
#endif
    }

    var currentPlaybackTime: TimeInterval? {
        let time = player?.currentTime().seconds
        guard let time, time.isFinite, time >= 0 else {
            return nil
        }

        return time
    }

    var currentEffectivePlaybackDuration: TimeInterval? {
        let playbackRange = effectivePlaybackRange(for: currentPlayableTrack)
        guard let endTime = playbackRange.endTime else {
            return nil
        }

        return validDuration(endTime - playbackRange.startTime)
    }

    var currentPlaybackProgressTime: TimeInterval? {
        guard
            let currentPlaybackTime,
            let currentEffectivePlaybackDuration
        else {
            return nil
        }

        let playbackRange = effectivePlaybackRange(for: currentPlayableTrack)
        return min(
            max(0, currentPlaybackTime - playbackRange.startTime),
            currentEffectivePlaybackDuration
        )
    }

    func seek(toPlaybackProgressTime time: TimeInterval) {
        guard time.isFinite else {
            return
        }
        RecommendationPlaybackActivity.begin(.seeking)

        let playbackRange = effectivePlaybackRange(for: currentPlayableTrack)
        seek(to: playbackRange.startTime + time)
    }

    /// Builds a normalized lyrics lookup request for the currently active track, reusing existing metadata and ISRC.
    var currentLyricsLookupRequest: LyricsLookupRequest? {
        guard let playable = currentPlayableTrack else { return nil }
        return LyricsLookupRequest(playable: playable, track: currentTrack)
    }

    /// Seeks playback directly to a tapped lyric line using the inverse SponsorBlock + manual-offset mapping,
    /// clamped safely to any user-trimmed playback window.
    func seek(toLyricLine line: LyricsLine) {
        guard let targetVideoTime = lyricsController.videoSeekTime(for: line),
              targetVideoTime.isFinite else { return }
        RecommendationPlaybackActivity.begin(.seeking)
        let range = effectivePlaybackRange(for: currentPlayableTrack)
        var clamped = max(range.startTime, targetVideoTime)
        if let endTime = range.endTime {
            clamped = min(clamped, max(range.startTime, endTime - 0.1))
        }
        seek(to: clamped)
    }

    func beginTrimPreview(
        _ track: Track,
        startTime: TimeInterval,
        endTime: TimeInterval,
        previewTime: TimeInterval
    ) {
        guard let playbackRange = validatedPlaybackRange(
            startTime: startTime,
            endTime: endTime,
            authoritativeDuration: track.duration
        ) else {
            return
        }

        if isTrimPreviewActive {
            guard trimPreviewRange?.track === track else {
                return
            }

            updateTrimPreviewRange(
                for: track,
                startTime: startTime,
                endTime: endTime
            )
            seekTrimPreview(for: track, to: previewTime)
            resumeTrimPreview(for: track)
            return
        }

        let suspendedContext = SuspendedPlaybackContext(
            currentTrack: currentTrack,
            currentPlayableTrack: currentPlayableTrack
        )
        if case .playing = state {
            pause()
        } else {
            finishActiveListeningPeriod()
            player?.pause()
        }

        cancelUpcomingPreResolutionObservation()
        pauseSpeculativeWarmupsForPlayback(
            requestedVideoID: normalizedVideoID(track.youtubeVideoID)
        )

        suspendedPlaybackContext = suspendedContext
        isTrimPreviewActive = true
#if os(iOS)
        updateRemoteQueueCommands()
#endif
        trimPreviewRange = (track, playbackRange)
        let clampedPreviewTime = clampedPlaybackTime(previewTime, to: playbackRange)
        trimPreviewTime = clampedPreviewTime
        pendingTrimPreviewStartTime = (track, clampedPreviewTime)
        startPlaybackContext(
            PlayableTrack(track: track),
            persistentTrack: track
        )
    }

    func updateTrimPreviewRange(
        for track: Track,
        startTime: TimeInterval,
        endTime: TimeInterval
    ) {
        guard
            isTrimPreviewActive,
            trimPreviewRange?.track === track,
            let playbackRange = validatedPlaybackRange(
                startTime: startTime,
                endTime: endTime,
                authoritativeDuration: track.duration
            )
        else {
            return
        }

        trimPreviewRange = (track, playbackRange)
        updateActivePlaybackRange(playbackRange)
    }

    func endTrimPreview(for track: Track) {
        guard
            isTrimPreviewActive,
            trimPreviewRange?.track === track
        else {
            return
        }

        let suspendedContext = suspendedPlaybackContext
        invalidateCurrentRequest()
        clearPlayer()

        isTrimPreviewActive = false
        trimPreviewTime = nil
        trimPreviewRange = nil
        pendingTrimPreviewStartTime = nil
        suspendedPlaybackContext = nil
        startupMetrics = nil
        resumePosition = nil

        currentTrack = suspendedContext?.currentTrack
        if suspendedContext?.currentTrack === track {
            currentPlayableTrack = PlayableTrack(track: track)
        } else {
            currentPlayableTrack = suspendedContext?.currentPlayableTrack
        }
        state = currentPlayableTrack == nil ? .idle : .paused

#if os(iOS)
        updateRemoteQueueCommands()
        if currentPlayableTrack == nil {
            clearNowPlaying()
        } else {
            synchronizeNowPlayingPlaybackState()
        }
#endif

        try? AVAudioSession.sharedInstance().setActive(false)
    }

    func isTrimPreviewing(_ track: Track) -> Bool {
        isTrimPreviewActive && trimPreviewRange?.track === track
    }

    func pauseTrimPreview(for track: Track) {
        guard isTrimPreviewing(track) else {
            return
        }

        pauseActiveTrimPreview()
    }

    func resumeTrimPreview(for track: Track) {
        guard
            isTrimPreviewing(track),
            case .paused = state,
            let player,
            let requestID = activeRequestID,
            let playbackRange = trimPreviewRange?.range
        else {
            return
        }

        state = .loading
        let currentTime = trimPreviewTime ?? player.currentTime().seconds
        if
            let endTime = playbackRange.endTime,
            currentTime.isFinite,
            currentTime >= endTime - 0.05
        {
            trimPreviewTime = playbackRange.startTime
            beginPlayback(
                player,
                at: playbackRange.startTime,
                requestID: requestID
            )
        } else {
            player.play()
        }
    }

    func seekTrimPreview(for track: Track, to time: TimeInterval) {
        guard
            time.isFinite,
            isTrimPreviewing(track),
            let player,
            let requestID = activeRequestID,
            let playbackRange = trimPreviewRange?.range
        else {
            return
        }

        let targetTime = clampedPlaybackTime(time, to: playbackRange)
        trimPreviewTime = targetTime

        Task { [weak self] in
            guard let self else {
                return
            }

            let finished = await seekPlayer(player, to: targetTime)
            guard
                finished,
                isActive(requestID),
                self.player === player,
                isTrimPreviewActive
            else {
                return
            }

            trimPreviewTime = targetTime
        }
    }

    func resume() {
        activeInterruptionContext = nil
        cancelPendingCompletionFallbacks(reason: "resumed")

        if isTrimPreviewActive {
            guard let track = trimPreviewRange?.track else {
                return
            }
            resumeTrimPreview(for: track)
            return
        }

        guard case .paused = state else {
            return
        }

        guard let player else {
            restartCurrentPlayback()
            return
        }

        state = .loading
#if DEBUG
        if let activeRequestID {
            playbackDiagnosticSnapshot("userResume", requestID: activeRequestID, item: player.currentItem, player: player)
        }
#endif
        player.play()
#if os(iOS)
        synchronizeNowPlayingPlaybackState()
#endif
    }

    /// The one action behind the mini player and Now Playing primary button.
    func togglePlayback() {
        switch state {
        case .playing:
            pause()
        case .paused:
            resume()
        case .resolving, .loading:
            cancelStartup()
        case .failed:
            restartCurrentPlayback()
        case .idle:
            break
        }
    }

    private func cancelStartup() {
        if isTrimPreviewActive {
            endActiveTrimPreviewIfNeeded()
            return
        }

        abandonCurrentAttempt()
        // Paused with no player: resume() restarts this same queue entry.
        state = .paused
#if os(iOS)
        synchronizeNowPlayingPlaybackState()
#endif
    }

    /// Ends the attempt but keeps the track, queue, trim range and origin. The
    /// stream URL and extraction are dropped so a retry cannot reuse a bad one.
    private func abandonCurrentAttempt() {
        let videoID = normalizedVideoID(currentPlayableTrack?.youtubeVideoID ?? "")
        inFlightResolutions.removeValue(forKey: videoID)?.task.cancel()
        removeCachedStream(for: videoID)
        cancelUpcomingPreResolutionObservation()
        rememberPlaybackPosition()
        invalidateCurrentRequest()
        clearPlayer()
    }

    // Driven by `state`, so no path into resolving or loading can skip it.
    private func updateStartupDeadline() {
        switch state {
        case .resolving, .loading:
            guard startupDeadlineTask == nil, let requestID = activeRequestID else { return }
#if DEBUG
            let limit = testStartupDeadline ?? Self.startupDeadline
#else
            let limit = Self.startupDeadline
#endif
            startupDeadlineTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(limit))
                guard !Task.isCancelled else { return }
                self?.expireStartup(requestID: requestID)
            }
        case .idle, .playing, .paused, .failed:
            startupDeadlineTask?.cancel()
            startupDeadlineTask = nil
        }
    }

    private func expireStartup(requestID: UUID) {
        guard isActive(requestID), state == .resolving || state == .loading else { return }
        // A missed KVO callback must not tear down audible playback.
        if player?.timeControlStatus == .playing {
            state = .playing
            return
        }

        recoveryLog("startup deadline expired requestID=\(requestID)")
#if DEBUG
        playbackDiagnosticSnapshot("startupDeadline", requestID: requestID, item: player?.currentItem, player: player)
#endif
        abandonCurrentAttempt()
        state = .failed("It took too long to start. Check your connection, then try again.")
#if os(iOS)
        synchronizeNowPlayingPlaybackState()
#endif
    }

    func seek(to time: TimeInterval) {
        RecommendationPlaybackActivity.begin(.seeking)
        cancelPendingCompletionFallbacks(reason: "user sought")
        guard
            time.isFinite,
            let player,
            let requestID = activeRequestID,
            let currentPlayableTrack
        else {
            return
        }

        let playbackRange = effectivePlaybackRange(for: currentPlayableTrack)
        let targetTime = clampedPlaybackTime(time, to: playbackRange)
#if DEBUG
        playbackDiagnostic("userSeek.begin target=\(targetTime)s from=\(player.currentTime().seconds)s", requestID: requestID)
        playbackDiagnosticSnapshot("beforeUserSeek", requestID: requestID, item: player.currentItem, player: player)
#endif

        finishActiveListeningPeriod()
        if midTrackStallTask != nil, let item = player.currentItem {
            midTrackStallTask?.cancel()
            midTrackStallTask = nil
            startStallMonitor(for: item, requestID: requestID)
        }

        Task { [weak self] in
            guard let self else {
                return
            }

            let finished = await seekPlayer(player, to: targetTime)
#if DEBUG
            playbackDiagnostic("userSeek.end target=\(targetTime)s finished=\(finished) position=\(player.currentTime().seconds)s", requestID: requestID)
            playbackDiagnosticSnapshot("afterUserSeek", requestID: requestID, item: player.currentItem, player: player)
#endif
            guard
                finished,
                isActive(requestID),
                self.player === player
            else {
                return
            }

            if player.timeControlStatus == .playing {
                beginActiveListeningPeriod(for: player, requestID: requestID)
            }
#if os(iOS)
            synchronizeNowPlayingPlaybackState()
#endif
        }
    }

    func stop() {
        activeInterruptionContext = nil
        cancelPendingCompletionFallbacks(reason: "playback stopped")
        completedPlaybackRequestID = nil
        temporaryValidatedUIDuration = nil
        lifecycleLog("stop called: currentIndex=\(String(describing: currentIndex)), queueCount=\(queue.count), origin=\(String(describing: playbackOrigin))")
        if isTrimPreviewActive {
            endActiveTrimPreviewIfNeeded()
            return
        }

        endRadioContinuationWait()
        cancelUpcomingPreResolutionObservation()
        endRecommendationSession(reason: "playback stopped")
        invalidateCurrentRequest()
        clearPlayer()
        queueEntries = []
        currentIndex = nil
        playlistQueueInNormalOrder = []
        currentTrack = nil
        currentPlayableTrack = nil
        playbackOrigin = nil
        state = .idle
#if os(iOS)
        updateRemoteQueueCommands()
        clearNowPlaying()
#endif

        try? AVAudioSession.sharedInstance().setActive(false)
    }

    func isCurrentTrack(_ track: Track) -> Bool {
        currentTrack === track
    }

    func isCurrentPlayable(_ youtubeVideoID: String) -> Bool {
        currentPlayableTrack?.youtubeVideoID == youtubeVideoID
    }

    func isPlaying(from origin: PlaybackOrigin) -> Bool { playbackOrigin == origin }

    /// A song from an artist's page has no video until it is heard. Once found it starts like any other.
    private func findVideo(of song: CatalogSong, for track: Track, requestID: UUID, requestStartedAt: TimeInterval, resumeAt: TimeInterval?) {
        state = .resolving
#if os(iOS)
        // Nothing sounds while it is looked for, and a locked iPhone would put the app to sleep.
        var background = UIBackgroundTaskIdentifier.invalid
        func endBackground() {
            UIApplication.shared.endBackgroundTask(background)
            background = .invalid
        }
        background = UIApplication.shared.beginBackgroundTask(withName: "FindSong") { endBackground() }
#endif
        playbackTask = Task { [weak self] in
#if os(iOS)
            defer { endBackground() }
#endif
            do {
                let video = try await self?.catalogVideo(song)
                guard let self, let video, isActive(requestID), !Task.isCancelled else { return }
                track.use(video)
                let isUnattended = unattendedRequestID == requestID
                startPlaybackContext(PlayableTrack(track: track), persistentTrack: track, requestStartedAt: requestStartedAt, resumeAt: resumeAt)
                if isUnattended { unattendedRequestID = activeRequestID }
            } catch {
                guard let self, isActive(requestID), !Task.isCancelled else { return }
                playbackTask = nil
                let hasNoVideo = error as? CatalogSongResolver.Failure == .noMatch
                if hasNoVideo, skipUnplayableUnattendedTrack(requestID: requestID, videoID: "none") { return }
                state = .failed((error as? CatalogSongResolver.Failure ?? .unavailable).localizedDescription)
#if os(iOS)
                synchronizeNowPlayingPlaybackState()
#endif
            }
        }
    }

    private func catalogVideo(_ song: CatalogSong) async throws -> CatalogSongResolver.Video {
#if DEBUG
        if let testCatalogVideo { return try await testCatalogVideo(song) }
#endif
        return try await CatalogSongResolver.shared.video(for: song)
    }

    private func resolveAndStartPlayback(
        videoID: String,
        requestID: UUID,
        requestStartedAt: TimeInterval,
        isJoiningInFlightResolution: Bool = false,
        forceFreshResolution: Bool = false,
        retryStartTime: TimeInterval? = nil,
        shouldPlay: Bool = true
    ) {
        state = .resolving
        let resolutionStartedAt = currentTime
        let resolutionTask = resolutionTask(
            for: videoID,
            source: .foreground,
            forceFresh: forceFreshResolution,
            allowHLS: m4aOnlyRequestID != requestID
        )

#if DEBUG
        let timeout = testExtractionTimeout ?? Self.extractionTimeout
#else
        let timeout = Self.extractionTimeout
#endif

        playbackTask = Task { [weak self] in
            do {
                let streamURL = try await Self.value(of: resolutionTask, within: timeout)

                try Task.checkCancellation()

                guard let self, isActive(requestID) else {
                    return
                }
#if DEBUG
                playbackDiagnosticURLAvailable(
                    streamURL,
                    videoID: videoID,
                    requestID: requestID,
                    source: isJoiningInFlightResolution ? "joined-resolution" : "fresh-resolution"
                )
#endif

                let resolutionFinishedAt = currentTime
                let resolutionTime = resolutionFinishedAt - resolutionStartedAt

                updateMetrics { metrics in
                    metrics.streamResolutionTime = resolutionTime
                }
                logTiming("Stream resolution", seconds: resolutionTime, videoID: videoID)

                let playAfterResolution = shouldPlay && !isAudioInterrupted && state != .paused
                playbackTask = nil
                state = .loading
                if isJoiningInFlightResolution {
                    log("Using cached URL but unprepared item for \(videoID)")
                }
#if DEBUG
                if let testRecoveryPlaybackSink, recoveryAttempt?.requestID == requestID {
                    testRecoveryPlaybackSink(streamURL, retryStartTime, playAfterResolution, requestID)
                    return
                }
#endif
                startPlayback(
                    with: streamURL,
                    videoID: videoID,
                    requestID: requestID,
                    requestStartedAt: requestStartedAt,
                    playerPreparationStartedAt: resolutionFinishedAt,
                    usedCachedStream: isJoiningInFlightResolution,
                    playbackStartTimeOverride: retryStartTime,
                    shouldPlay: playAfterResolution
                )
            } catch is CancellationError {
                guard
                    let self,
                    isJoiningInFlightResolution,
                    isActive(requestID),
                    !Task.isCancelled
                else {
                    return
                }

                playbackTask = nil
                log("Joined resolution was cancelled for \(videoID); retrying foreground once")
                resolveAndStartPlayback(
                    videoID: videoID,
                    requestID: requestID,
                    requestStartedAt: requestStartedAt,
                    shouldPlay: shouldPlay && state != .paused
                )
            } catch {
                guard let self, isActive(requestID), !Task.isCancelled else {
                    return
                }

                if case StreamResolutionError.timedOut = error {
                    abandonResolution(resolutionTask, videoID: videoID)
                }

                if isJoiningInFlightResolution {
                    playbackTask = nil
                    log("Joined resolution failed for \(videoID); retrying foreground once")
                    resolveAndStartPlayback(
                        videoID: videoID,
                        requestID: requestID,
                        requestStartedAt: requestStartedAt,
                        shouldPlay: shouldPlay && state != .paused
                    )
                    return
                }

                playbackTask = nil
                let nsError = error as NSError
                Self.failureLogger.error("resolution failed videoID=\(videoID, privacy: .public) category=\(Self.resolutionFailureCategory(error), privacy: .public) domain=\(nsError.domain, privacy: .public) code=\(nsError.code) recovery=\(self.recoveryAttempt?.requestID == requestID)")
                if recoveryAttempt?.requestID == requestID {
                    recoveryLog("recovery failed requestID=\(requestID) stage=resolution error=\(Self.errorMessage(for: error))")
                    recoveryAttempt = nil
                    clearPlayer()
                }
                if Self.provesVideoIsUnplayable(error)
                    || (error as? StreamResolutionError) == .noPlayableStream {
                    invalidateVideoResolutionIfNeeded(videoID: videoID)
                }
                if Self.isPermanentResolutionFailure(error),
                   skipUnplayableUnattendedTrack(requestID: requestID, videoID: videoID) {
                    return
                }
                state = .failed(Self.resolutionFailureMessage(for: error))
            }
        }
    }

    // Stops *waiting* only. YouTubeKit's requests ignore cancellation, so the
    // network work can outlive both the timeout and a cancelled caller.
    private static func value(
        of task: Task<URL, Error>,
        within limit: TimeInterval
    ) async throws -> URL {
        let (results, continuation) = AsyncThrowingStream.makeStream(of: URL.self)
        Task {
            do {
                continuation.yield(try await task.value)
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        let timer = Task {
            try await Task.sleep(for: .seconds(limit))
            continuation.finish(throwing: StreamResolutionError.timedOut)
        }
        defer { timer.cancel() }

        for try await url in results {
            return url
        }
        // The stream also ends when the waiting task itself is cancelled.
        throw CancellationError()
    }

    // Cancelling keeps a late result out of the URL cache: the resolution task
    // checks for cancellation before it writes.
    private func abandonResolution(_ task: Task<URL, Error>, videoID: String) {
        task.cancel()
        if inFlightResolutions[videoID]?.task == task {
            inFlightResolutions[videoID] = nil
        }
    }

    private func invalidateVideoResolutionIfNeeded(videoID: String) {
        if let song = currentTrack?.catalogSong, currentTrack?.youtubeVideoID == videoID { CatalogSongResolver.shared.forget(videoID, of: song) }
        guard let identity = cachedSongIdentity(for: videoID) else {
            return
        }
        let service = recommendationService
        Task {
            await service.invalidateVideoResolution(for: identity)
#if DEBUG
            print("[IDResolver] cacheEvicted reason=unplayable")
#endif
        }
    }

    private static func resolutionFailureMessage(for error: Error) -> String {
        switch error {
        case StreamResolutionError.noPlayableStream:
            return "YouTube offers no sound for this video that this iPhone can play."
        case StreamResolutionError.timedOut:
            return "YouTube took too long to answer. Try again."
        case StreamResolutionError.refusedByYouTube:
            return "YouTube refused this video. It may be blocked where you are, or need a sign-in. Try again later."
        case YouTubeKitError.videoAgeRestricted:
            return "YouTube plays this video only to adults who are signed in."
        case YouTubeKitError.rateLimited:
            return "YouTube is getting too many requests from this network. Wait a moment, then try again."
        case YouTubeKitError.regexMatchError, YouTubeKitError.htmlParseError:
            return "YouTube isn’t letting songs through on this network. Wait a moment or switch between Wi-Fi and mobile data, then try again."
        default:
            if provesVideoIsUnplayable(error) {
                return "YouTube will not play this video: \(errorMessage(for: error))"
            }
            return resolutionFailureCategory(error) == "network"
                ? "YouTube can’t be reached. Check your connection, then try again."
                : "YouTube didn’t hand over the song. Try again."
        }
    }

    /// Will fail the same way on an immediate retry. A refusal is included: it may
    /// be a passing bot check, but the skip budget keeps that from looping.
    private static func isPermanentResolutionFailure(_ error: Error) -> Bool {
        switch error {
        case StreamResolutionError.noPlayableStream, StreamResolutionError.refusedByYouTube:
            return true
        default:
            return provesVideoIsUnplayable(error)
        }
    }

    /// Never skips a song the user chose (selected, Play Next or Add to Queue): only
    /// an automatic entry reached by natural completion, not yet played, a few in a row.
    /// Moves `currentIndex` only; the queue itself is left untouched.
    private func skipUnplayableUnattendedTrack(requestID: UUID, videoID: String) -> Bool {
        guard unattendedRequestID == requestID,
              let currentIndex, queueEntries.indices.contains(currentIndex),
              queueEntries[currentIndex].provenance == .automatic,
              unattendedSkipCount < Self.unattendedSkipLimit,
              hasNextTrack
        else { return false }
        unattendedSkipCount += 1
        noteSignalHygiene(.wasUnattendedUnplayableSkip)
        Self.failureLogger.notice("skipping unplayable videoID=\(videoID, privacy: .public) consecutiveSkips=\(self.unattendedSkipCount)")
        advanceLog("skipping unplayable \(videoID) reached by natural completion (\(unattendedSkipCount)/\(Self.unattendedSkipLimit))")
        advanceToNextTrack(reason: .naturalCompletion)
        return true
    }

    private static func provesVideoIsUnplayable(_ error: Error) -> Bool {
        guard let error = error as? YouTubeKitError else {
            return false
        }
        switch error {
        case .videoUnavailable, .videoPrivate, .recordingUnavailable,
             .membersOnly, .videoRegionBlocked, .videoAgeRestricted:
            return true
        case .maxRetriesExceeded, .htmlParseError, .extractError,
             .regexMatchError, .liveStreamError, .rateLimited:
            return false
        }
    }

    private static func resolutionFailureCategory(_ error: Error) -> String {
        if error is CancellationError { return "cancellation" }
        if let error = error as? StreamResolutionError { return "shaudi-\(error)" }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain { return "network" }
#if canImport(JavaScriptCore)
        if error is SignatureSolverError { return "signature-or-n-challenge" }
#endif
        guard let error = error as? YouTubeKitError else { return "other" }
        switch error {
        case .videoUnavailable, .videoPrivate, .recordingUnavailable,
             .membersOnly, .videoRegionBlocked, .videoAgeRestricted:
            return "video-unavailable-or-restricted"
        case .rateLimited:
            return "rate-limited"
        case .htmlParseError, .extractError, .regexMatchError:
            return "extraction-or-challenge-undetermined"
        case .maxRetriesExceeded:
            return "YouTubeKit-retries-exhausted"
        case .liveStreamError:
            return "livestream-unsupported"
        }
    }

    /// A foreground request wins: the tapped song is promoted (its in-flight resolution is joined, not restarted) and every
    /// other running speculative resolution steps aside until playback is steady.
    private func pauseSpeculativeWarmupsForPlayback(requestedVideoID: String) {
        promotePreResolution(for: requestedVideoID)
        preResolver.yieldToPlayback(keeping: [requestedVideoID])
    }

    private func isNeededByActivePlayback(_ videoID: String) -> Bool {
        if normalizedVideoID(currentPlayableTrack?.youtubeVideoID ?? "") == videoID {
            return true
        }

        if preparedNextPlayback?.videoID == videoID || preparedNextVideoID == videoID {
            return true
        }

        guard let currentIndex, queue.indices.contains(currentIndex) else {
            return false
        }

        let protectedIndices = [currentIndex] + upcomingQueueIndices(
            after: currentIndex,
            limit: streamLookaheadCount
        )
        return protectedIndices.contains {
            normalizedVideoID(queue[$0].youtubeVideoID) == videoID
        }
    }

    private func markStreamAsNonSpeculative(_ videoID: String) {
        guard !videoID.isEmpty else {
            return
        }

        nonSpeculativeStreamIDs.insert(videoID)
        speculativeStreamIDs.remove(videoID)
    }

    private func removeCachedStream(for videoID: String) {
        let removed = resolvedStreamCache.removeValue(forKey: videoID) != nil
        speculativeStreamIDs.remove(videoID)
        nonSpeculativeStreamIDs.remove(videoID)
        if removed {
            scheduleStreamCachePersist()
        }
    }

    private func restorePersistedStreamCache() {
        guard let url = streamCacheFileURL,
              let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode([PersistedStreamCacheEntry].self, from: data) else {
            return
        }
        let now = Date.now
        for entry in entries {
            guard !entry.videoID.isEmpty,
                  SignedStreamURLPolicy.rejection(resolvedAt: entry.resolvedAt, expiresAt: entry.expiresAt, now: now) == nil else {
                continue
            }
            let source: StreamResolutionSource = entry.isSpeculative ? .speculative : .foreground
#if DEBUG
            let diagnostics = StreamDiagnostics(
                fileExtension: entry.fileExtension,
                audioBitrate: entry.audioBitrate,
                itag: nil,
                mimeType: entry.fileExtension == "m3u8" ? "application/vnd.apple.mpegurl" : "unavailable",
                codec: "unavailable",
                contentLength: nil,
                approximateDuration: nil,
                resolvedAt: entry.resolvedAt,
                expiresAt: entry.expiresAt,
                source: source,
                resolutionID: UUID()
            )
#else
            let diagnostics = StreamDiagnostics(
                fileExtension: entry.fileExtension,
                audioBitrate: entry.audioBitrate
            )
#endif
            resolvedStreamCache[entry.videoID] = CachedStream(
                url: entry.url,
                resolvedAt: entry.resolvedAt,
                expiresAt: entry.expiresAt,
                route: entry.route,
                source: source,
                diagnostics: diagnostics
            )
            if entry.isSpeculative {
                speculativeStreamIDs.insert(entry.videoID)
            } else {
                nonSpeculativeStreamIDs.insert(entry.videoID)
            }
        }
        trimResolvedStreamCache()
    }

    private func scheduleStreamCachePersist(immediate: Bool = false) {
        guard streamCacheFileURL != nil else { return }
        streamCachePersistTask?.cancel()
        if immediate {
            streamCachePersistTask = nil
            flushPersistedStreamCache()
            return
        }
        streamCachePersistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled else { return }
            self?.streamCachePersistTask = nil
            self?.flushPersistedStreamCache()
        }
    }

    private func flushPersistedStreamCache() {
        guard let fileURL = streamCacheFileURL else { return }
        let now = Date.now
        let entries: [PersistedStreamCacheEntry] = resolvedStreamCache.compactMap { videoID, cached in
            guard SignedStreamURLPolicy.rejection(resolvedAt: cached.resolvedAt, expiresAt: cached.expiresAt, now: now) == nil,
                  cached.route != .unavailable else {
                return nil
            }
            return PersistedStreamCacheEntry(
                videoID: videoID,
                url: cached.url,
                resolvedAt: cached.resolvedAt,
                expiresAt: cached.expiresAt,
                route: cached.route,
                fileExtension: cached.diagnostics.fileExtension,
                audioBitrate: cached.diagnostics.audioBitrate,
                isSpeculative: speculativeStreamIDs.contains(videoID)
            )
        }
        if entries.isEmpty {
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(entries)
            try data.write(to: fileURL, options: .atomic)
            DeviceBackupExclusion.exclude(fileURL)
        } catch {
            // Disk cache persistence is best-effort.
        }
    }

    private func reusableCachedStream(for videoID: String) -> CachedStream? {
        guard let cached = resolvedStreamCache[videoID] else { return nil }
        if let rejection = SignedStreamURLPolicy.rejection(
            resolvedAt: cached.resolvedAt,
            expiresAt: cached.expiresAt
        ) {
            removeCachedStream(for: videoID)
            recoveryLog("evicted cached URL videoID=\(videoID) reason=\(rejection.rawValue)")
            return nil
        }
        if let currentRoute = activeNetworkRoute,
           currentRoute != .unavailable,
           cached.route != currentRoute {
            removeCachedStream(for: videoID)
            recoveryLog("evicted cached URL videoID=\(videoID) reason=route-mismatch(\(cached.route.rawValue)->\(currentRoute.rawValue))")
            return nil
        }
        return cached
    }

    private func isSpeculativeStreamSource(_ source: StreamResolutionSource) -> Bool {
        switch source {
        case .preResolution, .speculative:
            return true
        case .foreground, .memoryCache:
            return false
        }
    }

    private func handleNetworkRouteChange(
        to route: PlaybackNetworkRoute,
        description: String
    ) {
        let previous = activeNetworkRoute
        activeNetworkRoute = route
#if DEBUG
        diagnosticNetworkPath = description
        if let requestID = activeRequestID {
            playbackDiagnostic("networkPath.changed \(description)", requestID: requestID)
            playbackDiagnosticSnapshot("networkPathChanged", requestID: requestID, item: player?.currentItem, player: player)
        }
#endif
        let activeVideoID = normalizedVideoID(currentPlayableTrack?.youtubeVideoID ?? "")

        // Even on the very first NWPathMonitor callback (previous == nil), evict persisted URLs
        // cached under a different network route so IP-bound signed URLs never cross Wi-Fi/cellular.
        if previous == nil {
            guard route != .unavailable else { return }
            let stalePrepared = invalidateStalePreparedNext(
                for: route,
                activeVideoID: activeVideoID,
                cancelInFlightOnOldRoute: false
            )
            let mismatched = resolvedStreamCache.compactMap { videoID, entry -> String? in
                guard videoID != activeVideoID,
                      entry.route != route
                else { return nil }
                return videoID
            }
            for videoID in mismatched { removeCachedStream(for: videoID) }
            if stalePrepared {
                reprepareNextTrackAfterRouteChange(for: route)
            }
            if !mismatched.isEmpty || stalePrepared {
                recoveryLog("initial network path \(route.rawValue) evictedRouteMismatchedURLs=\(mismatched.count) invalidatedPrepared=\(stalePrepared)")
            }
            return
        }

        guard let previous,
              PlaybackNetworkRoute.shouldInvalidateSpeculativeURLs(from: previous, to: route)
        else { return }

        // Signed googlevideo.com URLs are IP-bound: a prepared-next player/URL resolved on the old
        // route (e.g., Wi-Fi) will fail with HTTP 403 after switching to cellular. Discard and
        // re-prepare it cleanly on the new route without disturbing active playback.
        let invalidatedPrepared = invalidateStalePreparedNext(
            for: route,
            activeVideoID: activeVideoID,
            cancelInFlightOnOldRoute: true
        )

        let evicted = resolvedStreamCache.compactMap { videoID, entry -> String? in
            guard videoID != activeVideoID,
                  isSpeculativeStreamSource(entry.source) || entry.route != route
            else { return nil }
            return videoID
        }
        for videoID in evicted { removeCachedStream(for: videoID) }

        let cancelled = inFlightResolutions.compactMap { videoID, resolution -> String? in
            guard videoID != activeVideoID,
                  isSpeculativeStreamSource(resolution.source)
            else { return nil }
            return videoID
        }
        for videoID in cancelled {
            inFlightResolutions.removeValue(forKey: videoID)?.task.cancel()
        }

        if invalidatedPrepared {
            reprepareNextTrackAfterRouteChange(for: route)
        }
        recoveryLog("network path \(previous)->\(route) evictedSpeculativeURLs=\(evicted.count) cancelledSpeculativeResolutions=\(cancelled.count) activePreserved=true invalidatedPrepared=\(invalidatedPrepared)")
    }

    private func invalidateStalePreparedNext(
        for route: PlaybackNetworkRoute,
        activeVideoID: String,
        cancelInFlightOnOldRoute: Bool
    ) -> Bool {
        let preparedVideoID = preparedNextPlayback?.videoID ?? preparedNextVideoID
        guard let preparedVideoID else { return false }

        let isPreparedItemStale = preparedNextPlayback.map { $0.route != route } ?? false
        let isInFlightPreparedStale = preparedNextPlayback == nil && cancelInFlightOnOldRoute
        guard isPreparedItemStale || isInFlightPreparedStale else { return false }

        cancelUpcomingPreResolutionObservation()
        if preparedVideoID != activeVideoID {
            if let entry = resolvedStreamCache[preparedVideoID], entry.route != route {
                removeCachedStream(for: preparedVideoID)
            }
            if cancelInFlightOnOldRoute,
               let inFlight = inFlightResolutions[preparedVideoID],
               inFlight.source != .foreground {
                inFlightResolutions.removeValue(forKey: preparedVideoID)?.task.cancel()
            }
        }
        return true
    }

    private func reprepareNextTrackAfterRouteChange(for route: PlaybackNetworkRoute) {
        guard route != .unavailable, currentIndex != nil else { return }
        switch state {
        case .playing, .paused, .loading:
            beginPreResolvingNextTrack()
        case .idle, .resolving, .failed:
            break
        }
    }

    private func normalizedVideoID(_ videoID: String) -> String {
        videoID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func playlistID(from origin: PlaybackOrigin?) -> PersistentIdentifier? {
        guard case let .playlist(playlistID) = origin else {
            return nil
        }

        return playlistID
    }

    private func resolutionTask(
        for videoID: String,
        source: StreamResolutionSource,
        forceFresh: Bool = false,
        allowHLS: Bool = true
    ) -> Task<URL, Error> {
        switch source {
        case .speculative:
            if !nonSpeculativeStreamIDs.contains(videoID) {
                speculativeStreamIDs.insert(videoID)
            }
        case .foreground, .preResolution, .memoryCache:
            markStreamAsNonSpeculative(videoID)
        }

        if forceFresh, let existingResolution = inFlightResolutions.removeValue(forKey: videoID) {
            existingResolution.task.cancel()
            recoveryLog("cancelled older in-flight resolution videoID=\(videoID)")
        }

        if var existingResolution = inFlightResolutions[videoID] {
            // Promote a joined speculative resolution so foreground/prepared-next callers are never
            // cancelled by speculative eviction and `foregroundBusy` reflects active playback immediately.
            if existingResolution.source == .speculative && source != .speculative {
                existingResolution.source = source
                inFlightResolutions[videoID] = existingResolution
                preResolver.conditionsChanged()
            } else if existingResolution.source == .preResolution && source == .foreground {
                existingResolution.source = .foreground
                inFlightResolutions[videoID] = existingResolution
            }
#if DEBUG
            log("[PlaybackProbe] resolution.join videoID=\(videoID) resolutionID=\(existingResolution.id) source=\(source.rawValue)")
#endif
            return existingResolution.task
        }

        let resolutionID = UUID()
#if DEBUG
        if let testStreamURLProvider {
            resolutionAllowedHLSForTesting.append(allowHLS)
            let task = Task { @MainActor [weak self] () throws -> URL in
                guard let self else { throw CancellationError() }
                defer {
                    let finalSource = inFlightResolutions[videoID]?.id == resolutionID
                        ? inFlightResolutions[videoID]?.source ?? source
                        : source
                    if inFlightResolutions[videoID]?.id == resolutionID {
                        inFlightResolutions[videoID] = nil
                    }
                    if finalSource == .foreground || finalSource == .preResolution {
                        preResolver.conditionsChanged()
                    }
                }
                let url = try await testStreamURLProvider(videoID)
                try Task.checkCancellation()
                guard allowHLS else { return url }
                let effectiveSource = inFlightResolutions[videoID]?.id == resolutionID
                    ? inFlightResolutions[videoID]?.source ?? source
                    : source
                let now = Date.now
                let diagnostics = StreamDiagnostics(
                    fileExtension: url.pathExtension,
                    audioBitrate: nil,
                    itag: nil,
                    mimeType: "unavailable",
                    codec: "unavailable",
                    contentLength: nil,
                    approximateDuration: nil,
                    resolvedAt: now,
                    expiresAt: SignedStreamURLPolicy.expirationDate(in: url),
                    source: effectiveSource,
                    resolutionID: resolutionID
                )
                resolvedStreamCache[videoID] = CachedStream(
                    url: url,
                    resolvedAt: now,
                    expiresAt: SignedStreamURLPolicy.expirationDate(in: url),
                    route: activeNetworkRoute ?? .wifi,
                    source: effectiveSource,
                    diagnostics: diagnostics
                )
                trimResolvedStreamCache()
                scheduleStreamCachePersist(immediate: effectiveSource != .speculative)
                return url
            }
            inFlightResolutions[videoID] = InFlightResolution(
                id: resolutionID,
                source: source,
                task: task
            )
            return task
        }
#endif
        let task = Task { @MainActor [weak self] () throws -> URL in
            guard let self else {
                throw CancellationError()
            }

            defer {
                let finalSource = inFlightResolutions[videoID]?.id == resolutionID
                    ? inFlightResolutions[videoID]?.source ?? source
                    : source
                if inFlightResolutions[videoID]?.id == resolutionID {
                    inFlightResolutions[videoID] = nil
                }
                if finalSource == .foreground || finalSource == .preResolution {
                    preResolver.conditionsChanged()
                }
            }

            let youtube = YouTube(
                videoID: videoID,
                methods: [.local],
                audioOnlyM4AIsSufficient: true,
                session: streamResolutionSession
            )
            let streams: [YouTubeKit.Stream]
#if DEBUG
            let extractionStartedAt = currentTime
            log("[PlaybackProbe] resolution.start videoID=\(videoID) resolutionID=\(resolutionID) source=\(source.rawValue) method=local")
#endif
            do {
                streams = try await youtube.streams
                if source != .speculative {
                    preResolver.noteExternalSuccess()
                }
                // Harvest caption track metadata already present in `.visionOS` `/player` (0 extra requests).
                let harvestedCaptions = youtube.cachedCaptionTracks
                if !harvestedCaptions.isEmpty {
                    Task(priority: .background) {
                        await LyricsCaptionTrackStore.shared.record(harvestedCaptions, forVideoID: videoID)
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch YouTubeKitError.videoAgeRestricted {
                // YouTubeKit maps every UNPLAYABLE or LOGIN_REQUIRED answer (bot checks,
                // region blocks) to this; the cached watch page says whether it is age.
                let isAgeTagged = (try? await youtube.ageRestricted) == true
                log("[PlaybackProbe] resolution.fail videoID=\(videoID) resolutionID=\(resolutionID) stage=YouTubeKit.streams category=refused ageTagged=\(isAgeTagged)")
                throw isAgeTagged ? YouTubeKitError.videoAgeRestricted : StreamResolutionError.refusedByYouTube
            } catch {
                if source != .speculative {
                    preResolver.noteExternalFailure(error)
                }
#if DEBUG
                let nsError = error as NSError
                log("[PlaybackProbe] resolution.fail videoID=\(videoID) resolutionID=\(resolutionID) stage=YouTubeKit.streams category=\(Self.resolutionFailureCategory(error)) domain=\(Self.redactedDiagnosticText(nsError.domain)) code=\(nsError.code) message=\(Self.redactedDiagnosticText(nsError.localizedDescription)) elapsed=\(String(format: "%.3f", currentTime - extractionStartedAt))s cachedURL=false retry=none secondaryFallback=none")
#endif
                throw error
            }

            try Task.checkCancellation()

            let nativeAudioStreams = streams
                .filterAudioOnly()
                .filter(\.isNativelyPlayable)
#if DEBUG
            log("[PlaybackProbe] resolution.candidates videoID=\(videoID) resolutionID=\(resolutionID) all=\(streams.count) audioOnly=\(streams.filterAudioOnly().count) nativeAudioOnly=\(nativeAudioStreams.count) nativeM4A=\(nativeAudioStreams.filter { $0.fileExtension == .m4a }.count) elapsed=\(String(format: "%.3f", currentTime - extractionStartedAt))s")
#endif
            let stream = nativeAudioStreams
                .filter { $0.fileExtension == .m4a }
                .highestAudioBitrateStream()
                ?? nativeAudioStreams.highestAudioBitrateStream()

            guard let stream else {
#if DEBUG
                log("[PlaybackProbe] resolution.fail videoID=\(videoID) resolutionID=\(resolutionID) stage=Shaudi.selection category=no-native-audio-only-candidate retry=none secondaryFallback=none")
#endif
                throw StreamResolutionError.noPlayableStream
            }

            let hlsURL = allowHLS ? await YouTubeHLSAudio.renditionURL(for: youtube, session: streamResolutionSession) : nil
            try Task.checkCancellation()
            let url = hlsURL ?? stream.url
            let fileExtension = hlsURL == nil ? stream.fileExtension.rawValue : "m3u8"

#if DEBUG
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func numericQuery(_ key: String) -> Int64? {
                query.first(where: { $0.name == key })?.value.flatMap(Int64.init)
            }
            let expiration = SignedStreamURLPolicy.expirationDate(in: url)
            let diagnostics = StreamDiagnostics(
                fileExtension: fileExtension,
                audioBitrate: stream.bitrate ?? stream.averageBitrate,
                itag: numericQuery("itag").flatMap(Int.init)
                    ?? url.pathComponents.firstIndex(of: "itag").flatMap { index in
                        let nextIndex = url.pathComponents.index(after: index)
                        guard nextIndex < url.pathComponents.endIndex else { return nil }
                        return Int(url.pathComponents[nextIndex])
                    },
                mimeType: hlsURL == nil ? stream.mimeType : "application/vnd.apple.mpegurl",
                codec: stream.audioCodec.map { String(describing: $0) } ?? "unavailable",
                contentLength: numericQuery("clen"),
                approximateDuration: query.first(where: { $0.name == "dur" })?.value.flatMap(TimeInterval.init),
                resolvedAt: .now,
                expiresAt: expiration,
                source: source,
                resolutionID: resolutionID
            )
#else
            let diagnostics = StreamDiagnostics(
                fileExtension: fileExtension,
                audioBitrate: stream.bitrate ?? stream.averageBitrate
            )
#endif
            let effectiveSource = inFlightResolutions[videoID]?.id == resolutionID
                ? inFlightResolutions[videoID]?.source ?? source
                : source
            logSelectedStream(videoID: videoID, diagnostics: diagnostics, source: effectiveSource)
            // An M4A-only fallback serves this request alone; caching it would keep later plays off HLS.
            guard allowHLS else { return url }
            resolvedStreamCache[videoID] = CachedStream(
                url: url,
                resolvedAt: .now,
                expiresAt: SignedStreamURLPolicy.expirationDate(in: url),
                route: activeNetworkRoute ?? .wifi,
                source: effectiveSource,
                diagnostics: diagnostics
            )
            trimResolvedStreamCache()
            scheduleStreamCachePersist(immediate: effectiveSource != .speculative)
            return url
        }

        inFlightResolutions[videoID] = InFlightResolution(
            id: resolutionID,
            source: source,
            task: task
        )
        return task
    }

    private func beginPreResolvingNextTrack() {
        guard
            let currentIndex,
            let nextIndex = followingQueueIndex(after: currentIndex)
        else {
            return
        }

        let nextTrack = queue[nextIndex]
        let videoID = nextTrack.youtubeVideoID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard preparedNextVideoID != videoID else {
            return
        }

        cancelUpcomingPreResolutionObservation()
        preparedNextVideoID = videoID
        let preResolutionID = UUID()
        activePreResolutionID = preResolutionID

#if os(iOS)
        // Prefetch prepared-next artwork only after current playback has settled (never during startup resolution).
        if nextTrack.customCoverID == nil {
            OfficialArtworkService.shared.prefetch(
                ArtworkLookupRequest(track: nextTrack),
                tier: .large,
                priority: .high
            )
        }
#endif

        guard !videoID.isEmpty else {
            guard let song = nextTrack.catalogSong else {
                activePreResolutionID = nil
                beginLookaheadFill(from: currentIndex)
                return
            }
            // Only the very next one, and only now that this one plays: opening an album asks YouTube nothing.
            preResolutionTask = Task { [weak self] in
                let video = try? await self?.catalogVideo(song)
                guard let self, activePreResolutionID == preResolutionID, !Task.isCancelled else { return }
                activePreResolutionID = nil
                preResolutionTask = nil
                guard let video, queue.indices.contains(nextIndex), queue[nextIndex] === nextTrack else { return }
                nextTrack.use(video)
                preparedNextVideoID = nil
                beginPreResolvingNextTrack()
            }
            return
        }

        if let cachedURL = reusableCachedStream(for: videoID)?.url {
            markStreamAsNonSpeculative(videoID)
            log("Pre-resolution cache already available for \(videoID) (\(nextTrack.title))")
            beginPreparingNextItem(
                with: cachedURL,
                track: nextTrack,
                queueIndex: nextIndex,
                videoID: videoID,
                preparationID: preResolutionID
            )
            return
        }

        let wasAlreadyInFlight = inFlightResolutions[videoID] != nil
        let resolutionTask = resolutionTask(for: videoID, source: .preResolution)
        let startedAt = currentTime

        if wasAlreadyInFlight {
            log("Pre-resolution already in progress for \(videoID) (\(nextTrack.title))")
        } else {
            log("Pre-resolution started for \(videoID) (\(nextTrack.title))")
        }

        preResolutionTask = Task { [weak self] in
            do {
                let streamURL = try await resolutionTask.value
                try Task.checkCancellation()

                guard
                    let self,
                    activePreResolutionID == preResolutionID,
                    isExpectedNextTrack(nextTrack, at: nextIndex, videoID: videoID)
                else {
                    return
                }

                let elapsedTime = currentTime - startedAt
                log(
                    "Pre-resolution completed for \(videoID) in "
                        + "\(String(format: "%.3f", elapsedTime)) s"
                )
                preResolutionTask = nil
                beginPreparingNextItem(
                    with: streamURL,
                    track: nextTrack,
                    queueIndex: nextIndex,
                    videoID: videoID,
                    preparationID: preResolutionID
                )
            } catch is CancellationError {
                return
            } catch {
                guard let self, activePreResolutionID == preResolutionID else {
                    return
                }

                let reason: String
                if case StreamResolutionError.noPlayableStream = error {
                    reason = "no natively playable audio-only stream was available"
                } else {
                    reason = Self.errorMessage(for: error)
                }

                log(
                    "Pre-resolution failed for \(videoID): "
                        + reason
                )
                activePreResolutionID = nil
                preResolutionTask = nil
                beginLookaheadFill(from: currentIndex)
            }
        }
    }

    private func cancelUpcomingPreResolutionObservation() {
        activePreResolutionID = nil
        preResolutionTask?.cancel()
        preResolutionTask = nil
        preparedNextVideoID = nil
        discardPreparedNextPlayback()
    }

    private func beginPreparingNextItem(
        with streamURL: URL,
        track: Track,
        queueIndex: Int,
        videoID: String,
        preparationID: UUID
    ) {
        guard
            activePreResolutionID == preparationID,
            isExpectedNextTrack(track, at: queueIndex, videoID: videoID)
        else {
            return
        }

        discardPreparedNextPlayback()

        guard let cachedStream = reusableCachedStream(for: videoID), cachedStream.url == streamURL else {
            recoveryLog("prepared item skipped videoID=\(videoID) reason=cached URL expired or replaced")
            activePreResolutionID = nil
            preparedNextVideoID = nil
            return
        }
        let preparationStartedAt = currentTime
        let asset = AVURLAsset(url: streamURL)
#if DEBUG
        log("[PlaybackProbe] prepared.T1 assetCreated videoID=\(videoID) prepID=\(preparationID) cache=\(streamAgeDescription(for: videoID))")
#endif
        let item = AVPlayerItem(
            asset: asset,
            automaticallyLoadedAssetKeys: [.isPlayable, .duration]
        )
        item.preferredForwardBufferDuration =
            PlaybackBufferPolicy.preparedNextForwardBuffer(for: preResolutionConditions)
#if DEBUG
        log("[PlaybackProbe] prepared.T2_T4 itemCreated automaticAssetKeys=isPlayable,duration videoID=\(videoID) prepID=\(preparationID) dt=\(String(format: "%.3f", currentTime - preparationStartedAt))s")
#endif
        let playbackRange = effectivePlaybackRange(for: PlayableTrack(track: track))
        applyEffectiveEndTime(to: item, playbackRange: playbackRange)

        let preparationPlayer = AVPlayer(playerItem: item)
#if DEBUG
        log("[PlaybackProbe] prepared.T5 playerAssigned videoID=\(videoID) prepID=\(preparationID) dt=\(String(format: "%.3f", currentTime - preparationStartedAt))s")
#endif
        preparedNextPlayback = PreparedNextPlayback(
            preparationID: preparationID,
            queueIndex: queueIndex,
            track: track,
            videoID: videoID,
            streamURL: streamURL,
            route: cachedStream.route,
            resolvedAt: cachedStream.resolvedAt,
            expiresAt: cachedStream.expiresAt,
            item: item,
            player: preparationPlayer,
            playbackRange: playbackRange,
            preparationStartedAt: preparationStartedAt,
            readyAt: nil
        )
        log("Next-item preparation started for \(videoID)")

        let managerReference = WeakReference(self)
        let itemReference = WeakReference(item)
        nextItemStatusObservation = item.observe(\.status, options: [.initial, .new]) {
            [managerReference, itemReference] _, _ in
            Task { @MainActor in
                guard
                    let self = managerReference.value,
                    let item = itemReference.value
                else {
                    return
                }

                self.handleNextItemStatus(
                    preparationPlayer,
                    item: item,
                    preparationID: preparationID,
                    videoID: videoID
                )
            }
        }

        if let currentIndex {
            beginLookaheadFill(from: currentIndex)
        }
    }

    /// Songs after the prepared-next one, through the shared scheduler; the same rolling window serves Radio and manual queues.
    private func beginLookaheadFill(from anchorIndex: Int) {
        guard repeatMode != .one, currentIndex == anchorIndex, queue.indices.contains(anchorIndex) else {
            preResolver.release(owner: "queue")
            return
        }

        // Position 0 is the prepared-next song. The window is "next 2-3", adaptive to conditions.
        // Briefly debounced so rapid Next tapping doesn't waste resolutions on skipped positions.
        let window = preResolutionConditions.queueLookahead
        let videoIDs = upcomingQueueIndices(after: anchorIndex, limit: window).enumerated()
            .compactMap { position, index in position > 0 ? normalizedVideoID(queue[index].youtubeVideoID) : nil }
        let context: PreResolutionContext = playbackOrigin == .recommendations ? .radio : .queue
        preResolve(videoIDs, owner: "queue", context: context, priority: .upcoming, debounce: .milliseconds(600))
    }

    private func handleNextItemStatus(
        _ preparationPlayer: AVPlayer,
        item: AVPlayerItem,
        preparationID: UUID,
        videoID: String
    ) {
        guard
            activePreResolutionID == preparationID,
            let preparedNextPlayback,
            preparedNextPlayback.preparationID == preparationID,
            preparedNextPlayback.player === preparationPlayer,
            preparedNextPlayback.item === item
        else {
            return
        }

        switch item.status {
        case .readyToPlay:
#if DEBUG
            log("[PlaybackProbe] prepared.T3_T6 readyToPlay videoID=\(videoID) prepID=\(preparationID) dt=\(String(format: "%.3f", currentTime - preparedNextPlayback.preparationStartedAt))s itemDuration=\(item.duration.seconds) buffer=\(bufferDescription(for: item))")
#endif
            beginPrerollingNextItem(
                preparationPlayer,
                item: item,
                preparationID: preparationID,
                videoID: videoID
            )

        case .failed:
#if DEBUG
            log("[PlaybackProbe] prepared.fail videoID=\(videoID) prepID=\(preparationID) dt=\(String(format: "%.3f", currentTime - preparedNextPlayback.preparationStartedAt))s")
#endif
            handlePreparedNextItemFailure(
                item,
                preparationID: preparationID,
                videoID: videoID
            )

        case .unknown:
            break

        @unknown default:
            break
        }
    }

    private func beginPrerollingNextItem(
        _ preparationPlayer: AVPlayer,
        item: AVPlayerItem,
        preparationID: UUID,
        videoID: String
    ) {
        guard
            nextItemPrerollTask == nil,
            let preparedNextPlayback,
            preparedNextPlayback.preparationID == preparationID,
            preparedNextPlayback.player === preparationPlayer,
            preparedNextPlayback.item === item
        else {
            return
        }

        let playbackRange = preparedNextPlayback.playbackRange
        nextItemPrerollTask = Task { [weak self] in
            guard let self else {
                return
            }

            if playbackRange.startTime > 0 {
                let seekFinished = await seekPlayer(
                    preparationPlayer,
                    to: playbackRange.startTime
                )
                guard seekFinished else {
                    nextItemPrerollTask = nil
                    log("Next-item crop seek did not finish for \(videoID)")
                    return
                }
            }

            guard
                !Task.isCancelled,
                activePreResolutionID == preparationID
            else {
                return
            }

            let finished = await preparationPlayer.preroll(atRate: 1)
#if DEBUG
            log("[PlaybackProbe] prepared.preroll videoID=\(videoID) prepID=\(preparationID) finished=\(finished) elapsed=\(String(format: "%.3f", currentTime - preparedNextPlayback.preparationStartedAt))s")
#endif

            guard
                !Task.isCancelled,
                activePreResolutionID == preparationID,
                var preparedNextPlayback = self.preparedNextPlayback,
                preparedNextPlayback.preparationID == preparationID,
                preparedNextPlayback.player === preparationPlayer,
                preparedNextPlayback.item === item
            else {
                return
            }

            nextItemPrerollTask = nil

            if item.status == .failed {
                handlePreparedNextItemFailure(
                    item,
                    preparationID: preparationID,
                    videoID: videoID
                )
                return
            }

            guard finished else {
                log("Next-item preparation did not finish for \(videoID)")
                return
            }

            let readyAt = currentTime
            preparedNextPlayback.readyAt = readyAt
            self.preparedNextPlayback = preparedNextPlayback
            let preparationTime = readyAt - preparedNextPlayback.preparationStartedAt
            log(
                "Next-item preparation ready for \(videoID) in "
                    + "\(String(format: "%.3f", preparationTime)) s"
            )
        }
    }

    private func handlePreparedNextItemFailure(
        _ item: AVPlayerItem,
        preparationID: UUID,
        videoID: String
    ) {
        guard
            let preparedNextPlayback,
            preparedNextPlayback.preparationID == preparationID,
            preparedNextPlayback.item === item
        else {
            return
        }

        logPlayerItemFailureDiagnostics(for: item, videoID: videoID)

        if resolvedStreamCache[videoID]?.url == preparedNextPlayback.streamURL {
            removeCachedStream(for: videoID)
            log("Next-item preparation failed for \(videoID); cached URL evicted")
        } else {
            log("Next-item preparation failed for \(videoID); stale item discarded")
        }

        activePreResolutionID = nil
        preResolutionTask = nil
        discardPreparedNextPlayback()
    }

    private func isExpectedNextTrack(
        _ track: Track,
        at queueIndex: Int,
        videoID: String
    ) -> Bool {
        guard
            let currentIndex,
            followingQueueIndex(after: currentIndex) == queueIndex,
            queue.indices.contains(queueIndex)
        else {
            return false
        }

        let queuedTrack = queue[queueIndex]
        return queuedTrack === track
            && queuedTrack.youtubeVideoID.trimmingCharacters(in: .whitespacesAndNewlines) == videoID
    }

    private func takePreparedNextPlayback(
        queueIndex: Int,
        track: Track,
        videoID: String
    ) -> PreparedNextPlayback? {
        guard
            let preparedNextPlayback,
            preparedNextPlayback.queueIndex == queueIndex,
            preparedNextPlayback.track === track,
            preparedNextPlayback.videoID == videoID
        else {
            return nil
        }

        self.preparedNextPlayback = nil
        nextItemStatusObservation = nil
        nextItemPrerollTask?.cancel()
        nextItemPrerollTask = nil
        preparedNextPlayback.player.cancelPendingPrerolls()
        activePreResolutionID = nil
        preparedNextVideoID = nil
        return preparedNextPlayback
    }

    private func discardPreparedNextPlayback() {
        guard let preparedNextPlayback else {
            nextItemStatusObservation = nil
            nextItemPrerollTask?.cancel()
            nextItemPrerollTask = nil
            return
        }

        self.preparedNextPlayback = nil
        nextItemStatusObservation = nil
        nextItemPrerollTask?.cancel()
        nextItemPrerollTask = nil
        discard(preparedNextPlayback)
    }

    private func discard(_ preparedPlayback: PreparedNextPlayback) {
#if DEBUG
        log("[PlaybackProbe] prepared.discard videoID=\(preparedPlayback.videoID) prepID=\(preparedPlayback.preparationID) itemStatus=\(preparedPlayback.item.status.rawValue) wasPrerolled=\(preparedPlayback.readyAt != nil)")
#endif
        preparedPlayback.player.cancelPendingPrerolls()
        preparedPlayback.player.pause()
        preparedPlayback.player.replaceCurrentItem(with: nil)
    }

    private func startPlayback(
        with streamURL: URL,
        videoID: String,
        requestID: UUID,
        requestStartedAt: TimeInterval,
        playerPreparationStartedAt: TimeInterval,
        usedCachedStream: Bool,
        playbackStartTimeOverride: TimeInterval? = nil,
        shouldPlay: Bool = true
    ) {
#if DEBUG
        playbackDiagnostic("T1_T2 assetAndImplicitLoadBegin via AVPlayerItem(url:) cache=\(streamAgeDescription(for: videoID))", requestID: requestID)
#endif
        let item = AVPlayerItem(url: streamURL)
#if DEBUG
        playbackDiagnostic("T4 itemCreated assetType=\(type(of: item.asset)) automaticAssetKeys=\(item.automaticallyLoadedAssetKeys)", requestID: requestID)
#endif
        let player = AVPlayer(playerItem: item)
#if DEBUG
        playbackDiagnostic("T5 playerAssigned itemStatus=\(item.status.rawValue)", requestID: requestID)
#endif
        let playbackRange = effectivePlaybackRange(for: currentPlayableTrack)
        startPlayback(
            with: item,
            player: player,
            videoID: videoID,
            requestID: requestID,
            requestStartedAt: requestStartedAt,
            playerPreparationStartedAt: playerPreparationStartedAt,
            usedCachedStream: usedCachedStream,
            playbackRange: playbackRange,
            playbackStartTime: (playbackStartTimeOverride ?? resumePosition).map {
                clampedPlaybackTime($0, to: playbackRange)
            } ?? pendingTrimPreviewStartTime(for: currentTrack, in: playbackRange),
            shouldPlay: shouldPlay
        )
    }

    private func startPlayback(
        with item: AVPlayerItem,
        player: AVPlayer,
        videoID: String,
        requestID: UUID,
        requestStartedAt: TimeInterval,
        playerPreparationStartedAt: TimeInterval,
        usedCachedStream: Bool,
        playbackRange: EffectivePlaybackRange,
        playbackStartTime: TimeInterval,
        shouldPlay: Bool = true
    ) {
        lifecycleLog("startPlayback with item videoID=\(videoID) requestID=\(requestID) cachedStream=\(usedCachedStream) range=\(playbackRange.startTime)...\(playbackRange.endTime.map { "\($0)s" } ?? "nil")")

        guard isActive(requestID) else {
            return
        }

        if recoveryAttempt?.requestID != requestID {
            do {
                try activateAudioSession()
            } catch {
                Self.failureLogger.error("audio session start failed: \(error.localizedDescription, privacy: .public)")
                state = .failed("This iPhone’s sound is in use. Close other apps that play sound, then try again.")
                return
            }
        }

        let managerReference = WeakReference(self)
        let itemReference = WeakReference(item)
        let trackDuration = currentPlayableTrack?.duration

        applyEffectiveEndTime(to: item, playbackRange: playbackRange)
        item.preferredForwardBufferDuration =
            PlaybackBufferPolicy.activeForwardBuffer(for: preResolutionConditions)

        activePlaybackStartTime = playbackStartTime
        activeItemHasPlayed = false
        self.player = player
#if DEBUG
        playbackDiagnostic("itemAttached status=\(item.status.rawValue) playerStatus=\(player.status.rawValue) timeControl=\(player.timeControlStatus.rawValue)", requestID: requestID)
        installPlaybackDiagnostics(on: player, item: item, requestID: requestID)
#endif
        installPlaybackBoundaryObserver(
            on: player,
            item: item,
            playbackRange: playbackRange,
            requestID: requestID
        )
        if isTrimPreviewActive {
            installTrimPreviewTimeObserver(
                on: player,
                playbackRange: playbackRange,
                requestID: requestID
            )
        }

        playbackEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [managerReference, itemReference] notification in
            let item = (notification.object as? AVPlayerItem) ?? itemReference.value
            Task { @MainActor in
                guard
                    let self = managerReference.value,
                    let item
                else {
                    return
                }

                let currentPos = self.player?.currentTime().seconds ?? -1
                let dur = item.duration.seconds
                self.endLog("AVPlayerItemDidPlayToEndTime fired for request=\(requestID) itemCurrentTime=\(currentPos)s itemDuration=\(dur)s isActive=\(self.isActive(requestID))")
                self.handlePlaybackCompletion(for: item, requestID: requestID, source: .normalEnd)
            }
        }

        playbackFailedToEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [managerReference, itemReference] notification in
            let item = (notification.object as? AVPlayerItem) ?? itemReference.value
            let errorDesc = (notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
            Task { @MainActor in
                guard
                    let self = managerReference.value,
                    let item,
                    self.isActive(requestID),
                    self.player?.currentItem === item
                else {
                    return
                }

                let currentPos = self.player?.currentTime().seconds ?? -1
                let playbackRange = self.effectivePlaybackRange(for: self.currentPlayableTrack)
                let effectiveEnd = playbackRange.endTime

                let isNearEOF = self.isNearEffectivePlaybackEnd(
                    position: currentPos,
                    effectiveEndTime: effectiveEnd,
                    tolerance: self.nearEOFTolerance
                )

                self.endLog("AVPlayerItemFailedToPlayToEndTime fired for request=\(requestID) error=\(String(describing: errorDesc)) itemCurrentTime=\(currentPos)s effectiveEnd=\(String(describing: effectiveEnd))s isNearEOF=\(isNearEOF) isActive=\(self.isActive(requestID))")
#if DEBUG
                self.playbackDiagnosticSnapshot("failedToPlayToEnd", requestID: requestID, item: item, player: self.player)
                self.logPlayerItemFailureDiagnostics(for: item, videoID: videoID)
#endif

                self.handleFailedToEnd(
                    for: item,
                    requestID: requestID,
                    position: currentPos,
                    effectiveEnd: effectiveEnd
                )
            }
        }

        playbackStalledObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled,
            object: item,
            queue: .main
        ) { [managerReference, itemReference] notification in
            let item = (notification.object as? AVPlayerItem) ?? itemReference.value
            Task { @MainActor in
                guard
                    let self = managerReference.value,
                    let item,
                    self.isActive(requestID),
                    self.player?.currentItem === item
                else {
                    return
                }

                let currentPos = self.player?.currentTime().seconds ?? -1
                let timeControl = self.player?.timeControlStatus.rawValue ?? -1
                self.endLog("AVPlayerItemPlaybackStalled fired for request=\(requestID) itemCurrentTime=\(currentPos)s timeControlStatus=\(timeControl) isActive=\(self.isActive(requestID))")
#if DEBUG
                self.playbackDiagnosticSnapshot("playbackStalled", requestID: requestID, item: item, player: self.player)
                self.logPlayerItemFailureDiagnostics(for: item, videoID: videoID)
#endif
                self.handlePlaybackStalled(for: item, requestID: requestID)
            }
        }

        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) {
            [managerReference, itemReference] _, _ in
            Task { @MainActor in
                guard
                    let self = managerReference.value,
                    self.isActive(requestID),
                    let item = itemReference.value,
                    self.player?.currentItem === item
                else {
                    return
                }

                switch item.status {
                case .readyToPlay:
#if DEBUG
                    self.playbackDiagnostic("T3_T6 assetPropertiesReadyAndItemReady itemDuration=\(item.duration.seconds)", requestID: requestID)
                    self.playbackDiagnosticSnapshot("readyToPlay", requestID: requestID, item: item, player: self.player)
#endif
                    self.lifecycleLog("itemStatus readyToPlay for \(videoID) requestID=\(requestID)")
                    self.logDurationDiagnostics(
                        for: item,
                        videoID: videoID,
                        trackDuration: trackDuration,
                        requestID: requestID
                    )
                    if self.validDuration(self.currentPlayableTrack?.duration) == nil {
                        let itemDuration = self.validDuration(item.duration.seconds)
                        let ranges = item.seekableTimeRanges.map(\.timeRangeValue)
                        if self.isPlausibleItemDuration(itemDuration, seekableRanges: ranges) {
                            self.temporaryValidatedUIDuration = itemDuration
                            self.timingLog("Using plausible item duration=\(itemDuration!)s as temporary in-memory UI fallback for \(videoID)")
                        } else {
                            self.timingLog("Rejecting implausible/unsafe item duration=\(String(describing: itemDuration))s for \(videoID)")
                        }
                    }
#if os(iOS)
                    self.synchronizeNowPlayingPlaybackState()
#endif

                case .failed:
#if DEBUG
                    self.playbackDiagnosticSnapshot("itemFailed", requestID: requestID, item: item, player: self.player)
#endif
                    self.lifecycleLog("itemStatus failed for \(videoID) error=\(String(describing: item.error?.localizedDescription)) requestID=\(requestID)")
                    self.handlePlayerFailure(
                        item,
                        videoID: videoID,
                        requestID: requestID,
                        requestStartedAt: requestStartedAt,
                        usedCachedStream: usedCachedStream
                    )

                case .unknown:
                    self.lifecycleLog("itemStatus unknown for \(videoID) requestID=\(requestID)")
                    break

                @unknown default:
                    break
                }
            }
        }

        let playerReference = WeakReference(player)
        timeControlStatusObservation = player.observe(\.timeControlStatus, options: [.new]) {
            [managerReference, playerReference] _, _ in
            Task { @MainActor in
                guard
                    let self = managerReference.value,
                    self.isActive(requestID),
                    let player = playerReference.value,
                    self.player === player
                else {
                    return
                }

                let statusName: String
                switch player.timeControlStatus {
                case .paused: statusName = "paused"
                case .waitingToPlayAtSpecifiedRate: statusName = "waitingToPlay(\(player.reasonForWaitingToPlay?.rawValue ?? "none"))"
                case .playing: statusName = "playing"
                @unknown default: statusName = "unknown"
                }
                RecommendationPlaybackActivity.set(.buffering, player.timeControlStatus == .waitingToPlayAtSpecifiedRate)
                self.lifecycleLog("timeControlStatus=\(statusName) rate=\(player.rate) videoID=\(videoID) requestID=\(requestID)")
#if DEBUG
                self.playbackDiagnosticSnapshot("timeControl.\(statusName)", requestID: requestID, item: player.currentItem, player: player)
                if player.timeControlStatus == .playing {
                    self.playbackTrace?.playingAt = self.currentTime
                    self.playbackDiagnostic("T8 playing", requestID: requestID)
                }
#endif

#if os(iOS)
                self.synchronizeNowPlayingPlaybackState()
#endif

                guard player.timeControlStatus == .playing else {
                    self.healthyPlaybackTask?.cancel()
                    self.finishActiveListeningPeriod()
                    if self.isAudioInterrupted {
                        self.state = .paused
                    }
                    if player.timeControlStatus == .waitingToPlayAtSpecifiedRate,
                       let item = player.currentItem {
                        self.startStallMonitor(for: item, requestID: requestID)
                    }
                    self.scheduleNearEndTimingFallbackIfNeeded(
                        for: player,
                        item: self.player?.currentItem,
                        requestID: requestID
                    )
                    return
                }

                self.midTrackStallTask?.cancel()
                self.midTrackStallTask = nil
                self.activeItemHasPlayed = true
                self.unattendedRequestID = nil
                self.unattendedSkipCount = 0
                self.hlsStartupTask?.cancel()
                if let attempt = self.recoveryAttempt, attempt.requestID == requestID {
                    self.recoveryLog("recovery succeeded requestID=\(requestID) videoID=\(videoID) kind=\(attempt.kind.rawValue)")
                    self.recoveryAttempt = nil
                }
                self.cancelPendingCompletionFallbacks(reason: "player resumed playing")
                self.resumePosition = nil
                self.scheduleRecoveryAllowanceRestore(for: player, requestID: requestID)
                self.state = .playing
                guard !self.isTrimPreviewActive else {
                    return
                }

                self.reportPlaybackStartedIfNeeded(
                    requestID: requestID,
                    videoID: videoID
                )
                self.recordTrackPlaybackStartIfNeeded(requestID: requestID)
                self.recordListeningHistoryStartIfNeeded(
                    player: player,
                    requestID: requestID
                )
                self.beginActiveListeningPeriod(
                    for: player,
                    requestID: requestID
                )
                self.recordPlaybackStarted(
                    videoID: videoID,
                    requestStartedAt: requestStartedAt,
                    playerPreparationStartedAt: playerPreparationStartedAt
                )
                self.beginPreResolvingNextTrack()
                self.preResolver.conditionsChanged()
            }
        }

        beginPlayback(
            player,
            at: playbackStartTime,
            requestID: requestID,
            shouldPlay: shouldPlay
        )
        startHLSStartupMonitor(for: item, requestID: requestID)
    }

    private func beginPlayback(
        _ player: AVPlayer,
        at startTime: TimeInterval,
        requestID: UUID,
        shouldPlay: Bool = true
    ) {
        guard startTime > 0 else {
            guard shouldPlay, !isAudioInterrupted, state != .paused else {
                state = .paused
                return
            }
#if DEBUG
            playbackDiagnosticPlayRequested(player, requestID: requestID)
#endif
            player.play()
#if os(iOS)
            synchronizeNowPlayingPlaybackState()
#endif
            return
        }

        let currentTime = player.currentTime().seconds
        if currentTime.isFinite, abs(currentTime - startTime) < 0.05 {
            guard shouldPlay, !isAudioInterrupted, state != .paused else {
                state = .paused
                return
            }
#if DEBUG
            playbackDiagnosticPlayRequested(player, requestID: requestID)
#endif
            player.play()
#if os(iOS)
            synchronizeNowPlayingPlaybackState()
#endif
            return
        }

        Task { [weak self] in
            guard let self else {
                return
            }

#if DEBUG
            playbackDiagnostic("startup.seekBegin target=\(startTime)s", requestID: requestID)
#endif
            let finished = await seekPlayer(player, to: startTime)
#if DEBUG
            playbackDiagnostic("startup.seekEnd target=\(startTime)s finished=\(finished)", requestID: requestID)
#endif
            guard
                finished,
                isActive(requestID),
                self.player === player
            else {
                return
            }

            guard shouldPlay, !isAudioInterrupted, state != .paused else {
                state = .paused
                return
            }

#if os(iOS)
            synchronizeNowPlayingPlaybackState()
#endif
#if DEBUG
            playbackDiagnosticPlayRequested(player, requestID: requestID)
#endif
            player.play()
#if os(iOS)
            synchronizeNowPlayingPlaybackState()
#endif
        }
    }

    private func seekPlayer(_ player: AVPlayer, to time: TimeInterval) async -> Bool {
        await withCheckedContinuation { continuation in
            player.seek(
                to: CMTime(seconds: time, preferredTimescale: 600),
                toleranceBefore: .zero,
                toleranceAfter: .zero
            ) { finished in
                continuation.resume(returning: finished)
            }
        }
    }

    // A failing HLS item reports itself; one that just hangs does not.
    private func startHLSStartupMonitor(for item: AVPlayerItem, requestID: UUID) {
        hlsStartupTask?.cancel()
        guard YouTubeHLSAudio.isStream(item) else { return }
#if DEBUG
        let limit = testHLSStartupLimit ?? Self.hlsStartupLimit
#else
        let limit = Self.hlsStartupLimit
#endif
        hlsStartupTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(limit))
            guard let self, !Task.isCancelled,
                  !activeItemHasPlayed,
                  state == .loading,
                  Self.bufferedSeconds(of: item) < 1
            else { return }
            beginPlaybackRecovery(for: item, requestID: requestID, kind: .m4aFallback)
        }
    }

    /// Watches one mid-song wait. AVPlayer resumes the same item by itself when
    /// data returns, but never fails a connection that has simply gone quiet.
    private func startStallMonitor(for item: AVPlayerItem, requestID: UUID) {
        guard midTrackStallTask == nil, state == .playing, let stalledPlayer = player else { return }
#if DEBUG
        let tick = testStallTick ?? 1
#else
        let tick: TimeInterval = 1
#endif
        midTrackStallTask = Task { @MainActor [weak self] in
            var buffered = Self.bufferedSeconds(of: item)
            var route = self?.activeNetworkRoute
            var idleTicks = 0
            while true {
                try? await Task.sleep(for: .seconds(tick))
                guard let self, !Task.isCancelled else { return }
                guard isActive(requestID),
                      self.player === stalledPlayer,
                      stalledPlayer.currentItem === item,
                      state == .playing,
                      !isAudioInterrupted,
                      stalledPlayer.timeControlStatus == .waitingToPlayAtSpecifiedRate,
                      !isNearEffectivePlaybackEnd(
                          position: stalledPlayer.currentTime().seconds,
                          effectiveEndTime: effectivePlaybackRange(for: currentPlayableTrack).endTime,
                          tolerance: nearEOFTolerance
                      )
                else { break }

                // Ticks, not wall time, so suspension is never counted as a stall.
                let nowBuffered = Self.bufferedSeconds(of: item)
                if nowBuffered >= buffered + 1 || route != activeNetworkRoute {
                    buffered = nowBuffered
                    route = activeNetworkRoute
                    idleTicks = 0
                    continue
                }
                buffered = min(buffered, nowBuffered)
                idleTicks += 1
                let onlineLimit = YouTubeHLSAudio.isStream(item) ? Self.hlsStallLimitTicks : Self.stallLimitTicks
                guard idleTicks >= (route == .unavailable ? Self.offlineStallLimitTicks : onlineLimit)
                else { continue }

                midTrackStallTask = nil
                recoveryLog("stall without progress requestID=\(requestID) ticks=\(idleTicks) buffered=\(String(format: "%.1f", nowBuffered))s")
                if !beginPlaybackRecovery(for: item, requestID: requestID, kind: .midTrackStall),
                   retriedPlaybackRequestID == requestID {
                    failExhaustedPlaybackRecovery(requestID: requestID, reason: "playback stalled again")
                }
                return
            }
            self?.midTrackStallTask = nil
        }
    }

    private static func bufferedSeconds(of item: AVPlayerItem) -> TimeInterval {
        item.loadedTimeRanges.reduce(0) { total, value in
            let seconds = value.timeRangeValue.duration.seconds
            return seconds.isFinite ? total + seconds : total
        }
    }

    /// One automatic rebuild per incident: another is earned only by a stretch of
    /// uninterrupted playback, so a bad stream cannot loop. Giving up on HLS for
    /// the M4A is a separate step, taken at most once per request.
    private func scheduleRecoveryAllowanceRestore(for player: AVPlayer, requestID: UUID) {
        healthyPlaybackTask?.cancel()
        guard retriedPlaybackRequestID == requestID else { return }
#if DEBUG
        let interval = testHealthyPlaybackInterval ?? Self.healthyPlaybackInterval
#else
        let interval = Self.healthyPlaybackInterval
#endif
        let startedAt = player.currentTime().seconds
        healthyPlaybackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(interval))
            guard let self, !Task.isCancelled,
                  isActive(requestID),
                  self.player === player,
                  player.timeControlStatus == .playing,
                  player.currentTime().seconds > startedAt
            else { return }
            retriedPlaybackRequestID = nil
            recoveryLog("recovery allowance restored requestID=\(requestID)")
        }
    }

    @discardableResult
    private func beginPlaybackRecovery(
        for item: AVPlayerItem,
        requestID: UUID,
        kind: RecoveryKind,
        positionOverride: TimeInterval? = nil
    ) -> Bool {
        let isFallback = kind == .m4aFallback
        guard isActive(requestID),
              let currentPlayer = player,
              currentPlayer.currentItem === item,
              let videoID = currentPlayableTrack?.youtubeVideoID,
              isFallback
                ? m4aOnlyRequestID != requestID && YouTubeHLSAudio.isStream(item)
                : retriedPlaybackRequestID != requestID,
              !isAudioInterrupted,
              completedPlaybackRequestID != requestID
        else { return false }
        RecommendationPlaybackActivity.begin(.retrying)

        let playbackRange = effectivePlaybackRange(for: currentPlayableTrack)
        let position = positionOverride ?? currentPlayer.currentTime().seconds
        let resumeAt = clampedPlaybackTime(
            position.isFinite && position >= 0 ? position : activePlaybackStartTime,
            to: playbackRange
        )
        // Until an item has played, its position is not the intended one yet.
        let isStartup = kind == .startup || (isFallback && !activeItemHasPlayed)
        if !isStartup,
           isNearEffectivePlaybackEnd(position: resumeAt, effectiveEndTime: playbackRange.endTime) {
            return false
        }
        // A paused attempt (e.g. headphones removed mid-load) must stay paused.
        let shouldPlay = state != .paused && (
            isStartup
                || state == .playing
                || currentPlayer.rate > 0
                || currentPlayer.timeControlStatus == .waitingToPlayAtSpecifiedRate
        )

        if isFallback {
            m4aOnlyRequestID = requestID
        } else {
            retriedPlaybackRequestID = requestID
        }
        let retryPosition = isStartup ? activePlaybackStartTime : resumeAt
        if !isStartup { resumePosition = retryPosition }
        recoveryAttempt = RecoveryAttempt(
            requestID: requestID,
            kind: kind,
            resumeAt: retryPosition,
            shouldPlay: shouldPlay
        )
        noteSignalHygiene(isStartup || kind == .m4aFallback ? .hadPlaybackError : .hadStallRecovery)
        recoveryLog("\(isStartup ? "startup recovery" : "midtrack recovery") requestID=\(requestID) videoID=\(videoID) kind=\(kind.rawValue) resumeAt=\(String(format: "%.2f", retryPosition))s shouldPlay=\(shouldPlay)")
        removeCachedStream(for: videoID)
        recoveryLog("evicted cached URL requestID=\(requestID) videoID=\(videoID) reason=\(kind.rawValue)")
        // The copy waiting to repeat this song came from the same link.
        if preparedNextVideoID == videoID { cancelUpcomingPreResolutionObservation() }
        midTrackStallTask?.cancel()
        midTrackStallTask = nil
        clearPlayer(forRecovery: true)
        if kind == .startup {
            updateMetrics { metrics in
                metrics.streamSource = "Fresh resolution after startup failure"
                metrics.streamResolutionTime = nil
                metrics.playerStartTime = nil
                metrics.totalStartTime = nil
            }
        }
        recoveryLog("fresh retry started requestID=\(requestID) videoID=\(videoID)")
        resolveAndStartPlayback(
            videoID: videoID,
            requestID: requestID,
            requestStartedAt: activeRequestStartedAt,
            forceFreshResolution: true,
            retryStartTime: retryPosition,
            shouldPlay: shouldPlay
        )
        return true
    }

    private func handlePlayerFailure(
        _ item: AVPlayerItem,
        videoID: String,
        requestID: UUID,
        requestStartedAt: TimeInterval,
        usedCachedStream: Bool
    ) {
        guard isActive(requestID) else {
            return
        }

        let error = item.error
#if DEBUG
        playbackDiagnosticSnapshot("playerFailure cached=\(usedCachedStream)", requestID: requestID, item: item, player: player)
#endif
        logPlayerItemFailureDiagnostics(for: item, videoID: videoID)
        let nsError = error as NSError?
        let underlying = nsError?.userInfo[NSUnderlyingErrorKey] as? NSError
        Self.failureLogger.error("item failed videoID=\(videoID, privacy: .public) hls=\(YouTubeHLSAudio.isStream(item)) cached=\(usedCachedStream) domain=\(nsError?.domain ?? "none", privacy: .public) code=\(nsError?.code ?? 0) underlying=\(underlying?.domain ?? "none", privacy: .public)/\(underlying?.code ?? 0) httpStatus=\(item.errorLog()?.events.last?.errorStatusCode ?? 0) played=\(self.activeItemHasPlayed)")

        // Recovery waits while interrupted; a fresh stream is fetched when it ends or on Play.
        if isAudioInterrupted {
            recoveryLog("item failed during interruption requestID=\(requestID) videoID=\(videoID); recovery deferred")
            removeCachedStream(for: videoID)
            rememberPlaybackPosition()
            clearPlayer()
            failedDuringInterruptionRequestID = requestID
            state = .paused
            return
        }

        let failedDuringPreparation = startupMetrics?.totalStartTime == nil
        // A stale cached URL is the likelier cause than HLS itself, so re-extract first.
        if usedCachedStream && failedDuringPreparation,
           beginPlaybackRecovery(for: item, requestID: requestID, kind: .startup) {
            return
        }
        if !failedDuringPreparation,
           beginPlaybackRecovery(for: item, requestID: requestID, kind: .midTrackItemFailed) {
            return
        }
        if beginPlaybackRecovery(for: item, requestID: requestID, kind: .m4aFallback) {
            return
        }
        // Some freshly signed URLs are refused; a new one usually is not.
        if failedDuringPreparation,
           beginPlaybackRecovery(for: item, requestID: requestID, kind: .startup) {
            return
        }

        if recoveryAttempt?.requestID == requestID {
            recoveryLog("recovery failed requestID=\(requestID) videoID=\(videoID) stage=playerItem")
            recoveryAttempt = nil
        }
        removeCachedStream(for: videoID)
        cancelUpcomingPreResolutionObservation()
        rememberPlaybackPosition()
        clearPlayer()

        state = .failed("This iPhone couldn’t play the sound YouTube sent. Try again.")
#if os(iOS)
        synchronizeNowPlayingPlaybackState()
#endif
    }

    private func failExhaustedPlaybackRecovery(requestID: UUID, reason: String) {
        guard isActive(requestID), retriedPlaybackRequestID == requestID else { return }
        if let item = player?.currentItem,
           beginPlaybackRecovery(for: item, requestID: requestID, kind: .m4aFallback) {
            return
        }
        let videoID = currentPlayableTrack?.youtubeVideoID ?? "unknown"
        recoveryLog("recovery failed requestID=\(requestID) videoID=\(videoID) reason=\(reason)")
        removeCachedStream(for: videoID)
        cancelUpcomingPreResolutionObservation()
        rememberPlaybackPosition()
        clearPlayer()
        recoveryAttempt = nil
        state = .failed("The sound from YouTube broke off twice. Try again in a moment.")
#if os(iOS)
        synchronizeNowPlayingPlaybackState()
#endif
    }

#if os(iOS)
    private func publishNowPlaying(_ track: PlayableTrack, requestID: UUID) {
        artworkTask?.cancel()
        artworkTask = nil
        let playbackRange = effectivePlaybackRange(for: track)

        var information: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: playbackRange.startTime,
            MPNowPlayingInfoPropertyPlaybackRate: 0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1
        ]

        if let channelTitle = track.channelTitle, !channelTitle.isEmpty {
            information[MPMediaItemPropertyArtist] = channelTitle
        }

        if let duration = intendedPlaybackDuration(for: track) {
            information[MPMediaItemPropertyPlaybackDuration] = duration
        }

        let sourceTrack = currentTrack
        let request = ArtworkLookupRequest(playable: track, track: sourceTrack)
        let customCoverID = sourceTrack?.customCoverID
        let cacheKey = "\(customCoverID?.uuidString ?? "")|\(request.stableViewKey)"

        if let customCoverID, let cover = ArtworkStorage.trackCover(for: customCoverID) {
            let customImage: UIImage
            switch cover {
            case .image(let img): customImage = img
            case .animatedGIF(let img): customImage = img.images?.first ?? img
            }
            let artwork = MPMediaItemArtwork(boundsSize: customImage.size) { _ in customImage }
            cachedArtworkKey = cacheKey
            cachedArtwork = artwork
            information[MPMediaItemPropertyArtwork] = artwork
        } else if cacheKey == cachedArtworkKey, let cachedArtwork {
            information[MPMediaItemPropertyArtwork] = cachedArtwork
        } else if let immediateImage = OfficialArtworkService.shared.cachedImage(for: request, tier: .large) {
            let artwork = MPMediaItemArtwork(boundsSize: immediateImage.size) { _ in immediateImage }
            cachedArtworkKey = cacheKey
            cachedArtwork = artwork
            information[MPMediaItemPropertyArtwork] = artwork
        }

        let nowPlayingCenter = MPNowPlayingInfoCenter.default()
        nowPlayingCenter.nowPlayingInfo = information
        nowPlayingCenter.playbackState = .paused

        guard information[MPMediaItemPropertyArtwork] == nil else {
            return
        }

        artworkTask = Task { [weak self] in
            guard let resolved = await OfficialArtworkService.shared.resolveImage(
                for: request,
                tier: .large,
                priority: .critical
            ) else {
                return
            }
            guard !Task.isCancelled, let self, self.isActive(requestID) else {
                return
            }

            if let match = resolved.match, let track = self.currentTrack {
                OfficialArtworkService.shared.applyResolvedArtwork(match, to: track)
            }

            let image = resolved.image
            let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            cachedArtworkKey = cacheKey
            cachedArtwork = artwork

            var currentInformation = nowPlayingCenter.nowPlayingInfo ?? [:]
            currentInformation[MPMediaItemPropertyArtwork] = artwork
            nowPlayingCenter.nowPlayingInfo = currentInformation
        }
    }

    private func synchronizeNowPlayingPlaybackState() {
        guard !isTrimPreviewActive, currentPlayableTrack != nil else {
            return
        }

        let nowPlayingCenter = MPNowPlayingInfoCenter.default()
        var information = nowPlayingCenter.nowPlayingInfo ?? [:]

        if let player {
            let elapsedTime = player.currentTime().seconds
            if elapsedTime.isFinite, elapsedTime >= 0 {
                let playbackRange = effectivePlaybackRange(for: currentPlayableTrack)
                information[MPNowPlayingInfoPropertyElapsedPlaybackTime] =
                    clampedPlaybackTime(elapsedTime, to: playbackRange)
            }

            if let intendedDuration = intendedPlaybackDuration(for: currentPlayableTrack) {
                information[MPMediaItemPropertyPlaybackDuration] = intendedDuration
            } else if let playerDuration = validDuration(player.currentItem?.duration.seconds) {
                information[MPMediaItemPropertyPlaybackDuration] = playerDuration
            }

            let playbackRate = player.timeControlStatus == .playing ? player.rate : 0
            information[MPNowPlayingInfoPropertyPlaybackRate] = playbackRate
            nowPlayingCenter.playbackState = playbackRate > 0 ? .playing : .paused
        } else {
            information[MPNowPlayingInfoPropertyPlaybackRate] = 0
            nowPlayingCenter.playbackState = .paused
        }

        nowPlayingCenter.nowPlayingInfo = information
    }

    private func clearNowPlaying() {
        artworkTask?.cancel()
        artworkTask = nil

        let nowPlayingCenter = MPNowPlayingInfoCenter.default()
        nowPlayingCenter.playbackState = .stopped
        nowPlayingCenter.nowPlayingInfo = nil
    }

    private func configureRemoteCommands() {
        let commandCenter = MPRemoteCommandCenter.shared()

        commandCenter.playCommand.removeTarget(nil)
        commandCenter.pauseCommand.removeTarget(nil)
        commandCenter.togglePlayPauseCommand.removeTarget(nil)
        commandCenter.nextTrackCommand.removeTarget(nil)
        commandCenter.previousTrackCommand.removeTarget(nil)

        commandCenter.playCommand.isEnabled = true
        commandCenter.pauseCommand.isEnabled = true
        commandCenter.togglePlayPauseCommand.isEnabled = true
        updateRemoteQueueCommands()

        remoteCommandTargets = [
            commandCenter.playCommand.addTarget { [weak self] _ in
                guard let self else {
                    return .noSuchContent
                }

                return self.handleRemotePlayCommand()
            },
            commandCenter.pauseCommand.addTarget { [weak self] _ in
                guard let self else {
                    return .noSuchContent
                }

                return self.handleRemotePauseCommand()
            },
            commandCenter.togglePlayPauseCommand.addTarget { [weak self] _ in
                guard let self else {
                    return .noSuchContent
                }

                return self.handleRemoteTogglePlayPauseCommand()
            },
            commandCenter.nextTrackCommand.addTarget { [weak self] _ in
                guard let self else {
                    return .noSuchContent
                }

                return self.handleRemoteNextCommand()
            },
            commandCenter.previousTrackCommand.addTarget { [weak self] _ in
                guard let self else {
                    return .noSuchContent
                }

                return self.handleRemotePreviousCommand()
            }
        ]
    }

    private func updateRemoteQueueCommands() {
        let commandCenter = MPRemoteCommandCenter.shared()
        commandCenter.nextTrackCommand.isEnabled = !isTrimPreviewActive && hasNextTrack
        commandCenter.previousTrackCommand.isEnabled = !isTrimPreviewActive && hasPreviousTrack
    }

    private func handleRemotePlayCommand() -> MPRemoteCommandHandlerStatus {
        guard !isTrimPreviewActive, currentPlayableTrack != nil else {
            return .noSuchContent
        }

        switch state {
        case .paused:
            resume()
        case .failed, .idle:
            restartCurrentPlayback()
        case .resolving, .loading, .playing:
            break
        }

        return .success
    }

    private func handleRemotePauseCommand() -> MPRemoteCommandHandlerStatus {
        activeInterruptionContext = nil
        guard !isTrimPreviewActive, currentPlayableTrack != nil else {
            return .noSuchContent
        }

        switch state {
        case .playing:
            pause()
            return .success
        case .paused:
            return .success
        case .idle, .resolving, .loading, .failed:
            return .commandFailed
        }
    }

    private func handleRemoteTogglePlayPauseCommand() -> MPRemoteCommandHandlerStatus {
        guard !isTrimPreviewActive, currentPlayableTrack != nil else {
            return .noSuchContent
        }

        switch state {
        case .playing:
            pause()
        case .paused:
            resume()
        case .failed, .idle:
            restartCurrentPlayback()
        case .resolving, .loading:
            return .commandFailed
        }

        return .success
    }

    private func handleRemoteNextCommand() -> MPRemoteCommandHandlerStatus {
        guard !isTrimPreviewActive, currentPlayableTrack != nil else {
            return .noSuchContent
        }

        guard hasNextTrack else {
            return .commandFailed
        }

        nextTrack()
        return .success
    }

    private func handleRemotePreviousCommand() -> MPRemoteCommandHandlerStatus {
        guard !isTrimPreviewActive, currentPlayableTrack != nil else {
            return .noSuchContent
        }

        guard hasPreviousTrack else {
            return .commandFailed
        }

        previousTrack()
        return .success
    }

#endif

    private func restartCurrentPlayback(with preparedPlayback: PreparedNextPlayback? = nil) {
        if currentTrack != nil {
            startCurrentQueueTrack(preparedPlayback: preparedPlayback, resumeAt: resumePosition)
        } else if let currentPlayableTrack {
            startPlaybackContext(
                currentPlayableTrack, persistentTrack: nil, preparedPlayback: preparedPlayback, resumeAt: resumePosition
            )
        }
    }

    /// A repeat starts from the copy prepared while the song played; without one it is a full restart.
    private func repeatCurrentTrack() {
        var preparedPlayback: PreparedNextPlayback?
        if let currentIndex, queue.indices.contains(currentIndex) {
            let track = queue[currentIndex]
            // The trim may have been edited meanwhile; the copy still has the old one.
            if preparedNextPlayback?.playbackRange == effectivePlaybackRange(for: PlayableTrack(track: track)) {
                preparedPlayback = takePreparedNextPlayback(
                    queueIndex: currentIndex, track: track, videoID: normalizedVideoID(track.youtubeVideoID)
                )
            }
        }
        cancelUpcomingPreResolutionObservation()
        restartCurrentPlayback(with: preparedPlayback)
    }

    private func rememberPlaybackPosition() {
        guard let position = player?.currentTime().seconds, position.isFinite, position > 0 else { return }
        resumePosition = position
    }

    private func intendedPlaybackDuration(for track: PlayableTrack?) -> TimeInterval? {
        validDuration(track?.duration)
    }

    private func effectivePlaybackRange(
        for track: PlayableTrack?
    ) -> EffectivePlaybackRange {
        guard let track else {
            return EffectivePlaybackRange(startTime: 0, endTime: nil)
        }

        if
            let trimPreviewRange,
            trimPreviewRange.track === currentTrack,
            normalizedVideoID(track.youtubeVideoID)
                == normalizedVideoID(trimPreviewRange.track.youtubeVideoID)
        {
            return trimPreviewRange.range
        }

        let authoritativeDuration = validDuration(track.duration)
        if authoritativeDuration == nil {
            timingLog("effectivePlaybackRange: track \"\(track.title)\" (\(track.youtubeVideoID)) has nil or invalid duration: \(String(describing: track.duration))")
        }
        let effectiveDuration = authoritativeDuration ?? temporaryValidatedUIDuration
        let fullTrackRange = EffectivePlaybackRange(startTime: 0, endTime: effectiveDuration)
        guard let effectiveDuration else {
            return fullTrackRange
        }

        let startTime = track.playbackStartTime ?? 0
        let endTime = track.playbackEndTime ?? effectiveDuration
        return validatedPlaybackRange(
            startTime: startTime,
            endTime: endTime,
            authoritativeDuration: effectiveDuration
        ) ?? fullTrackRange
    }

    private func validatedPlaybackRange(
        startTime: TimeInterval,
        endTime: TimeInterval,
        authoritativeDuration: TimeInterval?
    ) -> EffectivePlaybackRange? {
        guard
            let authoritativeDuration = validDuration(authoritativeDuration),
            startTime.isFinite,
            endTime.isFinite,
            startTime >= 0,
            startTime < endTime,
            endTime <= authoritativeDuration
        else {
            return nil
        }

        return EffectivePlaybackRange(startTime: startTime, endTime: endTime)
    }

    private func validDuration(_ duration: TimeInterval?) -> TimeInterval? {
        guard let duration, duration.isFinite, duration > 0 else {
            return nil
        }

        return duration
    }

    private func clampedPlaybackTime(
        _ time: TimeInterval,
        to playbackRange: EffectivePlaybackRange
    ) -> TimeInterval {
        var clampedTime = max(time, playbackRange.startTime)
        if let endTime = playbackRange.endTime {
            clampedTime = min(clampedTime, endTime)
        }

        return clampedTime
    }

    private func pendingTrimPreviewStartTime(
        for track: Track?,
        in playbackRange: EffectivePlaybackRange
    ) -> TimeInterval {
        guard
            let track,
            let pendingTrimPreviewStartTime,
            pendingTrimPreviewStartTime.track === track
        else {
            return playbackRange.startTime
        }

        self.pendingTrimPreviewStartTime = nil
        return clampedPlaybackTime(pendingTrimPreviewStartTime.time, to: playbackRange)
    }

    private func applyEffectiveEndTime(
        to item: AVPlayerItem,
        playbackRange: EffectivePlaybackRange
    ) {
        guard let endTime = playbackRange.endTime else {
            return
        }

        item.forwardPlaybackEndTime = CMTime(
            seconds: endTime,
            preferredTimescale: 600
        )
    }

    private func updateActivePlaybackRange(_ playbackRange: EffectivePlaybackRange) {
        guard
            let player,
            let item = player.currentItem,
            let requestID = activeRequestID
        else {
            return
        }

        applyEffectiveEndTime(to: item, playbackRange: playbackRange)
        item.preferredForwardBufferDuration =
            PlaybackBufferPolicy.activeForwardBuffer(for: preResolutionConditions)
        installPlaybackBoundaryObserver(
            on: player,
            item: item,
            playbackRange: playbackRange,
            requestID: requestID
        )

        if isTrimPreviewActive, let track = trimPreviewRange?.track {
            let currentTime = currentPlaybackTime ?? trimPreviewTime ?? playbackRange.startTime
            let clampedTime = clampedPlaybackTime(currentTime, to: playbackRange)
            trimPreviewTime = clampedTime

            if let endTime = playbackRange.endTime, currentTime > endTime {
                pauseActiveTrimPreview()
                seekTrimPreview(for: track, to: endTime)
            } else if currentTime < playbackRange.startTime {
                seekTrimPreview(for: track, to: playbackRange.startTime)
            }
        } else if let currentPlaybackTime {
            let clampedTime = clampedPlaybackTime(currentPlaybackTime, to: playbackRange)
            if abs(currentPlaybackTime - clampedTime) > 0.05 {
                seek(to: clampedTime)
            }
        }

#if os(iOS)
        synchronizeNowPlayingPlaybackState()
#endif
    }

    private func installPlaybackBoundaryObserver(
        on player: AVPlayer,
        item: AVPlayerItem,
        playbackRange: EffectivePlaybackRange,
        requestID: UUID
    ) {
        if let playbackBoundaryObserver {
            player.removeTimeObserver(playbackBoundaryObserver)
            self.playbackBoundaryObserver = nil
        }

        guard let effectiveEndTime = playbackRange.endTime else {
            return
        }

        timingLog("installing boundary observer at \(effectiveEndTime)s for request=\(requestID)")
        let managerReference = WeakReference(self)
        let itemReference = WeakReference(item)
        let boundaryTime = CMTime(seconds: effectiveEndTime, preferredTimescale: 600)
        playbackBoundaryObserver = player.addBoundaryTimeObserver(
            forTimes: [NSValue(time: boundaryTime)],
            queue: .main
        ) { [managerReference, itemReference] in
            Task { @MainActor in
                guard
                    let self = managerReference.value,
                    let item = itemReference.value
                else {
                    return
                }

                let currentPos = self.player?.currentTime().seconds ?? -1
                self.endLog("boundary observer fired at \(effectiveEndTime)s for request=\(requestID) itemCurrentTime=\(currentPos)s isActive=\(self.isActive(requestID))")
                self.handlePlaybackCompletion(for: item, requestID: requestID, source: .boundary)
            }
        }
    }

    private func installTrimPreviewTimeObserver(
        on player: AVPlayer,
        playbackRange: EffectivePlaybackRange,
        requestID: UUID
    ) {
        removeTrimPreviewTimeObserver()

        let managerReference = WeakReference(self)
        let playerReference = WeakReference(player)
        let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
        let token = player.addPeriodicTimeObserver(
            forInterval: interval,
            queue: .main
        ) { [managerReference, playerReference] time in
            Task { @MainActor in
                guard
                    let self = managerReference.value,
                    let observedPlayer = playerReference.value,
                    self.isTrimPreviewActive,
                    self.isActive(requestID),
                    self.player === observedPlayer,
                    time.seconds.isFinite
                else {
                    return
                }

                let currentRange = self.trimPreviewRange?.range ?? playbackRange
                self.trimPreviewTime = self.clampedPlaybackTime(
                    time.seconds,
                    to: currentRange
                )
            }
        }

        trimPreviewTimeObserver = (player, token)
    }

    private func removeTrimPreviewTimeObserver() {
        guard let trimPreviewTimeObserver else {
            return
        }

        trimPreviewTimeObserver.player.removeTimeObserver(trimPreviewTimeObserver.token)
        self.trimPreviewTimeObserver = nil
    }

    private func pauseActiveTrimPreview(atEnd: Bool = false) {
        guard isTrimPreviewActive else {
            return
        }

        player?.pause()
        if
            atEnd,
            let endTime = trimPreviewRange?.range.endTime
        {
            trimPreviewTime = endTime
        } else if
            let currentPlaybackTime,
            let playbackRange = trimPreviewRange?.range
        {
            trimPreviewTime = clampedPlaybackTime(
                currentPlaybackTime,
                to: playbackRange
            )
        }
        state = .paused
    }

    private func endActiveTrimPreviewIfNeeded() {
        guard let track = trimPreviewRange?.track else {
            return
        }

        endTrimPreview(for: track)
    }

    private func isNearEffectivePlaybackEnd(
        position: TimeInterval,
        effectiveEndTime: TimeInterval?,
        tolerance: TimeInterval = 2.0
    ) -> Bool {
        guard let effectiveEndTime, effectiveEndTime > 0, position.isFinite, position >= 0 else {
            return false
        }
        return position >= (effectiveEndTime - tolerance)
    }

    func isPlausibleItemDuration(
        _ duration: TimeInterval?,
        seekableRanges: [CMTimeRange] = []
    ) -> Bool {
        guard let duration, duration.isFinite, duration > 0 else {
            return false
        }
        if duration > 86400 {
            return false
        }
        if let lastRange = seekableRanges.last {
            let seekableEnd = lastRange.end.seconds
            if seekableEnd > 30, duration > seekableEnd * 1.8 {
                return false
            }
        }
        return true
    }

    private func cancelPendingCompletionFallbacks(reason: String = "cancelled") {
        if stallFallbackTask != nil {
            endLog("cancelPendingCompletionFallbacks: cancelling stall fallback (\(reason))")
            stallFallbackTask?.cancel()
            stallFallbackTask = nil
        }
        if timingFallbackTask != nil {
            endLog("cancelPendingCompletionFallbacks: cancelling timing fallback (\(reason))")
            timingFallbackTask?.cancel()
            timingFallbackTask = nil
        }
    }

    private func handlePlaybackStalled(for item: AVPlayerItem, requestID: UUID) {
        let currentPos = player?.currentTime().seconds ?? -1
        let playbackRange = effectivePlaybackRange(for: currentPlayableTrack)
        let effectiveEnd = playbackRange.endTime

        let isNearEOF = isNearEffectivePlaybackEnd(
            position: currentPos,
            effectiveEndTime: effectiveEnd,
            tolerance: nearEOFTolerance
        )

        endLog("AVPlayerItemPlaybackStalled: request=\(requestID) currentPos=\(currentPos)s effectiveEnd=\(String(describing: effectiveEnd))s isNearEOF=\(isNearEOF)")

        guard isNearEOF else {
            endLog("Playback stall not near EOF; allowing brief buffering recovery")
            startStallMonitor(for: item, requestID: requestID)
            return
        }

        stallFallbackTask?.cancel()
        stallFallbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((self?.stallGracePeriod ?? 2.5) * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            guard self.isActive(requestID), self.player?.currentItem === item else { return }
            guard self.completedPlaybackRequestID != requestID else { return }
            guard self.state != .paused, !self.isAudioInterrupted else { return }

            // `rate` stays 1 while AVPlayer is only waiting, so it proves nothing.
            if self.player?.timeControlStatus == .playing {
                self.endLog("Stall fallback cancelled: playback recovered during grace period")
                return
            }

            self.endLog("Stall fallback triggered after \(self.stallGracePeriod)s grace period near EOF")
            self.handlePlaybackCompletion(
                for: item,
                requestID: requestID,
                source: .stalledFallback
            )
        }
    }

    private func handleFailedToEnd(
        for item: AVPlayerItem,
        requestID: UUID,
        position: TimeInterval,
        effectiveEnd: TimeInterval?
    ) {
        if isNearEffectivePlaybackEnd(
            position: position,
            effectiveEndTime: effectiveEnd,
            tolerance: nearEOFTolerance
        ) {
            endLog("Failed-to-end within near-EOF tolerance -> natural completion")
            handlePlaybackCompletion(for: item, requestID: requestID, source: .failedToEnd)
        } else {
            endLog("Failed-to-end away from EOF -> bounded recovery")
            if !beginPlaybackRecovery(
                for: item,
                requestID: requestID,
                kind: .midTrackFailedToEnd,
                positionOverride: position
            ), retriedPlaybackRequestID == requestID {
                failExhaustedPlaybackRecovery(requestID: requestID, reason: "failed to play to end again")
            }
        }
    }

    private func scheduleNearEndTimingFallbackIfNeeded(
        for player: AVPlayer,
        item: AVPlayerItem?,
        requestID: UUID
    ) {
        guard
            let item,
            isActive(requestID),
            self.player === player,
            player.currentItem === item,
            !isAudioInterrupted,
            !isTrimPreviewActive,
            completedPlaybackRequestID != requestID,
            state != .paused
        else {
            return
        }

        let currentPos = player.currentTime().seconds
        guard currentPos.isFinite, currentPos >= 0 else { return }

        let playbackRange = effectivePlaybackRange(for: currentPlayableTrack)
        let effectiveEnd = playbackRange.endTime

        // A very short range that is still starting must not count as finished.
        guard currentPos > playbackRange.startTime + 0.05, isNearEffectivePlaybackEnd(
            position: currentPos,
            effectiveEndTime: effectiveEnd,
            tolerance: nearEOFTolerance
        ) else {
            return
        }

        endLog("Scheduling near-end timing safety net fallback: pos=\(currentPos)s effectiveEnd=\(String(describing: effectiveEnd))s gracePeriod=\(timingFallbackGracePeriod)s")

        timingFallbackTask?.cancel()
        timingFallbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((self?.timingFallbackGracePeriod ?? 1.5) * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            guard self.isActive(requestID), self.player === player, player.currentItem === item else { return }
            guard self.completedPlaybackRequestID != requestID else { return }
            guard self.state != .paused, !self.isAudioInterrupted else { return }

            if player.timeControlStatus == .playing {
                self.endLog("Timing safety net cancelled: playback resumed during grace period")
                return
            }

            self.endLog("Timing safety net triggered after \(self.timingFallbackGracePeriod)s near EOF (pos=\(currentPos)s, effectiveEnd=\(String(describing: effectiveEnd))s)")
            self.handlePlaybackCompletion(
                for: item,
                requestID: requestID,
                source: .timingFallback
            )
        }
    }

    private func handlePlaybackCompletion(
        for item: AVPlayerItem,
        requestID: UUID,
        source: PlaybackCompletionSource
    ) {
        let currentPos = player?.currentTime().seconds ?? -1
        let playbackRange = effectivePlaybackRange(for: currentPlayableTrack)
        let effectiveEnd = playbackRange.endTime
        let videoID = currentPlayableTrack?.youtubeVideoID ?? "none"

        endLog("handlePlaybackCompletion entered: source=\(source.rawValue) requestID=\(requestID) videoID=\(videoID) currentPos=\(currentPos)s effectiveEnd=\(String(describing: effectiveEnd))s isActive=\(isActive(requestID)) itemMatch=\(player?.currentItem === item)")

        guard isActive(requestID), player?.currentItem === item else {
            endLog("handlePlaybackCompletion dropped: stale request or item mismatch (isActive=\(isActive(requestID)), currentItemMatch=\(player?.currentItem === item))")
            return
        }

        guard completedPlaybackRequestID != requestID else {
            endLog("handlePlaybackCompletion ignored: completion already handled for requestID=\(requestID) (attempted source=\(source.rawValue))")
            return
        }

        completedPlaybackRequestID = requestID
        cancelPendingCompletionFallbacks(reason: "completion accepted")
        resumePosition = nil

        endLog("handlePlaybackCompletion accepted: source=\(source.rawValue) for videoID=\(videoID)")

        if isTrimPreviewActive {
            lifecycleLog("pausing active trim preview at end")
            pauseActiveTrimPreview(atEnd: true)
            return
        }

        if repeatMode == .one {
            advanceLog("repeatMode == .one, restarting current playback")
            queueLog("repeating current track")
            repeatCurrentTrack()
            return
        }

        advanceLog("handlePlaybackCompletion checking advance: hasNextTrack=\(hasNextTrack), currentIndex=\(String(describing: currentIndex)), queueCount=\(queue.count), origin=\(String(describing: playbackOrigin))")
        if hasNextTrack {
            advanceToNextTrack(reason: .naturalCompletion)
        } else {
            advanceLog("final item completed (hasNextTrack=false); keeping queue")
            pendingListeningHistoryOutcome = .naturalCompletion
            finishQueueAtEnd()
        }
    }

    /// Reaching the end is not Stop: the queue and last song stay, paused at its
    /// start. Radio gets one bounded chance to add a next song and carry on.
    private func finishQueueAtEnd() {
        cancelUpcomingPreResolutionObservation()
        invalidateCurrentRequest()
        clearPlayer()
        resumePosition = nil
        state = .paused
#if os(iOS)
        synchronizeNowPlayingPlaybackState()
#endif
        guard let sessionID = recommendationSessionID,
              let radioSession = recommendationRadioSession,
              radioSession.id == sessionID,
              let seed = currentPlayableTrack
        else {
            try? AVAudioSession.sharedInstance().setActive(false)
            return
        }
#if DEBUG
        if let testRadioRefill { testRadioRefill() } else {
            beginRecommendationReservoirRefill(sessionID: sessionID, epochID: radioSession.epoch.id, seed: seed)
        }
        let limit = testRadioContinuationLimit ?? Self.radioContinuationLimit
#else
        beginRecommendationReservoirRefill(sessionID: sessionID, epochID: radioSession.epoch.id, seed: seed)
        let limit = Self.radioContinuationLimit
#endif
        advanceLog("waiting up to \(limit)s for Radio to add a next song")
#if os(iOS)
        // The audio session stays active so playback can start again while locked.
        radioContinuationBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "RadioContinuation") {
            [weak self] in self?.endRadioContinuationWait(deactivateAudio: true)
        }
#endif
        radioContinuationTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(limit))
            guard !Task.isCancelled, let self else { return }
            advanceLog("Radio added nothing in time; staying paused at the end")
            endRadioContinuationWait(deactivateAudio: true)
        }
    }

    private func endRadioContinuationWait(deactivateAudio: Bool = false) {
        guard radioContinuationTask != nil else { return }
        radioContinuationTask?.cancel()
        radioContinuationTask = nil
        if deactivateAudio, player == nil {
            try? AVAudioSession.sharedInstance().setActive(false)
        }
#if os(iOS)
        if radioContinuationBackgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(radioContinuationBackgroundTask)
            radioContinuationBackgroundTask = .invalid
        }
#endif
    }

    private func hydrateTrackDurationIfNeeded(
        for track: Track?,
        playableTrack: PlayableTrack,
        requestID: UUID
    ) {
        let videoID = normalizedVideoID(playableTrack.youtubeVideoID)
        guard !videoID.isEmpty else { return }

        if let cached = authoritativeMetadataByVideoID[videoID],
           validDuration(track?.duration) == nil || track?.thumbnailURL == nil {
            applyHydratedMetadata(
                cached, videoID: videoID,
                tracks: track.map { [$0] } ?? [],
                playbackRequestIDs: [requestID]
            )
            return
        }
        if let currentDuration = validDuration(track?.duration) {
            endLog("hydrateTrackDurationIfNeeded: duration already known (\(currentDuration)s) for \(videoID)")
            return
        }
        if track == nil, validDuration(playableTrack.duration) != nil { return }

        if var flight = metadataHydrationFlights[videoID] {
            if let track, !flight.tracks.contains(where: { $0 === track }) {
                flight.tracks.append(track)
            }
            flight.playbackRequestIDs.insert(requestID)
            metadataHydrationFlights[videoID] = flight
            endLog("Joining metadata hydration for \(videoID)")
            return
        }

        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let metadata: YouTubeMetadata
#if DEBUG
                if let provider = self.testMetadataProvider {
                    metadata = try await provider(videoID)
                } else {
                    metadata = try await self.metadataClient.metadata(for: videoID)
                }
#else
                metadata = try await self.metadataClient.metadata(for: videoID)
#endif
                guard let flight = self.metadataHydrationFlights.removeValue(forKey: videoID) else { return }
                self.applyHydratedMetadata(
                    metadata, videoID: videoID,
                    tracks: flight.tracks,
                    playbackRequestIDs: flight.playbackRequestIDs
                )
            } catch is CancellationError {
                self.metadataHydrationFlights[videoID] = nil
            } catch {
                self.metadataHydrationFlights[videoID] = nil
                self.endLog("Metadata hydration failed for \(videoID): \(error.localizedDescription)")
            }
        }
        metadataHydrationFlights[videoID] = MetadataHydrationFlight(
            task: task,
            tracks: track.map { [$0] } ?? [],
            playbackRequestIDs: [requestID]
        )
    }

    private func applyHydratedMetadata(
        _ metadata: YouTubeMetadata,
        videoID: String,
        tracks: [Track],
        playbackRequestIDs: Set<UUID>
    ) {
        let authoritativeDuration = validDuration(metadata.duration)
        guard authoritativeDuration != nil || metadata.thumbnailURL != nil else {
            endLog("Hydration returned no valid duration or artwork for \(videoID)")
            return
        }
        if authoritativeDuration != nil {
            if authoritativeMetadataByVideoID[videoID] == nil {
                authoritativeMetadataOrder.append(videoID)
            }
            authoritativeMetadataByVideoID[videoID] = metadata
            if authoritativeMetadataOrder.count > 64 {
                let oldest = authoritativeMetadataOrder.removeFirst()
                authoritativeMetadataByVideoID[oldest] = nil
            }
        }

        for track in tracks where normalizedVideoID(track.youtubeVideoID) == videoID {
            if let authoritativeDuration { track.duration = authoritativeDuration }
            if let thumbnailURL = metadata.thumbnailURL { track.thumbnailURL = thumbnailURL }
            track.metadataLastRefreshed = .now
            do {
                try track.modelContext?.save()
            } catch {
                #if DEBUG
                endLog("Could not persist hydrated metadata for \(videoID): \(error)")
                #endif
            }
        }

        guard let activeRequestID,
              playbackRequestIDs.contains(activeRequestID),
              isActive(activeRequestID),
              normalizedVideoID(currentPlayableTrack?.youtubeVideoID ?? "") == videoID,
              let updatedPlayable = currentPlayableTrack
        else { return }

        if authoritativeDuration != nil { temporaryValidatedUIDuration = nil }
        currentPlayableTrack = PlayableTrack(
            youtubeVideoID: updatedPlayable.youtubeVideoID,
            title: updatedPlayable.title,
            channelTitle: updatedPlayable.channelTitle,
            thumbnailURL: metadata.thumbnailURL ?? updatedPlayable.thumbnailURL,
            duration: authoritativeDuration ?? updatedPlayable.duration,
            playbackStartTime: updatedPlayable.playbackStartTime,
            playbackEndTime: updatedPlayable.playbackEndTime,
            originalTitle: updatedPlayable.originalTitle,
            originalChannel: updatedPlayable.originalChannel
        )
        if authoritativeDuration != nil {
            updateActivePlaybackRange(effectivePlaybackRange(for: currentPlayableTrack))
        }
#if os(iOS)
        if let currentPlayableTrack {
            publishNowPlaying(currentPlayableTrack, requestID: activeRequestID)
            synchronizeNowPlayingPlaybackState()
        }
#endif
        endLog("Active playback metadata updated for \(videoID)")
    }

#if DEBUG
    private func logDurationDiagnostics(
        for item: AVPlayerItem,
        videoID: String,
        trackDuration: TimeInterval?,
        requestID: UUID
    ) {
        let itemDuration = validDuration(item.duration.seconds)
        let seekableRanges = seekableTimeRangesDescription(for: item)

        Task { [weak self] in
            let assetTime = try? await item.asset.load(.duration)

            guard
                let self,
                isActive(requestID),
                player?.currentItem === item
            else {
                return
            }

            let assetDuration = assetTime.flatMap { self.validDuration($0.seconds) }
            self.timingLog(
                "Duration diagnostics for \(videoID): "
                    + "Track.duration=\(self.durationDescription(trackDuration)), "
                    + "AVPlayerItem.duration=\(self.durationDescription(itemDuration)), "
                    + "asset.duration=\(self.durationDescription(assetDuration)), "
                    + "seekableTimeRanges=\(seekableRanges)"
            )
            log(
                "Duration diagnostics for \(videoID): "
                    + "Track.duration=\(durationDescription(trackDuration)), "
                    + "AVPlayerItem.duration=\(durationDescription(itemDuration)), "
                    + "asset.duration=\(durationDescription(assetDuration)), "
                    + "seekableTimeRanges=\(seekableRanges)"
            )

            if
                let trackDuration = validDuration(trackDuration),
                let itemDuration,
                abs(itemDuration - trackDuration) > 2
            {
                self.timingLog(
                    "Duration mismatch for \(videoID): Track.duration=\(self.durationDescription(trackDuration)) vs AVPlayerItem.duration=\(self.durationDescription(itemDuration))"
                )
                log(
                    "Duration mismatch for \(videoID); using Track.duration "
                        + "\(durationDescription(trackDuration)) as the playback boundary"
                )
            } else if trackDuration == nil {
                self.timingLog("Track.duration is nil for \(videoID), relying entirely on item duration (\(self.durationDescription(itemDuration)))")
            }
        }
    }

    private func seekableTimeRangesDescription(for item: AVPlayerItem) -> String {
        let ranges = item.seekableTimeRanges.compactMap { value -> String? in
            let range = value.timeRangeValue
            let start = range.start.seconds
            let duration = range.duration.seconds
            guard start.isFinite, duration.isFinite, duration >= 0 else {
                return nil
            }

            return String(format: "%.3f...%.3f s", start, start + duration)
        }

        return ranges.isEmpty ? "none" : "[\(ranges.joined(separator: ", "))]"
    }

    private func durationDescription(_ duration: TimeInterval?) -> String {
        guard let duration else {
            return "unavailable"
        }

        return String(format: "%.3f s", duration)
    }

    private func logSelectedStream(
        videoID: String,
        diagnostics: StreamDiagnostics?,
        source: StreamResolutionSource
    ) {
        let fileExtension = diagnostics?.fileExtension ?? "unavailable"
        let audioBitrate = diagnostics?.audioBitrate.map { "\($0) bps" } ?? "unavailable"

        log(
            "Selected audio stream for \(videoID): "
                + "source=\(source.rawValue), "
                + "itag=\(diagnostics?.itag.map(String.init) ?? "unavailable"), "
                + "fileExtension=\(fileExtension), "
                + "mime=\(diagnostics?.mimeType ?? "unavailable"), "
                + "codec=\(diagnostics?.codec ?? "unavailable"), "
                + "audioBitrate=\(audioBitrate), "
                + "contentLength=\(diagnostics?.contentLength.map(String.init) ?? "unavailable"), "
                + "urlDuration=\(diagnostics?.approximateDuration.map { String(format: "%.3f", $0) } ?? "unavailable"), "
                + "urlExpiryRemaining=\(diagnostics?.expiresAt.map { String(format: "%.0f", $0.timeIntervalSinceNow) } ?? "unavailable")s"
        )
    }

    private func streamAgeDescription(for videoID: String) -> String {
        guard let cachedStream = resolvedStreamCache[videoID] else {
            return "metadata-unavailable"
        }
        let diagnostics = cachedStream.diagnostics
        let age = Date.now.timeIntervalSince(cachedStream.resolvedAt)
        let expiry = cachedStream.expiresAt.map {
            String(format: "%.0f", $0.timeIntervalSinceNow)
        } ?? "unavailable"
        return "source=\(diagnostics.source.rawValue) originResolutionID=\(diagnostics.resolutionID) age=\(String(format: "%.1f", age))s expiresIn=\(expiry)s itag=\(diagnostics.itag.map(String.init) ?? "unavailable")"
    }

    private func playbackDiagnosticURLAvailable(
        _ url: URL,
        videoID: String,
        requestID: UUID,
        source: String
    ) {
        guard playbackTrace?.requestID == requestID else { return }
        playbackTrace?.urlAvailableAt = currentTime
        let expiry = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "expire" })?.value
            .flatMap(TimeInterval.init)
            .map { String(format: "%.0f", $0 - Date.now.timeIntervalSince1970) } ?? "unavailable"
        playbackDiagnostic(
            "T0 urlAvailable source=\(source) host=\(url.host ?? "unavailable") "
                + "expiresIn=\(expiry)s \(streamAgeDescription(for: videoID))",
            requestID: requestID
        )
    }

    private func playbackDiagnostic(_ event: String, requestID: UUID) {
        guard let trace = playbackTrace, trace.requestID == requestID else { return }
        print("[PlaybackProbe] requestID=\(requestID) videoID=\(trace.videoID) +\(String(format: "%.3f", currentTime - trace.startedAt))s \(event)")
    }

    private func playbackDiagnosticPlayRequested(_ player: AVPlayer, requestID: UUID) {
        guard playbackTrace?.requestID == requestID else { return }
        playbackTrace?.playRequestedAt = currentTime
        playbackTrace?.playPosition = player.currentTime().seconds
        playbackDiagnostic("T7 playRequested position=\(player.currentTime().seconds)s status=\(player.timeControlStatus.rawValue)", requestID: requestID)
    }

    private func bufferDescription(for item: AVPlayerItem) -> String {
        let ranges = item.loadedTimeRanges.compactMap { value -> String? in
            let range = value.timeRangeValue
            let start = range.start.seconds
            let end = range.end.seconds
            guard start.isFinite, end.isFinite else { return nil }
            return String(format: "%.2f..%.2f", start, end)
        }
        return "likely=\(item.isPlaybackLikelyToKeepUp) empty=\(item.isPlaybackBufferEmpty) full=\(item.isPlaybackBufferFull) loaded=[\(ranges.joined(separator: ","))]"
    }

    private func playbackDiagnosticSnapshot(
        _ event: String,
        requestID: UUID,
        item: AVPlayerItem?,
        player: AVPlayer?
    ) {
        guard let item, let player else { return }
        let error = item.error as NSError?
        let end = item.forwardPlaybackEndTime.seconds
        let transport = "itemStatus=\(item.status.rawValue) playerStatus=\(player.status.rawValue) "
            + "timeControl=\(player.timeControlStatus.rawValue) rate=\(player.rate) "
            + "waiting=\(player.reasonForWaitingToPlay?.rawValue ?? "none")"
        let timing = "position=\(player.currentTime().seconds)s itemDuration=\(item.duration.seconds)s "
            + "trackDuration=\(currentPlayableTrack?.duration.map { String($0) } ?? "unavailable")s "
            + "forwardEnd=\(end.isFinite ? String(end) : "nonfinite")s"
        let failure = "errorDomain=\(error.map { Self.redactedDiagnosticText($0.domain) } ?? "none") "
            + "errorCode=\(error?.code ?? 0)"
        let access: String
        if let event = item.accessLog()?.events.last {
            access = "observedBitrate=\(event.observedBitrate) indicatedBitrate=\(event.indicatedBitrate) "
                + "startupTime=\(event.startupTime)s mediaRequests=\(event.numberOfMediaRequests) "
                + "wwanRequests=\(event.mediaRequestsWWAN) bytes=\(event.numberOfBytesTransferred) "
                + "stalls=\(event.numberOfStalls) transferDuration=\(event.transferDuration)s "
                + "serverAddressChanges=\(event.numberOfServerAddressChanges)"
        } else {
            access = "accessLog=none"
        }
        playbackDiagnostic(
            "snapshot event=\(event) network=\(diagnosticNetworkPath) \(timing) \(transport) \(bufferDescription(for: item)) \(access) \(failure)",
            requestID: requestID
        )
    }

    private func installPlaybackDiagnostics(
        on player: AVPlayer,
        item: AVPlayerItem,
        requestID: UUID
    ) {
        let managerReference = WeakReference(self)
        let itemReference = WeakReference(item)
        itemLoadedTimeRangesObservation = item.observe(\.loadedTimeRanges, options: [.new]) { _, _ in
            Task { @MainActor in
                guard let self = managerReference.value,
                      let item = itemReference.value,
                      self.isActive(requestID),
                      self.player === player,
                      player.currentItem === item,
                      var trace = self.playbackTrace,
                      trace.requestID == requestID,
                      trace.firstBufferedAt == nil,
                      item.loadedTimeRanges.contains(where: {
                          let duration = $0.timeRangeValue.duration.seconds
                          return duration.isFinite && duration > 0.05
                      }) else { return }
                trace.firstBufferedAt = self.currentTime
                self.playbackTrace = trace
                self.playbackDiagnostic("Tbuffer firstLoadedRange \(self.bufferDescription(for: item))", requestID: requestID)
            }
        }
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        let token = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
            Task { @MainActor in
                guard let self = managerReference.value,
                      let item = itemReference.value,
                      self.isActive(requestID),
                      self.player === player,
                      player.currentItem === item else { return }
                let now = self.currentTime
                if var trace = self.playbackTrace, trace.requestID == requestID {
                    if trace.firstAdvanceAt == nil,
                       let startPosition = trace.playPosition,
                       time.seconds.isFinite,
                       time.seconds > startPosition + 0.05 {
                        trace.firstAdvanceAt = now
                        self.playbackTrace = trace
                        self.playbackDiagnostic(
                            "T9 firstTimeAdvance position=\(time.seconds)s "
                                + "afterT7=\(trace.playRequestedAt.map { String(format: "%.3f", now - $0) } ?? "unavailable")s "
                                + "afterT8=\(trace.playingAt.map { String(format: "%.3f", now - $0) } ?? "unavailable")s",
                            requestID: requestID
                        )
                        self.playbackDiagnosticSnapshot("firstAdvance", requestID: requestID, item: item, player: player)
                    } else if now - trace.lastSnapshotAt >= 2 {
                        trace.lastSnapshotAt = now
                        self.playbackTrace = trace
                        self.playbackDiagnosticSnapshot("periodic", requestID: requestID, item: item, player: player)
                    }
                }
            }
        }
        playbackDiagnosticTimeObserver = (player, token)

        for name in [Notification.Name.AVPlayerItemNewErrorLogEntry, .AVPlayerItemNewAccessLogEntry] {
            let observer = NotificationCenter.default.addObserver(forName: name, object: item, queue: .main) { _ in
                Task { @MainActor in
                    guard let self = managerReference.value,
                          let item = itemReference.value,
                          self.isActive(requestID),
                          self.player?.currentItem === item else { return }
                    self.playbackDiagnosticSnapshot(
                        name == .AVPlayerItemNewErrorLogEntry ? "newErrorLog" : "newAccessLog",
                        requestID: requestID,
                        item: item,
                        player: self.player
                    )
                    self.logPlayerItemAccessDiagnostics(for: item, requestID: requestID)
                    if name == .AVPlayerItemNewErrorLogEntry {
                        self.logPlayerItemFailureDiagnostics(for: item, videoID: self.currentPlayableTrack?.youtubeVideoID ?? "unavailable")
                    }
                }
            }
            playbackDiagnosticLogObservers.append(observer)
        }
    }

    private func logPlayerItemAccessDiagnostics(for item: AVPlayerItem, requestID: UUID) {
        guard let event = item.accessLog()?.events.last else {
            playbackDiagnostic("accessLog events=none", requestID: requestID)
            return
        }
        playbackDiagnostic(
            "accessLog events=\(item.accessLog()?.events.count ?? 0) "
                + "observedBitrate=\(event.observedBitrate) indicatedBitrate=\(event.indicatedBitrate) "
                + "startupTime=\(event.startupTime)s mediaRequests=\(event.numberOfMediaRequests) "
                + "wwanRequests=\(event.mediaRequestsWWAN) bytes=\(event.numberOfBytesTransferred) "
                + "stalls=\(event.numberOfStalls) transferDuration=\(event.transferDuration)s "
                + "serverAddressChanges=\(event.numberOfServerAddressChanges) "
                + "playbackStartDate=\(event.playbackStartDate.map(String.init(describing:)) ?? "unavailable")",
            requestID: requestID
        )
    }

    private func logPlayerItemFailureDiagnostics(
        for item: AVPlayerItem,
        videoID: String
    ) {
        if let error = item.error as NSError? {
            log(
                "AVPlayerItem failed for \(videoID): "
                    + "domain=\(Self.redactedDiagnosticText(error.domain)), "
                    + "code=\(error.code), "
                    + "description=\(Self.redactedDiagnosticText(error.localizedDescription))"
            )

            if let underlyingError = error.userInfo[NSUnderlyingErrorKey] as? NSError {
                log(
                    "AVPlayerItem underlying error for \(videoID): "
                        + "domain=\(Self.redactedDiagnosticText(underlyingError.domain)), "
                        + "code=\(underlyingError.code), "
                        + "description="
                        + Self.redactedDiagnosticText(underlyingError.localizedDescription)
                )
            }
        } else {
            log("AVPlayerItem failed for \(videoID): error unavailable")
        }

        guard let errorLog = item.errorLog(), !errorLog.events.isEmpty else {
            log("AVPlayerItem error log for \(videoID): no events")
            return
        }

        for (index, event) in errorLog.events.enumerated() {
            let comment = event.errorComment.map(Self.redactedDiagnosticText) ?? "unavailable"
            let uriHost = event.uri.flatMap { URLComponents(string: $0)?.host } ?? "unavailable"
            log(
                "AVPlayerItem error log event \(index + 1) for \(videoID): "
                    + "statusCode=\(event.errorStatusCode), "
                    + "domain=\(Self.redactedDiagnosticText(event.errorDomain)), "
                    + "comment=\(comment), "
                    + "uriHost=\(uriHost)"
            )
        }
    }
#else
    private func logDurationDiagnostics(
        for item: AVPlayerItem,
        videoID: String,
        trackDuration: TimeInterval?,
        requestID: UUID
    ) {}

    private func logSelectedStream(
        videoID: String,
        diagnostics: StreamDiagnostics?,
        source: StreamResolutionSource
    ) {}

    private func logPlayerItemFailureDiagnostics(
        for item: AVPlayerItem,
        videoID: String
    ) {}
#endif

    private func recordPlaybackStarted(
        videoID: String,
        requestStartedAt: TimeInterval,
        playerPreparationStartedAt: TimeInterval
    ) {
        guard startupMetrics?.totalStartTime == nil else {
            return
        }

        let playbackStartedAt = currentTime
        let playerStartTime = playbackStartedAt - playerPreparationStartedAt
        let totalStartTime = playbackStartedAt - requestStartedAt
        let streamSource = startupMetrics?.streamSource ?? "unknown"

        updateMetrics { metrics in
            metrics.playerStartTime = playerStartTime
            metrics.totalStartTime = totalStartTime
        }
        logTiming("Player preparation/start", seconds: playerStartTime, videoID: videoID)
        logTiming("Total startup", seconds: totalStartTime, videoID: videoID)
        if streamSource == "Prepared next item" {
            log(
                "Prepared transition for \(videoID): "
                    + "\(String(format: "%.3f", totalStartTime)) s"
            )
        } else {
            log(
                "Transition to \(videoID) reached playing in "
                    + "\(String(format: "%.3f", totalStartTime)) s "
                    + "(source: \(streamSource))"
            )
        }
    }

    private func reportPlaybackStartedIfNeeded(requestID: UUID, videoID: String) {
        guard
            !isTrimPreviewActive,
            lastReportedPlaybackRequestID != requestID,
            let playbackOrigin
        else {
            return
        }

        lastReportedPlaybackRequestID = requestID
        playbackStartEvent = PlaybackStartEvent(
            id: requestID,
            origin: playbackOrigin,
            trackID: videoID
        )

        learnCurrentVideoResolution(
            videoID: videoID,
            origin: playbackOrigin
        )

        handleConfirmedRecommendationPlaybackStart(
            playableTrack: currentPlayableTrack,
            sourceTrack: currentTrack,
            origin: playbackOrigin
        )

#if DEBUG
        if case .playlist(let playlistID) = playbackOrigin {
            print("[PlaybackContext] playlist=\(playlistID)")
        }
#endif
    }

    private func learnCurrentVideoResolution(
        videoID: String,
        origin: PlaybackOrigin
    ) {
        guard
            let playableTrack = currentPlayableTrack,
            normalizedVideoID(playableTrack.youtubeVideoID) == normalizedVideoID(videoID)
        else {
            return
        }
        let metadata = YouTubeResolutionMetadata(
            title: playableTrack.sourceTitle,
            channel: playableTrack.sourceChannel,
            thumbnailURL: playableTrack.thumbnailURL,
            duration: playableTrack.duration
        )
        if let identity = recommendationTransportMetadata[videoID]?.canonicalIdentity {
            Task {
                await YouTubeResolutionKnowledgeTeacher.learnAuthoritative(
                    identity: identity,
                    videoID: videoID,
                    metadata: metadata,
                    source: .lastFMRecommendation
                )
            }
            return
        }

        let source: YouTubeResolutionKnowledgeSource
        switch origin {
        case .search, .recommendations:
            source = .manualSearch
        case .library:
            source = .library
        case .playlist:
            source = .playlist
        case .catalog:
            // Known for certain, but the shared memory has one place for a song and its live versions and remixes.
            guard let song = currentTrack?.catalogSong, song.isLive != true,
                  ArtworkIdentityMatcher.versionFlags(of: song.title).isEmpty else { return }
            Task {
                await YouTubeResolutionKnowledgeTeacher.learnAuthoritative(identity: song.identity, videoID: videoID, metadata: metadata, source: .structured)
            }
            return
        }
        let track = currentTrack
        Task {
            await YouTubeResolutionKnowledgeTeacher.learnIfConfident(
                videoID: videoID,
                rawTitle: track?.title ?? playableTrack.sourceTitle,
                displayedArtist: track?.displayArtist ?? playableTrack.channelTitle,
                sourceChannel: track?.channelTitle ?? playableTrack.sourceChannel,
                userArtistOverride: track?.userArtistOverride,
                metadata: metadata,
                source: source
            )
        }
    }

    private func cachedSongIdentity(for videoID: String) -> SongIdentity? {
        if let identity = recommendationTransportMetadata[videoID]?.canonicalIdentity {
            return identity
        }
        if let manual = recommendationManualSeeds[videoID] {
            return manual.confidentSongIdentityForCaching
        }
        guard
            let playableTrack = currentPlayableTrack,
            normalizedVideoID(playableTrack.youtubeVideoID) == normalizedVideoID(videoID)
        else {
            return nil
        }
        return RecommendationSeed(
            youtubeVideoID: videoID,
            rawTitle: currentTrack?.title ?? playableTrack.sourceTitle,
            displayedArtist: currentTrack?.displayArtist ?? playableTrack.channelTitle,
            sourceChannel: currentTrack?.channelTitle ?? playableTrack.sourceChannel,
            userArtistOverride: currentTrack?.userArtistOverride
        ).confidentSongIdentityForCaching
    }

    private func startRecommendationSession(anchor: RecommendationSeed) {
        endRecommendationSession(reason: "new Search playback")
        // Read once the song is playing, when recommendations first need it: it scans the whole listening history,
        // which held up the sound after every Search tap.
        personalizationProfileNeedsRefresh = true

        let seedVideoID = normalizedVideoID(anchor.youtubeVideoID)
        let session = RecommendationRadioSession(anchor: anchor)
        recommendationSessionID = session.id
        recommendationRadioSession = session
        recommendationSeenVideoIDs = seedVideoID.isEmpty ? [] : [seedVideoID]
        recommendationSeenVideoIDOrder = seedVideoID.isEmpty ? [] : [seedVideoID]
        recommendationSeenSongIdentities = [anchor.songIdentity]
        recommendationTransportMetadata = [:]
        recommendationManualSeeds = [:]
        recommendationLog("session started token=\(session.id) seed=\(seedVideoID)")
    }

    private func endRecommendationSession(reason: String) {
        guard recommendationSessionID != nil else {
            return
        }

        for task in recommendationTasks.values {
            task.cancel()
        }
        recommendationRefillTask?.cancel()
        recommendationTasks = [:]
        recommendationRefillTask = nil
        recommendationRefillID = nil
        recommendationSessionID = nil
        recommendationRadioSession = nil
        radioTuningTask?.cancel()
        radioTuningTask = nil
        radioSeedArtistsExhausted = false
        activeRadioStationID = nil
        recommendationSeenVideoIDs = []
        recommendationSeenVideoIDOrder = []
        recommendationSeenSongIdentities = []
        recommendationTransportMetadata = [:]
        recommendationManualSeeds = [:]
        recommendationLog("mode ended for \(reason)")
    }

    private func handleConfirmedRecommendationPlaybackStart(
        playableTrack: PlayableTrack?,
        sourceTrack: Track?,
        origin: PlaybackOrigin
    ) {
        guard origin == .search || origin == .recommendations else {
            recommendationLog("wrong playback origin=\(String(describing: origin))")
            return
        }
        guard
            let sessionID = recommendationSessionID,
            var radioSession = recommendationRadioSession,
            radioSession.id == sessionID
        else {
            recommendationLog("queue insertion skipped=missing recommendation session")
            return
        }
        guard let playableTrack else {
            recommendationLog("queue insertion skipped=missing confirmed playable track")
            return
        }

        let seedVideoID = normalizedVideoID(playableTrack.youtubeVideoID)
        guard !seedVideoID.isEmpty else {
            recommendationLog("queue insertion skipped=blank seed video ID")
            return
        }
        recordSeenRecommendationVideoID(seedVideoID)
        let seed = recommendationSeed(
            videoID: seedVideoID,
            playableTrack: playableTrack,
            sourceTrack: sourceTrack
        )
        recommendationSeenSongIdentities.insert(seed.songIdentity)
        radioSession.recordSeen(seed.songIdentity)
        if let station = radioSession.station {
            radioSongStartedHandler?(station.stationID, seed.songIdentity, seedVideoID, playableTrack.thumbnailURL)
            // A station that does not learn keeps its plays out of the taste profile (they stay in the history).
            if !station.tuning.learnFromStation { noteSignalHygiene(.excludedFromLearning) }
        }
        // Remember it across sessions so tomorrow's Radio is not today's.
        let (artistKey, songKey) = RecommendationPoolEntry.cooldownKeys(artist: seed.cleanedArtist, title: seed.cleanedTitle)
        Task(priority: .utility) { await RecommendationCooldownStore.shared.record(artistKey: artistKey, songKey: songKey) }

        if origin == .search {
            recommendationRadioSession = radioSession
            beginRecommendationEpoch(
                anchor: radioSession.epoch.anchor,
                epochID: radioSession.epoch.id,
                sessionID: sessionID,
                seedTrack: playableTrack
            )
            return
        }

        let action = radioSession.confirmedRecommendationPlayback(seed: seed)
        recommendationRadioSession = radioSession
        switch action {
        case .ignore:
            recommendationLog("playback progress skipped=already consumed")
        case .replenish(let epochID):
            recommendationLog(
                "epoch progress=\(radioSession.epoch.consumedRecommendationCount)"
            )
            beginRecommendationReservoirRefill(
                sessionID: sessionID,
                epochID: epochID,
                seed: playableTrack
            )
        case .startNewEpoch(let epochID, let anchor):
            recommendationLog(
                "epoch transition anchor=\(anchor.cleanedArtist) - \(anchor.cleanedTitle)"
            )
            recommendationRefillTask?.cancel()
            recommendationRefillTask = nil
            recommendationRefillID = nil
            for task in recommendationTasks.values {
                task.cancel()
            }
            recommendationTasks = [:]
            beginRecommendationEpoch(
                anchor: anchor,
                epochID: epochID,
                sessionID: sessionID,
                seedTrack: playableTrack
            )
        }
    }

    private func recommendationSeed(
        videoID: String,
        playableTrack: PlayableTrack,
        sourceTrack: Track?
    ) -> RecommendationSeed {
        if let metadata = recommendationTransportMetadata[videoID] {
            return RecommendationSeed(
                youtubeVideoID: videoID,
                canonicalIdentity: metadata.canonicalIdentity,
                youtubeTitle: metadata.youtubeTitle,
                youtubeChannel: metadata.youtubeChannel
            )
        }
        if let manualSeed = recommendationManualSeeds[videoID] {
            return manualSeed
        }
        return RecommendationSeed(
            youtubeVideoID: videoID,
            rawTitle: sourceTrack?.title ?? playableTrack.sourceTitle,
            displayedArtist: sourceTrack?.displayArtist ?? playableTrack.channelTitle,
            sourceChannel: sourceTrack?.channelTitle ?? playableTrack.sourceChannel,
            userArtistOverride: sourceTrack?.userArtistOverride
        )
    }

    private func beginRecommendationEpoch(
        anchor: RecommendationSeed,
        epochID: UUID,
        sessionID: UUID,
        seedTrack: PlayableTrack
    ) {
        refreshRecommendationPersonalizationIfNeeded()
        let taskKey = epochID.uuidString
        guard
            recommendationTasks[taskKey] == nil,
            recommendationRadioSession?.markEpochCandidateRequestStarted(epochID: epochID) == true
        else {
            recommendationLog("generation skipped=epoch request already active")
            return
        }
        let excludedVideoIDs = recommendationSeenVideoIDs
        let excludedSongIdentities = recommendationSeenSongIdentities
        let resolutionContext = RecommendationResolutionContext(
            sessionID: sessionID,
            epochID: epochID,
            upcomingCount: recommendationUpcomingCount,
            currentUpcomingCount: { [weak self] in
                self?.recommendationUpcomingCount ?? Int.max
            },
            isActive: { [weak self] in
                self?.isCurrentRecommendationEpoch(
                    sessionID: sessionID,
                    epochID: epochID
                ) == true
            }
        )
        let service = recommendationService
        let steering = recommendationRadioSession?.steering ?? .init()
        let tuning = recommendationRadioSession?.station?.tuning
        let mix = recommendationRadioSession?.takeMix()

        recommendationLog(
            "epoch request anchor=\(anchor.cleanedArtist) - \(anchor.cleanedTitle)"
        )
        recommendationTasks[taskKey] = Task { [weak self] in
            do {
                let batch = try await service.recommendations(
                    for: anchor,
                    excludingVideoIDs: excludedVideoIDs,
                    excludingSongIdentities: excludedSongIdentities,
                    context: resolutionContext,
                    steering: steering,
                    tuning: tuning,
                    mix: mix
                )
                guard let self else {
                    return
                }
                recommendationTasks[taskKey] = nil
                guard isCurrentRecommendationEpoch(sessionID: sessionID, epochID: epochID) else {
                    recommendationLog("stale epoch result ignored")
                    return
                }
                radioSeedArtistsExhausted = batch.seedArtistsExhausted
                recommendationRadioSession?.remember(batch.evidence)
                _ = recommendationRadioSession?.replaceReservoir(
                    batch.reservoirCandidates,
                    epochID: epochID
                )
                recommendationLog(
                    "reservoir available=\(recommendationRadioSession?.reservoirCount ?? 0)"
                )
                appendRecommendations(batch.recommendations, seed: seedTrack)
                beginRecommendationReservoirRefill(
                    sessionID: sessionID,
                    epochID: epochID,
                    seed: seedTrack
                )
            } catch is CancellationError {
                guard let self else {
                    return
                }
                recommendationTasks[taskKey] = nil
                recommendationLog("stale epoch result ignored")
            } catch {
                guard let self else {
                    return
                }
                recommendationTasks[taskKey] = nil
                recommendationLog(
                    "epoch request failed anchor=\(anchor.youtubeVideoID) "
                        + "error=\(error.localizedDescription)"
                )
            }
        }
    }

    private func beginRecommendationReservoirRefill(
        sessionID: UUID,
        epochID: UUID,
        seed: PlayableTrack
    ) {
        refreshRecommendationPersonalizationIfNeeded()
        let neededCount = max(
            0,
            recommendationUpcomingWatermark - recommendationUpcomingCount
        )
        recommendationLog("upcomingCount=\(recommendationUpcomingCount)")
        guard
            neededCount > 0,
            recommendationRefillTask == nil,
            var radioSession = recommendationRadioSession,
            radioSession.id == sessionID
        else {
            return
        }

        let exclusions = radioSession.station?.exclusions ?? RadioExclusions()
        // What the station has since been told never to play is dropped here, not resolved and then removed.
        let candidates = radioSession.takeReservoirCandidates(
            upTo: RecommendationRadioPolicy.candidatePoolSize,
            epochID: epochID
        ).filter { !exclusions.excludes(SongIdentity(artist: $0.artist, title: $0.title)) }
        recommendationRadioSession = radioSession
        guard !candidates.isEmpty else {
            beginEarlyRecommendationEpochIfNeeded(
                sessionID: sessionID,
                epochID: epochID
            )
            return
        }
        recommendationLog(
            "reservoir available=\(radioSession.reservoirCount + candidates.count) used=\(candidates.count)"
        )

        let service = recommendationService
        let excludedVideoIDs = recommendationSeenVideoIDs
        let excludedSongIdentities = recommendationSeenSongIdentities
        let resolutionContext = RecommendationResolutionContext(
            sessionID: sessionID,
            epochID: epochID,
            upcomingCount: recommendationUpcomingCount,
            currentUpcomingCount: { [weak self] in
                self?.recommendationUpcomingCount ?? Int.max
            },
            isActive: { [weak self] in
                self?.isCurrentRecommendationEpoch(
                    sessionID: sessionID,
                    epochID: epochID
                ) == true
            }
        )
        let refillID = UUID()
        recommendationRefillID = refillID
        recommendationRefillTask = Task { [weak self] in
            do {
                let resolution = try await service.resolveReservoirCandidates(
                    candidates,
                    desiredCount: neededCount,
                    excludingVideoIDs: excludedVideoIDs,
                    excludingSongIdentities: excludedSongIdentities,
                    context: resolutionContext
                )
                guard let self else {
                    return
                }
                if recommendationRefillID == refillID {
                    recommendationRefillTask = nil
                    recommendationRefillID = nil
                }
                guard isCurrentRecommendationEpoch(sessionID: sessionID, epochID: epochID) else {
                    recommendationLog("stale reservoir result ignored")
                    return
                }
                _ = recommendationRadioSession?.returnUnusedReservoirCandidates(
                    resolution.unusedCandidates,
                    epochID: epochID
                )
                appendRecommendations(resolution.recommendations, seed: seed)
                if resolution.exhaustedCurrentPaths,
                   resolution.recommendations.isEmpty {
                    beginEarlyRecommendationEpochIfNeeded(
                        sessionID: sessionID,
                        epochID: epochID
                    )
                }
            } catch is CancellationError {
                guard let self else {
                    return
                }
                if recommendationRefillID == refillID {
                    recommendationRefillTask = nil
                    recommendationRefillID = nil
                }
                recommendationLog("stale reservoir result ignored")
            } catch {
                guard let self else {
                    return
                }
                if recommendationRefillID == refillID {
                    recommendationRefillTask = nil
                    recommendationRefillID = nil
                }
                recommendationLog("reservoir resolution failed=\(error.localizedDescription)")
            }
        }
    }

    private func beginEarlyRecommendationEpochIfNeeded(
        sessionID: UUID,
        epochID: UUID
    ) {
        guard
            recommendationRefillTask == nil,
            recommendationTasks[epochID.uuidString] == nil,
            recommendationUpcomingCount == 0,
            isCurrentRecommendationEpoch(sessionID: sessionID, epochID: epochID),
            let playableTrack = currentPlayableTrack,
            var radioSession = recommendationRadioSession,
            radioSession.id == sessionID,
            radioSession.epoch.id == epochID
        else {
            return
        }
        let videoID = normalizedVideoID(playableTrack.youtubeVideoID)
        guard !videoID.isEmpty else {
            return
        }
        let sourceTrack = currentTrack.flatMap {
            normalizedVideoID($0.youtubeVideoID) == videoID ? $0 : nil
        }
        let anchor = recommendationSeed(
            videoID: videoID,
            playableTrack: playableTrack,
            sourceTrack: sourceTrack
        )
        guard case .startNewEpoch(let newEpochID, let newAnchor)? =
            radioSession.startEarlyEpochIfPossible(anchor: anchor)
        else {
            return
        }
        recommendationRadioSession = radioSession
        recommendationLog("earlyEpochRollover=true reason=reservoirExhausted")
        beginRecommendationEpoch(
            anchor: newAnchor,
            epochID: newEpochID,
            sessionID: sessionID,
            seedTrack: playableTrack
        )
    }

    private func isCurrentRecommendationEpoch(sessionID: UUID, epochID: UUID) -> Bool {
        RecommendationSessionValidity.accepts(
            expectedToken: sessionID,
            activeToken: recommendationSessionID,
            origin: playbackOrigin
        ) && recommendationRadioSession?.epoch.id == epochID
    }

    private var recommendationUpcomingCount: Int {
        upcomingQueueEntries.count { $0.provenance == .automatic }
    }

    private func appendRecommendations(
        _ results: [ResolvedRecommendation],
        seed: PlayableTrack
    ) {
        let queueCountBeforeInsertion = queue.count
        recommendationLog("queue before=\(queueCountBeforeInsertion)")
        let exclusions = recommendationRadioSession?.station?.exclusions ?? RadioExclusions()
        let uniqueResults = results.filter { result in
            let videoID = normalizedVideoID(result.youtubeResult.youtubeVideoID)
            guard
                !videoID.isEmpty,
                !exclusions.excludes(result.songIdentity),
                recommendationFeedbackStore.snapshot
                    .allowsAutomaticRecommendation(result.songIdentity),
                !recommendationSeenVideoIDs.contains(videoID),
                !recommendationSeenSongIdentities.contains(result.songIdentity)
            else {
                return false
            }
            recordSeenRecommendationVideoID(videoID)
            recommendationSeenSongIdentities.insert(result.songIdentity)
            return true
        }
        let newTracks = uniqueResults.map(transientRecommendationTrack(for:))
        for result in uniqueResults {
            let videoID = normalizedVideoID(result.youtubeResult.youtubeVideoID)
            recommendationTransportMetadata[videoID] = result.transportMetadata
            recommendationRadioSession?.recordSeen(result.songIdentity)
        }
        if let radioSession = recommendationRadioSession {
            recommendationSeenSongIdentities = radioSession.globalPlayedSongIdentities
        }

        guard !newTracks.isEmpty else {
            recommendationLog("queue insertion skipped=no unique resolved recommendations")
            recommendationLog("queue after=\(queue.count)")
            recommendationLog("hasNextTrack=\(hasNextTrack)")
            return
        }

        if currentIndex == nil {
            queueEntries = automaticQueueEntries([
                transientRecommendationTrack(for: seed)
            ])
            currentIndex = queue.startIndex
        }

        guard let currentIndex, queue.indices.contains(currentIndex) else {
            recommendationLog("queue insertion skipped=invalid current queue index")
            return
        }

        let historyStart = max(queue.startIndex, currentIndex - recommendationHistoryLimit + 1)
        let history = Array(queueEntries[historyStart...currentIndex])
        let existingUpcoming: [QueueEntry]
        if currentIndex < queue.index(before: queue.endIndex) {
            existingUpcoming = Array(queueEntries[queue.index(after: currentIndex)...])
        } else {
            existingUpcoming = []
        }

        var automaticCount = 0
        var upcoming: [QueueEntry] = []
        for entry in existingUpcoming {
            switch entry.provenance {
            case .manual:
                upcoming.append(entry)
            case .automatic where automaticCount < recommendationUpcomingLimit:
                upcoming.append(entry)
                automaticCount += 1
            case .automatic:
                continue
            }
        }
        for track in newTracks where automaticCount < recommendationUpcomingLimit {
            upcoming.append(QueueEntry(track: track, provenance: .automatic))
            automaticCount += 1
        }

        queueEntries = history + upcoming
        self.currentIndex = history.count - 1
        let retainedVideoIDs = Set(queue.map { normalizedVideoID($0.youtubeVideoID) })
        recommendationTransportMetadata = recommendationTransportMetadata.filter {
            retainedVideoIDs.contains($0.key)
        }
        playbackOrigin = .recommendations
#if os(iOS)
        updateRemoteQueueCommands()
#endif
        refreshQueuePredictionsAfterMutation()
        recommendationLog(
            "selected=\(uniqueResults.map(\.youtubeResult.youtubeVideoID).joined(separator: ","))"
        )
        if radioContinuationTask != nil, hasNextTrack {
            advanceLog("Radio added songs after the queue ended; continuing")
            advanceToNextTrack(reason: .naturalCompletion)
        }
        recommendationLog("queue after=\(queue.count)")
        recommendationLog("hasNextTrack=\(hasNextTrack)")
        recommendationLog("upcomingCount=\(recommendationUpcomingCount)")
    }

    private func removeUpcomingAutomaticRecommendations(
        preservingNext: Bool = false,
        forgetRemoved: Bool = false,
        refill: Bool = true,
        where shouldRemove: (SongIdentity) -> Bool
    ) {
        guard let currentIndex, queue.indices.contains(currentIndex) else {
            return
        }

        let history = Array(queueEntries[...currentIndex])
        let upcoming = currentIndex + 1 < queueEntries.endIndex
            ? Array(queueEntries[(currentIndex + 1)...])
            : []
        let nextVideoID = preservingNext
            ? (preparedNextVideoID ?? upcoming.first.map { normalizedVideoID($0.track.youtubeVideoID) })
            : nil
        var removedIdentities: [SongIdentity] = []
        var removedVideoIDs: [String] = []
        let retainedUpcoming = upcoming.compactMap { entry -> QueueEntry? in
            guard entry.provenance == .automatic else {
                return entry
            }
            let videoID = normalizedVideoID(entry.track.youtubeVideoID)
            if videoID == nextVideoID { return entry }
            guard let identity = recommendationTransportMetadata[videoID]?.canonicalIdentity else {
                return entry
            }
            if shouldRemove(identity) {
                removedIdentities.append(identity)
                removedVideoIDs.append(videoID)
                return nil
            }
            return entry
        }
        guard retainedUpcoming.count != upcoming.count else {
            return
        }

        queueEntries = history + retainedUpcoming
        self.currentIndex = history.count - 1
        if forgetRemoved {
            // Songs that were only queued, never heard, may be chosen again.
            recommendationRadioSession?.forget(removedIdentities)
            recommendationSeenSongIdentities.subtract(removedIdentities)
            recommendationSeenVideoIDs.subtract(removedVideoIDs)
            recommendationSeenVideoIDOrder.removeAll { removedVideoIDs.contains($0) }
        }
        let retainedVideoIDs = Set(queue.map { normalizedVideoID($0.youtubeVideoID) })
        recommendationTransportMetadata = recommendationTransportMetadata.filter {
            retainedVideoIDs.contains($0.key)
        }
#if os(iOS)
        updateRemoteQueueCommands()
#endif
        refreshQueuePredictionsAfterMutation()

        if
            refill,
            let radioSession = recommendationRadioSession,
            let seed = currentPlayableTrack
        {
            beginRecommendationReservoirRefill(
                sessionID: radioSession.id,
                epochID: radioSession.epoch.id,
                seed: seed
            )
        }
    }

    private func recordSeenRecommendationVideoID(_ videoID: String) {
        let videoID = normalizedVideoID(videoID)
        guard !videoID.isEmpty, recommendationSeenVideoIDs.insert(videoID).inserted else {
            return
        }
        recommendationSeenVideoIDOrder.append(videoID)
        while recommendationSeenVideoIDOrder.count > RecommendationRadioPolicy.sessionIdentityLimit {
            recommendationSeenVideoIDs.remove(recommendationSeenVideoIDOrder.removeFirst())
        }
    }

    private func transientRecommendationTrack(
        for result: ResolvedRecommendation
    ) -> Track {
        Track(
            title: result.title,
            youtubeURL: youtubeWatchURL(for: result.youtubeResult.youtubeVideoID),
            youtubeVideoID: result.youtubeResult.youtubeVideoID,
            channelTitle: result.artist,
            thumbnailURL: result.youtubeResult.thumbnailURL,
            duration: result.youtubeResult.duration,
            metadataLastRefreshed: .now,
            authoritativeRecommendationTitle: result.songIdentity.title,
            authoritativeRecommendationArtist: result.songIdentity.artist
        )
    }

    private func transientRecommendationTrack(for track: PlayableTrack) -> Track {
        Track(
            title: track.title,
            youtubeURL: youtubeWatchURL(for: track.youtubeVideoID),
            youtubeVideoID: track.youtubeVideoID,
            channelTitle: track.channelTitle,
            thumbnailURL: track.thumbnailURL,
            duration: track.duration,
            metadataLastRefreshed: .now,
            playbackStartTime: track.playbackStartTime,
            playbackEndTime: track.playbackEndTime
        )
    }

    private func youtubeWatchURL(for videoID: String) -> URL {
        var components = URLComponents(string: "https://www.youtube.com/watch")!
        components.queryItems = [URLQueryItem(name: "v", value: videoID)]
        return components.url!
    }

    private func recommendationLog(_ message: String) {
#if DEBUG
        print("[Recommendations] \(message)")
#endif
    }

    private func recordTrackPlaybackStartIfNeeded(requestID: UUID) {
        guard
            !isTrimPreviewActive,
            lastRecordedTrackPlaybackRequestID != requestID
        else {
            return
        }

        lastRecordedTrackPlaybackRequestID = requestID
        currentTrack?.playCount += 1
        currentTrack?.lastPlayedAt = .now
    }

    private func recordListeningHistoryStartIfNeeded(
        player: AVPlayer,
        requestID: UUID
    ) {
        guard
            !isTrimPreviewActive,
            let playableTrack = currentPlayableTrack,
            let origin = playbackOrigin
        else {
            return
        }

        let videoID = normalizedVideoID(playableTrack.youtubeVideoID)
        let seed = recommendationSeed(
            videoID: videoID,
            playableTrack: playableTrack,
            sourceTrack: currentTrack
        )
        let identity = seed.songIdentity
        let snapshot = ListeningHistorySnapshot(
            youtubeVideoID: videoID,
            identity: identity,
            artworkURL: playableTrack.thumbnailURL,
            source: ListeningHistoryPlaybackSource(origin),
            genres: currentTrack?.cachedGenreTags ?? [],
            authoritativeDuration: currentEffectivePlaybackDuration
                ?? validDuration(playableTrack.duration)
        )
        listeningHistoryRecorder?.confirmPlayback(
            requestID: requestID,
            snapshot: snapshot,
            mediaTime: player.currentTime().seconds
        )
    }

    private func beginActiveListeningPeriod(
        for player: AVPlayer,
        requestID: UUID
    ) {
        guard
            !isTrimPreviewActive,
            activeListeningPeriod?.requestID != requestID,
            player.currentTime().seconds.isFinite,
            player.currentTime().seconds >= 0
        else {
            return
        }

        finishActiveListeningPeriod()

        let startedAt = player.currentTime().seconds
        guard startedAt.isFinite, startedAt >= 0 else {
            return
        }

        activeListeningPeriod = ActiveListeningPeriod(
            requestID: requestID,
            track: currentTrack,
            player: player,
            startedAt: startedAt
        )
        listeningHistoryRecorder?.beginSegment(
            requestID: requestID,
            mediaTime: startedAt
        )
    }

    private func finishActiveListeningPeriod() {
        guard let activeListeningPeriod else {
            return
        }

        self.activeListeningPeriod = nil

        let finishedAt = activeListeningPeriod.player.currentTime().seconds
        guard finishedAt.isFinite, finishedAt >= activeListeningPeriod.startedAt else {
            return
        }

        listeningHistoryRecorder?.closeSegment(
            requestID: activeListeningPeriod.requestID,
            mediaTime: finishedAt
        )
        if let track = activeListeningPeriod.track {
            track.totalListenedDuration += finishedAt - activeListeningPeriod.startedAt
            scheduleGenreLookupIfNeeded(for: track)
        }
    }

    private func scheduleGenreLookupIfNeeded(for track: Track) {
        guard
            !isTrimPreviewActive,
            track.modelContext != nil,
            track.totalListenedDuration >= GenreStatsPolicy.meaningfulListeningThreshold
        else {
#if DEBUG
            if track.totalListenedDuration < GenreStatsPolicy.meaningfulListeningThreshold {
                print("[GenreStats] lookup skipped=insufficient listening")
            }
#endif
            return
        }

        let seed = RecommendationSeed(
            youtubeVideoID: track.youtubeVideoID,
            rawTitle: track.title,
            displayedArtist: track.displayArtist,
            sourceChannel: track.channelTitle,
            userArtistOverride: track.userArtistOverride
        )
        let identity = seed.songIdentity
        guard !identity.artist.isEmpty, !identity.title.isEmpty else {
            return
        }

        let cacheState = track.genreTagCacheState
        let service = genreTagService
        Task { [weak self, track] in
            guard let self else {
                return
            }

            let result = await genreLookupCoordinator.lookup(
                cacheState: cacheState,
                cacheKey: identity.cacheKey,
                artist: identity.artist,
                title: identity.title,
                fetcher: service
            )
            guard !Task.isCancelled, track.modelContext != nil else {
                return
            }

            switch result {
            case .success(let genres):
                track.storeGenreTags(genres)
#if DEBUG
                print("[GenreStats] cached genres=\(genres.joined(separator: ", "))")
#endif
            case .cached:
#if DEBUG
                print("[GenreStats] cache hit track=\(identity.title)")
#endif
            case .failed:
                track.genreTagsLastAttemptAt = .now
#if DEBUG
                print("[GenreStats] lookup failed=optional enrichment")
#endif
            case .inFlight, .retryDeferred:
                break
            }
        }
    }

    private func activateAudioSession() throws {
        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(.playback)
        try audioSession.setActive(true)
    }

    // AVPlayer pauses itself when its output device goes away; state must follow
    // or remote Play thinks audio is already playing. This also stops a song that
    // is still loading from starting on the speaker.
    func handleAudioRouteChange(reason: AVAudioSession.RouteChangeReason) {
        guard reason == .oldDeviceUnavailable else { return }
        activeInterruptionContext?.wasPlaying = false

        switch state {
        case .resolving, .loading, .playing:
            break
        case .idle, .paused, .failed:
            return
        }

        cancelPendingCompletionFallbacks(reason: "output device removed")
        midTrackStallTask?.cancel()
        midTrackStallTask = nil
        finishActiveListeningPeriod()
        player?.pause()
        state = .paused
#if os(iOS)
        synchronizeNowPlayingPlaybackState()
#endif
    }

    func handleAudioSessionInterruption(
        type: AVAudioSession.InterruptionType,
        options: AVAudioSession.InterruptionOptions = []
    ) {
        switch type {
        case .began:
            cancelPendingCompletionFallbacks(reason: "audio interrupted")
            let wasPlaying = (state == .playing)
                || (player?.timeControlStatus == .playing)
                || (recoveryAttempt?.shouldPlay == true)
            let rate = player?.rate ?? 0
            let timeControl = player?.timeControlStatus.rawValue ?? -1
            let currentVideo = currentPlayableTrack?.youtubeVideoID ?? "none"

            interruptionLog("type=began currentTrack=\(currentVideo) playerRate=\(rate) timeControlStatus=\(timeControl) managerState=\(state) wasPlaying=\(wasPlaying)")

            if let activeRequestID {
                activeInterruptionContext = InterruptionContext(
                    requestID: activeRequestID,
                    wasPlaying: wasPlaying
                )
            } else {
                activeInterruptionContext = nil
            }

            noteSignalHygiene(.hadAudioInterruption)
            finishActiveListeningPeriod()
            state = .paused
#if os(iOS)
            synchronizeNowPlayingPlaybackState()
#endif

        case .ended:
            let shouldResume = options.contains(.shouldResume)
            let rate = player?.rate ?? 0
            let timeControl = player?.timeControlStatus.rawValue ?? -1
            let currentVideo = currentPlayableTrack?.youtubeVideoID ?? "none"

            interruptionLog("type=ended shouldResume=\(shouldResume) currentTrack=\(currentVideo) playerRate=\(rate) timeControlStatus=\(timeControl) managerState=\(state) context=\(String(describing: activeInterruptionContext))")

            guard
                let context = activeInterruptionContext,
                context.wasPlaying,
                shouldResume,
                let activeRequestID,
                context.requestID == activeRequestID
            else {
                interruptionLog("Interruption ended without auto-resume (shouldResume=\(shouldResume), context=\(String(describing: activeInterruptionContext)), activeRequestID=\(String(describing: activeRequestID)))")
                activeInterruptionContext = nil
                return
            }

            activeInterruptionContext = nil

            if player == nil, recoveryAttempt?.requestID == activeRequestID {
                do {
                    try activateAudioSession()
                    state = .resolving
                    interruptionLog("Audio session reactivated while playback recovery resolves")
                } catch {
                    playbackTask?.cancel()
                    playbackTask = nil
                    recoveryAttempt = nil
                    clearPlayer()
                    Self.failureLogger.error("audio session resume failed: \(error.localizedDescription, privacy: .public)")
                    state = .failed("This iPhone’s sound is in use. Close other apps that play sound, then try again.")
                }
                return
            }

            guard let player else {
                if failedDuringInterruptionRequestID == activeRequestID {
                    interruptionLog("Stream failed during the interruption; restarting at the saved position")
                    restartCurrentPlayback()
                }
                return
            }

            if let currentItem = player.currentItem, currentItem.status == .failed {
                interruptionLog("Existing playerItem failed during the interruption: \(String(describing: currentItem.error?.localizedDescription)); restarting at the saved position")
                rememberPlaybackPosition()
                restartCurrentPlayback()
                return
            }

            do {
                try activateAudioSession()
                interruptionLog("Audio session reactivated successfully on interruption end")
                state = .loading
                player.play()
#if os(iOS)
                synchronizeNowPlayingPlaybackState()
#endif
                interruptionLog("player.play() invoked from current position \(player.currentTime().seconds)s")
            } catch {
                interruptionLog("Failed to reactivate audio session on interruption end: \(error.localizedDescription)")
            }

        @unknown default:
            interruptionLog("type=unknown(\(type.rawValue))")
        }
    }

    private func invalidateCurrentRequest() {
        startupDeadlineTask?.cancel()
        startupDeadlineTask = nil
        midTrackStallTask?.cancel()
        midTrackStallTask = nil
        recoveryAttempt = nil
        activeRequestID = nil
        activeInterruptionContext = nil
        completedPlaybackRequestID = nil
        cancelPendingCompletionFallbacks(reason: "request invalidated")
        temporaryValidatedUIDuration = nil
        playbackTask?.cancel()
        playbackTask = nil
    }

    private func clearPlayer(forRecovery: Bool = false) {
        lifecycleLog("clearPlayer called: activeRequestID=\(String(describing: activeRequestID)), hadPlayer=\(player != nil)")
        midTrackStallTask?.cancel()
        midTrackStallTask = nil
        hlsStartupTask?.cancel()
        hlsStartupTask = nil
        healthyPlaybackTask?.cancel()
        healthyPlaybackTask = nil
        cancelPendingCompletionFallbacks(reason: "player cleared")
        completedPlaybackRequestID = nil
        if !forRecovery { temporaryValidatedUIDuration = nil }
        finishActiveListeningPeriod()
        if !forRecovery {
            if listeningHistoryRecorder?.finalize(
                requestID: activeRequestID,
                outcome: pendingListeningHistoryOutcome
            ) == true {
                personalizationProfileNeedsRefresh = true
                if let play = listeningHistoryRecorder?.lastFinalized {
                    steerRadio(afterPlay: play)
                }
            }
            pendingListeningHistoryOutcome = nil
        }
        removeTrimPreviewTimeObserver()

        if let playbackEndObserver {
            NotificationCenter.default.removeObserver(playbackEndObserver)
            self.playbackEndObserver = nil
        }
        if let playbackFailedToEndObserver {
            NotificationCenter.default.removeObserver(playbackFailedToEndObserver)
            self.playbackFailedToEndObserver = nil
        }
        if let playbackStalledObserver {
            NotificationCenter.default.removeObserver(playbackStalledObserver)
            self.playbackStalledObserver = nil
        }

        itemStatusObservation = nil
        timeControlStatusObservation = nil
        RecommendationPlaybackActivity.end(.buffering)
#if DEBUG
        itemLoadedTimeRangesObservation = nil
        if let playbackDiagnosticTimeObserver {
            playbackDiagnosticTimeObserver.player.removeTimeObserver(playbackDiagnosticTimeObserver.token)
            self.playbackDiagnosticTimeObserver = nil
        }
        for observer in playbackDiagnosticLogObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        playbackDiagnosticLogObservers.removeAll()
#endif

        if let playbackBoundaryObserver {
            player?.removeTimeObserver(playbackBoundaryObserver)
            self.playbackBoundaryObserver = nil
        }

        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }

    private func refreshRecommendationPersonalizationIfNeeded(force: Bool = false) {
        guard force || personalizationProfileNeedsRefresh else {
            return
        }
        guard let listeningHistoryRecorder else {
            recommendationPersonalizationStore.update(.empty)
            return
        }
        let events = listeningHistoryRecorder.listeningEvents()
        recommendationPersonalizationStore.update(
            RecommendationPersonalizationProfile(events: events)
        )
        if RecommendationHybridMode.current == .hybrid {
            // The long-term taste is rebuilt from the same single-fetch history, off the main actor.
            Task(priority: .utility) { await RecommendationTasteStore.shared.rebuild(from: events) }
        }
        personalizationProfileNeedsRefresh = false
#if DEBUG
        recommendationLog("personalization profile refreshed")
#endif
    }

    private func isActive(_ requestID: UUID) -> Bool {
        activeRequestID == requestID
    }

    private func updateMetrics(_ update: (inout StartupMetrics) -> Void) {
        guard var metrics = startupMetrics else {
            return
        }

        update(&metrics)
        startupMetrics = metrics
    }

    private var currentTime: TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

#if DEBUG
    private func logTiming(_ label: String, seconds: TimeInterval, videoID: String) {
        log("\(label) for \(videoID): \(String(format: "%.3f", seconds)) s")
    }

    private func log(_ message: String) {
        print("[Playback] \(Self.redactedDiagnosticText(message))")
    }

    private func lifecycleLog(_ message: String) {
        print("[PlaybackLifecycle] \(Self.redactedDiagnosticText(message))")
    }

    private func endLog(_ message: String) {
        print("[PlaybackEnd] \(Self.redactedDiagnosticText(message))")
    }

    private func timingLog(_ message: String) {
        print("[PlaybackTiming] \(Self.redactedDiagnosticText(message))")
    }

    private func advanceLog(_ message: String) {
        print("[PlaybackAdvance] \(Self.redactedDiagnosticText(message))")
    }

    private func interruptionLog(_ message: String) {
        print("[AudioInterruption] \(Self.redactedDiagnosticText(message))")
    }

    private func recoveryLog(_ message: String) {
        print("[PlaybackRecovery] \(Self.redactedDiagnosticText(message))")
    }
#else
    private func logTiming(_ label: String, seconds: TimeInterval, videoID: String) {}
    private func log(_ message: String) {}
    private func lifecycleLog(_ message: String) {}
    private func endLog(_ message: String) {}
    private func timingLog(_ message: String) {}
    private func advanceLog(_ message: String) {}
    private func interruptionLog(_ message: String) {}
    private func recoveryLog(_ message: String) {}
#endif

#if os(iOS)
    private func configureNetworkPathMonitoring() {
        let monitor = NWPathMonitor()
        let managerReference = WeakReference(self)
        monitor.pathUpdateHandler = { path in
            let route: PlaybackNetworkRoute
            if path.status != .satisfied {
                route = .unavailable
            } else if path.usesInterfaceType(.wifi) {
                route = .wifi
            } else if path.usesInterfaceType(.cellular) {
                route = .cellular
            } else {
                route = .other
            }
            let description = "\(route) expensive=\(path.isExpensive) constrained=\(path.isConstrained)"
            let cost = (isExpensive: path.isExpensive, isConstrained: path.isConstrained)
            RecommendationNetworkConditions.update(
                route: route,
                isExpensive: path.isExpensive,
                isConstrained: path.isConstrained
            )
            Task { @MainActor in
                guard let manager = managerReference.value, manager.playbackNetworkMonitor === monitor else {
                    return
                }
                manager.preResolutionNetworkCost = cost
                manager.handleNetworkRouteChange(to: route, description: description)
                manager.applyPlaybackBufferPolicies()
                manager.preResolver.conditionsChanged()
            }
        }
        monitor.start(queue: DispatchQueue(label: "Shaudi.Playback.Network"))
        playbackNetworkMonitor = monitor
    }

    private func configureAudioSessionDiagnostics() {
        let center = NotificationCenter.default
        let managerRef = WeakReference(self)

        audioSessionInterruptionObserver = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [managerRef] notification in
            Task { @MainActor in
                guard let self = managerRef.value else { return }
                guard let userInfo = notification.userInfo,
                      let rawType = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
                    self.interruptionLog("interruption notification without valid type: \(String(describing: notification.userInfo))")
                    return
                }

                let rawOptions = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
                self.handleAudioSessionInterruption(type: type, options: options)
            }
        }

        audioSessionRouteChangeObserver = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [managerRef] notification in
            Task { @MainActor in
                guard let self = managerRef.value else { return }
                let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
                let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason)
                let currentRoute = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portName).joined(separator: ", ")
                self.interruptionLog("routeChange reason=\(String(describing: reason)) currentOutputs=[\(currentRoute)] playerRate=\(self.player?.rate ?? 0)")
                if let reason {
                    self.handleAudioRouteChange(reason: reason)
                }
            }
        }

        audioSessionResetObserver = center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [managerRef] _ in
            Task { @MainActor in
                guard let self = managerRef.value else { return }
                self.interruptionLog("mediaServicesWereReset received (media server restarted)")
            }
        }

        audioSessionLostObserver = center.addObserver(
            forName: AVAudioSession.mediaServicesWereLostNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [managerRef] _ in
            Task { @MainActor in
                guard let self = managerRef.value else { return }
                self.interruptionLog("mediaServicesWereLost received (media server terminated)")
            }
        }
    }
#endif

#if DEBUG
    var preparedNextVideoIDForTesting: String? { preparedNextPlayback?.videoID ?? preparedNextVideoID }

    /// Seed internal queue state for unit tests only. Does NOT start playback.
    func seedSignedStreamForTesting(
        videoID: String,
        url: URL,
        resolvedAt: Date = .now,
        speculative: Bool = false
    ) {
        let source: StreamResolutionSource = speculative ? .speculative : .foreground
        let expiresAt = SignedStreamURLPolicy.expirationDate(in: url)
        let diagnostics = StreamDiagnostics(
            fileExtension: url.pathExtension,
            audioBitrate: nil,
            itag: nil,
            mimeType: "unavailable",
            codec: "unavailable",
            contentLength: nil,
            approximateDuration: nil,
            resolvedAt: resolvedAt,
            expiresAt: expiresAt,
            source: source,
            resolutionID: UUID()
        )
        resolvedStreamCache[videoID] = CachedStream(
            url: url,
            resolvedAt: resolvedAt,
            expiresAt: expiresAt,
            route: activeNetworkRoute ?? .wifi,
            source: source,
            diagnostics: diagnostics
        )
    }

    func seedCachedStreamForTesting(
        videoID: String,
        url: URL,
        route: PlaybackNetworkRoute,
        resolvedAt: Date = .now,
        speculative: Bool = false
    ) {
        let source: StreamResolutionSource = speculative ? .speculative : .foreground
        let expiresAt = SignedStreamURLPolicy.expirationDate(in: url)
        let diagnostics = StreamDiagnostics(
            fileExtension: url.pathExtension,
            audioBitrate: nil,
            itag: nil,
            mimeType: "unavailable",
            codec: "unavailable",
            contentLength: nil,
            approximateDuration: nil,
            resolvedAt: resolvedAt,
            expiresAt: expiresAt,
            source: source,
            resolutionID: UUID()
        )
        resolvedStreamCache[videoID] = CachedStream(
            url: url,
            resolvedAt: resolvedAt,
            expiresAt: expiresAt,
            route: route,
            source: source,
            diagnostics: diagnostics
        )
        if speculative { speculativeStreamIDs.insert(videoID) } else { nonSpeculativeStreamIDs.insert(videoID) }
    }

    func flushPersistedStreamCacheForTesting() {
        flushPersistedStreamCache()
    }

    func resolveStreamURLForTesting(_ videoID: String, allowHLS: Bool = true) async throws -> URL {
        try await resolutionTask(for: videoID, source: .foreground, allowHLS: allowHLS).value
    }

    func preResolutionIDsForTesting(owner: String) -> [String] {
        preResolver.ids(for: owner)
    }

    var isPreResolutionBreakerOpenForTesting: Bool {
        preResolver.breaker.isOpen(now: .now)
    }

    func cachedStreamURLForTesting(_ videoID: String) -> URL? {
        reusableCachedStream(for: videoID)?.url
    }

    func hasRawCachedStreamForTesting(_ videoID: String) -> Bool {
        resolvedStreamCache[videoID] != nil
    }

    func configureRecoveryForTesting(
        requestID: UUID,
        origin: PlaybackOrigin,
        cachedURLOnly: Bool,
        hasStarted: Bool,
        startTime: TimeInterval = 0
    ) {
        playbackOrigin = origin
        activeRequestID = requestID
        activeRequestStartedAt = currentTime
        activePlaybackStartTime = startTime
        startupMetrics = StartupMetrics(
            videoID: currentPlayableTrack?.youtubeVideoID ?? "",
            streamSource: cachedURLOnly ? "In-memory cache" : "Fresh YouTubeKit resolution",
            totalStartTime: hasStarted ? 0.5 : nil
        )
    }

    func beginRecoveryForTesting(
        item: AVPlayerItem,
        requestID: UUID,
        midTrack: Bool,
        currentPosition: TimeInterval? = nil
    ) -> Bool {
        beginPlaybackRecovery(
            for: item,
            requestID: requestID,
            kind: midTrack ? .midTrackItemFailed : .startup,
            positionOverride: currentPosition
        )
    }

    func triggerStallRecoveryForTesting(item: AVPlayerItem, requestID: UUID) {
        handlePlaybackStalled(for: item, requestID: requestID)
    }

    func triggerFailedToEndRecoveryForTesting(
        item: AVPlayerItem,
        requestID: UUID,
        position: TimeInterval,
        effectiveEnd: TimeInterval?
    ) {
        handleFailedToEnd(
            for: item,
            requestID: requestID,
            position: position,
            effectiveEnd: effectiveEnd
        )
    }

    func applyCurrentEndTimeForTesting(to item: AVPlayerItem) {
        applyEffectiveEndTime(to: item, playbackRange: effectivePlaybackRange(for: currentPlayableTrack))
    }

    func seedPreparedNextForTesting(
        track: Track,
        queueIndex: Int,
        url: URL,
        route: PlaybackNetworkRoute? = nil
    ) -> (AVPlayer, AVPlayerItem) {
        let preparationID = UUID()
        let item = AVPlayerItem(url: url)
        let preparedPlayer = AVPlayer(playerItem: item)
        let range = effectivePlaybackRange(for: PlayableTrack(track: track))
        applyEffectiveEndTime(to: item, playbackRange: range)
        item.preferredForwardBufferDuration =
            PlaybackBufferPolicy.preparedNextForwardBuffer(for: preResolutionConditions)
        preparedNextPlayback = PreparedNextPlayback(
            preparationID: preparationID,
            queueIndex: queueIndex,
            track: track,
            videoID: track.youtubeVideoID,
            streamURL: url,
            route: route ?? activeNetworkRoute ?? .wifi,
            resolvedAt: .now,
            expiresAt: SignedStreamURLPolicy.expirationDate(in: url),
            item: item,
            player: preparedPlayer,
            playbackRange: range,
            preparationStartedAt: currentTime,
            readyAt: currentTime
        )
        activePreResolutionID = preparationID
        preparedNextVideoID = track.youtubeVideoID
        return (preparedPlayer, item)
    }

    var preparedNextBufferDurationForTesting: TimeInterval? {
        preparedNextPlayback?.item.preferredForwardBufferDuration
    }

    var preparedNextPlayerForTesting: AVPlayer? { preparedNextPlayback?.player }

    var preparedNextRouteForTesting: PlaybackNetworkRoute? {
        preparedNextPlayback?.route
    }

    func beginPreResolvingNextTrackForTesting() {
        beginPreResolvingNextTrack()
    }

    func resolveStreamURLForTesting(
        _ videoID: String,
        speculative: Bool,
        allowHLS: Bool = true
    ) async throws -> URL {
        try await resolutionTask(
            for: videoID,
            source: speculative ? .speculative : .foreground,
            allowHLS: allowHLS
        ).value
    }

    func cancelSpeculativeResolutionForTesting(_ videoID: String) {
        cancelSpeculativeResolution(videoID)
    }

    var isForegroundResolutionBusyForTesting: Bool {
        inFlightResolutions.values.contains { $0.source == .foreground || $0.source == .preResolution }
    }

    func takePreparedNextForTesting(queueIndex: Int, track: Track) -> (AVPlayer, AVPlayerItem)? {
        guard let prepared = takePreparedNextPlayback(
            queueIndex: queueIndex,
            track: track,
            videoID: track.youtubeVideoID
        ) else { return nil }
        return (prepared.player, prepared.item)
    }

#if os(iOS)
    func remotePlayForTesting() -> MPRemoteCommandHandlerStatus {
        handleRemotePlayCommand()
    }
#endif

    func scheduleTimingFallbackForTesting(requestID: UUID) {
        guard let player else { return }
        scheduleNearEndTimingFallbackIfNeeded(for: player, item: player.currentItem, requestID: requestID)
    }

    var hasStartupDeadlineForTesting: Bool { startupDeadlineTask != nil }

    func cancelCurrentRequestForTesting() {
        invalidateCurrentRequest()
    }

    func confirmListeningHistoryForTesting(player: AVPlayer, requestID: UUID) {
        recordListeningHistoryStartIfNeeded(player: player, requestID: requestID)
    }

    func changeNetworkRouteForTesting(to route: PlaybackNetworkRoute) {
        playbackNetworkMonitor?.cancel()
        playbackNetworkMonitor = nil
        handleNetworkRouteChange(to: route, description: "test")
    }

    func protectPreparedVideoForTesting(_ videoID: String) {
        preparedNextVideoID = videoID
    }

    var recoveryAttemptForTesting: (requestID: UUID, kind: String, resumeAt: TimeInterval, shouldPlay: Bool)? {
        guard let attempt = recoveryAttempt else { return nil }
        return (attempt.requestID, attempt.kind.rawValue, attempt.resumeAt, attempt.shouldPlay)
    }

    var retriedRequestIDForTesting: UUID? { retriedPlaybackRequestID }
    var playbackOriginForTesting: PlaybackOrigin? { playbackOrigin }
    var currentPlayerForTesting: AVPlayer? { player }

    func seedQueueForTesting(
        tracks: [Track],
        currentIndex: Int,
        manualQueueCount: Int = 0
    ) {
        queueEntries = tracks.enumerated().map { index, track in
            let isUpcomingManual = index > currentIndex
                && index <= currentIndex + manualQueueCount
            return QueueEntry(
                track: track,
                provenance: isUpcomingManual ? .manual : .automatic
            )
        }
        self.currentIndex = currentIndex
        // Set a fake currentPlayableTrack so queue mutation guards pass.
        if tracks.indices.contains(currentIndex) {
            self.currentTrack = tracks[currentIndex]
            self.currentPlayableTrack = PlayableTrack(track: tracks[currentIndex])
        }
    }

    func seedRecommendationQueueForTesting(
        tracks: [Track],
        currentIndex: Int,
        manualQueueCount: Int = 0,
        identitiesByVideoID: [String: SongIdentity]
    ) {
        seedQueueForTesting(
            tracks: tracks,
            currentIndex: currentIndex,
            manualQueueCount: manualQueueCount
        )
        playbackOrigin = .recommendations
        recommendationTransportMetadata = identitiesByVideoID.mapValues { identity in
            RecommendationTransportMetadata(
                canonicalIdentity: identity,
                youtubeTitle: identity.title,
                youtubeChannel: identity.artist
            )
        }
    }

    /// Gives the testing queue a Radio session with this station attached, without playing anything.
    func attachRadioStationForTesting(_ context: RadioSessionContext) {
        if recommendationRadioSession == nil { startRecommendationSession(anchor: context.seed) }
        recommendationRadioSession?.attach(station: context, recentlyPlayed: [])
        activeRadioStationID = context.stationID
    }

    var radioExclusionsForTesting: RadioExclusions? { recommendationRadioSession?.station?.exclusions }
    var radioSeedTitlesForTesting: [String] { recommendationRadioSession?.station?.allSeeds.map(\.cleanedTitle) ?? [] }

    func seedManualSearchForTesting(_ track: PlayableTrack) {
        queueEntries = []
        currentIndex = nil
        currentTrack = nil
        currentPlayableTrack = track
        playbackOrigin = .search
    }

    func seedInterruptionStateForTesting(
        state: PlaybackState,
        requestID: UUID = UUID(),
        wasPlayingBeforeInterruption: Bool? = nil,
        player: AVPlayer? = nil
    ) {
        self.activeRequestID = requestID
        self.state = state
        if let wasPlayingBeforeInterruption {
            self.activeInterruptionContext = InterruptionContext(
                requestID: requestID,
                wasPlaying: wasPlayingBeforeInterruption
            )
        } else {
            self.activeInterruptionContext = nil
        }
        if let player {
            self.player = player
        }
    }

    func triggerPlaybackCompletionForTesting(
        for item: AVPlayerItem,
        requestID: UUID,
        source: PlaybackCompletionSource
    ) {
        handlePlaybackCompletion(for: item, requestID: requestID, source: source)
    }

    func isNearEffectivePlaybackEndForTesting(
        position: TimeInterval,
        effectiveEndTime: TimeInterval?,
        tolerance: TimeInterval = 2.0
    ) -> Bool {
        isNearEffectivePlaybackEnd(position: position, effectiveEndTime: effectiveEndTime, tolerance: tolerance)
    }

    func hydrateTrackDurationForTesting(
        for track: Track,
        requestID: UUID
    ) async {
        startMetadataHydrationForTesting(for: track, requestID: requestID)
        if let task = metadataHydrationFlights[normalizedVideoID(track.youtubeVideoID)]?.task {
            _ = await task.result
        }
    }

    func startMetadataHydrationForTesting(for track: Track, requestID: UUID) {
        hydrateTrackDurationIfNeeded(
            for: track, playableTrack: PlayableTrack(track: track), requestID: requestID
        )
    }

    func waitForMetadataHydrationForTesting(videoID: String) async {
        if let task = metadataHydrationFlights[normalizedVideoID(videoID)]?.task {
            _ = await task.result
        }
    }

    var completedPlaybackRequestIDForTesting: UUID? {
        completedPlaybackRequestID
    }

    var temporaryValidatedUIDurationForTesting: TimeInterval? {
        get { temporaryValidatedUIDuration }
        set { temporaryValidatedUIDuration = newValue }
    }

    var recommendationUpcomingCountForTesting: Int {
        recommendationUpcomingCount
    }

    func appendRecommendationsForTesting(
        _ recommendations: [ResolvedRecommendation],
        seed: PlayableTrack
    ) {
        appendRecommendations(recommendations, seed: seed)
    }

    func startRecommendationSessionForTesting(anchor: RecommendationSeed) {
        startRecommendationSession(anchor: anchor)
    }

    var isWaitingForRadioForTesting: Bool { radioContinuationTask != nil }

    func failPlayerItemForTesting(_ item: AVPlayerItem, requestID: UUID) {
        handlePlayerFailure(
            item,
            videoID: currentPlayableTrack?.youtubeVideoID ?? "",
            requestID: requestID,
            requestStartedAt: currentTime,
            usedCachedStream: false
        )
    }

    func setRepeatModeForTesting(_ mode: RepeatMode) {
        self.repeatMode = mode
    }
#endif

    private func queueLog(_ message: String) {
#if DEBUG
        print("[Queue] \(message)")
#endif
    }

    private static func errorMessage(for error: Error) -> String {
        if
            let localizedError = error as? LocalizedError,
            let description = localizedError.errorDescription,
            !description.isEmpty
        {
            return description
        }

        return error.localizedDescription
    }

#if DEBUG
    private static func redactedDiagnosticText(_ text: String) -> String {
        guard let expression = try? NSRegularExpression(
            pattern: #"\b[A-Za-z][A-Za-z0-9+.-]*://[^\s<>\"']+"#
        ) else {
            return "unavailable"
        }

        var redactedText = text
        let fullRange = NSRange(text.startIndex..., in: text)
        let matches = expression.matches(in: text, range: fullRange)

        for match in matches.reversed() {
            guard
                let textRange = Range(match.range, in: redactedText),
                let originalRange = Range(match.range, in: text)
            else {
                continue
            }

            let uri = String(text[originalRange])
            let host = URLComponents(string: uri)?.host
            let replacement = host.map { "<URI host=\($0)>" } ?? "<URI redacted>"
            redactedText.replaceSubrange(textRange, with: replacement)
        }

        return redactedText
    }
#endif
}
