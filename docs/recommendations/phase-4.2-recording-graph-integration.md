# Phase 4.2 — Recording graph in Radio

Status: implemented, **off by default**. Measured on a physical iPhone 14 Pro Max (no Simulator).

## What shipped

- The validated `shaudi-rec-graph-v1` 1.0.0 archive (200,000 recordings, 4,402,282 edges, K = 24; 27.4 MB tar.xz) is
  bundled in `Shaudi/RecommendationModel/` with its manifest. Nothing was retrained or modified.
- `RecommendationGraphManager` mirrors the artist-model manager and reuses its machinery: SHA-256 of the archive, LZMA
  decode, strict USTAR extraction, per-file size and SHA-256, open-and-query check before activation, atomic
  `replaceItemAt`, version comparison, retry while the device is busy, and the same playback gate. A damaged or
  newer-but-broken graph never replaces a working one. It installs under `Recommendations/graph/active`, independent of
  the artist model, and is only installed once the user turns the setting on (Settings → Recommendation Model →
  *Song Graph (Experimental)*), then again at launch while it is on.
- `RecommendationGraph` memory-maps `rec_graph.csr` (never copied; the offsets are validated on open) and opens
  `rec_catalog.sqlite` read-only. Neighbour reads touch a few hundred bytes; the catalog is only queried to find the seed
  and to name the ≤ 24 neighbours, in one batched query.
- `RecommendationGraphProvider` is a stage in `RecommendationEngine`, after the live pool is built or read from cache and
  before the hybrid and acoustic signals, so those score graph candidates too. The playlist engine gets `graph: nil`;
  Search and Search recommendations do not use it. Session steering, cooldowns, feedback and MMR selection are untouched.
- Graph-derived candidates are not cached in the pool; they are computed per call (≈ 12 ms), so toggling the setting takes
  effect immediately and a graph update never leaves stale candidates in the cache.

## How candidates are used

| Concern | Handling |
| --- | --- |
| Incompatible raw scores | The graph's edge weights are **not** mixed with live scores. Each kept neighbour gets a reciprocal-rank signal (`1/(k+rank)`, same `k = 25` as the live channel fusion) normalised so the strongest cross-artist neighbour is 1, then added with weight 0.55 on the same 0…1 relevance scale the live channels use. |
| Songs both sources suggest | Relevance increases and the `rec_graph` channel is appended. |
| Songs only the graph suggests | Enter with the calibrated signal and channel `["rec_graph"]`. A single graph neighbour cannot outrank a strong live candidate by itself. |
| Duplicate recordings | One song, one entry: key = lead artist + title with remaster/mono/single/version suffixes removed (`GraphTitle`). Twins already in the live pool are folded into the stronger entry before a boost, so a boost cannot lift both. |
| Other editions of the seed | Dropped (same title key under the seed's credit). |
| Same-artist excess / album-order trap | The graph's same-artist edges carry inflated weights (200–255), so they are kept only 2 per seed and weighted ×0.35; other artists are capped at 2 each. |
| Collaboration identity | A credit that contains the seed artist as whole words ("Justice & Tame Impala", "Miles Davis Quintet") counts as the seed's own territory. Lookup uses the artist plus any aliases the pool already resolved, and requires an artist match. |
| Unsupported seed / graph missing / setting off / device busy | `merged(...)` returns the pool unchanged: the existing engine exactly. |
| Playback | Off the main actor (the engine is `@concurrent`), gated by `RecommendationResourcePolicy` and `RecommendationPlaybackActivity.isAudioCritical`, cancellable, never touches the current or prepared track. No network. |

Independent signal weights for the planned Radio settings are in `RecommendationGraphWeights` (`relationship`,
`sameArtist`, and `discovery` — an exponent on `listen_users` to favour lesser-known songs, 0 by default, unvalidated),
alongside the existing `RecommendationHybridWeights` and `AcousticWeights`. No UI beyond one experimental toggle.

## Measurements (30 benchmark seeds, same cached live pools for every engine)

Engines: **A** existing; **B** + artist ALS hybrid; **C** + graph; **D** + acoustic (features fetched through the real
Deezer/ReccoBeats services first, then scored from cache). `RecommendationGraphLiveTests`.

| | A existing | B artist hybrid | C graph hybrid | D combined |
| --- | --- | --- | --- | --- |
| Lists with ≥ 15 results | 30/30 | 30/30 | 30/30 | 30/30 |
| Unique artists per 24 | 22.5 | 22.4 | 22.5 | 22.5 |
| Largest single-artist share | 8.2% | 8.3% | 7.6% | 7.8% |
| Duplicate songs in a list | 0 | 0 | 0 | 0 |
| Seed's own editions / seed-artist items | 0 / 0 | 0 / 0 | 0 / 0 | 0 / 0 |
| Back-to-back same lead artist (30 lists) | 3 | 0 | 1 | 3 (credit variants such as "X" then "X feat. Y") |
| Graph-sourced items / graph-only items (of 720) | – | – | 97 / 40 | 96 / 39 |
| Top-10 overlap with A | – | 8.7 | 8.2 | 8.1 |
| Ranking latency median / p95 (ms, warm pool) | 3.5 / 7.2 | 7.7 / 12.3 | 18.1 / 35.1 | 17.5 / 34.7 |
| Ranking CPU, 150 runs (s) | 0.56 | 1.18 | 2.91 | 2.87 |

- Graph work per call: median 11.7 ms, max 12.1 ms (budget 25 ms). Mostly the seed lookup plus one batched hydrate.
- **Coverage by cohort (seed found in the graph):** mainstream 6/6, international 5/6, recent 5/6, niche 3/6, Arabic/MENA
  1/6 — 20/30 overall. The rest keep exactly the existing engine. This matches the report's ≈ 63% top-200k coverage and
  confirms it is thinnest for Arabic and niche music.
- **Identity accuracy:** every one of the 20 resolved seeds returned the intended artist and song (20/20). Candidate
  identity comes from MusicBrainz recording ids in the graph; wrong-edition and collaboration traps are covered by tests.
  Candidates are still resolved to playable tracks by the normal search path; that step was not re-audited here.
- **Resources:** install 1.5 s (2.8 s CPU, includes the artist model in this test), open 39 ms, 56.6 MB on disk, footprint
  +11 MB with both models open and the process back to baseline afterwards (the mapped CSR is clean pages).
- Objective only: whether graph-enhanced lists *sound* better is not measured here and remains for listening review.

### Playback regression

`PlaybackRegressionBenchmarkTests` with `SHAUDI_GRAPH=1`, worst case (`SHAUDI_STRESS=1`: playback gate ignored; graph
lookups and merges back to back at utility priority plus a forced full reinstall every 3 s). 6 rounds, interleaved on/off,
real YouTube streams, medians in ms (graph load on vs off): fresh start 1614 vs 1810, cached replay 376 vs 574, near seek
102 vs 126, prepared-next 0 vs 2. No regression against the budgets (cached ≤ +20 ms, fresh ≤ +100 ms); differences are
network noise and favour "on". Far-seek rebuffer samples were unavailable for most videos (not seekable), so buffering
recovery was not re-measured; it was unaffected by the model and acoustic loads earlier. The final summary step crashed
as in earlier runs (test-side), so the network type was not captured by the report: the per-round lines are the source.

## ISRC mappings to reduce acoustic network requests — investigated, not implemented

- The graph has MusicBrainz recording ids but no ISRCs. MusicBrainz's core data dump is CC0 and its `isrc` table maps
  ISRC → recording. Streaming `mbdump.tar.bz2` (7.9 GB) once and joining on the graph's recording ids
  (`tools/rec-bundle-builder/isrc_probe/extract_isrc.py`, ~24 min) gave **157,921 of 200,000 recordings (79%)** an ISRC.
- Validation against ReccoBeats' own catalogue (`validate_isrc.py`, 400 uniform + 400 top-5000 recordings): ReccoBeats
  knows the ISRC for 87% (uniform) / 91.5% (top 5,000); of those, title + artist agree strictly for 85.6% / 91.8%. The
  disagreements are overwhelmingly the same song under another credit or script (feat. lists, "Marina and the Diamonds" vs
  "MARINA", Japanese vs English titles); a few are real mismatches (e.g. a compilation's ISRC reused for another title),
  roughly 1% — the same range as the existing Deezer route (91.6% strict, ≈ 0.6% truly wrong).
- Not implemented because the benefit is small and the cost is real: it would shave the Deezer identity request only for
  candidates that are in the graph (about 13% of shown Radio items were graph-sourced), it needs a new data file in the
  bundle (≈ 2 MB of ISRCs) and either a new version of Gemini's validated graph package or a second, unreviewed artifact,
  and its accuracy is no better than the route it would replace. If the next graph build adds an `isrc` column (the
  scripts above reproduce it), the resolver can try the graph first and fall back to Deezer; that is the point at which
  to revisit it.

## Limitations

- About 37% of listening, and most Arabic and niche seeds, fall outside the 200k graph; those fall back to artist ALS +
  live providers by design.
- Duplicate MBIDs for editions and ensemble artist ids remain in the data; they are handled at runtime, not removed.
- 15-day snapshot, no incremental updates; a new graph ships with an app update (version comparison and atomic swap are
  in place).
- Device-time ranking grows from ≈ 7.7 ms to ≈ 18 ms median (p95 35 ms) with the graph on; it runs off the main actor and
  below playback.
- Listening-quality of the new candidates is unverified subjective territory; the setting stays off until reviewed.
