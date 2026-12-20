# Lyrics Backend Architecture & UI Interface Contract

This document defines the stable Swift interface between the Lyrics backend (`LyricsModels.swift`, `LyricsParsingAndMatching.swift`, `LyricsProviders.swift`, `LyricsStoreAndService.swift`) and the upcoming Lyrics UI.

## Ownership Boundary

- **Backend owns:** recording matching, Arabic normalization & cross-script rescue, modular providers (`LRCLIBLyricsProvider`, `YouTubeCaptionLyricsProvider`), LRCLIB YAML / LRC / ELRC / YouTube `json3` parsing, SponsorBlock `music_offtopic` piecewise timing adjustment, per-video manual offset persistence, LRU disk + negative caching, deduplication, cancellation, and playback-critical yielding.
- **UI owns:** visual presentation in `NowPlayingView` (or dedicated lyrics sheet/overlay), auto-scroll & manual-scroll pause behavior, word/line highlight animations, tap-line-to-seek gesture wiring, offset adjustment controls, and empty/instrumental/error states.
- **Do not bypass `LyricsController`:** UI views must not call `URLSession`, `LyricsResolver`, or provider types directly.

---

## Single Entry Point: `PlaybackManager.lyricsController`

`PlaybackManager` exposes:

```swift
// Shared @MainActor controller tied to the active playback session.
let lyricsController: LyricsController

// Normalized lookup request for the active song (reuses raw title/channel,
// userArtistOverride, display metadata, duration, and cached officialArtworkISRC).
var currentLyricsLookupRequest: LyricsLookupRequest? { get }

// Seeks playback directly to a tapped lyric line, applying the inverse
// SponsorBlock + manual offset mapping and clamping to any trimmed track range.
func seek(toLyricLine line: LyricsLine)
```

---

## `LyricsController` API (`@MainActor ObservableObject`)

```swift
@Published private(set) var state: LyricsResolutionState
@Published private(set) var activeVideoID: String?

func loadLyrics(for request: LyricsLookupRequest, priority: LyricsPriority = .userInitiated)
func refreshLyrics(for request: LyricsLookupRequest)
func cancelActiveLoad()

// Per-video persisted manual timing offsets (clamped to -180...180 s).
func setManualOffset(_ seconds: TimeInterval, forVideoID videoID: String)
func nudgeManualOffset(by delta: TimeInterval, forVideoID videoID: String)
func syncLine(_ line: LyricsLine, toVideoTime videoTime: TimeInterval, forVideoID videoID: String)
func resetManualOffset(forVideoID videoID: String)

// Hot-path timeline helpers (O(log N) binary search, zero allocations).
func timelineSnapshot(atVideoTime videoTime: TimeInterval) -> LyricsPlaybackSnapshot?
func videoSeekTime(for line: LyricsLine) -> TimeInterval?
```

### Lifecycle & Stale-Response Safety
- Call `loadLyrics(for:)` **only when the Lyrics view is opened** (or when `playbackManager.currentPlayableTrack?.youtubeVideoID` changes *while* the Lyrics view is visible). Never trigger lyrics fetches during app launch, Library/Playlist scrolling, Search results, or playback startup.
- `loadLyrics(for:)` automatically cancels any prior track's in-flight request and tracks a monotonic generation counter — delayed responses from a previous song can **never** overwrite the active song's state.
- Calling `loadLyrics(for:)` repeatedly for the same `videoID` while already `.loading`, `.loaded`, or `.instrumental` is a no-op.
- Use `refreshLyrics(for:)` for an explicit user **Retry** button (bypasses cached negative misses and re-runs resolution).

---

## Exhaustive UI State Machine (`LyricsResolutionState`)

Switch exhaustively on `lyricsController.state`:

```swift
switch lyricsController.state {
case .idle:
    // Lyrics not yet requested.
case .loading(let videoID):
    // Show lightweight loading skeleton/spinner.
case .loaded(let payload):
    // payload.document: LyricsDocument
    // payload.timing:   LyricsTimingAdjustment
    // payload.mapper:   LyricsTimelineMapper
    // payload.fromCache: Bool
    //
    // Render according to payload.document.syncKind:
    //   .wordSynced  -> line list with word-level progress on the active line
    //   .lineSynced  -> line list with active line highlight & auto-scroll
    //   .plain       -> scrollable plain lyrics (disable sync/seek/offset controls)
case .instrumental(let document):
    // Explicitly confirmed instrumental track (e.g., LRCLIB instrumental == true).
    // Show dedicated "Instrumental" state — NOT an error or "Lyrics unavailable".
case .unavailable(_, let reason):
    // Handle gracefully:
    //   .notFound              -> "Lyrics unavailable for this song" + subtle Retry
    //   .offline               -> "Connect to the internet to load lyrics" + Retry
    //   .rateLimited(let sec)  -> "Lyrics temporarily busy" (honors Retry-After)
    //   .insufficientMetadata  -> "Lyrics unavailable for this track"
    //   .cancelled             -> ignore / return to idle
}
```

### Document & Line Metadata Exposed to UI
- `document.syncKind`: `.wordSynced`, `.lineSynced`, `.plain`, `.instrumental`.
- `document.lines`: `[LyricsLine]`, deterministic `id: Int` (`0..<lines.count`) safe for `ScrollViewReader` and `ForEach`.
- `line.words`: `[LyricsWord]` (`id`, `text`, `trailingWhitespace`, `startTime`, `endTime`, `progress(atLyricTime:) -> Double`). Render each word as `word.text + word.trailingWhitespace` so English spacing and CJK/punctuation tokens both render cleanly without double spaces.
- **RTL & Arabic Support:**
  - `document.isRTL: Bool` indicates overall track direction (`>= 45%` RTL lines).
  - `line.isRTL: Bool` indicates **per-line** direction (`>= 35%` RTL scalars), enabling accurate mixed-direction alignment in bilingual Arabic/English tracks. Apply `.multilineTextAlignment(line.isRTL ? .trailing : .leading)` and `.environment(\.layoutDirection, line.isRTL ? .rightToLeft : .leftToRight)` on RTL lines/word wraps.
- `document.isStudioFallbackForAlternateVersion`: when `true`, consider showing a subtle caption (e.g., `"Studio lyrics"`).
- `document.attributionText`: subtle footer attribution (`"Lyrics via LRCLIB"`, `"Captions via YouTube"`). Append `"• Timing via SponsorBlock"` when `payload.timing.source == .sponsorBlock`.

---

## Timeline Synchronization & Offset Controls Contract

### Critical Time Source Rule
Always pass **`playbackManager.currentPlaybackTime`** (raw YouTube video seconds) — **NOT** `currentPlaybackProgressTime` (which subtracts user trim `playbackStartTime`).

Why: SponsorBlock `music_offtopic` segments and YouTube native captions live on the raw video timeline. Passing `currentPlaybackTime` guarantees trimmed tracks stay automatically aligned without double-subtracting the trim start.

### `LyricsPlaybackSnapshot` Fields
`lyricsController.timelineSnapshot(atVideoTime: rawTime)` returns:
- `activeLineIndex: Int?` — `nil` before the first line, during long (>5 s) instrumental interludes, or after the last line.
- `activeWordIndex: Int?` & `activeWordProgress: Double` (`0...1`) — populated on `.wordSynced` tracks.
- `lyricTime: TimeInterval` — exact mapped lyric timestamp for calling `word.progress(atLyricTime: snapshot.lyricTime)` on all words of the active line.
- `isInOffTopicSegment: Bool` — `true` while playing through a SponsorBlock non-music MV intro/skit/outro (ideal for showing a subtle `"Intro"` / `"Music video intro"` indicator).
- `isBeforeFirstLine: Bool` / `isAfterLastLine: Bool`.

### Manual Offset Sign Convention & Controls
Formula: `lyricTime = mappedVideoTime + manualOffsetSeconds`
- **Positive (`+0.25s`, "Earlier"):** advances lyrics earlier — use when highlighted lyrics lag behind the vocals.
- **Negative (`-0.25s`, "Later"):** delays lyrics later — use when highlighted lyrics run ahead of the vocals.
- **One-Tap Line Sync:** `lyricsController.syncLine(line, toVideoTime: rawTime, forVideoID: id)` computes the exact offset to snap `line.startTime` to the current playback moment without requiring the user to reason about signs.
- **Auto-Sync Confidence Cue:** When `payload.timing.autoSyncConfidence == .uncertain` and `!payload.timing.hasUserManualOffset`, the UI may gently highlight the `"Sync"` control so the user knows manual fine-tuning is available (for example, on Arabic music videos or extended MV arrangements where SponsorBlock cannot reconcile the full duration delta).
- Manual offsets persist permanently per `videoID` in `Application Support/Shaudi/Lyrics/manual_offsets.json` (never evicted by LRU cache pruning) and apply immediately in memory.

### Tap-Any-Line-to-Seek
Only enable tap-to-seek when `payload.document.syncKind.isSynced && line.isSynced`:
```swift
playbackManager.seek(toLyricLine: line)
```
This automatically maps `line.startTime` back through the inverse SponsorBlock + manual offset transform and clamps safely inside any track trim window.

---

## Battery & Performance Rules for UI Implementation

1. **Do NOT increase `NowPlayingView`'s root `0.25 s` timer.** Keep the root view at 4 Hz so artwork, gestures, and controls never re-evaluate at high frequency.
2. **Isolate lyrics ticks inside a child view** that is mounted **only while Lyrics are visible**:
   - **When paused or backgrounded:** render a single static snapshot (0 Hz timer, 0% CPU/GPU).
   - **Line-synced tracks:** evaluate `timelineSnapshot` at `~5 Hz` (`0.2 s`) and only trigger layout/scroll changes when `activeLineIndex` changes.
   - **Word-synced tracks:** wrap **only the active line** in `TimelineView(.periodic(from: .now, by: 1.0 / 30.0))` (30 fps is smooth for word fills/lifts and halves CPU/GPU draw power vs 60 fps); keep inactive lines static structs.
3. **Avoid per-frame animated blurs:** keep dynamic background gradients/blurs static per song rather than re-blurring on lyric ticks.

---

## Backend Guarantees & Constraints Preserved

- **Zero playback startup regression:** `LyricsResolver` yields while `RecommendationPlaybackActivity.isAudioCritical` is `true`, uses a dedicated 2-connection ephemeral `URLSession`, and never runs during HLS/M4A stream extraction.
- **Zero extra YouTube `/player` requests:** `YouTubeCaptionLyricsProvider` reads `YouTubeCaptionTrack` metadata harvested from YouTubeKit's already-completed `.visionOS` extraction response and only fetches `fmt=json3` on demand when LRCLIB misses and the YouTube rate-limit circuit breaker is closed.
- **Zero duplicate metadata lookups:** `LyricsResolver` reuses `OfficialArtworkResolver`'s cached `OfficialArtworkMatch` (`matchedArtist`, `matchedTitle`, `albumTitle`, `isrc`).
- **Modular providers:** Add, reorder, or remove any `LyricsProvider` or `LyricsTimingProvider` implementation in `LyricsResolver(providers:timingProvider:)` without modifying `LyricsController` or any UI code.

---

## Handoff Status for UI Implementation

- **Backend branch:** `feature/lyrics-backend` (branched from `main` at `15829da`, worktree at `/Users/alialanbari/Developer/Shaudi-lyrics-backend`).
- **SwiftPM dependency:** Pinned to remote `https://github.com/Ali-Al-Anbari/YouTubeKit` at revision `97e5bcbefaca5c4ca15eb929559ca295ef07c2f1` (`shaudi-lyrics-captions`).
- **UI files intentionally untouched:** `NowPlayingView.swift`, `MiniPlayerView.swift`, and all other views remain unmodified on `feature/lyrics-backend` so UI implementation can branch directly from `feature/lyrics-backend` without merge conflicts.
- **Quick UI integration checklist:**
  1. Branch the UI worktree directly from `feature/lyrics-backend` (do not merge into `main` until both backend + UI are validated together).
  2. Observe `playbackManager.lyricsController` inside the lyrics UI view; call `loadLyrics(for:)` only when lyrics are opened or when `playbackManager.currentPlayableTrack?.youtubeVideoID` changes while lyrics are visible.
  3. Pass `playbackManager.currentPlaybackTime` (raw video seconds) into `timelineSnapshot(atVideoTime:)` and call `playbackManager.seek(toLyricLine:)` for tap-to-seek.
  4. Render per-line RTL using `line.isRTL`, and handle `.instrumental(let doc)` separately from `.unavailable(_, let reason)`.
  5. Surface a compact sync control backed by `nudgeManualOffset(by:forVideoID:)`, `syncLine(_:toVideoTime:forVideoID:)`, and `resetManualOffset(forVideoID:)` (optionally highlighting it when `payload.timing.autoSyncConfidence == .uncertain && !payload.timing.hasUserManualOffset`).

