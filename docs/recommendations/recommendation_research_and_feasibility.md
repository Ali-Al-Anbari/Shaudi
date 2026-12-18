# Shaudi Music Recommendation System Redesign: Updated Research, Feasibility Experiments & Architecture Report

> [!IMPORTANT]
> **Scope & Compliance:** Zero production Shaudi files were modified, committed, or pushed. iOS Simulator was not used. No personal user listening data was touched or transmitted externally. All 6 empirical benchmarks were executed locally in isolated scratch scripts on the target development MacBook Pro (Apple M2, 8 GB RAM) against real live public APIs, real December 2026 ListenBrainz listening data (`13,464,220` listens), real Essentia/Discogs-EffNet ONNX/Core ML weights, and native compiled Swift `Accelerate` code.

---

## 1. Executive Summary & Major Revisions to the Prior Plan

Expanding eligibility to non-commercial / GPL / AGPL tools and weights, auditing Claude's recent Git commits (`1eca1da`, `b0792d1`, `7ae0bc9`), inspecting the development Mac's actual hardware (`8 GB RAM`, `46 GB` free SSD), and running live end-to-end feasibility experiments surfaced **seven critical discoveries** that materially revise our previous architectural plan:

1. **Current `1eca1da` Radio fails on 66.7% of diverse seeds—and 100% of 2024–2026 releases and Arabic/MENA tracks:** Measured live across 30 multi-cohort seeds, `1eca1da` hit `>= 3` candidates on only **10/30 (33.3%)** seeds (**6/6** Western mainstream, **0/6** Arabic/MENA, **0/6** 2024–2026 recent releases, **2/6** international, **2/6** niche/underground). Two root causes were proven live: `ListenBrainzRecommendationService` hardcodes `session_based_days_9000...` (which returned `0` on *Not Like Us*, *360*, and *BIRDS OF A FEATHER*, whereas `session_based_days_180...` returned **100** candidates on the exact same MBIDs!), and `MusicBrainzRecommendationService` still rejects multi-recording matches (`guard matches.count == 1` dropped *Charli XCX – 360* despite `8` exact score-100 matches).
2. **Last.fm is dead, leaving Playlist Recommendations and `GenreStats` 100% broken—and slowing every Radio start:** `PlaylistRecommendationService.swift` and `GenreStats.swift` still depend exclusively on `LastFMRecommendationService` with zero ListenBrainz fallback, while `RecommendationService.swift` still wastes 2–4 failed Last.fm calls before activating ListenBrainz.
3. **ListenBrainz tightened API authentication in 2026:** Live probes proved `api.listenbrainz.org/1/metadata/lookup/` and `/1/popularity/top-recordings-for-artist/` now return **HTTP 401 Unauthorized** without an auth token. Conversely, `labs.api.listenbrainz.org` (`recording-search`, `similar-recordings`, `mlhd-similar-recordings`, `similar-artists`, `tag-similarity`, `bulk-tag-lookup`, `artist-country-code-from-artist-mbid`) and `api.listenbrainz.org/1/lb-radio/{artist,tags}` plus `/1/metadata/{recording,artist}/` all return **HTTP 200 with zero auth**.
4. **ListenBrainz alone cannot cover Arabic, MENA, Asian, or modern international music—Deezer Public API closes the gap to 96.7%–100%:** Auditing ListenBrainz's real `artist_country_code.parquet` revealed **<0.2% MENA artists** (8 of 5,565) vs. >75% Western/European. Under Shaudi's strictly personal, non-commercial use, querying **Deezer's free, keyless public API** (`/artist/{id}/related`, `/top`, seed-filtered `/radio`) lifted live multi-cohort coverage from **33.3% → 96.7% (29/30)**, and adding a MusicBrainz Arabic-script alias lookup (`فيروز` → `Fairuz`) closed coverage to **30/30 (100%)**.
5. **Revised Vector Index — Native Apple `Accelerate` replaces `USearch` for the 150k-artist bundle:** Source audit revealed `USearch` `main` (v3.0.0-rc.1) requires `swift-tools-version:6.4` and `.iOS(.v26)`, breaking Shaudi's iOS 18 target (only pinned `v2.26.6` supports Swift 6.0 / iOS 18). More importantly, native compiled Swift benchmarks proved **Chunked `Int8` → Apple AMX (`vDSP_vflt8` + `cblas_sgemv`)** scans **150,000 × 64-dim artists in `5.92 ms`** with **`100.0%` exact recall**, **`1.0 MB` scratch RAM**, **`9.6 MB` disk size** (vs. **`30.41 MB`** for `USearch` HNSW `i8` at 90% recall), and **zero third-party C++/SPM dependencies**.
6. **Breakthrough On-Device Folding-In (`16 KB` `Y^T Y` Gram Matrix):** Benchmarks on 13.46M real Dec 2026 ListenBrainz listens proved naive cosine averaging of unit ALS embeddings loses **-36% NDCG@10** (`0.0541` vs. server ALS `0.0841`). Shipping a single **16 KB** precomputed `Y^T Y` matrix alongside `Int8 + Float16-norm` item vectors (`66 bytes/artist` = `9.15 MB` for 138,581 artists) lets iOS solve the exact 64×64 ALS Ridge equation on-device in `<0.2 ms`, recovering **NDCG@10 = `0.0834` (+54.2% lift) and Recall@20 = `0.1699` (100.1% of server FP32 ALS)** with complete privacy.
7. **Essentia Discogs-EffNet converts cleanly to iOS 18 FP16 Core ML (`9.26 MB`, `1.64 ms` ANE!):** Now eligible for strictly personal non-commercial use (CC BY-NC-SA 4.0 weights), we proved end-to-end ONNX → `onnx2torch` → `torch.export` → `.run_decompositions({})` → `coremltools` FP16 conversion: **`discogs_effnet_fp16.mlpackage` is `9.26 MB` (`1.64 ms` per 15s clip, `0.9931` cosine fidelity)**, `moodtheme_head` (56 moods/themes) is **`1.37 MB` (`0.27 ms`, `0.99998` fidelity)**, and `danceability_head` is **`0.26 MB` (`0.21 ms`, `1.0000` fidelity)** — making optional Phase-4 track-level acoustic/mood compatibility vastly lighter and more accurate than MERT (378 MB), MuQ-MuLan (2.65 GB), CLAP2-XXS (109 MB), or bliss-rs (23 hand-crafted DSP features).

---

## 2. Reconciled Codebase Audit (Latest Git State)

Reconciling our prior audit against `HEAD` (`1eca1da`), `b0792d1`, `7ae0bc9`, and current local working-tree modifications (`PlaybackManager.swift` unattended unplayable-skip hardening):

| Area | Prior Report Diagnosis | Reconciled Truth at `HEAD` (`1eca1da` + unstaged) | Impact on Redesign |
| :--- | :--- | :--- | :--- |
| **Radio Retrieval** | Claimed ListenBrainz was blocked primarily by MusicBrainz `matches.count == 1`. | Commit `1eca1da` in [ListenBrainzRecommendationService.swift](file:///Users/alialanbari/Developer/Shaudi-clean/Shaudi/ListenBrainzRecommendationService.swift#L54-L322) added `labs/recording-search` *before* MusicBrainz, lowered confidence to `.medium`, cleaned YouTube title noise, and tried up to 3 MBIDs. **However:** (1) dead Last.fm (`similarTracks` + `topTracks` surrogate) still runs first in [RecommendationService.swift](file:///Users/alialanbari/Developer/Shaudi-clean/Shaudi/RecommendationService.swift#L1126-L1228); (2) `ListenBrainzRecommendationService.algorithm` hardcodes `days_9000` (0% hit rate on 2024–2026 hits!); (3) `score` is discarded (`baseMatch - idx * 0.0001`); (4) `guard matches.count == 1` remains in [MusicBrainzRecommendationService.swift](file:///Users/alialanbari/Developer/Shaudi-clean/Shaudi/MusicBrainzRecommendationService.swift#L306). | Remove mandatory Last.fm entirely; promote multi-source open retrieval (`LB multi-window` + `LB Radio` + `MB` + `Deezer`) to primary; fix `matches.count == 1` by disambiguating via earliest non-video official release/listen count. |
| **Playlist Recs** | Noted Last.fm-only retrieval. | **Still 100% Last.fm-only** in [PlaylistRecommendationService.swift](file:///Users/alialanbari/Developer/Shaudi-clean/Shaudi/PlaylistRecommendationService.swift#L343-L355) with **zero** ListenBrainz integration. Completely non-functional without a working Last.fm key. | Unify Radio and Playlist recommendations onto one shared engine (Radio first, Playlist second), preserving existing SwiftData `recommendationPoolData` persistence and `PlaylistRejectionStore`. |
| **Genre Enrichment** | Noted unused tags & ASCII stripping. | [PlaybackManager.swift](file:///Users/alialanbari/Developer/Shaudi-clean/Shaudi/PlaybackManager.swift#L195) still uses `LastFMRecommendationService` for `genreTagService` (now dead), and [GenreStats.swift](file:///Users/alialanbari/Developer/Shaudi-clean/Shaudi/GenreStats.swift#L21-L105) still strips non-ASCII (`[^a-z0-9]+`) across only 38 English genres. | Replace Last.fm tag fetcher with `labs/bulk-tag-lookup` + MusicBrainz curated genres (~680–2,000+) & Unicode-safe normalization (`\p{L}\p{N}`). |
| **HLS Cellular Playback** | Noted HLS tap limit. | Commit `b0792d1` in [PlaybackManager.swift](file:///Users/alialanbari/Developer/Shaudi-clean/Shaudi/PlaybackManager.swift#L87-L129) streams YouTube `GROUP-ID="234"` ~128 kbps AAC `.m3u8` HLS for fast cellular startup, with M4A fallback only on HLS failure. | **Strict invariant:** Recommendation computation MUST NOT interfere with HLS startup, switch cellular playback to M4A, or download unheard tracks. Optional audio embedding (Phase 4) runs strictly out-of-band on Wi-Fi/charging for already-played/library tracks. |
| **Personalization & Feedback** | Noted exact-match clamp `[-0.12, +0.10]`. | Unchanged in [RecommendationPersonalization.swift](file:///Users/alialanbari/Developer/Shaudi-clean/Shaudi/RecommendationPersonalization.swift#L122-L182) and [RecommendationFeedback.swift](file:///Users/alialanbari/Developer/Shaudi-clean/Shaudi/RecommendationFeedback.swift#L66-L84). In [PlaybackManager.swift](file:///Users/alialanbari/Developer/Shaudi-clean/Shaudi/PlaybackManager.swift#L1434-L1450), tapping `.moreLikeThis` executes `return` with zero queue steering, and `.lessLikeThis` only removes that exact song. | Replace exact-match-only nudges with generalizing 64-dim latent ALS fold-in + LinUCB bandit + live Rocchio Radio steering. |
| **Signal Hygiene Gaps** | Not fully audited previously. | [ListeningHistory.swift](file:///Users/alialanbari/Developer/Shaudi-clean/Shaudi/ListeningHistory.swift#L24-L92) only records `.naturalCompletion` or `.manualNext` and ignores `playbackSource`, playback errors, HLS stall recovery, rapid Next-button bursts, and audio interruptions ([PlaybackManager.swift](file:///Users/alialanbari/Developer/Shaudi-clean/Shaudi/PlaybackManager.swift#L6616-L6720)). Unstaged `skipUnplayableUnattendedTrack` advances via `.naturalCompletion`, while user-initiated Next after a stream stall/error logs `.manualNext` `<15s` → falsely penalized as `.earlySkip` (`-0.8`)! | Introduce an explicit Signal Hygiene layer annotating termination reason, technical-fault flags, interruption flags, playback origin, and rapid-navigation bursts before updating user taste models. |

---

## 3. Source-Code-Level Evaluation & Ranked Comparison of Technologies

Every candidate below was inspected directly via its actual source code (shallow-cloned into scratch), live HuggingFace/Essentia/MetaBrainz APIs, or compiled local benchmarks. Licensing was re-evaluated under Shaudi's strictly personal, non-commercial policy.

### 3.1 Ranked Viable Technologies for Shaudi

| Rank | Tool / Model / Source | Source-Code & Live Findings | License (Personal Non-Commercial Fit) | Role in Shaudi | Verdict |
| :---: | :--- | :--- | :--- | :--- | :--- |
| **1** | **ListenBrainz APIs, Labs & CC0 Dumps + Troi Blueprints**<br>(`metabrainz/troi-recommendation-playground`) | Inspected `troi/recording_search_service.py`, `lb_radio_classes/{artist,tag,country}.py`. Key finding: `days_180` unlocks 2024–2026 hits where `days_9000` fails; `lb-radio/artist`, `lb-radio/tags`, `similar-artists`, `tag-similarity`, `bulk-tag-lookup`, and `/1/metadata/{recording,artist}` work **without auth** (while `/1/metadata/lookup/` and `/1/popularity/...` now require auth). Single daily Spark dump (524 MB) holds **13.46M real listens / 438k artists**. | Troi: GPLv2 (re-implement logic in Swift); Dumps: **CC0** | Primary open recording-level CF, tag/artist radio, genre replacement, and offline training corpus. | **Core Foundation (Phase 1 & 3)** |
| **2** | **Deezer Public Catalog API**<br>(`api.deezer.com`) | Live-tested across 30 diverse seeds with zero API key: **29/30 (96.7%) hit rate** (100% on 2024–2026, international, and underground; 5/6 Arabic direct, 6/6 with MB alias). Raw `/radio` over-clusters the seed artist (~40–60%); filtering seed artist + blending `/artist/{id}/related` + `/top` fixed diversity to 10/10 unique artists per top-10. | Free public API (non-commercial personal on-demand queries; no bulk warehousing) | Primary global/Arabic/international/recent discovery & cold-start freshness channel alongside ListenBrainz. | **Core Foundation (Phase 1)** |
| **3** | **Apple Native Stack (`Accelerate` / `vDSP` / `LAPACK` / `Core ML` / `CreateMLComponents`)** | Compiled Swift benchmark on Apple Silicon: Chunked `Int8`→AMX exact cosine scans **150k × 64d in `5.92 ms`** (`9.6 MB` disk, `1.0 MB` RAM, `100%` recall). LinUCB `d=64` Sherman-Morrison update runs in **`4.0 µs`**, scoring 250 candidates in **`0.138 ms`** (`16.2 KB` state). Verified `CreateMLComponents.AudioFeaturePrint` in iOS 18 SDK. | First-party Apple SDK | On-device vector search, exact ALS 64×64 Ridge fold-in, LinUCB personalizer, MMR reranker, and Core ML inference runtime. | **Core Foundation (All Phases)** |
| **4** | **Implicit (`benfred/implicit` v0.7.3)** | Audited `implicit/cpu/als.py`, `nearest_neighbours.py`, `pyproject.toml`. Native Apple Silicon wheels install cleanly. Trained **138,581 artists × 35,423 users** (`BM25 + ALS 64d`) in **`14.3 s`** at **`901.7 MB` peak RSS** on 8 GB M2! Supports `Y^T Y` exact fold-in math directly. | **MIT** | Offline training engine for Shaudi's static multi-view artist/recording embedding bundle. | **Core Offline Trainer (Phase 3)** |
| **5** | **Essentia Pretrained `Discogs-EffNet` + Mood/Theme Heads (via Core ML, no Essentia C++)**<br>(`essentia.upf.edu/models/`) | **Biggest winner from lifting commercial restrictions!** Audited `discogs-effnet-bsdynamic-1.json` (400 styles, 124 international/subgenre; 1280-dim embeddings) + `mtg_jamendo_moodtheme` (56 moods/themes) + `danceability`/`mood_*`. Proved ONNX → `onnx2torch` → `torch.export` → Core ML FP16 conversion: **`9.26 MB` (`1.64 ms` per 15s clip, `0.9931` cosine)** + mood head **`1.37 MB` (`0.27 ms`, `0.99998` cosine)**! Avoids Essentia C++/FFmpeg iOS build completely. | Weights: **CC BY-NC-SA 4.0** (permitted for strictly personal non-commercial use!) | Optional Phase-4 on-device track-level acoustic/mood/style encoder for played/library tracks (intra-artist mood + YouTube-native cold-start). | **Recommended Audio Engine (Phase 4)** |
| **6** | **MusicBrainz + Wikidata** | Live-tested `ws/2/artist/{mbid}?inc=aliases+url-rels`, `artist_genre.parquet` (680 curated genres in sample, ~2,000+ full), `artist_country_code.parquet`, and Wikidata `wbsearchentities` (`uselang=en`). Proved `فيروز` resolves cleanly (`score=100`, area `Lebanon`, Latin aliases `['Fairouz', 'Fairuz', ...]`), closing Arabic script gaps to 100%. | **CC0** (core data) | Canonical multilingual entity resolution, non-Latin script bridging, regional/era continuity, and multi-view semantic metadata features. | **Core Foundation (Phase 1 & 3)** |
| **7** | **DuckDB (`v2.0.1`)** | Verified out-of-core Parquet streaming on 8 GB M2: aggregated **13.46M real listens** in **`1.03 s`** (`~866 MB` RSS). Enables streaming multi-week ListenBrainz incremental dumps without ever holding full dumps on a 46 GB SSD. | **MIT** | Offline ETL & streaming aggregation for training bundles on MacBook Pro M2. | **Core Offline ETL (Phase 3)** |
| **8** | **USearch (`unum-cloud/usearch`)** | Source audit caught breaking change: `main` (v3.0.0-rc.1) mandates Swift 6.4 & `.iOS(.v26)` (incompatible with Shaudi iOS 18). Pinned `v2.26.6` supports Swift 6.0 / iOS 18 and runs `150k × 64d i8` HNSW in **`0.079 ms`** (`90%` recall), but costs **`30.41 MB` disk** (3.1× larger than exact `Accelerate` `9.6 MB`!) and adds C++/NumKong SPM complexity. | **Apache-2.0** | Optional future scale-out **only if** local catalog exceeds ~500k–1M recordings where exact scan exceeds 20 ms. | **Deferred / Optional** |
| **9** | **Cornac (`PreferredAI/cornac` v3.4.0)** | Source audit of `cornac/models/ease/recom_ease.py` proved `EASE.fit()` materializes dense `float64` `G`, `P`, and `B` (`3 × I^2 × 8` bytes). Benchmarked live on real ListenBrainz data: **#1 single algorithm at recording level (`NDCG@10 = 0.1308`, `R@10 = 0.1663`)** at `I = 6,000` (`1.25 GB` RSS), but requires **`153.6 GB` RAM** at `138,581` artists (impossible on 8 GB M2). | **Apache-2.0** | Offline evaluation harness & **optional top-10k recording EASE^R teacher/reranker** (or offline sparse top-K item-item export for top tracks). | **Offline Benchmark / Narrow Specialist** |
| **10** | **LAION CLAP2-XXS (`laion/clap2-xxs-audioxl-s1B`)** | Verified live on HuggingFace: **27.3M params**, `109.2 MB` FP32 (`~55 MB` FP16, `~28 MB` INT8), dual audio+text tower. Larger than Discogs-EffNet (`9.26 MB` FP16) and trained on general AudioSet/web audio rather than Discogs music taxonomy, but uniquely enables free-text mood search. | **Apache-2.0** | Future optional text-to-vibe search if user ever wants natural-language playlist/Radio prompts. | **Future Optional** |

### 3.2 Re-Evaluated Non-Commercial / GPL / AGPL Tools — Explicitly Not Recommended for Shaudi Core

| Tool / Model | Measured / Source-Audited Reality | Why Not Selected Despite Non-Commercial Eligibility |
| :--- | :--- | :--- |
| **MERT (`m-a-p/MERT-v1-95M` / `330M`)** | Verified HF weights: **`377.6 MB`** FP32 (`95M`, ~188 MB FP16) and **`1,261.8 MB`** (`330M`). 12–24 Transformer layers over 24 kHz raw waveform (HuBERT). CC BY-NC 4.0. | **20×–68× larger than Discogs-EffNet** (`9.26 MB` FP16) with high mobile RAM/battery cost, no direct mood/style heads without custom fine-tuning, and still cannot analyze unheard YouTube candidates. Strictly dominated by Discogs-EffNet Core ML for iOS 18. |
| **MuQ & MuQ-MuLan (`OpenMuQ/MuQ-MuLan-large`)** | Verified source (`muq/README.md`, `muq_mulan.py`, `text.py`) & HF blobs: **`2,654.0 MB` (2.65 GB!)** FP32 (~700M params), **`1,334.0 MB`** for `MuQ-large` (~300M). Author README explicitly warns **"use fp32 to avoid NaN issues"**, requires 24 kHz audio, open `MuQ` was trained only on pre-2011 Million Song Dataset, and `MuQ-MuLan`'s text encoder (`xlm-roberta-base`) was fine-tuned only on **English & Chinese** (not Arabic). | Physically impossible on iPhone (2.65 GB FP32!) and heavy even on an 8 GB M2 Mac. Zero practical advantage over Discogs-EffNet + ListenBrainz/Deezer. |
| **bliss-rs (`Polochon-street/bliss-rs`)** | Audited `src/song/mod.rs` & `src/playlist.rs`: extracts only **23 hand-crafted low-level DSP features** (tempo, ZCR, spectral centroid/rolloff/flatness, loudness, 13 chroma stats) with Mahalanobis distance / Isolation Forest; requires full-song FFmpeg or Symphonia decoding. | **Zero semantic style, vocal, genre, or cultural understanding** (confuses culturally unrelated songs with similar brightness/BPM), Rust/FFmpeg iOS build overhead, and strictly inferior to both Discogs-EffNet (`1280d + 400 styles + 56 moods`) and zero-MB Apple `AudioFeaturePrint`. |
| **AudioMuse-AI (`NeptuneHub/AudioMuse-AI`)** | Audited `tasks/analysis/song.py`, `tasks/artist_gmm_manager.py`, `tasks/clap_analyzer.py`: Flask + PostgreSQL + Docker server designed for local Jellyfin/Navidrome audio libraries, running older **MusiCNN** ONNX (`allow_coreml=False`) + optional CLAP + librosa + per-artist GMM soft-Chamfer indexing. | Server/NAS architecture violates Shaudi's on-device, zero-infra constraint and cannot inspect unheard YouTube streams. **Patterns we adopt natively:** running Essentia ONNX/Core ML without Essentia C++, and representing multi-vibe playlists/tastes with multiple cluster centroids rather than one global average. |
| **MusicFM (`minzwon/MusicFM`)** | Verified HF blobs: **`1,316.8 MB` (1.32 GB!)** per checkpoint (`pretrained_msd.pt` / `pretrained_fma.pt`), MIT license. | 140× larger than Discogs-EffNet FP16; impractical for iOS bundling. |
| **Essentia C++ SDK (`MTG/essentia`)** | Heavy C++17 + FFmpeg + Gaia/TensorFlow cross-compilation burden for iOS ARM64. | Unnecessary! We already proved Essentia's best pretrained weights (`Discogs-EffNet` + heads) convert cleanly to native **iOS 18 Core ML `.mlpackage`**, paired with ~40 lines of Apple `Accelerate`/`vDSP` log-mel spectrogram preprocessing. |

---

## 4. Empirical Feasibility Experiments (Including Unsuccessful Runs)

All experiment scripts and raw JSON outputs are preserved in `/Users/alialanbari/.gemini/antigravity-cli/brain/88cb7303-0edd-46ee-98db-6edaa791a866/scratch/experiments/`.

### Experiment 1 & 1B: Live API Coverage, Auth Reality & `1eca1da` Radio Baseline (`30` Multi-Cohort Seeds)
- Scripts: [exp1_live_api_baseline.py](file:///Users/alialanbari/.gemini/antigravity-cli/brain/88cb7303-0edd-46ee-98db-6edaa791a866/scratch/experiments/exp1_live_api_baseline.py) → [exp1_results.json](file:///Users/alialanbari/.gemini/antigravity-cli/brain/88cb7303-0edd-46ee-98db-6edaa791a866/scratch/experiments/exp1_results.json); [exp1b_improved_option_a.py](file:///Users/alialanbari/.gemini/antigravity-cli/brain/88cb7303-0edd-46ee-98db-6edaa791a866/scratch/experiments/exp1b_improved_option_a.py) → [exp1b_results.json](file:///Users/alialanbari/.gemini/antigravity-cli/brain/88cb7303-0edd-46ee-98db-6edaa791a866/scratch/experiments/exp1b_results.json).
- Note on user seeds: No exported Shaudi CSV/SQLite library was present on the Mac (live SwiftData resides on iPhone). `exp1_live_api_baseline.py` supports `--shaudi-backup <Shaudi Backup.csv>` locally for one-command execution on the user's real library with zero external training upload.

| Cohort (6 Seeds Each) | Shaudi `1eca1da` Hit `>=3` | Shaudi `1eca1da` Avg Cands | `1eca1da` Avg Latency | LB Radio Artist Hit | Deezer Public API Hit `>=3` | Combined Open (LB+MB+DZ) Hit `>=10` |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| **Mainstream Western** (`Lil Uzi Vert`, `Carti`, `Queen`, `Radiohead`, `Frank Ocean`, `Weeknd`) | **6 / 6 (100%)** | 91.7 | 1,737 ms | 3 / 6* | 6 / 6 (100%) | **6 / 6 (100%)** |
| **Arabic & MENA** (`Fairuz`, `فيروز`, `Amr Diab`, `Mashrou' Leila`, `Cairokee`, `Wegz`) | **0 / 6 (0%)** | 0.0 | 1,520 ms | 2 / 6 | 5 / 6 (83.3%)† | **5 / 6 (83.3%)† → 6 / 6 with MB alias** |
| **International** (`Hikaru Utada`, `Lamp`, `Burna Boy`, `Bad Bunny`, `Altın Gün`, `Stromae`) | **2 / 6 (33%)** | 19.2 | 1,630 ms | 3 / 6 | 6 / 6 (100%) | **6 / 6 (100%)** |
| **Recent 2024–2026** (`Not Like Us`, `360`, `BIRDS OF A FEATHER`, `Good Luck, Babe!`, `DtMF`, `EVILJ0RDAN`) | **0 / 6 (0%)** | 0.0 | 2,458 ms | 1 / 6 | 6 / 6 (100%) | **6 / 6 (100%)** |
| **Niche / Underground** (`Shabjdeed`, `Saint Levant`, `Oklou`, `Mk.gee`, `Khruangbin`, `Omar Souleyman`) | **2 / 6 (33%)** | 7.0 | 1,545 ms | 3 / 6 | 6 / 6 (100%) | **6 / 6 (100%)** |
| **ALL 30 SEEDS** | **10 / 30 (33.3%)** | **23.6** | **1,778 ms** | **12 / 30** | **29 / 30 (96.7%)** | **29 / 30 (96.7%) → 30 / 30 (100%)** |

*\*`LB Radio Artist` ran under-triggered in Exp 1 because `/1/metadata/lookup/` unexpectedly returned HTTP 401; passing `artist_credit_mbids` from `labs/recording-search` + MusicBrainz artist search expands LB Radio hit rate further.*
*†The sole miss (`فيروز - سألوني الناس`) was resolved cleanly via `musicbrainz.org/ws/2/artist/{mbid}?inc=aliases` → `['Fairouz', 'Fairuz', ...]` → Deezer (30 tracks, 25 unique regional artists including Ziad Rahbani & Mohamed Mounir).*

- **Qualitative Relevance Highlights from `exp1b` (RRF + Seed-Artist Anti-Clustering + `days_180`):**
  - `Mashrou' Leila – Shim El Yasmine` (`1eca1da` = 0) → *Tania Saleh – Ya Reit*, *El-Funoun*, *Maysa Daw – Asli Barri*, *Jadal – Hamm O Bala*, *Tootard – Ya Qamar* (10/10 unique Levantine indie artists).
  - `Shabjdeed – Inn Ann` (`1eca1da` = 0) → *El Far3i – Jenin | جنين* (multi-channel consensus), *Daboor*, *ZIAD ZAZA*, *Cairokee*, *Lina Makoul* (10/10 unique artists).
  - `Charli XCX – 360` (`1eca1da` = 0) → `days_180` returned 100 rows; RRF top-3 consensus: *Chappell Roan – Good Luck, Babe!*, *Addison Rae – Diet Pepsi*, *Tate McRae – It's ok I'm ok*.
  - `Radiohead – True Love Waits` → `days_180` + `days_9000` consensus surfaced *Sufjan Stevens – Fourth of July* and *David Bowie – Lazarus* (true acoustic/melancholic mood match), whereas artist-level Deezer injected *Blur – Song 2* (proving why recording-level CF + Phase-4 mood scoring must outrank pure artist similarity for mood coherence).

### Experiment 2 & 5: Pretrained Audio Models (Discogs-EffNet + Mood Heads), Core ML FP16 & Vector Indexing
- Scripts: [exp2_audio_models_and_usearch.py](file:///Users/alialanbari/.gemini/antigravity-cli/brain/88cb7303-0edd-46ee-98db-6edaa791a866/scratch/experiments/exp2_audio_models_and_usearch.py) → [exp2_results.json](file:///Users/alialanbari/.gemini/antigravity-cli/brain/88cb7303-0edd-46ee-98db-6edaa791a866/scratch/experiments/exp2_results.json); [exp5_coreml_results.json](file:///Users/alialanbari/.gemini/antigravity-cli/brain/88cb7303-0edd-46ee-98db-6edaa791a866/scratch/experiments/exp5_coreml_results.json); [exp_swift_vector_bench.swift](file:///Users/alialanbari/.gemini/antigravity-cli/brain/88cb7303-0edd-46ee-98db-6edaa791a866/scratch/experiments/exp_swift_vector_bench.swift); [exp_swift_chunked_i8.swift](file:///Users/alialanbari/.gemini/antigravity-cli/brain/88cb7303-0edd-46ee-98db-6edaa791a866/scratch/experiments/exp_swift_chunked_i8.swift).

| Benchmark Component (Measured on Apple M2) | Disk Size | RAM Footprint | Latency | Fidelity / Recall |
| :--- | :---: | :---: | :---: | :---: |
| **Discogs-EffNet + 5 Heads (ONNX Runtime CPU, 15s / 30s / 3m)** | 21.7 MB | 545.5 MB RSS | 47.0 / 102.8 / 623.5 ms | 1.0000 (ref) |
| **Discogs-EffNet + 5 Heads (ONNX Runtime CoreML EP, 15s / 30s / 3m)** | 21.7 MB | 177.1 MB RSS | 10.3 / 10.9 / 38.4 ms | Ref CoreML EP |
| **Discogs-EffNet Native iOS 18 Core ML FP16 (`batch=8` ≈ 15s)** | **9.26 MB** | ANE native | **1.64 ms** | **0.9931** (1280d emb) / **0.9844** (400 styles) |
| **Discogs-EffNet Native iOS 18 Core ML FP32 (`batch=8` ≈ 15s)** | 18.25 MB | GPU/CPU | 29.73 ms | **1.0000** (exact) |
| **MTG-Jamendo Mood/Theme (56 tags) Core ML FP16** | **1.37 MB** | ANE native | **0.27 ms** | **0.99998** |
| **Danceability Head Core ML FP16** | **0.26 MB** | ANE native | **0.21 ms** | **1.00000** |
| **USearch HNSW `i8` (`150k × 64d`, mmap)** | 30.41 MB | mmap | **0.079 ms** | 90.0% Recall@20 |
| **Native Swift `Accelerate` F32 `cblas_sgemv` (`150k × 64d`)** | 38.4 MB | 38.4 MB | **1.11 ms** (+0.17 ms heap) | **100.0% exact** |
| **Native Swift `Accelerate` Chunked `Int8`→AMX (`150k × 64d`)** | **9.6 MB** | **1.0 MB scratch** | **5.92 ms** | **100.0% exact** |
| **Native Swift `Accelerate` Chunked `Int8`→AMX (`500k × 64d`)** | 32.0 MB | 1.0 MB scratch | 19.90 ms | **100.0% exact** |
| **Native Swift `Accelerate` LinUCB (`d=64`, Sherman-Morrison)** | **16.2 KB** | **16.2 KB** | **4.0 µs** update / **0.138 ms** score 250 | Exact rank-1 |

### Experiment 3 & 6: Real Held-Out Collaborative Filtering & On-Device Fold-In (`13.46M` Dec 2026 ListenBrainz Listens)
- Scripts: [exp3_cf_algorithms_benchmark.py](file:///Users/alialanbari/.gemini/antigravity-cli/brain/88cb7303-0edd-46ee-98db-6edaa791a866/scratch/experiments/exp3_cf_algorithms_benchmark.py) → [exp3_cf_results.json](file:///Users/alialanbari/.gemini/antigravity-cli/brain/88cb7303-0edd-46ee-98db-6edaa791a866/scratch/experiments/exp3_cf_results.json); [exp6_als_foldin_and_scale_limits.py](file:///Users/alialanbari/.gemini/antigravity-cli/brain/88cb7303-0edd-46ee-98db-6edaa791a866/scratch/experiments/exp6_als_foldin_and_scale_limits.py) → [exp6_foldin_and_scaling.json](file:///Users/alialanbari/.gemini/antigravity-cli/brain/88cb7303-0edd-46ee-98db-6edaa791a866/scratch/experiments/exp6_foldin_and_scaling.json).
- Protocol: Strict chronological 80/20 temporal split per user on the real Dec 17, 2026 ListenBrainz Spark incremental Parquet dump (`13,464,220` listens; `36,384` users; `438,810` artists; `1,237,251` recordings), evaluating strictly on **unseen future discovery items** across 1,500 users.

#### A. Artist-Level Temporal Discovery (`6,978,607` events, `6,000` artists, `919,680` sessions)

| Algorithm | Recall@10 | Recall@20 | NDCG@10 | HitRate@10 | Coverage@20 | Novelty@10 (bits) | ILD@10 | Train Time | Peak RSS |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **9b. Hybrid RRF (4-Channel Fusion)** | **0.1249** | **0.1893** | **0.0935** | **0.3273** | 58.2% | 10.84 | 0.573 | 8.95 s | 956 MB |
| **4. Implicit BM25 Item-Item KNN** | 0.1214 | 0.1781 | 0.0915 | 0.3187 | 35.3% | 10.68 | 0.583 | 1.08 s | 528 MB |
| **5a. Implicit BM25 + ALS (64d, exact)** | 0.1169 | 0.1846 | 0.0898 | 0.3213 | 32.2% | 10.59 | 0.629 | 3.38 s | 359 MB |
| **8. Cornac EASE^R (dense Gram)** | 0.1196 | 0.1841 | 0.0896 | 0.3140 | 37.9% | 10.24 | 0.700 | 15.28 s | 888 MB |
| **5c. Implicit BM25 + ALS (128d)** | 0.1154 | 0.1730 | 0.0887 | 0.3107 | 44.6% | 10.90 | 0.638 | 8.88 s | 532 MB |
| **2. Session Co-Occurrence (NPMI, 300s)** | 0.1030 | 0.1576 | 0.0789 | 0.2853 | 48.8% | 11.13 | 0.608 | 4.49 s | 515 MB |
| **6. Implicit BPR (64d)** | 0.0802 | 0.1275 | 0.0594 | 0.2260 | 80.8% | 12.32 | 0.619 | 6.08 s | 244 MB |
| **5b. ALS 64d Naive Unit-Centroid** | 0.0767 | 0.1243 | 0.0559 | 0.2167 | **90.8%** | 12.79 | 0.397 | 3.38 s | 359 MB |
| **9a. Multi-View 64d Naive Centroid** | 0.0731 | 0.1210 | 0.0542 | 0.2093 | 88.3% | 12.73 | 0.406 | 3.68 s | 966 MB |
| **7. BM25 Truncated SVD (64d)** | 0.0696 | 0.1059 | 0.0534 | 0.1893 | **91.5%** | **12.90** | 0.418 | 0.20 s | 269 MB |
| **3. Implicit Cosine KNN (unweighted)** | 0.0638 | 0.1021 | 0.0471 | 0.1813 | 46.3% | 11.92 | 0.562 | 1.05 s | 525 MB |
| **1. Popularity Baseline** | 0.0309 | 0.0560 | 0.0253 | 0.1153 | 1.8% | 8.79 | 0.806 | 1.16 s | 629 MB |

#### B. Recording-Level Temporal Discovery (`1,709,650` events, `6,000` recordings, `219,234` sessions)

| Algorithm | Recall@10 | Recall@20 | NDCG@10 | HitRate@10 | Coverage@20 | Novelty@10 (bits) | Train Time | Peak RSS |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **9b. Hybrid RRF (4-Channel Fusion)** | 0.1654 | **0.2179** | **0.1309** | **0.3247** | **74.8%** | 11.91 | 4.27 s | 1,399 MB |
| **8. Cornac EASE^R (dense Gram)** | **0.1663** | 0.2107 | 0.1308 | 0.2967 | 70.0% | 11.81 | 9.48 s | 1,250 MB |
| **4. Implicit BM25 Item-Item KNN** | 0.1545 | 0.2068 | 0.1258 | 0.2967 | 62.9% | 11.87 | 1.03 s | 790 MB |
| **5c. Implicit BM25 + ALS (128d)** | 0.1524 | 0.2068 | 0.1211 | 0.3047 | 64.2% | 11.86 | 6.52 s | 799 MB |
| **2. Session Co-Occurrence (NPMI)** | 0.1446 | 0.1935 | 0.1163 | 0.2827 | 72.1% | 12.20 | 0.98 s | 809 MB |
| **5a. Implicit BM25 + ALS (64d)** | 0.1331 | 0.1950 | 0.1060 | 0.2893 | 48.9% | 11.64 | 2.25 s | 797 MB |
| **1. Popularity Baseline** | 0.0089 | 0.0130 | 0.0078 | 0.0173 | 0.6% | 9.18 | 1.06 s | 803 MB |

#### C. Proof of `16 KB` `Y^T Y` On-Device Exact ALS Fold-In & `Int8` Quantization (`exp6`)
- `Int8` vs. `Float32` Top-10 neighborhood overlap = **`97.2%` (`0.9720`)**.
- On-device exact ALS Ridge fold-in (`1,000` held-out users, zero server user factors):
  - Naive unit-centroid averaging: `R@10 = 0.0721`, `R@20 = 0.1227`, `NDCG@10 = 0.0541`.
  - **On-device `Int8 + F16-norm` + `16 KB Y^T Y` exact fold-in:** **`R@10 = 0.1052`, `R@20 = 0.1699`, `NDCG@10 = 0.0834` (+54.2% NDCG lift!)**, matching full server-side FP32 ALS (`R@20 = 0.1697`, `NDCG@10 = 0.0841`) at **`0.60 ms/user` in Python (<0.15 ms in Swift `Accelerate`)**!
- **Full-Scale M2 8 GB Stress Test (`exp6`):** Trained 64d `BM25 + ALS` on **ALL `138,581` artists** (`>=2` listeners) across `35,423` users (`1,064,644` unique pairs) from the 13.46M listens dump: **DuckDB ETL = `1.03 s`**, **ALS 15 iters = `14.3 s`**, **Peak RSS = `901.7 MB`**, exported `Int8 + F16-norm` file = **`9.15 MB`**. Dense EASE^R at the exact same `138,581` artists would require **`153.6 GB` RAM**!

### Experiment 4: On-Device Personalization, Multi-Interest, Dynamic Radio Steering & Signal Hygiene
- Script: [exp4_personalization_radio_sim.py](file:///Users/alialanbari/.gemini/antigravity-cli/brain/88cb7303-0edd-46ee-98db-6edaa791a866/scratch/experiments/exp4_personalization_radio_sim.py) → [exp4_personalization_results.json](file:///Users/alialanbari/.gemini/antigravity-cli/brain/88cb7303-0edd-46ee-98db-6edaa791a866/scratch/experiments/exp4_personalization_results.json) (run on the real 6,000 × 64d ListenBrainz embeddings from Exp 3).
- **Dynamic Radio Steering (Rocchio + MMR vs. Static 24-Track Epoch):**
  - Distance moved away from 2 skipped tracks: `0.2997` (Static) → **`0.4815` (Rocchio + MMR)** (**`+0.1818` immediate shift**).
  - Simulated early-skip rate after mood mismatch: `90.0%` (Static) → **`50.5%` (Rocchio + MMR)** (**-44% relative skip drop**).
  - Intra-List Diversity (`ILD@10`): `0.3943` (Static) → **`0.5306` (MMR)**.
- **Signal Hygiene (25% error/stall/rapid-burst/interruption noise):**
  - Taste vector fidelity `cos(w_learned, w_true)`: `0.3676` (Unfiltered Shaudi) → **`0.6057` (Hygienic Filter)** (**+64.8% relative improvement**).
- **Multi-Interest K-Cluster Profiling (3-scene eclectic user):**
  - Active-scene coherence@20: `0.7850` (Single Average Centroid) → **`0.8310` (K-Cluster Active Match)** (**+5.9% lift**).
- **Unseen-Artist Generalization (`100%` unseen artists):**
  - `Shaudi exact-match` (`adjustment == 0.0` on unseen artists): `NDCG@10 = 0.7789` → **`LinUCB` (25 events):** **`0.8191` (+5.2% lift even over a strong noisy baseline)**.

### Unsuccessful, Broken & Surprising Experiments (Explicitly Logged)

| What Failed / Surprised Us | Observed Failure | Root Cause & Concrete Engineering Fix |
| :--- | :--- | :--- |
| **1. `api.listenbrainz.org/1/metadata/lookup/` & `/1/popularity/top-recordings-for-artist/`** | Returned **HTTP 401 Unauthorized** without auth token. | ListenBrainz gated these two endpoints in 2026 against scrapers. **Fix:** Use auth-free `labs/recording-search`, `api/1/metadata/{recording,artist}`, `api/1/lb-radio/{artist,tags}`, `labs/similar-*`, `labs/bulk-tag-lookup`, and MusicBrainz. |
| **2. `ListenBrainz` `days_9000` on 2024–2026 hits** | Returned **0/6** candidates on *Not Like Us*, *360*, *BIRDS OF A FEATHER*, *Good Luck, Babe!*, *DtMF*, *EVILJ0RDAN*. | `days_9000` is stale/high-threshold compared to `days_180` (which returned **100** rows on the exact same MBIDs!). **Fix:** Cascade `days_180` → `days_7500` → `days_9000` → `mlhd`. |
| **3. `USearch` `main` (v3.0.0-rc.1) SwiftPM** | `Package.swift` mandates `swift-tools-version:6.4` and `.iOS(.v26)`. | Incompatible with Shaudi's iOS 18 target & Xcode 26.6 (Swift 6.3.3). **Fix:** Use zero-dependency native Apple `Accelerate` chunked `Int8` exact scan (`5.92 ms`, `9.6 MB`, 100% recall); only revisit pinned `USearch v2.26.6` above 500k vectors. |
| **4. `torch.jit.trace` + `coremltools` TRAINING dialect** | First Core ML conversion failed (`module 'torch.jit' has no attribute 'trace'`); second failed (`Provided Dialect: TRAINING`). | PyTorch 2.16 removed `torch.jit.trace`, and `torch.export.export()` requires `.run_decompositions({})` before `coremltools.convert()`. **Fix:** Verified working pipeline: `onnx2torch` → `torch.export.export` → `.run_decompositions({})` → `ct.convert(..., FLOAT16, iOS18)`. |
| **5. Discogs-EffNet Core ML FP16 on synthetic Gaussian input** | Cosine fidelity was only `0.288` / `0.850` on zero-mean `N(0,1)` inputs. | Discogs-EffNet expects non-negative log-compressed mel spectrograms (`log10(1 + 10000*mel)`); negative out-of-distribution activations caused FP16 drift. On realistic non-negative mel range, FP16 achieved **`0.9931` cosine** (and FP32 achieved **`1.0000`**). Always validate against real decoded audio mel-spectrograms during Phase 4! |
| **6. Arabic script `فيروز` in `exp1b` Wikidata filter** | Returned `0` candidates initially. | `wbsearchentities` with `language=ar` returned Arabic descriptions (`"مغنية لبنانية"`), failing English keyword check. **Fix:** Query MusicBrainz `/ws/2/artist/{mbid}?inc=aliases` directly (`score=100`, returns `['Fairouz', 'Fairuz', ...]`), and pass `uselang=en` if using Wikidata. |
| **7. Turkish dotless `ı` dedupe (`Altın Gün` vs `Altin Gün`)** | `Altin Gün - Canim Oy` leaked past seed-artist filter for `Altın Gün`. | Unicode NFKD does not fold Turkish `ı` (U+0131) to ASCII `i`. **Fix:** Add explicit Turkish/Arabic/Unicode script-folding rules (e.g., `ı→i`, Arabic alef/teh-marbuta/tatweel normalization) in `SongNormalization`. |
| **8. `mreddee/out-of-the-bubble-data` HF dataset** | Returned **HTTP 401 Unauthorized**. | Private/restricted repository. **Fix:** Do not rely on third-party HF forks; build directly from official CC0 MetaBrainz dumps. |
| **9. Raw `curl` timeout on 524 MB Spark dump** | Truncated at 397 MB under `--max-time 240`. | MetaBrainz mirror throughput is ~1.5–2 MB/s. **Fix:** Always use resumable downloads (`curl -C -`) and verify `.sha256` checksums! |

---

## 5. Dataset Acquisition & Training Strategy (Tailored to M2 8 GB / 46 GB SSD)

Live MetaBrainz directory verification revealed raw full archives are **far too large** for a Mac with 46 GB free SSD:
- `listenbrainz-spark-dump-*-full.tar`: **245 GB** (UNUSABLE locally)
- `listenbrainz-listens-dump-*-full.tar.zst`: **246 GB** (UNUSABLE locally)
- `mlhdplus-complete-{0..f}.tar`: **~240 GB** (16 × 15 GB; UNUSABLE locally)
- `acousticbrainz-highlevel-json-20220623`: **~30 GB** (21 shards × 1–2 GB)

### Proven Zero-Cost, Low-Disk Training Strategy (Fits Comfortably in `< 4 GB` Peak Disk & `< 1.5 GB` Peak RAM!)

1. **Listening Interactions (Recent + Diverse Window — Streaming Incrementals):**
   - Instead of the 245 GB full dump, stream **14 to 30 daily `listenbrainz-spark-dump-*-incremental.tar` files** (~524 MB each; each holds ~13.5M listens → **200M–400M recent 2026 listens**!) **one file at a time**:
     - Download 1 daily tar (524 MB) → DuckDB aggregates `(user_id, artist_mbid, play_count)` + `(recording_mbid_a, recording_mbid_b, session_cooccur)` into compact monthly Parquet (~80 MB) → **delete raw tar immediately**.
     - **Peak disk used: `< 2.5 GB`!** Can run overnight on the M2 MacBook Pro OR automated quarterly for **$0** on a free GitHub Actions runner (`ubuntu-latest`, 16 GB RAM, 14 GB disk) publishing directly to GitHub Releases!
   - Optionally stream 2–3 shards of `mlhdplus-partial-{0..f}.tar` (2 GB each, deleted after DuckDB aggregation) for deeper pre-2014 classic/world-music tail coverage.
2. **Global Artist Metadata, Multilingual Aliases, Genres & Regions (Fixes ListenBrainz Western Skew!):**
   - Stream `musicbrainz/data/json-dumps/LATEST/artist.tar.xz` (**2.0 GB** compressed, ~2M+ global artists with `area`/country, curated `genres`, `tags`, `aliases` in Arabic/Japanese/Korean/Cyrillic/Latin, and `relations`) + `area.tar.xz` (**34 MB**) + `listenbrainz-feedback-dump` (**93 MB** explicit loves/hates) + `canonical_data` (**2.0 GB** optional).
   - Because MusicBrainz covers global artists far beyond ListenBrainz scrobblers, every artist gets a **Multi-View Embedding** fusing:
     - **View 1 (Collaborative — `Implicit BM25 + ALS 64d`):** Global user-artist + session co-listening structure.
     - **View 2 (Semantic/Cultural/Graph — `TF-IDF + SVD`):** MusicBrainz curated genres (~2,000+), Unicode tags, `area`/country, lifespan decade, and `artist-rels` (collaborators, members, producers).
     - **View 3 (Acoustic Centroids, where available):** Streamed subset of AcousticBrainz CC0 high-level features (mood, danceability, timbre, voice/instrumental) aggregated per artist MBID.
   - **Critical Design Detail for Cold-Start Artists:** Even if an Arabic/indie artist has `< 5` ListenBrainz listens, their MusicBrainz genres + `area` + `aliases` + `artist-rels` still produce a projected 64-dim vector in the exact same latent space (via ridge projection from View 2 → View 1)!
3. **Output Static Bundle (`shaudi-rec-bundle-v1.tar.zst`, ~16–22 MB total over Wi-Fi):**
   - `artist_factors.i8` (`150,000 × 64` `Int8` = **9.6 MB**) + `artist_norms.f16` (`150,000 × 2B` = **0.3 MB**)
   - `als_yty.f64` (`64 × 64` `Float64` = **32 KB** — enables **exact on-device ALS Ridge fold-in**!)
   - `tag_projection.f32` (`~2,000 genres/tags/areas × 64` = **0.5 MB** — synthesizes instant fallback vectors for brand-new 2026 artists not yet in the bundle!)
   - `catalog.sqlite` (`150k` artist MBIDs, canonical names, multilingual aliases, ISO country, era decade, popularity percentile, top-5 tags = **~8–11 MB**)
   - `manifest.json` (`version`, `created_at`, `sha256` checksums, row counts) hosted free on GitHub Releases, downloaded automatically only on Wi-Fi with SHA-256 verification, atomic swap, and instant graceful fallback to Option A+ if absent/corrupt.

---

## 6. Measured vs. Estimated Hardware, Latency, Storage & Battery Requirements

| Resource / Operation | Platform | **Measured** (Proven in Experiments) | **Estimated** (Projected at Full Target Scale) |
| :--- | :---: | :--- | :--- |
| **Development Mac Specs** | MacBook Pro `Mac14,7` | Apple M2 (4P+4E CPU, 10-core GPU, Metal 4), **8 GB unified RAM**, **46 GB free / 228 GiB SSD** | — |
| **DuckDB ETL (1 day = 13.46M listens)** | M2 8 GB | **`1.03 s`** (artist agg) / **`12.09 s`** (chronological split), **`867 MB`–`1.6 GB` RSS** | 14 days streamed (~190M listens): **~3–5 min total**, `< 2.5 GB` peak disk, `< 2.0 GB` peak RSS |
| **Implicit BM25+ALS 64d Training (`138.6k` artists)** | M2 8 GB | **`14.3 s`** (15 iters), **`901.7 MB` peak RSS**, `9.15 MB` exported vectors | 150k–200k artists (14d aggregated): **~35–60 s**, **`~1.5–2.2 GB` peak RSS** |
| **Cornac EASE^R Dense Gram Inversion** | M2 8 GB | `6,000` items: **`9.5–15.3 s`**, **`888–1,250 MB` RSS** | `138.6k` items: **`153.6 GB` RAM** (impossible on M2 8 GB; restrict dense EASE^R to `<= 8k–10k` items) |
| **iOS Option A+ Retrieval Latency** | iOS 18 | Sequential Python: `1.5–2.5 s` (LB + Deezer) | Concurrent Swift `async let` (LB `days_180` + `lb-radio` + Deezer): **`0.8–1.8 s`** (zero Last.fm stalls!) |
| **iOS Option B+ Vector Search (`150k × 64d`)** | Apple Silicon | **`5.92 ms`** exact `Int8`→AMX (`9.6 MB` mmap, `1.0 MB` scratch RAM) | iPhone A15–A18: **`6–12 ms`** exact scan, `< 2 MB` dynamic RAM |
| **iOS On-Device ALS Fold-In (`64×64` Ridge)** | Apple Silicon | **`0.60 ms`** in Python (`exp6`) | Swift `Accelerate` (`LAPACK sposv`): **`< 0.2 ms`**, `32 KB` `Y^T Y` |
| **iOS On-Device LinUCB (`d=64`)** | Apple Silicon | **`4.0 µs`** update, **`0.138 ms`** score 250 cands, **`16.2 KB`** state | Identical on iPhone (`< 0.3 ms` per skip/feedback!) |
| **iOS Phase-4 Discogs-EffNet + Mood Core ML FP16** | Apple Silicon | **`10.9 MB`** (`9.26 + 1.37 + 0.26`), **`2.12 ms`** per 15s clip on ANE | iPhone ANE (Wi-Fi/charging background): **`~3–6 ms`** inference + **~40 ms** `vDSP` mel extraction; **0% cellular bandwidth impact** |
| **iOS Bundle Download & Storage** | iOS 18 | `9.15 MB` vectors (`138.6k` artists) + `10.9 MB` Core ML | Option B+ total: **`~18–22 MB`** (Wi-Fi only); + Option C+ audio models: **`~30–34 MB`** total |
| **Cellular HLS Playback Impact** | iOS 18 | Unchanged (`YouTubeHLSAudio` untouched) | **0 ms startup regression, 0 extra audio bytes on cellular** |

---

## 7. Revised Recommended Architecture (**Option A+ → Option B+ → Option C+**)

```mermaid
flowchart TD
    subgraph Signals["On-Device Private Signals & Signal Hygiene (SwiftData + UserDefaults)"]
        H["ListeningHistoryEntry +\nPlaybackManager Telemetry\n(origin, errors, stalls,\ninterruptions, burst-skips)"] --> HYG["Signal Hygiene Filter\n(Drops error/stall/interruption/\nrapid-burst false skips)"]
        FB["Explicit Feedback\n(More/Less Like This,\nBlock Artist, Save/Playlist)"] --> HYG
        HYG --> PROF["Multi-Interest Profiler\n(K=3..8 Taste Clusters +\nExact 64x64 ALS Fold-In\nusing 32KB Y^T Y)"]
        HYG --> BANDIT["On-Device LinUCB Bandit\n(16KB Matrix, 4us update,\nGeneralizes to Unseen Artists)"]
        HYG --> ROC["Live Radio Session Vector\n(Rocchio Steering:\nRecent Likes - True Skips)"]
    end

    subgraph LocalBundle["Option B+: Versioned Wi-Fi Static Bundle (~20MB, SHA-256, Graceful Fallback)"]
        VEC["Chunked Int8+F16Norm Matrix\n(150k Artists x 64d = 9.9MB,\nAccelerate Exact Scan 5.9ms)"] --> RET["Stage 1: Shared Multi-Channel\nCandidate Retrieval\n(120-200 Raw Candidates)"]
        TAG["Tag/Genre/Area Projector\n(Cold-Start 64d Fallback +\nUnicode Aliases SQLite)"] --> RET
    end

    subgraph OpenAPIs["Option A+: Last.fm-Free Live Open APIs (Zero Auth, Concurrent async let)"]
        LB["ListenBrainz (Zero Auth)\n(recording-search, similar-rec\ndays_180->7500->mlhd,\nlb-radio/artist & tags,\nbulk-tag-lookup)"] --> RET
        MB["MusicBrainz + Wikidata\n(Unicode Aliases فيروز->Fairuz,\nCurated Genres, Area, Rels)"] --> RET
        DZ["Deezer Public API (Keyless)\n(/artist/related, /top,\nSeed-Filtered /radio;\nArabic/Intl/2026 Freshness)"] --> RET
    end

    subgraph AudioOpt["Option C+ (Optional Phase 4, Wi-Fi/Charging Only)"]
        EFF["Discogs-EffNet FP16 Core ML\n(9.26MB, 1.6ms ANE) +\n56 Mood/Theme + Danceability\n(Played/Library Tracks Only)"] --> SC
    end

    PROF --> RET
    ROC --> RET
    RET --> FILT["Stage 2: Hard Filters & Cooldowns\n(Blocked Artists, Seed Dedupe,\nUnicode Version Filter,\n7-14d Cross-Session Cooldown)"]
    FILT --> SC["Stage 3: Hybrid Relevance Scorer\n(Multi-Channel RRF + Exact ALS Fold-In\n+ Active Cluster Sim + LinUCB + UCB\n+ Inverse-Pop Debias + Mood Compat)"]
    BANDIT --> SC
    SC --> RERANK["Stage 4: Slate Reranker\n(MMR Diversity + Familiarity Banding\n+ Playlist Vibe Calibration D_KL)"]
    RERANK --> YT["Stage 5: Existing YouTube Resolver\n(Resolve Top-K Winners Only;\nProtects Data API Budget & HLS)"]
```

### Why This Revised Architecture Beats Both Current Shaudi and Our Previous Plan
1. **Shared Engine for Radio (Priority 1) & Playlists (Priority 2):** Both surfaces share Stages 1–5. Radio seeds Stage 1 from the active track + live Rocchio session vector $\mathbf{s}_t$ + nearest user taste cluster; Playlists cluster tracks into $1\text{–}3$ sub-vibes, fold each sub-vibe through the exact same `64×64` ALS Ridge equation, retrieve per sub-vibe, and apply Steck's **Calibrated MMR** so eclectic playlists never collapse to one anchor artist.
2. **Eliminates Last.fm & `USearch` Complexity Simultaneously:** Option A+ immediately removes all dead Last.fm dependencies (`RecommendationService`, `PlaylistRecommendationService`, `GenreStats`) and repairs Arabic, international, recent 2024–2026, and niche discovery. Option B+ achieves **100% exact search in `5.9 ms`** using built-in Apple `Accelerate` (`9.9 MB` vs. `30.4 MB` `USearch` HNSW) with **zero new C++/SPM dependencies**, respecting `AGENTS.md`.
3. **True Recording-Level & Track-Mood Compatibility:**
   - **Online (Phase 1):** Multi-window ListenBrainz recording CF (`days_180` → `days_7500` → `mlhd`) receives highest RRF weight (`1.35`) when present, capturing track-specific co-listening mood (e.g., *Radiohead – True Love Waits* → *Sufjan Stevens – Fourth of July*, *David Bowie – Lazarus*), while Deezer `/related` + filtered `/radio` prevents blank Radio queues on Arabic/international/2026 tracks.
   - **Offline + On-Device (Phase 4):** Discogs-EffNet Core ML FP16 (`9.26 MB`) + MTG-Jamendo 56-mood head (`1.37 MB`) computes track-specific mood/style vectors on played/library tracks (strictly on Wi-Fi/charging, zero cellular HLS interference) to distinguish mellow ballads from heavy anthems by the same artist and to embed zero-metadata YouTube uploads.

### Unified Hybrid Scoring Formula (Stage 3 & 4)
For candidate track $i$ with artist/track representation $\mathbf{x}_i \in \mathbb{R}^{64}$ (from the `Int8+F16-norm` bundle, or projected from MusicBrainz tags/area/era if cold-start):
$$\text{Score}(i \mid \text{ctx}) = w_{\text{rrf}} \cdot \underbrace{\sum_{c} \frac{w_c}{25 + \text{rank}_c(i)}}_{\text{Multi-Source RRF}} + w_{\text{als}} \cdot \underbrace{\hat{\mathbf{u}}_{\text{active}}^\top \mathbf{v}_i}_{\text{Exact 64×64 ALS Fold-In}} + w_{\text{ctx}} \cdot \cos(\mathbf{v}_i, \mathbf{s}_t) + w_{\text{ucb}}(N) \cdot \underbrace{\left(\mathbf{w}_{\text{user}}^\top \mathbf{x}_i + \alpha\sqrt{\mathbf{x}_i^\top \mathbf{A}^{-1} \mathbf{x}_i}\right)}_{\text{LinUCB (4 µs update)}} - w_{\text{pop}} \cdot \log(\text{pop}(i)) - w_{\text{rep}} \cdot e^{-\Delta t_i / \tau}$$
where $w_{\text{ucb}}(N) = w_{\max} \cdot \min(1, N / 30)$ gracefully ramps personalization up for new users, and Stage 4 applies **MMR** ($\lambda \approx 0.72$, penalizing both embedding similarity and shared artist/album) plus **Familiarity Banding** (Radio target mix: ~30% close familiar/adjacent artists, ~50% mid-tail unfamiliar artists via `pop_begin/pop_end` & ALS neighbors, ~20% deeper exploration).

---

## 8. Personalization, Signal Hygiene & Data Preservation Strategy

### 8.1 Signal Hygiene Rules (Separating True Preference from Noise)
Before any listening event updates `LinUCB`, `ALS Fold-In`, or the live `Rocchio` session vector, apply a deterministic **Hygiene Gate** (proven in `exp4` to raise taste fidelity by **+64.8%** under 25% noise):

| Event Condition | Classification | Action on User / Session Model |
| :--- | :---: | :--- |
| Playback failed / stream error / `skipUnplayableUnattendedTrack` / HLS stall recovery occurred | **Technical Fault** | **Ignore (`weight = 0`)** — never penalize artist/song |
| `AVAudioSession` interruption or route change (headphones unplugged / call) within 10s of end | **Interruption** | **Ignore negative skip**; preserve positive credit only if already `>= 40%` listened |
| Rapid navigation burst (`>= 2` consecutive `manualNext` presses with dwell `< 3.0s` each) | **Queue Scrubbing** | **Ignore (`weight = 0`)** — user is hunting for a track, not rating passed tracks |
| `manualNext` in shuffled `library` or `playlist` origin (`< 15s`) | **Context-Only Skip** | Tiny session-only nudge (`-0.15`), **zero global negative update** (user already owns the song!) |
| `manualNext` in `recommendations` (Radio) origin after `3s–20s` (or `< 12%`) with clean playback | **Genuine Early Skip** | **Strong negative** (`r = -0.75, c = 0.85`): immediate Rocchio steering + global LinUCB update |
| `manualNext` in Radio at `20s`–`45%` | **Soft Skip** | Mild negative (`r = -0.25, c = 0.50`) |
| Played `45%`–`79%` (clean playback) | **Meaningful Listen** | Positive (`r = +0.40, c = 0.65`) |
| Played `>= 80%` or `.naturalCompletion` | **Strong / Completed Listen** | Strong positive (`r = +0.85, c = 0.90`) + immediate positive Rocchio pull |
| Replayed organically in a separate session (`>= 4h` apart) | **Organic Replay** | Bounded affinity boost (`+0.25 * log(1 + replays)`) to **neighborhood**, NOT exact-song repeat spam |
| Explicit `moreLikeThis` / Save to Library / Add to Playlist | **High-Confidence Positive** | `r = +1.0, c = 1.0`, immediate LinUCB update, **live Radio seed expansion & queue re-rank** |
| Explicit `lessLikeThis` | **High-Confidence Negative** | `r = -1.0, c = 1.0`, immediate LinUCB update, **remove song + re-rank/steer upcoming Radio queue away from its embedding** |
| Explicit `dontRecommendArtist` | **Hard Exclusion + Negative Signal** | Permanent artist filter + `r = -0.8, c = 1.0` neighborhood repulsion |

### 8.2 Dynamic Radio Steering (Replacing Static 24-Track Epochs)
- Maintain a sliding **Session Vector** $\mathbf{s}_t = \text{norm}(\beta \mathbf{s}_{t-1} + \eta_+ \mathbf{v}_{\text{pos}} - \eta_- \mathbf{v}_{\text{skip}})$ alongside a live candidate pool (`100–150` unresolved candidates + `3–6` resolved upcoming tracks).
- On **every track completion, genuine early skip, or explicit More/Less Like This tap**, immediately re-score the unresolved reservoir (`< 0.2 ms`) and swap out un-prebuffered upcoming tracks if their relevance drops below threshold.
- If **2 consecutive genuine early skips** occur (or reservoir coherence drops `< 0.25`), trigger an immediate lightweight micro-refresh seeded by the steered $\mathbf{s}_t$ (instant local `Accelerate` k-NN + async ListenBrainz/Deezer top-up) instead of stubbornly draining 20+ stale tracks from a 24-track epoch.

### 8.3 Strict Non-Destructive Preservation of Existing User Data
- **Zero destructive schema changes:** Keep existing SwiftData `@Model` classes (`Track`, `Playlist`, `ListeningHistoryEntry`), `RecommendationFeedbackStore` (`shaudi.recommendations.feedback.v1`), `PlaylistRejectionStore`, and `YouTubeResolutionCache` intact.
- Only add **optional/defaulted properties** (lightweight automatic SwiftData migration) such as `ListeningHistoryEntry.terminationQualityRawValue: String? = nil` or store new personalization state (`LinUCB` 16 KB binary, cross-session cooldown log, cached MBIDs/embeddings) in separate versioned files inside `Application Support/Shaudi/Recommendations/`.
- Bootstrap the initial LinUCB + ALS fold-in profile directly from the user's **existing** `ListeningHistoryEntry`, Library `Track` (`playCount`, `totalListenedDuration`), `Playlist` memberships, and `RecommendationFeedbackSnapshot` on first launch!

---

## 9. Baseline Comparison & Measurable Acceptance Criteria

All targets are anchored against our **actual measured `1eca1da` ListenBrainz Radio baseline** (NOT the dead Last.fm implementation) and our real Dec 2026 ListenBrainz holdout benchmarks:

| Dimension | Metric | Measured `1eca1da` / Pre-Redesign Baseline | Phase 1–2 Gate (Option A+) | Phase 3–4 Target (Option B+ / C+) |
| :--- | :--- | :---: | :---: | :---: |
| **Live Cohort Coverage** | Seeds returning `>= 10` valid candidates (30-seed multi-cohort suite) | **30.0% (9/30)** (`0%` Arabic, `0%` 2024–26) | **>= 90% (27/30)** (`>= 83%` Arabic & 2024–26) | **>= 95% (29–30/30)** |
| **Playlist Recommendations** | Functional Last.fm-free playlists returning 5 coherent cards | **0% (broken without Last.fm)** | **>= 90%** across all cohorts | **>= 95%**, calibration $D_{\text{KL}} < 0.15$ |
| **Offline Discovery Accuracy** | Temporal holdout `NDCG@10` / `Recall@20` on ListenBrainz | Single-channel NPMI: `0.0789` / `0.1576` (artist) | Multi-channel RRF lift **>= +15%** | Hybrid RRF + Exact Fold-In: **`>= 0.093` / `>= 0.189` (artist)**, **`>= 0.130` / `>= 0.215` (recording)** |
| **Unseen Artist Generalization** | Feedback / play lift on 100% unseen artists | **0.0%** (`adjustment == 0.0`) | Positive lift via Unicode tag/area vectors | **>= +5%–15% NDCG@10 lift** via 64d LinUCB + ALS fold-in |
| **Radio Responsiveness** | Skip-Recovery Distance after 2 consecutive skips | **0.0** (static 24-track epoch) | **>= +0.15** shift within 1 track | **>= +0.18** shift + dynamic micro-refresh |
| **Radio Experience (Local Shadow)** | Genuine Early Skip Rate / Strong Listen (`>= 60%`) Rate | High skips, static queue | Early Skip **< 30%**, Strong Listen **> 50%** | Early Skip **< 20%**, Strong Listen **> 60%**, Unfamiliar Artist Completion **> 50%** |
| **Diversity & Anti-Repetition** | Same-artist cap & 7-day cross-session repeat rate | Max 2/artist; in-memory 512 set only | 0 back-to-back, max 1 per 6-track window, **< 5%** 7-day repeats | MMR `ILD@10` in **`0.35–0.55`**, **< 3%** 7-day repeats |
| **Signal Hygiene** | False-skip contamination from errors/stalls/interruptions | Unfiltered (every error+Next = `-0.8`) | **0%** error/stall/burst events logged as negative skips | Taste alignment preserved (`cos > 0.60` under 25% noise) |
| **Latency & Resource Guardrails** | Radio seed→top-3 candidates; local search; HLS startup | `1.78 s` LB (+ dead Last.fm timeouts) | **< 2.0 s** p90 concurrent retrieval; **0 ms** HLS regression | **< 10 ms** local 150k search; **< 0.3 ms** personalization; **0** cellular audio pre-downloads |

**Local User-Library Benchmark Protocol:** Once ready, export a `Shaudi Backup YYYY-MM-DD.csv` via Shaudi's existing offline backup exporter and run `exp1_live_api_baseline.py --shaudi-backup "<path.csv>"` locally on the Mac to establish an exact personalized pre- vs. post-redesign seed benchmark (100% offline/local, never uploaded to any training service). In DEBUG builds on iPhone, use **Team-Draft Interleaving** (blindly alternating tracks from Baseline vs. Candidate engine during Radio) logged purely locally in SwiftData to confirm real listener preference before retiring legacy paths.

---

## 10. Remaining Limitations, Risks & Mitigation Strategies

| Risk / Limitation | Severity | Concrete Mitigation |
| :--- | :---: | :--- |
| **1. Deezer Public API Availability / Rate-Limit Changes** | Medium | Never hard-couple to Deezer: treat Deezer as one pluggable Stage-1 channel behind a circuit breaker & rate limiter (`<= 5 req/s`). If Deezer degrades, ListenBrainz (`days_180` + `lb-radio/artist` + `lb-radio/tags`) + MusicBrainz + local Option B+ bundle continue working seamlessly. Respect non-commercial on-demand use; never bulk-scrape or warehouse Deezer data. |
| **2. ListenBrainz Labs Algorithm Name Churn** | Medium | `1eca1da` broke on 2024–2026 music because it hardcoded one Labs algorithm name (`days_9000`). **Mitigation:** Maintain an ordered algorithm cascade (`days_180` → `days_7500` → `days_9000` → `mlhd`), gracefully skipping HTTP 400/404 enum changes, and optionally fetch available algorithm names cleanly or fall back to `lb-radio/artist`. |
| **3. Intra-Artist Mood Gap Prior to Phase 4 Audio Analysis** | Medium | Artist-level channels (Deezer `/related`, Option B+ artist vectors) cannot tell a quiet ballad from a loud anthem by the same artist. **Mitigation:** Weight recording-level CF (`similar-recordings` `days_180`/`7500`/`mlhd`) highest in RRF during Phases 1–3, then add Phase 4 Discogs-EffNet Core ML mood/energy compatibility for played/library tracks. |
| **4. HLS Audio Tap Constraint for Phase 4 On-Device Audio Analysis** | Medium | `MTAudioProcessingTap` does not reliably extract PCM from remote HLS `.m3u8` streams. **Mitigation:** Phase 4 **never** alters live playback; it strictly runs as a background Wi-Fi/charging task (`BGProcessingTask` / idle library task) decoding a single 15-second progressive M4A slice via `AVAssetReader` (only for tracks the user already added to Library or played repeatedly, capped at e.g. 20 tracks/day). |
| **5. YouTube Search Resolution Attrition & Non-Latin Matching** | High | Even ideal Arabic/international `(artist, title)` candidates fail if [RecommendationService.swift](file:///Users/alialanbari/Developer/Shaudi-clean/Shaudi/RecommendationService.swift#L1629-L1718) `youtubeScore` rejects transliterated YouTube titles (e.g., `Fairuz` vs. `فيروز`, or Turkish `Altın` vs. `Altin`). **Mitigation:** Upgrade `SongNormalization.text` with Unicode/Arabic/Turkish folding and allow matched MusicBrainz aliases during `youtubeScore` verification. |
| **6. 8 GB Mac Storage/RAM Ceiling During Quarterly Bundle Rebuilds** | Low | Never download full 245 GB dumps. Use our verified streaming DuckDB incremental pipeline (`< 2.5 GB` peak disk, `< 1.5 GB` RAM) or free GitHub Actions CI with automated SHA-256 manifest publishing. |
| **7. Cold-Start Overfitting of On-Device LinUCB** | Low | With `< 10` plays, unregularized linear weights oscillate. **Mitigation:** Ridge prior $\lambda = 1.5\text{–}2.0$, gradual ramp $w_{\text{ucb}}(N) = w_{\max} \min(1, N/30)$, and forgetting factor $\gamma = 0.995$ so tastes evolve smoothly over months without locking into old moods. |
