"""Pinned dataset versions, URLs, and default hyperparameters for Phase 3.1."""

from __future__ import annotations

from dataclasses import dataclass, field
from pathlib import Path


@dataclass(frozen=True)
class SparkDumpSpec:
    day: str
    directory: str
    filename: str
    approx_size_mb: int

    @property
    def url(self) -> str:
        return (
            "https://data.metabrainz.org/pub/musicbrainz/listenbrainz/incremental/"
            f"{self.directory}/{self.filename}"
        )

    @property
    def sha256_url(self) -> str:
        return self.url + ".sha256"


# Pinned December 2026 MetaBrainz CC0 datasets (zero cost, reproducible)
MB_JSON_DUMP_VERSION = "20261216-001001"
MB_AREA_URL = (
    f"https://data.metabrainz.org/pub/musicbrainz/data/json-dumps/{MB_JSON_DUMP_VERSION}/area.tar.xz"
)
MB_ARTIST_URL = (
    f"https://data.metabrainz.org/pub/musicbrainz/data/json-dumps/{MB_JSON_DUMP_VERSION}/artist.tar.xz"
)

LB_FEEDBACK_VERSION = "20261218-021503"
LB_FEEDBACK_URL = (
    "https://data.metabrainz.org/pub/musicbrainz/listenbrainz/spark/"
    f"listenbrainz-feedback-{LB_FEEDBACK_VERSION}-full/"
    f"listenbrainz-feedback-dump-{LB_FEEDBACK_VERSION}.tar.zst"
)
LB_FEEDBACK_SHA256_URL = LB_FEEDBACK_URL + ".sha256"

# 10 consecutive non-empty daily ListenBrainz Spark incremental dumps (2026-12-09..2026-12-18)
PINNED_SPARK_DUMPS: tuple[SparkDumpSpec, ...] = (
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
)


@dataclass
class BuildConfig:
    root_dir: Path
    bundle_version: str = "1.0.0"
    bundle_name: str = "shaudi-rec-bundle-v1"
    spark_days: int = 10
    eval_holdout_days: int = 2
    target_artists: int = 150_000
    max_collab_artists: int = 138_000
    min_collab_users: int = 3
    als_factors: int = 64
    als_iterations: int = 20
    als_regularization: float = 0.05
    bm25_k1: float = 1.2
    bm25_b: float = 0.75
    feedback_love_boost: float = 0.5
    ridge_alpha: float = 5.0
    max_projector_vocab: int = 3_072
    rel_blend_weight: float = 0.55
    random_seed: int = 42
    duckdb_memory_limit: str = "2GB"
    duckdb_threads: int = 4
    cleanup_raw: bool = True

    @property
    def work_dir(self) -> Path:
        return self.root_dir / "work"

    @property
    def raw_dir(self) -> Path:
        return self.work_dir / "raw"

    @property
    def parquet_dir(self) -> Path:
        return self.work_dir / "parquet"

    @property
    def daily_dir(self) -> Path:
        return self.parquet_dir / "daily"

    @property
    def model_dir(self) -> Path:
        return self.work_dir / "model"

    @property
    def results_dir(self) -> Path:
        return self.root_dir / "results"

    @property
    def dist_dir(self) -> Path:
        return self.root_dir / "dist"

    @property
    def bundle_dir(self) -> Path:
        return self.dist_dir / self.bundle_name

    @property
    def telemetry_path(self) -> Path:
        return self.results_dir / "resource_telemetry.json"

    @property
    def selected_spark_dumps(self) -> list[SparkDumpSpec]:
        n = max(1, min(self.spark_days, len(PINNED_SPARK_DUMPS)))
        return list(PINNED_SPARK_DUMPS[-n:])
