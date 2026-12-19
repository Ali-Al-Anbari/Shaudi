"""Production full-window training & packaging for the selected recording graph configuration."""

from __future__ import annotations

import gc
import json
import time
from typing import Any

import duckdb

from rec_builder.monitor import StageMonitor, append_telemetry
from .config import RecGraphConfig
from .evaluate import _create_clean_events_table, _extract_catalog_and_train_matrix
from .graph_core import (
    build_bm25_itemknn_csr,
    build_session_npmi_csr_duckdb,
    fuse_sparse_graph,
)
from .package import load_phase31_artist_map, package_recording_graph


def train_and_package_production(
    cfg: RecGraphConfig,
    target_n: int,
    cap_k: int = 24,
    max_same_artist: int = 4,
    max_per_other_artist: int | None = 2,
    pop_debias_gamma: float = 0.0,
) -> dict[str, Any]:
    """Train the winning recording graph configuration on the full clean organic window and package."""
    cfg.ensure_dirs()
    prov_path = cfg.results_dir / "rec_graph_provenance.json"
    provenance = json.loads(prov_path.read_text()) if prov_path.exists() else {}
    phase31_artist_map = load_phase31_artist_map(cfg.phase31_model_dir)

    with StageMonitor("rec_graph_train_prod", cfg.work_dir) as mon:
        con = duckdb.connect()
        con.execute(f"SET memory_limit='{cfg.duckdb_memory_limit}'")
        con.execute(f"SET threads={cfg.duckdb_threads}")
        con.execute(f"SET temp_directory='{cfg.duckdb_tmp_dir}'")

        pool_info = _create_clean_events_table(con, cfg)
        data = _extract_catalog_and_train_matrix(
            con=con,
            target_n=target_n,
            t_split=None,  # Full clean window for production bundle
            phase31_artist_map=phase31_artist_map,
        )
        print(
            f"[prod] Full-window matrix: users={data['n_users']:,}, recs={data['n_items']:,}, "
            f"nnz={data['nnz']:,}, min_users={data['min_unique_users']}, "
            f"play_coverage={data['train_play_coverage_pct']}%",
            flush=True,
        )

        bm25_csr, dt_bm25 = build_bm25_itemknn_csr(
            data["X_raw"],
            k_raw=cfg.raw_k,
            k1=cfg.bm25_k1,
            b=cfg.bm25_b,
            num_threads=cfg.duckdb_threads,
        )
        npmi_csr, dt_npmi, npmi_stats = build_session_npmi_csr_duckdb(
            con=con,
            events_table="_train_ev",
            n_items=data["n_items"],
            k_raw=cfg.raw_k,
            gap_s=cfg.session_gap_s,
            window=cfg.session_window,
            min_cooc=cfg.npmi_min_cooc,
            shrinkage=cfg.npmi_shrinkage,
        )
        con.execute("DROP TABLE IF EXISTS _train_ev;")
        con.close()

        t_f0 = time.perf_counter()
        graph = fuse_sparse_graph(
            bm25_csr=bm25_csr,
            npmi_csr=npmi_csr,
            rec_artist_int=data["rec_artist_int"],
            artist_row_ids=data["artist_row_ids"],
            item_pop=data["item_pop"],
            cap_k=cap_k,
            max_same_artist=max_same_artist,
            max_per_other_artist=max_per_other_artist,
            pop_debias_gamma=pop_debias_gamma,
            rrf_bm25_w=cfg.rrf_bm25_w,
            rrf_npmi_w=cfg.rrf_npmi_w,
            rrf_k=cfg.rrf_k,
            raw_pool_k=cfg.raw_k,
        )
        dt_fuse = time.perf_counter() - t_f0
        del bm25_csr, npmi_csr
        gc.collect()

        train_meta = {
            "algorithm": "FusedSparseGraph (BM25-ItemKNN + Session NPMI via RRF)",
            "target_recordings": target_n,
            "actual_recordings": data["n_items"],
            "cap_k": cap_k,
            "raw_candidate_k": cfg.raw_k,
            "max_same_artist": max_same_artist,
            "max_per_other_artist": max_per_other_artist,
            "pop_debias_gamma": pop_debias_gamma,
            "bm25_k1": cfg.bm25_k1,
            "bm25_b": cfg.bm25_b,
            "session_gap_s": cfg.session_gap_s,
            "session_window": cfg.session_window,
            "npmi_min_cooc": cfg.npmi_min_cooc,
            "npmi_shrinkage": cfg.npmi_shrinkage,
            "rrf_bm25_weight": cfg.rrf_bm25_w,
            "rrf_npmi_weight": cfg.rrf_npmi_w,
            "rrf_k": cfg.rrf_k,
            "n_prod_users": data["n_users"],
            "nnz_prod_interactions": data["nnz"],
            "min_unique_users": data["min_unique_users"],
            "min_plays": data["min_plays"],
            "prod_play_coverage_pct": data["train_play_coverage_pct"],
            "n_sessions": npmi_stats["n_sessions"],
            "bm25_fit_s": round(dt_bm25, 2),
            "npmi_fit_s": round(dt_npmi, 2),
            "fuse_s": round(dt_fuse, 2),
            "random_seed": cfg.seed,
        }
        mon.stats.extra = {
            "n_recordings": data["n_items"],
            "n_edges": graph.n_edges,
            "bm25_fit_s": round(dt_bm25, 2),
            "npmi_fit_s": round(dt_npmi, 2),
            "fuse_s": round(dt_fuse, 2),
            "clean_events_norep": pool_info["clean_events_norep"],
        }

    append_telemetry(cfg.telemetry_path, mon.stats)

    manifest = package_recording_graph(
        cfg=cfg,
        graph=graph,
        rec_rows=data["rec_meta_rows"],
        train_meta=train_meta,
        provenance=provenance,
    )
    return manifest
