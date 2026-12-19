# Phase 3.2 — on-device model integration

How the Phase 3.1 bundle (`shaudi-rec-bundle-v1`, 150,000 artists, 64-d BM25-ALS) is installed,
used and learned from inside Shaudi. Everything personal stays on the device, and the model itself
ships inside the app, so the model needs no network at all.

## Files

| File | Role |
| --- | --- |
| `RecommendationBundleManager.swift` | Verify, unpack and atomically install the model shipped in the app; playback and device-state gates. |
| `RecommendationLatentModel.swift` | `RecommendationBundle`: memory-mapped int8 factors, catalog lookups, exact ALS fold-in, Accelerate nearest-artist scan, cold-start projection. |
| `RecommendationTaste.swift` | `RecommendationTasteStore`: persistent evidence per artist and interest clusters. |
| `RecommendationHybrid.swift` | The only place the model touches ranking: bounded, independently weighted relevance signals. |
| `RecommendationModelSection.swift` | Settings: on/off, local model status, verify/reinstall, reset learned taste. |

## Distribution: inside the app

The model ships in the app bundle, so there is no hosting, no download and no Wi-Fi requirement.
Apple's `Compression` framework has no zstd decoder, so the archive in the app is `tar.xz`
(LZMA2, 18.9 MB against 23.4 MB for zstd), produced from the verified bundle files by
`tools/rec-bundle-builder/repackage_xz.py`. Nothing is retrained and every per-file hash is unchanged.

* `Shaudi/RecommendationModel/shaudi-rec-bundle-v1-<version>.tar.xz` and
  `Shaudi/RecommendationModel/rec-model-manifest.json` are copied into the app as resources
  (the manifest is the `manifest.json` written by `repackage_xz.py`).
* About five seconds after launch, `ShaudiApp` starts a background-priority task that calls
  `RecommendationBundleManager.ensureBundledModel()`. Nothing waits for it: launch, playback and UI
  never depend on it, and it retries every 20 s (up to 15 times) while playback or the device is busy.
* The model is installed when none is installed, when the app carries a different version (an app
  update), or when the installed copy no longer opens. Otherwise it does nothing (`upToDate`).
* **Shipping a new model**: run `repackage_xz.py`, replace the two files in `Shaudi/RecommendationModel/`
  (a new version string in the manifest triggers installation on the next launch after the update),
  and release the app. Taste is kept by artist name in `taste.json`, outside the model folder, so it
  carries over; interest vectors are rebuilt against the new model the first time they are needed.
  A model with a different `schema_version` or dimensions is rejected by validation until the app code supports it.

## Installation safety

1. Refused while playback is starting, buffering, seeking or retrying, in Low Power Mode, or when the
   device is thermally constrained; each heavy step checks again and an abandoned install removes its staging folder.
2. The manifest is validated first: schema 1, 64 dimensions, and every file size must follow from the dimensions.
3. The archive SHA-256 is checked, then the xz stream is decoded to a staging folder.
4. A strict ustar reader accepts only regular files named `<bundle>/<expected file>`. Links, absolute or
   `..` paths, unexpected or duplicate names and sizes that disagree are rejected.
5. Every file's size and SHA-256 are checked against the manifest.
6. The unpacked bundle must open, resolve its catalog and parse its projector before it may replace anything.
7. `replaceItemAt` swaps it in atomically. Any failure leaves the previous model (or none) untouched and
   recommendations fall back to the live providers; Settings shows the status.

## What the model does

* **Catalog resolution**: MBID, then normalised name, then alias (so "Fairuz" finds فيروز).
  Artists the catalog lacks are projected into the same space from their tags, country (English
  area names are mapped to ISO codes) and era with the supplied tag projector.
* **Exact fold-in**: the listener's (or a vibe's) vector solves
  `(YtY + Σ c·vvᵀ + reg·I) u = Σ (1+c)·v` with the bundle's BM25 confidence. It uses the supplied
  Gram matrix and a Cholesky solve. A test compares it with an independent Gauss-Jordan solve.
* **Scan**: the int8 matrix is widened 4,096 rows at a time and multiplied by the query with
  Accelerate; an exact top-k over all 150,000 artists.

## What the hybrid layer does

Phase 2 builds the candidate pool and Phase 2's selector ranks it. With the model on, the hybrid layer
makes **no network request and adds no candidates**: it only adds small, bounded relevance adjustments to
artists already in the pool, as independent signals that each have their own weight
(`RecommendationHybridWeights`), so later phases can add or tune signals without touching these:

1. **seed** (≤ ±0.14): how close each candidate's artist is to the seed's, in unit-direction space,
   centred inside the pool. Projected (not in catalog) artists count 0.6.
2. **taste** (Radio only, ≤ ±0.08): the listener's interest clusters, scored in the ALS **factor** space
   (direction × stored norm, `scaledVector`) because that is the space the fold-in is solved in.
   Artists the catalog lacks have no norm and stay neutral.
3. **avoid** (Radio only, ≤ −0.06): neighbourhoods the listener keeps skipping, unless the candidate
   is close to the seed.

Taste and avoid are multiplied by 0.4 whenever the session has already been steered, and neither is
used for playlists. Candidates the model cannot place get zero, so they stay where the live providers put
them. The Phase 2 engine is unchanged underneath and is what runs with the model off, missing, busy or broken.

There is no per-artist bandit: the fold-in already generalises from the artists heard to those never heard,
and what changes within one session is session steering's job (tags, country, era and artist).
Cooldown fatigue for the shortlist is read in one actor call.

## Playback comes first

`RecommendationPlaybackActivity.isAudioCritical` is true while a song is starting (resolving/loading),
buffering or recovering from a stall, seeking, or retrying a stream. Hybrid scoring, taste rebuilds and
bundle installs all stand down while it is true (an install abandons its staging folder and tries again
later). Each reason is a lease that lapses on its own, so a missed event cannot leave the model disabled.

## What is learned, and from what

* **Evidence per artist**, rebuilt idempotently from the listening history (half-life 120 days) plus
  explicit More/Less Like This. Only clean plays count: anything flagged for a playback error, stall,
  interruption, rapid navigation or unattended skip is ignored; skips in the library or playlists
  count a quarter as much as in Radio.
* **Interests**: up to three weighted clusters of the artists the listener actually plays, each folded in
  exactly (BLAS accumulation, LAPACK `dposv` solve).
* State lives in `Application Support/Shaudi/Recommendations/taste.json` (a few tens of KB),
  is written atomically, and is wiped by **Reset Learned Taste**.

## Switching it on

Settings → On-Device Model → **Use On-Device Model** (the section also shows the installed version and size, and offers **Verify and Reinstall Model**). The default is **off** (UserDefaults key
`shaudi.recommendation.hybridMode`) until listening shows it is better. Learning only happens while it is on.

## Measuring

`tools/rec-eval/README.md` describes `RecommendationHybridBenchmarkTests` (device performance and
hybrid-versus-Phase-2 on identical live pools) and `compare_hybrid.py`, which also writes a blind A/B sheet.

### Playback regression benchmark

`PlaybackRegressionBenchmarkTests` plays real YouTube audio (muted) through the real `PlaybackManager`
on a physical iPhone and compares model off against model on, alternating the order of the two
(ABBA). Run it with `TEST_RUNNER_SHAUDI_LIVE_BENCH=1` (`SHAUDI_PLAYBACK_ROUNDS`, `SHAUDI_STRESS=1` for the
ungated worst case, `SHAUDI_REBUFFER_ONLY=1` for the same-video buffering comparison).
"On" means the shipped model is installed, hybrid mode is enabled, and a background loop runs the model's
whole workload back to back (hybrid scoring on a 120-artist pool, fold-in, a 150,000-artist scan, taste
rebuild), obeying the same playback gate as the app.

iPhone 14 Pro Max, cellular only, nominal thermal state, 8 trials per condition (milliseconds):

| Measure | Off, median (p95) | On, median (p95) | Paired difference |
| --- | --- | --- | --- |
| Fresh start, cellular (resolve and play) | 2740 (3082) / 2938 (3086) | 2792 (3554) / 2953 (3424) | +50 / +2 |
| Cached replay | 617 (743) / 667 (765) | 592 (703) / 680 (706) | −66 / +13 |
| Prepared next | 117 (124) / 122 (130) | 112 (118) / 122 (125) | −6 / −6 |
| Seek within the buffer | 91 (93) / 108 (120) | 78 (91) / 81 (129) | −4 / −12 |
| Far seek, same video, n = 10 | 194 | 200 | +6 (medians) |

Two independent runs are shown for each row. Main-thread stall p99 was 1.5 ms off and 1.5 / 2.8 ms on;
the worst single stall was 83–108 ms off and 89–185 ms on, with extraction work in both. CPU averaged
0.07 core off and 0.16 core on, while the model loop was running whenever the gate allowed it.

With the playback gate bypassed (`SHAUDI_STRESS=1`, a full core of model work during startup), fresh
starts that overlapped the work were slower in 3 of 8 trials (up to 6 s versus 3 s), because signature
extraction competes for the CPU. The shipped app does not do that: model work is refused from the moment
a song starts, which is why the gated run shows no difference.
