# Phase 4: acoustic intelligence (ReccoBeats)

Radio can rank its existing candidates by how they sound: energy, acousticness, danceability, valence,
tempo, loudness, speechiness, instrumentalness and liveness. It is off by default
(Settings → On-Device Model → **Acoustic Matching (Experimental)**, key `shaudi.recommendation.acousticMode`)
and touches only Radio. Search and playlist recommendations do not use it
(`PlaylistRecommendationService` builds its engine with `acoustic: nil`).

## ReccoBeats terms, checked 18 December 2026

* Terms of Service (updated 25 May 2026): free for personal and commercial use, no key, no account.
  Do not abuse or overload it; it may rate-limit, block or end access to an IP address without notice.
  Provided as is, may be changed or shut down at any time. Track metadata comes from Spotify, and the
  user is responsible for that metadata's third-party terms; the audio features are ReccoBeats' own.
* The terms say nothing about caching or retention. Responses carry `cache-control: no-cache`. The rate-limit
  page names `429` with `Retry-After` and recommends caching, but gives no numbers. We cache only the nine
  derived numbers, keyed by our own song key and ISRC, for 30 days, 2 MB at most, and never store Spotify
  metadata or links.
* **No blocker found.** Residual risks: caching is recommended but not explicitly granted, and the service is
  run by one developer and can disappear. The design makes both harmless (cache is optional, missing data is
  neutral, a circuit breaker stops requests).
* Identifiers: `GET /v1/audio-features?ids=` accepts ISRCs (since December 2025) and ReccoBeats ids.
  Verified live: at most **40** ids per request (41 returns `400 size must be between 1 and 40`). One ISRC
  can return several rows, so identifiers are de-duplicated and rows must agree (below).
* Endpoints deliberately not used: `/v1/track/recommendation` (unrelated music, per Gemini's audit) and
  `/v1/analysis/audio-features` (uploads audio). Neither has a code path in the app, and a test checks the
  request URL.

## How it works

```
Radio pool (existing providers) ──► RecommendationEngine.candidates()
        │                                   │ reads cached features, never the network
        │                                   ▼
        │                     AcousticFeatureService.scores()  ──► RecommendationSelector.extraSignals
        ▼
 scheduleEnrichment (detached, .utility)
   wait for isAudioCritical to clear (≤ 30 s) ─► Deezer search/track × ≤ 12 (ISRC) ─► one ReccoBeats batch ≤ 40
   ─► validate ─► cache (acoustic-cache.json) ─► used by the next ranking pass
```

* `RecommendationAcoustic.swift`: features, validation, similarity, weights, mode.
* `RecommendationAcousticService.swift`: identity resolution, ReccoBeats provider, cache, circuit breaker, service.
* `RecommendationEngine.swift`: the `RecommendationAcousticProvider` and one extra signal in Radio's ranking.
* `DeezerRecommendationClient.isrc(artist:title:)`: the only addition to existing providers.

### Identity

Candidates have a name, not an identifier. Deezer's track search returns the ISRC with each hit; a hit counts only
if the artist matches exactly (after normalisation), the base title matches, and the version agrees: a live,
remix or acoustic version never stands in for a studio recording and the other way round. Among matches the
best-ranked wins. The ISRC must also be echoed back by ReccoBeats. Anything doubtful is "unknown".
`AcousticIdentityResolving` and `AcousticFeatureProviding` are protocols, so a bundled ISRC table
(Phase 4.1) or another feature source can replace either half.

### Validation

A feature row is rejected when: its ISRC is not the one requested; any of the nine values is missing, not
finite or out of range (0–1 for the seven ratios, −60…3 dB loudness, 30…260 BPM); loudness is −24 dB or
quieter, or it has neither energy above 0.02 nor acousticness above 0.5 (ReccoBeats sometimes analyses a silent
preview, which reads as about −46 dB); or several rows share the ISRC and disagree materially
(energy by 0.25, valence or acousticness by 0.35, or tempo by more than 0.15 octave, ignoring half and double time).

### Scores

Four facets, each in [−1, 1] after centring inside the candidate set (the same outlier-tolerant scale the
artist signals use) and shrunk when fewer than 15 candidates have features:

| Facet | Built from | Default weight |
| --- | --- | --- |
| timbre | acousticness, instrumentalness, speechiness | 0.03 |
| energy | energy, loudness | 0.04 |
| mood | valence | 0.02 |
| rhythm | danceability, octave-safe tempo | 0.03 |

`AcousticWeights` is a plain struct, one number per facet, ready for future Radio settings; zero disables a facet.
A song without features gets no score and so zero. With fewer than five scored candidates, or no features for the
seed, there is no acoustic signal at all.

### Safety

* Playback: nothing waits on acoustic data. `candidates()` only reads memory; enrichment is a separate detached
  `.utility` task that waits (bounded) for `RecommendationPlaybackActivity.isAudioCritical` and Low Power / thermal
  limits to clear, rechecks between steps, and stops without finishing if playback becomes delicate again.
  It never touches the playing or prepared-next track; it only adds a number to the ranking of other candidates.
* Requests per pass: at most 12 Deezer lookups (three at a time, through the existing Deezer guard) and one
  ReccoBeats batch; 90 requests per rolling hour; 3.5 s timeout per ReccoBeats request; `allowsConstrainedNetworkAccess` off.
* Circuit breaker: a `429`, a server error or a timeout opens it for 15 minutes (longer if `Retry-After` is longer);
  a `404` or `400` is "no such recordings", not a failure.
* Cache: 30 days for recordings with features, 3 days for unknown ones, never more than 2 MB (oldest entries
  evicted first), JSON array per song, damaged files ignored. Clear it by turning the feature off and deleting the app's
  `Recommendations/acoustic-cache.json`, or via `AcousticFeatureService.clear()`.
* No audio is downloaded or uploaded and no listening history is sent: requests carry an artist and title (Deezer)
  or ISRCs (ReccoBeats).

## Integration requirements for the next phases

* The song graph and Radio settings should pass `AcousticWeights` per Radio setting; nothing else needs to change.
* A bundled ISRC table would replace the Deezer lookups and remove the per-candidate request cost, which is where
  almost all of the requests, time and bytes go.
* The seed needs features for any acoustic signal to apply; the first Radio pass for a new seed has none, so the
  signal starts from the second ranking pass (about 3–5 s later).

## Measured results

iPhone 14 Pro Max, nominal thermal state, 18–19 December 2026. Live services, 30 benchmark seeds, 24 Radio
candidates each (720 candidates), enrichment run back to back with an empty cache.

**Coverage** (candidates that end with acoustic features, counted only for seeds that have features themselves):

| Cohort | Seeds with a signal | Candidates with features |
| --- | --- | --- |
| International | 6 of 6 | 82% |
| Mainstream Western | 5 of 6 | 63% |
| Niche | 5 of 6 | 63% |
| Arabic / MENA | 3 of 6 | 40% |
| Recent 2024–2026 | 3 of 6 | 40% |
| **Overall** | **22 of 30** | **57%** |

Of 750 recordings looked up, 622 (83%) got an ISRC, 537 (including seeds) got accepted features and 17 were
rejected as inconsistent or implausible. Eight seeds had no signal: Wegz, Cairokee, Shabjdeed and Lil Uzi Vert
(no Deezer hit with that exact name, or unknown to ReccoBeats), Playboi Carti "EVILJ0RDAN" (Deezer spells it
"EVIL J0RDAN"), Bad Bunny "DtMF" (analysed at −27 dB, rejected as a muted preview), Kendrick Lamar "Not Like Us"
(its two ReccoBeats analyses disagree: valence 0.21 against 0.58, tempo 101 against 69 BPM) and the native-script
Fairuz title. Rejecting beats guessing, so these seeds get no acoustic signal.

**Identity accuracy.** Each accepted ISRC was compared with ReccoBeats' own catalogue entry for it: 492 of 537
(91.6%) agree on artist and title as written. The other 45 are almost all the same song written differently
(Latin against native script, Tawfiq/Tawfik, Ke$ha/Kesha, "feat." suffixes) and were judged by hand. About 3 look
like a remix or alternate version filed under the base title (Nicky Jam "X", Sintax "البخت", Sheena Ringo
"LDN ver."), so the real wrong-recording rate is roughly 0.6%.

**Cost.** 754 requests (695 Deezer lookups, 59 ReccoBeats batches) and 10.8 MB for 30 seeds, about 25 requests and
0.36 MB per seed, nearly all of it Deezer. Median request latency 262 ms (p95 499 ms); a full pass of 12 lookups and one batch takes
3.1 s median (4.5 s p95). The cache holds 695 entries in 87 KB, so the 2 MB limit is about 16,000 songs.
No endpoint outside `search/track` and `/v1/audio-features` was called.

**Resources.** CPU averaged 0.07 core over 237 s of continuous enrichment, and memory was flat (56 MB before, 46 MB after).
With the cache warm, Radio ranking took 2.07 ms median (5.9 p95) without the signal and 1.91 ms (5.2 p95) with it;
the top ten changed by under one song on average (9.5 of 10 shared).

**Playback regression** (`PlaybackRegressionBenchmarkTests`, real YouTube audio, acoustic enrichment running back to back
under the production playback gate, ABBA order, milliseconds):

| Measure | Off, median | On, median |
| --- | --- | --- |
| Fresh start | 1901 (n=5) | 1818 (n=6) |
| Cached replay | 422 | 387 |
| Prepared next | 1 | 0 |
| Seek within the buffer | 103 | 100 |
| Far seek / buffering recovery, same video, n=10 | 196 | 196 |

No measurable delay. The earlier model-and-gate comparison (phase-3.2 document) is unchanged by this phase.

## Limitations

* Coverage is 57% overall and 40% for Arabic and recent releases. A song unknown to either catalogue is neutral.
* The seed needs features; popular seeds are not guaranteed to have them (inconsistent duplicate analyses are rejected).
* The ISRC comes from a Deezer text search, one request per candidate. A bundled ISRC table would remove nearly all of the cost.
* ReccoBeats is a single-developer service whose terms allow it to end at any time; its caching terms are silent.
* Measured on one phone (iPhone 14 Pro Max). The iPhone 16 is untested.
* The playback benchmark's summary step crashes at the very end of some runs (a Swift concurrency abort in the test
  helper, after every round has printed); the per-round log lines were used for those runs.
