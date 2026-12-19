"""Strict listened_at temporal evaluation comparing 200,000 vs 300,000 recording graphs.

Zero-leakage evaluation design:
  - Global UTC timestamp cutoff `T_SPLIT = max_ts - eval_holdout_days * 86400`.
  - Train events: strictly `ts < T_SPLIT` (~12 full days).
  - Test events:  strictly `ts >= T_SPLIT` (final 3 full days).
  - Catalog selection (`200k` vs `300k`), BM25-ItemKNN, Session NPMI, and popularity priors
    are fitted EXCLUSIVELY on `ts < T_SPLIT`.
  - Test evaluation pool is constructed ONCE globally from ALL clean organic listens in the
    3-day holdout so `200k` and `300k` are compared apples-to-apples on BOTH:
      1. End-to-End Unfiltered metrics (full real-world holdout; OOV seed or OOV target = miss!)
      2. In-Catalog Conditional metrics (seed & target inside model catalog)
      3. Shared-200k Intersection metrics (proves whether 300k helps or dilutes core tracks!)
  - Measures exact storage (`rec_graph.csr` + `rec_catalog.sqlite` + `.tar.xz`), peak RSS,
    build latency, lookup latency, cross-artist discovery, diversity (ILD@10, unique artists),
    novelty (bits), head-1% popularity bias, and catalog coverage@20.
"""

from __future__ import annotations

import gc
import json
import math
import shutil
import tempfile
import time
from collections import defaultdict
from pathlib import Path
from typing import Any

import duckdb
import numpy as np
from scipy import sparse

from rec_builder.monitor import StageMonitor, append_telemetry
from .config import RecGraphConfig
from .graph_core import (
    FusedCSRGraph,
    build_bm25_itemknn_csr,
    build_session_npmi_csr_duckdb,
    fuse_sparse_graph,
    graph_structure_stats,
    write_csr_file,
)
from .package import build_rec_catalog_sqlite, create_deterministic_tar_xz, load_phase31_artist_map


def _create_clean_events_table(
    con: duckdb.DuckDBPyConnection,
    cfg: RecGraphConfig,
) -> dict[str, int]:
    """Create a deduplicated, burst-bot-filtered organic events table in DuckDB."""
    pq_glob = str(cfg.organic_dir / "org_*.parquet")
    con.execute(
        f"""
        CREATE OR REPLACE TEMP TABLE clean_events AS
        WITH dedup AS (
            SELECT
                user_id,
                rec_mbid,
                FIRST(artist_mbid) AS artist_mbid,
                FIRST(recording_name) AS recording_name,
                FIRST(artist_name) AS artist_name,
                ts
            FROM read_parquet('{pq_glob}')
            GROUP BY user_id, rec_mbid, ts
        ),
        daily_u AS (
            SELECT user_id, CAST(ts / 86400 AS BIGINT) AS day_b, COUNT(*) AS dplays
            FROM dedup
            GROUP BY 1, 2
        ),
        user_stats AS (
            SELECT user_id, SUM(dplays) AS tot_plays, MAX(dplays) AS max_day_plays
            FROM daily_u
            GROUP BY 1
        ),
        clean_u AS (
            SELECT user_id
            FROM user_stats
            WHERE tot_plays BETWEEN {cfg.min_user_plays} AND {cfg.max_user_plays_total}
              AND max_day_plays <= {cfg.max_user_plays_per_day}
        )
        SELECT d.user_id, d.rec_mbid, d.artist_mbid, d.recording_name, d.artist_name, d.ts
        FROM dedup d
        JOIN clean_u u ON d.user_id = u.user_id
        """
    )

    # Remove consecutive A->A self-repeats per user
    con.execute(
        """
        CREATE OR REPLACE TEMP TABLE clean_norep AS
        WITH lagged AS (
            SELECT
                user_id,
                rec_mbid,
                artist_mbid,
                recording_name,
                artist_name,
                ts,
                LAG(rec_mbid) OVER (PARTITION BY user_id ORDER BY ts, rec_mbid) AS prev_rec
            FROM clean_events
        )
        SELECT user_id, rec_mbid, artist_mbid, recording_name, artist_name, ts
        FROM lagged
        WHERE prev_rec IS NULL OR prev_rec <> rec_mbid
        """
    )
    con.execute("DROP TABLE clean_events;")

    row = con.execute(
        """
        SELECT COUNT(*), COUNT(DISTINCT user_id), COUNT(DISTINCT rec_mbid),
               COUNT(DISTINCT artist_mbid), MIN(ts), MAX(ts)
        FROM clean_norep
        """
    ).fetchone()
    return {
        "clean_events_norep": int(row[0]),
        "clean_users": int(row[1]),
        "clean_recordings": int(row[2]),
        "clean_artists": int(row[3]),
        "min_ts": int(row[4]),
        "max_ts": int(row[5]),
    }


def _build_global_eval_cases(
    con: duckdb.DuckDBPyConnection,
    t_split: int,
    gap_s: int,
    seed: int = 42,
) -> dict[str, Any]:
    """Construct unified, catalog-agnostic evaluation suites strictly from ts >= t_split.

    All IDs are MBIDs so any catalog size (200k or 300k) can be evaluated on the EXACT same
    real-world user listening transitions without catalog-selection bias.
    """
    # Users active in BOTH train (ts < t_split, >= 5 plays) and test (ts >= t_split, >= 2 plays)
    con.execute(
        f"""
        CREATE OR REPLACE TEMP TABLE eval_users AS
        SELECT user_id
        FROM clean_norep
        GROUP BY 1
        HAVING SUM(CASE WHEN ts < {t_split} THEN 1 ELSE 0 END) >= 5
           AND SUM(CASE WHEN ts >= {t_split} THEN 1 ELSE 0 END) >= 2
        """
    )

    # Fetch train seen sets (MBIDs) and test ordered transitions for eval_users
    tr_rows = con.execute(
        f"""
        SELECT e.user_id, e.rec_mbid
        FROM clean_norep e
        JOIN eval_users u ON e.user_id = u.user_id
        WHERE e.ts < {t_split}
        GROUP BY 1, 2
        """
    ).fetchall()
    train_seen_mbids: dict[int, set[str]] = defaultdict(set)
    for uid, rmbid in tr_rows:
        train_seen_mbids[int(uid)].add(rmbid)
    del tr_rows

    te_rows = con.execute(
        f"""
        SELECT e.user_id, e.rec_mbid, e.artist_mbid, e.ts
        FROM clean_norep e
        JOIN eval_users u ON e.user_id = u.user_id
        WHERE e.ts >= {t_split}
        ORDER BY e.user_id, e.ts, e.rec_mbid
        """
    ).fetchall()

    te_by_user: dict[int, list[tuple[str, str, int]]] = defaultdict(list)
    for uid, rmbid, ambid, ts in te_rows:
        te_by_user[int(uid)].append((rmbid, ambid, int(ts)))
    del te_rows

    # Build global test cases:
    # 1. next_all: (uid, ctx_mbids[-3:], seed_artist_mbid, target_mbid, target_artist_mbid)
    # 2. next_xart: cross-artist continuation within 30 min where target unseen in train
    # 3. user_future: dict[uid, set[unseen_target_mbids]] for user discovery
    all_next_cases: list[tuple[int, list[str], str, str, str]] = []
    xart_next_cases: list[tuple[int, list[str], str, str, str]] = []
    user_future: dict[int, set[str]] = {}
    total_test_events = 0
    total_unseen_test_events = 0

    for uid in sorted(te_by_user.keys()):
        seen = train_seen_mbids[uid]
        evs = te_by_user[uid]
        total_test_events += len(evs)
        fut = {r for r, _, _ in evs if r not in seen}
        total_unseen_test_events += len(fut)
        if fut:
            user_future[uid] = fut

        # Collect up to 2 valid next-song transitions per user (first all-track, first cross-artist)
        got_all = False
        got_xart = False
        cur_ctx: list[str] = [evs[0][0]]
        for k in range(1, len(evs)):
            r_cur, a_cur, ts_cur = evs[k]
            r_prev, a_prev, ts_prev = evs[k - 1]
            if ts_cur - ts_prev <= gap_s:
                if r_cur not in seen:
                    if not got_all:
                        all_next_cases.append((uid, list(cur_ctx[-3:]), a_prev, r_cur, a_cur))
                        got_all = True
                    if not got_xart and a_cur != a_prev:
                        xart_next_cases.append((uid, list(cur_ctx[-3:]), a_prev, r_cur, a_cur))
                        got_xart = True
                cur_ctx.append(r_cur)
            else:
                cur_ctx = [r_cur]
            if got_all and got_xart:
                break

    rng = np.random.default_rng(seed)
    if len(all_next_cases) > 5000:
        idx = sorted(rng.choice(len(all_next_cases), size=5000, replace=False).tolist())
        all_next_cases = [all_next_cases[i] for i in idx]
    if len(xart_next_cases) > 5000:
        idx = sorted(rng.choice(len(xart_next_cases), size=5000, replace=False).tolist())
        xart_next_cases = [xart_next_cases[i] for i in idx]

    disc_users = sorted(user_future.keys())
    if len(disc_users) > 2500:
        disc_users = sorted(rng.choice(disc_users, size=2500, replace=False).tolist())

    con.execute("DROP TABLE eval_users;")
    return {
        "n_eval_users": len(te_by_user),
        "total_test_events": total_test_events,
        "total_unseen_test_events": total_unseen_test_events,
        "train_seen_mbids": train_seen_mbids,
        "all_next_cases": all_next_cases,
        "xart_next_cases": xart_next_cases,
        "disc_users": disc_users,
        "user_future": user_future,
    }


def _extract_catalog_and_train_matrix(
    con: duckdb.DuckDBPyConnection,
    target_n: int,
    t_split: int | None,
    phase31_artist_map: dict[str, int],
) -> dict[str, Any]:
    """Select top-N recordings strictly on `ts < t_split` (or full clean window if t_split is None)
    and build the user x recording sparse matrix + canonical metadata."""
    where_clause = f"WHERE ts < {t_split}" if t_split is not None else ""

    # Select top-N recordings ordered by unique listeners DESC, total plays DESC, rec_mbid ASC
    con.execute(
        f"""
        CREATE OR REPLACE TEMP TABLE _cat_pop AS
        WITH base AS (
            SELECT
                rec_mbid,
                COUNT(DISTINCT user_id) AS ucnt,
                COUNT(*) AS plays,
                MODE(artist_mbid) AS artist_mbid,
                MODE(recording_name) AS recording_name,
                MODE(artist_name) AS artist_name
            FROM clean_norep
            {where_clause}
            GROUP BY rec_mbid
        )
        SELECT
            CAST(ROW_NUMBER() OVER (ORDER BY ucnt DESC, plays DESC, rec_mbid ASC) - 1 AS INTEGER) AS rec_id,
            rec_mbid,
            artist_mbid,
            artist_name,
            recording_name,
            CAST(ucnt AS INTEGER) AS ucnt,
            CAST(plays AS INTEGER) AS plays
        FROM base
        ORDER BY ucnt DESC, plays DESC, rec_mbid ASC
        LIMIT {target_n}
        """
    )

    cat_rows = con.execute(
        "SELECT rec_id, rec_mbid, artist_mbid, artist_name, recording_name, ucnt, plays FROM _cat_pop ORDER BY rec_id"
    ).fetchall()
    n_items = len(cat_rows)

    rec_mbid_to_id: dict[str, int] = {}
    artist_mbid_to_int: dict[str, int] = {}
    rec_artist_int = np.empty(n_items, dtype=np.int32)
    artist_row_ids = np.empty(n_items, dtype=np.int32)
    item_pop = np.empty(n_items, dtype=np.float64)
    rec_meta_rows: list[tuple[int, str, str, str, str, int, int]] = []

    for rec_id, rmbid, ambid, aname, rname, ucnt, plays in cat_rows:
        rec_mbid_to_id[rmbid] = rec_id
        aint = artist_mbid_to_int.get(ambid)
        if aint is None:
            aint = len(artist_mbid_to_int)
            artist_mbid_to_int[ambid] = aint
        rec_artist_int[rec_id] = aint
        arow = phase31_artist_map.get(ambid, -1)
        artist_row_ids[rec_id] = arow
        item_pop[rec_id] = float(ucnt)
        rec_meta_rows.append((rec_id, rmbid, ambid, aname, rname, arow, ucnt))

    min_ucnt = int(cat_rows[-1][5]) if cat_rows else 0
    min_plays = int(cat_rows[-1][6]) if cat_rows else 0

    # Create indexed training events table for DuckDB Session NPMI and user-item CSR
    con.execute(
        f"""
        CREATE OR REPLACE TEMP TABLE _train_ev AS
        SELECT e.user_id, c.rec_id, e.ts
        FROM clean_norep e
        JOIN _cat_pop c ON e.rec_mbid = c.rec_mbid
        {('WHERE e.ts < ' + str(t_split)) if t_split is not None else ''}
        """
    )

    # Aggregate user x rec_id interaction matrix directly in DuckDB
    ui_arrays = con.execute(
        """
        WITH agg AS (
            SELECT user_id, rec_id, COUNT(*) AS cnt
            FROM _train_ev
            GROUP BY 1, 2
        ),
        umap AS (
            SELECT user_id, CAST(ROW_NUMBER() OVER (ORDER BY user_id) - 1 AS INTEGER) AS uidx
            FROM (SELECT DISTINCT user_id FROM agg)
        )
        SELECT u.uidx, a.rec_id, CAST(1.0 + LN(1.0 + a.cnt) AS FLOAT) AS w
        FROM agg a
        JOIN umap u ON a.user_id = u.user_id
        """
    ).fetchnumpy()

    n_users = int(ui_arrays["uidx"].max()) + 1 if len(ui_arrays["uidx"]) > 0 else 0
    X_raw = sparse.csr_matrix(
        (ui_arrays["w"].astype(np.float32, copy=False), (ui_arrays["uidx"], ui_arrays["rec_id"])),
        shape=(n_users, n_items),
    )

    train_total_events = int(
        con.execute(f"SELECT COUNT(*) FROM clean_norep {where_clause}").fetchone()[0]
    )
    train_covered_events = int(con.execute("SELECT COUNT(*) FROM _train_ev").fetchone()[0])

    # Keep _train_ev open for Session NPMI; drop _cat_pop
    con.execute("DROP TABLE _cat_pop;")
    del cat_rows, ui_arrays
    gc.collect()

    return {
        "n_items": n_items,
        "n_users": n_users,
        "nnz": int(X_raw.nnz),
        "min_unique_users": min_ucnt,
        "min_plays": min_plays,
        "n_unique_artists": len(artist_mbid_to_int),
        "train_play_coverage_pct": round(100.0 * train_covered_events / max(1, train_total_events), 2),
        "X_raw": X_raw,
        "rec_mbid_to_id": rec_mbid_to_id,
        "rec_artist_int": rec_artist_int,
        "artist_row_ids": artist_row_ids,
        "item_pop": item_pop,
        "rec_meta_rows": rec_meta_rows,
    }


def _evaluate_graph_on_suites(
    graph: FusedCSRGraph,
    rec_mbid_to_id: dict[str, int],
    rec_artist_int: np.ndarray,
    artist_row_ids: np.ndarray,
    item_pop: np.ndarray,
    Y_art_u: np.ndarray,
    eval_data: dict[str, Any],
    shared_200k_mbids: set[str] | None = None,
    single_seed: bool = False,
) -> dict[str, Any]:
    """Evaluate a FusedCSRGraph on next-song (all & cross-artist), single-seed Radio,
    and unseen user song discovery, returning both End-to-End (unfiltered) and In-Catalog metrics."""
    n = graph.n_recordings
    pop_probs = (item_pop + 1.0) / (np.sum(item_pop) + n)
    head_1pct_limit = max(1, n // 100)  # row_id is already ordered by descending popularity!

    # Pre-map user train seen sets to integer IDs for fast filtering
    train_seen_mbids: dict[int, set[str]] = eval_data["train_seen_mbids"]
    seen_cache: dict[int, set[int]] = {}

    def get_seen_ids(uid: int) -> set[int]:
        s = seen_cache.get(uid)
        if s is None:
            s = {rec_mbid_to_id[m] for m in train_seen_mbids[uid] if m in rec_mbid_to_id}
            seen_cache[uid] = s
        return s

    def score_context(ctx_ids: list[int], seen: set[int], excl_artist_int: int | None) -> list[int]:
        acc: dict[int, float] = {}
        use_ctx = ctx_ids[-1:] if single_seed else ctx_ids[-3:]
        for pos, ri in enumerate(reversed(use_ctx)):
            w_ctx = 1.0 / (pos + 1.0)
            nbrs, wts, _ = graph.neighbors(ri)
            for j, wt in zip(nbrs.tolist(), wts.tolist()):
                if j in seen:
                    continue
                if excl_artist_int is not None and int(rec_artist_int[j]) == excl_artist_int:
                    continue
                acc[j] = acc.get(j, 0.0) + w_ctx * (wt / 255.0)
        if not acc:
            return []
        ranked = sorted(acc.items(), key=lambda x: (-x[1], x[0]))
        return [k for k, _ in ranked[:20]]

    def run_next_suite(
        cases: list[tuple[int, list[str], str, str, str]],
        exclude_same_artist: bool,
    ) -> dict[str, Any]:
        e2e_hr10, e2e_hr20, e2e_mrr20 = [], [], []
        incat_hr10, incat_hr20, incat_mrr20 = [], [], []
        sh_hr10, sh_hr20, sh_mrr20 = [], [], []

        nov10, head10, uniq_art10, same_art10, ild10 = [], [], [], [], []
        cov_set: set[int] = set()
        n_seed_in = 0
        n_both_in = 0
        t0 = time.perf_counter()

        for uid, ctx_mbids, _seed_a, target_mbid, _target_a in cases:
            ctx_ids = [rec_mbid_to_id[m] for m in ctx_mbids if m in rec_mbid_to_id]
            seed_id = rec_mbid_to_id.get(ctx_mbids[-1])
            target_id = rec_mbid_to_id.get(target_mbid)
            in_shared = (
                shared_200k_mbids is not None
                and ctx_mbids[-1] in shared_200k_mbids
                and target_mbid in shared_200k_mbids
            )

            if seed_id is not None:
                n_seed_in += 1

            if not ctx_ids or (single_seed and seed_id is None):
                e2e_hr10.append(0.0)
                e2e_hr20.append(0.0)
                e2e_mrr20.append(0.0)
                continue

            seen = get_seen_ids(uid)
            excl_a = int(rec_artist_int[seed_id]) if (exclude_same_artist and seed_id is not None) else None
            recs = score_context(ctx_ids, seen, excl_a)
            top10 = recs[:10]
            top20 = recs[:20]
            cov_set.update(top20)

            hit10 = 1.0 if (target_id is not None and target_id in top10) else 0.0
            if target_id is not None and target_id in top20:
                hit20 = 1.0
                mrr = 1.0 / (top20.index(target_id) + 1)
            else:
                hit20 = 0.0
                mrr = 0.0

            e2e_hr10.append(hit10)
            e2e_hr20.append(hit20)
            e2e_mrr20.append(mrr)

            if seed_id is not None and target_id is not None:
                n_both_in += 1
                incat_hr10.append(hit10)
                incat_hr20.append(hit20)
                incat_mrr20.append(mrr)

            if in_shared:
                sh_hr10.append(hit10)
                sh_hr20.append(hit20)
                sh_mrr20.append(mrr)

            if top10:
                nov10.append(float(np.mean(-np.log2(np.maximum(pop_probs[top10], 1e-12)))))
                head10.append(sum(1 for x in top10 if x < head_1pct_limit) / len(top10))
                uniq_art10.append(len({int(rec_artist_int[x]) for x in top10}) / len(top10))
                if seed_id is not None:
                    sa = int(rec_artist_int[seed_id])
                    same_art10.append(sum(1 for x in top10 if int(rec_artist_int[x]) == sa) / len(top10))
                arows = [int(artist_row_ids[x]) for x in top10 if artist_row_ids[x] >= 0]
                if len(arows) >= 2:
                    V = Y_art_u[arows]
                    sim = V @ V.T
                    ild10.append(float(1.0 - np.mean(sim[np.triu_indices(len(arows), k=1)])))

        ms_per_q = ((time.perf_counter() - t0) / max(1, len(cases))) * 1000.0
        out = {
            "n_cases": len(cases),
            "seed_coverage_pct": round(100.0 * n_seed_in / max(1, len(cases)), 2),
            "pair_coverage_pct": round(100.0 * n_both_in / max(1, len(cases)), 2),
            "e2e_hr@10": round(float(np.mean(e2e_hr10)), 4),
            "e2e_hr@20": round(float(np.mean(e2e_hr20)), 4),
            "e2e_mrr@20": round(float(np.mean(e2e_mrr20)), 4),
            "incat_hr@10": round(float(np.mean(incat_hr10)), 4) if incat_hr10 else 0.0,
            "incat_hr@20": round(float(np.mean(incat_hr20)), 4) if incat_hr20 else 0.0,
            "incat_mrr@20": round(float(np.mean(incat_mrr20)), 4) if incat_mrr20 else 0.0,
            "novelty@10_bits": round(float(np.mean(nov10)), 2) if nov10 else 0.0,
            "head1pct_share@10": round(float(np.mean(head10)), 4) if head10 else 0.0,
            "unique_artists_ratio@10": round(float(np.mean(uniq_art10)), 4) if uniq_art10 else 0.0,
            "same_artist_ratio@10": round(float(np.mean(same_art10)), 4) if same_art10 else 0.0,
            "ild@10": round(float(np.mean(ild10)), 4) if ild10 else 0.0,
            "catalog_coverage@20": round(len(cov_set) / max(1, n), 4),
            "unique_recs_recommended": len(cov_set),
            "ms_per_query_py": round(ms_per_q, 3),
        }
        if sh_hr10:
            out["shared200k_hr@10"] = round(float(np.mean(sh_hr10)), 4)
            out["shared200k_hr@20"] = round(float(np.mean(sh_hr20)), 4)
            out["shared200k_mrr@20"] = round(float(np.mean(sh_mrr20)), 4)
        return out

    # User song discovery (aggregate neighbors of user's top-25 train tracks)
    def run_user_discovery() -> dict[str, Any]:
        e2e_r10, e2e_r20, e2e_nd10 = [], [], []
        incat_r10, incat_r20, incat_nd10 = [], [], []
        for uid in eval_data["disc_users"]:
            truth_all = eval_data["user_future"][uid]
            truth_ids = {rec_mbid_to_id[m] for m in truth_all if m in rec_mbid_to_id}
            seen = get_seen_ids(uid)
            acc: dict[int, float] = {}
            # Expand up to 40 distinct seen tracks from user history
            seeds = sorted(seen)[:40]
            for ri in seeds:
                nbrs, wts, _ = graph.neighbors(ri)
                for j, wt in zip(nbrs.tolist(), wts.tolist()):
                    if j not in seen:
                        acc[j] = acc.get(j, 0.0) + (wt / 255.0)
            recs = [k for k, _ in sorted(acc.items(), key=lambda x: (-x[1], x[0]))[:20]]
            h10 = [1 if x in truth_ids else 0 for x in recs[:10]]
            h20 = [1 if x in truth_ids else 0 for x in recs[:20]]

            # End-to-end divides by ALL future unseen tracks (including OOV!)
            e2e_r10.append(sum(h10) / max(1, len(truth_all)))
            e2e_r20.append(sum(h20) / max(1, len(truth_all)))
            dcg = sum(h / math.log2(i + 2) for i, h in enumerate(h10))
            idcg_all = sum(1.0 / math.log2(i + 2) for i in range(min(10, len(truth_all))))
            e2e_nd10.append(dcg / idcg_all if idcg_all > 0 else 0.0)

            if truth_ids:
                incat_r10.append(sum(h10) / len(truth_ids))
                incat_r20.append(sum(h20) / len(truth_ids))
                idcg_in = sum(1.0 / math.log2(i + 2) for i in range(min(10, len(truth_ids))))
                incat_nd10.append(dcg / idcg_in if idcg_in > 0 else 0.0)

        return {
            "n_users": len(eval_data["disc_users"]),
            "e2e_recall@10": round(float(np.mean(e2e_r10)), 4),
            "e2e_recall@20": round(float(np.mean(e2e_r20)), 4),
            "e2e_ndcg@10": round(float(np.mean(e2e_nd10)), 4),
            "incat_recall@10": round(float(np.mean(incat_r10)), 4) if incat_r10 else 0.0,
            "incat_recall@20": round(float(np.mean(incat_r20)), 4) if incat_r20 else 0.0,
            "incat_ndcg@10": round(float(np.mean(incat_nd10)), 4) if incat_nd10 else 0.0,
        }

    return {
        "next_all": run_next_suite(eval_data["all_next_cases"], exclude_same_artist=False),
        "next_cross_artist": run_next_suite(eval_data["xart_next_cases"], exclude_same_artist=True),
        "user_discovery": run_user_discovery(),
    }


def _measure_full_bundle_storage(
    graph: FusedCSRGraph,
    rec_meta_rows: list[tuple[int, str, str, str, str, int, int]],
    label: str,
) -> dict[str, Any]:
    """Measure exact uncompressed & iOS tar.xz sizes (csr + sqlite) in a temp folder."""
    tmp = Path(tempfile.mkdtemp(prefix=f"shaudi_size_{label}_"))
    try:
        bdir = tmp / "bundle"
        bdir.mkdir()
        csr_bytes = write_csr_file(graph, bdir / "rec_graph.csr")
        sq_info = build_rec_catalog_sqlite(
            bdir / "rec_catalog.sqlite",
            rec_meta_rows,
            {"label": label},
        )
        arch = create_deterministic_tar_xz(
            bdir,
            "shaudi-rec-graph-v1",
            ["rec_graph.csr", "rec_catalog.sqlite"],
            tmp / f"{label}.tar.xz",
            dict_size_mb=8,
            extreme=True,
        )
        uncomp = csr_bytes + sq_info["sqlite_bytes"]
        return {
            "csr_bytes": csr_bytes,
            "sqlite_bytes": sq_info["sqlite_bytes"],
            "total_uncompressed_bytes": uncomp,
            "tar_xz_bytes": arch["bytes"],
            "tar_xz_mb": round(arch["bytes"] / (1024 * 1024), 2),
            "uncompressed_mb": round(uncomp / (1024 * 1024), 2),
            "compression_ratio": round(uncomp / max(1, arch["bytes"]), 2),
            "compress_s": arch["compress_s"],
        }
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def run_200k_vs_300k_evaluation(cfg: RecGraphConfig) -> dict[str, Any]:
    """Run strict leak-free listened_at temporal evaluation comparing 200k vs 300k."""
    cfg.ensure_dirs()
    phase31_artist_map = load_phase31_artist_map(cfg.phase31_model_dir)
    Y_art_u = np.load(cfg.phase31_model_dir / "artist_factors_i8.npy").astype(np.float32) / 127.0

    with StageMonitor("rec_graph_eval_200k_vs_300k", cfg.work_dir) as mon:
        con = duckdb.connect()
        con.execute(f"SET memory_limit='{cfg.duckdb_memory_limit}'")
        con.execute(f"SET threads={cfg.duckdb_threads}")
        con.execute(f"SET temp_directory='{cfg.duckdb_tmp_dir}'")

        pool_info = _create_clean_events_table(con, cfg)
        t_split = pool_info["max_ts"] - cfg.eval_holdout_days * 86400
        print(
            f"[eval] Clean pool: {pool_info['clean_events_norep']:,} norep events, "
            f"{pool_info['clean_users']:,} users, {pool_info['clean_recordings']:,} recs. "
            f"Strict temporal cutoff T_SPLIT={t_split} (holdout={cfg.eval_holdout_days}d)",
            flush=True,
        )

        # Coverage curve on strictly future held-out test events (ts >= t_split)
        tot_test_plays = int(
            con.execute(f"SELECT COUNT(*) FROM clean_norep WHERE ts >= {t_split}").fetchone()[0]
        )
        cov_curve: dict[str, Any] = {}
        for cap in (100_000, 150_000, 200_000, 250_000, 300_000):
            r = con.execute(
                f"""
                WITH tr_pop AS (
                    SELECT rec_mbid, COUNT(DISTINCT user_id) AS ucnt, COUNT(*) AS plays
                    FROM clean_norep WHERE ts < {t_split}
                    GROUP BY 1 ORDER BY ucnt DESC, plays DESC, rec_mbid ASC
                    LIMIT {cap}
                )
                SELECT
                    (SELECT COUNT(*) FROM tr_pop) AS n_cat,
                    (SELECT MIN(ucnt) FROM tr_pop) AS min_u,
                    COUNT(*) AS test_hits
                FROM clean_norep e
                JOIN tr_pop p ON e.rec_mbid = p.rec_mbid
                WHERE e.ts >= {t_split}
                """
            ).fetchone()
            cov_curve[f"top_{cap}"] = {
                "n_recordings": int(r[0]),
                "train_min_unique_users": int(r[1]),
                "future_test_play_coverage_pct": round(100.0 * int(r[2]) / max(1, tot_test_plays), 2),
            }
        print("[eval] Future test play coverage curve:", json.dumps(cov_curve, indent=2), flush=True)

        eval_data = _build_global_eval_cases(con, t_split=t_split, gap_s=cfg.session_gap_s, seed=cfg.seed)
        print(
            f"[eval] Global test cases: users={eval_data['n_eval_users']:,}, "
            f"next_all={len(eval_data['all_next_cases']):,}, "
            f"next_xart={len(eval_data['xart_next_cases']):,}, "
            f"disc_users={len(eval_data['disc_users']):,}",
            flush=True,
        )

        shared_200k_mbids: set[str] | None = None
        configs_report: dict[str, Any] = {}

        for target_n in (200_000, 300_000):
            label = f"{target_n // 1000}k"
            print(f"\n[eval] === Evaluating N={target_n:,} ({label}) ===", flush=True)
            t_cfg0 = time.perf_counter()

            data = _extract_catalog_and_train_matrix(
                con=con,
                target_n=target_n,
                t_split=t_split,
                phase31_artist_map=phase31_artist_map,
            )
            if target_n == 200_000:
                shared_200k_mbids = set(data["rec_mbid_to_id"].keys())

            print(
                f"[eval][{label}] Matrix: users={data['n_users']:,}, recs={data['n_items']:,}, "
                f"nnz={data['nnz']:,}, min_users={data['min_unique_users']}, "
                f"train_cov={data['train_play_coverage_pct']}%",
                flush=True,
            )

            # Build base CSRs once per catalog size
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
            print(
                f"[eval][{label}] Built BM25-KNN ({dt_bm25:.1f}s, nnz={bm25_csr.nnz:,}) & "
                f"Session NPMI ({dt_npmi:.1f}s, sessions={npmi_stats['n_sessions']:,}, nnz={npmi_stats['npmi_nnz']:,})",
                flush=True,
            )

            # Variant sweep on precomputed CSRs:
            # 1. Primary: K=24, max_same_artist=4, max_per_other_artist=2, gamma=0.0
            # 2. Ablation: K=24, max_same_artist=4, max_per_other_artist=None, gamma=0.0
            # 3. Ablation: K=24, max_same_artist=4, max_per_other_artist=2, gamma=0.15 (pop debias)
            # 4. Ablation: K=24, Unconstrained (shows album-order trap!)
            # 5. K sensitivity: K=16 and K=32 (balanced, max_per_other_artist=2)
            variants = [
                ("K24_bal_perArt2_g0", 24, 4, 2, 0.0, True),
                ("K24_bal_perArtNone_g0", 24, 4, None, 0.0, False),
                ("K24_bal_perArt2_g015", 24, 4, 2, 0.15, False),
                ("K24_unconstrained", 24, None, None, 0.0, False),
                ("K16_bal_perArt2_g0", 16, 4, 2, 0.0, False),
                ("K32_bal_perArt2_g0", 32, 4, 2, 0.0, False),
            ]
            var_results: dict[str, Any] = {}
            storage_primary: dict[str, Any] | None = None

            for vname, cap_k, m_same, m_other, gamma, measure_pkg in variants:
                t_f0 = time.perf_counter()
                g = fuse_sparse_graph(
                    bm25_csr=bm25_csr,
                    npmi_csr=npmi_csr,
                    rec_artist_int=data["rec_artist_int"],
                    artist_row_ids=data["artist_row_ids"],
                    item_pop=data["item_pop"],
                    cap_k=cap_k,
                    max_same_artist=m_same,
                    max_per_other_artist=m_other,
                    pop_debias_gamma=gamma,
                    rrf_bm25_w=cfg.rrf_bm25_w,
                    rrf_npmi_w=cfg.rrf_npmi_w,
                    rrf_k=cfg.rrf_k,
                    raw_pool_k=cfg.raw_k,
                )
                dt_fuse = time.perf_counter() - t_f0
                metrics = _evaluate_graph_on_suites(
                    graph=g,
                    rec_mbid_to_id=data["rec_mbid_to_id"],
                    rec_artist_int=data["rec_artist_int"],
                    artist_row_ids=data["artist_row_ids"],
                    item_pop=data["item_pop"],
                    Y_art_u=Y_art_u,
                    eval_data=eval_data,
                    shared_200k_mbids=shared_200k_mbids,
                    single_seed=False,
                )
                # Also measure single-seed Radio cross-artist accuracy on primary K=24 variants
                radio_single = None
                if cap_k == 24 and m_same == 4:
                    radio_single = _evaluate_graph_on_suites(
                        graph=g,
                        rec_mbid_to_id=data["rec_mbid_to_id"],
                        rec_artist_int=data["rec_artist_int"],
                        artist_row_ids=data["artist_row_ids"],
                        item_pop=data["item_pop"],
                        Y_art_u=Y_art_u,
                        eval_data=eval_data,
                        shared_200k_mbids=shared_200k_mbids,
                        single_seed=True,
                    )["next_cross_artist"]

                g_stats = graph_structure_stats(g)
                entry: dict[str, Any] = {
                    "fuse_s": round(dt_fuse, 2),
                    "structure": g_stats,
                    "metrics": metrics,
                }
                if radio_single is not None:
                    entry["single_seed_radio_xart"] = radio_single
                if measure_pkg:
                    storage_primary = _measure_full_bundle_storage(g, data["rec_meta_rows"], label)
                    entry["bundle_storage"] = storage_primary

                var_results[vname] = entry
                print(
                    f"[eval][{label}][{vname}] "
                    f"e2e_xart_HR@20={metrics['next_cross_artist']['e2e_hr@20']:.4f} "
                    f"incat_xart_HR@20={metrics['next_cross_artist']['incat_hr@20']:.4f} "
                    f"e2e_all_HR@20={metrics['next_all']['e2e_hr@20']:.4f} "
                    f"disc_e2e_NDCG@10={metrics['user_discovery']['e2e_ndcg@10']:.4f} "
                    f"uniqArt={metrics['next_all']['unique_artists_ratio@10']:.3f} "
                    f"head1%={metrics['next_cross_artist']['head1pct_share@10']:.3f}",
                    flush=True,
                )
                del g
                gc.collect()

            configs_report[label] = {
                "target_n": target_n,
                "actual_n": data["n_items"],
                "n_train_users": data["n_users"],
                "train_nnz": data["nnz"],
                "min_unique_users": data["min_unique_users"],
                "min_plays": data["min_plays"],
                "n_unique_artists": data["n_unique_artists"],
                "train_play_coverage_pct": data["train_play_coverage_pct"],
                "future_test_play_coverage_pct": cov_curve[f"top_{target_n}"]["future_test_play_coverage_pct"],
                "bm25_fit_s": round(dt_bm25, 2),
                "npmi_fit_s": round(dt_npmi, 2),
                "npmi_stats": npmi_stats,
                "total_eval_s": round(time.perf_counter() - t_cfg0, 1),
                "primary_bundle_storage": storage_primary,
                "variants": var_results,
            }

            del bm25_csr, npmi_csr, data
            gc.collect()

        con.close()
        mon.stats.extra = {
            "t_split": t_split,
            "holdout_days": cfg.eval_holdout_days,
            "eval_users": eval_data["n_eval_users"],
        }

    append_telemetry(cfg.telemetry_path, mon.stats)

    report = {
        "temporal_split": {
            "method": "strict_global_listened_at_utc_cutoff",
            "min_listened_at": pool_info["min_ts"],
            "max_listened_at": pool_info["max_ts"],
            "t_split_utc": t_split,
            "train_span_days": round((t_split - pool_info["min_ts"]) / 86400.0, 2),
            "test_span_days": cfg.eval_holdout_days,
            "zero_leakage_guarantees": [
                "Organic real-time listens only (created - listened_at in [-3600s, +48h])",
                "Burst/bot users filtered before split",
                "Catalog selection (top 200k vs 300k) uses strictly ts < T_SPLIT",
                "BM25-ItemKNN, Session NPMI, and popularity priors use strictly ts < T_SPLIT",
                "Unified global test set evaluated both End-to-End (OOV=miss) and In-Catalog",
            ],
        },
        "clean_pool": pool_info,
        "future_test_coverage_curve": cov_curve,
        "eval_suite_sizes": {
            "n_eval_users": eval_data["n_eval_users"],
            "total_test_events": eval_data["total_test_events"],
            "next_all_cases": len(eval_data["all_next_cases"]),
            "next_cross_artist_cases": len(eval_data["xart_next_cases"]),
            "user_discovery_users": len(eval_data["disc_users"]),
        },
        "configurations": configs_report,
    }
    out_path = cfg.results_dir / "rec_graph_200k_vs_300k_eval.json"
    out_path.write_text(json.dumps(report, indent=2) + "\n")
    print(f"\n[eval] Saved 200k vs 300k comparison report -> {out_path}", flush=True)
    return report
