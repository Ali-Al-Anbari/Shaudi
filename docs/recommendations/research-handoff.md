# Shaudi — Recommendation intelligence research and architecture review

**Prepared:** December 18, 2026  
**Status:** Research handoff for independent Gemini review, not an implementation specification.  
**Primary objective:** Excellent, varied, personalized song-level Radio without sacrificing playback speed, reliability, privacy, or responsiveness.  
**Non-negotiable priority:** Playback wins every resource conflict. A recommendation model that improves an offline metric but materially delays music playback does not ship.

## 1. Context and constraints

Shaudi is a personal, noncommercial native iOS music player. Swift/SwiftUI, SwiftData, AVPlayer, a custom YouTubeKit fork, native HLS and progressive fallback are already in use. All recurring infrastructure and API costs must remain zero. Personal listening history and taste learning must stay local; existing provider lookups should use only the necessary song/artist identifiers and supported interfaces. Do not send a personal history or taste vector to a remote service. Use authorized audio and data sources; personal use is not a blanket exemption from source terms or model licenses.

- Production repository: `~/Developer/Shaudi-clean`.
- Training worktree: `~/Developer/Shaudi-recsys-training`, branch `phase-3.1/recommendation-model-pipeline`.
- Mac: M2, 8 GB RAM. Alternative offline training machine: Windows, i9-9880H, 32 GB RAM, Quadro P620 (prefer CPU-based training; GPU acceleration is optional, not an assumption).
- Physical test devices: Ali's iPhone 14 Pro Max and Veda's iPhone 16. No iOS Simulator. If hardware is unavailable, a generic iOS build is only a compile check, not evidence of performance.
- Arabic and other non-Latin music should work wherever possible, but no special regional optimization or rigid discovery quotas. Broad musical quality is the priority.
- Protect real playlists, history, feedback, artwork and settings. Existing tests can clear feedback or banner artwork; use an isolated QA store/build and never run destructive tests against personal data.
- Agents commit completed, validated changes in logical commits, never push; report hashes and messages. No AI attribution or co-author trailers. Do not touch concurrent work or overwrite unrelated changes.

## 2. What already works — preserve it

The following results are from prior agent reports and user observations, not independently reproduced for this handoff. Inspect current Git HEAD and the original reports before relying on them. Phase 3.2 is being implemented by Claude; its completion and actual design are not assumed here.

### Playback baseline

Native HLS materially improved cellular startup over progressive fragmented M4A. Previously reported physical-device cellular medians: fresh 9.8 s → 2.8 s; cached 10.9 s → 0.66 s; prepared next 0.31 s → 0.27 s. Worst observed fresh 22 s → 4.3 s; startup traffic 2.9 MB → 0.4 MB. Those are historical measurements, not universal guarantees. Preserve retry-in-place, prepared-next, manual queue priority, shuffle/repeat persistence, seek/resume, interruption handling, cancellation and bounded permanent-unplayable skipping. Track duration can differ from AVPlayer-reported duration; preserve authoritative duration handling. No recommendation task should download or re-encode the active HLS stream, modify the live player's network path, or wait on analysis.

### Phase 1 and 2 — committed and pushed

- Shared `RecommendationEngine`: ListenBrainz (recording relationships, multiple windows and artist channels), Deezer, MusicBrainz identity/metadata/fallback; rank fusion, diversity, cooldowns, cache and offline fallback.
- Session steering (Rocchio-like), feedback hygiene, skips weighted by context, adaptive epoch length, no pruning prepared-next or user-queued tracks. Playback faults, interruptions and fast Next taps must not masquerade as dislikes.
- Phase 1 benchmark: 30/30 seeds with >=10 candidates vs 9/30 at that threshold on old baseline; 30/30 with >=3 playable results; Arabic and recent cohorts 6/6 each. This measures coverage, not relevance. User reports Radio sounds very good.
- Phase 2: shared engine for playlists, up to eight anchors, one to three calibrated vibes; preserves saved pools, rejected items, Find More and Refresh. Genre enrichment via ListenBrainz/MusicBrainz; Last.fm client and required key removed. Some legacy type names and test-only paths remained.
- Phase 2 commits: `a27e504` Source genre statistics from ListenBrainz and MusicBrainz; `baff0ba` Build playlist recommendations on the shared engine with vibe calibration; `7507369` Remove the Last.fm client and its API key requirement; `9cc9e6a` Add playlist and genre benchmarks to the evaluation harness. Last confirmed main and origin/main matched at `9cc9e6a` before Phase 3.2.
- Phase 2 physical Debug/Wi-Fi engine p90 1.97 s (gate 2.0 s); playlist median ~8 s including resolving seven songs (one 14 s run); 9/9 playlists yielded five cards + two spares. Genre coverage 20/24. Relevance not blind-verified; coherent playlists may be oversplit; native-script candidate matching remains imperfect. 599 reported tests, known pre-existing GIF downsample failure; banner tests intentionally omitted for safety. Do not conflate engine latency with time to first audible sample.

### Phase 3.1 — artist model trained and packaged

Gemini processed ten pinned ListenBrainz incremental dumps dated Dec 9–18, 2026: 129,196,045 raw listens, 106,198,150 MBID-resolved plays, 51,146 listeners, 386,682 artists, 4,765,595 recording-to-artist links. MusicBrainz metadata includes ~3.07M artists. Production BM25-weighted ALS (64 dimensions, 20 iterations, regularization 0.02, seed 42) used 51,022 users, 138,000 core artists and 6,134,559 nonzero pairs. 12,000 extra artists are projected from metadata/relationships. Total 150,000 artist vectors.

Reported results: strict temporal holdout (as described by Gemini; timestamp audit below still needed), NDCG@10 0.0806 vs 0.0503 simple centroid and 0.0281 popularity; Recall@20 0.0962; HitRate@10 0.3870. Int8 + FP16 norm quantization preserves nearly all aggregate ranking accuracy, but top-10 neighbor overlap is ~95.57%, not identical. Exact fold-in is not a new global training run: compute the user's 64-dimensional factor from their observations with fixed item factors and Gram matrix. Mac Swift verifier reported 0.195 ms fold-in and 2.689 ms exact 150k scan, 1 MB scratch. These are Mac microbenchmarks, not device latency. Peak reported training pipeline RAM 1.71 GiB; training 46.82 s, download ~54 minutes. Feedback joins were sparse; no per-user love boosts were available. Ten days may be biased toward current/seasonal or imported listening patterns.

Bundle (23.38 MB compressed, 40.82 MB unpacked) in:
`~/Developer/Shaudi-recsys-training/tools/rec-bundle-builder/dist/shaudi-rec-bundle-v1-1.0.0.tar.zst`

Contains `artist_factors.i8`, `artist_norms.f16`, `als_yty.f64`, `tag_projector.f32`, `tag_vocab.json`, `catalog.sqlite`, `manifest.json`. SHA-256 reported: `8d72075ad47a9103e271ff2de7ef2b1ee24afa33e7c52c586b3ff06778496d57`. Verify actual files, not just report. Artifact ignored by Git. Training commits: `5654f69`, `1f40550`, `410b9ec` (local at time of report; check integration state).

Read these files in the training worktree before proposing architecture:
- `docs/recommendations/recommendation_research_and_feasibility.md`
- `docs/recommendations/implementation_plan.md`
- `docs/recommendations/phase-3.1-training-report.md`
- `docs/recommendations/phase-3-bundle-integration-spec.md`
- `tools/rec-bundle-builder/README.md` and `results/` JSON files
- Previous experiment scripts under the earlier Gemini research directory if available.

Phase 3.2 intended to integrate the artist model with exact fold-in, Apple Accelerate, local taste profile, LinUCB and feature-gated fallback to Phase 2. Audit actual implementation rather than assuming all features are present. No need to retrain artist model unless an evaluation flaw or measured material benefit warrants it.

## 3. Product intent — dedicated Radio, not a replacement for Search

User selects a song in a dedicated Radio screen and gets an evolving station. Seed intent matters: the system should favor the particular song and its musical context, not just the artist's entire discography. Maintain enough coherence to feel intentional, but introduce different styles and moods naturally. Avoid the trap of endlessly recommending safe/familiar songs or treating acoustic similarity as the only criterion. User can choose advanced weights for the three types of musical intelligence, plus optional personalization and exploration controls. Ordinary Search and its existing recommendations must remain unchanged; playlist recommendations should not inherit Radio settings. No changes to ordinary Search ranking, provider strategy, latency, or results as part of this project. Shared global taste may be used only through explicitly designed paths; Radio settings must not leak into other surfaces.

Suggested UX for review (not final): presets Same Vibe, Balanced, Discovery, Personal; separate musical variety and familiarity controls if they are not redundant; advanced sliders for song relationships, artist intelligence, acoustic evidence, feedback and exploration; toggle adaptive behavior; reset defaults; optional session-local learning only (`Learn from this station` off means no long-term model updates from the station, with semantics for history/statistics explicitly defined). A private-learning session does not imply hiding history unless separately requested. Provide simple explanations and capability states for missing/offline models. Don't expose sliders that have no effect or obscure the real influence of missing signals.

Example provisional normalized weights: Balanced 35% song relationships, 25% artist, 15% acoustic, 15% feedback, 10% exploration; Same Vibe 30/20/35/10/5; Discovery 25/20/5/15/35; Personal 25/35/10/25/5. These are discussion examples, NOT tuned weights or architecture mandates. Exploration may be better represented as a selection policy/constraint, rather than a score; feedback may already be encoded by artist/song vectors or the bandit, so double counting must be assessed. User can set a signal to zero; all-zero config should reset or fall back safely. Adaptive changes must respect user bounds/disabled signals. Missing acoustic data is unknown, not a dislike; renormalize only on available calibrated evidence with reliability controls so sparse candidates do not get unfair boosts. Do not enforce a hard unfamiliar-song quota.

## 4. Research opportunity A — recording-level intelligence

### Data and evaluation integrity

Use existing permitted ListenBrainz data first. Verify that retained compacted data actually includes recording MBID, anonymized user ID and actual `listened_at` timestamp, not just aggregated artist counts or recording-to-artist mappings. 4.77M links are not necessarily 4.77M usable, distinct tracks. Check source schema, duplicates, repeated plays, merged MBIDs, release variants, live versions, user/import bias, sparse interaction thresholds, time ranges, and recording identity accuracy. Incremental dump membership is not necessarily playback date: historical imports may arrive today. Evaluate using actual listening timestamp, not archive date; audit Phase 3.1 evaluation for this issue and quantify overlap/leakage before trusting its temporal claims. Refit the evaluation catalog, popularity weights, IDF and learned projections using training-only data where applicable. Freeze a final test set; include per-user chronological and global temporal splits, unseen recording discovery and next-track/session tests. Do not silently reuse held-out events for tuning. Document how much data is usable and distinguish user artist preferences from songs sequenced by another platform.

### Models to benchmark (not all need to ship)

| Method | Why useful | Main risk |
| --- | --- | --- |
| Popularity / current Phase 2 / artist-only ranker | Baselines | Can hide long-tail weaknesses |
| ItemKNN (cosine/BM25/TF-IDF) and co-occurrence | Simple, interpretable seed-song candidates; top-K graph can be precomputed | Popularity bias, sparse tails; graph storage |
| Track2Vec (skip-gram or similar) | Learns nearby songs in actual sessions; good for local context | Window/session assumptions, repeated plays, coverage |
| BM25-ALS for recordings | Persistent user-to-song preferences and exact fold-in | More storage, sparse long tail; user similarity does not necessarily imply session flow |
| Directed transition graph with smoothing | Models what follows what; lightweight sequencing | Confounds album order/autoplay, popularity, small counts |
| GRU4Rec / SASRec / other sequential model | Potential improvement over simple transition methods | Training/data/device complexity; only test if simpler models leave material gap |

Measure individual components, hybrid models and candidate-only reranking; choose the smallest effective set. Compare training cost, coverage, embedding dimensions 32/64/128, quantization loss, top-K graph pruning, native scans vs shortlist or ANN, metadata footprint and total on-device residency. Benchmark 100k, 250k, 500k, 1M tracks if justified; smaller is acceptable. Raw int8 factors at 64d are 6.4/16/32/64 MB respectively; scales, identity tables, indexes and other models are additional. A 500k x 64 exact scan reads at least 32 MB per full scan; measure device memory bandwidth and contention, not just arithmetic FLOPs. Consider precomputed top-N neighbors per recording, low-rank embeddings, sparse candidate scoring, mmap/chunked exact scans, bounded caches and versioned optional shards. No heavyweight vector database/server dependency by default. Preserve cold-start live provider paths for new or obscure songs.

For sessionization, compare time gaps (e.g. 20–60 minutes as hypotheses), context windows and directed/undirected graph variants. Filter bursts/import anomalies and duplicate events; measure playlist-order confounding and same-artist leakage. Separate seed similarity from next-song prediction, long-term user affinity and ranking within a mixed candidate pool. Report coverage when seed/candidate identity cannot be resolved. Artist-based expansion should request a small number of suitable recordings, not simply the artist's biggest hit irrespective of the seed. Avoid N+1 external queries for every local artist neighbor.

### Additional training data (defer until justified)

MLHD+ is a cleaned historical listening corpus. The original MLHD has ~27 billion listens, ~583k listeners and ~7M tracks. It is older, enormous and subject to its own terms; check official documentation and original license before any ingestion. Stream a bounded, representative subset only if existing ListenBrainz coverage or quality is insufficient, and quantify age/popularity bias. Do not download the entire archive. LFM-1b/LFM-2b were reported withdrawn; do not acquire unauthorized mirrors. Re-check source availability and permitted uses. Spotify developer policy prohibits using Spotify Platform/content for AI training or model ingestion; do not use unauthorized scraped Spotify datasets or pretrained artifacts of uncertain provenance. GitHub code license is not data/model license.

## 5. Research opportunity B — precomputed acoustic evidence

AcousticBrainz is a major opportunity to score some *unheard* songs without downloading their audio. MetaBrainz reports 29,460,584 submissions (low/high-level and repeated submissions included), about seven million distinct recording MBIDs anticipated after deduplication. Data collection ended in 2022. The compact low-level feature archives are reported ~3 GB compressed, not the entire huge JSON corpus. Verify exact license per artifact, schema, archive availability and overlap before investing. AcousticBrainz high-level classifiers have known reliability/confidence issues (project closure explanation); compact low-level archives do not necessarily contain high-level mood labels. Do not promise mood coverage or quality merely because a field exists.

- Potential features: tempo/rhythm, loudness/dynamics, key/scale, timbral/spectral summaries, possibly danceability and mood where supported by available files. Inspect actual columns and distributions. Treat key/tempo as noisy (half/double tempo, tuning, confidence), normalize robustly, handle missing values and multiple submissions/versions. Do not treat low-level features as semantic truth.
- Join to exact recording MBID and merged identity mappings. Report overlap by artist/song catalog, era (especially post-2022), popularity, genre, language and seed coverage. Quantify duplicate/conflicting submissions; choose representative values with a documented confidence policy. Compare against current recommendation baseline.
- Test whether a small feature store for the actual song catalog improves similarity, sequencing or ranking. Do not ship the complete dump. Consider compact quantized columns, normalized features, per-field masks, sparse mapping, optional shards, precomputed neighbors and candidate-only lookup. Report compressed/unpacked/disk/RAM cost including joins and metadata.
- Historical low-level feature vectors and Discogs-EffNet embeddings are different representation spaces. Never directly compare them by cosine or substitute one for the other. Use separate calibrated signals, or only learn a validated alignment from paired examples with enough diversity and held-out evaluation. For locally analyzed songs, derive compatible low-level features if practical; do not assume any mapping works.
- New songs, unknown MBIDs or poor metadata should continue through artist/song/live channels. No synchronous per-candidate acoustic API calls or downloads on Radio refill/startup. Old acoustic data may be supplemental, not worth retaining if overlap or measured uplift is poor.

## 6. Research opportunity C — acoustic analysis on the device

Existing Phase 4 research favors compact pretrained Discogs-EffNet with optional heads. A prior report claimed a converted FP16 Core ML package ~11.6 MB, Mac model inference 1.64 ms. Neither includes a full iPhone decode/resample/mel/preprocess/analysis pipeline benchmark. Verify checkpoint, architecture, model input sampling/window/normalization, output shape and license. Essentia MTG models list CC BY-NC-SA 4.0; code, dependencies, pretrained weights and derived models can have different terms. Respect attribution/share-alike obligations and verify any necessary data/audio rights.

Potential alternatives to compare only if worthwhile:
- MusiCNN: compact tagging/embedding model; compare quality, preprocessing and end-to-end resource cost.
- Bliss: inexpensive acoustic features and local playlist similarity; Rust/FFmpeg integration may be unnecessary if simple compatible features can be implemented natively.
- MERT: richer self-supervised music representation, likely heavier; benchmark only if compact options fail.
- MuQ / MuQ-MuLan: music-text similarity and possible natural-language stations, optional future research, not a Phase 4 requirement.
- MERIT: separates melody, rhythm and timbre (three 128-d embeddings from MERT-v1-330M); interesting advanced controls, but substantial model size/compute. Defer unless a practical compact version yields evidence of improvement.

Only analyze locally accessible/authorized audio. Prior approved approach: songs in library or played twice, optional bounded 15-second excerpts where permitted, Wi-Fi + charging + idle, never live HLS, never unheard candidates by default. Prefer already available authorized local audio; do not duplicate streaming data or extract protected audio. Compare different excerpt positions/durations for representativeness (intro vs chorus); 15 seconds may be inadequate. Make preprocessing/inference cancellable and preserve bounded cache and model version. Optional analysis is best-effort; iOS background execution is not guaranteed. App lifecycle, battery and thermal policy must control it. No requirement to process an entire library or use a new server. Do not claim the model estimates named moods/energy unless appropriate heads and their accuracy are verified. Missing audio analysis is neutral, not a reason to exclude a new song.

## 7. Architecture hypothesis — challenge it, don't blindly build it

```
Dedicated Radio seed + session settings
    | (immediate playback uses existing path; independent from recommender)
    v
Shared identity resolution / cached candidate channels (bounded, parallel)
    +-- Existing live recording + artist providers (Phase 2 fallback)
    +-- Artist ALS: seed neighbors and local affinity
    +-- Song model: seed/sequence neighbors and optional local affinity
    +-- Acoustic store: precomputed/cached compatible evidence, optional retrieval
    v
Deduplicate by canonical recording + conservative variant matching
    v
Calibrated scoring on a bounded shortlist
    +-- Current seed and evolving session context
    +-- Long-term taste + recent interests
    +-- Song/artist/acoustic evidence, confidence and missing masks
    +-- Explicit feedback, cooldown and safe exploration
    v
Lightweight greedy sequencing / diversity-aware reranking
    v
Existing playability resolution, prepared-next and queue
    v
Clean outcome events -> local preference updates (not playback-critical)
```

Each provider can supply multiple candidates independently, and a local model can expand artist neighbors into track candidates. No fixed one-per-provider rule and no requirement to query each provider for every artist. MusicBrainz primarily serves identity, metadata and fallback; honor actual APIs and rate limits. Use an independently tested surface-specific policy: Radio settings apply only to dedicated Radio, existing Search recommendations and ordinary Search remain unchanged; playlist recommendation behavior must not be accidentally altered. Consider using current engine unchanged as initial station filler while local signals refine later recommendations if deadlines allow. Never replace already prepared-next or manual queue entries merely because a score changes.

### Score calibration and learning

Current provider rank fusion (RRF) works without comparable raw provider scores. Retain it where appropriate, or compare calibrated percentile/logistic/monotonic mappings fit on held-out data. ALS dot products, cosine, popularity, RRF and LinUCB uncertainty are not interchangeable. Calibrate against relevance and observed outcomes; avoid candidate pool size bias, duplicate signal counting, confidence inflation and missingness artifacts. Explicitly distinguish candidate-generation budgets from ranking weights and from sequencing rules. Sliders should map to effective interpretable influence; user zero/disable must be honored. Show effective weights or signal availability if appropriate. Keep the default balanced mode close to the proven engine until a measurable improvement is demonstrated.

Maintain separate persistent long-term taste, decayed recent taste, and fast session context. A seed-specific station should not be swallowed by the global profile; explicit feedback and sustained session behavior can move it naturally. Use hygiene flags for invalid feedback; fast Next, failures, interruptions, network stalls must not train negative preference. Compare simple weighted recency/centroid, Rocchio, exact ALS fold-in and LinUCB; avoid overlapping complexity. LinUCB is a contextual bandit, not a magical automatic mixer: define arms/context/reward, exploration bounds, updates only on real exposures with known outcomes, delayed reward handling, decay and reset, and minimum observations before confident adaptation. Evaluate logging-policy bias; offline replay alone cannot prove counterfactual engagement. Consider separate choice of source/strategy versus song rank. Long-term learning opt-out should also gate bandit updates; session-local steering may remain enabled. Do not mistake replays for a mandate to keep repeating favorites.

### Sequencing and variety

Separate song retrieval/ranking from ordering. A good individual song can be poor as the immediate successor. Test simple maximal marginal relevance, cooldown, recent-artist limits, session drift and a transition prior before complex sequence optimization. Make transition strength context-dependent; avoid sudden irrelevant jumps, but don't keep every track in the same sonic cluster. Balance exploration, familiarity and similarity using user preferences and actual feedback. Retain relevance floors for exploratory choices. Respect cooldowns even if the artist model scores a familiar song very highly. Allow intentional replays and explicit user queue entries; constraints govern generated Radio tracks, not user actions. Use bounded lookahead and never wait for an optimal multi-track sequence before playing an available song.

## 8. Playback performance contract — mandatory review gate

The following are proposed engineering acceptance targets for Gemini to critique and tighten, not measured guarantees. Historical physical-device baseline must be remeasured on the same build/device/network before setting final statistical tolerances. Never trade a noticeable playback regression for AI quality.

| Area | Proposed requirement |
| --- | --- |
| User taps Play / Next / Retry | No wait on model loading, model update, acoustic analysis, recommendation fetch, full-catalog scan, or taste persistence. Preserve existing playback behavior. |
| Cached / prepared-next | Zero new synchronous ML or provider work; preserve prepared entries. Compare time to audible sample to baseline; no meaningful regression. |
| Fresh playback | Same HLS-first path, no new blocking request or download. Proposed regression threshold: paired median <=100 ms and p90/p95 <=250 ms slower than baseline, subject to repeated measurements and network variability; any systematic perceptible slowdown fails. |
| Radio seed and refill | Begin seed playback immediately on existing route; background-fill while seed plays. Maintain ready reserve and bounded fallback; no empty-queue stall caused by waiting for an optional model. Existing 2.0 s cold engine p90 gate is a reference; propose staged deadline and enforce comparable coverage/latency. |
| Local inference | Aim for <=20–50 ms p95 for normal shortlist ranking/fold-in on physical devices, measured end-to-end separately from background retrieval. Full scans must be interruptible/chunked or replaced by cheaper retrieval if needed. This is a proposal, not a proven budget. |
| Network | Existing audio requests have priority. Cancel/defer optional provider requests on starvation/startup/buffering; no unbounded fan-out or extra audio downloads on cellular. Bound retries, deadlines and per-provider quotas. |
| Memory and storage | Report incremental peak RSS and sustained memory with all models present, plus mapped/resident bytes, actual compressed/unpacked totals and model install/update temporary space. Propose explicit device budgets; prefer lazy load, mmap and bounded caches. No jetsam, UI hitch, or unbounded allocations. |
| Battery / thermal | No optional heavy work in Low Power Mode, elevated thermal conditions, startup or buffering. Verify real behavior on device, not only policy unit tests. Compare sustained battery/energy, CPU, temperature/thermal state, audio underruns and frame responsiveness with baseline. |
| Failure | Corrupt/absent model, timeout, offline, disk pressure, thermal event, permission failure: fall back to Phase 2 immediately. Model install/update atomic and hash-checked; no playback dependency on installation or recovery. |

Architectural requirements: priority separation (no CPU-heavy work on MainActor; no shared blocking locks between audio and recommendation; use cancellable low-priority tasks with bounded concurrency); no large synchronous initializers on playback or UI paths; time-budgeted staged retrieval; stale-while-revalidate where appropriate; generation tokens for cancelled sessions; reserve/backpressure; provider circuit breakers; no speculative audio fetch unless permitted and existing playback preparation actually needs it. Measure actual cancellation latency and priority inversion. Low task priority alone is not sufficient protection against CPU/memory/bandwidth contention. An optional model can be disabled independently per source, device or session.

Performance validation matrix: compare Phase 2 and each proposed hybrid on both physical devices where available, Wi-Fi and real cellular, cold/warm/cache-hit, user Next, natural advance, manual queue, shuffle/repeat, seek, background/lock screen, poor network/offline, model unavailable/corrupt, active model update and thermal/Low Power Mode. Use repeated paired runs/interleaving, report sample size and distributions (p50/p90/p95/worst, confidence or variance), mark Debug vs Release. Instrument audible start, AVPlayer stalls, prepared-next hit rate, queue starvation, cancellation, CPU, resident memory, thermal/energy and UI responsiveness. Avoid using Mac-only microbenchmarks or unit test coverage as physical-device performance claims. If no device is available, label results unverified and leave feature gated.

## 9. Evaluation — quality must actually improve

Expand the existing harness, not replace it. Hold current user-liked Radio and Phase 2 as a strong reference. Phase 3.2 is an additional ablation, not presumed superior. Use matching temporal folds/candidate sets where appropriate, and separate retrieval recall from ranking within candidate pool and final playable results. Evaluate cold-start, recent, obscure, multilingual, single-vibe and eclectic sessions. Use test seeds not used to tune weights. Compare:

1. Phase 2 alone; Phase 2 + artist AI.
2. Add individual song methods separately, then the best combined song model if justified.
3. Add precomputed acoustics alone, then local acoustics when available.
4. Add session-aware sequencing, recency and exploration policies separately; final hybrid and lightweight variant.

Offline measures: Recall@K, NDCG@K, HitRate@K, MRR for next-track where suitable, catalog/seed coverage, artist/track diversity, novelty, popularity distribution, temporal coverage, calibration, acoustic feature overlap/confidence, playable candidate coverage and identity accuracy. Segment metrics by popularity and seed familiarity. Track repeated tracks/artists per session and over seven days; do not fake seven-day results from a one-run test. Simulated tests should be identified as such. Distinguish high relevance from same-artist bias and excessive familiarity. A 60% NDCG improvement over centroid is not an improvement over live Radio unless directly compared.

Human evaluation: small randomized/blinded pairwise listening comparisons (same seeds and starting conditions, shuffled method labels, no forced unfamiliar quotas), rate relevance, transition quality, variety, discoveries worth saving, off-vibe recommendations and ability to shift mood. Record skips, completed plays and explicit feedback with hygiene flags. Avoid optimizing solely for immediate completion; a safe repetitive station may score well yet fail long-term satisfaction. Report uncertainty and avoid overfitting to a few preferred artists. Preserve actual user control and a one-switch fallback. No new analytics service; keep private data local.

## 10. Source and project index for independent review

Primary data/rights sources (checked for relevance during handoff; Gemini should verify live files, exact licenses and provenance):
- ListenBrainz data and CC0: https://listenbrainz.org/data/ ; dump schema: https://listenbrainz.readthedocs.io/en/latest/users/listenbrainz-dumps.html
- AcousticBrainz downloads: https://acousticbrainz.org/download ; compact features: https://data.metabrainz.org/pub/musicbrainz/acousticbrainz/dumps/acousticbrainz-lowlevel-features-20220623/ ; feature dump explanation: https://community.metabrainz.org/t/acousticbrainz-data-dumps/591961 ; reasons for project closure and prediction quality caveats: https://musicbrainz.wordpress.com/2022/02/16/acousticbrainz-making-a-hard-decision-to-end-the-project/ ; API: https://acousticbrainz.readthedocs.io/api.html
- MLHD+: https://musicbrainz.org/doc/MLHD%2B ; original scale and cleanup: https://musicbrainz.wordpress.com/2022/10/28/cleaning-up-the-music-listening-histories-dataset/
- Spotify developer restrictions: https://developer.spotify.com/policy
- Essentia models and model licenses: https://essentia.upf.edu/models.html
- Apple Core ML compute unit guidance: https://developer.apple.com/documentation/coreml/mlcomputeunits ; consult current Apple Accelerate, ProcessInfo thermal/low-power, AVFoundation and Instruments documentation as needed.

Research to study, not copy blindly:
- Spotify familiarity/similarity/discovery: https://research.atspotify.com/publications/algorithmic-balancing-of-familiarity-similarity-discovery-in-music-recommendations
- Sequential music preferences: https://research.atspotify.com/publications/exploiting-sequential-music-preferences-via-optimisation-based-sequencing
- Contextual/sequential user embeddings: https://www.research.atspotify.com/2021/4/contextual-and-sequential-user-embeddings-for-music-recommendation
- Slow/fast interests: https://research.atspotify.com/2022/2/modeling-users-according-to-their-slow-and-fast-moving-interests
- Contextual bandit calibration: https://research.atspotify.com/2025/9/calibrated-recommendations-with-contextual-bandits-on-spotify-homepage
- Diversity-aware sequencing: https://research.atspotify.com/2021/03/shifting-consumption-towards-diverse-content-via-reinforcement-learning
- MOSTRA / multiple-objective music recommendation and Explore, Exploit, Explain: locate primary publications and evaluate whether lightweight versions help. Results from Spotify's much larger systems do not automatically generalize to Shaudi.
- MuQ paper: https://arxiv.org/abs/2501.01108 ; MERIT paper: https://arxiv.org/abs/2605.27346

Open-source architecture references (inspect relevant code, license and data provenance; no automatic dependency adoption):
- https://github.com/benfred/implicit — ALS, BM25 and ItemKNN; relevant efficient CPU algorithms.
- https://github.com/metabrainz/troi-recommendation-playground — modular API-first recommendation pipeline; identity resolution and open-data use.
- https://github.com/gdstudio-org/Embeat — hybrid Track2Vec/acoustic/provider fusion; Spotify-derived data makes it an architectural reference, not approved reusable data or weights.
- https://github.com/yassinsolim/soundalike — compact acoustic ranker, contextual reranking and pacing; verify stated catalog, rights and runtime implementation before using anything.
- https://github.com/NeptuneHub/AudioMuse-AI and https://github.com/NeptuneHub/AudioMuse-AI/blob/main/docs/ALGORITHM.md — acoustic similarity, clustering, duplicate handling; primarily a local library/server architecture, not equivalent to mobile streaming.
- https://github.com/Polochon-street/bliss-rs — lightweight acoustic features, possible reference rather than dependency.
- https://github.com/RadValentin/taste-mender — earlier research lead for AcousticBrainz-based discovery; verify status/relevance before spending time.
- https://github.com/tencent-ailab/MuQ and https://github.com/AMAAI-Lab/MERIT — future text/music or disentangled similarity; likely overkill for initial release.

Community/product signals (anecdotal UX inspiration, not empirical model evidence):
- https://www.reddit.com/r/spotify/comments/1qxgu6d/how_do_you_operate_spotify_when_trying_to/ — interest in a discovery-tolerance control.
- https://www.reddit.com/r/spotify/comments/1cnx2ku/how_do_you_all_find_good_new_music_like_really/ — repetitive safe recommendations/echo-chamber concerns.
- Investigate YouTube Music's station variety/familiarity controls and Spotify taste-profile exclusions as product patterns, not proprietary implementations.

## 11. What Gemini must decide

Deliver an independent, evidence-backed KEEP / MODIFY / DROP / DEFER assessment for every major proposal, ranked by quality gain, evidence confidence, latency/resource risk, engineering complexity, dataset rights and maintenance burden. Explicitly recommend what NOT to build. Check whether a recording-level neighbor graph plus existing artist model is enough, whether separate ALS and Track2Vec are redundant, whether precomputed acoustics meaningfully cover the catalog, whether acoustic ML should remain optional, whether a contextual bandit is necessary versus simpler adaptation, and whether five sliders are sensible or should be reduced.

Prioritize investigation in this order: (1) audit current engine and Phase 3.1 data/evaluation integrity; (2) recording data feasibility and low-cost song model/graph alternatives; (3) AcousticBrainz overlap and compact representation; (4) ranking calibration/session intent/sequencing; (5) end-to-end runtime design and acceptance budgets; (6) Radio UI controls and phased rollout. Use bounded read-only/scratch prototypes if necessary for material conclusions, no full new training run or huge downloads without a separate decision. Distinguish measured results from estimates and speculation. Do not implement production code or change the currently running Claude task.

A successful review yields one concrete preferred architecture, a simpler fallback architecture, alternatives rejected with reasons, actual feasibility evidence where obtainable, a proposed model/data budget and playback contract, interfaces/data flow, source/rights ledger, validation plan, phased implementation sequence and explicit go/no-go criteria. Accuracy and the listening experience matter more than adding model count. No requirement to keep any new idea simply because it appears in this document.
