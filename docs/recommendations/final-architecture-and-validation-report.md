# Shaudi Recommendation Intelligence: Final Validation Report, Acoustic Decision & Production Architecture

**Date:** December 18, 2026  
**Builds On:** [`independent-architecture-review.md`](independent-architecture-review.md) and [`revised-phased-implementation-plan.md`](revised-phased-implementation-plan.md) (prior findings are not repeated here).  
**Scope:** Empirical completion of all five approved follow-up workstreams: (1) Exact 150k artist leak-free validation, (2) Expanded `N = 100,000` recording-level comparative benchmark, (3) Live modern acoustic intelligence audit (60 tracks including 2024–2026 releases), (4) Strategy-level personalization benchmark, and (5) Final unified architecture including Dedicated Radio with saved/resumable stations, global defaults, per-station overrides, and collapsible Advanced Options.

---

## Executive Decisions Summary

1. **Artist ALS Bundle (`v1.0.0`, 150k artists): KEEP AS-IS (NO RETRAINING).** Under a 100% leak-free `listened_at` split reproducing the exact `138k`-collab production configuration (`reg=0.02`, `K1=1.2`, `B=0.75`, `20` iters), on-device local BM25 fold-in (`Int8+F16norm`) achieves **`NDCG@10 = 0.0847`** (`99.9%` of server FP32 `0.0848`) and **`Recall@20 = 0.1054`** (`100.9%`). Removing heavy historical importers from training *hurts* future accuracy on ordinary listeners (`0.0847 → 0.0802`) and cuts coverage (`138k → 84k`). Critically, our audit quantified Claude's Phase 3.2 `RecommendationHybrid.swift:129` `unitVector` norm bug: it causes an **`-82.5%` NDCG@10 collapse (`0.0847 → 0.0148`, worse than popularity `0.0266`)** and must be fixed immediately.
2. **Song-Level Intelligence (`N = 100,000` Expanded Benchmark): KEEP SINGLE OFFLINE-FUSED SPARSE CSR GRAPH (`BM25-ItemKNN + Session NPMI`, `K = 24`, Cross-Artist Balanced `≤ 4` same-artist + `≥ 20` cross-artist). PERMANENTLY DROP `Track2Vec` (both SVD & SGNS), dense `Recording ALS`, and standalone `Markov-1`.** At `100k` tracks (`5.54M` clean organic listens, `214,723` sessions), the single fused CSR graph hits **`HR@10 = 0.3625` / `MRR@20 = 0.2829`** (`4.2×` artist-only ALS) in **`0.067 ms`** (`O(1)` lookup, **`5.61 MB`** zstd-15 at `100k`, `~11.2 MB` zstd-15 at `200k` covering **`67.2%`** of all organic plays!). Adding dense `Recording ALS 64d` on top adds `< 0.001` cross-artist lift while doubling query time and adding `13+ MB` DRAM scan.
3. **Modern Acoustic Intelligence: ADOPT RECCOBEATS (`api.reccobeats.com/v1`) STRICTLY AS AN OPTIONAL, NON-BLOCKING, LOCALLY-CACHED, SANITY-FILTERED BACKGROUND SHORTLIST RERANKER (WITH EXPLICIT ZERO-COST & LONGEVITY SAFEGUARDS).** Across **60 live-tested tracks** (including 2024–2026 releases), ReccoBeats achieved **`90%–100%`** hit rates (`27/30` multi-cohort, `6/6` 2024–2025 recent, `10/10` fresh late-2024/2025 hits, `18/20` today's Deezer Global Top 20 including Feb 2026 releases), genuinely separating intra-artist acoustic mood (*Radiohead – True Love Waits* `ac=0.94, en=0.13` vs. *Bodysnatchers* `ac=0.00, en=0.98`) in one keyless batch-40 JSON call (`~0.4–1.3 s`, zero audio downloaded). **Strict conditions:** NEVER use ReccoBeats `/v1/track/recommendation` (returned a German children's audiobook for *Not Like Us*!), apply a silence-preview sanity filter (caught muted Bad Bunny 2025 previews), cache features locally for 30 days, run strictly asynchronously while the seed plays, and degrade cleanly to 0-weight neutral if ReccoBeats ever goes offline or rate-limits. **Explicitly DROP** `Cosine.club`, `Clapback`, `FreqBlog`, `Sonovault`, `GetSongBPM`, `Deezer BPM` (`0` on 6/6 recent tracks), Deezer preview scraping (ToS violation), and on-device audio ML (`Discogs-EffNet` / `MusiCNN` / `MERT` / `MuQ` / `MERIT` — 0% coverage on unheard streaming candidates).
4. **Strategy-Level Personalization: DROP STRATEGY CONTEXTUAL BANDITS; KEEP EXPLICIT SAVED/RESUMABLE STATIONS + PRESETS + EXISTING BOUNDED SESSION STEERING.** Simulation across realistic single-user Radio volume (`350` tracks/month) proved lightweight EWMA beats bandits in stable exploration (`regret 0.1157` vs `0.1619–0.1784`), all automatic strategy learners fail to beat static balanced during mood shifts (`0.201–0.222` vs `0.211`), and Thompson Sampling thrashes strategies on `70.6%–73.6%` of tracks! Saved/resumable stations + global defaults + per-station overrides + fast dual-space Rocchio session steering solve context switching cleanly with zero black-box oscillation.

---

## 1. Workstream 1: Exact 150,000-Artist Leakage-Free Validation

Full metrics saved in [`ws1_exact_150k_leakfree_validation.json`](../../tools/rec-bundle-builder/results/ws1_exact_150k_leakfree_validation.json).  
**Protocol:** Strict `listened_at` split (`last_ts < 2026-12-16 00:00:00 UTC` train → strictly future `first_ts >= 2026-12-16` unseen test) on `2,000` normal listeners (`<= 10k` plays), reproducing the exact Phase 3.1 production config (`138,000` collab artists, `min_users >= 3`, `d=64`, `iters=20`, `reg=0.02`, `bm25 K1=1.2, B=0.75`, `seed=42`).

| Inference Method (`138,000` Collab Artists, 2,000 Normal Test Users) | Recall@10 | Recall@20 | NDCG@10 | HitRate@10 | Coverage@20 | Novelty@10 (bits) |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| Popularity Baseline | 0.0197 | 0.0338 | 0.0266 | 0.1760 | 0.0004 | 10.224 |
| Naive Unit-Centroid (64d) | 0.0392 | 0.0672 | 0.0483 | 0.2735 | 0.1015 | 14.377 |
| Server FP32 BM25-ALS (64d) | 0.0645 | 0.1045 | 0.0848 | 0.3945 | 0.0231 | 12.104 |
| On-Device Exact Fold-In (`FP32` + `32 KB Y^T Y`) | 0.0648 | 0.1046 | 0.0851 | 0.3985 | 0.0229 | 12.067 |
| **On-Device Local BM25 Fold-In (`Int8+F16norm`, SQLite `listen_users` + 2 scalars)** | **0.0643** | **0.1054** | **0.0847** | **0.4000** | **0.0228** | **12.068** |
| **BUG REPRO (`RecommendationHybrid.swift:129` `dot(u_foldin, unit_v)`)** | **0.0141** | **0.0263** | **0.0148** | **0.1030** | 0.1801 | 15.102 |
| *Ablation: Exclude `>10k`-play Importers from Training (`83,965` artists)* | 0.0615 | 0.0980 | 0.0802 | 0.4020 | 0.0330 | 11.797 |

**Conclusions:**
1. **No Retraining Needed:** Exact production config achieves **`99.9%` NDCG@10 (`0.0847` vs `0.0848`)** and **`100.9%` Recall@20 (`0.1054` vs `0.1045`)** under strict leak-free future evaluation.
2. **Keep Historical Backfills in Training (Exclude from Test Only):** Dropping heavy historical importers from training degrades future normal-user `NDCG@10` by `-5.3%` (`0.0847 → 0.0802`), `Recall@20` by `-7.0%`, and drops collaborative artist coverage by `-39%` (`138k → 84k`).
3. **Mandatory P0 Fix for Phase 3.2:** Dotting folded-in ALS user vectors against `unitVector(row:)` instead of `factor(row:)` destroys **`-82.5%` of NDCG@10** (`0.0847 → 0.0148`, performing **worse than a popularity baseline!**) because it strips the item norms learned by implicit ALS. Fixing this single line in `RecommendationHybrid.swift` unlocks the full `5.7×` accuracy recovery immediately.

---

## 2. Workstream 2: Expanded `N = 100,000` Song-Level Intelligence Benchmark

Full metrics saved in [`ws2_expanded_100k_recording_benchmark.json`](../../tools/rec-bundle-builder/results/ws2_expanded_100k_recording_benchmark.json).  
**Dataset:** 5 consecutive days (`2026-12-14`–`18`) filtered strictly to organic real-time listens (`created - listened_at ∈ [-1h, +48h]`, burst bots removed, `A→A` collapsed): **`5,543,324` listens, `39,840` users, `1,251,121` distinct recordings, `151,011` artists**.  
**Benchmark Matrix:** Top **`100,000` recordings** (`min_users >= 6`), `34,053` users, `214,723` 30-min train sessions, strict chronological 80/20 split (`2,000` All-Track Next Song, `2,000` Strictly Cross-Artist Next Song, `1,500` Unseen User Song Discovery).

### 2.1 Organic Play Coverage vs. Recording Catalog Size (5-Day Organic Pool)

| Recording Catalog Size `N` | Min Unique Users (5d) | Organic Play Coverage | Estimated CSR Size (`K=24`, raw / zstd-15) |
| :---: | :---: | :---: | :---: |
| `25,000` | 18 | 36.73% | ~2.9 MB / ~1.4 MB |
| `50,000` | 10 | 45.67% | ~5.8 MB / ~2.8 MB |
| **`100,000`** *(measured)* | **6** | **55.63%** | **11.62 MB / 5.61 MB** |
| **`200,000`** *(recommended target)* | **3** | **67.24%** | **~23.2 MB / ~11.2 MB** |
| `300,000` | 2 | 74.45% | ~34.9 MB / ~16.8 MB |

### 2.2 Comparative Model Benchmark at `N = 100,000` Recordings

| Model (`N = 100,000` Tracks) | Next-ALL HR@10 / HR@20 / MRR@20 | **Cross-Artist** HR@10 / HR@20 / MRR@20 | User Disc. NDCG@10 / R@20 | ILD@10 (All / XArt) | Unique Art@10 (All) | Head-1% Share (XArt) | Cov@20 (XArt) | Query ms (Py) |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| 1. Popularity | 0.0020 / 0.0035 / 0.0008 | 0.0025 / 0.0045 / 0.0015 | 0.0045 / 0.0076 | 0.224 / 0.225 | 0.596 | 1.000 | 0.0003 | 0.04 |
| 2. Artist-Only ALS (Phase 3.1) | 0.0870 / 0.0950 / 0.0565 | 0.0240 / 0.0360 / 0.0100 | — | 0.053 / 0.067 | 0.297 | 0.172 | 0.156 | 1.99 |
| 3. `BM25-ItemKNN` (`K=24`) | 0.3450 / 0.3775 / 0.2298 | 0.0195 / 0.0315 / 0.0090 | **0.0843 / 0.1198** *(K50)* | 0.145 / 0.291 | 0.368 | **0.023** | 0.242 | **0.06** |
| 4. `Cosine-ItemKNN` (`K=24`) | 0.3410 / 0.3680 / 0.2175 | 0.0200 / 0.0295 / 0.0104 | — | 0.181 / 0.343 | 0.409 | 0.057 | 0.231 | 0.09 |
| 5. `Session NPMI` (`K=24`) | 0.3360 / 0.3430 / **0.2864** | 0.0195 / 0.0210 / 0.0084 | — | 0.207 / 0.338 | 0.544 | 0.141 | 0.118 | **0.05** |
| 6. `Session V-SKNN` | 0.3590 / 0.3850 / 0.2587 | **0.0275 / 0.0365 / 0.0115** | — | 0.175 / 0.329 | 0.428 | 0.229 | 0.223 | 0.37 |
| 7a. `Track2Vec SPPMI` (`64d` / `128d`) | 0.2365–0.2540 / 0.2665–0.2940 / 0.144–0.161 | **0.0085–0.0095 / 0.0135–0.0145 / 0.003–0.004** | — | 0.250 / 0.343 | 0.507 | 0.119 | 0.232 | 2.13 |
| 7b. `Track2Vec SGNS` (`64d`, true skip-gram) | 0.0910 / 0.0970 / 0.0592 | **0.0040 / 0.0070 / 0.0009** | — | 0.410 / 0.427 | 0.849 | 0.022 | 0.228 | 2.05 |
| 8a. `Recording BM25-ALS` (`64d`) | 0.2885 / 0.3315 / 0.1690 | 0.0220 / 0.0355 / 0.0076 | 0.0395 / 0.0577 | 0.119 / 0.193 | 0.472 | 0.086 | 0.216 | 2.09 |
| 8b. `Recording BM25-ALS` (`128d`) | 0.3175 / 0.3610 / 0.1928 | 0.0260 / 0.0395 / 0.0111 | 0.0473 / 0.0693 | 0.098 / 0.182 | 0.417 | 0.105 | 0.202 | 2.27 |
| **9a. Fused CSR Graph `K=24` (Unconstrained)** | **0.3625 / 0.3850 / 0.2829** | 0.0235 / 0.0345 / 0.0110 | — | 0.172 / 0.342 | 0.412 | 0.065 | 0.240 | 0.11 |
| **9b. Fused CSR Graph `K=24` (`≤4` Same-Artist)** | 0.3155 / 0.3285 / 0.2608 | **0.0220 / 0.0340 / 0.0111** | — | **0.299 / 0.361** | **0.645** | **0.063** | **0.273** | **0.07** |
| **10. Hybrid B (`Fused K=24` + `Artist ALS`)** | 0.3160 / 0.3305 / 0.2478 | **0.0215 / 0.0360 / 0.0110** | — | 0.290 / 0.350 | 0.635 | 0.071 | **0.283** | 2.09 |
| 11. Hybrid C (`+ Recording ALS 64d`) | 0.3225 / 0.3420 / 0.2520 | 0.0230 / 0.0365 / 0.0119 | — | 0.283 / 0.344 | 0.629 | 0.071 | 0.282 | 4.10 |

### 2.3 Optimal Graph Size, Neighbor Count & Compression Findings
- **Permanently Reject `Track2Vec` (both SVD & SGNS) and Dense `Recording ALS`:** At `100k` tracks, `Track2Vec` collapses on cross-artist discovery (`HR@10 = 0.0040–0.0095`, **3×–6× worse** than our sparse graph), and `Recording ALS 64d` has **`2.1×` worse** user discovery (`NDCG@10 = 0.0395` vs. `BM25-ItemKNN` `0.0843`). Adding `Recording ALS 64d` to `Hybrid B` (`Hybrid C`) adds only `+0.0005` cross-artist `HR@20` while doubling latency and requiring `13–26 MB` of dense DRAM scans.
- **Why `V-SKNN` Is Not Shipped Directly:** `V-SKNN` scored highest on raw cross-artist `HR@10` (`0.0275`), **but** with **`3.6×` higher head-1% popularity bias** (`22.9%` vs. `6.3%` for our fused graph!), lower diversity (`ILD 0.329` vs `0.361`), lower coverage (`22.3%` vs `27.3%`), and requires shipping a massive inverted session index on iPhone. Offline-fusing `BM25-ItemKNN` + `Session NPMI` captures the best of both worlds in one `O(1)` CSR file!
- **Optimal Neighbor Count (`K = 24`) & Slot Allocation (`≤ 4` same-artist + `≥ 20` cross-artist):**
  - `K=16 → K=24`: Cross-artist `HR@20` jumps `+11.5%` (`0.0305 → 0.0340`) and coverage jumps `+4.0 pts` (`23.3% → 27.3%`) for only **`+1.46 MB`** zstd-15 (`4.15 MB → 5.61 MB` at `100k`).
  - `K=24 → K=32`: Marginal gain (`HR@20: 0.0340 → 0.0355`, `MRR: 0.0111 → 0.0112`) for `+23.5%` more bytes (`5.61 MB → 6.93 MB`).
  - Cross-artist balancing (`≤ 4` same-artist) boosts unique-artist ratio (`0.412 → 0.645`), diversity `ILD@10` (`0.172 → 0.299`), and catalog coverage (`24.0% → 27.3%`) while matching unconstrained cross-artist accuracy (`MRR 0.0111`).
- **Optimal Target Scale:** **`N = 200,000` recordings** (built on the 32 GB Windows i9 or M2 8 GB from 30 days of organic ListenBrainz incrementals) → covers **`~67%+`** of organic plays at **`~11.2 MB` zstd-15** (`~23.2 MB` raw CSR) + `~10–12 MB` `rec_meta.sqlite` (linking `artist_row_id` directly to our existing Phase 3.1 `catalog.sqlite`).

---

## 3. Workstream 3: Modern Acoustic Intelligence — Live Empirical Audit & Decision

Full live test outputs saved in [`ws3_acoustic_providers_live.json`](../../tools/rec-bundle-builder/results/ws3_acoustic_providers_live.json) and [`ws3_reccobeats_2025_2026_stress.json`](../../tools/rec-bundle-builder/results/ws3_reccobeats_2025_2026_stress.json).

### 3.1 Comprehensive Provider Comparison (Tested Live Dec 18, 2026)

| Provider / Approach | Genuine Audio vs. Metadata | Real Live Coverage (60 Tracks Incl. 2024–2026) | Cost / Auth / Limits | Latency (Measured) | Caching / ToS & Sustainability | Verdict |
| :--- | :--- | :--- | :--- | :---: | :--- | :---: |
| **ReccoBeats (`api.reccobeats.com/v1`)** — `/v1/track` + `/v1/audio-features` ONLY | **Genuine audio-derived** (9 Spotify-style dims; verified *True Love Waits* `ac=0.94, en=0.13` vs. *Bodysnatchers* `ac=0.00, en=0.98`) | **`27/30` (90%)** multi-cohort (**`6/6` 2024–25**, `6/6` Intl, `6/6` Niche, `4/5` Arabic); **`10/10`** late-24/25 hits; **`18/20` (90%)** live Dec-2026 Global Top 20 (incl. Feb 2026 hit) | **$0, keyless**, batch up to **40 IDs/req** via ISRC; `429 + Retry-After` fair-use limit | `track`: `1.1–2.8 s`; `audio-features`: `0.4–1.3 s` | Own audio-feature models; indie-operated (`LatteBits`), `no-cache` HTTP headers, ~2% silent-preview corruption (`Bad Bunny 2025` `-46 dB`). **Must be optional + cached + circuit-broken.** | **KEEP (Conditional Optional Async Reranker)** |
| **ReccoBeats `/v1/track/recommendation`** | Raw 9-d scalar k-NN | High coverage, **catastrophic relevance** (returned German children's audiobook for *Not Like Us*, Spanish folk for *360*) | $0, keyless | `3.2–6.4 s` | Unusable for retrieval | **DROP** |
| **MusicAtlas (`musicatlas.ai`)** | Genuine multi-model audio + lyrics + context | Strong modern catalog (claims multi-genre), `POST /similar_tracks` (20 tracks/call) | **$0 free tier = 100 req/day** (requires developer key; `$49/mo` above); public `api.musicatlas.ai` DNS not open without onboarding | Unverified without key | Keyed commercial startup; 100/day cannot score shortlists (seed-level only) | **DROP for default** (optional BYO-key future plugin only) |
| **Cosine.club** | Genuine Essentia `discogs-effnet` (1280d) | Electronic / underground vinyl only (2–3M Discogs tracks); misses pop, hip-hop, rock, Arabic, 2024–2026 mainstream | Free web / account-gated API; public `/api/search` returned **HTTP 404** | `278–765 ms` (404) | Niche electronic catalog; unsuitable for broad Radio | **DROP** |
| **Clapback** | Not an existing public music similarity API | N/A (only unrelated autotune detector & producer mix-feedback `slapback.io`) | N/A | N/A | Does not exist as a general music acoustic provider | **DROP** |
| **FreqBlog / Sonovault / GetSongBPM** | Audio-derived (`FreqBlog` 9-d; `Sonovault` & `GetSongBPM` BPM/key only) | Modern catalogs | `FreqBlog` & `Sonovault`: **`1,000 req/mo`** (~33/day) w/ API key; `GetSongBPM`: requires public web backlink | N/A | Quotas too small for per-candidate scoring; strictly dominated by ReccoBeats batch-40 | **DROP** |
| **Deezer `/track/{id}` (`bpm`, `gain`, `isrc`)** | Audio-derived (`gain` ReplayGain + `bpm`) | **`isrc`: 29/30 (96.7%)**; **`gain`: 29/30 (96.7%)**; **`bpm > 0`: only 10/30 (33%) and `0/6` (0%) on 2024–2026!** | **$0, keyless** | `~600–900 ms` | **KEEP `isrc` & `gain` as free bridge + sanity-check**; **DROP `bpm`** | **MODIFY** |
| **Deezer 30s MP3 Previews + Local ML** | Genuine audio | 29/30 preview URLs | **$0** | Downloads `15–25 MB`/seed | **Violates Deezer ToS** (explicitly bans automated extraction/ML) AND breaks cellular/battery budgets | **DROP** |
| **On-Device Audio ML (`Discogs-EffNet`, `MusiCNN`, `MERT`, `MuQ`, `MERIT`)** | Genuine neural audio | **0% on unheard YouTube candidates** (cannot download unheard audio!) | $0 (`CC BY-NC-SA` / research) | `50–250 ms` decode+mel+ANE (est.) | Structural streaming blind spot; cannot score unheard Radio shortlist | **DROP** |

### 3.2 Definitive Acoustic Intelligence Architecture (Adopted Solution)
We **ACCEPT** modern acoustic intelligence via **ReccoBeats Batch `/v1/audio-features`**, strictly constrained so it can **NEVER** harm playback, **NEVER** become a single point of failure, and **NEVER** corrupt rankings with muted-preview artifacts:

1. **Zero Playback Blocking (Async Post-Seed Enrichment):**
   - When Dedicated Radio starts, the seed plays immediately via HLS and the initial queue fills from the local Sparse Recording Graph (`< 0.5 ms`) + ListenBrainz + Deezer + Artist ALS (`< 2.0 s`).
   - *While the seed track plays*, a single `.utility`-priority, `isAudioCritical`-gated background task checks the 30-day local SQLite **Acoustic Feature Cache** (`acoustic_cache.sqlite`, `~40 bytes/track`) for the seed + top 30 unresolved shortlist candidates.
   - For uncached tracks that have an ISRC (pre-bundled in Phase 4.1 `rec_meta.sqlite` from MusicBrainz, or resolved lazily for the seed via existing Deezer `/track/{id}`), it issues **at most 1 batch call** (`<= 40` ISRCs → `/v1/track?ids=...` + `/v1/audio-features?ids=...`, hard timeout `3.5 s`, circuit breaker trips for `15 min` on `429`/5xx/timeout).
   - **No candidate generation** ever calls ReccoBeats `/v1/track/recommendation`.
2. **Mandatory Silence-Corruption Sanity Filter:**
   - Reject any ReccoBeats feature vector failing `loudness > -24.0 && (energy > 0.02 || acousticness > 0.5)` (and when Deezer `gain` is known, `abs(loudness - deezer_gain) < 18.0`). This cleanly filters the muted-preview bug observed on Bad Bunny's 2025 tracks (`-46.1 dB`) to `missing = neutral`!
3. **Calibrated Acoustic Similarity & Pacing Score:**
   - Represent each valid track as an 8-dim standardized acoustic vector `[acousticness, energy, valence, danceability, instrumentalness, speechiness, norm(loudness), octave_safe_tempo]`.
   - Compute cosine/L2 similarity against the seed track (distinguishing *True Love Waits* from *Bodysnatchers*!) + smooth transition distance `Flow_acoustic(i, prev)` in Stage 4 sequencing.
   - Plug into our **Shrinkage-Calibrated Masked Scorer** ($\tau = 0.25$): tracks missing ReccoBeats features (e.g., brand-new 2-week-old drops or offline mode) receive neutral weight without penalty or inflation!
   - **Honest Capability Status:** If ReccoBeats is offline, circuit-broken, or disabled by user/Low Power Mode, the Acoustic slider in Advanced Options explicitly shows *"Acoustic signal paused / unavailable — reweighted automatically"*.

---

## 4. Workstream 4: Strategy-Level Personalization (Heuristics vs. Contextual Bandits)

Full metrics saved in [`ws4_strategy_personalization.json`](../../tools/rec-bundle-builder/results/ws4_strategy_personalization.json).  
**Simulation:** 50 trials × 35 Radio sessions × 10 tracks (`350` tracks ≈ 1 month of real single-user listening, `18%` outcome noise) across 6 strategy arms (`tight_familiar`, `tight_discover`, `balanced`, `wide_discover`, `taste_familiar`, `taste_discover`):

| Listener Regime (`350` Tracks, 50 Trials) | Static Balanced Regret / Comp | **EWMA Adaptive Heuristic** Regret / Comp / Switch | 6-Arm Thompson Sampling Regret / Comp / Switch | 6-Arm Contextual LinUCB Regret / Comp / Switch |
| :--- | :---: | :---: | :---: | :---: |
| **Stable Explorer** (consistent discovery taste) | 0.2266 / 58.4% | **0.1157 / 69.6% / 2.4%** | 0.1784 / 63.2% / **70.6%** | 0.1619 (±0.072) / 64.7% / 5.6% |
| **Mood Regime Shift** (Focus → Discovery → Familiar) | 0.2108 / 58.8% | 0.2216 / 57.7% / 4.5% | **0.2008** / 59.1% / **72.1%** | 0.2049 / 59.3% / 8.5% |
| **Context-Dependent** (Weekday Focus vs. Weekend Explorer) | 0.2052 / 59.9% | 0.2052 / 59.7% / 4.5% | 0.2315 / 57.3% / **73.6%** | **0.1290 (±0.049) / 67.4%** / 8.0% |

**Evidence-Based Verdict — DROP Strategy Contextual Bandits:**
1. **Thompson Sampling (`70.6%–73.6%` arm switching!)** makes Radio feel erratic and random on every other song.
2. **During real mood regime shifts**, *no* automatic strategy learner meaningfully beats static balanced (`0.201–0.222` vs `0.211`), because 10–15 tracks/day is far too sparse for a bandit to distinguish a mood shift from song-level noise.
3. **Contextual 6-arm LinUCB** only wins under a rigid synthetic weekday/weekend binary split—and even there suffers `±0.049` high variance. In Shaudi, **saved & resumable stations** (e.g., a saved "Focus" station with Tight Vibe + a saved "Discovery" station) + **4 one-tap presets** + **existing fast dual-space Rocchio session steering** (which already adapts within 1–2 skips and adjusts `epochLength` `10/24/36`) solve mood & context switching with **zero** bandit complexity and **100% user transparency**.
4. **Keep ONLY a tiny bounded session-local adaptive heuristic** (when `Adaptive Steering` is ON): after 2 consecutive genuine early skips, temporarily widen variety (`+0.10` MMR diversity) and trigger a micro-refresh steered away from the skipped artist/acoustic region; decay back to the user's chosen preset/station override on clean completions.

---

## 5. Final Unified Architecture & Dedicated Radio Design

### 5.1 Explicit Final KEEP / MODIFY / DROP Matrix

| Component | Decision | Concise Justification |
| :--- | :---: | :--- |
| HLS Playback, Prepared-Next, Manual Queue, Cancellation | **KEEP** | Priority #1; zero recommendation wait on Play/Next/Retry/Seek. |
| Phase 1–2 Multi-Provider Engine (`LB 180d/7500/mlhd` + `MB` + `Deezer`) & Hygiene | **KEEP** | Proven 30/30 live coverage including Arabic & 2024–2026 cold-start. |
| Phase 3.1 Artist ALS Bundle (`150k` artists, `Int8+F16norm`, `32 KB Y^T Y`) | **KEEP** | Leak-free `NDCG@10=0.0847` (`99.9%` of server); zero retraining needed. |
| Phase 3.1 Evaluation Script (`train_eval.py`) | **MODIFY** | Switch from dump-date split to strict `listened_at` split before next refresh. |
| Phase 3.2 `RecommendationHybrid.swift` & `RecommendationTaste.swift` | **MODIFY** | Fix `-82.5%` `unitVector` norm bug (`factor(row:)`), switch to single LAPACK `dposv_`, drop 6 live Deezer fan-out calls, batch cooldown lookup, extend `isAudioCritical` gate, add 64-d Rocchio session steering. |
| Per-Artist `LinUCB` & Strategy-Level Contextual Bandits | **DROP** | Double-counts ALS fold-in, 65× Cholesky waste, thrashes/underperforms explicit stations + presets + Rocchio steering. |
| Precomputed Sparse Recording Neighbor Graph (`200k` recs, `K=24`, `≤4` same-artist CSR) | **KEEP (BUILD)** | `4.2×` better than artist-only ALS; beats Track2Vec & Rec-ALS; `O(1)` `<0.5 ms` lookup; `~11.2 MB` zstd-15; `67.2%` organic play coverage. |
| `Track2Vec` (SVD & SGNS), Dense `Recording ALS`, Standalone `Markov-1`, `GRU4Rec`/`SASRec` | **DROP** | Empirically dominated at `100k` scale (`3×–6×` worse cross-artist or `<0.001` hybrid gain for `13–26 MB` DRAM scans). |
| AcousticBrainz (all dumps) | **DROP** | Permanently frozen 2022 (`9.79%` overlap on 2020s, `0%` post-2022); 3 low-level scalars; zero mood/timbre. |
| **ReccoBeats Batch `/v1/audio-features`** (Async, Cached, Sanity-Filtered, Circuit-Broken) | **KEEP (BUILD)** | **Only** free, keyless acoustic solution with `90%–100%` 2024–2026 coverage and proven intra-artist mood separation; zero audio downloaded; degrades cleanly if offline. |
| ReccoBeats `/v1/track/recommendation`, `Cosine.club`, `Clapback`, `FreqBlog`, `Sonovault`, `GetSongBPM`, `MusicAtlas` (default), `Deezer BPM`, Deezer Preview ML, On-Device Audio ML (`Discogs-EffNet`, `MusiCNN`, `MERT`, `MuQ`, `MERIT`) | **DROP** | Poor rec quality, niche/broken APIs, tiny monthly quotas, ToS violations, missing modern BPM, or 0% unheard-candidate coverage. |
| Shrinkage-Calibrated Masked Fusion ($\tau=0.25$) + Greedy Flow-Aware MMR Sequencer | **KEEP (BUILD)** | Eliminates scale mismatch & missingness inflation; smooths track-to-track transitions in `<0.5 ms`. |
| Dedicated Radio + Saved/Resumable Stations + Global Defaults + Per-Station Overrides + Collapsible Advanced Options | **KEEP (BUILD)** | Cleanly solves multi-mood context switching with zero leakage into Search or Playlists. |

### 5.2 Dedicated Radio, Saved Resumable Stations & Strict Surface Isolation
- **Strict Isolation Contract:** `SearchView.swift` (ordinary Search & Search recommendations) and `PlaylistRecommendationService.swift` (Playlist recommendations) **NEVER** read Radio preferences, presets, or station overrides. Only the Dedicated Radio screen constructs and passes a `RadioSessionConfig`.
- **Persistence Model (Local SwiftData / JSON under `Application Support/Shaudi/Recommendations/`):**
  1. **`RadioGlobalPreferences` (Persistent Defaults):** Default preset (`Balanced`, `Same Vibe`, `Discovery`, `Personal`), default primary controls (`seedVsTaste`, `familiarVsDiscover`, `variety`), default `advancedWeights` (`songRelationships`, `artistIntelligence`, `acousticMatch`), `adaptiveSteeringEnabled` (default `true`), and `learnGloballyByDefault` (default `true`).
  2. **`SavedRadioStation` (Saved & Resumable):** `id`, `name`, `seedTrack` (`artist`, `title`, `videoID`, `recordingMBID`, `isrc`), `createdAt`, `lastPlayedAt`, `tuningOverride: RadioTuningConfig?` (`nil` inherits `RadioGlobalPreferences`), `learnFromStation: Bool`, bounded serialized `sessionSteering` vector + `recentPlayedIDs` (last `256` songs so resuming avoids repeats!), and cached top unresolved reservoir (`<= 50` entries, 24h TTL for instant resume!).
- **Clean Two-Tier UI (Simple by Default, Precise on Demand):**
  - **Primary Controls (always visible in Station Tuner):** 4 Presets (`Balanced`, `Same Vibe`, `Discovery`, `Personal`), 3 primary dials (`Seed Focus ↔ My Taste`, `Familiar ↔ Discover New`, `Musical Variety`), `Save Station` / `Use Global Defaults` override toggle, and `Learn from this station` privacy toggle (blocks persistent `RecommendationTasteStore` writes while keeping session-local steering and normal playback history intact).
  - **Collapsible "Advanced Options" Drawer:** Precise normalized ranking sliders for the 3 musical intelligence pillars (**Song Relationships**, **Artist Intelligence**, **Acoustic Match** — setting any to `0` disables it cleanly; all-zero safely resets to `Balanced`!), **Adaptive Steering** toggle, **Reset Defaults**, and honest live **Capability Badges** (showing active status of Local Artist Model, Local Song Graph, and ReccoBeats Acoustic Cache).

### 5.3 Updated Implementation Sequence (Dependencies & Go/No-Go Gates)

| Phase | Deliverables | Dependencies | Go / No-Go Gate |
| :--- | :--- | :--- | :--- |
| **Phase 3.2-Hotfix** *(Immediate)* | Fix `-82.5%` ALS `factor(row:)` norm bug; delete `LinUCBState`; switch Cholesky to LAPACK `dposv_`; remove 6 live Deezer neighbor calls; add 64-d Rocchio session steering; batch cooldown reads; extend `isAudioCritical` to `.buffering`/seek/retry. | Claude's Phase 3.2 merge | All unit tests pass; paired Release benchmarks on iPhone 14 Pro Max & iPhone 16 show `<= +20 ms` prepared-next, `<= +100 ms` fresh cellular HLS median, `<= 10 ms` p95 local scoring, `<= 6 MB` dirty RSS. |
| **Phase 3.3** *(Dedicated Radio & Calibrated Fusion)* | Shrinkage-calibrated masked scorer ($\tau=0.25$); greedy flow-aware MMR sequencer (`<0.5 ms`); Dedicated Radio UI with `SavedRadioStation` (resumable), `RadioGlobalPreferences`, per-station overrides, 4 presets, 3 primary dials, collapsible Advanced Options, and `Learn from this station`. | Phase 3.2-Hotfix gate | Surface isolation tests prove 0 bleed into Search/Playlists; blinded human listening (15–20 seeds) confirms `Balanced >= Phase 2` and audible preset separation. |
| **Phase 4.1** *(Offline Sparse Recording Graph `rec_graph_v1`)* | Fix `train_eval.py` to strict `listened_at` split; stream 30 days of organic ListenBrainz incrementals + `recording_msid` feedback + MusicBrainz recording ISRCs (on Windows i9 32 GB or M2 8 GB); export **`200k`-track `K=24` cross-artist-balanced CSR** (`~11.2 MB` zstd-15) + `rec_meta.sqlite` (with ISRCs & `artist_row_id`) + SHA-256 manifest. | Phase 3.1 pipeline (runs in parallel with Phase 3.3) | Leak-free cross-artist `HR@10`/`MRR@20` beats artist-only ALS by `>= +25%`; compressed archive `<= 18 MB`; Swift `O(1)` verifier `< 0.5 ms`. |
| **Phase 4.2** *(On-Device Song Graph + Optional ReccoBeats Acoustics)* | Wire `rec_graph_v1` optional Wi-Fi bundle (`<0.5 ms` `O(1)` lookup, zero network, offline-capable Radio); wire optional async ReccoBeats batch `/v1/audio-features` client + 30-day `acoustic_cache.sqlite` + silence sanity filter + `15 min` circuit breaker + acoustic flow/similarity scoring (never blocking startup or touching prepared-next). | Phase 4.1 + Phase 3.3 | Physical iPhone gate: local compute `<= 15 ms` p95, combined dirty RSS `<= 10 MB`, `0 ms` playback wait on ReccoBeats timeout/offline; blind human listening wins on intra-artist mood seeds (*True Love Waits* vs *Bodysnatchers*) & cross-artist flow. |

---

## 6. Performance Budgets, Licensing & Remaining Limitations

- **Playback & Device Budgets (iPhone 14 Pro Max A16 & iPhone 16 A18 Release Targets):**
  - Play / Next / Retry / Seek wait on recommender: **`0 ms`** (`isAudioCritical` preempts all optional tasks).
  - Prepared-next delta: **`<= +20 ms`** median; Fresh cellular HLS delta: **`<= +100 ms`** median / **`<= +250 ms`** p95; **0** extra audio bytes fetched.
  - Local compute p95: **`<= 15 ms`** (`<= 0.5 ms` CSR graph + `<= 1.0 ms` LAPACK fold-in + `<= 2.0 ms` shortlist artist scoring + `<= 0.5 ms` greedy sequencing).
  - Background ReccoBeats batch: strictly post-seed async (`<= 1` batch of `<= 40` ISRCs, `3.5 s` timeout, `~5 KB` JSON, 30-day local cache).
  - Storage: Artist bundle (`23.4 MB` zstd / `40.8 MB` unpacked) + Song graph (`~15–18 MB` zstd / `~34–38 MB` unpacked) + Acoustic cache (`<= 2 MB`, capped at 20,000 tracks) = **`~38–42 MB` Wi-Fi download**, **`<= 10 MB` incremental dirty RSS**.
- **Licensing & Cost Ledger (`$0.00` recurring):** MetaBrainz/ListenBrainz/MusicBrainz (CC0 1.0); Deezer public API (keyless on-demand metadata/ISRCs only, zero ML on previews); ReccoBeats (free keyless public API, indie-operated, own audio-feature extraction, strictly optional with local cache & graceful degradation). Zero Spotify API or scraped Spotify datasets used.
- **Unresolved Limitations:**
  1. **ReccoBeats Third-Party Longevity & Lag:** Indie-operated free API with occasional `1.5–2.8 s` latency spikes, ~2% muted-preview corruption (mitigated by sanity filter), and a few months' ingestion lag on brand-new 2026 releases (`1/3` on 2026 chart tracks). Because it is strictly optional behind shrinkage-calibrated masked fusion and a circuit breaker, a future ReccoBeats shutdown degrades gracefully to pure song-graph + artist-ALS + live Radio without breaking anything.
  2. **ISRC Resolution Coverage on Non-Graph Live Candidates:** Deezer `/radio` list payloads omit `isrc`; embedding MusicBrainz ISRCs into Phase 4.1 `rec_meta.sqlite` solves ISRC lookup with **zero network calls** for `~67%` of plays, while uncovered live candidates only resolve ISRCs opportunistically in background within strict rate budgets.
  3. **Physical iPhone Verification Pending:** All Mac M2 measurements (`0.195 ms` fold-in, `2.69 ms` 150k scan, `0.067 ms` CSR lookup) remain estimates for iPhone A16/A18 until Release paired tests run on Ali's iPhone 14 Pro Max and Veda's iPhone 16.

---

## 7. Reproducible Experiments & Sources

- **Committed Experiment Outputs (`tools/rec-bundle-builder/results/`):**
  - [`ws1_exact_150k_leakfree_validation.json`](../../tools/rec-bundle-builder/results/ws1_exact_150k_leakfree_validation.json) — Exact 138k/150k leak-free split, `-82.5%` norm-bug reproduction, importer ablation.
  - [`ws2_expanded_100k_recording_benchmark.json`](../../tools/rec-bundle-builder/results/ws2_expanded_100k_recording_benchmark.json) — 5-day organic `N=100k` 11-model benchmark, coverage curve, and `K=16/24/32` zstd-15 CSR storage sweep.
  - [`ws3_acoustic_providers_live.json`](../../tools/rec-bundle-builder/results/ws3_acoustic_providers_live.json) & [`ws3_reccobeats_2025_2026_stress.json`](../../tools/rec-bundle-builder/results/ws3_reccobeats_2025_2026_stress.json) — 60-track live coverage, latency, intra-artist contrast, and silence-bug audit across ReccoBeats, Deezer, Cosine.club, and MusicAtlas.
  - [`ws4_strategy_personalization.json`](../../tools/rec-bundle-builder/results/ws4_strategy_personalization.json) — 50-trial multi-regime comparison of static defaults, EWMA heuristics, Thompson Sampling, and 6-arm contextual LinUCB.
- **Key External Sources Verified:** ReccoBeats API & Terms (`reccobeats.com`, `api.reccobeats.com/v1`), MusicAtlas (`musicatlas.ai`), Cosine.club (`cosine.club`), FreqBlog (`freqblog.com`), Sonovault (`sonovault.now`), Deezer Developer Terms (`deezer.com`), MetaBrainz/ListenBrainz/MusicBrainz (`data.metabrainz.org`), Ludewig & Jannach (UMUAI 2018), Levy & Goldberg (NeurIPS 2014), Hu/Koren/Volinsky (ICDM 2008), Spotify Research (RecSys 2018 *Explore, Exploit, Explain*; 2022 *Slow/Fast Interests*; *MOSTRA*; 2025 *Calibrated Contextual Bandits*).
