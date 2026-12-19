# Phase 3.2 — on-device model integration

How the Phase 3.1 bundle (`shaudi-rec-bundle-v1`, 150,000 artists, 64-d BM25-ALS) is installed,
used and learned from inside Shaudi. Everything personal stays on the device; the only network
use is downloading the model file.

## Files

| File | Role |
| --- | --- |
| `RecommendationBundleManager.swift` | Download, verify, unpack and atomically install the bundle; Wi-Fi and device-state gates. |
| `RecommendationLatentModel.swift` | `RecommendationBundle`: memory-mapped int8 factors, catalog lookups, exact ALS fold-in, Accelerate nearest-artist scan, cold-start projection. |
| `RecommendationTaste.swift` | `RecommendationTasteStore`: persistent evidence per artist and interest clusters. |
| `RecommendationHybrid.swift` | The only place the model touches ranking: bounded, independently weighted relevance signals. |
| `RecommendationModelSection.swift` | Settings: on/off, model status, "Update Model on Wi-Fi", reset learned taste. |

## Distribution (free)

Apple's `Compression` framework has no zstd decoder, so the archive that ships to phones is
`tar.xz` (LZMA2, 18.9 MB against 23.4 MB for zstd), produced from the already verified bundle
files by `tools/rec-bundle-builder/repackage_xz.py`. Nothing is retrained and every per-file hash
is unchanged. Publish two assets on a GitHub release:

```sh
cd tools/rec-bundle-builder
python3 -I repackage_xz.py --dist dist --out dist/release
gh release create rec-model-v1.0.0 dist/release/manifest.json dist/release/shaudi-rec-bundle-v1-1.0.0.tar.xz \
  --title "Recommendation model 1.0.0"
```

The app reads `https://github.com/Ali-Al-Anbari/Shaudi/releases/latest/download/manifest.json`
(`RecommendationBundleManager.releaseBase`). Until a release exists the update simply fails
quietly and recommendations use the live providers alone. A new bundle version replaces the old
one the next time the listener taps **Update Model on Wi-Fi**; nothing downloads on its own.

## Installation safety

1. Refused unless the network is satisfied, not expensive (cellular, hotspot) and not constrained
   (Low Data Mode), and the device is not in Low Power Mode, thermally constrained or starting a song.
2. Manifest is validated before any download: schema 1, 64 dimensions, and every file size must
   follow from the dimensions.
3. Archive SHA-256 is checked, then the xz stream is decoded to a staging folder.
4. The tar is parsed by a strict ustar reader: regular files named `<bundle>/<expected file>` only.
   Links, absolute or `..` paths, unexpected or duplicate names and sizes that disagree are rejected.
5. Every file's size and SHA-256 are checked against the manifest.
6. The unpacked bundle must open, resolve its catalog and parse its projector before it may
   replace anything.
7. `replaceItemAt` swaps it in atomically. Any failure leaves the previous bundle (or none)
   untouched and removes the staging folder. A failed update is never shown as an error to the
   listener beyond the Settings status line.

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

Settings → On-Device Model → **Use On-Device Model**. The default is **off** (UserDefaults key
`shaudi.recommendation.hybridMode`) until listening shows it is better. Learning only happens while it is on.

## Measuring

`tools/rec-eval/README.md` describes `RecommendationHybridBenchmarkTests` (device performance and
hybrid-versus-Phase-2 on identical live pools) and `compare_hybrid.py`, which also writes a blind A/B sheet.
