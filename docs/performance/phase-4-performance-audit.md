# Phase 4: whole-app performance audit

Measured 22 December 2026 on an iPhone 14 Pro Max (iOS 26.7.1), Release configuration, Wi-Fi, on battery, Low Power Mode off,
artist model, song graph and acoustic matching all on. Baseline: `0eb0c31`. Work: branch `feature/phase4-performance`.

## How it was measured

- A Release build under its own bundle ID (`Ali.Phase4.Shaudi`) with a copy of the real library (150 songs, 5 playlists, 903 history
  entries). No test ever ran in, or wrote to, the real app.
- A throwaway UI-test project drove that copy like a person. It is not part of this repository.
- CPU: `XCTCPUMetric`, 30 s windows, same song on both builds. Drain: Instruments Power Profiler. Start and gap times: the app's own
  listening history, which records when playback is confirmed.

## Fixed

| Problem | Evidence | Fix |
|---|---|---|
| **Songs played from Search got no artist and no recommendations.** `play()` built the recommendation seed from the cleaned title and channel, and cleaning removes what identifies the artist ("Artist - Title", "- Topic", "VEVO"). Since `f77bad9`; only songs the app had already learned escaped it. | White Tee: blank artist, queue still empty after 100 s | Identify from the original metadata. White Tee shows Lil Peep and has three recommendations 4.2–4.7 s after the tap |
| **Repeat One was a cold start every time**: the player was rebuilt and nothing was prepared | 0.6–1.4 s of silence in all 19 repeats from December 18 to 21 in the real history; 0.70–0.89 s on the phone | A repeating song is prepared as its own next song: **0.08–0.13 s** |
| **Leaving Repeat One in Radio left the next song unprepared** | 0.77 s gap, against 0.15–0.22 s normally | The toggle refreshes what comes next in every kind of queue: **0.18 s** |
| **Search failed whenever Google refused the API key** | HTTP 403, "Permission denied on the service"; see "Needs you" | Falls back to the keyless search recommendations already use, inside the same rate-limit breaker |
| **Tapping a Search result waited for a metadata request** the results page had already answered | Code path; one round trip | Request only when the length is unknown |
| **The whole listening history was read on the main thread before a Search song could start** | 59 of the 62 ms spent in `play()`, growing with the history | Read when recommendations first need it, once the song is playing |
| **Now Playing redrew the whole screen four times a second**: artwork identity, a scan of every playlist, the lyrics panel | 7.4% CPU | The clock lives in the progress bar: **3.0%** |
| **Word-synced lyrics laid out the entire list 30 times a second**, with a mask and glow for every word of the line | 23.7% CPU | The fill is an overlay and only the sung word is masked: **15.9%** |
| **"AC/DC" became "AC", "Sleeping with Sirens" became "Sleeping"** as keys for exclusions, variety and taste (from `0eb0c31`) | Read in code, covered by a test | Only joiners that nearly always separate credits count |
| **Tests could erase real recommendation feedback** | `RecommendationFeedbackStore.shared` used the real store | Hosted tests get their own store |
| **Busy machines crashed the test process** | Two fake backends captured themselves `unowned` | Strong captures; the fakes hold no reference back |
| Two flaky pre-resolution tests | Fixed number of scheduler yields | Wait for the expected state; 10 of 10 repeated runs pass |
| **The Swift compiler crashed when the tests were built with optimization** | `EarlyPerfInliner` on the destructor of `Box` in `RecommendationGraphLiveTests` | The one-line workaround `WeakReference` already had; the whole test target now builds with `-O` |

## Where it stands now (Wi-Fi)

| Measurement | Result |
|---|---|
| Cold launch | 0.48 s |
| First play of a song never looked up, tapped 1.5 s after the results appear | sound 0.57, 0.62, 0.68, 0.69 s after the tap (four songs) |
| White Tee from Search, stream address already saved | 0.38–1.06 s in eight runs; the cause of the spread was not isolated |
| Next, with the song prepared / tapped rapidly | 0.21–0.32 s / 0.29–0.60 s |
| Silence between songs in the background | 0.15–0.22 s |
| Search results after the last key, including the 0.7 s typing pause | 1.1–2.2 s |
| CPU: background / Library / Now Playing / word-synced lyrics | 0.1% / 0.1% / 3.0% / 15.9% |
| Whole-phone drain: background playback at the home screen / lyrics open | 6.3 / 8.6% per hour, screen on at 23% brightness |
| Memory: Now Playing / background / Library / lyrics / after 20 minutes in the background | 58 / 74 / 75 / 90 / 87 MB |
| Library scrolling, fast flicks | no hitches |
| Manual backup during playback | 0.57 s, playback uninterrupted |
| Thermal state | nominal in every run |

Twenty minutes in the background from White Tee played six recommendations back to back, each to its last second: Juice WRLD,
$uicideboy$, Yung Lean, XXXTENTACION, Juice WRLD, 6 Dogs. "lil pep whte tee", "tame impala less i know" and "kendrik lamar not like
us" each returned the intended song first.

## Tests

Full suite on the Simulator: 902 tests, 866 passed, 35 opt-in live tests skipped, 1 failed (see Limitations). The repeat code then got one
more check, for a trim edited while the song repeats; the seven playback and queue classes it touches passed again, 98 of 98.

## Installed

The production Release build (`Ali.Shaudi`) of this branch was installed over the existing app on 22 December 2026 and opened. All 150
songs, 5 playlists, their memberships, 903 history entries and every setting were identical before and after.

## Reviewed and left alone

- Network-route handling, buffer policy and the removal of the 30 s playback checkpoints: read, consistent with the measurements.
- Remembering artwork identities between redraws: tried and removed. Library scrolling used the same CPU (1.65 s against 1.62 s).
- Sorting the most played songs and finding a result in the library: about 50 ms and 40 ms in a 25 s session of searching and playing.

## Regression risks

- `play()` now identifies a Search song from its original title. An upload titled "Something - Else" by an unknown channel is read as
  artist and title, as Library songs already were.
- During Repeat One a second, partly loaded player exists, exactly as it does for any other next song.
- When Google refuses the key, Search shows only songs from YouTube Music's catalogue, and one page of them.
- Now Playing's time and slider refresh themselves; the rest of the screen refreshes only when playback state changes.

## Limitations

- **Cellular was not measured.** The phone reaches this Mac over Wi-Fi only, so turning Wi-Fi off ends the test.
- Drain figures are short whole-phone samples, for comparing screens, not a battery-life estimate.
- Repeat One still downloads the song again for each repeat: AVPlayer drops an HLS song once it has ended. Rewinding the finished player
  was tried and fetched it all again too.
- `AmbientLoveLetterTests.testAppearanceCompletionReschedulesWithoutOverlappingPendingWork` failed in both full runs and in 1 of 10
  repeated runs on its own. It counts scheduler turns, in code this phase does not touch.

## Needs you

1. **YouTube API key.** Google refused it at 10:00, accepted it at 10:32 and refused it again at 11:03, for every bundle ID. It is also
   published in this repository (`Secrets.xcconfig.example`), so make a new one in Google Cloud Console, restrict it to the app, and
   replace both copies. Until then Search uses the fallback, and Add by URL can fail.
2. **Cellular.** Connect the phone with a USB cable, then turn Wi-Fi and Low Power Mode off, and the measurements above can be repeated
   over cellular in the separate copy. Do not run the unit tests against the real app: they are hosted inside it.
3. **iCloud Drive.** Settings > Backup & Restore > choose a folder in iCloud Drive, tap Back Up Now, and check that the file appears in the
   Files app on another device. Backups are currently kept on the iPhone only.
