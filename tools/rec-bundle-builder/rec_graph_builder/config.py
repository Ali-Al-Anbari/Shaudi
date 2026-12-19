"""Pinned dataset versions, paths, and hyperparameters for the recording graph pipeline."""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path

from rec_builder.config import SparkDumpSpec


# 15 consecutive non-empty daily ListenBrainz Spark incremental dumps (2026-12-05..2026-12-19)
# All CC0 / MetaBrainz open data ($0 cost). Empty 20 KB follow-up dumps are excluded.
PINNED_REC_SPARK_DUMPS: tuple[SparkDumpSpec, ...] = (
    SparkDumpSpec(
        day="20261205",
        directory="listenbrainz-dump-2830-20261205-000003-incremental",
        filename="listenbrainz-spark-dump-2830-20261205-000003-incremental.tar",
        approx_size_mb=953,
    ),
    SparkDumpSpec(
        day="20261206",
        directory="listenbrainz-dump-2831-20261206-000003-incremental",
        filename="listenbrainz-spark-dump-2831-20261206-000003-incremental.tar",
        approx_size_mb=922,
    ),
    SparkDumpSpec(
        day="20261207",
        directory="listenbrainz-dump-2833-20261207-000002-incremental",
        filename="listenbrainz-spark-dump-2833-20261207-000002-incremental.tar",
        approx_size_mb=909,
    ),
    SparkDumpSpec(
        day="20261208",
        directory="listenbrainz-dump-2835-20261208-000002-incremental",
        filename="listenbrainz-spark-dump-2835-20261208-000002-incremental.tar",
        approx_size_mb=687,
    ),
    SparkDumpSpec(
        day="20261209",
        directory="listenbrainz-dump-2837-20261209-000003-incremental",
        filename="listenbrainz-spark-dump-2837-20261209-000003-incremental.tar",
        approx_size_mb=691,
    ),
    SparkDumpSpec(
        day="20261210",
        directory="listenbrainz-dump-2839-20261210-000002-incremental",
        filename="listenbrainz-spark-dump-2839-20261210-000002-incremental.tar",
        approx_size_mb=561,
    ),
    SparkDumpSpec(
        day="20261211",
        directory="listenbrainz-dump-2841-20261211-000002-incremental",
        filename="listenbrainz-spark-dump-2841-20261211-000002-incremental.tar",
        approx_size_mb=596,
    ),
    SparkDumpSpec(
        day="20261212",
        directory="listenbrainz-dump-2843-20261212-000002-incremental",
        filename="listenbrainz-spark-dump-2843-20261212-000002-incremental.tar",
        approx_size_mb=412,
    ),
    SparkDumpSpec(
        day="20261213",
        directory="listenbrainz-dump-2845-20261213-000002-incremental",
        filename="listenbrainz-spark-dump-2845-20261213-000002-incremental.tar",
        approx_size_mb=483,
    ),
    SparkDumpSpec(
        day="20261214",
        directory="listenbrainz-dump-2847-20261214-000002-incremental",
        filename="listenbrainz-spark-dump-2847-20261214-000002-incremental.tar",
        approx_size_mb=422,
    ),
    SparkDumpSpec(
        day="20261215",
        directory="listenbrainz-dump-2849-20261215-000003-incremental",
        filename="listenbrainz-spark-dump-2849-20261215-000003-incremental.tar",
        approx_size_mb=468,
    ),
    SparkDumpSpec(
        day="20261216",
        directory="listenbrainz-dump-2853-20261216-000002-incremental",
        filename="listenbrainz-spark-dump-2853-20261216-000002-incremental.tar",
        approx_size_mb=595,
    ),
    SparkDumpSpec(
        day="20261217",
        directory="listenbrainz-dump-2855-20261217-000002-incremental",
        filename="listenbrainz-spark-dump-2855-20261217-000002-incremental.tar",
        approx_size_mb=524,
    ),
    SparkDumpSpec(
        day="20261218",
        directory="listenbrainz-dump-2857-20261218-000002-incremental",
        filename="listenbrainz-spark-dump-2857-20261218-000002-incremental.tar",
        approx_size_mb=415,
    ),
    SparkDumpSpec(
        day="20261219",
        directory="listenbrainz-dump-2859-20261219-000003-incremental",
        filename="listenbrainz-spark-dump-2859-20261219-000003-incremental.tar",
        approx_size_mb=506,
    ),
)

# Binary format constants for rec_graph.csr
CSR_MAGIC = b"SHRG"
CSR_VERSION = 1
CSR_HEADER_BYTES = 24


@dataclass
class RecGraphConfig:
    root_dir: Path
    bundle_name: str = "shaudi-rec-graph-v1"
    bundle_version: str = "1.0.0"
    spark_days: int = 15
    eval_holdout_days: int = 3

    # User & organic hygiene filters
    min_user_plays: int = 10
    max_user_plays_total: int = 4500
    max_user_plays_per_day: int = 400
    organic_max_lag_s: int = 86400 * 2
    organic_min_lag_s: int = -3600

    # Algorithm hyperparameters (validated in WS2)
    bm25_k1: float = 1.2
    bm25_b: float = 0.75
    raw_k: int = 64
    cap_k: int = 24
    max_same_artist: int = 4
    max_per_other_artist: int = 2
    pop_debias_gamma: float = 0.0
    session_gap_s: int = 1800
    session_window: int = 3
    npmi_min_cooc: float = 1.5
    npmi_shrinkage: float = 3.0
    rrf_bm25_w: float = 1.2
    rrf_npmi_w: float = 1.0
    rrf_k: float = 15.0

    # Resource guardrails for 8 GB M2 Mac
    duckdb_memory_limit: str = "2.5GB"
    duckdb_threads: int = 4
    seed: int = 42

    @property
    def work_dir(self) -> Path:
        return self.root_dir / "work" / "rec_graph"

    @property
    def organic_dir(self) -> Path:
        return self.work_dir / "organic_days"

    @property
    def duckdb_tmp_dir(self) -> Path:
        return self.work_dir / "duckdb_tmp"

    @property
    def phase31_model_dir(self) -> Path:
        return self.root_dir / "work" / "model"

    @property
    def dist_dir(self) -> Path:
        return self.root_dir / "dist"

    @property
    def results_dir(self) -> Path:
        return self.root_dir / "results"

    @property
    def telemetry_path(self) -> Path:
        return self.results_dir / "rec_graph_telemetry.json"

    def active_spark_dumps(self) -> tuple[SparkDumpSpec, ...]:
        return PINNED_REC_SPARK_DUMPS[: self.spark_days]

    def ensure_dirs(self) -> None:
        for p in (self.work_dir, self.organic_dir, self.duckdb_tmp_dir, self.dist_dir, self.results_dir):
            p.mkdir(parents=True, exist_ok=True)
