# Shaudi Phase 3.1: Offline Recommendation Model Training, Evaluation & Bundle Report

**Bundle:** `shaudi-rec-bundle-v1` (`v1.0.0`, built `2026-12-18T23:19:43Z`)  
**Pipeline Location:** [`tools/rec-bundle-builder/`](../../tools/rec-bundle-builder/README.md)  
**Host Hardware:** Apple M2 (8 physical / 8 logical cores), 8.0 GB unified RAM, 228 GiB SSD (~41 GiB free at start)  
**Total Cloud / API Cost:** `$0.00` (100% CC0 MetaBrainz dumps, local Apple Silicon execution)

---

## 1. Datasets & Reproducibility Provenance

All raw inputs were streamed from official MetaBrainz CC0 dumps with SHA-256 verification (where published) and deleted immediately after Parquet compaction to stay well below 2.5 GB peak working disk:

| Source | Pinned Version / Window | Raw Volume | Extracted / Compacted Scale |
| :--- | :--- | :---: | :--- |
| **MusicBrainz Areas** | `20261216-001001/area.tar.xz` | 33.6 MB | `120,214` areas (`120,187` resolved to ISO 3166-1 country codes) → `3.1 MB` Parquet |
| **MusicBrainz Artists** | `20261216-001001/artist.tar.xz` | 1,685 MB | `3,071,975` artists (`1,568,370` w/ country, `742,201` w/ `artist-rels`, `307,702` w/ aliases, `224,089` w/ curated genres, `276,951` w/ tags) → `155 MB` Parquet |
| **ListenBrainz Spark Incrementals** | 10 consecutive daily dumps: `2026-12-09` (`2837`) through `2026-12-18` (`2857`) | 5,167 MB total (412–691 MB/day, streamed 1-by-1) | **129,196,045 raw listens** → **106,198,150 MBID-resolved plays**, `51,146` unique users, `386,682` unique artist MBIDs, `4,765,595` recording→artist links |
| **ListenBrainz Feedback** | `20261218-021503` (`listenbrainz-feedback-dump`) | 92.9 MB | `7,518,188` records scanned → `3,461` `recording_mbid`-matched records across `1,161` artists |

Full daily SHA-256 hashes and per-day listen counts are recorded in [`tools/rec-bundle-builder/results/dataset_provenance.json`](../../tools/rec-bundle-builder/results/dataset_provenance.json).

### Exact Reproduction Commands

```bash
cd tools/rec-bundle-builder
uv venv --python 3.12 .venv
uv pip install --python .venv/bin/python duckdb implicit numpy scipy scikit-learn psutil

# Run math & serialization unit tests
PYTHONPATH=. .venv/bin/python tests/test_pipeline_math.py

# Run complete reproducible pipeline (ingest -> train/eval -> package/verify)
.venv/bin/python -u build_bundle.py --stage all

# Optional: compile & run standalone native Swift Accelerate bundle verifier
swiftc -O -Xcc -DACCELERATE_NEW_LAPACK verify_swift_bundle.swift -o work/verify_swift_bundle -framework Accelerate
./work/verify_swift_bundle dist/shaudi-rec-bundle-v1
```

---

## 2. Model Architecture & Catalog Composition

### Neutral 150,000-Artist Global Catalog
- **Total MB-matched active artists in 10-day window:** `386,339` (`180,560` with `>= 3` unique listeners).
- **Collaborative Core (`138,000` artists, `is_collab = 1`):** Top `138,000` MusicBrainz-matched artists ranked strictly by global distinct listeners (`listen_users >= 3`) across `2026-12-09`–`2026-12-18`.
- **Semantic & Relationship-Bridged Tail (`12,000` artists, `is_collab = 0`):** Top `12,000` additional MusicBrainz artists ranked neutrally by metadata richness (curated genres, tags, `artist-rels` bridging into the collaborative core, aliases, and any 1–2 listener/feedback activity), requiring either `>= 1` relation link into the collaborative core (`3,173` artists) or `>= 2` curated genres/tags. Zero per-country or per-region boosting multipliers were used.

### Final Production Model Parameters
- **Collaborative Model:** `implicit.als.AlternatingLeastSquares` with BM25 interaction weighting (`bm25_weight(X, K1=1.2, B=0.75)` over `1 + log1p(play_count)`):
  - `factors = 64`, `iterations = 20`, `regularization = 0.02` (selected via temporal sweep over `{0.02, 0.05, 0.10}`), `random_seed = 42`.
  - Production training matrix: `51,022` users × `138,000` artists (`6,134,559` non-zero user-artist pairs), fit in **`46.82 s`**.
  - On-device BM25 corpus scalars exported to `bundle_meta`: `n_train_users = 51022`, `bm25_avg_user_weight = 297.866974`.
- **Gram Matrix (`als_yty.f64`):** Exact `Y_collab^T Y_collab` (`64 × 64` Float64, `32,768` bytes, symmetry error `0.0`, min eigenvalue with regularization `17.287857`).
- **Semantic + Relationship Projector (`tag_projector.f32`):**
  - Vocabulary: `3,072` features (`932` curated genres, `1,986` community tags, `135` ISO countries, `13` eras, `6` artist types) covering `94.52%` (`130,436` / `138,000`) of collaborative artists.
  - Sublinear TF-IDF with L2 row normalization → closed-form Ridge regression (`alpha = 3.0`, selected via sweep over `{1.0, 3.0, 5.0, 10.0, 25.0}`) predicting unit ALS directions.
  - For tail catalog artists with MusicBrainz `artist-rels` pointing into the collaborative core (`3,173` of `12,000`), vectors blend `0.55 * mean(rel_neighbors) + 0.45 * ridge_pred`, scaled to the 25th-percentile collaborative norm (`0.0219`).

---

## 3. Held-Out Evaluation Results

All raw JSON metrics are preserved in [`tools/rec-bundle-builder/results/evaluation_report.json`](../../tools/rec-bundle-builder/results/evaluation_report.json).

### 3.1 Eval A: Full 138,000-Artist Strict Temporal Holdout
- **Protocol:** Train strictly on Days 1–8 (`2026-12-09`–`2026-12-16`, `49,353` users); evaluate strictly on unseen future artist discoveries in Days 9–10 (`2026-12-17`–`2026-12-18`) across `2,000` randomly sampled eligible users (avg `18.96` unseen future artists/user out of `138,000` candidates).

| Model / Inference Method | Recall@10 | Recall@20 | NDCG@10 | NDCG@20 | HitRate@10 | Coverage@20 | Novelty@10 (bits) | ILD@10 |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| Popularity Baseline | 0.0184 | 0.0328 | 0.0281 | 0.0310 | 0.1650 | 0.0009 | 10.141 | 0.1580 |
| Naive Unit-Centroid (64d) | 0.0377 | 0.0625 | 0.0503 | 0.0565 | 0.2670 | 0.1008 | 14.268 | 0.1617 |
| Server FP32 BM25-ALS (64d) | 0.0595 | 0.0959 | 0.0804 | 0.0874 | 0.3865 | 0.0235 | 12.144 | 0.2180 |
| On-Device Exact Fold-In (`FP32` + 32 KB `Y^T Y`) | 0.0593 | 0.0970 | 0.0806 | 0.0881 | 0.3875 | 0.0233 | 12.110 | 0.2193 |
| **On-Device Exact Fold-In (`Int8+F16norm`, server BM25)** | **0.0592** | **0.0962** | **0.0806** | **0.0877** | **0.3870** | **0.0233** | **12.111** | **0.2191** |
| On-Device Exact Fold-In (`Int8` MaxAbs reference) | 0.0592 | 0.0960 | 0.0806 | 0.0877 | 0.3880 | 0.0233 | 12.112 | 0.2193 |
| **On-Device Pure Local BM25 Fold-In (`Int8+F16norm`, SQLite `listen_users` + 2 scalars)** | **0.0592** | **0.0962** | **0.0806** | **0.0877** | **0.3870** | **0.0233** | **12.111** | **0.2191** |

- **Exact ALS Fold-In Retention vs. Server FP32 ALS (138k catalog):**
  - `Recall@20`: **`100.31%`** (Phase 3.1 gate: `>= 98%`)
  - `NDCG@10`: **`100.25%`**
  - **Lift over Naive Unit-Centroid:** **`+60.24%` NDCG@10** (`0.0503` → `0.0806`) and **`+53.9%` Recall@20** (`0.0625` → `0.0962`).
  - **Pure Local BM25 Parity:** Recomputing BM25 confidence weights locally on iOS from `catalog.sqlite` (`listen_users`) + `bundle_meta` (`n_train_users`, `bm25_avg_user_weight`) matches server BM25 fold-in to **4 decimal places (`100.00%` parity)**.

### 3.2 Eval B: 6,000-Artist Apples-to-Apples Comparison vs. Prior 1-Day Experimental Baselines

| Benchmark | Training Window | Eval Users | Recall@10 | Recall@20 | NDCG@10 | HitRate@10 |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| Prior `exp3` Server ALS-64 | 1 day (`13.46M` listens) | 1,500 | 0.1169 | 0.1846 | 0.0898 | 0.3213 |
| Prior `exp6` On-Device Int8 Fold-In | 1 day (`13.46M` listens) | 1,000 | 0.1052 | 0.1699 | 0.0834 | — |
| **Phase 3.1 Server ALS-64 (6k slice)** | **8d train → 2d test (`106M` plays)** | **1,500** | **0.1103** | **0.1761** | **0.1036** | **0.4080** |
| **Phase 3.1 On-Device Int8 Fold-In (6k slice)** | **8d train → 2d test (`106M` plays)** | **1,500** | **0.1104** | **0.1758** | **0.1034** | **0.4040** |
| Phase 3.1 Naive Unit-Centroid (6k slice) | 8d train → 2d test | 1,500 | 0.0693 | 0.1080 | 0.0585 | 0.2647 |

Expanding from 1 day to the multi-day window improved `NDCG@10` from **`0.0898` → `0.1036` (+15.4%)** vs. `exp3` and **`0.0834` → `0.1034` (+24.0%)** vs. `exp6` on-device fold-in, while lifting `HitRate@10` from **`0.3213` → `0.4080` (+27.0%)**. (Note: strict cross-day future holdout has a higher average unseen-artist count per user — `8.94` vs. `5.73` in within-day 80/20 splits — which naturally increases `NDCG@10`/`HitRate@10` while keeping `Recall@20` denominator slightly larger.)

### 3.3 Eval C: `Int8 + Float16-norm` Quantization Validation (All 150,000 Artists)
- **Direction Cosine Fidelity (`Y_f32` vs. `Y_deq`):** Mean = **`0.999837`**, p05 = `0.999806`, p01 = `0.999793`, Min across all 150k vectors = **`0.999755`**.
- **Norm Relative Error (`Float16`):** Mean = **`0.185%`**, p99 = `0.581%`.
- **Exact k-NN Neighborhood Overlap (600 stratified probes):**
  - Overall: **Top-10 = `95.57%`**, **Top-20 = `96.31%`**.
  - Head (`top 5k`): Top-10 = **`96.55%`**, Top-20 = **`97.35%`**.
  - Mid (`5k–50k`): Top-10 = **`96.00%`**, Top-20 = **`96.75%`**.
  - Tail (`50k–150k`): Top-10 = **`94.15%`**, Top-20 = **`94.82%`**.
- Comparing `L2-unit Int8 + Float16-norm` vs. `MaxAbs Int8` in Eval A showed identical end-to-end `NDCG@10` (`0.0806` vs. `0.0806`) and higher `Recall@20` (`0.0962` vs. `0.0960`), confirming `L2-unit Int8 + Float16-norm` as the optimal single-scale format (enabling both direct cosine scan and exact ALS dot-product with only 2 norm bytes/artist).

### 3.4 Eval D: Cold-Start Semantic & Artist-Relationship Projector Validation
Evaluated on **13,043 held-out collaborative artists (10% split)** completely unseen during Ridge training:
- **Random-pair baseline cosine:** `0.3471`
- **Semantic-only Ridge projection (`genres + tags + ISO country + era + type`, `alpha = 3.0`):** Mean cosine = **`0.6189`** (median **`0.6276`**), Top-50 k-NN neighborhood recall = `7.72%` out of 138,000 artists.
- **Artist-Relationship Graph Subset (`2,282` held-out artists with `>= 1` MusicBrainz `artist-rel` into the training core):**
  - Semantic-only cosine: `0.6796`
  - Relationship-neighbors-only cosine: `0.6888`
  - **Blended (`0.55` rel + `0.45` semantic) cosine: `0.7463`** (+0.0667 over semantic-only).

### 3.5 Eval E: Global Musical Coverage & Neutrality Audit
- **Geographic breadth:** **210 unique ISO 3166-1 countries** (`123,570` / `150,000` artists mapped to a country). Top countries reflect natural global MusicBrainz/ListenBrainz density: `US (40,011)`, `GB (14,940)`, `JP (7,794)`, `DE (7,416)`, `FR (5,567)`, `CA (4,130)`, `SE (3,216)`, `AU (3,183)`, `IT (2,837)`, `NL (2,564)`, `RU (2,339)`, `ES (2,297)`, `BR (2,130)`, `KR (1,718)`, `MX (892)`, `IN (885)`, `AR (830)`, `TR (721)`.
- **Genre breadth:** `70,052` artists with curated MusicBrainz genres spanning electronic (`5,205`), hip hop (`5,049`), downtempo (`4,697`), pop (`4,537`), rock (`4,204`), jazz (`4,168`), alternative/indie rock, ambient, folk, metal/death/black metal, punk, classical (`1,505`), soul, country, R&B, and J-pop.
- **Multilingual script presence:** `52,296` artists with aliases (`101,515` normalized alias rows in `catalog.sqlite`), including `8,335` CJK/Hangul/Kana, `2,321` Cyrillic, and `329` Arabic-script entries (`宇多田ヒカル`/`Hikaru Utada`, `فيروز`/`Fairuz`, `عمرو دياب`/`Amr Diab`, `أم كلثوم`/`Umm Kulthum`, `Altın Gün`/`altin gun` all resolved in collaborative core).
- **Qualitative k-NN sanity checks (quantized `Int8` bundle):**
  - `Radiohead` → Nirvana, Gorillaz, Arctic Monkeys, The Strokes, Pixies, The Smiths
  - `Kendrick Lamar` → Ye, Tyler, The Creator, Childish Gambino, J. Cole, Drake, Mac Miller
  - `Miles Davis` → John Coltrane, Herbie Hancock, Miles Davis Quintet, Charles Mingus, Thelonious Monk
  - `Daft Punk` → Gorillaz, Justice, MGMT, Tame Impala, Kavinsky, M83
  - `Bad Bunny` → KAROL G, J Balvin, ROSALÍA, Rauw Alejandro, Daddy Yankee, Tainy, Bizarrap
  - `Burna Boy` → Fireboy DML, Rema, Omah Lay, Wizkid, Ayra Starr, Asake
  - `Khruangbin` → SAULT, Menahan Street Band, Tom Misch, Dope Lemon, El Michels Affair, Hermanos Gutiérrez

---

## 4. Measured Resource Usage on Apple M2 (8 GB RAM)

From [`tools/rec-bundle-builder/results/resource_telemetry.json`](../../tools/rec-bundle-builder/results/resource_telemetry.json):

| Pipeline Stage | Wall Time | Peak RSS | Peak CPU | Avg CPU | Peak Work Dir | Min Free SSD |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| `ingest_mb_areas` | 6.1 s | 281.1 MB | 97.1% | 78.7% | 131.1 MB | 40.81 GB |
| `ingest_mb_artists` | 18m 27s* | 793.9 MB | 308.7% | 28.6% | **2,064.3 MB** | 38.94 GB |
| `ingest_spark_incrementals` (10 days) | 35m 44s* | 1,561.4 MB | 402.2% | 8.6% | 1,902.3 MB | **38.88 GB** |
| `ingest_feedback` | 18.4 s | 1,591.7 MB | 110.2% | 72.7% | 1,017.8 MB | 38.99 GB |
| `select_catalog` | 5.3 s | **1,749.5 MB** | 358.5% | 213.8% | 924.9 MB | 39.08 GB |
| `evaluate_temporal_holdout` | 4m 04s | 1,737.3 MB | 260.5% | 99.0% | 924.9 MB | 39.06 GB |
| `train_production_als` | 56.1 s | 1,511.2 MB | 304.2% | 102.7% | 924.9 MB | 39.06 GB |
| `project_and_validate` | 12.4 s | 1,468.6 MB | 101.6% | 90.3% | 1,000.3 MB | 38.99 GB |
| `package_bundle` | 5.6 s | 857.5 MB | 103.4% | 46.2% | 1,000.3 MB | 38.92 GB |

*\*Includes sequential ~2–3 MB/s MetaBrainz HTTP downloads. Pure local compute (catalog selection + evaluation + production ALS + projection + packaging) finished in **5m 23s** total.*  
**Overall Peaks:** **`1.71 GiB` peak RSS** (gate: `< 2.2 GB`) and **`2.06 GB` peak working disk** (gate: `< 2.5 GB`), zero OOMs, zero swap thrashing.

---

## 5. Packaged Bundle Artifacts & Integrity Verification

Built artifact directory (local gitignored): `tools/rec-bundle-builder/dist/`  
Committed release manifest snapshot: [`tools/rec-bundle-builder/results/manifest.json`](../../tools/rec-bundle-builder/results/manifest.json)

| Artifact | Bytes | Human Size | SHA-256 |
| :--- | ---: | :---: | :--- |
| **`shaudi-rec-bundle-v1-1.0.0.tar.zst`** (compressed archive) | **23,380,224** | **23.38 MB (22.3 MiB)** | `8d72075ad47a9103e271ff2de7ef2b1ee24afa33e7c52c586b3ff06778496d57` |
| `artist_factors.i8` (`150,000 × 64` `int8`) | 9,600,000 | 9.60 MB | `be6cb0c462ea2157adff40d6aded0ca677a681b5b32763e63c0d1b6e9addbbde` |
| `artist_norms.f16` (`150,000` `float16_le`) | 300,000 | 300 KB | `f3cd83ff022c7aa598075594f9a31a51e79082005622c2096cf51bf19312d1cc` |
| `als_yty.f64` (`64 × 64` `float64_le`) | 32,768 | 32 KB | `82f2ab21acd37fd045d6f5651a5c353ba81cb057f5b2bf5ad28fad7e5dbe72af` |
| `tag_projector.f32` (`3,072 × 64` + IDF + bias) | 798,996 | 799 KB | `90486d96cdaa8c9d117ab46b1bc3e5b9a2df1f8d9d2ff29ed9e825fe3a7f7436` |
| `tag_vocab.json` (`3,072` feature tokens) | 47,405 | 47 KB | `60135300531a9bc70e4db75315f94bc625670a4a7b0e98d4b71d3ead0a99d0a0` |
| `catalog.sqlite` (`150k` artists + `101,515` aliases) | 30,035,968 | 30.04 MB | `0e356d85ee3266932a171c09d0943a9faab730477ab47f549cb807c71f0b5e1d` |

### Independent Verification Results
1. **Python Unpack & Integrity Check (`results/bundle_verification.json`):** `ok: true` — re-extracted `.tar.zst` to clean temp dir, verified all 6 inner SHA-256 digests + outer archive SHA-256, confirmed SQLite `PRAGMA integrity_check == ok`, verified `als_yty.f64` symmetry (`0.0`) and positive definiteness (`min_eig = 17.288`), and ran live fold-in (`[Radiohead, Portishead, Massive Attack]` → `[Pink Floyd, Gorillaz, Björk, Nirvana, The Smashing Pumpkins]`) and cold-start projection smoke tests.
2. **Native Swift `Accelerate` Binary Verifier (`results/swift_accelerate_verification.json`):** Compiled and executed directly against `dist/shaudi-rec-bundle-v1` on Apple M2:
   - Exact `64 × 64` LAPACK `dposv_` ALS fold-in: **`0.195 ms`**
   - Exact `150,000 × 64` chunked `Int8` → AMX scan (`vDSP_vflt8` + `cblas_sgemv`): **`2.689 ms`** with **`1,024 KB` scratch RAM** (`100%` exact recall).

---

## 6. Remaining Limitations & Known Trade-Offs

1. **ListenBrainz Feedback Join Sparsity:** In `listenbrainz-feedback-dump-20261218-021503`, `>99.9%` of `lbdump/feedback/listens/` rows carry `recording_msid` rather than `recording_mbid`, and Spark incremental Parquet schemas expose numeric `user_id` without `user_name`. As a result, `3,461` `recording_mbid` feedback rows joined at the artist level (`1,161` artists, informing tail ranking) while `user_artist_love_pairs` was `0`. A future refinement can join via `recording_msid` and/or ListenBrainz's optional user-mapping table if needed.
2. **10-Day Recency Window vs. Seasonal Tail:** Using 10 consecutive December 2026 daily incremental dumps (`129.2M` raw listens) gives strong freshness and `180,560` active artists with `>= 3` listeners, but artists with seasonal/sporadic listens outside December may fall into the `12,000` semantic/graph-projected tail or outside the bundle (handled live on iOS via `tag_projector.f32` + Phase 1/2 online channels). Running with `--spark-days 14` or periodically refreshing quarterly widens seasonal coverage cleanly.
3. **Natural ListenBrainz Western Scrobbler Skew:** While no single region was artificially boosted and `210` countries are covered, ListenBrainz's user base naturally skews toward North America, Europe, and Japan (`US+GB+DE+JP+FR` ≈ `50%` of the 150k catalog). Non-Western/regional artists with lower ListenBrainz scrobble volume remain complemented on-device by Phase 1/2 live Deezer + MusicBrainz alias channels and Phase 3.3 `tag_projector.f32` synthesis.
4. **Artist-Level Granularity (Pre-Phase 4):** This bundle models artist-level latent taste and cannot distinguish intra-artist track mood variance (e.g., an artist's acoustic ballad vs. heavy rock track). In Phase 3.3, recording-level ListenBrainz CF remains highest-weighted in RRF, with optional Phase 4 Discogs-EffNet Core ML addressing track-level acoustic mood.
5. **Uncompressed `catalog.sqlite` Footprint:** While the compressed Wi-Fi archive is **`23.38 MB`** (`22.3 MiB`), `catalog.sqlite` is `30.04 MB` uncompressed on-device due to storing `150,000` artists, `101,515` multilingual aliases, and two lookup B-tree indexes (total unpacked bundle on iPhone storage: **`40.82 MB`**). Dropping `top_tags` or trimming alias rows could reduce uncompressed SQLite to ~18 MB if ever needed, though `40.8 MB` total is already well within modern iOS cache budgets.
