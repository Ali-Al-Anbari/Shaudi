#!/usr/bin/env python3
"""
Shaudi Phase 3.1 Reproducible Recommendation Model Training & Bundle Pipeline.

Usage:
  .venv/bin/python build_bundle.py --stage ingest
  .venv/bin/python build_bundle.py --stage train
  .venv/bin/python build_bundle.py --stage package
  .venv/bin/python build_bundle.py --stage all
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

from rec_builder.config import BuildConfig


def parse_args() -> argparse.Namespace:
    p = argparse.ArgumentParser(description="Build Shaudi Phase 3.1 recommendation bundle")
    p.add_argument(
        "--stage",
        choices=["ingest", "train", "package", "verify", "all"],
        default="all",
        help="Pipeline stage to execute",
    )
    p.add_argument("--spark-days", type=int, default=10, help="Number of daily Spark dumps to ingest (1..10)")
    p.add_argument("--eval-holdout-days", type=int, default=2, help="Final N days held out for strict temporal eval")
    p.add_argument("--target-artists", type=int, default=150_000, help="Total target artists in bundle")
    p.add_argument("--max-collab-artists", type=int, default=138_000, help="Max collaborative core artists")
    p.add_argument("--min-collab-users", type=int, default=3, help="Min unique listeners for collaborative core")
    p.add_argument("--factors", type=int, default=64, help="ALS embedding dimension")
    p.add_argument("--iterations", type=int, default=20, help="ALS training iterations")
    p.add_argument("--regularization", type=float, default=0.05, help="ALS L2 regularization")
    p.add_argument("--bm25-k1", type=float, default=1.2, help="BM25 K1 parameter")
    p.add_argument("--bm25-b", type=float, default=0.75, help="BM25 B parameter")
    p.add_argument("--ridge-alpha", type=float, default=5.0, help="Ridge regularization for semantic projector")
    p.add_argument("--max-projector-vocab", type=int, default=3_072, help="Max on-device tag/genre/area/era vocab size")
    p.add_argument("--seed", type=int, default=42, help="Deterministic random seed")
    p.add_argument("--bundle-version", type=str, default="1.0.0", help="Semantic version for manifest.json")
    p.add_argument("--bundle-name", type=str, default="shaudi-rec-bundle-v1", help="Output bundle directory/archive name")
    p.add_argument("--keep-raw", action="store_true", help="Keep raw downloaded tar archives (uses extra disk)")
    return p.parse_args()


def main() -> int:
    args = parse_args()
    root_dir = Path(__file__).resolve().parent
    cfg = BuildConfig(
        root_dir=root_dir,
        bundle_version=args.bundle_version,
        bundle_name=args.bundle_name,
        spark_days=args.spark_days,
        eval_holdout_days=args.eval_holdout_days,
        target_artists=args.target_artists,
        max_collab_artists=args.max_collab_artists,
        min_collab_users=args.min_collab_users,
        als_factors=args.factors,
        als_iterations=args.iterations,
        als_regularization=args.regularization,
        bm25_k1=args.bm25_k1,
        bm25_b=args.bm25_b,
        ridge_alpha=args.ridge_alpha,
        max_projector_vocab=args.max_projector_vocab,
        random_seed=args.seed,
        cleanup_raw=not args.keep_raw,
    )

    if args.stage in ("ingest", "all"):
        from rec_builder.ingest import run_ingest

        print("=== STAGE 1: STREAMING DATASET INGESTION ===", flush=True)
        run_ingest(cfg)

    if args.stage in ("train", "all"):
        from rec_builder.train_eval import run_train_and_eval

        print("=== STAGE 2: MODEL TRAINING, PROJECTION & EVALUATION ===", flush=True)
        run_train_and_eval(cfg)

    if args.stage in ("package", "all"):
        from rec_builder.package import package_bundle, verify_bundle

        print("=== STAGE 3: VERSIONED BUNDLE PACKAGING & VERIFICATION ===", flush=True)
        manifest = package_bundle(cfg)
        verify_res = verify_bundle(cfg)
        print(
            json.dumps(
                {
                    "bundle_version": manifest["version"],
                    "archive": manifest["archive"]["filename"],
                    "archive_bytes": manifest["archive"]["bytes"],
                    "verified": verify_res["ok"],
                },
                indent=2,
            ),
            flush=True,
        )

    if args.stage == "verify":
        from rec_builder.package import verify_bundle

        verify_res = verify_bundle(cfg)
        print(json.dumps(verify_res, indent=2), flush=True)
        return 0 if verify_res["ok"] else 1

    return 0


if __name__ == "__main__":
    sys.exit(main())
