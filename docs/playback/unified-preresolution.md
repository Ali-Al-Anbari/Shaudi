# Unified playback URL pre-resolution

One scheduler decides which stream URLs are resolved before a tap. It owns no cache and no resolver.

```
 screens ──► PlaybackManager.preResolve(ids, owner:, context:, priority:, debounce:)
                         │
                 PreResolutionScheduler   (queue, priority, dedup, concurrency, breaker, stats)
                         │  Backend closures
 PlaybackManager.resolutionTask(for:source: .speculative)   ← the same function foreground playback uses
                         │
 resolvedStreamCache / inFlightResolutions   ← the only cache; SignedStreamURLPolicy expiry; bounded
```

Foreground playback and prepared-next never queue in the scheduler. They call `resolutionTask` directly, and the scheduler
yields to them (see "Starvation protection"). A tap on a song the scheduler is resolving **joins** that in-flight task
(the existing join in `resolutionTask`), so promotion costs nothing and nothing is restarted.

## Scope

Stream URLs and metadata only. No audio download, no buffering beyond the existing prepared-next item. Native HLS
(`YouTubeHLSAudio`) and the progressive M4A fallback are untouched: the scheduler calls the same `resolutionTask`.

## Priority classes (lower runs first)

| # | Class | Who |
|---|-------|-----|
| 0 | `explicit` | A tap: foreground path, plus a promoted queued/in-flight speculative entry |
| 1 | `preparedNext` | `beginPreResolvingNextTrack` (direct, not queued) |
| 2 | `immediate` | Track detail song, resume song of the open Radio station |
| 3 | `visibleTarget` | visible Search results, playlist Play / Shuffle heads |
| 4 | `upcoming` | queue and Radio window after the prepared-next song |
| 5 | `background` | Library, History, Recents, Top Tracks, Collection, saved stations, playlist recommendations, station seeds |

(The first three are the user-visible ordering in the request; `visibleTarget` through `background` map to its items 4-6.)

## API for other systems

```swift
playbackManager.preResolve(["videoID", …], owner: "my.screen", context: .library, priority: .background, debounce: .milliseconds(250))
playbackManager.cancelPreResolution(owner: "my.screen")      // navigation, new query, scrolling away
playbackManager.promotePreResolution(for: "videoID")         // the user chose it
playbackManager.preResolutionConditions                      // size your own lists: .searchTargets .listTargets .queueLookahead
playbackManager.preResolutionStats()                         // per-context counters
```

* `preResolve` **replaces** everything `owner` asked for before. Ids are in priority order. Duplicates across owners are one request.
* An owner is one screen or list. Rows of a list use `PreResolutionViewport` and `.preResolvesWhileVisible(id, order:, in:)`:
  rows report scroll visibility (`onScrollVisibilityChange`), the first N visible are submitted 250 ms after scrolling settles.
* Counts are starting targets, not quotas: they come from `PreResolutionConditions` and shrink on cellular, constrained or expensive
  networks, Low Power Mode, and a warm device.

### Gemini's artwork resolution

Artwork is not routed through this scheduler (it is not a stream URL and must not take stream slots). To coordinate:

1. Use the same *screen* signal: start artwork work when a row becomes visible, cancel it when it leaves. `PreResolutionViewport`
   shows the pattern; copying its approach for artwork needs no change here.
2. Read `PreResolutionConditions` (`playbackManager.preResolutionConditions`): if `maxConcurrent == 0` (audio-critical playback,
   memory pressure, serious thermal state, no network) defer optional artwork work too, and cap it to the same concurrency.
3. Respect the circuit breaker's idea: on HTTP 429 or "unusual traffic" back off exponentially (15 s doubling, 10 min cap) per host.
4. If artwork ever needs a stream-adjacent request (for example a song-to-videoID lookup), add a `PreResolutionContext` case
   and submit through `preResolve`; do not add a second cache.

`ArtworkStorage.swift` and the artwork views were not edited by this work.

## Scheduling behaviour

* **Dedup**: one entry per video id across every owner; an entry lives while any owner wants it. A video with a valid cached URL is never requested.
* **Adaptive concurrency** (`PreResolutionConditions.maxConcurrent`): 2 on unconstrained Wi-Fi; 1 on cellular, expensive, constrained,
  Low Power Mode or fair thermal state; 0 on serious/critical thermal, no network, memory pressure, audio-critical playback, or while a
  foreground / prepared-next resolution is in flight.
* **Starvation protection**: nothing starts while `RecommendationPlaybackActivity.isAudioCritical` (startup, buffering, seeking,
  retrying, recovery). When a foreground request starts, running speculative work other than the tapped song is cancelled and
  requeued (not dropped); the queue resumes after playback is steady (re-checked every second).
* **Debounce / cancellation**: a new list from the same owner cancels a pending debounce, so typing never reaches the network;
  navigation (`onDisappear`), a changed query, and scrolling past a row cancel its request. A running resolution is cancelled only
  if playback does not need it.
* **Expiry**: `SignedStreamURLPolicy` (15 min safety margin, 4 h cap without an expiry) is applied on every read.
  Wi-Fi/cellular switches evict speculative URLs (existing behaviour, now covering the scheduler's entries).
* **Bounded cache**: at most 24 speculative and 64 total cached URLs, oldest evicted first, never what current/prepared-next/the
  next three queue songs need; a memory warning clears everything unneeded and pauses the scheduler for 60 s.
* **Circuit breaker**: three consecutive failures, or one rate-limit signal (429, "too many requests", "unusual traffic"), open it for
  15 s, doubling to 10 min; one probe after the back-off. A failed song is not retried for 60 s. Open breaker starts nothing.
* **Recommendation intelligence / acoustic enrichment** already stand down on `isAudioCritical`. The scheduler uses the same flag, so
  both defer together and neither starves the other: they do not share a queue, and neither holds a lock the other needs.

## Playlists

* Opening a playlist (`preResolvePlaylistHeads`) resolves the first two playable songs in regular order and the first two in the
  **predetermined shuffled order** (at most four unique resolutions). It never touches the active queue.
* The shuffled order (`predeterminedShuffleOrder`) is created once per playlist open and kept: removed songs drop out, added songs
  are appended in random order, nothing else moves. Play with Shuffle on starts that exact order (no reshuffle), then consumes it, so
  the next shuffle session gets a fresh random order. Row taps with Shuffle on use the same plan.
* Choosing a mode (Play or Shuffle) cancels the other mode's speculative requests.

## Known limits

* A mid-playback Shuffle toggle still reshuffles the remaining songs of the active playlist (existing behaviour); the next song is
  covered by prepared-next, not by the plan.
* Search has no recommendations surface in this app version, so there is nothing to pre-resolve there.
* `PlaybackRegressionBenchmarkTests` end-of-test abort (`swift_task_dealloc_specific`) is fixed: `buildReport` now sanitizes
  non-finite `Double` values (`NaN`/`Infinity` from empty arms such as `SHAUDI_REBUFFER_ONLY=1`) to `NSNull` so
  `JSONSerialization` never raises an uncaught ObjC `NSInvalidArgumentException` across the async frame. Verified on device
  over cellular in both `rebufferOnly` and full 3-round stress runs (`exit 0`, valid JSON report).
* Rate-limit detection is textual on the error description; YouTubeKit does not expose an HTTP status.
* Bytes are measured from device interface counters; YouTubeKit has no per-request meter.

## Measured on device

iPhone 14 Pro Max, Debug build, real YouTube streams, muted, **Wi-Fi** (recorded by NWPathMonitor; thermal nominal, Low Power Mode off).
Cold and warm trials alternate order each round (10 rounds). "Warm" = resolved through the screen's real entry point, 1.5 s dwell, then the tap.
Tap-to-audible-playback, median (p95), ms:

| Location (entry point) | Cold | Pre-resolved | Saved | n cold / warm |
|---|---|---|---|---|
| Search tap (`preResolve` + `promote`, `play(PlayableTrack)`) | 1948 (2901) | 798 (862) | 1150 | 10 / 8 |
| Playlist Play, regular order (`preResolvePlaylistHeads` + `restartPlaylist`) | 2181 (2664) | 756 (1173) | 1424 | 10 / 10 |
| Playlist Play, predetermined shuffle | 2055 (2713) | 702 (868) | 1353 | 10 / 9 |
| Radio station resume (`play(..., canonicalIdentity:)`) | 2313 (2752) | 770 (960) | 1543 | 10 / 10 |
| Tap 350 ms after pre-resolution began (promotion: joins the in-flight task) | 2328 (2378) | 1907 (2587) | 420 | 9 / 10 |

The 4 non-starting trials were YouTube refusing individual videos ("blocked here or need a sign-in check"), in both arms.
Background resolution itself took ~1.6 s per song (median 1545-1669 ms by location), off the tap path.

Regression budgets (10 rounds, alternating; flood = 12 background songs submitted just before the tap):

| | no speculative work | with flood | delta | budget |
|---|---|---|---|---|
| fresh startup median | 2324 ms | 2256 ms | -68 ms | +100 ms |
| cached startup median | 776 ms | 686 ms | -90 ms | +20 ms |

Rapid search while a song plays (50 new result lists, 120 ms apart, 250 ms debounce, then 8 s to settle): 0 resolutions started during
typing, 5 for the final list (5 completed, 0 failed); 0 of 1204 playback samples not playing; main-thread stall p99 1-10 ms (max 16-141 ms,
one run); CPU 0.36-0.54 cores; memory 43-68 MB; about 2.1-2.8 MB moved on the device interface (includes the playing audio).

Data: interface byte counters per trial (whole device, so noisy). A search tap costs the same either way (one resolution, ~1.3-1.6 MB:
YouTube page and player data). Playlist open resolves up to four songs, which cost about +0.6 to +1.0 MB over a cold single start
(1.76 -> 2.72 MB regular, 1.98 -> 2.59 MB shuffle).

### Measured on cellular

iPhone 14 Pro Max, Debug build, real YouTube streams, muted, **Cellular** (`NWPathMonitor` cellular, `expensive=true`, `constrained=false`, thermal nominal, Low Power Mode on), 3 alternating rounds. Both regular (first 2) and predetermined shuffle (first 2) playlist heads are preserved on cellular:

| Location | Cold median | Pre-resolved median | Saved | Bytes (cold -> warm) |
|---|---|---|---|---|
| Search tap | 2702 ms | 790 ms | 1911 ms | 1.52 -> 1.53 MB |
| Playlist Play, regular order | 2413 ms | 914 ms | 1498 ms | 1.62 -> 1.82 MB |
| Playlist Play, predetermined shuffle | 2467 ms | 972 ms | 1495 ms | 1.60 -> 1.85 MB |
| Radio station resume | 2096 ms | 782 ms | 1313 ms | 1.60 -> 1.61 MB |
| Tap 350 ms into pre-resolution | 2293 ms | 1973 ms | 320 ms | 1.53 -> 1.53 MB |

Cellular flood budget (3 rounds): fresh clean 2654 ms vs flood 2537 ms (delta -117 ms, budget +100 ms); cached clean 956 ms vs flood 907 ms (delta -49 ms, budget +20 ms). Cellular rapid search churn: 0 started during typing, 0/1263 playback samples not playing, p99 stall 1 ms, CPU 0.27 cores, memory 44 -> 44 MB.

### Not measured

* iPhone 16 (Veda's phone is paired but not ours to use).
* Recommendation-model load running alongside the churn test (the older `PlaybackRegressionBenchmarkTests` covers that load; both
  rely on the same `isAudioCritical` gate).
