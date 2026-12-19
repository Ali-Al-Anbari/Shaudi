# Phase 5 — The Radio experience

Radio becomes a destination of its own: a tab where a station is started from any song, saved, reopened, resumed and tuned.
It runs on the engine that already exists (artist ALS model, recording graph, ReccoBeats acoustic service, live providers).
No new infrastructure, no new dependencies.

## What shipped

| Area | Where |
|---|---|
| Tuning model, presets, control → ranking mapping | `Shaudi/RadioTuning.swift` |
| Ranking with a per-station tuning (opt-in; no tuning = unchanged behaviour) | `RecommendationEngine.swift`, `RecommendationHybrid.swift`, `RecommendationGraph.swift`, `RecommendationService.swift` |
| Session: pinned seed, resumed-station exclusion, steering switch | `RecommendationRadioState.swift` |
| Player integration: start/resume a station, replan on settings change | `PlaybackManager.swift` |
| Saved stations, defaults, per-station overrides | `Shaudi/RadioStation.swift` |
| "Learn from this station" | `ListeningHistory.swift` (`excludedFromLearning` hygiene flag) |
| UI | `RadioView.swift`, `RadioStationView.swift`, `RadioControls.swift`, `RadioArtwork.swift`, tab in `ContentView.swift` |

## Design

Shaudi is a plum-black, script-and-serif, slightly romantic app. Radio is a late-night dial inside that identity, not a
second design system: Snell Roundhand titles in the accent colour, Times body, the same card and glass surfaces, the
user's own accent colour everywhere.

* **Artwork leads.** Station tiles and the station page are the song's artwork (letterbox bars trimmed so a square tile
  shows the picture, not black bands), with a soft glow taken from the artwork's dominant colour.
* **A broadcast mark** (three arcs) is the one new motif: station badge, search field, empty state. A four-bar "on air"
  meter replaces it while a station plays (static when paused or with Reduce Motion).
* **Everyday is effortless.** Search a song → pick the result → the station opens and plays. Resume is one tap.
  Four presets and four plain-language sliders are visible; everything technical sits under **Advanced Options**.
* **A dial** ("Familiar ↔ Adventurous") summarises the station's current settings at a glance.
* **Honest, quiet states.** Offline, search failure, "not a song", empty dial and unavailable intelligence each have a
  calm, specific message; no spinners that never end, no jargon.
* **Touch and feel.** 44–56 pt targets, selection haptics on every control, success haptic on starting a station,
  press-scale buttons, one-column presets at accessibility text sizes (checked at AX3).

Screens (physical iPhone 14 Pro Max, rendered in-process at 430×932 and at iPhone 16's 393×852): `docs/recommendations/radio-screens/`.

## Controls and what they actually do

Every control changes the ranking and was measured (below). `Balanced` (all 0.5) is *exactly* the validated engine; a unit
test asserts the weights are identical.

| Control | Mechanism |
|---|---|
| Stay close to the song | One factor (0.2× → 1× → 1.8×) on everything derived from the seed: live-provider relevance, the artist model's seed signal, the acoustic signal. At ≥ 0.65 the epoch anchor stays pinned to the seed instead of drifting with the last song. |
| Your taste | Weight on the taste/avoid signals from the listening profile (0 → 2× the validated weight). |
| New discoveries | Novelty term on pool-relative artist popularity, plus the graph's popularity exponent (negative favours well-known). |
| Variety | MMR lambda (0.90 → 0.54), artist window (4 → 8 songs), repetition penalty scale (0.6× → 1.4×). |
| Songs people play together | Recording-graph relationship weight (0 = graph off). |
| Artists listeners share | Artist-model weights (0 = model off). |
| Sound and feel | Acoustic weights (0 = off; 1× at the midpoint, 3× at the top — the signal is deliberately small). |
| Adaptive steering | Off → skips/replays no longer steer the session. |
| Learn from this station | Off → plays are tagged `excludedFromLearning`; taste rebuild and personalisation ignore them. History and stats keep them. |

Settings resolve as: **per-station override → global defaults**. Changing defaults never touches an overridden station.
A station can be reset, or its settings promoted to the defaults.

### Never waits, never swaps what is playing

* Starting a station is the ordinary Search playback path; tuning is read when the queue fills, never while audio starts.
* Changing a setting mid-session is debounced (700 ms), then the epoch is replanned. The playing track and the prepared-next
  track are **never** replaced; songs queued after them go back to the pool and are re-chosen under the new settings.
* Replanning obeys the same resource gate as every optional recommendation stage (not during start, buffering, seeking,
  Low Power Mode, hot device).
* Unavailable intelligence (graph not installed, no artist model, acoustic circuit open) is neutral: the source is skipped and
  the controls show a one-line quiet note.
* Ordinary Search, Search recommendations and playlist recommendations pass no tuning and run the unchanged path.
  Radio defaults live under their own key (`shaudi.radio.defaults`) and stations in their own file.

## Validation (physical iPhone 14 Pro Max)

**Unit / integration — 424 tests, 0 failures** (the Radio tests plus the recommendation, playlist, playback and history
suites). Radio tests cover: Balanced == validated weights; preset distinctness; control→weight direction; independent
influences (0 = off); clamping of stored values; store persistence, de-duplication, recent cap, defaults notification,
promote, key isolation, corrupt-file fallback; anchor pinning vs drift; resumed-station exclusion; steering off; learning
exclusion flag.

**Live control sweep** (`RadioControlSweepLiveTests`, 30 benchmark seeds, shipped model + graph, live pools, synthetic
listener; each control moved 0 → 0.5 → 1 with the rest at Balanced; mean over seeds, top 10). Run twice on fresh pools;
both runs passed every assertion. Second run:

| Control | Metric | 0 | 0.5 | 1 |
|---|---|---|---|---|
| Stay close to the song | mean position of picks in the provider's own similarity order (lower = closer) | 9.30 | 7.30 | 7.73 |
| Your taste | similarity to the listener's taste | 0.508 | 0.520 | 0.529 |
| New discoveries | popularity of picks (log₁₀ listeners) | 2.78 | 2.56 | 2.19 |
| Variety | distinct artists in the top 10 | 8.87 | 9.77 | 9.97 |
| Songs people play together | share of picks that only the graph supplies | 0.00 | 0.02 | 0.30 |
| Artists listeners share | similarity to the seed in the artist model | 0.742 | 0.769 | 0.798 |
| Sound and feel (6 seeds with scores) | acoustic score of picks | 0.0036 | – | 0.0141 |

Every control also changes the top 10 versus Balanced (overlap 0.70 – 0.93). Presets end to end (popularity log₁₀ /
taste similarity / distinct artists): Same Vibe 2.66 / 0.528 / 9.2, Balanced 2.56 / 0.520 / 9.8, Personal 2.72 / 0.551 / 9.6,
Discovery 2.13 / 0.454 / 9.9.

**Ranking cost.** Tuned ranking median 24 ms (p95 24 ms) per call with the graph merged, ≈ 7 ms with the graph off; 17.6 s CPU
for the whole 30-seed × 25-setting sweep; memory flat (≈ 49 MB). One earlier run on a busy device measured 52 ms median,
decaying over the run; a quiet device repeats 16–24 ms.

**Playback** (`RadioPlaybackLiveTests`, real network, muted):
* Mid-session settings change: the playing song, the prepared-next song and the first queued song were unchanged at
  0.2 s, 1.5 s, 4 s and 8 s; playback never paused and advanced 8.1 s in 8 s; the queue refilled (3 → 4).
* Resume: a fresh player resumed the station on its last-heard song.
* Start latency, station vs plain Search playback of different videos, 4 rounds interleaved: 1.66 s vs 1.82 s median
  (Δ −161 ms, i.e. no measurable added cost).

## Limitations

* **Closeness saturates** above the midpoint: 1.0 is only slightly closer than 0.5 in the measured ordering; most of its
  range is below the midpoint, where it frees the ranking toward taste and popularity.
* **Sound and feel** depends on ReccoBeats coverage (≈ 55–60 % of a pool has features after a few passes); with sparse
  coverage the control has less to work with. It is measured on 6 of the 8 enriched seeds (the rest had too little coverage).
* The live sweep uses a synthetic listener and ALS-space proxies; it shows that controls move the ranking in the promised
  direction, not that listeners will prefer one setting over another.
* The iPhone 16 was unavailable; its 393 × 852 layout was rendered on the 14 Pro Max, not on that device.
* Screenshots are in-process renders of the real views (the CLI cannot capture a device screen); real artwork is fetched
  from the network, the library data is a synthetic sample.
* Resuming a station restarts the last-heard song from its beginning (it does not restore the playback position).
* Station artwork depends on the network the first time; stations keep the artwork URL, not the image.
