"""Memory-safe sparse recording graph construction (BM25-ItemKNN + Session NPMI) and CSR binary I/O.

Designed to build 200,000- and 300,000-recording graphs within < 3 GB peak RAM on an 8 GB M2 Mac:
  - BM25-ItemKNN uses `implicit.nearest_neighbours.BM25Recommender` (C++ OpenMP sparse top-K).
  - Session NPMI co-occurrence aggregation runs out-of-core in DuckDB (`memory_limit='2.5GB'`),
    avoiding multi-gigabyte Python pair dictionaries.
  - Fusion operates directly over compact `scipy.sparse.csr_matrix` arrays into flat CSR binary buffers.
"""

from __future__ import annotations

import gc
import math
import mmap
import struct
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import duckdb
import numpy as np
from implicit.nearest_neighbours import BM25Recommender
from scipy import sparse

from .config import CSR_HEADER_BYTES, CSR_MAGIC, CSR_VERSION


@dataclass
class FusedCSRGraph:
    n_recordings: int
    max_k: int
    offsets: np.ndarray            # uint32[N + 1]
    artist_row_ids: np.ndarray     # int32[N]  (Phase 3.1 artist row_id, -1 if unmapped)
    same_artist_mask: np.ndarray   # uint32[N] (bit j == 1 iff neighbor j shares artist MBID)
    targets: np.ndarray            # uint32[E]
    weights: np.ndarray            # uint8[E]  (1..255 quantized per source row)

    @property
    def n_edges(self) -> int:
        return int(len(self.targets))

    def neighbors(self, row_id: int) -> tuple[np.ndarray, np.ndarray, int]:
        s = int(self.offsets[row_id])
        e = int(self.offsets[row_id + 1])
        return self.targets[s:e], self.weights[s:e], int(self.same_artist_mask[row_id])


def expected_csr_bytes(n_recordings: int, n_edges: int) -> int:
    """Exact byte length formula for rec_graph.csr (for manifest self-consistency validation)."""
    return (
        CSR_HEADER_BYTES
        + 4 * (n_recordings + 1)  # offsets: uint32[N+1]
        + 4 * n_recordings        # artist_row_ids: int32[N]
        + 4 * n_recordings        # same_artist_mask: uint32[N]
        + 4 * n_edges             # targets: uint32[E]
        + n_edges                 # weights: uint8[E]
    )


def write_csr_file(graph: FusedCSRGraph, path: Path) -> int:
    """Write memory-mappable little-endian SHRG v1 CSR file."""
    n = graph.n_recordings
    e = graph.n_edges
    assert len(graph.offsets) == n + 1
    assert len(graph.artist_row_ids) == n
    assert len(graph.same_artist_mask) == n
    assert len(graph.targets) == e
    assert len(graph.weights) == e
    assert graph.max_k <= 32, "same_artist_mask is uint32, so max_k must be <= 32"

    header = struct.pack(
        "<4sIIIII",
        CSR_MAGIC,
        CSR_VERSION,
        n,
        e,
        graph.max_k,
        1,  # flags bit 0: artist_row_ids + same_artist_mask present
    )
    assert len(header) == CSR_HEADER_BYTES

    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "wb") as f:
        f.write(header)
        f.write(np.ascontiguousarray(graph.offsets, dtype="<u4").tobytes())
        f.write(np.ascontiguousarray(graph.artist_row_ids, dtype="<i4").tobytes())
        f.write(np.ascontiguousarray(graph.same_artist_mask, dtype="<u4").tobytes())
        f.write(np.ascontiguousarray(graph.targets, dtype="<u4").tobytes())
        f.write(np.ascontiguousarray(graph.weights, dtype=np.uint8).tobytes())

    written = path.stat().st_size
    exp = expected_csr_bytes(n, e)
    if written != exp:
        raise RuntimeError(f"CSR byte mismatch: wrote {written}, expected {exp}")
    return written


def read_csr_mmap(path: Path) -> FusedCSRGraph:
    """Read and validate an SHRG v1 CSR file via read-only mmap."""
    size = path.stat().st_size
    if size < CSR_HEADER_BYTES:
        raise ValueError(f"CSR file too small: {size}")
    with open(path, "rb") as f:
        mm = mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ)
        try:
            magic, version, n, e, max_k, flags = struct.unpack_from("<4sIIIII", mm, 0)
            if magic != CSR_MAGIC:
                raise ValueError(f"Bad CSR magic: {magic!r}")
            if version != CSR_VERSION:
                raise ValueError(f"Unsupported CSR version: {version}")
            exp = expected_csr_bytes(n, e)
            if size != exp:
                raise ValueError(f"CSR file length {size} != expected {exp}")
            if flags != 1:
                raise ValueError(f"Unexpected CSR flags: {flags}")

            pos = CSR_HEADER_BYTES
            offsets = np.frombuffer(mm, dtype="<u4", count=n + 1, offset=pos).copy()
            pos += 4 * (n + 1)
            artist_row_ids = np.frombuffer(mm, dtype="<i4", count=n, offset=pos).copy()
            pos += 4 * n
            same_artist_mask = np.frombuffer(mm, dtype="<u4", count=n, offset=pos).copy()
            pos += 4 * n
            targets = np.frombuffer(mm, dtype="<u4", count=e, offset=pos).copy()
            pos += 4 * e
            weights = np.frombuffer(mm, dtype=np.uint8, count=e, offset=pos).copy()
        finally:
            mm.close()

    if int(offsets[0]) != 0 or int(offsets[-1]) != e:
        raise ValueError(f"Invalid CSR offsets endpoints: start={offsets[0]}, end={offsets[-1]}, E={e}")
    return FusedCSRGraph(
        n_recordings=int(n),
        max_k=int(max_k),
        offsets=offsets,
        artist_row_ids=artist_row_ids,
        same_artist_mask=same_artist_mask,
        targets=targets,
        weights=weights,
    )


def build_bm25_itemknn_csr(
    X_raw: sparse.csr_matrix,
    k_raw: int = 64,
    k1: float = 1.2,
    b: float = 0.75,
    num_threads: int = 4,
) -> tuple[sparse.csr_matrix, float]:
    """Fit BM25-weighted ItemKNN and return a sorted per-row top-K CSR similarity matrix."""
    t0 = time.perf_counter()
    # +1 because implicit includes self-similarity on the diagonal
    model = BM25Recommender(K=k_raw + 1, K1=k1, B=b, num_threads=num_threads)
    model.fit(X_raw, show_progress=False)
    sim = model.similarity.tocsr().astype(np.float32)
    del model
    gc.collect()

    # Strip diagonal self-loops and ensure each row is sorted descending by similarity
    n = sim.shape[0]
    indptr = sim.indptr
    indices = sim.indices
    data = sim.data

    out_indptr = np.zeros(n + 1, dtype=np.int32)
    out_idx_chunks = []
    out_val_chunks = []
    for i in range(n):
        s, e = int(indptr[i]), int(indptr[i + 1])
        if e <= s:
            out_indptr[i + 1] = out_indptr[i]
            continue
        row_idx = indices[s:e]
        row_val = data[s:e]
        mask = (row_idx != i) & (row_val > 0)
        row_idx = row_idx[mask]
        row_val = row_val[mask]
        if len(row_idx) > 1:
            order = np.argsort(-row_val)
            if len(order) > k_raw:
                order = order[:k_raw]
            row_idx = row_idx[order]
            row_val = row_val[order]
        elif len(row_idx) > k_raw:
            row_idx = row_idx[:k_raw]
            row_val = row_val[:k_raw]
        out_indptr[i + 1] = out_indptr[i] + len(row_idx)
        out_idx_chunks.append(row_idx.astype(np.int32, copy=False))
        out_val_chunks.append(row_val.astype(np.float32, copy=False))

    out_indices = np.concatenate(out_idx_chunks) if out_idx_chunks else np.empty(0, dtype=np.int32)
    out_data = np.concatenate(out_val_chunks) if out_val_chunks else np.empty(0, dtype=np.float32)
    res = sparse.csr_matrix((out_data, out_indices, out_indptr), shape=(n, n))
    dt = time.perf_counter() - t0
    return res, dt


def build_session_npmi_csr_duckdb(
    con: duckdb.DuckDBPyConnection,
    events_table: str,
    n_items: int,
    k_raw: int = 64,
    gap_s: int = 1800,
    window: int = 3,
    min_cooc: float = 1.5,
    shrinkage: float = 3.0,
) -> tuple[sparse.csr_matrix, float, dict[str, int]]:
    """Compute distance-decayed, confidence-shrunk Session NPMI out-of-core in DuckDB.

    Expects `events_table(user_id BIGINT, rec_id INTEGER, ts BIGINT)` already filtered to
    in-catalog training events with consecutive A->A repeats removed.
    Returns a sorted per-row top-`k_raw` CSR matrix `(n_items x n_items)`.
    """
    t0 = time.perf_counter()

    # Assign 30-minute session IDs and in-session positions inside DuckDB
    con.execute(
        f"""
        CREATE OR REPLACE TEMP TABLE _sess_ev AS
        WITH ordered AS (
            SELECT
                user_id,
                rec_id,
                ts,
                CASE
                    WHEN LAG(ts) OVER (PARTITION BY user_id ORDER BY ts, rec_id) IS NULL
                         OR ts - LAG(ts) OVER (PARTITION BY user_id ORDER BY ts, rec_id) > {gap_s}
                    THEN 1 ELSE 0
                END AS is_new
            FROM {events_table}
        ),
        sess AS (
            SELECT
                user_id,
                rec_id,
                ts,
                SUM(is_new) OVER (PARTITION BY user_id ORDER BY ts, rec_id ROWS UNBOUNDED PRECEDING) AS u_sess
            FROM ordered
        ),
        numbered AS (
            SELECT
                HASH(user_id, u_sess) AS sid,
                rec_id,
                ROW_NUMBER() OVER (PARTITION BY user_id, u_sess ORDER BY ts, rec_id) AS pos,
                COUNT(*) OVER (PARTITION BY user_id, u_sess) AS slen
            FROM sess
        )
        SELECT sid, rec_id, pos
        FROM numbered
        WHERE slen >= 2
        """
    )

    n_sessions, total_occ = con.execute(
        "SELECT COUNT(DISTINCT sid), COUNT(*) FROM _sess_ev"
    ).fetchone()
    n_sessions = int(n_sessions or 0)
    total_occ = max(1, int(total_occ or 0))

    # Build symmetric distance-decayed window pairs (1..window) via LEAD in SQL
    lead_clauses = []
    for d in range(1, window + 1):
        w = 1.0 / float(d)
        lead_clauses.append(
            f"""
            SELECT rec_id AS a, LEAD(rec_id, {d}) OVER (PARTITION BY sid ORDER BY pos) AS b, {w} AS w
            FROM _sess_ev
            """
        )
    union_sql = " UNION ALL ".join(lead_clauses)

    # Undirected symmetric pairs (a->b and b->a both receive 1/|pos_b - pos_a|), matching WS2
    con.execute(
        f"""
        CREATE OR REPLACE TEMP TABLE _item_occ AS
        SELECT rec_id, CAST(COUNT(*) AS DOUBLE) AS occ
        FROM _sess_ev
        GROUP BY 1
        """
    )

    # Compute top-k_raw shrunk NPMI per source item inside DuckDB (out-of-core spill if needed)
    con.execute(
        f"""
        CREATE OR REPLACE TEMP TABLE _npmi_top AS
        WITH raw_fwd AS (
            {union_sql}
        ),
        sym AS (
            SELECT a, b, w FROM raw_fwd WHERE b IS NOT NULL AND a <> b
            UNION ALL
            SELECT b AS a, a AS b, w FROM raw_fwd WHERE b IS NOT NULL AND a <> b
        ),
        agg AS (
            SELECT a, b, SUM(w) AS c
            FROM sym
            GROUP BY 1, 2
            HAVING SUM(w) >= {min_cooc}
        ),
        scored AS (
            SELECT
                agg.a AS src,
                agg.b AS dst,
                (
                    LN(GREATEST((agg.c / {float(total_occ)}) / GREATEST((ia.occ / {float(total_occ)}) * (ib.occ / {float(total_occ)}), 1e-12), 1e-12))
                    / GREATEST(-LN(GREATEST(agg.c / {float(total_occ)}, 1e-12)), 1e-6)
                ) * (agg.c / (agg.c + {float(shrinkage)})) AS score
            FROM agg
            JOIN _item_occ ia ON ia.rec_id = agg.a
            JOIN _item_occ ib ON ib.rec_id = agg.b
        ),
        ranked AS (
            SELECT
                src,
                dst,
                CAST(score AS FLOAT) AS score,
                ROW_NUMBER() OVER (PARTITION BY src ORDER BY score DESC, dst ASC) AS rn
            FROM scored
            WHERE score > 0
        )
        SELECT src, dst, score
        FROM ranked
        WHERE rn <= {k_raw}
        ORDER BY src ASC, rn ASC
        """
    )

    # Fetch flat NumPy arrays directly from DuckDB (fast, zero Python tuple overhead!)
    arrays = con.execute("SELECT src, dst, score FROM _npmi_top").fetchnumpy()
    con.execute("DROP TABLE IF EXISTS _sess_ev; DROP TABLE IF EXISTS _item_occ; DROP TABLE IF EXISTS _npmi_top;")

    src_arr = arrays["src"].astype(np.int32, copy=False)
    dst_arr = arrays["dst"].astype(np.int32, copy=False)
    sc_arr = arrays["score"].astype(np.float32, copy=False)

    counts = np.bincount(src_arr, minlength=n_items).astype(np.int32)
    indptr = np.zeros(n_items + 1, dtype=np.int32)
    np.cumsum(counts, out=indptr[1:])
    csr = sparse.csr_matrix((sc_arr, dst_arr, indptr), shape=(n_items, n_items))

    dt = time.perf_counter() - t0
    stats = {
        "n_sessions": n_sessions,
        "total_session_occurrences": total_occ,
        "npmi_nnz": int(len(dst_arr)),
    }
    return csr, dt, stats


def fuse_sparse_graph(
    bm25_csr: sparse.csr_matrix,
    npmi_csr: sparse.csr_matrix,
    rec_artist_int: np.ndarray,
    artist_row_ids: np.ndarray,
    item_pop: np.ndarray,
    cap_k: int = 24,
    max_same_artist: int | None = 4,
    max_per_other_artist: int | None = 2,
    pop_debias_gamma: float = 0.0,
    rrf_bm25_w: float = 1.2,
    rrf_npmi_w: float = 1.0,
    rrf_k: float = 15.0,
    raw_pool_k: int = 64,
) -> FusedCSRGraph:
    """Fuse BM25-ItemKNN and Session NPMI CSRs into a balanced, quantized FusedCSRGraph.

    Anti-bias & diversity rules:
      1. Reciprocal Rank Fusion combines collaborative user-overlap (BM25-ItemKNN) and
         short-term session co-occurrence (Session NPMI).
      2. Optional mild popularity debiasing divides candidate RRF score by `pop^gamma`
         (gamma = 0.0 disables).
      3. Cross-artist slot balancing caps same-artist neighbors to `<= max_same_artist`
         (leaving `>= cap_k - max_same_artist` slots for cross-artist discovery when available)
         to prevent album-order traps.
      4. Optional per-other-artist cap (`max_per_other_artist`, e.g., 2) prevents any single
         neighboring artist's album from consuming many cross-artist slots.
      5. Weights are quantized per source row to uint8 `1..255` (preserving relative ordering).
    """
    n = bm25_csr.shape[0]
    assert npmi_csr.shape[0] == n
    assert len(rec_artist_int) == n
    assert len(artist_row_ids) == n

    b_indptr, b_indices = bm25_csr.indptr, bm25_csr.indices
    n_indptr, n_indices = npmi_csr.indptr, npmi_csr.indices

    if pop_debias_gamma > 0.0:
        pop_factor = np.power(np.maximum(item_pop.astype(np.float64), 1.0), -pop_debias_gamma)
    else:
        pop_factor = None

    offsets = np.zeros(n + 1, dtype="<u4")
    same_mask = np.zeros(n, dtype="<u4")

    # Pre-allocate upper bound and slice at end (low fragmentation & low RAM!)
    max_edges = n * cap_k
    targets = np.empty(max_edges, dtype="<u4")
    weights = np.empty(max_edges, dtype=np.uint8)
    edge_pos = 0

    for i in range(n):
        scores: dict[int, float] = {}

        bs, be = int(b_indptr[i]), int(b_indptr[i + 1])
        b_lim = min(be, bs + raw_pool_k)
        for r, p in enumerate(range(bs, b_lim)):
            j = int(b_indices[p])
            if j != i:
                scores[j] = scores.get(j, 0.0) + rrf_bm25_w / (rrf_k + r)

        ns, ne = int(n_indptr[i]), int(n_indptr[i + 1])
        n_lim = min(ne, ns + raw_pool_k)
        for r, p in enumerate(range(ns, n_lim)):
            j = int(n_indices[p])
            if j != i:
                scores[j] = scores.get(j, 0.0) + rrf_npmi_w / (rrf_k + r)

        if not scores:
            offsets[i + 1] = edge_pos
            continue

        if pop_factor is not None:
            for j in list(scores.keys()):
                scores[j] *= float(pop_factor[j])

        ranked = sorted(scores.items(), key=lambda x: (-x[1], x[0]))

        if max_same_artist is None and max_per_other_artist is None:
            chosen = ranked[:cap_k]
        else:
            src_a = int(rec_artist_int[i])
            same_cap = cap_k if max_same_artist is None else max_same_artist
            same_list: list[tuple[int, float]] = []
            xart_list: list[tuple[int, float]] = []
            xart_overflow: list[tuple[int, float]] = []
            other_art_counts: dict[int, int] = {}

            for j, sc in ranked:
                aj = int(rec_artist_int[j])
                if aj == src_a:
                    if len(same_list) < same_cap:
                        same_list.append((j, sc))
                else:
                    if max_per_other_artist is not None:
                        c = other_art_counts.get(aj, 0)
                        if c < max_per_other_artist:
                            other_art_counts[aj] = c + 1
                            xart_list.append((j, sc))
                        else:
                            xart_overflow.append((j, sc))
                    else:
                        xart_list.append((j, sc))
                if len(same_list) >= same_cap and len(xart_list) >= cap_k:
                    break

            # If distinct cross-artist pool didn't fill all cross-artist slots, top up from overflow
            need_xart = max(cap_k - len(same_list), cap_k - same_cap)
            if len(xart_list) < need_xart and xart_overflow:
                xart_list.extend(xart_overflow[: need_xart - len(xart_list)])

            n_xart_keep = min(len(xart_list), need_xart)
            combined = xart_list[:n_xart_keep] + same_list[: cap_k - n_xart_keep]
            combined.sort(key=lambda x: (-x[1], x[0]))
            chosen = combined[:cap_k]

        if not chosen:
            offsets[i + 1] = edge_pos
            continue

        max_w = chosen[0][1]
        inv_max = 255.0 / max_w if max_w > 0.0 else 0.0
        src_a = int(rec_artist_int[i])
        mask_val = 0
        for local_idx, (j, sc) in enumerate(chosen):
            targets[edge_pos] = j
            q = int(round(sc * inv_max))
            if q < 1:
                q = 1
            elif q > 255:
                q = 255
            weights[edge_pos] = q
            if int(rec_artist_int[j]) == src_a:
                mask_val |= (1 << local_idx)
            edge_pos += 1

        same_mask[i] = mask_val
        offsets[i + 1] = edge_pos

    return FusedCSRGraph(
        n_recordings=n,
        max_k=cap_k,
        offsets=offsets,
        artist_row_ids=np.ascontiguousarray(artist_row_ids, dtype="<i4"),
        same_artist_mask=same_mask,
        targets=targets[:edge_pos].copy(),
        weights=weights[:edge_pos].copy(),
    )


def graph_structure_stats(graph: FusedCSRGraph) -> dict[str, Any]:
    """Compute degree, cross-artist slot, and artist-link diagnostics for a FusedCSRGraph."""
    degs = np.diff(graph.offsets)
    n = graph.n_recordings
    same_cnts = np.array([int(m).bit_count() for m in graph.same_artist_mask], dtype=np.int32)
    xart_cnts = degs.astype(np.int32) - same_cnts
    mapped_artists = int(np.sum(graph.artist_row_ids >= 0))
    return {
        "n_recordings": n,
        "n_edges": graph.n_edges,
        "max_k": graph.max_k,
        "mean_degree": round(float(np.mean(degs)), 2),
        "median_degree": int(np.median(degs)),
        "pct_full_k": round(100.0 * float(np.mean(degs == graph.max_k)), 2),
        "pct_zero_degree": round(100.0 * float(np.mean(degs == 0)), 3),
        "mean_same_artist_edges": round(float(np.mean(same_cnts)), 2),
        "mean_cross_artist_edges": round(float(np.mean(xart_cnts)), 2),
        "pct_ge_16_cross_artist": round(100.0 * float(np.mean(xart_cnts >= 16)), 2),
        "pct_ge_20_cross_artist": round(100.0 * float(np.mean(xart_cnts >= 20)), 2),
        "pct_artists_linked_to_phase31": round(100.0 * mapped_artists / max(1, n), 2),
        "csr_raw_bytes": expected_csr_bytes(n, graph.n_edges),
    }
