# Shaudi Recommendation System: Revised Phased Implementation Plan

**Date:** December 18, 2026  
**Companion Report:** [`independent-architecture-review.md`](independent-architecture-review.md)  
**Scope:** Concrete, dependency-ordered roadmap from current Phase 3.2 hardening through Dedicated Radio, Recording-Level Sparse Neighbor Graph, and Optional Deferred Acoustics—with explicit Go/No-Go gates protecting playback at every step.

---

## Architecture & Scope Invariants (Apply to Every Phase)

1. **Playback Wins Every Conflict:** Zero recommendation work blocks Play, Next, Retry, Seek, HLS startup, or prepared-next. Existing `YouTubeHLSAudio`, manual queues, shuffle/repeat, and authoritative duration logic remain untouched.
2. **Surface Isolation:** Dedicated Radio tuning (`RadioTuningPolicy`) applies **exclusively** to Dedicated Radio. Ordinary Search (`SearchView.swift`) and Playlist Recommendations (`PlaylistRecommendationService.swift`) are never altered by Radio sliders or presets.
3. **Zero Recurring Cost & Local Privacy:** Only CC0 MetaBrainz datasets and keyless on-demand provider calls; personal listening history and taste vectors never leave the iPhone.
4. **Zero New Third-Party Dependencies:** Built strictly on Apple frameworks (`Foundation`, `Accelerate`, `SQLite3`, `CryptoKit`, `Compression`, `Network`, `SwiftData`).
5. **Safe QA Discipline:** Never run destructive tests against personal SwiftData stores or banner artwork; always verify physical-device performance on Ali's iPhone 14 Pro Max and Veda's iPhone 16 in Release builds before flipping feature flags on by default.

---

## Phase 3.2-Hardening: Fix Integration Bugs, Remove Redundant LinUCB & Verify Playback

**Depends on:** Claude's in-progress Phase 3.2 merge to `main`.  
**Goal:** Make the existing Phase 3.1 `150k` artist bundle genuinely accurate, fast, and playback-safe before building Dedicated Radio UI or new models.

### Concrete Deliverables
1. **Fix ALS Fold-In Space Mismatch (`RecommendationHybrid.swift`):**
   - Score `taste.interests` (exact ALS folded-in vectors) using `dot(interest.vector, model.factor(row:))` (preserving `scales[row]`), keeping `unitVector(row:)` strictly for `seedCloseness` and `avoid`.
2. **Drop Redundant Per-Artist `LinUCB` (`RecommendationTaste.swift`, `RecommendationHybrid.swift`):**
   - Remove `LinUCBState` (eliminating 65 pure-Swift Cholesky factorizations/song, 150 actor hops/fill, off-policy 300-play replay bias, and double-counting of artist history).
   - Upgrade `RecommendationBundle.solveSymmetric` to single-call LAPACK `dposv_` (`-DACCELERATE_NEW_LAPACK`).
   - Upgrade `RecommendationSessionSteering` with **64-d unit-vector Rocchio steering** alongside existing tag steering (`< 0.05 ms` per outcome).
3. **Eliminate 6-Call Live Deezer Fan-Out (`RecommendationHybrid.swift`):**
   - Remove `neighbourEntries`'s 6 parallel live `DeezerRecommendationClient().tracks(byArtistNamed:)` network requests (eliminating up to `1.2 s` serial latency and Deezer rate-limit risk). Use the artist bundle strictly for fast local reranking + cold-start fallback until Phase 4.2 adds the zero-network local recording graph.
4. **Harden Playback Priority & Batch Actor Reads (`PlaybackManager.swift`, `RecommendationEngine.swift`, `RecommendationResources.swift`):**
   - Extend `RecommendationPlaybackActivity.isStarting` → `isAudioCritical` covering `.resolving`, `.loading`, `.buffering`, manual seek, and retry-in-place.
   - Batch `RecommendationCooldownStore.fatigue` into a single actor call for the entire shortlist (`1` hop instead of `120`).
   - Add `RecommendationBundleManager` memory-pressure / `isAudioCritical` deferral around extraction and SQLite open.

### Phase 3.2-Hardening Go / No-Go Gate
- **Unit Tests:** All existing `ShaudiTests` + new deterministic tests verifying exact ALS dot-product norm parity, dual-space Rocchio 2-skip shift, zero live Deezer fan-out from hybrid, and `isAudioCritical` cancellation.
- **Physical-Device Playback Gate (Release build, iPhone 14 Pro Max & iPhone 16, Wi-Fi + Cellular, `n >= 20` paired runs):**
  - Cached/prepared-next delta `<= +20 ms` median vs. Phase 2.
  - Fresh cellular HLS startup delta `<= +100 ms` median / `<= +250 ms` p95 vs. Phase 2.
  - Local hybrid scoring latency **`<= 10 ms` p95**; incremental dirty RSS **`<= 6 MB`**; zero audio underruns or UI hitches.
- **No-Go Action:** Keep `RecommendationHybridMode` default `.off` until physical-device gate passes.

---

## Phase 3.3: Dedicated Radio Surface, Shrinkage-Calibrated Fusion & Greedy Sequencing

**Depends on:** Phase 3.2-Hardening passing physical-device gate.  
**Goal:** Ship Dedicated Radio with transparent, always-effective controls and calibrated scoring, while keeping ordinary Search and Playlists 100% unchanged.

### Concrete Deliverables
1. **Shrinkage-Calibrated Masked Scorer (`RecommendationEngine.swift` / `RecommendationHybrid.swift`):**
   - Convert every available channel (live recording RRF, live artist RRF, artist ALS seed closeness, artist ALS taste dot-product, semantic metadata) to outlier-robust `[0, 1]` MAD-sigmoid scores within the candidate pool (`<= 150` items).
   - Combine via masked weighted average with prior shrinkage ($\tau = 0.25$) so missing catalog/tag signals remain strictly neutral without inflating sparse candidates.
2. **Greedy Flow-Aware MMR Sequencer (`RecommendationSelector`):**
   - Separate relevance ranking from ordering; add lightweight `Flow(i, prev)` continuity term, familiarity/novelty selection policy gated by a relevance floor (no hard quotas), and dynamic MMR $\lambda \in [0.56, 0.86]$ + artist window `4–8`. Never reorder prepared-next or manual queue entries.
3. **Dedicated Radio Tuning Policy & UI (`RadioTuningPolicy`, Dedicated Radio Sheet):**
   - **4 Presets:** `Balanced` (default), `Same Vibe`, `Discovery`, `Personal`.
   - **3 Primary Controls:** `Seed Focus ↔ My Taste`, `Familiar ↔ Discover New`, `Musical Variety`.
   - **Collapsed Advanced Drawer:** `Track Context ↔ Artist Neighborhood`, `Adaptive Steering` toggle, `Learn from this station` toggle (blocks persistent `RecommendationTasteStore` writes while keeping session-local steering and normal playback history intact), `Reset Defaults`, and honest live **Capability Status** badge.
   - Surface isolation tests proving `SearchView` and `PlaylistRecommendationService` never read `RadioTuningPolicy`.

### Phase 3.3 Go / No-Go Gate
- **Automated Gate:** Surface-isolation tests pass; setting `Seed Focus ↔ My Taste = 0` produces zero taste influence; `Learn from this station = false` produces zero writes to `taste.json`; all-presets produce valid non-empty slates even offline or without bundle.
- **Blinded Human Listening Gate (15–20 diverse seeds, Phase 2 vs. Phase 3.3):** Phase 3.3 `Balanced` matches or beats Phase 2 on overall preference, `Same Vibe` vs. `Discovery` produces clearly audible variety/novelty separation without off-vibe drops, and 2 early skips audibly steer within 1–2 tracks.

---

## Phase 4.1: Offline Recording-Level Sparse Neighbor Graph Bundle (`rec_graph_v1`)

**Depends on:** Phase 3.1 pipeline (`tools/rec-bundle-builder/`). Can be built offline in parallel with Phase 3.3!  
**Goal:** Deliver the single largest song-level recommendation accuracy upgrade (`3.4×` better next-track precision than artist-only ALS) via an `O(1)` precomputed sparse neighbor graph—requiring **zero** full-catalog scans on iPhone.

### Concrete Deliverables
1. **Fix Offline Temporal Evaluation Harness First (`tools/rec-bundle-builder/`):**
   - Split strictly on `listened_at` (never dump date), filter backfilled imports (`created - listened_at > 48h`) and burst bots from evaluation folds, and add both **All-Track** and **Cross-Artist Next-Track** benchmarks.
2. **Stream 30–60 Days of Organic ListenBrainz Spark Incrementals (M2 8 GB or Windows i9 / 32 GB):**
   - Extract strictly organic listens (`created - listened_at <= 48h`), deduplicate consecutive `A→A` replays, join `recording_msid` from `listenbrainz-feedback-dump` to unlock positive love signals, and canonicalize recording MBIDs via MusicBrainz `recording` redirects/metadata.
   - Measure coverage-vs.-size curve at `100k`, `200k`, and `300k` recordings; select the knee (target **`150k–250k` recordings**, `~10–16 MB` compressed `.tar.zst`).
3. **Build Cross-Artist-Balanced Sparse Top-24 Graph (`rec_graph.csr` + `rec_meta.sqlite`):**
   - Fuse `Recording BM25-ItemKNN` + `Session Co-Occurrence (NPMI, 30-min gap, window ±3)` offline.
   - Cap each recording's Top-24 neighbor list to **≤ 4 same-artist tracks + ≥ 20 cross-artist tracks** (defeating the 39.4% album-order trap!).
   - Pack compactly: `offsets` (`uint32[N+1]`) + `edges` (`uint32 target_id + uint8 quantized_weight` = `5 B/edge` → `120 B/recording` = `24 MB` raw / `~11 MB` zstd at `200k` tracks), plus `rec_meta.sqlite` (`rec_row_id`, `recording_mbid`, `artist_row_id` linking into Phase 3.1 `catalog.sqlite`, `norm_title`, display `title`).
   - Versioned `manifest.json` with SHA-256 checksums, independent unpack verifier, and standalone Swift `O(1)` lookup verifier.

### Phase 4.1 Go / No-Go Gate
- **Offline Accuracy Gate (Leak-Free Strict `listened_at` Temporal Split):**
  - Cross-artist next-track `HR@10` and `MRR@20` beat Artist-Only ALS by **`>= +25%`** and match/beat standalone `Recording BM25-ALS 128d`.
  - Unseen recording discovery `NDCG@10` beats `Recording BM25-ALS 64d` by **`>= +50%`**.
  - Seed hit rate across our 30-seed benchmark + real organic test sessions documented transparently (with cold-start live fallback for uncovered 2026 releases).
- **Bundle Size Gate:** Compressed `.tar.zst` `<= 18 MB` (combined with artist bundle `<= 42 MB` Wi-Fi download, `<= 80 MB` unpacked).

---

## Phase 4.2: On-Device Sparse Recording Graph Integration & Optional Acoustic Pacing

**Depends on:** Phase 4.1 Go gate + Phase 3.3 live.  
**Goal:** Wire the `O(1)` local recording neighbor graph into Dedicated Radio Stage 1 retrieval and Stage 4 flow scoring, giving instant song-specific cross-artist recommendations even offline or under poor cellular reception.

### Concrete Deliverables
1. **Optional Secondary Bundle Download (`RecommendationBundleManager`):**
   - Support independent optional installation/removal of `rec_graph_v1` (Wi-Fi-only, SHA-256 verified, atomic swap, silent fallback to Phase 3.3 if absent/corrupt).
2. **`O(1)` Local Recording Graph Channel (`RecommendationRecordingGraph.swift`):**
   - Memory-map `rec_graph.csr`, resolve seed song via `recording_mbid` → normalized `(artist_norm, base_title_norm)` with conservative live/remix/acoustic variant preservation, retrieve Top-24 neighbors in **`< 0.5 ms`** (zero network, zero full scan!), and fuse into Stage 1 alongside ListenBrainz `days_180` + Deezer.
   - Use shared graph edges to enrich Stage 4 `Flow(i, prev)` sequencing!
3. **(Strictly Optional Polish — Only If Measurably Helpful):** Append `~2 MB` AcousticBrainz median-filtered `(bpm_u8, loudness_u8, danceability_u8)` columns strictly for matched pre-2022 recordings inside `rec_meta.sqlite` as a tiny invisible pacing tie-breaker (zero user slider, zero penalty when missing).

### Phase 4.2 Go / No-Go Gate
- **Physical-Device Playback Gate (Release build, iPhone 14 Pro Max & iPhone 16):**
  - Local graph lookup **`<= 1.0 ms` p95**; total local recommendation compute **`<= 15 ms` p95**; combined incremental dirty RSS **`<= 10 MB`**.
  - Zero regression on cached/prepared-next (`<= +20 ms`) or fresh cellular HLS (`<= +100 ms` median).
  - Offline airplane-mode Radio continues generating coherent song-level candidates from any covered seed!
- **Blinded Human Listening Gate:** Clear preference win over Phase 3.3 on intra-artist mood seeds (e.g., *Radiohead – True Love Waits* vs. *Bodysnatchers*) and cross-artist flow.

---

## Phase 5 (Deferred / Strictly Optional Lab Track): Discogs-EffNet Seed-Mood Tagger

**Depends on:** Phase 4.2 live AND explicit user evidence that zero-metadata Library songs or intra-artist mood mismatches remain an actual listening pain point.  
**Status:** **DEFERRED — DO NOT BUILD NOW.**

### Why Deferred & Entry Criteria
- Because unheard YouTube candidates cannot be downloaded for analysis, on-device audio ML can only tag locally played/Library seeds (e.g., mapping predicted 56 MTG-Jamendo moods / 400 Discogs styles into MusicBrainz tag queries for zero-metadata YouTube uploads).
- **Mandatory Entry Gate Before Writing Production Code:**
  1. Verify CC BY-NC-SA 4.0 license/attribution compliance and authorized local audio access (never tapping live HLS or re-downloading streams).
  2. Benchmark the **complete end-to-end iPhone pipeline** (`AVAssetReader` 15–30s chorus-centered decode + resample to 16 kHz + `vDSP` log-mel + Core ML FP16 ANE inference + thermal/battery delta) on both physical iPhones (`<= 250 ms`/track, zero thermal jump, strict Wi-Fi + charging + idle + `!isPlaying` gate).
  3. Prove `>= 0.99` numerical parity against Essentia ONNX on 20 real multi-genre tracks and measurable human listening lift on zero-metadata Library seeds.
