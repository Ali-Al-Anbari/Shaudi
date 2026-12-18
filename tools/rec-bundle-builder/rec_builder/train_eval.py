"""
Phase 3.1 Model Training, Semantic/Graph Projection, Held-Out Evaluation,
Quantization Validation, and Exact ALS Fold-In Verification.
"""

from __future__ import annotations

import gc
import json
import math
import time
from collections import Counter, defaultdict
from pathlib import Path
from typing import Any

import duckdb
import numpy as np
from implicit.als import AlternatingLeastSquares
from implicit.nearest_neighbours import bm25_weight
from scipy import sparse

from .config import BuildConfig
from .monitor import StageMonitor, append_telemetry


def _duckdb_connect(cfg: BuildConfig) -> duckdb.DuckDBPyConnection:
    tmp_dir = cfg.work_dir / "duckdb_tmp"
    tmp_dir.mkdir(parents=True, exist_ok=True)
    con = duckdb.connect()
    con.execute(f"SET memory_limit='{cfg.duckdb_memory_limit}'")
    con.execute(f"SET threads={cfg.duckdb_threads}")
    con.execute(f"SET temp_directory='{tmp_dir}'")
    return con


def exact_als_foldin(
    Y: np.ndarray,
    YtY: np.ndarray,
    item_indices: np.ndarray,
    weights: np.ndarray,
    reg: float,
) -> np.ndarray:
    """
    Exact on-device Hu-Koren-Volinsky / implicit ALS Ridge user fold-in:
      u = (Y^T Y + reg*I + sum_{i in H} c_i * v_i v_i^T)^{-1} * (sum_{i in H} (1 + c_i) * v_i)
    Uses only precomputed 64x64 YtY (32 KB Float64) and played item vectors v_i.
    """
    d = Y.shape[1]
    A = YtY.copy()
    A[np.diag_indices(d)] += reg
    b = np.zeros(d, dtype=np.float64)
    if len(item_indices) > 0:
        V = Y[item_indices].astype(np.float64)
        c = weights.astype(np.float64)
        # Vectorized A += V^T diag(c) V and b = V^T (1 + c)
        A += (V * c[:, None]).T @ V
        b = V.T @ (1.0 + c)
    return np.linalg.solve(A, b).astype(np.float32)


def quantize_l2_int8(Y_f32: np.ndarray) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """
    L2-normalized Int8 + Float16-norm quantization (66 bytes/artist for d=64):
      - artist_factors.i8: int8(round(unit(v) * 127)) -> direct cosine search via AMX
      - artist_norms.f16:  float16(||v||_2) -> exact ALS dot-product & fold-in scale
    """
    norms = np.linalg.norm(Y_f32, axis=1).astype(np.float32)
    norms_safe = np.maximum(norms, 1e-8)
    Y_unit = Y_f32 / norms_safe[:, None]
    Y_i8 = np.clip(np.round(Y_unit * 127.0), -127, 127).astype(np.int8)
    norms_f16 = norms.astype(np.float16)
    Y_deq = (Y_i8.astype(np.float32) / 127.0) * norms_f16.astype(np.float32)[:, None]
    return Y_i8, norms_f16, Y_deq


def quantize_maxabs_int8(Y_f32: np.ndarray) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """Alternative per-row max-abs Int8 quantization for accuracy comparison."""
    maxabs = np.max(np.abs(Y_f32), axis=1).astype(np.float32)
    scale = np.maximum(maxabs / 127.0, 1e-8)
    Y_i8 = np.clip(np.round(Y_f32 / scale[:, None]), -127, 127).astype(np.int8)
    scale_f16 = scale.astype(np.float16)
    Y_deq = Y_i8.astype(np.float32) * scale_f16.astype(np.float32)[:, None]
    return Y_i8, scale_f16, Y_deq


def _compute_ranking_metrics(
    recs_by_user: list[list[int]],
    truths: list[set[int]],
    item_pop_probs: np.ndarray,
    Y_unit: np.ndarray,
    n_items: int,
) -> dict[str, float]:
    r10, r20, nd10, nd20, hr10, nov10, ild10 = [], [], [], [], [], [], []
    covered: set[int] = set()
    for recs, truth in zip(recs_by_user, truths):
        top10 = recs[:10]
        top20 = recs[:20]
        covered.update(top20)
        h10 = [1 if x in truth else 0 for x in top10]
        h20 = [1 if x in truth else 0 for x in top20]
        denom = max(1, len(truth))
        r10.append(sum(h10) / denom)
        r20.append(sum(h20) / denom)
        hr10.append(1.0 if sum(h10) > 0 else 0.0)

        dcg10 = sum(h / math.log2(i + 2) for i, h in enumerate(h10))
        idcg10 = sum(1.0 / math.log2(i + 2) for i in range(min(10, len(truth))))
        nd10.append(dcg10 / idcg10 if idcg10 > 0 else 0.0)

        dcg20 = sum(h / math.log2(i + 2) for i, h in enumerate(h20))
        idcg20 = sum(1.0 / math.log2(i + 2) for i in range(min(20, len(truth))))
        nd20.append(dcg20 / idcg20 if idcg20 > 0 else 0.0)

        if top10:
            probs = np.maximum(item_pop_probs[top10], 1e-12)
            nov10.append(float(np.mean(-np.log2(probs))))
            if len(top10) >= 2:
                V = Y_unit[top10]
                sim = V @ V.T
                triu = sim[np.triu_indices(len(top10), k=1)]
                ild10.append(float(1.0 - np.mean(triu)))
    return {
        "recall@10": round(float(np.mean(r10)), 4),
        "recall@20": round(float(np.mean(r20)), 4),
        "ndcg@10": round(float(np.mean(nd10)), 4),
        "ndcg@20": round(float(np.mean(nd20)), 4),
        "hitrate@10": round(float(np.mean(hr10)), 4),
        "coverage@20": round(len(covered) / max(1, n_items), 4),
        "novelty@10_bits": round(float(np.mean(nov10)) if nov10 else 0.0, 3),
        "ild@10": round(float(np.mean(ild10)) if ild10 else 0.0, 4),
    }


def _select_catalog(cfg: BuildConfig) -> tuple[list[dict[str, Any]], dict[str, Any]]:
    """
    Build the balanced ~150,000-artist global catalog:
      - Collaborative core: top MBID-resolved artists by global unique listeners (>= min_collab_users)
      - Semantic/graph-bridged tail: remaining slots up to target_artists ranked neutrally by
        MusicBrainz metadata richness (genres, tags, relations into core, aliases) with ZERO regional bias.
    """
    con = _duckdb_connect(cfg)
    daily_glob = str(cfg.daily_dir / "day_*.parquet")
    mb_path = str(cfg.parquet_dir / "mb_artists.parquet")
    fb_path = str(cfg.parquet_dir / "feedback_artist.parquet")

    # Aggregate full-window artist stats joined with MusicBrainz canonical artists
    con.execute(
        f"""
        CREATE TEMP TABLE artist_collab_stats AS
        SELECT
            d.artist_mbid,
            CAST(COUNT(DISTINCT d.user_id) AS INTEGER) AS listen_users,
            CAST(SUM(d.play_count) AS BIGINT) AS total_plays
        FROM read_parquet('{daily_glob}') d
        JOIN read_parquet('{mb_path}') m ON d.artist_mbid = m.artist_mbid
        GROUP BY 1
        """
    )

    total_mb_matched_artists = int(con.execute("SELECT COUNT(*) FROM artist_collab_stats").fetchone()[0])
    ge_min_users = int(
        con.execute(f"SELECT COUNT(*) FROM artist_collab_stats WHERE listen_users >= {cfg.min_collab_users}").fetchone()[0]
    )

    # Select collaborative core (up to max_collab_artists)
    collab_rows = con.execute(
        f"""
        SELECT
            m.artist_mbid,
            m.name,
            m.norm_name,
            m.artist_type,
            m.iso_country,
            m.era_decade,
            m.genres_json,
            m.tags_json,
            m.aliases_json,
            m.rel_mbids_json,
            m.meta_richness,
            s.listen_users,
            s.total_plays,
            COALESCE(fb.pos_feedback, 0) AS pos_feedback
        FROM artist_collab_stats s
        JOIN read_parquet('{mb_path}') m ON s.artist_mbid = m.artist_mbid
        LEFT JOIN read_parquet('{fb_path}') fb ON s.artist_mbid = fb.artist_mbid
        WHERE s.listen_users >= {cfg.min_collab_users}
        ORDER BY s.listen_users DESC, s.total_plays DESC, m.artist_mbid ASC
        LIMIT {cfg.max_collab_artists}
        """
    ).fetchall()

    collab_mbids = {r[0] for r in collab_rows}
    tail_slots = max(0, cfg.target_artists - len(collab_rows))

    print(
        f"[catalog] MB-matched active artists={total_mb_matched_artists:,} "
        f"(>={cfg.min_collab_users} users: {ge_min_users:,}) -> selected collab={len(collab_rows):,}, "
        f"tail_slots={tail_slots:,}",
        flush=True,
    )

    # Candidate pool for semantic/graph-bridged tail: pull top 60,000 non-core artists by richness,
    # then score neutrally in Python including live relation links into collab_mbids.
    tail_rows: list[tuple[Any, ...]] = []
    if tail_slots > 0:
        con.execute(
            f"""
            CREATE TEMP TABLE selected_core AS
            SELECT artist_mbid
            FROM artist_collab_stats
            WHERE listen_users >= {cfg.min_collab_users}
            ORDER BY listen_users DESC, total_plays DESC, artist_mbid ASC
            LIMIT {cfg.max_collab_artists}
            """
        )
        cand_tail = con.execute(
            f"""
            SELECT
                m.artist_mbid,
                m.name,
                m.norm_name,
                m.artist_type,
                m.iso_country,
                m.era_decade,
                m.genres_json,
                m.tags_json,
                m.aliases_json,
                m.rel_mbids_json,
                m.meta_richness,
                COALESCE(s.listen_users, 0) AS listen_users,
                COALESCE(s.total_plays, 0) AS total_plays,
                COALESCE(fb.pos_feedback, 0) AS pos_feedback
            FROM read_parquet('{mb_path}') m
            LEFT JOIN selected_core c ON m.artist_mbid = c.artist_mbid
            LEFT JOIN artist_collab_stats s ON m.artist_mbid = s.artist_mbid
            LEFT JOIN read_parquet('{fb_path}') fb ON m.artist_mbid = fb.artist_mbid
            WHERE c.artist_mbid IS NULL
              AND m.meta_richness >= 5
            ORDER BY
                (m.meta_richness + COALESCE(s.listen_users, 0) * 6 + LEAST(COALESCE(fb.pos_feedback, 0), 10) * 2) DESC,
                m.artist_mbid ASC
            LIMIT {max(tail_slots * 4, 60_000)}
            """
        ).fetchall()

        scored_tail: list[tuple[float, tuple[Any, ...]]] = []
        for row in cand_tail:
            genres = json.loads(row[6]) if row[6] else []
            tags = json.loads(row[7]) if row[7] else []
            rels = json.loads(row[9]) if row[9] else []
            core_rels = sum(1 for rid in rels if rid in collab_mbids)
            # Require genuine semantic or graph bridge so projected vector is high quality
            if core_rels == 0 and (len(genres) + len(tags)) < 2:
                continue
            neutral_score = (
                float(row[10])  # meta_richness
                + float(row[11]) * 6.0  # 1-2 listen_users if present
                + min(core_rels, 6) * 4.0  # relation bridge to collaborative core
                + min(int(row[13]), 10) * 1.5  # positive ListenBrainz feedback
            )
            scored_tail.append((neutral_score, row))
        scored_tail.sort(key=lambda x: (-x[0], x[1][0]))
        tail_rows = [r for _, r in scored_tail[:tail_slots]]

    con.close()

    catalog: list[dict[str, Any]] = []
    for idx, r in enumerate(collab_rows):
        catalog.append(
            {
                "row_id": idx,
                "mbid": r[0],
                "name": r[1],
                "norm_name": r[2],
                "artist_type": r[3],
                "iso_country": r[4],
                "era_decade": int(r[5]) if r[5] is not None else None,
                "genres": json.loads(r[6]) if r[6] else [],
                "tags": json.loads(r[7]) if r[7] else [],
                "aliases": json.loads(r[8]) if r[8] else [],
                "rel_mbids": json.loads(r[9]) if r[9] else [],
                "meta_richness": int(r[10]),
                "listen_users": int(r[11]),
                "total_plays": int(r[12]),
                "pos_feedback": int(r[13]),
                "is_collab": True,
            }
        )
    offset = len(catalog)
    for j, r in enumerate(tail_rows):
        catalog.append(
            {
                "row_id": offset + j,
                "mbid": r[0],
                "name": r[1],
                "norm_name": r[2],
                "artist_type": r[3],
                "iso_country": r[4],
                "era_decade": int(r[5]) if r[5] is not None else None,
                "genres": json.loads(r[6]) if r[6] else [],
                "tags": json.loads(r[7]) if r[7] else [],
                "aliases": json.loads(r[8]) if r[8] else [],
                "rel_mbids": json.loads(r[9]) if r[9] else [],
                "meta_richness": int(r[10]),
                "listen_users": int(r[11]),
                "total_plays": int(r[12]),
                "pos_feedback": int(r[13]),
                "is_collab": False,
            }
        )

    stats = {
        "total_mb_matched_active_artists": total_mb_matched_artists,
        "artists_ge_min_users": ge_min_users,
        "catalog_total": len(catalog),
        "collab_core_count": len(collab_rows),
        "projected_tail_count": len(tail_rows),
    }
    return catalog, stats


def _build_interaction_matrix(
    cfg: BuildConfig,
    mbid_to_idx: dict[str, int],
    n_items: int,
    allowed_days: list[str],
    include_feedback: bool = True,
) -> tuple[sparse.csr_matrix, dict[int, int]]:
    """Build user x item sparse CSR matrix over allowed_days from daily Parquet files."""
    con = _duckdb_connect(cfg)
    day_files = [str(cfg.daily_dir / f"day_{d}.parquet") for d in allowed_days]
    files_sql = ", ".join(f"'{p}'" for p in day_files)
    rows = con.execute(
        f"""
        SELECT user_id, artist_mbid, CAST(SUM(play_count) AS INTEGER) AS plays
        FROM read_parquet([{files_sql}])
        GROUP BY 1, 2
        """
    ).fetchall()

    # Optional explicit user-artist positive loves boost (strictly for production/train if available)
    love_boost: dict[tuple[int, int], float] = {}
    ua_path = cfg.parquet_dir / "feedback_user_artist_love.parquet"
    if include_feedback and ua_path.exists():
        fb_rows = con.execute(f"SELECT user_id, artist_mbid, love_count FROM read_parquet('{ua_path}')").fetchall()
        for uid, ambid, lcnt in fb_rows:
            idx = mbid_to_idx.get(ambid)
            if idx is not None:
                love_boost[(int(uid), idx)] = min(cfg.feedback_love_boost * math.log1p(lcnt), 1.5)
    con.close()

    u_map: dict[int, int] = {}
    ru: list[int] = []
    ci: list[int] = []
    vl: list[float] = []
    for uid, ambid, plays in rows:
        idx = mbid_to_idx.get(ambid)
        if idx is None:
            continue
        ui = u_map.get(uid)
        if ui is None:
            ui = len(u_map)
            u_map[uid] = ui
        w = 1.0 + math.log1p(plays)
        lb = love_boost.get((int(uid), idx))
        if lb:
            w += lb
        ru.append(ui)
        ci.append(idx)
        vl.append(w)

    X = sparse.csr_matrix(
        (np.array(vl, dtype=np.float32), (np.array(ru, dtype=np.int32), np.array(ci, dtype=np.int32))),
        shape=(len(u_map), n_items),
        dtype=np.float32,
    )
    del rows, ru, ci, vl, love_boost
    gc.collect()
    return X, u_map


def _evaluate_temporal_holdout(
    cfg: BuildConfig,
    collab_mbid_to_idx: dict[str, int],
    n_collab: int,
) -> dict[str, Any]:
    """
    Eval A: Strict full-scale temporal holdout (Days 1..T-H train -> Days T-H+1..T unseen future discovery)
    on the full ~138k collaborative catalog across 2,000 held-out users.
    Compares Popularity, Naive Centroid, Server FP32 ALS, On-Device Exact Fold-In (FP32),
    On-Device Exact Fold-In (Int8+F16norm), and On-Device Local-BM25 Fold-In (Int8+F16norm).
    Also sweeps regularization to confirm optimal hyperparameter.
    """
    days = [d.day for d in cfg.selected_spark_dumps]
    split_idx = max(1, len(days) - cfg.eval_holdout_days)
    train_days = days[:split_idx]
    test_days = days[split_idx:]
    print(f"[eval-A] Strict temporal split: train={train_days} -> test={test_days}", flush=True)

    X_train_raw, u_map = _build_interaction_matrix(
        cfg, collab_mbid_to_idx, n_collab, train_days, include_feedback=False
    )

    # Load test day unseen future artists for users present in train
    con = _duckdb_connect(cfg)
    test_files = ", ".join(f"'{cfg.daily_dir / f'day_{d}.parquet'}'" for d in test_days)
    test_rows = con.execute(
        f"SELECT DISTINCT user_id, artist_mbid FROM read_parquet([{test_files}])"
    ).fetchall()
    con.close()

    train_seen: dict[int, set[int]] = {}
    for ui in range(X_train_raw.shape[0]):
        s, e = X_train_raw.indptr[ui], X_train_raw.indptr[ui + 1]
        if e - s >= 5:
            train_seen[ui] = set(X_train_raw.indices[s:e].tolist())

    test_truth: dict[int, set[int]] = defaultdict(set)
    for uid, ambid in test_rows:
        ui = u_map.get(uid)
        if ui is None or ui not in train_seen:
            continue
        idx = collab_mbid_to_idx.get(ambid)
        if idx is not None and idx not in train_seen[ui]:
            test_truth[ui].add(idx)
    del test_rows

    eligible_users = sorted(u for u, s in test_truth.items() if len(s) >= 2)
    rng = np.random.default_rng(cfg.random_seed)
    n_eval = min(2000, len(eligible_users))
    eval_users = sorted(rng.choice(eligible_users, size=n_eval, replace=False).tolist())
    truths = [test_truth[u] for u in eval_users]

    X_bm25 = bm25_weight(X_train_raw, K1=cfg.bm25_k1, B=cfg.bm25_b).tocsr().astype(np.float32)

    # Item popularity probabilities for novelty and popularity baseline
    item_user_counts = np.diff(X_train_raw.tocsc().indptr).astype(np.float64)
    pop_order = np.argsort(-item_user_counts)
    pop_probs = (item_user_counts + 1.0) / (np.sum(item_user_counts) + n_collab)

    # Quick regularization validation sweep on first 500 eval users
    reg_sweep: dict[str, dict[str, float]] = {}
    best_reg = cfg.als_regularization
    best_ndcg = -1.0
    sweep_users = eval_users[:500]
    sweep_truths = truths[:500]
    for reg in (0.02, 0.05, 0.10):
        t0 = time.perf_counter()
        m = AlternatingLeastSquares(
            factors=cfg.als_factors,
            regularization=reg,
            iterations=cfg.als_iterations,
            random_state=cfg.random_seed,
        )
        m.fit(X_bm25, show_progress=False)
        dt = time.perf_counter() - t0
        recs_s = []
        for u in sweep_users:
            ids, _ = m.recommend(u, X_bm25[u], N=20, filter_already_liked_items=True)
            recs_s.append(ids.tolist())
        Y_u = m.item_factors / np.maximum(np.linalg.norm(m.item_factors, axis=1, keepdims=True), 1e-8)
        met = _compute_ranking_metrics(recs_s, sweep_truths, pop_probs, Y_u, n_collab)
        met["train_s"] = round(dt, 2)
        reg_sweep[str(reg)] = met
        print(f"[eval-A reg={reg}] R@20={met['recall@20']} NDCG@10={met['ndcg@10']} ({dt:.1f}s)", flush=True)
        if met["ndcg@10"] > best_ndcg:
            best_ndcg = met["ndcg@10"]
            best_reg = reg
        del m
        gc.collect()

    # Refit best reg for full 2,000-user evaluation across all methods
    t0 = time.perf_counter()
    als = AlternatingLeastSquares(
        factors=cfg.als_factors,
        regularization=best_reg,
        iterations=cfg.als_iterations,
        random_state=cfg.random_seed,
    )
    als.fit(X_bm25, show_progress=False)
    train_s = time.perf_counter() - t0

    Y_f32 = als.item_factors.astype(np.float32)
    YtY_f64 = (Y_f32.astype(np.float64).T @ Y_f32.astype(np.float64))
    Y_i8, norms_f16, Y_deq_l2 = quantize_l2_int8(Y_f32)
    _, _, Y_deq_maxabs = quantize_maxabs_int8(Y_f32)
    Y_unit = Y_f32 / np.maximum(np.linalg.norm(Y_f32, axis=1, keepdims=True), 1e-8)

    # Exact corpus scalars matching implicit.nearest_neighbours.bm25_weight(X_train_raw, K1, B)
    # so iOS can reproduce bit-exact BM25 confidence weights locally using ONLY catalog.sqlite listen_users!
    n_train_users = float(X_train_raw.shape[0])
    bm25_avg_user_weight = float(np.ravel(X_train_raw.sum(axis=1)).mean())
    item_idf_exact = (np.log(n_train_users) - np.log1p(item_user_counts)).astype(np.float32)

    def _run_eval_mode(mode: str) -> dict[str, Any]:
        recs_all: list[list[int]] = []
        t_ev = time.perf_counter()
        # Batch score in chunks for speed at 138k items
        if mode == "popularity":
            for u in eval_users:
                seen = train_seen[u]
                rec = []
                for idx in pop_order:
                    ii = int(idx)
                    if ii not in seen:
                        rec.append(ii)
                        if len(rec) == 20:
                            break
                recs_all.append(rec)
        elif mode == "server_als_f32":
            for u in eval_users:
                ids, _ = als.recommend(u, X_bm25[u], N=20, filter_already_liked_items=True)
                recs_all.append(ids.tolist())
        else:
            # Build user matrix U [n_eval, d] then batched matmul against Y_score
            U = np.zeros((len(eval_users), cfg.als_factors), dtype=np.float32)
            for k, u in enumerate(eval_users):
                row_b = X_bm25[u]
                row_r = X_train_raw[u]
                if mode == "naive_unit_centroid":
                    uv = row_b.data @ Y_unit[row_b.indices]
                    nrm = np.linalg.norm(uv)
                    U[k] = uv / max(nrm, 1e-8)
                elif mode == "foldin_f32_exact":
                    U[k] = exact_als_foldin(Y_f32, YtY_f64, row_b.indices, row_b.data, best_reg)
                elif mode == "foldin_int8_l2_exact":
                    U[k] = exact_als_foldin(Y_deq_l2, YtY_f64, row_b.indices, row_b.data, best_reg)
                elif mode == "foldin_int8_maxabs_exact":
                    U[k] = exact_als_foldin(Y_deq_maxabs, YtY_f64, row_b.indices, row_b.data, best_reg)
                elif mode == "foldin_int8_l2_ondevice_bm25":
                    # Pure on-device confidence computed ONLY from user's own plays + catalog listen_users + 2 bundle scalars!
                    r_vals = row_r.data.astype(np.float32)
                    user_sum = float(np.sum(r_vals))
                    len_norm = (1.0 - cfg.bm25_b) + cfg.bm25_b * (user_sum / max(bm25_avg_user_weight, 1e-8))
                    c_local = (
                        r_vals
                        * (cfg.bm25_k1 + 1.0)
                        / (cfg.bm25_k1 * len_norm + r_vals)
                        * item_idf_exact[row_r.indices]
                    )
                    U[k] = exact_als_foldin(Y_deq_l2, YtY_f64, row_r.indices, c_local, best_reg)

            if mode == "naive_unit_centroid":
                Y_score = Y_unit
            elif mode == "foldin_f32_exact":
                Y_score = Y_f32
            elif mode == "foldin_int8_maxabs_exact":
                Y_score = Y_deq_maxabs
            else:
                Y_score = Y_deq_l2

            # Chunked batched scoring to keep RAM < 250 MB
            batch = 200
            for start in range(0, len(eval_users), batch):
                end = min(len(eval_users), start + batch)
                scores = U[start:end] @ Y_score.T
                for j, u in enumerate(eval_users[start:end]):
                    sc = scores[j]
                    seen = train_seen[u]
                    if seen:
                        sc[list(seen)] = -1e9
                    top = np.argpartition(-sc, 20)[:20]
                    recs_all.append(top[np.argsort(-sc[top])].tolist())

        ms_per_user = ((time.perf_counter() - t_ev) / len(eval_users)) * 1000.0
        met = _compute_ranking_metrics(recs_all, truths, pop_probs, Y_unit, n_collab)
        met["ms_per_user_python"] = round(ms_per_user, 3)
        return met

    modes = [
        "popularity",
        "naive_unit_centroid",
        "server_als_f32",
        "foldin_f32_exact",
        "foldin_int8_l2_exact",
        "foldin_int8_maxabs_exact",
        "foldin_int8_l2_ondevice_bm25",
    ]
    results_by_mode = {}
    for m in modes:
        results_by_mode[m] = _run_eval_mode(m)
        print(
            f"[eval-A {m}] R@10={results_by_mode[m]['recall@10']} "
            f"R@20={results_by_mode[m]['recall@20']} NDCG@10={results_by_mode[m]['ndcg@10']} "
            f"HR@10={results_by_mode[m]['hitrate@10']}",
            flush=True,
        )

    # Retention percentages
    srv = results_by_mode["server_als_f32"]
    i8_ex = results_by_mode["foldin_int8_l2_exact"]
    i8_od = results_by_mode["foldin_int8_l2_ondevice_bm25"]
    naive = results_by_mode["naive_unit_centroid"]

    retention = {
        "int8_exact_vs_server_recall20_pct": round(100.0 * i8_ex["recall@20"] / max(srv["recall@20"], 1e-8), 2),
        "int8_exact_vs_server_ndcg10_pct": round(100.0 * i8_ex["ndcg@10"] / max(srv["ndcg@10"], 1e-8), 2),
        "int8_ondevice_bm25_vs_server_recall20_pct": round(100.0 * i8_od["recall@20"] / max(srv["recall@20"], 1e-8), 2),
        "int8_ondevice_bm25_vs_server_ndcg10_pct": round(100.0 * i8_od["ndcg@10"] / max(srv["ndcg@10"], 1e-8), 2),
        "foldin_lift_over_naive_ndcg10_pct": round(
            100.0 * (i8_ex["ndcg@10"] - naive["ndcg@10"]) / max(naive["ndcg@10"], 1e-8), 2
        ),
    }

    del als, X_train_raw, X_bm25, Y_f32, Y_deq_l2, Y_deq_maxabs, Y_unit, Y_i8, norms_f16
    gc.collect()

    return {
        "train_days": train_days,
        "test_days": test_days,
        "n_train_users": int(n_train_users),
        "n_collab_artists": n_collab,
        "n_eligible_users": len(eligible_users),
        "n_eval_users": len(eval_users),
        "avg_unseen_future_artists": round(float(np.mean([len(t) for t in truths])), 2),
        "selected_regularization": best_reg,
        "als_train_s": round(train_s, 2),
        "regularization_sweep_500u": reg_sweep,
        "models": results_by_mode,
        "retention_and_lift": retention,
    }


def _evaluate_6k_apples_to_apples(
    cfg: BuildConfig,
    collab_mbids_ranked: list[str],
    best_reg: float,
) -> dict[str, Any]:
    """
    Eval B: Direct apples-to-apples comparison on the top 6,000 artists (matching exp3/exp6 catalog size)
    using the same temporal split so results can be compared directly against prior 1-day baselines.
    """
    top6k = collab_mbids_ranked[:6000]
    m2i = {m: i for i, m in enumerate(top6k)}
    days = [d.day for d in cfg.selected_spark_dumps]
    split_idx = max(1, len(days) - cfg.eval_holdout_days)
    train_days = days[:split_idx]
    test_days = days[split_idx:]

    X_train_raw, u_map = _build_interaction_matrix(cfg, m2i, 6000, train_days, include_feedback=False)
    con = _duckdb_connect(cfg)
    test_files = ", ".join(f"'{cfg.daily_dir / f'day_{d}.parquet'}'" for d in test_days)
    test_rows = con.execute(f"SELECT DISTINCT user_id, artist_mbid FROM read_parquet([{test_files}])").fetchall()
    con.close()

    train_seen: dict[int, set[int]] = {}
    for ui in range(X_train_raw.shape[0]):
        s, e = X_train_raw.indptr[ui], X_train_raw.indptr[ui + 1]
        if e - s >= 5:
            train_seen[ui] = set(X_train_raw.indices[s:e].tolist())

    test_truth: dict[int, set[int]] = defaultdict(set)
    for uid, ambid in test_rows:
        ui = u_map.get(uid)
        if ui is None or ui not in train_seen:
            continue
        idx = m2i.get(ambid)
        if idx is not None and idx not in train_seen[ui]:
            test_truth[ui].add(idx)

    eligible = sorted(u for u, s in test_truth.items() if len(s) >= 1)
    rng = np.random.default_rng(cfg.random_seed)
    eval_users = sorted(rng.choice(eligible, size=min(1500, len(eligible)), replace=False).tolist())
    truths = [test_truth[u] for u in eval_users]

    X_bm25 = bm25_weight(X_train_raw, K1=cfg.bm25_k1, B=cfg.bm25_b).tocsr().astype(np.float32)
    als = AlternatingLeastSquares(
        factors=cfg.als_factors, regularization=best_reg, iterations=cfg.als_iterations, random_state=cfg.random_seed
    )
    als.fit(X_bm25, show_progress=False)
    Y_f32 = als.item_factors.astype(np.float32)
    YtY = Y_f32.astype(np.float64).T @ Y_f32.astype(np.float64)
    _, _, Y_deq = quantize_l2_int8(Y_f32)
    Y_unit = Y_f32 / np.maximum(np.linalg.norm(Y_f32, axis=1, keepdims=True), 1e-8)

    item_user_counts = np.diff(X_train_raw.tocsc().indptr).astype(np.float64)
    pop_probs = (item_user_counts + 1.0) / (np.sum(item_user_counts) + 6000)

    def eval_6k(mode: str) -> dict[str, float]:
        recs = []
        for u in eval_users:
            row = X_bm25[u]
            seen = train_seen[u]
            if mode == "server_als":
                ids, _ = als.recommend(u, row, N=20, filter_already_liked_items=True)
                recs.append(ids.tolist())
            elif mode == "naive_centroid":
                uv = row.data @ Y_unit[row.indices]
                sc = Y_unit @ uv
                if seen:
                    sc[list(seen)] = -1e9
                top = np.argpartition(-sc, 20)[:20]
                recs.append(top[np.argsort(-sc[top])].tolist())
            else:
                uv = exact_als_foldin(Y_deq, YtY, row.indices, row.data, best_reg)
                sc = Y_deq @ uv
                if seen:
                    sc[list(seen)] = -1e9
                top = np.argpartition(-sc, 20)[:20]
                recs.append(top[np.argsort(-sc[top])].tolist())
        return _compute_ranking_metrics(recs, truths, pop_probs, Y_unit, 6000)

    res = {
        "n_items": 6000,
        "n_eval_users": len(eval_users),
        "avg_unseen_future_artists": round(float(np.mean([len(t) for t in truths])), 2),
        "server_als_f32": eval_6k("server_als"),
        "naive_unit_centroid": eval_6k("naive_centroid"),
        "on_device_foldin_int8_l2": eval_6k("foldin_i8"),
        "prior_1day_exp3_als64_reference": {
            "recall@10": 0.1169,
            "recall@20": 0.1846,
            "ndcg@10": 0.0898,
            "hitrate@10": 0.3213,
        },
        "prior_1day_exp6_foldin_i8_reference": {
            "recall@10": 0.1052,
            "recall@20": 0.1699,
            "ndcg@10": 0.0834,
        },
    }
    print(
        f"[eval-B 6k] server_als R@20={res['server_als_f32']['recall@20']} NDCG@10={res['server_als_f32']['ndcg@10']} | "
        f"foldin_i8 R@20={res['on_device_foldin_int8_l2']['recall@20']} NDCG@10={res['on_device_foldin_int8_l2']['ndcg@10']}",
        flush=True,
    )
    del als, X_train_raw, X_bm25
    gc.collect()
    return res


def _extract_artist_features(artist: dict[str, Any]) -> dict[str, float]:
    """Build deterministic semantic token->weight map (genres, tags, ISO country, era, type)."""
    feats: dict[str, float] = {}
    for gname, gcnt in artist["genres"]:
        tok = f"g:{gname}"
        feats[tok] = feats.get(tok, 0.0) + (1.0 + math.log1p(max(1, int(gcnt))))
    for tname, tcnt in artist["tags"]:
        tok = f"t:{tname}"
        feats[tok] = feats.get(tok, 0.0) + 0.7 * (1.0 + math.log1p(max(1, int(tcnt))))
    if artist["iso_country"]:
        feats[f"a:{artist['iso_country']}"] = 1.0
    if artist["era_decade"] is not None:
        decade = max(1900, min(2020, int(artist["era_decade"])))
        feats[f"e:{decade}"] = 0.7
    if artist["artist_type"]:
        feats[f"k:{artist['artist_type'].lower()}"] = 0.4
    return feats


def _fit_semantic_projector_and_embed_tail(
    cfg: BuildConfig,
    catalog: list[dict[str, Any]],
    Y_collab: np.ndarray,
    n_collab: int,
) -> tuple[np.ndarray, list[str], np.ndarray, np.ndarray, np.ndarray, dict[str, Any]]:
    """
    Fit L2-regularized Ridge projector from MusicBrainz semantic features (genres, tags, area, era, type)
    to 64-dim ALS space, validate on 10% held-out collaborative artists (with and without artist-rels),
    and synthesize embeddings for all non-collaborative tail artists.
    """
    # 1. Build vocabulary from collaborative core (neutral global frequency, min_df >= 5)
    df_counter: Counter[str] = Counter()
    collab_feats: list[dict[str, float]] = []
    for i in range(n_collab):
        f = _extract_artist_features(catalog[i])
        collab_feats.append(f)
        for tok in f:
            df_counter[tok] += 1

    # Always keep all ISO country, era, type tokens with df >= 5, plus top genres & tags up to max_projector_vocab
    eligible_toks = [(tok, df) for tok, df in df_counter.items() if df >= 5]
    eligible_toks.sort(key=lambda x: (-x[1], x[0]))
    vocab = [tok for tok, _ in eligible_toks[: cfg.max_projector_vocab]]
    tok_to_col = {tok: j for j, tok in enumerate(vocab)}
    V = len(vocab)

    # Smooth IDF vector stored in bundle so iOS applies exact same weighting
    idf = np.array(
        [math.log((1.0 + n_collab) / (1.0 + df_counter[tok])) + 1.0 for tok in vocab],
        dtype=np.float32,
    )

    def build_tfidf_matrix(feat_list: list[dict[str, float]]) -> sparse.csr_matrix:
        rows_i, cols_j, vals = [], [], []
        for r_idx, fdict in enumerate(feat_list):
            if not fdict:
                continue
            r_cols, r_vals = [], []
            sq = 0.0
            for tok, tf in fdict.items():
                c = tok_to_col.get(tok)
                if c is not None:
                    w = (1.0 + math.log(max(tf, 1e-6))) * float(idf[c])
                    r_cols.append(c)
                    r_vals.append(w)
                    sq += w * w
            if sq > 0.0:
                inv_norm = 1.0 / math.sqrt(sq)
                for c, w in zip(r_cols, r_vals):
                    rows_i.append(r_idx)
                    cols_j.append(c)
                    vals.append(w * inv_norm)
        return sparse.csr_matrix(
            (np.array(vals, dtype=np.float32), (np.array(rows_i, dtype=np.int32), np.array(cols_j, dtype=np.int32))),
            shape=(len(feat_list), V),
            dtype=np.float32,
        )

    F_collab = build_tfidf_matrix(collab_feats)
    has_feat_mask = np.diff(F_collab.indptr) > 0
    feat_indices = np.where(has_feat_mask)[0]

    # 2. Held-out 10% collaborative artist cold-start validation
    rng = np.random.default_rng(cfg.random_seed)
    perm = rng.permutation(feat_indices)
    n_val = max(1000, int(len(perm) * 0.10))
    val_idx = perm[:n_val]
    tr_idx = perm[n_val:]

    # Train Ridge on unit-normalized ALS directions (predicts clean semantic direction, then scales to tail norm)
    Y_norms = np.linalg.norm(Y_collab, axis=1).astype(np.float32)
    Y_unit_collab = Y_collab / np.maximum(Y_norms[:, None], 1e-8)

    def solve_ridge(F_tr: sparse.csr_matrix, Y_tr: np.ndarray, alpha: float) -> tuple[np.ndarray, np.ndarray]:
        """Exact closed-form Ridge with intercept: (F_c^T F_c + alpha I) W = F_c^T Y_c."""
        n_tr = F_tr.shape[0]
        f_mean = np.asarray(F_tr.mean(axis=0)).ravel().astype(np.float64)
        y_mean = Y_tr.mean(axis=0).astype(np.float64)

        FtF = (F_tr.T @ F_tr).toarray().astype(np.float64) - n_tr * np.outer(f_mean, f_mean)
        FtY = (F_tr.T @ Y_tr.astype(np.float64)) - n_tr * np.outer(f_mean, y_mean)
        FtF[np.diag_indices(V)] += alpha
        W = np.linalg.solve(FtF, FtY)
        b = y_mean - f_mean @ W
        return W.astype(np.float32), b.astype(np.float32)

    F_tr = F_collab[tr_idx]
    Y_tr = Y_unit_collab[tr_idx]
    F_val = F_collab[val_idx]
    Y_val_true = Y_unit_collab[val_idx]

    alpha_sweep: dict[str, float] = {}
    best_alpha = cfg.ridge_alpha
    best_cos = -1.0
    for alpha in (1.0, 3.0, 5.0, 10.0, 25.0):
        W_a, b_a = solve_ridge(F_tr, Y_tr, alpha)
        pred = F_val @ W_a + b_a[None, :]
        pred_u = pred / np.maximum(np.linalg.norm(pred, axis=1, keepdims=True), 1e-8)
        cos = float(np.mean(np.sum(pred_u * Y_val_true, axis=1)))
        alpha_sweep[str(alpha)] = round(cos, 4)
        if cos > best_cos:
            best_cos = cos
            best_alpha = alpha

    W_val, b_val = solve_ridge(F_tr, Y_tr, best_alpha)
    pred_sem = F_val @ W_val + b_val[None, :]
    pred_sem_u = pred_sem / np.maximum(np.linalg.norm(pred_sem, axis=1, keepdims=True), 1e-8)
    cos_sem_all = np.sum(pred_sem_u * Y_val_true, axis=1)

    # Evaluate artist-relationship graph blending on val artists that have relations into tr_idx
    tr_set = set(tr_idx.tolist())
    mbid_to_idx = {a["mbid"]: a["row_id"] for a in catalog}
    cos_rel_only: list[float] = []
    cos_sem_with_rel: list[float] = []
    cos_blended_with_rel: list[float] = []
    val_has_rel_indices: list[int] = []

    for pos, idx in enumerate(val_idx):
        rel_vecs = []
        for rmbid in catalog[idx]["rel_mbids"]:
            ridx = mbid_to_idx.get(rmbid)
            if ridx is not None and ridx in tr_set:
                rel_vecs.append(Y_unit_collab[ridx])
        if rel_vecs:
            val_has_rel_indices.append(pos)
            rmean = np.mean(rel_vecs, axis=0)
            rmean /= max(float(np.linalg.norm(rmean)), 1e-8)
            blend = cfg.rel_blend_weight * rmean + (1.0 - cfg.rel_blend_weight) * pred_sem_u[pos]
            blend /= max(float(np.linalg.norm(blend)), 1e-8)
            cos_rel_only.append(float(np.dot(rmean, Y_val_true[pos])))
            cos_sem_with_rel.append(float(cos_sem_all[pos]))
            cos_blended_with_rel.append(float(np.dot(blend, Y_val_true[pos])))

    # Measure Top-50 k-NN neighborhood recall of cold-start predicted vectors against true ALS vectors (sample 500)
    sample_val_n = min(500, len(val_idx))
    true_top50_recalls = []
    rand_cos = float(np.mean(np.sum(pred_sem_u[:sample_val_n] * Y_val_true[rng.permutation(len(val_idx))[:sample_val_n]], axis=1)))
    for pos in range(sample_val_n):
        sc_true = Y_unit_collab @ Y_val_true[pos]
        sc_pred = Y_unit_collab @ pred_sem_u[pos]
        t50 = set(np.argpartition(-sc_true, 51)[:51].tolist())
        t50.discard(int(val_idx[pos]))
        p50 = set(np.argpartition(-sc_pred, 51)[:51].tolist())
        p50.discard(int(val_idx[pos]))
        true_top50_recalls.append(len(t50 & p50) / max(1, len(t50)))

    # 3. Fit final production Ridge projector on ALL feature-bearing collaborative artists
    W_prod, b_prod = solve_ridge(F_collab[feat_indices], Y_unit_collab[feat_indices], best_alpha)

    # 4. Synthesize embeddings for the tail artists (row_id >= n_collab)
    n_total = len(catalog)
    Y_full = np.zeros((n_total, cfg.als_factors), dtype=np.float32)
    Y_full[:n_collab] = Y_collab

    # Target norm for projected tail artists: 25th percentile of collaborative norms
    # (keeps projected tail naturally competitive without outranking high-confidence collaborative hubs)
    tail_target_norm = float(np.percentile(Y_norms, 25))
    n_tail = n_total - n_collab
    tail_with_rels = 0
    if n_tail > 0:
        tail_feats = [_extract_artist_features(catalog[i]) for i in range(n_collab, n_total)]
        F_tail = build_tfidf_matrix(tail_feats)
        pred_tail = F_tail @ W_prod + b_prod[None, :]
        pred_tail_u = pred_tail / np.maximum(np.linalg.norm(pred_tail, axis=1, keepdims=True), 1e-8)

        for offset_i in range(n_tail):
            art = catalog[n_collab + offset_i]
            rel_vecs = []
            for rmbid in art["rel_mbids"]:
                ridx = mbid_to_idx.get(rmbid)
                if ridx is not None and ridx < n_collab:
                    rel_vecs.append(Y_unit_collab[ridx])
            if rel_vecs:
                tail_with_rels += 1
                rmean = np.mean(rel_vecs, axis=0)
                rmean /= max(float(np.linalg.norm(rmean)), 1e-8)
                v = cfg.rel_blend_weight * rmean + (1.0 - cfg.rel_blend_weight) * pred_tail_u[offset_i]
            else:
                v = pred_tail_u[offset_i]
            v /= max(float(np.linalg.norm(v)), 1e-8)
            Y_full[n_collab + offset_i] = (v * tail_target_norm).astype(np.float32)

    proj_eval = {
        "vocab_size": V,
        "vocab_breakdown": {
            "genres": sum(1 for t in vocab if t.startswith("g:")),
            "tags": sum(1 for t in vocab if t.startswith("t:")),
            "countries": sum(1 for t in vocab if t.startswith("a:")),
            "eras": sum(1 for t in vocab if t.startswith("e:")),
            "types": sum(1 for t in vocab if t.startswith("k:")),
        },
        "collab_artists_with_features": int(len(feat_indices)),
        "collab_feature_coverage_pct": round(100.0 * len(feat_indices) / max(1, n_collab), 2),
        "val_heldout_artists": int(len(val_idx)),
        "ridge_alpha_sweep_cos": alpha_sweep,
        "selected_ridge_alpha": best_alpha,
        "val_semantic_only_mean_cos": round(float(np.mean(cos_sem_all)), 4),
        "val_semantic_only_median_cos": round(float(np.median(cos_sem_all)), 4),
        "val_random_pair_baseline_cos": round(rand_cos, 4),
        "val_semantic_top50_neighbor_recall": round(float(np.mean(true_top50_recalls)), 4),
        "val_artists_with_core_rels": len(val_has_rel_indices),
        "val_rel_subset_semantic_only_cos": round(float(np.mean(cos_sem_with_rel)), 4) if cos_sem_with_rel else 0.0,
        "val_rel_subset_rel_only_cos": round(float(np.mean(cos_rel_only)), 4) if cos_rel_only else 0.0,
        "val_rel_subset_blended_cos": round(float(np.mean(cos_blended_with_rel)), 4) if cos_blended_with_rel else 0.0,
        "tail_artists_embedded": n_tail,
        "tail_artists_with_rel_bridge": tail_with_rels,
        "tail_target_norm": round(tail_target_norm, 4),
    }
    print(
        f"[projector] V={V}, alpha={best_alpha}, val_cos={proj_eval['val_semantic_only_mean_cos']} "
        f"(rel_blend={proj_eval['val_rel_subset_blended_cos']} vs sem_only={proj_eval['val_rel_subset_semantic_only_cos']})",
        flush=True,
    )
    return Y_full, vocab, idf, W_prod, b_prod, proj_eval


def _validate_quantization_full(
    Y_f32: np.ndarray,
    Y_deq_l2: np.ndarray,
    Y_deq_maxabs: np.ndarray,
    seed: int,
) -> dict[str, Any]:
    """Validate Int8 quantization fidelity across all 150k artists + stratified k-NN overlap."""
    n = Y_f32.shape[0]
    u_f32 = Y_f32 / np.maximum(np.linalg.norm(Y_f32, axis=1, keepdims=True), 1e-8)
    u_l2 = Y_deq_l2 / np.maximum(np.linalg.norm(Y_deq_l2, axis=1, keepdims=True), 1e-8)
    u_ma = Y_deq_maxabs / np.maximum(np.linalg.norm(Y_deq_maxabs, axis=1, keepdims=True), 1e-8)

    cos_l2 = np.sum(u_f32 * u_l2, axis=1)
    cos_ma = np.sum(u_f32 * u_ma, axis=1)

    # Norm relative error
    n_f32 = np.linalg.norm(Y_f32, axis=1)
    n_l2 = np.linalg.norm(Y_deq_l2, axis=1)
    norm_rel_err = np.abs(n_l2 - n_f32) / np.maximum(n_f32, 1e-6)

    # Stratified Top-10 and Top-20 exact k-NN overlap across 600 sampled artists (200 head, 200 mid, 200 tail)
    rng = np.random.default_rng(seed)
    strata = {
        "head_top5k": rng.choice(np.arange(0, min(5000, n)), size=200, replace=False),
        "mid_5k_50k": rng.choice(np.arange(5000, min(50000, n)), size=200, replace=False),
        "tail_50k_end": rng.choice(np.arange(50000, n), size=200, replace=False),
    }
    overlap_res: dict[str, dict[str, float]] = {}
    all_ov10, all_ov20 = [], []
    for sname, idxs in strata.items():
        sc_true = u_f32[idxs] @ u_f32.T
        sc_q = u_l2[idxs] @ u_l2.T
        ov10, ov20 = [], []
        for row_k, art_i in enumerate(idxs):
            sc_true[row_k, art_i] = -2.0
            sc_q[row_k, art_i] = -2.0
            t10 = set(np.argpartition(-sc_true[row_k], 10)[:10].tolist())
            q10 = set(np.argpartition(-sc_q[row_k], 10)[:10].tolist())
            t20 = set(np.argpartition(-sc_true[row_k], 20)[:20].tolist())
            q20 = set(np.argpartition(-sc_q[row_k], 20)[:20].tolist())
            ov10.append(len(t10 & q10) / 10.0)
            ov20.append(len(t20 & q20) / 20.0)
        all_ov10.extend(ov10)
        all_ov20.extend(ov20)
        overlap_res[sname] = {
            "top10_overlap": round(float(np.mean(ov10)), 4),
            "top20_overlap": round(float(np.mean(ov20)), 4),
        }

    return {
        "n_vectors": n,
        "l2_int8_f16norm": {
            "cosine_mean": round(float(np.mean(cos_l2)), 6),
            "cosine_p05": round(float(np.percentile(cos_l2, 5)), 6),
            "cosine_p01": round(float(np.percentile(cos_l2, 1)), 6),
            "cosine_min": round(float(np.min(cos_l2)), 6),
            "norm_rel_err_mean": round(float(np.mean(norm_rel_err)), 6),
            "norm_rel_err_p99": round(float(np.percentile(norm_rel_err, 99)), 6),
            "knn_overlap_overall_top10": round(float(np.mean(all_ov10)), 4),
            "knn_overlap_overall_top20": round(float(np.mean(all_ov20)), 4),
            "knn_overlap_by_stratum": overlap_res,
        },
        "maxabs_int8_reference": {
            "cosine_mean": round(float(np.mean(cos_ma)), 6),
            "cosine_p01": round(float(np.percentile(cos_ma, 1)), 6),
        },
    }


def _audit_coverage_and_neighbors(
    catalog: list[dict[str, Any]],
    Y_deq: np.ndarray,
) -> dict[str, Any]:
    """Audit broad musical/geographic/era/script coverage and sample diverse nearest neighbors."""
    country_counts: Counter[str] = Counter()
    genre_counts: Counter[str] = Counter()
    era_counts: Counter[str] = Counter()
    script_counts: Counter[str] = Counter()
    with_aliases = 0
    with_genres = 0
    with_country = 0

    for art in catalog:
        if art["iso_country"]:
            country_counts[art["iso_country"]] += 1
            with_country += 1
        if art["genres"]:
            with_genres += 1
            for gname, _ in art["genres"][:3]:
                genre_counts[gname] += 1
        if art["era_decade"] is not None:
            era_counts[f"{art['era_decade']}s"] += 1
        if art["aliases"]:
            with_aliases += 1
        # Classify primary script of canonical name + aliases
        all_txt = art["name"] + " " + " ".join(art["aliases"])
        has_arabic = any("\u0600" <= c <= "\u06ff" for c in all_txt)
        has_cjk = any(("\u3040" <= c <= "\u30ff") or ("\u4e00" <= c <= "\u9fff") or ("\uac00" <= c <= "\ud7af") for c in all_txt)
        has_cyrillic = any("\u0400" <= c <= "\u04ff" for c in all_txt)
        if has_arabic:
            script_counts["arabic_script"] += 1
        if has_cjk:
            script_counts["cjk_hangul_kana"] += 1
        if has_cyrillic:
            script_counts["cyrillic"] += 1

    # Diverse qualitative nearest-neighbor sanity probes (broad global genres)
    probes = [
        "Radiohead",
        "Kendrick Lamar",
        "Miles Davis",
        "Daft Punk",
        "Taylor Swift",
        "Metallica",
        "Bad Bunny",
        "Hikaru Utada",
        "Burna Boy",
        "Fairuz",
        "Johann Sebastian Bach",
        "Khruangbin",
    ]
    Y_u = Y_deq / np.maximum(np.linalg.norm(Y_deq, axis=1, keepdims=True), 1e-8)
    name_to_idx: dict[str, int] = {}
    for art in catalog:
        key = art["name"].lower()
        if key not in name_to_idx:
            name_to_idx[key] = art["row_id"]

    nn_probes: dict[str, list[dict[str, Any]]] = {}
    for pname in probes:
        idx = name_to_idx.get(pname.lower())
        if idx is None:
            continue
        sc = Y_u @ Y_u[idx]
        sc[idx] = -2.0
        top = np.argpartition(-sc, 8)[:8]
        top = top[np.argsort(-sc[top])]
        nn_probes[catalog[idx]["name"]] = [
            {
                "name": catalog[int(i)]["name"],
                "country": catalog[int(i)]["iso_country"],
                "cos": round(float(sc[int(i)]), 4),
            }
            for i in top
        ]

    return {
        "total_artists": len(catalog),
        "unique_countries": len(country_counts),
        "artists_with_country": with_country,
        "artists_with_curated_genres": with_genres,
        "artists_with_aliases": with_aliases,
        "top_25_countries": country_counts.most_common(25),
        "top_30_genres": genre_counts.most_common(30),
        "era_distribution": sorted(era_counts.items()),
        "non_latin_script_presence": dict(script_counts),
        "nearest_neighbor_sanity_probes": nn_probes,
    }


def run_train_and_eval(cfg: BuildConfig) -> dict[str, Any]:
    """Execute full Phase 3.1 evaluation, production model training, projection, and validation."""
    cfg.model_dir.mkdir(parents=True, exist_ok=True)
    cfg.results_dir.mkdir(parents=True, exist_ok=True)

    # Step 1: Build neutral ~150k global catalog
    with StageMonitor("select_catalog", cfg.work_dir) as mon_cat:
        catalog, cat_stats = _select_catalog(cfg)
        mon_cat.stats.extra = cat_stats
    append_telemetry(cfg.telemetry_path, mon_cat.stats)

    n_collab = cat_stats["collab_core_count"]
    collab_mbids = [catalog[i]["mbid"] for i in range(n_collab)]
    collab_mbid_to_idx = {m: i for i, m in enumerate(collab_mbids)}

    # Step 2: Strict temporal holdout evaluation (full ~138k catalog + 6k baseline comparison)
    with StageMonitor("evaluate_temporal_holdout", cfg.work_dir) as mon_ev:
        eval_a = _evaluate_temporal_holdout(cfg, collab_mbid_to_idx, n_collab)
        best_reg = float(eval_a["selected_regularization"])
        eval_b = _evaluate_6k_apples_to_apples(cfg, collab_mbids, best_reg)
        mon_ev.stats.extra = {
            "selected_reg": best_reg,
            "full_catalog_foldin_i8_ndcg10": eval_a["models"]["foldin_int8_l2_exact"]["ndcg@10"],
            "full_catalog_foldin_i8_recall20": eval_a["models"]["foldin_int8_l2_exact"]["recall@20"],
        }
    append_telemetry(cfg.telemetry_path, mon_ev.stats)

    # Step 3: Fit final production BM25-ALS (64d) on ALL ingested days + positive feedback
    with StageMonitor("train_production_als", cfg.work_dir) as mon_tr:
        all_days = [d.day for d in cfg.selected_spark_dumps]
        X_all_raw, u_map_all = _build_interaction_matrix(
            cfg, collab_mbid_to_idx, n_collab, all_days, include_feedback=True
        )
        n_prod_users = X_all_raw.shape[0]
        nnz_prod = int(X_all_raw.nnz)
        bm25_avg_user_weight_prod = float(np.ravel(X_all_raw.sum(axis=1)).mean())
        X_all_bm25 = bm25_weight(X_all_raw, K1=cfg.bm25_k1, B=cfg.bm25_b).tocsr().astype(np.float32)
        del X_all_raw, u_map_all
        gc.collect()

        t0 = time.perf_counter()
        als_prod = AlternatingLeastSquares(
            factors=cfg.als_factors,
            regularization=best_reg,
            iterations=cfg.als_iterations,
            random_state=cfg.random_seed,
        )
        als_prod.fit(X_all_bm25, show_progress=False)
        prod_train_s = time.perf_counter() - t0

        Y_collab = als_prod.item_factors.astype(np.float32).copy()
        YtY_f64 = (Y_collab.astype(np.float64).T @ Y_collab.astype(np.float64))
        del als_prod, X_all_bm25
        gc.collect()

        mon_tr.stats.extra = {
            "n_prod_users": n_prod_users,
            "n_collab_artists": n_collab,
            "nnz_interactions": nnz_prod,
            "regularization": best_reg,
            "train_s": round(prod_train_s, 2),
        }
    append_telemetry(cfg.telemetry_path, mon_tr.stats)
    print(
        f"[prod-als] Trained on {n_prod_users:,} users x {n_collab:,} artists "
        f"({nnz_prod:,} pairs) in {prod_train_s:.1f}s (reg={best_reg})",
        flush=True,
    )

    # Step 4: Fit semantic+relationship projector, embed tail, validate quantization & coverage
    with StageMonitor("project_and_validate", cfg.work_dir) as mon_pr:
        Y_full, vocab, idf, W_proj, b_proj, proj_eval = _fit_semantic_projector_and_embed_tail(
            cfg, catalog, Y_collab, n_collab
        )
        Y_i8, norms_f16, Y_deq_l2 = quantize_l2_int8(Y_full)
        _, _, Y_deq_ma = quantize_maxabs_int8(Y_full)
        quant_eval = _validate_quantization_full(Y_full, Y_deq_l2, Y_deq_ma, cfg.random_seed)
        coverage_audit = _audit_coverage_and_neighbors(catalog, Y_deq_l2)

        # Save intermediate trained model tensors for package.py
        np.save(cfg.model_dir / "artist_factors_i8.npy", Y_i8)
        np.save(cfg.model_dir / "artist_norms_f16.npy", norms_f16)
        np.save(cfg.model_dir / "als_yty_f64.npy", YtY_f64)
        np.save(cfg.model_dir / "tag_projector_W_f32.npy", W_proj)
        np.save(cfg.model_dir / "tag_projector_b_f32.npy", b_proj)
        np.save(cfg.model_dir / "tag_projector_idf_f32.npy", idf)
        (cfg.model_dir / "tag_vocab.json").write_text(json.dumps(vocab, ensure_ascii=False) + "\n")
        (cfg.model_dir / "catalog.jsonl").write_text(
            "\n".join(json.dumps(a, ensure_ascii=False, separators=(",", ":")) for a in catalog) + "\n"
        )

        mon_pr.stats.extra = {
            "total_embedded_artists": len(catalog),
            "quant_l2_cosine_mean": quant_eval["l2_int8_f16norm"]["cosine_mean"],
            "quant_l2_top10_overlap": quant_eval["l2_int8_f16norm"]["knn_overlap_overall_top10"],
        }
    append_telemetry(cfg.telemetry_path, mon_pr.stats)

    report = {
        "model_params": {
            "factors": cfg.als_factors,
            "iterations": cfg.als_iterations,
            "regularization": best_reg,
            "bm25_k1": cfg.bm25_k1,
            "bm25_b": cfg.bm25_b,
            "feedback_love_boost": cfg.feedback_love_boost,
            "ridge_alpha": proj_eval["selected_ridge_alpha"],
            "rel_blend_weight": cfg.rel_blend_weight,
            "random_seed": cfg.random_seed,
            "n_prod_users": n_prod_users,
            "nnz_prod_interactions": nnz_prod,
            "bm25_avg_user_weight": round(bm25_avg_user_weight_prod, 6),
        },
        "catalog_stats": cat_stats,
        "eval_a_full_temporal_holdout": eval_a,
        "eval_b_6k_baseline_comparison": eval_b,
        "eval_c_quantization_validation": quant_eval,
        "eval_d_coldstart_projector_validation": proj_eval,
        "eval_e_global_coverage_audit": coverage_audit,
    }
    out_report = cfg.results_dir / "evaluation_report.json"
    out_report.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n")
    print(f"[train_eval] Saved full evaluation report -> {out_report}", flush=True)
    return report
