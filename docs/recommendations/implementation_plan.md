# Shaudi Recommendation System Redesign: Detailed Phased Implementation Plan

> [!IMPORTANT]
> **Status:** Proposal for review only. No production code in `/Users/alialanbari/Developer/Shaudi-clean` has been modified. Every phase is independently shippable, testable via Swift unit/integration tests (without iOS Simulator), and preserves 100% of existing Library tracks, Playlists, Listening History, and Feedback data.

---

## Guiding Architecture & Engineering Rules

- **Strict Preservation:** Existing SwiftData models (`Track`, `Playlist`, `ListeningHistoryEntry`), `RecommendationFeedbackStore`, `PlaylistRejectionStore`, and `YouTubeResolutionCache` remain non-destructively migrated.
- **Zero HLS Cellular Regression:** `YouTubeHLSAudio` (`b0792d1`) and playback startup paths remain untouched; recommendation work never fetches audio of unheard tracks or blocks playback start.
- **Zero Third-Party Dependencies for Phases 0–3:** Uses only Apple built-in frameworks (`Foundation`, `Accelerate`, `SwiftData`, `CryptoKit`, `Network`, `SQLite3`) plus `CoreML`/`AVFoundation` in optional Phase 4. Keeps `Package.resolved` clean (`YouTubeKit` only).
- **Priority Order:** Radio first (Phase 1), Playlist Recommendations second on the same shared engine (Phase 2), Offline Multi-View Bundle + Exact ALS Fold-In + LinUCB third (Phase 3), Optional Discogs-EffNet Core ML Track-Mood Engine fourth (Phase 4).

---

## Phase 0: Local Evaluation Harness & Personal Benchmark Baseline

**Goal:** Lock down repeatable, objective quality metrics before changing production code.

### Deliverables
1. **Local Benchmark Runner (Python/Swift CLI outside app bundle):**
   - Formalize our 30-seed multi-cohort fixture (`Mainstream Western`, `Arabic/MENA` Latin + Arabic script, `International`, `2024–2026 Recent`, `Niche/Underground`) + 5 eclectic multi-vibe playlists.
   - Support `--shaudi-backup "<Shaudi Backup YYYY-MM-DD.csv>"` so you can run the benchmark locally against your actual exported Shaudi Library and Playlists (100% local, zero external upload).
2. **Deterministic Swift Test Fixtures (`ShaudiTests/`):**
   - Add mock-transport tests encoding our exact acceptance gates:
     - Multi-recording MusicBrainz disambiguation (`matches.count > 1` resolves instead of failing).
     - Arabic/Turkish Unicode normalization (`فيروز`, `Altın Gün` vs. `Altin Gün`).
     - Zero Last.fm requests issued during Radio, Playlist recommendations, or Genre enrichment.
     - Signal Hygiene (playback error / HLS stall / interruption / rapid Next burst never registers as negative skip).
     - Dynamic Radio steering (2 early skips shift next candidate away from skipped cluster).

**Exit Gate:** Baseline JSON metrics recorded for `1eca1da` (both 30-seed suite and optional local `Shaudi Backup.csv`).

---

## Phase 1: Option A+ — Last.fm-Free Shared Engine Core & Dynamic Radio Redesign

**Goal:** Deliver an immediate, dramatic Radio quality upgrade with **0 MB bundle download**, **0 mandatory Last.fm calls**, full international/Arabic/2024–2026 coverage, clean signal hygiene, and responsive live session steering.

### 1.1 Eliminate Mandatory Last.fm & Upgrade Identity Normalization
- **`Shaudi/RecommendationService.swift` (`SongNormalization`):**
  - Upgrade `SongNormalization.text(_:)` with Unicode-safe Arabic normalization (alef variants `أإآ→ا`, teh marbuta `ة→ه`, alef maksura `ى→ي`, tatweel/diacritic stripping) and Turkish dotless-i folding (`ı→i`, `İ→i`).
  - Allow resolved artist aliases during `youtubeScore(_:target:)` matching so Arabic/international candidates resolve reliably on YouTube without false rejects.
- **`Shaudi/LastFMRecommendationService.swift`:**
  - Remove Last.fm from default `RecommendationService`, `PlaylistRecommendationService`, and `PlaybackManager.genreTagService` initialization paths (either delete unused Last.fm wiring cleanly or keep strictly opt-in behind an explicit user key setting if desired—default **disabled**).

### 1.2 Shared Multi-Channel Open Candidate Retrieval
Create a focused, clean engine module (avoiding needless service/repository abstraction bloat):
- **`Shaudi/ListenBrainzRecommendationService.swift` (Upgrade):**
  - Replace single hardcoded `days_9000` with an ordered recording-CF cascade: `days_180` → `days_7500` → `days_9000` → `mlhd` (`session_based_mlhd_session_300_contribution_5_threshold_15_limit_50_skip_30`), preserving actual normalized Labs `score` and extracting `artist_credit_mbids`.
  - Add auth-free endpoints verified live:
    - `api.listenbrainz.org/1/lb-radio/artist/{artistMBID}` (`mode=medium/hard`, `pop_begin`/`pop_end` popularity banding).
    - `api.listenbrainz.org/1/lb-radio/tags` + `labs/tag-similarity/json` (for cold-start scene/tag retrieval).
    - `labs/similar-artists/json` and `labs/bulk-tag-lookup/json` (replaces Last.fm tags).
    - `api.listenbrainz.org/1/metadata/recording/` & `/1/metadata/artist/` (zero auth; returns tags, area, begin year, and streaming URL relations).
- **`Shaudi/MusicBrainzRecommendationService.swift` (Fix & Expand):**
  - Fix the `guard matches.count == 1` blackout (`L306`): when multiple exact `score >= 95` recordings match, disambiguate deterministically (prefer non-video studio recording, earliest/canonical release, or return top 3 MBIDs to try against ListenBrainz).
  - Add cached artist lookup (`/ws/2/artist/{mbid}?inc=aliases+tags+genres+artist-rels` and search fallback for non-Latin scripts like `فيروز`) returning canonical MBID, Latin/multilingual aliases, `area` (country), active decade, curated genres, and collaborator MBIDs.
- **`Shaudi/DeezerRecommendationClient.swift` (New, Lightweight Keyless Client):**
  - Polite rate-limited (`<= 4 req/s`) + circuit-breaker-protected client calling `api.deezer.com`:
    - `/search/track` & `/search/artist` (trying canonical name + MusicBrainz Latin aliases for non-Latin scripts).
    - `/artist/{id}/related` + `/artist/{id}/top` (sampling tracks 2–5 as well as #1 to avoid mega-hit collapse) + seed-artist-filtered `/artist/{id}/radio`.
  - Strictly on-demand personal queries with short ephemeral in-memory session cache (no bulk catalog warehousing).

### 1.3 Shared Hybrid Scorer, RRF, MMR & Cross-Session Cooldown
- **`Shaudi/RecommendationEngine.swift` (New Shared Core):**
  - Runs Stage 1 channels concurrently via Swift `async let` (target p90 `< 1.8 s`).
  - Fuses channels via **Reciprocal Rank Fusion (RRF)**:
    - Recording-level CF (`lb_rec_180d`: `1.35`, `lb_rec_7500/9000/mlhd`: `1.15`)
    - Artist/Scene CF (`lb_radio_artist`: `1.00`, `deezer_radio_nonseed`: `0.95`, `deezer_related_artists`: `0.90`, `lb_radio_tags`: `0.75`)
    - Multi-channel consensus naturally rises to the top!
  - Builds a lightweight **Option A+ Semantic Metadata Vector** (Unicode curated genres + area/country + era decade + tag overlap) so explicit feedback (`More/Less Like This`) and implicit listens generalize across unseen artists immediately even before Phase 3's dense bundle!
  - Implements **MMR Slate Reranking** ($\lambda = 0.72$, penalizing tag/artist similarity + same-artist window of 6 tracks + zero back-to-back artists) + **Familiarity Banding** (reserving >= 40–60% unfamiliar non-Library artists in Radio).
  - Persists a compact **Cross-Session Cooldown Store** (`Application Support/Shaudi/Recommendations/cooldown.json`, 7–14 day exponential decay per song identity and 24-hour artist fatigue).

### 1.4 Signal Hygiene & Dynamic Radio Steering
- **`Shaudi/ListeningHistory.swift` & `Shaudi/PlaybackManager.swift`:**
  - Add non-destructive optional signal metadata on `ListeningHistoryEntry` (e.g., `signalHygieneFlagsRawValue: Int = 0`: `hadPlaybackError`, `hadStallRecovery`, `hadAudioInterruption`, `wasRapidNavigationBurst`, `wasUnattendedUnplayableSkip`).
  - Track rapid `manualNext` timestamps (`< 3.0s` consecutive taps) in `PlaybackManager` to tag scrubbing bursts cleanly.
  - Upgrade `PlaybackManager.recordRecommendationFeedback(_:for:)` so:
    - `.moreLikeThis` immediately updates the live session state, re-ranks the Radio reservoir, and triggers background seed expansion.
    - `.lessLikeThis` removes the song AND shifts the live session vector away from its style/artist neighborhood, immediately pruning misaligned un-prebuffered upcoming tracks.
- **`Shaudi/RecommendationRadioState.swift`:**
  - Replace rigid static `epochLength = 24` draining with a sliding **Rocchio Session State** (`sessionProfile`, `consecutiveGenuineSkips`, `coherenceScore`).
  - Re-score the unresolved reservoir on every completion/skip/feedback (`< 1 ms`), and trigger an automatic micro-refresh after **2 consecutive genuine early skips** (never stalling current playback or touching HLS!).

**Phase 1 Verification Gate:**
- Build succeeds (`xcodebuild` clean); all existing + new `ShaudiTests` pass.
- Live 30-seed benchmark hits `>= 90%` (`>= 83%` Arabic & 2024–2026) with zero Last.fm calls and `< 2.0 s` p90 latency.
- Local Team-Draft Interleaving / blind listening check confirms clear Radio improvement over `1eca1da`.

---

## Phase 2: Playlist Recommendations Unification & Unicode `GenreStats`

**Goal:** Restore and dramatically upgrade Playlist Recommendations on the exact same shared engine, and replace broken Last.fm genre tagging.

### Deliverables
1. **`Shaudi/PlaylistRecommendationService.swift`:**
   - Replace `LastFMRecommendationService.similarTracks` with `RecommendationEngine`.
   - Upgrade `PlaylistVibeProfile`: instead of round-robin picking 5 anchors by artist count, cluster playlist tracks into **1–3 coherent sub-vibes** (using MusicBrainz genres/tags/area in Option A+, upgrading seamlessly to 64d embeddings in Option B+), retrieve candidates per cluster, and apply **Steck's Calibrated MMR** so the 5 surfaced cards match the playlist's true vibe mixture while penalizing artists already saturated in the playlist.
   - Preserve existing SwiftData `playlist.recommendationPoolData`, `PlaylistRejectionStore`, and "Find More" official-search behavior.
2. **`Shaudi/GenreStats.swift` & `Shaudi/PlaybackManager.swift`:**
   - Replace `genreTagService = LastFMRecommendationService()` with a `ListenBrainz/MusicBrainz` tag fetcher (`labs/bulk-tag-lookup` + MusicBrainz curated genres).
   - Remove the 38-genre ASCII-stripping bottleneck (`[^a-z0-9]+`) in `GenreTagNormalizer`; preserve Unicode script tags (`\p{L}\p{N}`) and support MusicBrainz's full curated genre taxonomy while keeping clean display grouping for `ListeningStatsView` / `ShaudiWrappedView`.

**Phase 2 Verification Gate:**
- 100% Last.fm-free Playlists generate 5 relevant, vibe-calibrated cards on Western, Arabic, international, recent, and eclectic multi-vibe playlists.
- `ShaudiTests/PlaylistRecommendation*Tests.swift` and `WrappedStatsTests.swift` updated and passing.

---

## Phase 3: Option B+ — Offline Multi-View Embedding Bundle, Exact ALS Fold-In & On-Device LinUCB

**Goal:** Add sub-10ms offline-trained global music intelligence (~150k artists), exact 64×64 on-device ALS fold-in (+54% NDCG over naive centroids), multi-interest clustering, and microsecond LinUCB personalization that generalizes instantly to 150,000+ unseen artists.

### 3.1 Reproducible Offline Training Pipeline (`tools/rec-bundle-builder/`, outside iOS target)
- Streaming Python/DuckDB/Implicit build script runnable either on MacBook Pro M2 (`< 2.5 GB` peak disk, `< 2 GB` RAM, ~5 min) OR automated quarterly via free GitHub Actions CI:
  1. Stream 14–30 daily `listenbrainz-spark-dump-*-incremental.tar` files (+ optional 2–3 `mlhdplus-partial` shards), aggregating `(user_id, artist_mbid, count)` and session co-occurrence via DuckDB, deleting each raw tar immediately.
  2. Stream `musicbrainz/json-dumps/LATEST/artist.tar.xz` (`2 GB`) + `area.tar.xz` (`34 MB`) + `listenbrainz-feedback-dump` (`93 MB`) for global genres, tags, multilingual aliases, `area`, lifespan era, and `artist-rels` (crucial for Arabic/international coverage beyond ListenBrainz's Western skew!).
  3. Train `Implicit BM25 + Weighted ALS (64d)` on top ~150k active artists, compute `Y^T Y` (`64×64` Float64 = `32 KB`), fit a Ridge projection from MusicBrainz `TF-IDF(genres+tags+area+era+rels)` → `64d` ALS space to embed low-scrobble international/cold-start artists into the **same** latent space.
  4. Export compact versioned artifact (`~18–22 MB` `.tar.zst` on GitHub Releases + `manifest.json` with SHA-256):
     - `artist_factors.i8` (`9.6 MB`) + `artist_norms.f16` (`0.3 MB`) + `als_yty.f64` (`32 KB`) + `tag_projector.f32` (`0.5 MB`) + `catalog.sqlite` (`~9 MB`).

### 3.2 Automatic Wi-Fi Versioned Bundle Manager (`Shaudi/RecommendationBundleManager.swift`)
- Uses `NWPathMonitor` / `URLSessionConfiguration` (`allowsExpensiveNetworkAccess = false`, `allowsConstrainedNetworkAccess = false`) to check `manifest.json` and download updates **strictly on Wi-Fi**.
- Verifies `CryptoKit.SHA256` digest before atomically swapping the active bundle directory; cleans up previous version; falls back silently and cleanly to Option A+ whenever no bundle is installed yet.
- Exposes a minimal status/manual-check row in `SettingsView.swift` (version, last updated, size on disk, optional "Update Now on Wi-Fi").

### 3.3 Native Apple `Accelerate` Vector Engine, Exact ALS Fold-In & LinUCB (`Shaudi/RecommendationLatentModel.swift`)
- **Chunked `Int8`→AMX Exact Cosine Search:** Memory-maps (`Data(contentsOf:options:.mappedIfSafe)`) `artist_factors.i8` (`9.6 MB`) and scans 150k artists in **`~6–10 ms`** using a 1 MB scratch buffer (`vDSP_vflt8` + `cblas_sgemv`) — **100% exact recall, 0 external SPM dependencies**.
- **Exact On-Device ALS Ridge Fold-In:** Solves `(Y^T Y + Σ c_i v_i v_i^T + λI) u = Σ (1+c_i) v_i` using `LAPACK sposv_` (`< 0.2 ms`) for both user taste clusters (`K = 3..8` greedy/k-means clusters over positive library + history) and Playlist sub-vibe centroids!
- **On-Device LinUCB Contextual Bandit (`16.2 KB`):** Persists `(A_inv, b, eventCount)` locally in `Application Support/Shaudi/Recommendations/bandit.bin`. Performs `4 µs` rank-1 Sherman-Morrison updates on every hygienic play, skip, or explicit feedback tap, with gradual cold-start ramp `min(1, N/30)` and exponential forgetting $\gamma = 0.995$.
- **Cold-Start Artist Synthesis:** Any 2026 artist absent from `catalog.sqlite` projects its live MusicBrainz genres/tags/area through `tag_projector.f32` into the exact same 64-dim space so LinUCB & Rocchio still score and steer it seamlessly!

**Phase 3 Verification Gate:**
- Offline bundle build completes within `< 2.5 GB` peak disk and `< 2.2 GB` peak RAM on M2 8 GB; `Int8` fold-in recovers `>= 98%` of server FP32 ALS Recall@20.
- Swift unit tests prove: (1) tapping "More Like This" on Artist A immediately boosts unseen neighboring Artist B; (2) skipping 2 tracks steers local k-NN away within 1 track; (3) missing/corrupt bundle falls back cleanly to Option A+ with zero crashes.

---

## Phase 4: Option C+ — Optional On-Device Track-Level Acoustic & Mood Engine (Discogs-EffNet Core ML)

**Goal:** Solve the two final frontiers that collaborative/artist data alone cannot reach: **intra-artist track mood variance** (*True Love Waits* vs. *Bodysnatchers*) and **zero-metadata YouTube-native cold-start tracks** (unreleased tracks, regional/bedroom uploads missing from MusicBrainz & Deezer).

### Deliverables
1. **Offline Core ML Export Script (already proven in Exp 5!):**
   - Converts Essentia's pretrained ONNX models (`discogs-effnet-bsdynamic-1.onnx`, `mtg_jamendo_moodtheme`, `danceability`, `mood_happy`, `mood_sad`, `mood_relaxed`) via `onnx2torch` → `torch.export.export` → `.run_decompositions({})` → `coremltools` FP16 `.mlpackage` (**~11.6 MB total**), packaged as an optional Wi-Fi-downloaded secondary asset (`shaudi-audio-models-v1.tar.zst`) with SHA-256 verification.
   - Validate numerical parity (`>= 0.99` cosine vs. Essentia ONNX reference) on 20 real multi-genre audio clips before shipping.
2. **Pure Swift `vDSP` Log-Mel Frontend (`Shaudi/AudioMelSpectrogram.swift`):**
   - Exact match to Essentia's `TensorflowInputMusiCNN/EffNet` spec: 16 kHz mono, 512 FFT, 256 hop, 96 mel bands (`0–8 kHz`), `log10(1 + 10000 * mel)` packed into `[8, 128, 96]` patches (~15s excerpt) using Apple `vDSP` (`~30–40 ms` on iPhone).
3. **Strict Resource-Safe Background Extractor (`Shaudi/TrackAcousticAnalyzer.swift`):**
   - **Never runs on cellular, never touches live HLS playback, never downloads unheard candidates.**
   - Triggered strictly on **Wi-Fi + charging/idle** for tracks already in the user's Library (or played `>= 2` times), fetching a single 15-second progressive M4A slice via `AVAssetReader`, running Core ML FP16 on Apple Neural Engine (`~2–5 ms`), and persisting a compact **64-dim PCA-compressed acoustic + mood vector** (`128 bytes/track`) locally.
   - Feeds directly into Stage 3 mood-compatibility scoring (`cos(mood_seed, mood_candidate)` for library/known tracks, smooth Radio transition ordering, and acoustic nearest-neighbor fallback for zero-metadata YouTube uploads).

**Phase 4 Verification Gate:**
- Real audio parity test confirms `>= 0.99` cosine agreement with Essentia reference on real music clips (including Arabic oud, acoustic ballad, hip-hop, electronic).
- Battery/network guard tests verify **0 bytes fetched on cellular** and **0 ms impact on HLS playback startup**.

---

## Summary File Map (Planned Touchpoints When Approved)

| Phase | New Files (Planned) | Modified Files (Planned) |
| :---: | :--- | :--- |
| **Phase 0** | `ShaudiTests/RecommendationRedesignGateTests.swift`, `tools/rec-eval/` | None |
| **Phase 1** | `Shaudi/DeezerRecommendationClient.swift`, `Shaudi/RecommendationEngine.swift`, `Shaudi/RecommendationCooldownStore.swift` | `Shaudi/ListenBrainzRecommendationService.swift`, `Shaudi/MusicBrainzRecommendationService.swift`, `Shaudi/RecommendationService.swift`, `Shaudi/RecommendationRadioState.swift`, `Shaudi/RecommendationPersonalization.swift`, `Shaudi/ListeningHistory.swift`, `Shaudi/PlaybackManager.swift` |
| **Phase 2** | None (reuses `RecommendationEngine`) | `Shaudi/PlaylistRecommendationService.swift`, `Shaudi/GenreStats.swift`, `Shaudi/PlaybackManager.swift` |
| **Phase 3** | `tools/rec-bundle-builder/`, `Shaudi/RecommendationBundleManager.swift`, `Shaudi/RecommendationLatentModel.swift` | `Shaudi/RecommendationEngine.swift`, `Shaudi/SettingsView.swift` |
| **Phase 4** | `Shaudi/AudioMelSpectrogram.swift`, `Shaudi/TrackAcousticAnalyzer.swift` | `Shaudi/RecommendationEngine.swift`, `Shaudi/RecommendationBundleManager.swift`, `Shaudi/SettingsView.swift` |
