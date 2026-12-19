# Phase 4.1 Recording Relationship Graph — Training, Evaluation & Packaging Report

**Date:** 2026-12-19  
**Worktree / Branch:** `Shaudi-recsys-training` (`phase-3.1/recommendation-model-pipeline`)  
**Scope:** Production offline training, strict `listened_at` temporal evaluation (`200,000` vs. `300,000` recordings), and iOS app-bundle `.tar.xz` packaging of the fused sparse recording relationship graph (`BM25-ItemKNN + Session NPMI`), preserving the validated Phase 3.1 150,000-artist ALS bundle untouched.

---

## 1. Executive Decision & Winning Configuration

**Selected Production Configuration:**

| Parameter | Winning Value | Evidence / Rationale |
| :--- | :---: | :--- |
| **Catalog Size (`N`)** | **`200,000` recordings** (`25,361` unique artists) | Outperforms `300,000` on **all unfiltered end-to-end cross-artist discovery and user discovery metrics** while cutting `.tar.xz` bundle size by **33%** (`25.98 MB` vs. `38.88 MB` in eval; `26.15 MiB` / `27.42 MB` final full-window bundle). |
| **Neighbors per Recording (`K`)** | **`24`** | Best accuracy/coverage/storage Pareto point. `K=16` drops cross-artist `e2e HR@20` by `-7.8%` and catalog coverage by `-19.0%`; `K=32` inflates CSR bytes `+27%` for `+0.0004` `e2e HR@20` while degrading `e2e MRR@20` and user discovery `NDCG@10`. |
| **Same-Artist Cap (`max_same_artist`)** | **`<= 4`** (`>= 20` cross-artist slots) | Breaks the album-order trap: drops `same_artist_ratio@10` from `64.9%` to `28.6%`, lifts `unique_artists_ratio@10` `+81%` (`0.392 -> 0.710`), lifts `ILD@10` `+121%` (`0.127 -> 0.280`), and **improves** cross-artist `e2e HR@20` (`0.0218 -> 0.0230`) and cross-artist catalog coverage (`+32.8%`). |
| **Per-Neighbor-Artist Cap (`max_per_other_artist`)** | **`2`** | Guarantees broad artist fan-out (`>= 10` distinct neighboring artists per seed), raising single-seed Radio `unique_artists_ratio@10` to **`0.870`** (+5.1 pp), cross-artist `ILD@10` to **`0.343`** (+5.4%), and user discovery `e2e NDCG@10` (`0.0371` vs. `0.0366`). |
| **Static Popularity Debias (`pop_debias_gamma`)** | **`0.0`** | BM25 IDF + Session NPMI already keep `head1pct_share@10` low (`10.7%–11.8%`). Static `gamma=0.15` cuts cross-artist `e2e HR@20` by `-14.8%` and `e2e MRR@20` by `-18.8%`; storing `listen_users` in SQLite enables dynamic per-station novelty control at runtime instead. |
| **Fusion Formula** | **RRF (`1.2 / (15 + r_bm25) + 1.0 / (15 + r_npmi)`)** | Raw candidate pool `K_raw = 64` from BM25-ItemKNN (`K1=1.2, B=0.75`, sublinear `1 + log1p(plays)`) + 30-min Session NPMI (`±3` window, `1/|d|` decay, min co-occ `1.5`, confidence shrinkage `c/(c+3)`). |

**Why `200,000` Beat `300,000`:**
Adding recordings ranked `200,001–300,000` raised raw future play coverage by `+5.89 pp` (`63.50% -> 69.39%`), but those tail tracks had only `4–5` unique training listeners (`9` plays minimum). In sparse ItemKNN + Session NPMI, thin tail items create noisy co-occurrence collisions that **diluted cross-artist neighbors even on the core top-200k songs** (`shared200k cross-artist HR@20` fell `-11.4%`, from `0.0481` to `0.0426`, and `shared200k MRR@20` fell `-17.5%`). As a result, `200k` beat `300k` even on **unfiltered end-to-end** cross-artist next-song, single-seed Radio, and user discovery (where out-of-catalog misses count as `0`), while saving **12.9 MB** of app-bundle `.tar.xz` download and **28.6 MB** of unpacked on-device storage. Long-tail tracks outside the top 200,000 recordings remain covered by the preserved Phase 3.1 **150,000-artist ALS model** (`99.98%` of graph recordings link directly to an active Phase 3.1 `artist_row_id`) plus existing live fallbacks.

---

## 2. Dataset & Zero-Leakage Temporal Evaluation Protocol

- **Source:** 15 consecutive non-empty daily ListenBrainz Spark incremental dumps (`2026-12-05` through `2026-12-19`, CC0 / MetaBrainz, `$0` cost; exact SHA-256 hashes recorded in `tools/rec-bundle-builder/results/rec_graph_provenance.json`).
- **Organic Real-Time Hygiene Filter:** `epoch(created) - epoch(listened_at) BETWEEN -3600 AND 172800` (strips historical backfilled imports, which accounted for `80%–95%` of raw Spark rows), valid 36-char recording and primary artist MBIDs, deduplicated `(user_id, rec_mbid, ts)`, consecutive `A -> A` repeats collapsed, and burst/bot users removed (`10 <= total_plays <= 4500`, `max_day_plays <= 400`).
- **Clean 15-Day Organic Pool:** **`15,641,817`** organic listens (`14,607,304` after consecutive-repeat collapse), **`48,534`** active users, **`2,374,202`** distinct recordings, **`237,852`** distinct artists (`listened_at` span `17.02` days).
- **Strict Temporal Split (`rec_graph_200k_vs_300k_eval.json`):**
  - Global UTC cutoff `T_SPLIT = 1797382025` (first `14.02` days strictly `ts < T_SPLIT` for train; final `3.0` days strictly `ts >= T_SPLIT` for held-out test).
  - Catalog selection (`200k` vs. `300k`), BM25-ItemKNN, Session NPMI, and popularity priors used **exclusively `ts < T_SPLIT`**.
  - Unified catalog-agnostic evaluation pool built from all `38,360` active test users (`2,704,107` future events): `5,000` all-track next-song transitions, `5,000` strictly cross-artist next-song transitions (unseen in train), and `2,500` users for unseen future song discovery.

---

## 3. Measured 200,000 vs. 300,000 Comparison

### 3.1 Future Test Play Coverage Curve (`ts >= T_SPLIT`)

| Catalog Cap (`N`) | Min Unique Train Users | Future 3-Day Play Coverage |
| :---: | :---: | :---: |
| `100,000` | `12` | `53.77%` |
| `150,000` | `8` | `59.43%` |
| **`200,000` (Selected)** | **`6`** (`8` on full 15d prod) | **`63.50%`** |
| `250,000` | `5` | `66.84%` |
| `300,000` | `4` | `69.39%` |

### 3.2 Head-to-Head Accuracy, Cross-Artist Discovery & Storage (`K=24, max_same_artist=4, max_per_other_artist=2, gamma=0.0`)

| Metric | **200k (Winner)** | **300k** | Delta (`200k` vs. `300k`) |
| :--- | :---: | :---: | :---: |
| **End-to-End Cross-Artist Next-Song `HR@10`** | **`0.0168`** | `0.0142` | **+18.3%** |
| **End-to-End Cross-Artist Next-Song `HR@20`** | **`0.0230`** | `0.0210` | **+9.5%** |
| **End-to-End Cross-Artist Next-Song `MRR@20`** | **`0.0085`** | `0.0072` | **+18.1%** |
| **Single-Seed Radio Cross-Artist `E2E HR@10`** | **`0.0160`** | `0.0136` | **+17.6%** |
| **Single-Seed Radio Cross-Artist `E2E HR@20`** | **`0.0192`** | `0.0176` | **+9.1%** |
| **Single-Seed Radio Cross-Artist `E2E MRR@20`** | **`0.0075`** | `0.0063` | **+19.0%** |
| **In-Catalog Cross-Artist `HR@20`** | **`0.0481`** | `0.0387` | **+24.3%** |
| **Shared-200k Intersection Cross-Artist `HR@20`** | **`0.0481`** | `0.0426` | **+12.9%** (proves 300k dilutes core) |
| **End-to-End User Song Discovery `Recall@10`** | **`0.0168`** | `0.0157` | **+7.0%** |
| **End-to-End User Song Discovery `NDCG@10`** | **`0.0371`** | `0.0355` | **+4.5%** |
| **End-to-End All-Track Next-Song `HR@20`** | `0.1188` | **`0.1260`** | `-5.7%` (same-artist tail) |
| **Cross-Artist `Unique Artists Ratio@10`** | `0.8387` | `0.8415` | Equivalent |
| **Single-Seed Radio `Unique Artists Ratio@10`** | **`0.8702`** | `0.8697` | Equivalent |
| **Cross-Artist `Head-1% Popularity Share@10`** | **`0.1183`** | `0.1232` | **-4.0% less head bias** |
| **Cross-Artist `Catalog Coverage@20`** | **`21.28%`** (`42,559` recs) | `16.50%` (`49,511` recs) | **+4.78 pp utilization** |
| **Phase 3.1 Artist Bundle Linkage** | **`99.98%`** | `99.94%` | +0.04 pp |
| **Uncompressed Bundle (`csr + sqlite`)** | **`56.85 MiB`** (`59.61 MB`) | `85.49 MiB` (`89.64 MB`) | **-33.5% smaller** |
| **iOS App-Bundle `.tar.xz` Archive** | **`25.98 MiB`** (`27.24 MB`) | `38.88 MiB` (`40.77 MB`) | **-33.2% smaller** |

### 3.3 Ablations on `200,000` Recordings (`K`, Cross-Artist Balancing, Popularity Debiasing)

| Variant (`N=200k`) | `E2E XArt HR@20` | `E2E XArt MRR@20` | `E2E Disc NDCG@10` | `All UniqArt@10` | `All SameArt@10` | `All ILD@10` | `XArt Head1%@10` | `XArt Cov@20` | `CSR Raw MB` |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`K24_bal_perArt2_g0` (Selected)** | **`0.0230`** | **`0.0085`** | **`0.0371`** | **`0.710`** | **`0.286`** | **`0.280`** | **`0.118`** | **`21.28%`** | **`24.63`** |
| `K24_bal_perArtNone_g0` | `0.0246` | `0.0088` | `0.0366` | `0.681` | `0.285` | `0.270` | `0.120` | `21.21%` | `24.63` |
| `K24_bal_perArt2_g015` | `0.0196` | `0.0069` | `0.0323` | `0.710` | `0.291` | `0.297` | `0.070` | `22.41%` | `24.63` |
| `K24_unconstrained` (Album Trap) | `0.0218` | `0.0087` | `0.0444` | `0.392` | `0.649` | `0.127` | `0.121` | `16.03%` | `26.40` |
| `K16_bal_perArt2_g0` | `0.0212` | `0.0083` | `0.0375` | `0.713` | `0.287` | `0.280` | `0.119` | `17.23%` | `17.61` |
| `K32_bal_perArt2_g0` | `0.0234` | `0.0084` | `0.0367` | `0.705` | `0.286` | `0.278` | `0.119` | `21.69%` | `31.27` |

---

## 4. Production Full-Window Build & Verification Results

Trained on the full 15-day clean organic pool (`48,060` users, `5,666,716` non-zero interactions, `893,376` listening sessions, `min_unique_users = 8` at rank `#200,000`, `63.53%` total play coverage):

- **Artifact Directory:** `tools/rec-bundle-builder/dist/shaudi-rec-graph-v1/` (gitignored)
- **iOS Archive:** `tools/rec-bundle-builder/dist/shaudi-rec-graph-v1-1.0.0.tar.xz`
  - **Archive Size:** **`27,419,984` bytes** (`26.15 MiB` / `27.42 MB`), compression ratio `2.17x` (`LZMA2 dict=8MB extreme=True`, Apple `Compression` compatible)
  - **Archive SHA-256:** `2a0a03c311c1df92e8e09ab2dcd23afdcd4b80e481f370406924dad318c52ec9`
- **Release Manifest:** `tools/rec-bundle-builder/dist/rec-graph-manifest.json` (committed copy in `tools/rec-bundle-builder/results/rec_graph_manifest.json`)
- **Unpacked Payload (`59,366,702` bytes / `56.62 MiB` total):**
  - `rec_graph.csr`: `24,411,438` bytes (`23.28 MiB`), SHA-256 `2283b2236347b5773bf9e2f2e67c651ecf3bd56a185e12fbe0142d45028b7c58`
  - `rec_catalog.sqlite`: `34,955,264` bytes (`33.34 MiB`), SHA-256 `1af655d6fdea69934ca29039284e82bc9e46e3ee8309ee4bfbde61615cef669d`
- **Graph Structure:** `200,000` recordings, `4,402,282` edges, `0.0%` zero-degree nodes, mean degree `22.01` (`median = 24`, `84.28%` full `K=24`), mean `18.66` cross-artist + `3.35` same-artist edges per track, **`99.98%`** linked directly to Phase 3.1 `artist_row_id`.
- **Preserved Phase 3.1 Artist Bundle:** Verified bit-for-bit untouched (`shaudi-rec-bundle-v1-1.0.0.tar.zst` SHA-256 `8d72075ad47a9103e271ff2de7ef2b1ee24afa33e7c52c586b3ff06778496d57`). Combined iOS app-bundle model footprint: `18.06 MiB` (artist ALS `.tar.xz`) + `26.15 MiB` (recording graph `.tar.xz`) = **`44.21 MiB`** total with zero external downloads.

### 4.1 Native Swift Verification & Measured vs. Estimated Device Performance

Verified via compiled Swift CLI (`verify_swift_rec_graph.swift` using Apple `Compression` `COMPRESSION_LZMA`, `CryptoKit` SHA-256, `SQLite3`, and `Data(contentsOf:options:.alwaysMapped)`):

| Operation | Measured on M2 Mac (8 GB) | Conservative iPhone Estimate (A15–A18) | Budget Target |
| :--- | :---: | :---: | :---: |
| Archive SHA-256 + `COMPRESSION_LZMA` decompress + strict `ustar` unpack (one-time background install) | `1,193.5 ms` (`26.2 + 1,153.4 + 13.9 ms`) | `1.5–3.0 s` (background idle, ~`10 MB` decode RAM via 8 MB LZMA2 dict) | Non-blocking, idle-gated |
| `O(1)` mmap CSR neighbor expansion (`10,000` random seeds) | **`0.58 µs` p50** / **`1.96 µs` p99** | **`2–15 µs`** (warm) / **`0.05–0.25 ms`** (cold flash page) | `< 1.0 ms` |
| SQLite `mbid` lookup (`1,000` seeds) | **`2.50 µs` p50** / **`4.13 µs` p99** | **`10–40 µs`** (warm) / **`0.1–0.3 ms`** (cold) | `< 1.0 ms` |
| SQLite `(norm_artist, norm_title)` lookup (`1,000` seeds) | **`7.71 µs` p50** / **`13.71 µs` p99** | **`20–80 µs`** (warm) / **`0.1–0.4 ms`** (cold) | `< 1.0 ms` |
| **Full End-to-End** (`(artist, title)` -> `O(1)` CSR -> 12 hydrated cross-artist tracks) | **`38.25 µs` p50** / **`57.75 µs` p99** | **`0.15–0.8 ms`** (warm) / **`1–3 ms`** (cold flash) | `< 5.0 ms` off-main |

### 4.2 Offline Training Host Telemetry (M2 Mac, 8 GB Unified RAM)

All training, evaluation, and packaging completed cleanly on the M2 Mac (Windows machine was not required):

| Pipeline Stage | Wall Time | Peak RSS | Peak Working Disk | Min Free SSD |
| :--- | :---: | :---: | :---: | :---: |
| `rec_graph_ingest` (15 daily Spark dumps) | `58m 13s` (network-bound ~2.9 MB/s) | `1,727 MB` | `2.14 GB` (`693 MB` end) | `34.54 GB` |
| `rec_graph_eval_200k_vs_300k` (12 variants + size tests) | `9m 45s` | `2,007 MB` | `5.42 GB` (`693 MB` end) | `30.77 GB` |
| `rec_graph_train_prod` (full 15d `200k`) | `2m 59s` | `1,713 MB` | `6.17 GB` (`693 MB` end) | `31.46 GB` |
| `rec_graph_package` (SQLite + 8 MB-dict `.tar.xz`) | `25.7 s` | `994 MB` | `200 MB` (`144 MB` end) | `37.72 GB` |

### 4.3 Qualitative Multi-Genre Spot-Checks (`rec_graph_verification.json`)

All `10 / 10` cross-genre probes resolved cleanly with coherent cross-artist discovery neighbors:
- **Radiohead — *Creep*** -> Cigarettes After Sex (*Cry*), Pixies (*Where Is My Mind?*), Nirvana (*Smells Like Teen Spirit*), ROAR (*I Can't Handle Change*).
- **Daft Punk — *Around the World*** -> Modjo (*Lady (Hear Me Tonight)*, *Chillin'*), JMSN (*Soft Spot*), Stardust (*Music Sounds Better With You*).
- **Kendrick Lamar — *HUMBLE.*** -> Travis Scott (*SICKO MODE*, *goosebumps*), Baby Keem & Kendrick Lamar (*family ties*), J. Cole (*No Role Modelz*).
- **Miles Davis — *So What*** -> Cannonball Adderley (*Autumn Leaves*), John Coltrane (*Giant Steps*), Charles Mingus (*Better Git It in Your Soul*).
- **Billie Eilish — *BIRDS OF A FEATHER* (2024)** -> Olivia Dean (*So Easy*), Ariana Grande (*we can't be friends*), Taylor Swift (*The Fate of Ophelia*), SZA (*Kill Bill*).
- **Bad Bunny — *DtMF* (2025)** -> J Balvin & Bad Bunny (*LA CANCIÓN*), Rauw Alejandro (*Qué pasaría…*), Grupo Frontera & Bad Bunny (*un x100to*), KAROL G (*Si antes te hubiera conocido*).
- **Fairuz — *Konna Netlaka*** -> Dorsaf Hamdani (*Al bint el chalabeya*), Georgette Sayegh (*'Yay Yay! Ya Nassini*), Sibel Can (*Bize Has*).
- **Tame Impala — *The Less I Know the Better*** -> Empire of the Sun (*We Are the People*), The Rare Occasions (*Notion*), Justice & Tame Impala (*Neverender*), TV Girl (*Lovers Rock*).

---

## 5. Remaining Limitations & Runtime Guardrails

1. **Long-Tail Coverage Beyond Top 200k Recordings (`~36.5%` of plays):** Brand-new releases (< 2 weeks old) and niche recordings below 8 ListenBrainz listeners are absent from `rec_catalog.sqlite`. iOS must gracefully fall back to the Phase 3.1 150,000-artist ALS bundle (`RecommendationLatentModel`) and live providers whenever a seed recording is not in `rec_catalog.sqlite`.
2. **Duplicate Recording MBIDs (Remasters / Single vs. Album Editions):** MusicBrainz assigns distinct `recording_mbid`s to album, single, and remaster variants of the same song (observed e.g. with Fairuz's *Wahdon*). iOS should deduplicate expanded candidates by `(norm_artist, norm_title)` at runtime.
3. **Co-Credit / Ensemble Artist MBIDs:** `same_artist_mask` evaluates strict primary `artist_mbid` equality (`artist_credit_mbids[1]`). Ensemble or feature credits (e.g., `"Miles Davis Quintet"` vs. `"Miles Davis"`, or `"Justice & Tame Impala"` vs. `"Tame Impala"`) have distinct primary MBIDs and appear as `same_artist = false`. When strict cross-artist Radio filtering is enabled, iOS can optionally also filter candidates whose normalized artist name contains the seed artist's normalized name.
4. **Same-Artist Edges Carry Higher Raw Weights Than Cross-Artist Edges:** Because album co-listening produces higher BM25/NPMI ranks than cross-artist transitions, same-artist neighbors (up to 4 slots per seed) typically hold weights `200–255` while cross-artist neighbors hold `70–160`. Radio should filter via `same_artist_mask` (zero SQLite cost) or downweight same-artist edges according to the user's Discovery/Variety control.
5. **15-Day Snapshot Window & ListenBrainz Demographics:** Trained on December 5–19, 2026 organic ListenBrainz listens. Refreshing the bundle periodically via `build_rec_graph.py` keeps recent releases current; ListenBrainz skews slightly toward album-oriented/indie/pop/rock/hip-hop/electronic listeners relative to regional non-Western streaming charts.
6. **App Bundle Size Budget:** Shipping both `shaudi-rec-bundle-v1-1.0.0.tar.xz` (`18.06 MiB`) and `shaudi-rec-graph-v1-1.0.0.tar.xz` (`26.15 MiB`) inside the iOS app bundle totals `44.21 MiB` compressed (`~96 MiB` unpacked in Application Support). Both use an `8 MB` LZMA2 dictionary (for the recording graph) so background decompression stays well within iOS memory limits.
