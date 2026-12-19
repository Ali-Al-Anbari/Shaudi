#!/usr/bin/env python3
"""CLI for Shaudi's sparse recording relationship graph pipeline (BM25-ItemKNN + Session NPMI).

Usage:
    PYTHONPATH=. .venv/bin/python -u build_rec_graph.py --stage ingest
    PYTHONPATH=. .venv/bin/python -u build_rec_graph.py --stage eval
    PYTHONPATH=. .venv/bin/python -u build_rec_graph.py --stage train_package --target-recordings 200000
    PYTHONPATH=. .venv/bin/python -u build_rec_graph.py --stage verify
"""

from __future__ import annotations

import argparse
from pathlib import Path

from rec_graph_builder.config import RecGraphConfig
from rec_graph_builder.evaluate import run_200k_vs_300k_evaluation
from rec_graph_builder.ingest import run_ingest
from rec_graph_builder.package import verify_packaged_graph
from rec_graph_builder.train_prod import train_and_package_production


def main() -> None:
    ap = argparse.ArgumentParser(description="Build & evaluate Shaudi's sparse recording graph bundle.")
    ap.add_argument(
        "--stage",
        choices=("ingest", "eval", "train_package", "verify", "all"),
        required=True,
    )
    ap.add_argument("--spark-days", type=int, default=15)
    ap.add_argument("--eval-holdout-days", type=int, default=3)
    ap.add_argument("--target-recordings", type=int, default=200_000)
    ap.add_argument("--cap-k", type=int, default=24)
    ap.add_argument("--max-same-artist", type=int, default=4)
    ap.add_argument("--max-per-other-artist", type=int, default=2)
    ap.add_argument("--pop-debias-gamma", type=float, default=0.0)
    ap.add_argument("--bundle-version", type=str, default="1.0.0")
    ap.add_argument("--keep-raw", action="store_true")
    args = ap.parse_args()

    cfg = RecGraphConfig(
        root_dir=Path(__file__).resolve().parent,
        bundle_version=args.bundle_version,
        spark_days=args.spark_days,
        eval_holdout_days=args.eval_holdout_days,
        cap_k=args.cap_k,
        max_same_artist=args.max_same_artist,
        max_per_other_artist=args.max_per_other_artist if args.max_per_other_artist > 0 else None,
        pop_debias_gamma=args.pop_debias_gamma,
    )

    if args.stage in ("ingest", "all"):
        run_ingest(cfg, keep_raw=args.keep_raw)
    if args.stage in ("eval", "all"):
        run_200k_vs_300k_evaluation(cfg)
    if args.stage in ("train_package", "all"):
        train_and_package_production(
            cfg=cfg,
            target_n=args.target_recordings,
            cap_k=cfg.cap_k,
            max_same_artist=cfg.max_same_artist,
            max_per_other_artist=cfg.max_per_other_artist,
            pop_debias_gamma=cfg.pop_debias_gamma,
        )
    if args.stage in ("verify", "all"):
        verify_packaged_graph(cfg)


if __name__ == "__main__":
    main()
