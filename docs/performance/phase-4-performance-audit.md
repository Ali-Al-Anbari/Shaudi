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
| **The first version of that fallback went around YouTube's limits** | Stubbed answers: a spent quota, two rate limits, a suspension and a server error each led to a second, keyless request | Only a denied or missing key may switch source; everything else ends the search after the one refused request |
| **A block found by Search did not stop recommendations** | Each had its own copy of the 403/429 breaker, read from disk only at launch | A closed breaker checks the shared record before every request |
| **Tapping a Search result waited for a metadata request** the results page had already answered | Code path; one round trip | Request only when the length is unknown |
| **The whole listening history was read on the main thread before a Search song could start** | 59 of the 62 ms spent in `play()`, growing with the history | Read when recommendations first need it, once the song is playing |
| **On a weak signal, cover images competed with the song being started.** Lookups waited for the song, the image downloads did not | A never-played Search song on simulated 3G: 5.8–8.7 s after the tap, median 6.6 s | Images that need the network wait until the song plays, at most 20 s; covers in memory or on disk do not wait: **2.7–6.0 s, median 4.1 s** |
| **Now Playing redrew the whole screen four times a second**: artwork identity, a scan of every playlist, the lyrics panel | 7.4% CPU | The clock lives in the progress bar: **3.0%** |
| **Word-synced lyrics laid out the entire list 30 times a second**, with a mask and glow for every word of the line | 23.7% CPU | The fill is an overlay and only the sung word is masked: **15.9%** |
| **"AC/DC" became "AC", "Sleeping with Sirens" became "Sleeping"** as keys for exclusions, variety and taste (from `0eb0c31`) | Read in code, covered by a test | Only joiners that nearly always separate credits count |
| **Tests could erase real recommendation feedback** | `RecommendationFeedbackStore.shared` used the real store | Hosted tests get their own store |
| **Busy machines crashed the test process** | Two fake backends captured themselves `unowned` | Strong captures; the fakes hold no reference back |
| Pre-resolution tests depended on how busy the Mac was | A fixed number of scheduler turns; one test failed 10 of 10 repeated runs | Wait for the expected state; both classes pass 320 of 320 |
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

## Cellular

Measured 22 December 2026 with Wi-Fi off, the phone itself reporting cellular as its only route (5G, briefly LTE), no Low Data Mode, on a
USB cable. Same Release copy, same songs as on Wi-Fi. Delays to sound come from the app's own history.

| Measurement | Cellular | Wi-Fi |
|---|---|---|
| First play from Search, four songs never looked up | 0.64, 0.77, 0.82, 1.20 s | 0.57, 0.62, 0.68, 0.69 s |
| White Tee from Search, first play | 0.67 s | not comparable, address already saved |
| Three recommendations after tapping White Tee | 4.4 and 5.2 s | 4.2–4.7 s |
| Playlist start | 1.1 s | 1.2 s |
| Next, 15 s into a song: silence | 0.17–0.19 s (four) | 0.21–0.32 s, tap to sound on screen |
| Four quick nexts: silence before the last song | 0.84 s | 0.29–0.60 s |
| Previous | 0.72 s | 0.64–0.73 s |
| Seek until the position moves again | at most 0.4–1.1 s (three) | 0.41–0.88 s |
| Song ends by itself: silence | 0.14–0.22 s (six) | 0.15–0.22 s |

- **Changing network mid-song.** Cellular to Wi-Fi: 20 s of music in 20.4 s of clock. Wi-Fi to cellular: 19 s in 19.5 s. The next song
  started after 0.15–0.19 s on the new route, both when skipped to and when the song ended by itself.
- **In the background on cellular**, eight minutes: White Tee and two recommendations played to their end and the next song followed after
  0.20–0.22 s each time. The whole phone used 10 MB. Fifteen minutes were planned; the next test was started too early and cut it short.
- **Leaving Wi-Fi in the middle of a long song.** Bohemian Rhapsody was started on Wi-Fi and Wi-Fi was turned off 18 s in. Over the next
  200 s, far past what had been loaded at home, the song was never more than 0.4 s behind the clock.
- **Paused on Wi-Fi, resumed outside.** 45 s of music played with at most 0.9 s of lag, including the restart.
- **Jumping ahead after leaving Wi-Fi**, to parts that could not have been loaded at home: from 21 to 299 s and from 317 to 461 s, moving
  again within 0.5 and 1.1 s. An address fetched on Wi-Fi went on working on cellular.
- **Weak signal, simulated** with Apple's Network Link Conditioner on top of the real cellular connection; it is switched off again.
  - "3G" (780 kbit/s): never-played songs started 6.4, 6.4 and 7.6 s after the tap. A next song came after 0.2 s once prepared and after
    2.1 s when tapped before its preparation had finished. A jump to a part not loaded yet took up to 3.7 s. Then 45 s without a stall.
  - "Very Bad Network" (one packet in ten lost): a song whose address was already saved started 14 s after the tap and then played
    75 s without a stall.
- **What a weak signal waits for.** Between the tap and the sound lie about 32 kB of YouTube answers and 164 kB for the first two pieces
  of music. The covers started at the same moment weigh 60–190 kB for the large one and 15–28 kB for each row. They now wait for the song.
  Measured on the phone in the order old, new, new, old, on Wi-Fi limited to "3G", four never-played songs per run:

  | Code | Seconds from tap to sound | Median |
  |---|---|---|
  | Before | 8.7, 6.1, 6.9, 6.7, 8.6, 6.1, 6.4, 5.8 | 6.6 |
  | After | 5.2, 6.0, 2.7, 3.4, 5.8, 4.3, 4.0, 2.7 | 4.1 |

  Without the limit, six songs started twice with each version, with saved addresses and covers reset before every run: median 0.62 s for
  both, mean 0.69 s before and 0.73 s after. The same song varied by up to 0.5 s between two runs of the same version.

## Tests

Full suite on the Simulator with the final app code: 905 tests, 867 passed, 35 opt-in live tests skipped, 3 failed. Two of the three were
the pre-resolution tests in the table above, fixed afterwards in the tests alone. The third is under Limitations.

After the later change to cover downloads, the artwork, HLS and stall classes ran again, not the full suite: 35 of 36 passed on a heavily
loaded Mac. `testSeparateStallsEachRecoverAfterHealthyPlayback` timed out there; on a calm Mac it passed 3 of 3 times with the change and
3 of 3 without it. The new cover test fails without the change.

## Installed

The production Release build (`Ali.Shaudi`) of this branch was installed over the existing app on 22 December 2026 at 12:14 and opened. All
150 songs, 5 playlists, their memberships, 903 history entries and every setting were identical before and after. The final build of `main`,
with the stricter Search fallback, followed at 13:48 the same way, with the same result before and after its first start. The version in which covers wait for the song
followed at about 14:54, again without a changed row or setting.

## Reviewed and left alone

- Network-route handling, buffer policy and the removal of the 30 s playback checkpoints: read, consistent with the measurements.
- Remembering artwork identities between redraws: tried and removed. Library scrolling used the same CPU (1.65 s against 1.62 s).
- Sorting the most played songs and finding a result in the library: about 50 ms and 40 ms in a 25 s session of searching and playing.

## Regression risks

- Covers that are not saved yet appear once the song plays instead of while it starts. If a start hangs, they load after 20 s.
- `play()` now identifies a Search song from its original title. An upload titled "Something - Else" by an unknown channel is read as
  artist and title, as Library songs already were.
- During Repeat One a second, partly loaded player exists, exactly as it does for any other next song.
- When Google denies the key, Search shows only songs from YouTube Music's catalogue, and one page of them. That source is the one YouTube
  Music's own website uses, not an official API; recommendations already depended on it. When the quota is spent, Search now says so and
  stays unavailable until YouTube resets it.
- Now Playing's time and slider refresh themselves; the rest of the screen refreshes only when playback state changes.

## Limitations

- Cellular was measured in one place with a strong signal, and a weak one was simulated. A moving car or a dead spot was not tried.
- On a weak signal a never-played song still needs 2.7–6 s. Cover downloads already
  running at the moment of the tap are not interrupted. "Very Bad Network" was not measured again with the change.
- 30 of the 150 library songs are saved with a bare channel name ("Kendrick Lamar" rather than "Kendrick Lamar - Topic"). The app
  deliberately does not trust such a name as the artist, so Radio cannot start from them until the artist is known. Older rule, unchanged.
- Drain figures are estimates from samples of about 35 s of the whole phone with the screen on. They compare screens; they do not predict
  battery life. The planned measurement with the screen off was cancelled; battery use will be judged in daily use.
- Repeat One still downloads the song again for each repeat: AVPlayer drops an HLS song once it has ended. Rewinding the finished player
  was tried and fetched it all again too.
- `AmbientLoveLetterTests.testAppearanceCompletionReschedulesWithoutOverlappingPendingWork` failed in all three full runs and in 1 of
  10 repeated runs on its own. It counts scheduler turns, in code this phase does not touch.

## Needs you

1. **Renew the signature by 29 December, 13:47.** A free Apple account signs an app for seven days, counted from the profile, not from the
   build. The profile of 15 December ran out on 22 December at 12:59 and the app stopped opening until it was renewed; its data was never
   affected. To renew: in Xcode, choose the iPhone the app is on as the destination and build (Product > Build); a profile made while
   another device is selected may not cover it. Then install the Release build. "Run" would replace it with the slower debug version. On
   22 December command-line builds could not renew it themselves: they found no Apple account, although Xcode's window had one.
2. **YouTube API key.** Google refused it at 10:00, accepted it at 10:32 and refused it again at 11:03, for every bundle ID. At 12:34
   it was accepted again. That key was published in `Secrets.xcconfig.example`; the file now holds a placeholder, but the key stays in the
   Git history, so delete it in Google Cloud Console. The replacement goes only into the ignored `Secrets.xcconfig`. While it is denied, Search uses the fallback and Add by URL can fail.
3. **iCloud Drive.** Settings > Backup & Restore > choose a folder in iCloud Drive, tap Back Up Now, and check that the file appears in the
   Files app on another device. Backups are currently kept on the iPhone only.
