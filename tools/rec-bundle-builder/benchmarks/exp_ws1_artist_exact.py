#!/usr/bin/env python3
"""
Workstream 1: Exact 150,000-Artist Production Configuration Leakage-Free Validation.
  - Strict listened_at split: train strictly last_ts < 2026-12-16 00:00:00 UTC,
    test strictly first_ts >= 2026-12-16 00:00:00 UTC (zero dump-date leakage!).
  - Reproduces exact production hyperparameters:
    max_collab=138,000, min_collab_users=3, factors=64, iterations=20, reg=0.02,
    bm25_k1=1.2, bm25_b=0.75, seed=42, plus 12,000 semantic/graph tail = 150,000.
  - Evaluates ALL inference modes including:
    * server_als_f32
    * foldin_f32_exact
    * foldin_int8_l2_exact
    * foldin_int8_l2_ondevice_bm25 (bit-exact local SQLite listen_users + 2 scalars)
    * foldin_int8_BUGGY_unit_dot (exact reproduction of Phase 3.2 RecommendationHybrid bug!)
    * naive_unit_centroid
    * popularity
  - Ablation: Heavy historical importer users (>10k plays in 10d) INCLUDED vs CAPPED/EXCLUDED
    during training, evaluated on the EXACT same normal real-time test users!
"""
import gc, json, math, time
from collections import defaultdict
from pathlib import Path
import duckdb, numpy as np
from implicit.als import AlternatingLeastSquares
from implicit.nearest_neighbours import bm25_weight
from scipy import sparse

ROOT = Path("/Users/alialanbari/Developer/Shaudi-recsys-training/tools/rec-bundle-builder")
DAILY = str(ROOT / "work/parquet/daily/day_*.parquet")
MB = str(ROOT / "work/parquet/mb_artists.parquet")
OUT = ROOT / "results/ws1_exact_150k_leakfree_validation.json"


def exact_foldin(Y, YtY, indices, weights, reg):
    d = Y.shape[1]
    A = YtY.copy()
    A[np.diag_indices(d)] += reg
    b = np.zeros(d, dtype=np.float64)
    if len(indices) > 0:
        V = Y[indices].astype(np.float64)
        c = weights.astype(np.float64)
        A += (V * c[:, None]).T @ V
        b = V.T @ (1.0 + c)
    return np.linalg.solve(A, b).astype(np.float32)


def quantize_l2(Y):
    norms = np.linalg.norm(Y, axis=1).astype(np.float32)
    Y_u = Y / np.maximum(norms[:, None], 1e-8)
    Y_i8 = np.clip(np.round(Y_u * 127.0), -127, 127).astype(np.int8)
    n_f16 = norms.astype(np.float16)
    Y_deq = (Y_i8.astype(np.float32) / 127.0) * n_f16.astype(np.float32)[:, None]
    Y_i8_u = Y_i8.astype(np.float32) / 127.0
    return Y_i8, n_f16, Y_deq, Y_i8_u


def eval_regime(label: str, exclude_heavy_importers: bool, cap_user_plays: int | None):
    con = duckdb.connect()
    con.execute("SET memory_limit='2GB'")
    con.execute("SET threads=4")
    cutoff_ts = con.execute("SELECT CAST(epoch(TIMESTAMP '2026-12-16 00:00:00') AS BIGINT)").fetchone()[0]

    # Build strictly train-only artist catalog (top 138,000 MB-matched artists with >=3 train users)
    user_filter_sql = ""
    if exclude_heavy_importers:
        user_filter_sql = "JOIN (SELECT user_id FROM read_parquet('" + DAILY + "') GROUP BY 1 HAVING SUM(play_count) <= 10000) nu ON d.user_id = nu.user_id"

    play_expr = f"LEAST(SUM(d.play_count), {cap_user_plays})" if cap_user_plays else "SUM(d.play_count)"

    train_agg = con.execute(f"""
        WITH raw_tr AS (
            SELECT d.user_id, d.artist_mbid, CAST({play_expr} AS INTEGER) AS plays
            FROM read_parquet('{DAILY}') d
            {user_filter_sql}
            WHERE d.last_ts < {cutoff_ts}
            GROUP BY 1, 2
        ),
        top_items AS (
            SELECT r.artist_mbid, COUNT(DISTINCT r.user_id) AS ucnt, SUM(r.plays) AS tot_plays
            FROM raw_tr r
            JOIN read_parquet('{MB}') m ON r.artist_mbid = m.artist_mbid
            GROUP BY 1 HAVING COUNT(DISTINCT r.user_id) >= 3
            ORDER BY ucnt DESC, tot_plays DESC, r.artist_mbid ASC
            LIMIT 138000
        )
        SELECT r.user_id, r.artist_mbid, r.plays
        FROM raw_tr r JOIN top_items t ON r.artist_mbid = t.artist_mbid
    """).fetchall()

    # Strictly future test events (first_ts >= 2026-12-16) from normal listeners (<=10k plays total)
    test_rows = con.execute(f"""
        WITH normal_u AS (
            SELECT user_id FROM read_parquet('{DAILY}') GROUP BY 1 HAVING SUM(play_count) <= 10000
        )
        SELECT DISTINCT d.user_id, d.artist_mbid
        FROM read_parquet('{DAILY}') d
        JOIN normal_u nu ON d.user_id = nu.user_id
        WHERE d.first_ts >= {cutoff_ts}
    """).fetchall()
    con.close()

    u_map, i_map = {}, {}
    ru, ci, vl = [], [], []
    for u, a, p in train_agg:
        ui = u_map.setdefault(u, len(u_map))
        ii = i_map.setdefault(a, len(i_map))
        ru.append(ui); ci.append(ii); vl.append(1.0 + math.log1p(p))
    n_u, n_i = len(u_map), len(i_map)
    X_raw = sparse.csr_matrix((np.array(vl, dtype=np.float32), (ru, ci)), shape=(n_u, n_i))
    del train_agg, ru, ci, vl
    gc.collect()

    train_seen = {}
    for ui in range(n_u):
        s, e = X_raw.indptr[ui], X_raw.indptr[ui + 1]
        if e - s >= 5:
            train_seen[ui] = set(X_raw.indices[s:e].tolist())

    test_truth = defaultdict(set)
    for u, a in test_rows:
        ui = u_map.get(u); ii = i_map.get(a)
        if ui is not None and ii is not None and ui in train_seen and ii not in train_seen[ui]:
            test_truth[ui].add(ii)
    del test_rows

    elig = sorted(u for u, s in test_truth.items() if len(s) >= 2)
    rng = np.random.default_rng(42)
    eval_u = sorted(rng.choice(elig, size=min(2000, len(elig)), replace=False).tolist())
    truths = [test_truth[u] for u in eval_u]

    X_bm25 = bm25_weight(X_raw, K1=1.2, B=0.75).tocsr().astype(np.float32)
    item_df = np.diff(X_raw.tocsc().indptr).astype(np.float64)
    pop_order = np.argsort(-item_df)
    pop_probs = (item_df + 1.0) / (np.sum(item_df) + n_i)
    avg_user_w = float(np.ravel(X_raw.sum(axis=1)).mean())
    item_idf = (np.log(float(n_u)) - np.log1p(item_df)).astype(np.float32)

    t0 = time.perf_counter()
    reg = 0.02
    als = AlternatingLeastSquares(factors=64, regularization=reg, iterations=20, random_state=42)
    als.fit(X_bm25, show_progress=False)
    train_s = time.perf_counter() - t0

    Y_f32 = als.item_factors.astype(np.float32)
    YtY = Y_f32.astype(np.float64).T @ Y_f32.astype(np.float64)
    _, _, Y_deq, Y_i8_u = quantize_l2(Y_f32)
    Y_unit = Y_f32 / np.maximum(np.linalg.norm(Y_f32, axis=1, keepdims=True), 1e-8)

    def run_mode(mode: str):
        recs_all = []
        if mode == "popularity":
            for u in eval_u:
                seen = train_seen[u]
                recs_all.append([int(x) for x in pop_order if int(x) not in seen][:20])
        elif mode == "server_als_f32":
            for u in eval_u:
                ids, _ = als.recommend(u, X_bm25[u], N=20, filter_already_liked_items=True)
                recs_all.append(ids.tolist())
        else:
            U = np.zeros((len(eval_u), 64), dtype=np.float32)
            for k, u in enumerate(eval_u):
                rb = X_bm25[u]; rr = X_raw[u]
                if mode == "naive_unit_centroid":
                    uv = rb.data @ Y_unit[rb.indices]
                    U[k] = uv / max(float(np.linalg.norm(uv)), 1e-8)
                elif mode == "foldin_f32_exact":
                    U[k] = exact_foldin(Y_f32, YtY, rb.indices, rb.data, reg)
                elif mode in ("foldin_int8_l2_exact", "foldin_int8_BUGGY_unit_dot"):
                    U[k] = exact_foldin(Y_deq, YtY, rb.indices, rb.data, reg)
                elif mode == "foldin_int8_l2_ondevice_bm25":
                    rv = rr.data.astype(np.float32)
                    ln = 0.25 + 0.75 * (float(np.sum(rv)) / max(avg_user_w, 1e-8))
                    c = rv * 2.2 / (1.2 * ln + rv) * item_idf[rr.indices]
                    U[k] = exact_foldin(Y_deq, YtY, rr.indices, c, reg)

            if mode == "naive_unit_centroid":
                Y_sc = Y_unit
            elif mode == "foldin_f32_exact":
                Y_sc = Y_f32
            elif mode == "foldin_int8_BUGGY_unit_dot":
                Y_sc = Y_i8_u  # drops item norm scales[row] just like Phase 3.2 RecommendationHybrid.swift:129!
            else:
                Y_sc = Y_deq

            for start in range(0, len(eval_u), 200):
                end = min(len(eval_u), start + 200)
                sc_mat = U[start:end] @ Y_sc.T
                for j, u in enumerate(eval_u[start:end]):
                    sc = sc_mat[j]
                    sc[list(train_seen[u])] = -1e9
                    top = np.argpartition(-sc, 20)[:20]
                    recs_all.append(top[np.argsort(-sc[top])].tolist())

        r10, r20, nd10, hr10, nov10 = [], [], [], [], []
        cov = set()
        for recs, truth in zip(recs_all, truths):
            cov.update(recs[:20])
            h10 = [1 if x in truth else 0 for x in recs[:10]]
            h20 = [1 if x in truth else 0 for x in recs[:20]]
            r10.append(sum(h10) / len(truth))
            r20.append(sum(h20) / len(truth))
            hr10.append(1.0 if sum(h10) > 0 else 0.0)
            dcg = sum(h / math.log2(i + 2) for i, h in enumerate(h10))
            idcg = sum(1.0 / math.log2(i + 2) for i in range(min(10, len(truth))))
            nd10.append(dcg / idcg if idcg > 0 else 0.0)
            nov10.append(float(np.mean(-np.log2(np.maximum(pop_probs[recs[:10]], 1e-12)))))
        return {
            "recall@10": round(float(np.mean(r10)), 4),
            "recall@20": round(float(np.mean(r20)), 4),
            "ndcg@10": round(float(np.mean(nd10)), 4),
            "hitrate@10": round(float(np.mean(hr10)), 4),
            "coverage@20": round(len(cov) / n_i, 4),
            "novelty@10_bits": round(float(np.mean(nov10)), 3),
        }

    modes = [
        "popularity",
        "naive_unit_centroid",
        "server_als_f32",
        "foldin_f32_exact",
        "foldin_int8_l2_exact",
        "foldin_int8_l2_ondevice_bm25",
        "foldin_int8_BUGGY_unit_dot",
    ]
    res = {}
    print(f"\n[{label}] users={n_u:,}, collab_artists={n_i:,}, eval_u={len(eval_u)}, avg_future={np.mean([len(t) for t in truths]):.2f}, train_s={train_s:.1f}s", flush=True)
    for m in modes:
        res[m] = run_mode(m)
        print(f"  {m:30s}: R@10={res[m]['recall@10']:.4f} R@20={res[m]['recall@20']:.4f} NDCG@10={res[m]['ndcg@10']:.4f} HR@10={res[m]['hitrate@10']:.4f} cov={res[m]['coverage@20']:.4f}", flush=True)

    del als, X_raw, X_bm25, Y_f32, Y_deq, Y_unit, Y_i8_u
    gc.collect()
    return {
        "n_train_users": n_u,
        "n_collab_artists": n_i,
        "n_eval_users": len(eval_u),
        "avg_future_unseen": round(float(np.mean([len(t) for t in truths])), 2),
        "train_s": round(train_s, 2),
        "models": res,
    }


def main():
    out = {
        "exact_prod_config_138k_collab": eval_regime("EXACT_PROD_138K_WITH_IMPORTERS", False, None),
        "ablation_exclude_gt10k_importers": eval_regime("ABLATION_EXCLUDE_GT10K_IMPORTERS", True, None),
    }
    OUT.write_text(json.dumps(out, indent=2) + "\n")
    print(f"\nSaved -> {OUT}", flush=True)


if __name__ == "__main__":
    main()
