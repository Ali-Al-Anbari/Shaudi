# Shaudi Recommendation System: Independent Technical Review & Architecture Report

**Date:** December 18, 2026  
**Scope:** Independent engineering audit of `Shaudi_Recommendation_Research_Handoff.md`, current production Swift implementation (`~/Developer/Shaudi-clean`, Phases 1–3.2), Phase 3.1 training data/methodology (`~/Developer/Shaudi-recsys-training`), bounded local feasibility experiments, and external research literature.  
**Non-Negotiable Priority Order:** (1) Fast, reliable playback → (2) Individual song recommendation accuracy → (3) Balance of similarity, discovery, variety & mood → (4) Meaningful local personalization & Radio controls → (5) Minimal RAM/battery/storage/network/complexity → (6) `$0` recurring cost.

---

## Executive Verdict

Three empirical audits performed directly against our real December 2026 ListenBrainz dumps, all `29.46M` AcousticBrainz submissions, and Claude's live Phase 3.2 Swift code overturn several assumptions in both the handoff document and our own earlier Phase 3/4 plans:

1. **Phase 3.1's *evaluation* had severe dump-date temporal leakage (`79.55%` backfilled test pairs), yet the *trained artist model itself* holds up even stronger under a strict `listened_at` leak-free split.** ListenBrainz daily incremental dumps filter by submission time (`created`), not playback time (`listened_at`): **`83.54%`** of listen rows are historical Last.fm/Spotify imports (`72.0%` > 1 year old). Re-evaluating strictly on `last_ts < Dec 16` → `first_ts >= Dec 16` confirms BM25-ALS 64d reaches **`NDCG@10 = 0.0831`**, **`Recall@20 = 0.1035`** across `176,883` artists (**`+83.8%`** over naive centroid `0.0452`), and keeping historical imports in *training* (strictly excluded from *test*) boosts future Recall@20 by `+8.8%` and doubles artist coverage (`79k → 177k`). **Verdict:** Keep the existing Phase 3.1 artist bundle (do NOT waste time retraining it right now), fix the evaluation script to split strictly by `listened_at`, and fix 4 real bugs in the Phase 3.2 Swift integration.
2. **For individual song recommendations, a precomputed Sparse Recording Neighbor Graph (`BM25-ItemKNN` + cross-artist-balanced `Session Co-Occurrence`) decisively beats dense song embeddings (`Track2Vec`, `Recording ALS 32d/64d`) AND Directed Markov-1—at `< 0.1 ms` lookup and zero DRAM scan.** In our clean organic 2-day recording benchmark (`25,000` tracks, `61,671` sessions), `BM25-ItemKNN` (`NDCG@10 = 0.1128`) more than doubled `Recording ALS 64d` (`0.0502`), `Session V-SKNN` led cross-artist next-track discovery (`HR@10 = 0.0407`), and `Hybrid Sparse Graph + Artist ALS` led overall next-track (`HR@10 = 0.3487`, `MRR@20 = 0.2425`) vs. `Artist-Only ALS` (`0.1013` — 3.4× worse). `Track2Vec` (`cross-artist HR@10 = 0.0107–0.0160`) and `Directed Markov-1` (`0.0120` — memorizes album tracklists because **`39.4%`** of real transitions are same-artist!) are strictly dominated. **DROP Track2Vec, Recording ALS, and standalone Markov-1.**
3. **AcousticBrainz is too stale (`9.79%` overlap on 2020s artists; `0%` post-2022) and too semantically thin (3 scalars in `lowlevel`, zero mood/timbre vectors) to justify an "Acoustic Evidence" Radio slider.** Across all `29,460,584` real submissions (`7.56M` distinct MBIDs), overlap with December 2026 ListenBrainz recordings is `39.11%` overall, `39.1%` play-weighted in the top 1,000 tracks, and collapses to **`9.79%`** on 2020s artists (`6.97%` duplicate BPM disagreements `> 5%`). **DROP AcousticBrainz as a similarity ranker or user slider**; at most defer a tiny optional `~2–4 MB` `(bpm, loudness, danceability)` pacing tie-breaker.
4. **On-device audio ML (`Discogs-EffNet`, `MusiCNN`, `bliss-rs`, `MERT`, `MuQ`, `MERIT`) suffers from a structural streaming blind spot:** Shaudi streams HLS from YouTube and must never download unheard candidates to analyze them. Therefore, **0% of unheard Radio candidates** have on-device audio embeddings—you cannot compute acoustic similarity against unheard tracks. **DROP** `MusiCNN`, `bliss-rs`, `MERT`, `MuQ`, and `MERIT`; **DEFER** `Discogs-EffNet` Core ML to an optional future Lab track solely for seed-mood tagging of zero-metadata Library songs.
5. **Simplify Phase 3.2 Personalization & Dedicated Radio Controls:** Drop per-artist `LinUCB` (currently double-counting the exact same artist history as `ALS Fold-In`, seeded off-policy from 300 historical plays, and executing **65 pure-Swift Cholesky factorizations** per played song!), eliminate `RecommendationHybrid`'s **6 parallel live Deezer network calls** per seed, fix the ALS norm space mismatch (`dot(u_foldin, unit_v)` → `dot(u_foldin, factor_v)`), replace uncalibrated additive weights with **shrinkage-calibrated masked fusion**, and replace 5 overlapping Radio sliders with **4 Presets + 3 Honest Always-Effective Controls + 2 Advanced Toggles** strictly isolated to Dedicated Radio (zero impact on Search or Playlists).

---

## 1. Audit of Existing Codebase & Phase 3.1 Data/Evaluation Integrity

### 1.1 Phase 3.1 Temporal Leakage & Outlier Audit (Measured)
Auditing `work/parquet/daily/day_*.parquet` (10 daily Spark incremental dumps, `2026-12-09`–`2026-12-18`) and row-level `created` vs. `listened_at` timestamps across `23.32M` raw listens (`2026-12-17`–`18`) exposed three real methodological flaws in Phase 3.1's `Eval A` (full JSON saved in [`phase31_leakage_audit.json`](../../tools/rec-bundle-builder/results/phase31_leakage_audit.json) and [`review_feasibility_experiments.json`](../../tools/rec-bundle-builder/results/review_feasibility_experiments.json)):

1. **Incremental Dump Membership ≠ Playback Date:** In ListenBrainz Spark incremental dumps, **`83.54%`** of rows have `created - listened_at > 48h`, **`82.40%` > 30 days**, and **`72.00%` > 1 year** (back to `2005-02-13`). Users importing Last.fm/Spotify histories account for **`85.83%`** of all plays (`1,118` users with `> 10k` plays in 10 days, up to `1,006,175` plays / `23,906` artists for a single user).
2. **Severe Leakage in Phase 3.1 `Eval A`:** Splitting by dump filename (`day <= 20261216` vs. `day >= 20261217`) caused **`79.55%` (`850,612 / 1,069,338`)** of "unseen test pairs" to have `last_ts < 2026-12-17`, and **`58.79%` (`628,714`)** occurred entirely **before `2026-12-09`** (`76.86%` of test users affected). Thus Phase 3.1's `Eval A` was measuring *chunked historical import completion*, not strict future discovery.
3. **Leak-Free Re-Evaluation (Strict `listened_at` Cutoff at `2026-12-16 00:00:00 UTC`):**

| Evaluation Regime (1,500 Held-Out Users, Strictly Future `first_ts >= Dec 16`) | Train Users | Catalog Artists | Popularity NDCG@10 / R@20 | Naive Centroid NDCG@10 / R@20 | BM25-ALS 64d (`reg=0.02`) NDCG@10 / R@20 / HR@10 | BM25-ALS 64d (`reg=15.0`) NDCG@10 / R@20 / HR@10 |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| **Strict Real-Time Only** (`Dec 8–15` → `Dec 16–18`) | 49,391 | 79,242 | 0.0298 / 0.0353 | 0.0608 / 0.0753 | **0.0815 / 0.0951 / 0.3887** | **0.0815 / 0.0941 / 0.3900** |
| **Historical Train → Strict Future** (`< Dec 16` → `>= Dec 16`) | 49,827 | 176,883 | 0.0248 / 0.0317 | 0.0452 / 0.0627 | **0.0831 / 0.1035 / 0.3873** | **0.0836 / 0.1033 / 0.3913** |

**Key Audit Conclusions:**
- **Keep the Phase 3.1 artist bundle (`v1.0.0`) as-is for now:** Under a 100% leak-free future split, BM25-ALS 64d achieves **`NDCG@10 = 0.0831`, `Recall@20 = 0.1035`, `HitRate@10 = 0.3873`** (`+83.8%` NDCG over naive centroid, `+235%` over popularity). Historical library backfills hurt *evaluation* if placed in the test set, but materially *help training* (`+8.8%` future Recall@20, `2.2×` catalog coverage).
- **Regularization Insensitivity Explained:** Across `reg ∈ {0.02, 1.0, 5.0, 15.0, 40.0}`, `NDCG@10` varies by only `0.0005` (`0.0831 → 0.0836`) because `implicit` ALS rescales `U` and `Y` inversely while `min_eig(Y^T Y)` grows (`27 → 188`). No retraining is justified for a `0.0005` delta.
- **Tail Norm Audit:** Collaborative norms span `p10 = 0.0134`, `p25 = 0.0219`, `p50 = 0.0396`, `p90 = 0.1775`, `max = 2.0664`; the 12,000 projected tail artists have constant norm `0.0219` (`0.123×` collab p90). They are fully active in **cosine** space (`seedCloseness`, `nearest`) and appropriately damped in raw ALS **dot-product** space.

### 1.2 Direct Code Audit of Production Phase 3.2 Swift Implementation (`Shaudi-clean`)
Inspecting `RecommendationBundleManager.swift`, `RecommendationLatentModel.swift`, `RecommendationHybrid.swift`, `RecommendationTaste.swift`, `RecommendationEngine.swift`, `RecommendationResources.swift`, `PlaybackManager.swift`, and `SearchView.swift` confirmed:
- **Strong Foundations Already Built:** `SearchView.swift` is 100% isolated from `RecommendationEngine`; `RecommendationBundleManager` enforces Wi-Fi-only (`allowsCellularAccess = false`, `allowsExpensiveNetworkAccess = false`), verifies archive + every inner file SHA-256 via `CryptoKit`, swaps atomically, and degrades silently to Phase 2; `RecommendationNetwork.speculativeSession` caps host connections at 2 (`timeout = 8s`).
- **Five Concrete Bugs / Flaws to Fix Before Shipping Phase 3.2+:**
  1. **ALS Fold-In Norm Space Mismatch (`RecommendationHybrid.swift:129`):** `taste.interests` holds exact ALS folded-in vectors (`model.foldIn(...)`), which are solved in **unnormalized dot-product space** ($\mathbf{u}^\top \mathbf{v}_i$), but `RecommendationHybrid` dots them against `model.unitVector(row:)` (discarding `scales[row]`), neutralizing the exact item norm that makes ALS fold-in beat naive centroids by `+83.8%`!
  2. **65× Redundant Pure-Swift Cholesky in `LinUCBState.solved()` (`RecommendationTaste.swift:62-77`):** Every played song increments `revision` and invalidates `cachedBandit`, causing `solved()` to run `RecommendationBundle.solveSymmetric` **65 separate times** (64 fresh $O(d^3)$ factorizations just to invert $A$, in unvectorized Swift loops!) plus up to **150 sequential actor hops** (`await provider.banditScore(entry.vector)`) inside `RecommendationHybrid.augment`.
  3. **Double-Counting & Off-Policy Bandit Bias (`RecommendationHybrid.swift:126-144`, `RecommendationTaste.swift:175-182`):** `RecommendationTasteStore` trains BOTH multi-interest `ALS Fold-In` (`tasteWeight = 0.08`, `avoidWeight = 0.06`) AND `LinUCB` (`banditWeight = 0.06`, `explorationWeight = 0.04`) on the **exact same artist listening history** in the **exact same 64-d space**, seeding `LinUCB` by replaying 300 historical listens from an unknown non-bandit logging policy.
  4. **6 Parallel Live Deezer API Calls Per Seed (`RecommendationHybrid.swift:156-181`):** `neighbourEntries` scans 150k artists, picks 6 neighbor artists, and fires **6 parallel live `DeezerRecommendationClient().tracks(byArtistNamed:)` calls** (up to 12 HTTP requests!) with a 1.2s deadline *serially after* `buildPool` finishes — adding up to `1.2 s` latency, risking Deezer rate limits, and injecting each neighbor artist's mega-hit regardless of seed song mood.
  5. **Incomplete Playback Priority Gate & Actor-Hop Loop (`PlaybackManager.swift:401`, `RecommendationEngine.swift:369-373`):** `RecommendationPlaybackActivity.isStarting` covers `.resolving || .loading` but not active HLS buffering/stall recovery/seek; `RecommendationEngine` also performs `120` sequential actor awaits on `RecommendationCooldownStore.fatigue` instead of a single batched lookup.

---

## 2. Empirical Investigation of Individual Song Recommendation Methods

### 2.1 Experiment B: Clean Organic Recording-Level Benchmark (Measured)
Using two consecutive daily Spark dumps (`2026-12-17`–`18`, `23.32M` raw rows, raw tars deleted immediately), we filtered strictly to **organic real-time listens** (`created - listened_at ∈ [-1h, +48h]`, `recording_mbid` present, burst bots `>600` plays/2d removed, immediate `A→A` repeats collapsed): **`2,167,558` clean listens, `34,341` users, `682,987` distinct recordings, `98,236` artists**.

**Sessionization & Album-Autoplay Confounding Audit:**

| Session Gap | Sessions (`>= 2` tracks) | Median / Mean Length | Consecutive Transitions | Same-Artist Transition Share |
| :---: | :---: | :---: | :---: | :---: |
| `20 min` | 94,099 | 4.0 / 6.88 | 553,397 | **40.39%** |
| **`30 min`** | **85,567** | **4.0 / 7.77** | **578,914** | **39.38%** |
| `60 min` | 74,058 | 5.0 / 9.20 | 607,036 | **38.30%** |

Nearly **40% of real consecutive transitions are same-artist plays (album listening)**. Therefore, any recording model evaluated *only* on all-track next-song prediction rewards memorizing album tracklists! We benchmarked 9 families (`25,000` recordings, `18,605` users, `61,671` 30-min train sessions, strict chronological 80/20 split) on **three separate tasks**: (1) All-Track Next Song (`1,500` cases), (2) **Strictly Cross-Artist Next Song** (`1,500` cases — true Radio transition!), and (3) Unseen User Recording Discovery (`1,500` users):

| Model Family | Train Time (M2) | Next-Track ALL HR@10 / HR@20 / MRR@20 | Next-Track **CROSS-ARTIST** HR@10 / HR@20 / MRR@20 | Unseen Recording Discovery R@10 / R@20 / NDCG@10 | Verdict |
| :--- | :---: | :---: | :---: | :---: | :---: |
| 1. Popularity Baseline | — | 0.0007 / 0.0067 / 0.0004 | 0.0000 / 0.0073 / 0.0004 | 0.0014 / 0.0047 / 0.0017 | Baseline |
| 2. Artist-Only Phase 3.1 ALS (top tracks) | — | 0.1013 / 0.1127 / 0.0607 | 0.0300 / 0.0480 / 0.0128 | — | Insufficient alone (**3.4× worse** overall) |
| **3. Recording `BM25-ItemKNN` (Top-50 sparse graph)** | **0.67 s** | **0.3313 / 0.3647 / 0.2270** | **0.0340 / 0.0467 / 0.0134** | **0.1335 / 0.1729 / 0.1128** | **KEEP (#1 Discovery & Sparse Graph)** |
| **4. Session Co-Occurrence (`NPMI`, ±3, K=50)** | **1.63 s** | **0.3153 / 0.3253 / 0.2616** | 0.0267 / 0.0327 / 0.0121 | — | **KEEP (fused into sparse graph)** |
| 5. Directed Markov-1 (Smoothed) | <0.2 s | 0.2627 / 0.2640 / 0.2521 | **0.0120 / 0.0133 / 0.0079** | — | **DROP** (album-order trap; 3.4× worse cross-artist) |
| **6. Session `V-SKNN` (Ludewig & Jannach)** | 0.27 s | **0.3413 / 0.3733 / 0.2386** | **0.0407 / 0.0593 / 0.0171** | — | **Top offline signal** (needs session index; approximate via sparse graph!) |
| 7. `Track2Vec` (Shifted-PPMI SVD `32/64/128d`) | 0.19–0.61 s | 0.2327–0.2753 / 0.2620–0.3100 / 0.137–0.169 | **0.0107–0.0160 / 0.0180–0.0247 / 0.0044–0.0053** | — | **DROP** (strictly dominated on every metric) |
| 8a. Recording `BM25-ALS` (`32d`) | 2.61 s | 0.2740 / 0.3180 / 0.1574 | 0.0253 / 0.0447 / 0.0102 | 0.0456 / 0.0755 / 0.0373 | **DROP** |
| 8b. Recording `BM25-ALS` (`64d`) | 5.34 s | 0.2973 / 0.3427 / 0.1786 | 0.0300 / 0.0567 / 0.0129 | 0.0639 / 0.1056 / 0.0502 | **DROP** (**2.2× worse** discovery NDCG than ItemKNN) |
| 8c. Recording `BM25-ALS` (`128d`) | 17.51 s | 0.3200 / 0.3587 / 0.1919 | 0.0380 / 0.0573 / 0.0160 | 0.0917 / 0.1400 / 0.0732 | **DROP** (64 MB at 500k; still loses to ItemKNN) |
| **9. Hybrid: Sparse Rec Graph + Artist ALS** | **~2.3 s** | **0.3487 / 0.3700 / 0.2425** | **0.0380 / 0.0513 / 0.0155** | — | **BEST PRODUCTION ARCHITECTURE** |

### 2.2 Why a Precomputed Sparse Recording Neighbor Graph Crushes Dense Track Embeddings on iPhone
This matches the classic Ludewig & Jannach (UMUAI 2018) and ACM RecSys Challenge 2018 (Spotify MPD) literature: at the **individual song** level, co-occurrence graphs are hyper-sparse and localized (two specific tracks share a mood/playlist), which low-rank `32–64d` embeddings blur out, whereas sparse item-item / session-neighborhood methods preserve exact song-to-song specificity.

Furthermore, compare **on-device iPhone cost** at `100k` / `250k` / `500k` recordings:

| Representation (at `N` Recordings) | `N = 100k` Raw Size | `N = 250k` Raw Size | `N = 500k` Raw Size | Per-Query Memory Read on iPhone | Lookup Latency (iPhone Est.) |
| :--- | :---: | :---: | :---: | :---: | :---: |
| Dense `Int8` 64d + F16 norm (`66 B/rec`) | 6.6 MB | 16.5 MB | 33.0 MB | **Full 6.6–33 MB DRAM scan** | 8–40 ms + DRAM contention |
| Dense `Int8` 128d (`130 B/rec`, needed for ALS parity) | 13.0 MB | 32.5 MB | 65.0 MB | **Full 13–65 MB DRAM scan** | 15–75 ms + DRAM contention |
| **Precomputed Sparse Top-24 Neighbor Graph** (`uint32 id + uint8 weight` = `5 B/edge`, `120 B/rec`, capped ≤ 4 same-artist + ≥ 20 cross-artist!) | **12.0 MB** (~6 MB zstd) | **30.0 MB** (~14 MB zstd) | **60.0 MB** (~28 MB zstd) | **~120 bytes (`O(1)` CSR offset!)** | **`< 0.1 ms` (ZERO scan!)** |

**Key Engineering Design Insight:** Because `39.4%` of real sessions are same-artist album plays, the offline builder can pre-construct each recording's **Top-24 neighbor list** by fusing `BM25-ItemKNN` + `Session Co-Occurrence (NPMI)` **explicitly reserving ≥ 20 of the 24 slots for cross-artist neighbors** (and ≤ 4 same-artist deep cuts)!
- At `N = 150k–250k` active recordings (trained from 30–60 days of organic ListenBrainz incrementals or streamed MLHD+ subset—easily doable on the Windows i9 / 32 GB machine in < 5 minutes!), the CSR graph is **`18–30 MB` raw (`~9–14 MB` compressed)** plus a compact `rec_meta.sqlite` (`mbid`, `artist_name`, `title`, `artist_row_id` linking directly into our existing Phase 3.1 `150k` artist bundle — **ZERO duplicated artist metadata!**).
- **GRU4Rec / SASRec:** **DROP.** Literature (Ludewig & Jannach) and our benchmark prove `V-SKNN` / `BM25-ItemKNN` + session co-occurrence already reach peak accuracy on sparse 25k–250k track graphs without shipping a 250k-softmax neural embedding table (`64–128 MB`) or Core ML sequence model on iPhone.
- **MLHD+:** **DEFER until justified.** First scale ListenBrainz organic incrementals (30–60 days ≈ `~60–120M` organic listens, completely fresh 2026 catalog). Only stream a bounded MLHD+ subset (checking its CC0/public dataset terms; pre-2014 era bias!) if pre-2015 classic track coverage in the 250k recording graph proves sparse. Never touch withdrawn LFM-1b/2b mirrors or Spotify-scraped datasets (`Embeat` weights/data are strictly off-limits per Spotify Developer Policy).

---

## 3. AcousticBrainz Audit: Coverage, Reliability & Verdict (Measured)

Experiment C streamed and audited **all `29,460,584` submissions** (`7,564,449` distinct recording MBIDs) in `acousticbrainz-lowlevel-features-20220623-rhythm.tar.zst` (CC0 1.0) and inspected the headers of all three compact dumps (`lowlevel` `1.0 GB`, `rhythm` `1.0 GB`, `tonal` `843 MB`):

| Dimension | Measured Reality | Implication for Shaudi |
| :--- | :--- | :--- |
| **Compact Schema** | `lowlevel`: ONLY 3 scalars (`average_loudness`, `dynamic_complexity`, `mfcc_zero_mean`). `rhythm`: `bpm`, 4 histogram peaks, `danceability`, `onset_rate`. `tonal`: `key_key`, `key_scale`, `tuning_frequency`, `tuning_equal_tempered_deviation` (**no key confidence!**). | **Zero mood, valence, vocal/instrumental, or timbre embeddings.** Matching songs on BPM + key + loudness matches completely unrelated genres. |
| **High-Level Dump (~30 GB)** | Officially deprecated in MetaBrainz's Feb 2022 shutdown post specifically due to **unreliable Essentia SVM mood/genre classifiers** across diverse music. | Do **NOT** ingest or promise high-level AcousticBrainz mood labels. |
| **Dec 2026 Catalog Overlap** | **`39.11%`** across `4,765,595` 10-day Dec 2026 ListenBrainz MBIDs. In organic 2-day plays: Top-1k = `58.7%` tracks (**only `39.1%` play-weighted!**), Top-100k = `52.53%`. | Over half of current listening and >60% of top-played 2026 tracks have **no** AcousticBrainz entry. |
| **The 2020s Era Cliff** | `<=1990s`: **`78.92%`** \| `2000s`: **`66.90%`** \| `2010s`: **`42.42%`** \| **`2020s`: `9.79%`** (`971 / 9,918`) \| Post-June 2022: **`0.0%` forever**. | An "Acoustic Evidence" Radio slider backed by AcousticBrainz is **dead on >90% of modern music** and silently biases Radio toward pre-2015 tracks! |
| **Duplicate Reliability** | Across `1,185,098` matched tracks with `>= 2` submissions: **`6.97%` (`82,572`)** disagree on BPM by `> 5%` (`2.46%` half/double or 3:2 octave errors); `2.12%` disagree on `danceability` by `> 0.20`. | Requires median aggregation + octave-aware BPM distance (`min(|b1-b2|, |2b1-b2|, |b1-2b2|)`) if ever used. |

**Verdict on AcousticBrainz:** **DROP** as a recommendation similarity ranker or user-facing "Acoustic Evidence" slider. **DEFER** (optional low-priority Phase 4.2 polish) a tiny `~2 MB` packed `(bpm_u8, loudness_u8, danceability_u8)` column joined *only* to our existing recording-graph catalog strictly as an **invisible smooth-pacing tie-breaker** (penalizing jarring >40 BPM + high-loudness jumps when two otherwise equal candidates both have confident data). Never mix AcousticBrainz scalars with Discogs-EffNet embeddings.

---

## 4. On-Device Acoustic Models: Are Any Genuinely Necessary?

Every audio ML model hits the **same fundamental architectural wall in a streaming player**: Shaudi streams HLS from YouTube and **must never download unheard candidate tracks** to analyze their audio. Therefore, on-device audio ML can *only* analyze tracks already in the user's Library (or already played locally on Wi-Fi + charging + idle), leaving **~100% of unheard Radio discovery candidates unembedded**.

| Model | Size / Runtime | Rights / License | Why Keep / Defer / Drop for Shaudi |
| :--- | :---: | :--- | :--- |
| **Discogs-EffNet + MTG-Jamendo Mood Head (Core ML FP16)** | `~10.9 MB` FP16; Mac ANE `2.1 ms` (unverified full iPhone decode+mel+ANE pipeline: est. `50–120 ms`/clip) | Essentia MTG weights: **CC BY-NC-SA 4.0** (personal non-commercial permitted; note attribution & share-alike) | **DEFER (Optional Phase 5 Lab Only).** Cannot score unheard YouTube candidates. Only worthwhile later as an optional Wi-Fi/charging seed-mood tagger (mapping predicted 56 moods/400 styles to MusicBrainz tags for zero-metadata Library songs). Never gate Radio v1–v3 on it. |
| **MusiCNN** | ~3–5 MB ONNX; older architecture | CC BY-NC-SA 4.0 | **DROP.** Weaker than Discogs-EffNet on style/mood benchmarks with identical streaming blind spot. |
| **bliss-rs** | 23 low-level DSP scalars; Rust + FFmpeg/Symphonia | GPLv3 | **DROP.** Zero semantic/vocal/genre understanding; unnecessary Rust/FFmpeg build complexity. |
| **MERT (`95M`/`330M`)** | `378–1,262 MB` FP32 (`188–630 MB` FP16) | CC BY-NC 4.0 | **DROP.** 20–60× too large for iOS; severe RAM/thermal risk; same streaming blind spot. |
| **MuQ / MuQ-MuLan** | `1.33–2.65 GB` FP32 (README warns FP32 required to avoid NaN) | Apache-2.0 / research | **DROP.** Physically impossible on 6–8 GB iPhone; English/Chinese text tower only. |
| **MERIT (May 2026)** | Built on frozen `MERT-v1-330M` (**`1.26 GB`** backbone) + 3 × 128d heads (melody/rhythm/timbre) | Research | **DROP.** Disentangled melody/rhythm/timbre is conceptually neat, but a 1.26 GB Transformer backbone is completely unsuitable for iPhone streaming Radio. |

**Bottom Line:** Do **NOT** ship any on-device audio ML model in the core Radio roadmap. Recording-level collaborative neighborhoods (`BM25-ItemKNN` + `Session Co-Occurrence` + live ListenBrainz `days_180`/`7500`/`mlhd`) already capture **track-specific mood** (e.g., *Radiohead – True Love Waits* → *Sufjan Stevens – Fourth of July*, *David Bowie – Lazarus*) on **unheard candidates** with **0 bytes of audio downloaded**!

---

## 5. Calibration, Personalization, Bandits, Sequencing & Dedicated Radio Controls

### 5.1 Score Calibration & Missing-Signal Shrinkage (MODIFY — High Value)
Currently `RecommendationEngine` adds raw RRF (`~0.03–0.12`), Jaccard tags (`0–0.20`), steering (`[-0.45, +0.45]`), and z-scored `tanh` hybrid terms (`±0.14`). Fix this cleanly:
1. **Within-shortlist calibration:** Convert each available signal $k$ on the candidate pool (`<= 150` items) into a bounded $[0, 1]$ calibrated score $\tilde{s}_{ik}$ using rank-percentile or robust z-score sigmoid $\sigma\left(\frac{s_{ik} - \text{median}_k}{1.4826 \cdot \text{MAD}_k}\right)$ (immune to outliers and pool-size drift!).
2. **Shrinkage-Protected Masked Fusion (No Missingness Inflation, No Unfair Penalty!):** Let $m_{ik} \in \{0, 1\}$ indicate signal availability and $c_{ik} \in [0, 1]$ its reliability (`1.0` for catalog artist / exact recording match, `0.6` for projected cold-start artist):
   $$\text{Score}(i) = \frac{\sum_{k} w_k m_{ik} c_{ik} \tilde{s}_{ik} + \tau \cdot \tilde{s}_{\text{base}}(i)}{\sum_{k} w_k m_{ik} c_{ik} + \tau}, \quad \tau = 0.25$$
   - If a candidate is missing a signal ($m_{ik} = 0$), it is **never treated as a dislike (0)**; simultaneously, prior shrinkage $\tau$ toward the calibrated baseline prevents sparse 1-channel candidates from getting artificially inflated above multi-channel consensus tracks!

### 5.2 Personalization & Bandits: Drop Per-Artist LinUCB, Keep Dual-Timescale Taste
Inspired by Spotify's *Modeling Users According to Their Slow- and Fast-Moving Interests* (FS-VAE) and *Explore, Exploit, Explain* / *Calibrated Contextual Bandits* (2025), **without** their server-scale complexity:
- **DROP Per-Artist `LinUCB` (`RecommendationTaste.swift`):** In Shaudi, Spotify's contextual bandits choose *which homepage shelf/content format* to show across millions of users with logged propensities. Running a `64 × 64` `LinUCB` over artist ALS vectors on a single user's device: (a) double-counts `ALS Fold-In` + `avoid` on the exact same artist history, (b) violates counterfactual bandit assumptions when seeded off-policy from 300 historical plays, and (c) wastes 65 Cholesky solves per play.
- **KEEP & FIX Two Orthogonal Timescales:**
  1. **Slow Taste (`RecommendationTasteStore`, 120-day half-life):** Exact `64 × 64` BM25-ALS Fold-In (using **single LAPACK `dposv_`** and **fixed dot-product with `factor(row:)`**, NOT `unitVector`!) across `K = 1..4` weighted spherical k-means interest clusters + explicit `avoid` vectors (`lessLikeThis` / `dontRecommendArtist` / repeated Radio early skips).
  2. **Fast Session Steering (`RecommendationSessionSteering`, decay `0.90`/track):** Upgrade from tag-only steering to **dual tag + 64-d unit-vector Rocchio steering** ($\mathbf{s}_t = \text{norm}(0.85 \mathbf{s}_{t-1} + \eta_+ \mathbf{v}_{\text{pos}} - \eta_- \mathbf{v}_{\text{skip}})$), so 1–2 genuine early skips or a `More/Less Like This` tap immediately redirects unseen artists in `< 0.05 ms`!
- **Exploration Belongs in Selection Policy, Not a Fake Score Term:** Apply a calibrated familiarity/novelty adjustment + inverse-popularity debiasing during Stage 4 selection, strictly guarded by a **relevance floor** (`calibrated_relevance >= floor`, e.g., top 60% of shortlist), so exploration surfaces genuinely fitting discoveries rather than off-vibe noise.

### 5.3 Lightweight Greedy Sequencing (Not Heavy Optimization)
Inspired by Spotify's *Exploiting Sequential Music Preferences* and *MOSTRA*—implemented in `O(N · K)` (`< 0.5 ms`):
- Separate **Relevance Ranking (Stage 3)** from **Greedy Next-Track Sequencing (Stage 4)**:
  $$\text{SeqScore}(i \mid \text{prev}, S) = \lambda_{\text{var}} \cdot \text{Rel}(i) + \gamma_{\text{flow}} \cdot \text{Flow}(i, \text{prev}) - (1 - \lambda_{\text{var}}) \cdot \max_{j \in S_{\text{recent}}} \text{Sim}(i, j) + \beta_{\text{disc}} \cdot \text{Novelty}(i)$$
- Where `Flow(i, prev)` softly rewards smooth continuity with the *immediately preceding* song (shared recording-graph edge or high artist cosine `0.45–0.85`, penalizing jarring `< 0.15` genre cliffs and `> 0.95` near-duplicate clones), hard artist spacing prevents back-to-back artists and caps `1 per artistWindow`, and **never touches already-prepared-next or manual queue items**.

### 5.4 Dedicated Radio Controls — Simplify from 5 Sliders to 3 Honest Controls + 4 Presets
Strictly scoped to a Dedicated Radio `RadioTuningPolicy` struct passed **only** by the Dedicated Radio screen (ordinary Search and Playlists never read it!):

| Control Surface | Design | Exact Mathematical Mapping |
| :--- | :--- | :--- |
| **4 One-Tap Presets** | **Balanced** (default), **Same Vibe**, **Discovery**, **Personal** | Sets the 3 primary controls cleanly; default **Balanced** stays close to the user-liked Phase 2 Radio. |
| **Control 1: Seed Focus ↔ My Taste** | Continuous slider (`0.0`–`1.0`, default `0.30`) | Splits ranking weight between seed/session signals vs. local ALS multi-interest taste profile. Setting to `0.0` disables personal taste pull completely. Displays *"Needs local history / model"* if unavailable. |
| **Control 2: Familiar ↔ Discover New** | Continuous slider (`0.0`–`1.0`, default `0.55`) | Controls selection policy: familiarity bonus vs. unfamiliar-artist/track boost + inverse-popularity debiasing + cooldown strength, always respecting a relevance floor (never a rigid hard quota!). |
| **Control 3: Musical Variety** | Continuous slider (`0.0`–`1.0`, default `0.45`) | Maps cleanly to MMR diversity $\lambda \in [0.86 \text{ (Tight)}, 0.56 \text{ (Wide)}]$, artist spacing window (`4–8`), and session drift allowance. |
| **Advanced Drawer (Collapsed)** | 1. **Track Context ↔ Artist Neighborhood** (`0.0`–`1.0`, default `0.60`)<br>2. **Adaptive Steering** toggle (default ON)<br>3. **Learn from this station** toggle (default ON)<br>4. **Reset Defaults** + live **Capability Status** | 1. Balances recording-level CF/graph vs. artist-level ALS/Deezer channels.<br>2. Enables/disables dynamic skip/like re-anchoring.<br>3. When OFF: session-local steering still works and normal playback history/Wrapped stats stay intact (unless separately hidden), while **all writes** to persistent `RecommendationTasteStore` are blocked (inspired by Spotify's *Exclude from your Taste Profile*). |

**Why we DROPPED the other proposed sliders:**
- **Acoustic Evidence slider:** Dropped—`9.8%` AcousticBrainz coverage on 2020s artists and `0%` on-device coverage on unheard candidates would make this slider dishonest/inert.
- **Feedback slider:** Dropped—explicit likes/dislikes and hygienic skips already power *both* My Taste and Adaptive Steering; a separate Feedback slider double-counts and confuses listeners.
- **All-zero edge case:** Because the 3 primary controls are *interpolations* (`A ↔ B`) rather than independent unnormalized weights, there is **no invalid all-zero state**!

---

## 6. Complete KEEP / MODIFY / DROP / DEFER Assessment

| Proposal / Component | Verdict | Pros | Cons / Risks | Evidence Basis |
| :--- | :---: | :--- | :--- | :--- |
| **Existing HLS Playback, Prepared-Next, Manual Queue, Cancellation** | **KEEP** | Proven 9.8s→2.8s cellular fresh startup, 0.27s prepared-next | Any blocking recommendation work would destroy UX | Production baseline (`b0792d1`) |
| **Phase 1–2 Multi-Provider Engine (LB multi-window + MB + Deezer) & Hygiene** | **KEEP** | 30/30 live coverage (6/6 Arabic, 6/6 recent), user likes Radio, zero Last.fm | Live-only latency (~1.97s p90 Wi-Fi), no local song graph | Phase 1–2 live benchmarks |
| **Phase 3.1 Artist ALS Bundle (`150k` artists, `Int8+F16norm`, `32 KB Y^T Y`)** | **KEEP** | Leak-free `NDCG@10=0.0831` (+83.8% vs centroid), 210 countries, 2.7 ms Mac scan | Old `Eval A` had 79.6% dump-date leakage (fixed now); `30 MB` SQLite unpacked | Experiment A + Phase 3.1 verification |
| **Phase 3.1 Evaluation Script (`train_eval.py`)** | **MODIFY** | Reproducible DuckDB + Implicit pipeline | Splits by dump filename instead of `listened_at` | Experiment A (`79.55%` leakage) |
| **Phase 3.2 `RecommendationBundleManager`** | **KEEP** | Wi-Fi-only, SHA-256 verified, atomic swap, silent fallback | Extend `allowsHeavyWork` to block during active HLS buffering/seek | Code audit |
| **Phase 3.2 `RecommendationHybrid` Artist Norm & Deezer Fan-Out** | **MODIFY** | Clean bounded adjustment architecture | Norm space bug (`unitVector` vs `factor`), **6 live Deezer calls** per seed, serial after `buildPool` | Code audit (`RecommendationHybrid.swift`) |
| **Phase 3.2 `RecommendationTasteStore` Multi-Interest ALS Fold-In** | **KEEP / MODIFY** | Captures eclectic multi-scene taste; exact fold-in in `<0.2 ms` | Switch pure-Swift Cholesky to LAPACK `dposv_`; respect `Learn from this station` opt-out | Code audit + Experiment A |
| **Per-Artist `LinUCB` Bandit (`LinUCBState`)** | **DROP** | Theoretically principled linear exploration | Double-counts ALS fold-in & avoid; off-policy 300-play replay invalidates propensities; **65 Cholesky solves/song** + 150 actor hops | Code audit + Spotify bandit literature |
| **Precomputed Sparse Recording Neighbor Graph (`BM25-ItemKNN` + Cross-Artist `Session NPMI`)** | **KEEP (NEW HIGHEST-VALUE ADDITION)** | **3.4× higher next-track HR@10** than artist-only ALS; beats Track2Vec & Rec-ALS; **`<0.1 ms` `O(1)` lookup**; zero DRAM scan; eliminates 6 live Deezer calls | Requires ~10–14 MB compressed bundle (`150k–250k` recordings) built from 30–60d organic LB listens | Experiment B (`HR@10=0.3487`, `NDCG@10=0.1128`) |
| **Track2Vec (Skip-Gram / Shifted-PPMI SVD)** | **DROP** | Conceptually popular | Strictly dominated on every metric (`cross-artist HR@10=0.016` vs `0.038` Hybrid / `0.041` V-SKNN); requires full DRAM scan | Experiment B |
| **Recording-Level Dense BM25-ALS (`32/64/128d`)** | **DROP** | Supports exact user-to-song fold-in | 2.2× worse discovery NDCG than ItemKNN at `64d`; needs `128d` (`32–65 MB` DRAM scan) and still trails sparse graph | Experiment B |
| **Directed Markov-1 Transition Graph (Standalone)** | **DROP** | Tiny, fast | **39.4%** of real transitions are same-artist; collapses on cross-artist discovery (`HR@10=0.0120`) | Experiment B |
| **GRU4Rec / SASRec Sequential Transformers** | **DROP** | Strong on massive dense catalogs | Overkill on 250k sparse tracks; 64–128 MB embedding table + Core ML latency; beaten/matched by sparse neighborhood methods | Ludewig & Jannach + Experiment B |
| **AcousticBrainz as Similarity Signal / User Slider** | **DROP** | CC0, precomputed for unheard pre-2022 tracks | **`9.79%` overlap on 2020s artists (`0%` post-2022)**; compact CSV has only 3 `lowlevel` scalars, zero mood/timbre; `6.97%` BPM disagreements | Experiment C (all 29.46M rows) |
| **AcousticBrainz Tiny Pacing Columns (`bpm/loudness` tie-breaker)** | **DEFER** | `~2 MB` optional smooth-transition polish for classic tracks | Low ROI vs. sparse song graph; must remain invisible & neutral when missing | Experiment C |
| **On-Device Discogs-EffNet Core ML (`~11 MB` FP16)** | **DEFER** | Compact ANE model, 56 moods / 400 styles | **0% coverage on unheard YouTube candidates**; unverified iPhone decode/mel/thermal cost; CC BY-NC-SA 4.0 terms | Streaming architecture analysis |
| **MusiCNN / bliss-rs / MERT / MuQ / MERIT** | **DROP** | Interesting MIR research (`MERIT` disentanglement) | `bliss-rs` has no semantics; `MERT`/`MuQ`/`MERIT` are `378 MB–2.65 GB`; all blind to unheard streaming tracks | Source/blob audit + streaming analysis |
| **MLHD+ Historical Corpus** | **DEFER** | Deep pre-2014 classic/tail coverage | Huge archive, pre-2014 era skew; only evaluate bounded stream if 30–60d ListenBrainz leaves classic gaps | Literature + Phase 3.1 audit |
| **Dedicated Radio Controls (5 Sliders → 4 Presets + 3 Controls + 2 Toggles)** | **MODIFY** | Gives user genuine, transparent control without dead sliders or Search leakage | 5-slider layout included dead Acoustic & double-counted Feedback sliders | UX + YouTube Music / Spotify patterns |
| **Shrinkage-Calibrated Masked Fusion & Greedy Sequencing** | **KEEP (NEW)** | Prevents missingness inflation & scale mismatch; smoother track flow in `<0.5 ms` | Modest tuning effort on held-out + blind human listening | Calibration analysis |

---

## 7. Ranked List of Highest-Value Improvements

1. **Fix Phase 3.2 Swift Integration Bugs & Drop Redundant LinUCB (Highest Immediate ROI, Zero New Data):** Fix ALS `factor` norm mismatch, replace 65× Cholesky + `LinUCB` with single-solve LAPACK `dposv_` + dual-space Rocchio session steering, remove the 6 parallel live Deezer calls in `neighbourEntries`, batch cooldown lookups, and harden the `isAudioCritical` playback gate. *(Cuts CPU/network overhead AND immediately improves taste accuracy.)*
2. **Build & Ship Precomputed Sparse Recording Neighbor Graph (`rec_graph_v1`, `150k–250k` songs, `~10–14 MB` zstd):** Fuses `BM25-ItemKNN` + cross-artist-balanced `Session Co-Occurrence` from 30–60 days of strictly organic ListenBrainz listens. Delivers **`3.4×`** better song-level next-track precision than artist-only ALS in **`< 0.1 ms` `O(1)` lookup** with **zero** network fan-out and **zero** DRAM scan!
3. **Shrinkage-Calibrated Masked Fusion + Lightweight Greedy Sequencing:** Replaces raw additive scores with outlier-robust `[0, 1]` calibrated scores, missing-signal prior shrinkage ($\tau = 0.25$), and `< 0.5 ms` flow-aware MMR sequencing.
4. **Dedicated Radio Surface with 4 Presets, 3 Honest Controls & "Learn from this station" Toggle:** Cleanly separated from Search and Playlists, backed by real distinct mathematical levers (Seed↔Taste, Familiar↔Discover, Variety, plus collapsed Track↔Artist and Adaptive/Learning toggles).
5. **Fix Phase 3.1 Offline Evaluation Harness (Strict `listened_at` Splits + Cross-Artist Next-Track Suite):** Eliminates dump-date leakage permanently for all future model refreshes.
6. *(Optional / Deferred)* **Tiny `~2 MB` AcousticBrainz Pacing Tie-Breaker** and/or **Optional Lab Discogs-EffNet Seed-Mood Tagger** for zero-metadata Library songs—only if human listening tests after #1–#4 still show a clear gap.

---

## 8. Independently Designed Optimal Architecture vs. Simpler Fallback

### 8.1 Optimal Target Architecture

```mermaid
flowchart TD
    PLAY["Playback Path (Main Priority)\nExisting HLS / Prepared-Next / Manual Queue\n(ZERO wait on recommender; emits isAudioCritical flag)"] -.->|"preempts / cancels optional work"| GATE["PlaybackPriorityGate +\nRecommendationResourcePolicy\n(Low Power, Thermal, Buffering)"]

    SEED["Dedicated Radio Seed + RadioTuningPolicy\n(Isolated from Search & Playlists)"] --> S1

    subgraph S1["Stage 1: Staged Time-Budgeted Candidate Retrieval (Utility Priority, Cancellable)"]
        RG["Local Sparse Recording Graph (O(1) < 0.1ms)\n150k-250k tracks, Top-24 cross-artist-balanced\n(BM25-ItemKNN + Session NPMI; 0 network)"]
        LIVE["Existing Live Channels (Phase 2, parallel)\nLB similar-recordings (180d->7500->mlhd) +\nLB Radio + Deezer (grace 0.8s, hard 2.0s)"]
        ART["Local 150k Artist ALS Bundle (mmap)\n1.2ms-8ms chunked scan ONLY for scoring\n& cold-start fallback (NO 6-call Deezer fan-out!)"]
    end

    S1 --> S2["Stage 2: Canonical Dedupe & Hard Filters\n(MBID + Unicode/Arabic/Turkish norm, blocked artists,\n7-14d cooldown store, 1 batched actor call)"]

    subgraph TASTE["Dual-Timescale Local Taste (Private, Hygiene-Filtered, Opt-Out Respected)"]
        SLOW["Slow Taste (120d half-life)\nExact 64x64 ALS Fold-In (LAPACK dposv_)\nK=1..4 Interest Clusters + Avoid Vectors\n(Uses exact factor_i with norm!)"]
        FAST["Fast Session Steering (decay 0.90/track)\nDual Tag + 64d Unit-Vector Rocchio\n(<0.05ms update; micro-refresh on 2 skips)"]
    end

    S2 --> S3["Stage 3: Shrinkage-Calibrated Masked Scorer\n[0,1] MAD-sigmoid per channel + reliability mask +\nprior shrinkage (tau=0.25) + Seed/Taste & Track/Artist weights"]
    TASTE --> S3

    S3 --> S4["Stage 4: Greedy Flow-Aware MMR Sequencer (<0.5ms)\nRelevance floor + Familiarity/Discovery policy +\nMMR lambda (Variety) + Flow(i, prev) + Artist window\n(Never mutates prepared-next or manual queue!)"]
    S4 --> YT["Stage 5: Existing YouTube Resolver & Prepared-Next\n(Resolves top winners only; HLS untouched)"]
```

### 8.2 Simpler Fallback Architecture (Immediate Zero-New-Bundle Ship Option)
If you want to stop after **Phase 3.3** without building the recording graph bundle yet:
- Keep **Phase 2 live providers** (`ListenBrainz recording CF` + `Deezer` + `MusicBrainz`) as the sole song-level candidate generator.
- Keep **Phase 3.1 `150k` Artist ALS Bundle** **strictly as a local reranker + cold-start fallback** (fixing the norm bug, removing `LinUCB`, removing the 6 live Deezer neighbor calls, adding dual-space Rocchio steering, shrinkage-calibrated fusion, and the 3-control Dedicated Radio UI).
- **Zero new downloads** beyond the existing `23.4 MB` artist bundle, `< 5 ms` local scoring overhead, and 100% graceful fallback to Phase 2 when offline or unbundled.

---

## 9. Playback Performance Contract & Honest Mac vs. iPhone Budgets

**Critical Distinction:** Mac M2 (`100 GB/s` unified memory, plugged in, thermally cool) microbenchmarks (`0.195 ms` fold-in, `2.69 ms` 150k scan) are **NOT** iPhone device performance. On physical iPhones under real cellular audio playback, thermal throttling, and 6 GB RAM pressure (iPhone 14 Pro Max A16: `51.2 GB/s`, 6 GB RAM; iPhone 16 A18: `60 GB/s`, 8 GB RAM), expect **`2×–4×` slower** memory-bound scans and higher contention sensitivity. All iPhone numbers below are **engineering estimates** until verified on Ali's iPhone 14 Pro Max and Veda's iPhone 16 in Release builds!

### 9.1 Resource & Latency Matrix (Measured vs. Estimated)

| Component / Operation | Mac M2 (**Measured**) | iPhone 14 Pro Max A16 / iPhone 16 A18 (**Estimated Budget**) | Disk (Compressed / Unpacked) | Incremental Resident RAM |
| :--- | :---: | :---: | :---: | :---: |
| Phase 3.1 Artist Bundle (`150k × 64d` `Int8+F16`) | Fold-in `0.195 ms`; 150k scan `2.69 ms` (`1 MB` scratch) | Fold-in `<= 1.0 ms`; shortlist scoring (150 artists) **`<= 2 ms`**; full 150k scan `<= 12 ms` (only when needed, chunked/cancellable) | `23.4 MB` / `40.8 MB` | `~2–4 MB` active (`9.6 MB` mmap clean pages, evictable by iOS!) |
| Phase 4.1 Sparse Recording Graph (`200k` recs, Top-24) | `O(1)` lookup `< 0.05 ms` (CSR offset) | **`<= 0.5 ms`** (`O(1)` lookup, reads ~120 B + tiny SQLite metadata lookup) | `~12–16 MB` / `~26–34 MB` | `~1–2 MB` (mmap CSR + read-only SQLite page cache capped at `2 MB`) |
| Dual-Timescale Taste + Calibrated Scoring + Greedy Sequencing (`<= 150` cands) | `< 0.5 ms` | **`<= 5 ms` p95** (zero actor-hop loops; 1 batched cooldown read) | `< 200 KB` (`taste.json`) | `< 1 MB` |
| **Combined Optimal Architecture Total** | — | **`<= 15 ms` p95 local compute** (excluding network) | **`~35–40 MB` Wi-Fi** / **`~68–75 MB` unpacked** | **`<= 10 MB` incremental dirty RSS** |

### 9.2 Non-Negotiable Playback Contract & Concurrency Rules

| Event / Condition | Mandatory Budget / Rule | Enforcement Mechanism |
| :--- | :--- | :--- |
| **User taps Play / Next / Retry / Seek** | **`0 ms`** wait on any recommendation model, DB open, taste rebuild, or network call. | `PlaybackPriorityGate.isAudioCritical = true` during `.resolving`, `.loading`, `.buffering`, manual seek, and retry-in-place. |
| **Cached / Prepared-Next Transition** | Paired median delta **`<= 20 ms`** vs. Phase 2 baseline (`0.27 s` historical ref); zero mutation of prepared-next or manual queue. | Prepared-next and manual queue entries are immutable to recommendation re-ranking. |
| **Fresh Cellular HLS Startup** | Paired median delta **`<= 100 ms`** and p95 **`<= 250 ms`** vs. same-day Phase 2 baseline; **0 extra audio bytes** fetched. | Speculative provider tasks cancel/defer immediately when `isAudioCritical == true`; zero audio downloads for unheard candidates. |
| **Radio Seed & Background Refill** | Seed plays immediately on existing route; Stage 1 live + local retrieval hard deadline **`2.0 s` p90** (`0.8 s` grace after first provider responds); local graph provides instant `< 50 ms` seed candidates if network stalls. | Generation-token cancellation (`sessionID` + `epochID`); stale-while-revalidate cache; circuit breaker per provider. |
| **Bundle Install / Update** | **Strictly Wi-Fi (`allowsCellularAccess = false`)**, never during `isAudioCritical`, atomic swap, `<= 80 MB` peak temp staging space. | Existing `RecommendationBundleManager` + extended `isAudioCritical` check + staging auto-cleanup. |
| **Low Power Mode / Thermal `>= .serious` / Corrupt Model** | Skip optional scans/channels/updates; fall back silently to Phase 2 live engine with **zero user-visible error** and zero playback stall. | `RecommendationResourcePolicy` + `PRAGMA quick_check` / manifest verification on load. |

---

## 10. Evaluation Methodology (Offline + Physical Device + Human)

1. **Leak-Free Offline Harness (Required Before Any Bundle Release):**
   - Split strictly on **`listened_at`** (never dump date!), filter batch imports (`created - listened_at > 48h`) and burst bots (`> 300` plays/day) from **test** sets, and refit all IDF/popularity/projector parameters strictly on training data.
   - Report **four distinct suites**: (a) Artist Future Discovery (`NDCG@10`, `Recall@20`, `HitRate@10`), (b) All-Track Next Song (`HR@10`, `MRR@20`), (c) **Cross-Artist Next Song** (separating true Radio flow from album autoplay!), and (d) Popularity- & Era-Stratified Coverage (`head / mid / tail` and `pre-2010 / 2010s / 2020s`).
2. **Physical-Device Playback Matrix (Required Before Default-On Flip):**
   - Paired interleaved runs (Release build, `n >= 20` per cell) on Ali's iPhone 14 Pro Max and Veda's iPhone 16 across Wi-Fi & real cellular: cold start, warm cache hit, prepared-next, rapid Next bursts, manual queue, seek, lock-screen background, offline/airplane mode, corrupt bundle recovery, and Low Power Mode. Measure via Xcode Instruments / OSSignposter: time-to-first-audible-sample (p50/p90/p95/max), AVPlayer stalls, prepared-next hit rate, dirty RSS (`phys_footprint`), CPU %, thermal state, and MainActor frame hitches.
3. **Blinded Human Listening Validation:**
   - Local-only **Team-Draft Interleaving / A-B Blind Comparison** across 15–20 diverse seeds (mainstream, indie, jazz, classical, Arabic, Japanese, Latin, recent 2024–2026) comparing Phase 2 vs. Phase 3.3 vs. Phase 4.2 with shuffled labels and no artificial quotas. Score: track relevance, transition flow, variety, "saved/loved" discoveries, off-vibe skips, and genuine 2-skip steering responsiveness. Track 7-day repeat rate longitudinally on real sessions (never extrapolate 7-day repeat rate from a single run).

---

## 11. Sources, Data Rights Ledger, Limitations & Unresolved Questions

### Verified Sources & Data Rights Ledger
- **ListenBrainz Dumps & APIs:** CC0 1.0 Public Domain (`listenbrainz.org/data/`, `data.metabrainz.org/pub/musicbrainz/listenbrainz/`). Verified live Dec 2026.
- **MusicBrainz Core JSON Dumps (`artist.tar.xz`, `area.tar.xz`):** CC0 1.0 Public Domain (`data.metabrainz.org/pub/musicbrainz/data/json-dumps/`). Verified live `20261216-001001`.
- **AcousticBrainz Compact Dumps:** CC0 1.0 Public Domain (`data.metabrainz.org/pub/musicbrainz/acousticbrainz/dumps/acousticbrainz-lowlevel-features-20220623/`). Frozen June 2022; MetaBrainz Feb 2022 shutdown post documents high-level classifier reliability flaws.
- **MLHD+:** MetaBrainz cleaned corpus (`musicbrainz.org/doc/MLHD+`); verify per-archive license before any future bounded streaming; pre-2014 temporal skew.
- **Deezer Public API:** Free keyless on-demand personal queries; no bulk warehousing/scraping; must stay behind circuit breaker & rate limiter.
- **Spotify Developer Policy (`developer.spotify.com/policy`):** Strictly prohibits using Spotify Platform/content/scraped datasets for AI training; `gdstudio-org/Embeat` inspected purely as architectural reference, zero data/weights reused.
- **Essentia Pretrained Models (`essentia.upf.edu/models.html`):** CC BY-NC-SA 4.0 (strictly personal non-commercial use with attribution/share-alike if ever enabled in deferred Phase 5).
- **Academic & Ecosystem References:** Ludewig & Jannach (*Empirical Analysis of Session-Based Recommendation Algorithms*, UMUAI 2018 — `V-SKNN` vs. `GRU4Rec`); Levy & Goldberg (NeurIPS 2014 — Shifted-PPMI SVD equivalence to Skip-Gram); Hu, Koren & Volinsky (ICDM 2008 — Implicit ALS); Spotify Research (*Explore, Exploit, Explain*, RecSys 2018; *Modeling Users According to Their Slow- and Fast-Moving Interests*, 2022; *Exploiting Sequential Music Preferences via Optimisation-Based Sequencing*; *MOSTRA* multi-objective Set Transformer; *Calibrated Recommendations with Contextual Bandits*, RecSys CONSEQUENCES 2025); ACM RecSys Challenge 2018 (MPD); Roy et al. (*MERIT*, May 2026); Zhu et al. (*MuQ*, Jan 2025); `benfred/implicit`, `metabrainz/troi-recommendation-playground`, `yassinsolim/soundalike`, `RadValentin/taste-mender`, `NeptuneHub/AudioMuse-AI`; YouTube Music Radio tuner & Spotify Taste Profile exclusion UX patterns.

### Remaining Limitations & Unresolved Questions
1. **Live Physical-Device Telemetry Missing:** All Phase 3.1/3.2 latency numbers so far are Mac M2 microbenchmarks or unit tests; physical iPhone 14 Pro Max and iPhone 16 paired playback benchmarks are required before enabling any hybrid model by default.
2. **Recording-Graph Optimal Scale (`150k` vs. `250k` vs. `400k` tracks):** Our Experiment B proved sparse graph superiority on 2 days (`25k` tracks); scaling to 30–60 days of organic ListenBrainz incrementals (easily built on the Windows i9 / 32 GB machine) will establish the exact knee of the coverage-vs.-bundle-size curve before committing final `N`.
3. **Recording Identity Resolution on Non-MBID Live Candidates:** Deezer candidates do not carry MusicBrainz `recording_mbid`s natively; Phase 4.2 must validate normalized `(artist_norm, base_title_norm)` matching accuracy into `rec_meta.sqlite` (and conservative live/remix/acoustic variant preservation so acoustic versions are not conflated with studio versions).
4. **Feedback `recording_msid` Join:** ListenBrainz's 7.5M feedback dump uses `recording_msid` on >99.9% of listen-love entries; joining via `recording_msid` (present in Spark Parquet!) during Phase 4.1 recording-graph ingestion can unlock millions of genuine user love signals for free.
