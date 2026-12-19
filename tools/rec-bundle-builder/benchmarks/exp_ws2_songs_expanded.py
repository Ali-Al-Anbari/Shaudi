#!/usr/bin/env python3
"""
Workstream 2: Expanded Recording-Level Intelligence Benchmark (5 Days Organic -> N = 100,000 Recordings!)
Streams 5 consecutive daily Spark incremental dumps (2026-12-14..2026-12-18, deleting raw tars
immediately after extracting strictly organic listens) to benchmark at 4x larger scale (100k tracks):
  - Popularity
  - Artist-Only ALS (Phase 3.1 artist vectors -> top tracks)
  - Sparse BM25-ItemKNN (K = 16, 24, 32, 50)
  - Sparse Cosine-ItemKNN (K = 24, 50)
  - Session Co-Occurrence NPMI (K = 24, 50)
  - Session V-SKNN (Ludewig & Jannach)
  - Track2Vec: Shifted-PPMI SVD (64d, 128d) AND mini-batch Skip-Gram w/ Neg Sampling (SGNS 64d)
  - Recording BM25-ALS (64d, 128d)
  - Hybrid A: Single Offline-Fused Sparse CSR Graph (BM25-ItemKNN + Session NPMI):
      * Unconstrained Top-K
      * Cross-Artist-Balanced Top-K (<=4 same-artist + >=K-4 cross-artist) at K=16, 24, 32
  - Hybrid B: Hybrid A (K=24) + Artist ALS rerank/fallback
  - Hybrid C: Hybrid A (K=24) + Recording ALS 64d (tests if adding dense Rec-ALS gives any real gain!)
Measures: All-Track Next Song, Cross-Artist Next Song, Unseen User Discovery, ILD Diversity,
Novelty (bits), Head-1% Popularity Bias, Catalog Coverage@20, and exact zstd-15 CSR storage bytes!
"""
from __future__ import annotations

import gc
import json
import math
import shutil
import struct
import subprocess
import tarfile
import time
from collections import Counter, defaultdict
from pathlib import Path

import duckdb
import numpy as np
from implicit.als import AlternatingLeastSquares
from implicit.nearest_neighbours import BM25Recommender, CosineRecommender, bm25_weight
from scipy import sparse
from sklearn.decomposition import TruncatedSVD

ROOT = Path("/Users/alialanbari/Developer/Shaudi-recsys-training/tools/rec-bundle-builder")
WORK = ROOT / "work/eval/ws2"
WORK.mkdir(parents=True, exist_ok=True)
OUT = ROOT / "results/ws2_expanded_100k_recording_benchmark.json"

SPARK_5D = [
    ("20261214", "listenbrainz-dump-2847-20261214-000002-incremental", "listenbrainz-spark-dump-2847-20261214-000002-incremental.tar"),
    ("20261215", "listenbrainz-dump-2849-20261215-000003-incremental", "listenbrainz-spark-dump-2849-20261215-000003-incremental.tar"),
    ("20261216", "listenbrainz-dump-2853-20261216-000002-incremental", "listenbrainz-spark-dump-2853-20261216-000002-incremental.tar"),
    ("20261217", "listenbrainz-dump-2855-20261217-000002-incremental", "listenbrainz-spark-dump-2855-20261217-000002-incremental.tar"),
    ("20261218", "listenbrainz-dump-2857-20261218-000002-incremental", "listenbrainz-spark-dump-2857-20261218-000002-incremental.tar"),
]


def extract_5d_organic() -> Path:
    org_dir = WORK / "organic_days"
    org_dir.mkdir(parents=True, exist_ok=True)
    con = duckdb.connect()
    con.execute("SET memory_limit='2GB'")
    con.execute("SET threads=4")

    for day, dname, fname in SPARK_5D:
        out_pq = org_dir / f"org_{day}.parquet"
        if out_pq.exists():
            print(f"[WS2] Reusing {out_pq.name}", flush=True)
            continue
        url = f"https://data.metabrainz.org/pub/musicbrainz/listenbrainz/incremental/{dname}/{fname}"
        tar_p = WORK / fname
        subprocess.run(["curl", "-fL", "-C", "-", "--retry", "4", "--retry-delay", "3", "-o", str(tar_p), url], check=True)
        tmp_pq = WORK / f"tmp_{day}"
        if tmp_pq.exists():
            shutil.rmtree(tmp_pq)
        tmp_pq.mkdir(parents=True, exist_ok=True)
        n_pq = 0
        with tarfile.open(tar_p, "r") as tf:
            for m in tf.getmembers():
                if m.isfile() and m.name.endswith(".parquet"):
                    src = tf.extractfile(m)
                    if src:
                        with open(tmp_pq / f"{n_pq:04d}.parquet", "wb") as dst:
                            shutil.copyfileobj(src, dst, length=4 * 1024 * 1024)
                        n_pq += 1
        tar_p.unlink(missing_ok=True)

        con.execute(
            f"""
            COPY (
                SELECT
                    CAST(user_id AS BIGINT) AS user_id,
                    LOWER(CAST(recording_mbid AS VARCHAR)) AS rec_mbid,
                    LOWER(CAST(artist_credit_mbids[1] AS VARCHAR)) AS artist_mbid,
                    CAST(epoch(listened_at) AS BIGINT) AS ts
                FROM read_parquet('{tmp_pq}/*.parquet')
                WHERE user_id IS NOT NULL
                  AND recording_mbid IS NOT NULL AND length(CAST(recording_mbid AS VARCHAR)) = 36
                  AND artist_credit_mbids IS NOT NULL AND len(artist_credit_mbids) > 0
                  AND length(CAST(artist_credit_mbids[1] AS VARCHAR)) = 36
                  AND epoch(created) - epoch(listened_at) BETWEEN -3600 AND 86400 * 2
            ) TO '{out_pq}' (FORMAT PARQUET, COMPRESSION ZSTD)
            """
        )
        cnt = con.execute(f"SELECT COUNT(*) FROM read_parquet('{out_pq}')").fetchone()[0]
        print(f"[WS2] Compacted {day}: {cnt:,} organic listens", flush=True)
        shutil.rmtree(tmp_pq, ignore_errors=True)
    con.close()
    return org_dir


def measure_csr_zstd_bytes(adj: dict[int, list[tuple[int, float]]], n_items: int) -> dict[str, int]:
    raw_path = WORK / "tmp_graph.csr"
    zst_path = WORK / "tmp_graph.csr.zst"
    offsets = np.zeros(n_items + 1, dtype="<u4")
    edge_ids = []
    edge_wts = []
    for i in range(n_items):
        nbrs = adj.get(i, [])
        offsets[i + 1] = offsets[i] + len(nbrs)
        if nbrs:
            max_w = max(w for _, w in nbrs) or 1.0
            for j, w in nbrs:
                edge_ids.append(j)
                edge_wts.append(max(1, min(255, int(round(255.0 * w / max_w)))))
    ids_arr = np.array(edge_ids, dtype="<u4")
    wts_arr = np.array(edge_wts, dtype=np.uint8)
    with open(raw_path, "wb") as f:
        f.write(struct.pack("<4sII", b"SHRG", n_items, len(ids_arr)))
        f.write(offsets.tobytes())
        f.write(ids_arr.tobytes())
        f.write(wts_arr.tobytes())
    subprocess.run(["zstd", "-15", "-T4", "-f", "-q", str(raw_path), "-o", str(zst_path)], check=True)
    res = {
        "n_edges": len(ids_arr),
        "raw_bytes": raw_path.stat().st_size,
        "zstd15_bytes": zst_path.stat().st_size,
    }
    raw_path.unlink(missing_ok=True)
    zst_path.unlink(missing_ok=True)
    return res


def train_true_sgns_track2vec(sessions: list[list[int]], n_items: int, dim: int = 64, epochs: int = 4, seed: int = 42) -> np.ndarray:
    rng = np.random.default_rng(seed)
    counts = np.zeros(n_items, dtype=np.float64)
    pairs_c, pairs_o = [], []
    for s in sessions:
        L = len(s)
        for i in range(L):
            counts[s[i]] += 1.0
            for j in range(max(0, i - 3), min(L, i + 4)):
                if i != j and s[i] != s[j]:
                    pairs_c.append(s[i])
                    pairs_o.append(s[j])
    pairs_c = np.array(pairs_c, dtype=np.int32)
    pairs_o = np.array(pairs_o, dtype=np.int32)
    if len(pairs_c) > 2_000_000:
        idx = rng.choice(len(pairs_c), size=2_000_000, replace=False)
        pairs_c = pairs_c[idx]
        pairs_o = pairs_o[idx]

    probs = np.power(np.maximum(counts, 1.0), 0.75)
    probs /= probs.sum()
    cdf = np.cumsum(probs)

    W_in = rng.normal(0.0, 0.1 / math.sqrt(dim), size=(n_items, dim)).astype(np.float32)
    W_out = np.zeros((n_items, dim), dtype=np.float32)
    bs = 4096
    n_neg = 5
    lr0 = 0.05
    n_pairs = len(pairs_c)

    for ep in range(epochs):
        perm = rng.permutation(n_pairs)
        lr = lr0 * (1.0 - 0.7 * ep / max(1, epochs))
        for start in range(0, n_pairs, bs):
            end = min(n_pairs, start + bs)
            c_idx = pairs_c[perm[start:end]]
            o_idx = pairs_o[perm[start:end]]
            B = len(c_idx)
            vc = W_in[c_idx]
            vo = W_out[o_idx]
            dot_pos = np.sum(vc * vo, axis=1)
            sig_pos = 1.0 / (1.0 + np.exp(-np.clip(dot_pos, -10.0, 10.0)))
            g_pos = (sig_pos - 1.0)[:, None]

            grad_vc = g_pos * vo
            np.add.at(W_out, o_idx, -lr * (g_pos * vc))

            neg_idx = np.searchsorted(cdf, rng.random((B, n_neg))).clip(0, n_items - 1).astype(np.int32)
            vn = W_out[neg_idx]
            dot_neg = np.einsum("bd,bkd->bk", vc, vn)
            sig_neg = 1.0 / (1.0 + np.exp(-np.clip(dot_neg, -10.0, 10.0)))
            grad_vc += np.einsum("bk,bkd->bd", sig_neg, vn)
            upd_n = -lr * (sig_neg[:, :, None] * vc[:, None, :])
            np.add.at(W_out, neg_idx.ravel(), upd_n.reshape(-1, dim))
            np.add.at(W_in, c_idx, -lr * grad_vc)

    emb = W_in + 0.5 * W_out
    emb /= np.maximum(np.linalg.norm(emb, axis=1, keepdims=True), 1e-8)
    return emb.astype(np.float32)


def main():
    t_all = time.time()
    org_dir = extract_5d_organic()
    con = duckdb.connect()
    con.execute("SET memory_limit='2GB'")
    con.execute("SET threads=4")
    pq_glob = str(org_dir / "org_*.parquet")

    tot = con.execute(
        f"""
        WITH normal_u AS (
            SELECT user_id FROM read_parquet('{pq_glob}') GROUP BY 1 HAVING COUNT(*) BETWEEN 10 AND 1500
        )
        SELECT COUNT(*), COUNT(DISTINCT o.user_id), COUNT(DISTINCT o.rec_mbid), COUNT(DISTINCT o.artist_mbid)
        FROM read_parquet('{pq_glob}') o JOIN normal_u u ON o.user_id = u.user_id
        """
    ).fetchone()
    print(f"[WS2] 5-day clean organic pool: listens={tot[0]:,}, users={tot[1]:,}, recs={tot[2]:,}, artists={tot[3]:,}", flush=True)

    cov_curve = {}
    tot_plays_all = int(tot[0])
    for cap in (25_000, 50_000, 100_000, 200_000, 300_000):
        c_plays = con.execute(
            f"""
            WITH normal_u AS (
                SELECT user_id FROM read_parquet('{pq_glob}') GROUP BY 1 HAVING COUNT(*) BETWEEN 10 AND 1500
            ),
            pop AS (
                SELECT o.rec_mbid, COUNT(*) AS plays, COUNT(DISTINCT o.user_id) AS ucnt
                FROM read_parquet('{pq_glob}') o JOIN normal_u u ON o.user_id = u.user_id
                GROUP BY 1 ORDER BY ucnt DESC, plays DESC LIMIT {cap}
            )
            SELECT COUNT(*), SUM(plays), MIN(ucnt) FROM pop
            """
        ).fetchone()
        cov_curve[f"top_{cap}"] = {
            "n_recs": int(c_plays[0]),
            "play_coverage_pct": round(100.0 * int(c_plays[1]) / max(1, tot_plays_all), 2),
            "min_unique_users": int(c_plays[2]),
        }
    print("[WS2] Catalog size vs organic play coverage:", json.dumps(cov_curve, indent=2), flush=True)

    TARGET_N = 100_000
    rows = con.execute(
        f"""
        WITH normal_u AS (
            SELECT user_id FROM read_parquet('{pq_glob}') GROUP BY 1 HAVING COUNT(*) BETWEEN 10 AND 1500
        ),
        pop AS (
            SELECT o.rec_mbid, COUNT(DISTINCT o.user_id) AS ucnt, COUNT(*) AS plays
            FROM read_parquet('{pq_glob}') o JOIN normal_u u ON o.user_id = u.user_id
            GROUP BY 1 HAVING COUNT(DISTINCT o.user_id) >= 3
            ORDER BY ucnt DESC, plays DESC LIMIT {TARGET_N}
        )
        SELECT o.user_id, o.rec_mbid, o.artist_mbid, o.ts
        FROM read_parquet('{pq_glob}') o
        JOIN normal_u u ON o.user_id = u.user_id
        JOIN pop p ON o.rec_mbid = p.rec_mbid
        ORDER BY o.user_id, o.ts
        """
    ).fetchall()
    con.close()

    rec_to_idx: dict[str, int] = {}
    rec_artist: list[str] = []
    u_events: dict[int, list[tuple[int, int]]] = defaultdict(list)
    for uid, rmbid, ambid, ts in rows:
        ri = rec_to_idx.get(rmbid)
        if ri is None:
            ri = len(rec_to_idx)
            rec_to_idx[rmbid] = ri
            rec_artist.append(ambid)
        if u_events[uid] and u_events[uid][-1][0] == ri:
            continue
        u_events[uid].append((ri, ts))
    del rows
    gc.collect()
    n_items = len(rec_to_idx)

    users = sorted(u for u, evs in u_events.items() if len(evs) >= 8)
    train_sessions: list[list[int]] = []
    train_seen: dict[int, set[int]] = {}
    train_counts: dict[tuple[int, int], int] = defaultdict(int)
    eval_next_all: list[tuple[int, list[int], int]] = []
    eval_next_xart: list[tuple[int, list[int], int]] = []
    eval_future: dict[int, set[int]] = {}

    gap_s = 30 * 60
    for ui, uid in enumerate(users):
        evs = u_events[uid]
        sp = max(2, int(len(evs) * 0.8))
        tr, te = evs[:sp], evs[sp:]
        seen = set()
        cur = [tr[0][0]]
        seen.add(tr[0][0])
        train_counts[(ui, tr[0][0])] += 1
        for k in range(1, len(tr)):
            ri, ts = tr[k]
            seen.add(ri)
            train_counts[(ui, ri)] += 1
            if ts - tr[k - 1][1] <= gap_s:
                cur.append(ri)
            else:
                if len(cur) >= 2:
                    train_sessions.append(cur)
                cur = [ri]
        if len(cur) >= 2:
            train_sessions.append(cur)
        train_seen[ui] = seen

        fut = {ri for ri, _ in te if ri not in seen}
        if fut:
            eval_future[ui] = fut

        ctx = cur[-5:]
        seed_art = rec_artist[tr[-1][0]]
        if te and te[0][1] - tr[-1][1] <= gap_s and te[0][0] not in seen:
            eval_next_all.append((ui, ctx, te[0][0]))
            if rec_artist[te[0][0]] != seed_art:
                eval_next_xart.append((ui, ctx, te[0][0]))
        else:
            for k in range(1, len(te)):
                if te[k][1] - te[k - 1][1] <= gap_s and te[k][0] not in seen:
                    if rec_artist[te[k][0]] != rec_artist[te[k - 1][0]]:
                        eval_next_xart.append((ui, [te[k - 1][0]], te[k][0]))
                        break
    del u_events
    gc.collect()

    rng = np.random.default_rng(42)
    eval_disc_u = sorted(rng.choice(sorted(eval_future.keys()), size=min(1500, len(eval_future)), replace=False).tolist())
    eval_next_all = eval_next_all[:2000]
    eval_next_xart = eval_next_xart[:2000]
    print(
        f"[WS2] Matrix: users={len(users):,}, recs={n_items:,}, train_sessions={len(train_sessions):,}, "
        f"next_all={len(eval_next_all)}, next_xart={len(eval_next_xart)}, disc_u={len(eval_disc_u)}",
        flush=True,
    )

    ru, ci, vl = zip(*[(u, it, 1.0 + math.log1p(c)) for (u, it), c in train_counts.items()])
    X_raw = sparse.csr_matrix((np.array(vl, dtype=np.float32), (ru, ci)), shape=(len(users), n_items))
    del train_counts, ru, ci, vl
    gc.collect()
    X_bm25 = bm25_weight(X_raw, K1=1.2, B=0.75).tocsr().astype(np.float32)

    item_pop = np.diff(X_raw.tocsc().indptr).astype(np.float64)
    pop_order = np.argsort(-item_pop)
    pop_probs = (item_pop + 1.0) / (np.sum(item_pop) + n_items)
    head_1pct_set = set(pop_order[: max(1, n_items // 100)].tolist())

    art_mbid_to_row = {}
    with open(ROOT / "work/model/catalog.jsonl") as f:
        for line in f:
            o = json.loads(line)
            art_mbid_to_row[o["mbid"]] = int(o["row_id"])
    Y_art_u = np.load(ROOT / "work/model/artist_factors_i8.npy").astype(np.float32) / 127.0
    rec_to_art_row = np.array([art_mbid_to_row.get(a, -1) for a in rec_artist], dtype=np.int32)
    art_to_top_recs: dict[int, list[int]] = defaultdict(list)
    for ri in pop_order:
        ar = int(rec_to_art_row[int(ri)])
        if ar >= 0 and len(art_to_top_recs[ar]) < 5:
            art_to_top_recs[ar].append(int(ri))

    def filter_top20(ranked_ids, seen, excl_art=None):
        out = []
        for x in ranked_ids:
            xi = int(x)
            if xi in seen:
                continue
            if excl_art is not None and rec_artist[xi] == excl_art:
                continue
            out.append(xi)
            if len(out) == 20:
                break
        return out

    def eval_next_suite(cases, score_fn, exclude_same_artist=False):
        hr10, hr20, mrr20, nov10, head10, uniq_art10, ild10 = [], [], [], [], [], [], []
        cov = set()
        t_q0 = time.perf_counter()
        for ui, ctx, target in cases:
            seen = train_seen[ui]
            seed_art = rec_artist[ctx[-1]]
            recs = score_fn(ui, ctx, seen, seed_art if exclude_same_artist else None)
            top10 = recs[:10]
            top20 = recs[:20]
            cov.update(top20)
            hr10.append(1.0 if target in top10 else 0.0)
            if target in top20:
                hr20.append(1.0)
                mrr20.append(1.0 / (top20.index(target) + 1))
            else:
                hr20.append(0.0)
                mrr20.append(0.0)
            if top10:
                nov10.append(float(np.mean(-np.log2(np.maximum(pop_probs[top10], 1e-12)))))
                head10.append(sum(1 for x in top10 if x in head_1pct_set) / len(top10))
                uniq_art10.append(len({rec_artist[x] for x in top10}) / len(top10))
                arows = [int(rec_to_art_row[x]) for x in top10 if rec_to_art_row[x] >= 0]
                if len(arows) >= 2:
                    V = Y_art_u[arows]
                    sim = V @ V.T
                    ild10.append(float(1.0 - np.mean(sim[np.triu_indices(len(arows), k=1)])))
        ms_q = ((time.perf_counter() - t_q0) / max(1, len(cases))) * 1000.0
        return {
            "hr@10": round(float(np.mean(hr10)), 4),
            "hr@20": round(float(np.mean(hr20)), 4),
            "mrr@20": round(float(np.mean(mrr20)), 4),
            "novelty@10_bits": round(float(np.mean(nov10)), 2) if nov10 else 0.0,
            "head1pct_share@10": round(float(np.mean(head10)), 4) if head10 else 0.0,
            "unique_artists_ratio@10": round(float(np.mean(uniq_art10)), 4) if uniq_art10 else 0.0,
            "ild@10": round(float(np.mean(ild10)), 4) if ild10 else 0.0,
            "coverage@20": round(len(cov) / n_items, 4),
            "ms_per_query_py": round(ms_q, 3),
        }

    def eval_disc_suite(rec_fn):
        r10, r20, nd10 = [], [], []
        for ui in eval_disc_u:
            truth = eval_future[ui]
            recs = rec_fn(ui)
            h10 = [1 if x in truth else 0 for x in recs[:10]]
            h20 = [1 if x in truth else 0 for x in recs[:20]]
            r10.append(sum(h10) / len(truth))
            r20.append(sum(h20) / len(truth))
            dcg = sum(h / math.log2(i + 2) for i, h in enumerate(h10))
            idcg = sum(1.0 / math.log2(i + 2) for i in range(min(10, len(truth))))
            nd10.append(dcg / idcg if idcg > 0 else 0.0)
        return {
            "recall@10": round(float(np.mean(r10)), 4),
            "recall@20": round(float(np.mean(r20)), 4),
            "ndcg@10": round(float(np.mean(nd10)), 4),
        }

    results = {}

    results["1_Popularity"] = {
        "next_all": eval_next_suite(eval_next_all, lambda ui, ctx, seen, ea: filter_top20(pop_order, seen, ea)),
        "next_cross_artist": eval_next_suite(eval_next_xart, lambda ui, ctx, seen, ea: filter_top20(pop_order, seen, ea), True),
        "user_discovery": eval_disc_suite(lambda ui: filter_top20(pop_order, train_seen[ui])),
    }

    def artist_als_next(ui, ctx, seen, ea):
        ar = int(rec_to_art_row[ctx[-1]])
        if ar < 0:
            return filter_top20(pop_order, seen, ea)
        sc = Y_art_u @ Y_art_u[ar]
        top_a = np.argpartition(-sc, 80)[:80]
        top_a = top_a[np.argsort(-sc[top_a])]
        cands = []
        for arow in top_a:
            cands.extend(art_to_top_recs.get(int(arow), []))
        return filter_top20(cands, seen, ea)

    results["2_Artist_ALS_Only"] = {
        "next_all": eval_next_suite(eval_next_all, artist_als_next),
        "next_cross_artist": eval_next_suite(eval_next_xart, artist_als_next, True),
    }

    t0 = time.perf_counter()
    bm25_knn = BM25Recommender(K=50, K1=1.2, B=0.75)
    bm25_knn.fit(X_raw, show_progress=False)
    sim_bm25 = bm25_knn.similarity.tocsr()
    dt_bknn = time.perf_counter() - t0
    bm25_adj_full: dict[int, list[tuple[int, float]]] = {}
    for i in range(n_items):
        s, e = sim_bm25.indptr[i], sim_bm25.indptr[i + 1]
        if e > s:
            pairs = [(int(sim_bm25.indices[p]), float(sim_bm25.data[p])) for p in range(s, e) if int(sim_bm25.indices[p]) != i]
            pairs.sort(key=lambda x: -x[1])
            bm25_adj_full[i] = pairs

    def adj_next_fn(adj, cap_k):
        def _fn(ui, ctx, seen, ea):
            acc: dict[int, float] = defaultdict(float)
            for pos, ri in enumerate(reversed(ctx[-3:])):
                w = 1.0 / (pos + 1.0)
                for nb, sc in adj.get(ri, [])[:cap_k]:
                    acc[nb] += w * sc
            ranked = [k for k, _ in sorted(acc.items(), key=lambda x: -x[1])]
            return filter_top20(ranked, seen, ea)
        return _fn

    for K in (16, 24, 32, 50):
        results[f"3_BM25_ItemKNN_K{K}"] = {
            "train_s": round(dt_bknn, 2),
            "next_all": eval_next_suite(eval_next_all, adj_next_fn(bm25_adj_full, K)),
            "next_cross_artist": eval_next_suite(eval_next_xart, adj_next_fn(bm25_adj_full, K), True),
        }
        if K == 50:
            results[f"3_BM25_ItemKNN_K{K}"]["user_discovery"] = eval_disc_suite(
                lambda ui: bm25_knn.recommend(ui, X_raw[ui], N=20, filter_already_liked_items=True)[0].tolist()
            )
    del bm25_knn, sim_bm25
    gc.collect()

    t0 = time.perf_counter()
    cos_knn = CosineRecommender(K=50)
    cos_knn.fit(X_raw, show_progress=False)
    sim_cos = cos_knn.similarity.tocsr()
    dt_cknn = time.perf_counter() - t0
    cos_adj: dict[int, list[tuple[int, float]]] = {}
    for i in range(n_items):
        s, e = sim_cos.indptr[i], sim_cos.indptr[i + 1]
        if e > s:
            pairs = [(int(sim_cos.indices[p]), float(sim_cos.data[p])) for p in range(s, e) if int(sim_cos.indices[p]) != i]
            pairs.sort(key=lambda x: -x[1])
            cos_adj[i] = pairs
    for K in (24, 50):
        results[f"4_Cosine_ItemKNN_K{K}"] = {
            "train_s": round(dt_cknn, 2),
            "next_all": eval_next_suite(eval_next_all, adj_next_fn(cos_adj, K)),
            "next_cross_artist": eval_next_suite(eval_next_xart, adj_next_fn(cos_adj, K), True),
        }
    del cos_knn, sim_cos, cos_adj
    gc.collect()

    t0 = time.perf_counter()
    item_sc = Counter()
    pair_sc: dict[tuple[int, int], float] = defaultdict(float)
    for sess in train_sessions:
        L = len(sess)
        for i in range(L):
            a = sess[i]
            item_sc[a] += 1
            for j in range(max(0, i - 3), min(L, i + 4)):
                if i != j and a != sess[j]:
                    pair_sc[(a, sess[j])] += 1.0 / abs(i - j)
    total_occ = max(1, sum(item_sc.values()))
    npmi_adj: dict[int, list[tuple[int, float]]] = defaultdict(list)
    for (a, b), c in pair_sc.items():
        if c < 1.5:
            continue
        p_ab = c / total_occ
        p_a = item_sc[a] / total_occ
        p_b = item_sc[b] / total_occ
        pmi = math.log(max(p_ab / max(p_a * p_b, 1e-12), 1e-12))
        npmi = pmi / max(-math.log(max(p_ab, 1e-12)), 1e-6)
        if npmi > 0:
            npmi_adj[a].append((b, npmi * (c / (c + 3.0))))
    for a in npmi_adj:
        npmi_adj[a].sort(key=lambda x: -x[1])
        npmi_adj[a] = npmi_adj[a][:50]
    dt_npmi = time.perf_counter() - t0
    for K in (24, 50):
        results[f"5_Session_NPMI_K{K}"] = {
            "train_s": round(dt_npmi, 2),
            "next_all": eval_next_suite(eval_next_all, adj_next_fn(npmi_adj, K)),
            "next_cross_artist": eval_next_suite(eval_next_xart, adj_next_fn(npmi_adj, K), True),
        }

    t0 = time.perf_counter()
    item_to_sess: dict[int, list[int]] = defaultdict(list)
    sess_sets = [set(s) for s in train_sessions]
    for si, sset in enumerate(sess_sets):
        for ri in sset:
            if len(item_to_sess[ri]) < 300:
                item_to_sess[ri].append(si)
    dt_vsknn = time.perf_counter() - t0

    def vsknn_next(ui, ctx, seen, ea):
        ctx_w = {ri: 1.0 / (pos + 1.0) for pos, ri in enumerate(reversed(ctx[-5:]))}
        cand_sess: dict[int, float] = defaultdict(float)
        for ri, w in ctx_w.items():
            for si in item_to_sess.get(ri, []):
                cand_sess[si] += w
        top_s = sorted(
            ((si, sc / math.sqrt(len(sess_sets[si]))) for si, sc in cand_sess.items()),
            key=lambda x: -x[1],
        )[:100]
        acc: dict[int, float] = defaultdict(float)
        for si, sim in top_s:
            for ri in sess_sets[si]:
                acc[ri] += sim
        ranked = [k for k, _ in sorted(acc.items(), key=lambda x: -x[1])]
        return filter_top20(ranked, seen, ea)

    results["6_Session_VSKNN"] = {
        "index_s": round(dt_vsknn, 2),
        "next_all": eval_next_suite(eval_next_all, vsknn_next),
        "next_cross_artist": eval_next_suite(eval_next_xart, vsknn_next, True),
    }
    del item_to_sess, sess_sets
    gc.collect()

    p_rows, p_cols, p_vals = [], [], []
    shift = math.log(5.0)
    for (a, b), c in pair_sc.items():
        if c < 1.5:
            continue
        p_ab = c / total_occ
        p_a = item_sc[a] / total_occ
        p_b = item_sc[b] / total_occ
        sppmi = math.log(max(p_ab / max(p_a * p_b, 1e-12), 1e-12)) - shift
        if sppmi > 0:
            p_rows.append(a); p_cols.append(b); p_vals.append(sppmi)
    M_sppmi = sparse.csr_matrix((np.array(p_vals, dtype=np.float32), (p_rows, p_cols)), shape=(n_items, n_items))
    del pair_sc, p_rows, p_cols, p_vals
    gc.collect()

    def dense_next_fn(E_u):
        def _fn(ui, ctx, seen, ea):
            q = np.zeros(E_u.shape[1], dtype=np.float32)
            for pos, ri in enumerate(reversed(ctx[-3:])):
                q += (1.0 / (pos + 1.0)) * E_u[ri]
            qn = np.linalg.norm(q)
            if qn < 1e-8:
                return filter_top20(pop_order, seen, ea)
            sc = E_u @ (q / qn)
            top = np.argpartition(-sc, 80)[:80]
            top = top[np.argsort(-sc[top])]
            return filter_top20(top, seen, ea)
        return _fn

    for dim in (64, 128):
        t0 = time.perf_counter()
        emb = TruncatedSVD(n_components=dim, random_state=42).fit_transform(M_sppmi).astype(np.float32)
        emb /= np.maximum(np.linalg.norm(emb, axis=1, keepdims=True), 1e-8)
        dt = time.perf_counter() - t0
        results[f"7a_Track2Vec_SPPMI_{dim}d"] = {
            "train_s": round(dt, 2),
            "next_all": eval_next_suite(eval_next_all, dense_next_fn(emb)),
            "next_cross_artist": eval_next_suite(eval_next_xart, dense_next_fn(emb), True),
        }
        del emb
    del M_sppmi
    gc.collect()

    t0 = time.perf_counter()
    emb_sgns = train_true_sgns_track2vec(train_sessions, n_items, dim=64, epochs=4, seed=42)
    dt_sgns = time.perf_counter() - t0
    results["7b_Track2Vec_SGNS_64d"] = {
        "train_s": round(dt_sgns, 2),
        "next_all": eval_next_suite(eval_next_all, dense_next_fn(emb_sgns)),
        "next_cross_artist": eval_next_suite(eval_next_xart, dense_next_fn(emb_sgns), True),
    }
    del emb_sgns
    gc.collect()

    rec_als64_u = None
    for dim in (64, 128):
        t0 = time.perf_counter()
        als = AlternatingLeastSquares(factors=dim, regularization=0.05, iterations=20, random_state=42)
        als.fit(X_bm25, show_progress=False)
        dt = time.perf_counter() - t0
        Y = als.item_factors.astype(np.float32)
        Y_u = Y / np.maximum(np.linalg.norm(Y, axis=1, keepdims=True), 1e-8)
        if dim == 64:
            rec_als64_u = Y_u.copy()
        results[f"8_Recording_BM25_ALS_{dim}d"] = {
            "train_s": round(dt, 2),
            "next_all": eval_next_suite(eval_next_all, dense_next_fn(Y_u)),
            "next_cross_artist": eval_next_suite(eval_next_xart, dense_next_fn(Y_u), True),
            "user_discovery": eval_disc_suite(lambda ui, _m=als: _m.recommend(ui, X_bm25[ui], N=20, filter_already_liked_items=True)[0].tolist()),
        }
        del als, Y, Y_u
        gc.collect()

    def build_fused_graph(cap_k: int, max_same_artist: int | None) -> dict[int, list[tuple[int, float]]]:
        fused: dict[int, list[tuple[int, float]]] = {}
        for i in range(n_items):
            scores: dict[int, float] = defaultdict(float)
            for r, (j, _) in enumerate(bm25_adj_full.get(i, [])[:50]):
                scores[j] += 1.2 / (15.0 + r)
            for r, (j, _) in enumerate(npmi_adj.get(i, [])[:50]):
                scores[j] += 1.0 / (15.0 + r)
            if not scores:
                continue
            ranked = sorted(scores.items(), key=lambda x: -x[1])
            if max_same_artist is None:
                fused[i] = ranked[:cap_k]
            else:
                src_a = rec_artist[i]
                same_list, xart_list = [], []
                for j, sc in ranked:
                    if rec_artist[j] == src_a:
                        if len(same_list) < max_same_artist:
                            same_list.append((j, sc))
                    else:
                        if len(xart_list) < cap_k:
                            xart_list.append((j, sc))
                    if len(same_list) >= max_same_artist and len(xart_list) >= cap_k:
                        break
                n_xart_keep = min(len(xart_list), max(cap_k - len(same_list), cap_k - max_same_artist))
                combined = xart_list[:n_xart_keep] + same_list[: cap_k - n_xart_keep]
                combined.sort(key=lambda x: -x[1])
                fused[i] = combined[:cap_k]
        return fused

    storage_sweep = {}
    fused_bal_24 = None
    for K in (16, 24, 32):
        g_uncon = build_fused_graph(K, max_same_artist=None)
        g_bal = build_fused_graph(K, max_same_artist=4)
        st_uncon = measure_csr_zstd_bytes(g_uncon, n_items)
        st_bal = measure_csr_zstd_bytes(g_bal, n_items)
        storage_sweep[f"K{K}_unconstrained"] = st_uncon
        storage_sweep[f"K{K}_balanced_le4same"] = st_bal
        results[f"9a_FusedSparseGraph_K{K}_Unconstrained"] = {
            "storage": st_uncon,
            "next_all": eval_next_suite(eval_next_all, adj_next_fn(g_uncon, K)),
            "next_cross_artist": eval_next_suite(eval_next_xart, adj_next_fn(g_uncon, K), True),
        }
        results[f"9b_FusedSparseGraph_K{K}_CrossArtBalanced"] = {
            "storage": st_bal,
            "next_all": eval_next_suite(eval_next_all, adj_next_fn(g_bal, K)),
            "next_cross_artist": eval_next_suite(eval_next_xart, adj_next_fn(g_bal, K), True),
        }
        if K == 24:
            fused_bal_24 = g_bal
        del g_uncon

    assert fused_bal_24 is not None and rec_als64_u is not None
    fg24_fn = adj_next_fn(fused_bal_24, 24)
    rals64_fn = dense_next_fn(rec_als64_u)

    def hybrid_b_fn(ui, ctx, seen, ea):
        rrf: dict[int, float] = defaultdict(float)
        for r, x in enumerate(fg24_fn(ui, ctx, seen, ea)):
            rrf[x] += 1.4 / (15.0 + r)
        for r, x in enumerate(artist_als_next(ui, ctx, seen, ea)):
            rrf[x] += 0.45 / (15.0 + r)
        return filter_top20([k for k, _ in sorted(rrf.items(), key=lambda x: -x[1])], seen, ea)

    def hybrid_c_fn(ui, ctx, seen, ea):
        rrf: dict[int, float] = defaultdict(float)
        for r, x in enumerate(fg24_fn(ui, ctx, seen, ea)):
            rrf[x] += 1.4 / (15.0 + r)
        for r, x in enumerate(artist_als_next(ui, ctx, seen, ea)):
            rrf[x] += 0.45 / (15.0 + r)
        for r, x in enumerate(rals64_fn(ui, ctx, seen, ea)):
            rrf[x] += 0.45 / (15.0 + r)
        return filter_top20([k for k, _ in sorted(rrf.items(), key=lambda x: -x[1])], seen, ea)

    results["10_HybridB_FusedGraphK24_Plus_ArtistALS"] = {
        "next_all": eval_next_suite(eval_next_all, hybrid_b_fn),
        "next_cross_artist": eval_next_suite(eval_next_xart, hybrid_b_fn, True),
    }
    results["11_HybridC_FusedGraphK24_Plus_ArtistALS_Plus_RecALS64"] = {
        "next_all": eval_next_suite(eval_next_all, hybrid_c_fn),
        "next_cross_artist": eval_next_suite(eval_next_xart, hybrid_c_fn, True),
    }

    shutil.rmtree(org_dir, ignore_errors=True)

    out = {
        "duration_s": round(time.time() - t_all, 1),
        "organic_5d_pool": {
            "listens": int(tot[0]),
            "users": int(tot[1]),
            "distinct_recordings": int(tot[2]),
            "distinct_artists": int(tot[3]),
        },
        "catalog_size_coverage_curve": cov_curve,
        "benchmark_setup": {
            "n_users": len(users),
            "n_recordings": n_items,
            "n_train_sessions": len(train_sessions),
            "eval_next_all": len(eval_next_all),
            "eval_next_xart": len(eval_next_xart),
            "eval_disc_u": len(eval_disc_u),
        },
        "csr_storage_sweep_100k": storage_sweep,
        "models": results,
    }
    OUT.write_text(json.dumps(out, indent=2) + "\n")
    print(f"\n[WS2] Saved complete 100k recording benchmark -> {OUT}", flush=True)


if __name__ == "__main__":
    main()
