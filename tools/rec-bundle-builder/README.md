# Shaudi Offline Recommendation Bundle Builder (Phase 3.1)

Reproducible, zero-cost offline dataset ETL, BM25-weighted ALS training, multi-view semantic/graph projection, held-out evaluation, and versioned bundle packaging pipeline for Shaudi's Phase 3 on-device recommendation engine.

Designed to run cleanly on Apple Silicon machines with **8 GB unified RAM** and limited SSD space (**< 2.5 GB peak working disk** via streaming single-archive ingestion and immediate raw cleanup).

## Datasets (All CC0 / Open MetaBrainz, $0 Cost)

Pinned versions are defined in [rec_builder/config.py](rec_builder/config.py):

1. **MusicBrainz JSON Dumps (`20261216-001001`)**:
   - `area.tar.xz` (~34 MB) — resolves city/subdivision areas to ISO 3166-1 country codes.
   - `artist.tar.xz` (~1.7 GB) — canonical artist MBIDs, names, multilingual aliases, curated genres, community tags, lifespan eras, and `artist-rels` collaborator/band relationships.
2. **ListenBrainz Daily Spark Incremental Dumps (10 consecutive days: `2026-12-09` through `2026-12-18`)**:
   - Streamed one daily archive at a time with SHA-256 verification, aggregated via DuckDB out-of-core SQL (`memory_limit='2GB'`), and deleted immediately after compaction.
3. **ListenBrainz Explicit Feedback Dump (`20261218-021503`)**:
   - `listenbrainz-feedback-dump-20261218-021503.tar.zst` (~93 MB) — streamed via `zstd` pipe and joined in DuckDB to artist MBIDs for positive love signals.

## Setup

Requires Python 3.12, `uv`, `curl`, `tar`, `zstd`, and `sqlite3` (plus `swiftc` for the optional native Apple `Accelerate` verifier).

```bash
cd tools/rec-bundle-builder
uv venv --python 3.12 .venv
uv pip install --python .venv/bin/python duckdb implicit numpy scipy scikit-learn psutil
```

## Reproducible Pipeline Commands

Run the full pipeline end-to-end:

```bash
.venv/bin/python -u build_bundle.py --stage all
```

Or run individual stages (each stage is idempotent and resumable):

```bash
# 1. Stream & compact MetaBrainz + ListenBrainz datasets into work/parquet/
.venv/bin/python -u build_bundle.py --stage ingest

# 2. Select ~150k global catalog, run temporal holdout evals, fit production BM25-ALS + Ridge projector
.venv/bin/python -u build_bundle.py --stage train

# 3. Export binary tensors, catalog.sqlite, SHA-256 manifest, and .tar.zst archive, then verify
.venv/bin/python -u build_bundle.py --stage package

# 4. Standalone bundle integrity verification
.venv/bin/python -u build_bundle.py --stage verify
```

Run math & format unit tests:

```bash
PYTHONPATH=. .venv/bin/python tests/test_pipeline_math.py
```

Run the standalone native Swift `Accelerate` binary verifier against the packaged bundle:

```bash
swiftc -O -Xcc -DACCELERATE_NEW_LAPACK verify_swift_bundle.swift -o work/verify_swift_bundle -framework Accelerate
./work/verify_swift_bundle dist/shaudi-rec-bundle-v1
```

## Key CLI Options

| Flag | Default | Description |
| :--- | :---: | :--- |
| `--spark-days` | `10` | Consecutive daily ListenBrainz Spark dumps to ingest (`1..10`) |
| `--eval-holdout-days` | `2` | Final `N` days held out chronologically for strict temporal evaluation |
| `--target-artists` | `150000` | Total target artists in the packaged catalog |
| `--max-collab-artists` | `138000` | Maximum collaborative core artists before semantic/graph tail fill |
| `--min-collab-users` | `3` | Minimum unique listeners required for collaborative core inclusion |
| `--factors` | `64` | ALS latent dimension |
| `--iterations` | `20` | ALS training iterations |
| `--regularization` | `0.05` | Default ALS L2 regularization (automatically validated via temporal sweep) |
| `--bm25-k1` / `--bm25-b` | `1.2` / `0.75` | BM25 interaction weighting hyperparameters |
| `--max-projector-vocab` | `3072` | Maximum semantic token vocabulary size for on-device cold-start projector |
| `--seed` | `42` | Deterministic random seed |
| `--bundle-version` | `1.0.0` | Semantic bundle version written to `manifest.json` |
| `--keep-raw` | `false` | Retain downloaded raw `.tar*` archives instead of deleting after extraction |

## Outputs

- **Committed Reports (`results/`)**:
  - `dataset_provenance.json` — exact dump versions, filenames, SHA-256 hashes, and row counts.
  - `evaluation_report.json` — held-out accuracy, 6k baseline comparison, quantization fidelity, cold-start projection accuracy, and global coverage audit.
  - `resource_telemetry.json` — measured per-stage peak RSS, CPU %, peak working disk, and wall-clock duration.
  - `bundle_verification.json` — independent unpack, SHA-256, SQLite integrity, and fold-in smoke test results.
  - `manifest.json` — versioned release manifest with exact byte sizes and SHA-256 checksums.
- **Generated Distribution Artifacts (`dist/`, gitignored)**:
  - `dist/shaudi-rec-bundle-v1/` — unpacked payload (`artist_factors.i8`, `artist_norms.f16`, `als_yty.f64`, `tag_projector.f32`, `tag_vocab.json`, `catalog.sqlite`, `manifest.json`).
  - `dist/shaudi-rec-bundle-v1-1.0.0.tar.zst` — compressed release archive ready for distribution inside the app.
  - `dist/manifest.json` — release manifest including archive SHA-256.


## iOS distribution archive (Phase 3.2)

Apple's `Compression` framework cannot decode zstd, so phones receive the same verified files as a
`tar.xz` (LZMA2) archive. `repackage_xz.py` checks every bundle file against `manifest.json`, then writes a
deterministic `<bundle>-<version>.tar.xz` and a manifest whose only change is the `archive` entry:

```sh
python3 -I repackage_xz.py --dist dist --out dist/release
```

Copy the `.tar.xz` and `manifest.json` (renamed `rec-model-manifest.json`) into
`Shaudi/RecommendationModel/`; the app installs the model from its own bundle. See
`docs/recommendations/phase-3.2-ios-integration.md`.

---

## Phase 4.1 Sparse Recording Relationship Graph (`shaudi-rec-graph-v1`)

Reproducible offline pipeline for training, evaluating (`200k` vs. `300k` under strict `listened_at` temporal separation), and packaging Shaudi's memory-mapped sparse recording graph (`BM25-ItemKNN + Session NPMI`, `K=24`, cross-artist balanced) as an iOS app-bundle-ready deterministic `tar.xz` archive.

### Commands

```bash
cd tools/rec-bundle-builder

# 1. Stream 15 consecutive daily Spark dumps (strictly organic listens, deletes raw tars immediately)
PYTHONPATH=. .venv/bin/python -u build_rec_graph.py --stage ingest

# 2. Run strict listened_at temporal evaluation comparing 200,000 vs 300,000 recordings
PYTHONPATH=. .venv/bin/python -u build_rec_graph.py --stage eval

# 3. Train winning 200,000-recording K=24 configuration on full 15-day window & package iOS tar.xz
PYTHONPATH=. .venv/bin/python -u build_rec_graph.py --stage train_package \
  --target-recordings 200000 --cap-k 24 --max-same-artist 4 --max-per-other-artist 2

# 4. Independent Python archive, strict ustar, SHA-256, SQLite, and CSR verification
PYTHONPATH=. .venv/bin/python -u build_rec_graph.py --stage verify

# 5. Unit tests & standalone native Swift Compression + SQLite3 + mmap verifier
PYTHONPATH=. .venv/bin/python tests/test_rec_graph.py
swiftc -O verify_swift_rec_graph.swift -o work/rec_graph/verify_swift_rec_graph -lsqlite3
./work/rec_graph/verify_swift_rec_graph dist/rec-graph-manifest.json dist/shaudi-rec-graph-v1-1.0.0.tar.xz results/swift_rec_graph_verification.json
```

### Outputs

- **Committed Reports (`results/`):**
  - `rec_graph_provenance.json` — 15-day ListenBrainz Spark SHA-256 hashes and organic pool statistics.
  - `rec_graph_200k_vs_300k_eval.json` — strict temporal `200k` vs. `300k` accuracy, diversity, coverage, and storage comparison.
  - `rec_graph_manifest.json` — versioned bundle manifest (`rec_graph.csr`, `rec_catalog.sqlite`, `.tar.xz` SHA-256).
  - `rec_graph_telemetry.json` — measured per-stage peak RSS, CPU %, peak working disk, and wall-clock duration.
  - `rec_graph_verification.json` & `swift_rec_graph_verification.json` — Python & native Swift verification reports.
- **Generated iOS App-Bundle Artifacts (`dist/`, gitignored):**
  - `dist/shaudi-rec-graph-v1-1.0.0.tar.xz` — deterministic `USTAR_FORMAT` LZMA2 (`8 MB` dict) archive for `Shaudi/RecommendationModel/`.
  - `dist/rec-graph-manifest.json` — release manifest shipped alongside the `.tar.xz`.
