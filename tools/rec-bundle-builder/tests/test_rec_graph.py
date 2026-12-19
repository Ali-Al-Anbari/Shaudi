"""Unit tests for Shaudi's sparse recording relationship graph format, fusion, and packaging."""

from __future__ import annotations

import lzma
import shutil
import sqlite3
import tarfile
import tempfile
from pathlib import Path

import numpy as np
from scipy import sparse

from rec_graph_builder.graph_core import (
    expected_csr_bytes,
    fuse_sparse_graph,
    graph_structure_stats,
    read_csr_mmap,
    write_csr_file,
)
from rec_graph_builder.package import build_rec_catalog_sqlite, create_deterministic_tar_xz


def test_fusion_cross_artist_and_per_artist_cap() -> None:
    # 20 items: 0..9 belong to artist 0 (album trap!), 10..13 artist 1, 14..16 artist 2, 17..19 artist 3
    n = 20
    rec_artist_int = np.array([0] * 10 + [1] * 4 + [2] * 3 + [3] * 3, dtype=np.int32)
    artist_row_ids = np.array([100] * 10 + [101] * 4 + [102] * 3 + [-1] * 3, dtype=np.int32)
    item_pop = np.linspace(100, 10, n)

    # For item 0, BM25 ranks all 9 same-artist tracks highest, then artist 1 (4 tracks), artist 2 (3), artist 3 (3)
    nbrs_0 = list(range(1, n))
    vals_0 = [1.0 - 0.03 * i for i in range(len(nbrs_0))]
    bm25 = sparse.csr_matrix(
        (np.array(vals_0, dtype=np.float32), (np.zeros(len(nbrs_0), dtype=np.int32), nbrs_0)),
        shape=(n, n),
    )
    npmi = sparse.csr_matrix((n, n), dtype=np.float32)

    g = fuse_sparse_graph(
        bm25_csr=bm25,
        npmi_csr=npmi,
        rec_artist_int=rec_artist_int,
        artist_row_ids=artist_row_ids,
        item_pop=item_pop,
        cap_k=10,
        max_same_artist=2,
        max_per_other_artist=2,
        pop_debias_gamma=0.0,
    )
    targets, weights, mask = g.neighbors(0)
    assert len(targets) == 10
    assert int(mask).bit_count() == 2, f"Expected <=2 same-artist slots, got {int(mask).bit_count()}"
    assert int(weights[0]) == 255 and int(np.min(weights)) >= 1
    assert np.all(weights[:-1] >= weights[1:]), "Weights must be monotonically non-increasing"

    # Verify same_artist_mask bits match exact artist equality
    for local_i, nb in enumerate(targets.tolist()):
        bit_set = bool((mask >> local_i) & 1)
        assert bit_set == (rec_artist_int[nb] == rec_artist_int[0])

    # Verify per-other-artist cap was applied before overflow fill
    other_artists = [int(rec_artist_int[nb]) for nb in targets.tolist() if rec_artist_int[nb] != 0]
    assert set(other_artists) == {1, 2, 3}, "All 3 other artists should be represented"


def test_csr_binary_roundtrip_and_ustar_tar_xz() -> None:
    tmp = Path(tempfile.mkdtemp(prefix="shaudi_rec_graph_test_"))
    try:
        n = 6
        rec_artist_int = np.array([0, 0, 1, 1, 2, 3], dtype=np.int32)
        artist_row_ids = np.array([10, 10, 20, 20, -1, 40], dtype=np.int32)
        item_pop = np.array([50, 40, 30, 20, 15, 10], dtype=np.float64)

        rows = [0, 0, 0, 1, 1, 2]
        cols = [1, 2, 4, 0, 3, 5]
        vals = [0.9, 0.8, 0.7, 0.9, 0.6, 0.5]
        bm25 = sparse.csr_matrix((np.array(vals, dtype=np.float32), (rows, cols)), shape=(n, n))
        npmi = sparse.csr_matrix((n, n), dtype=np.float32)

        g = fuse_sparse_graph(bm25, npmi, rec_artist_int, artist_row_ids, item_pop, cap_k=4, max_same_artist=2)
        bdir = tmp / "shaudi-rec-graph-v1"
        bdir.mkdir()
        csr_path = bdir / "rec_graph.csr"
        written = write_csr_file(g, csr_path)
        assert written == expected_csr_bytes(n, g.n_edges)

        g2 = read_csr_mmap(csr_path)
        assert g2.n_recordings == n and g2.n_edges == g.n_edges and g2.max_k == 4
        assert np.array_equal(g2.offsets, g.offsets)
        assert np.array_equal(g2.artist_row_ids, g.artist_row_ids)
        assert np.array_equal(g2.same_artist_mask, g.same_artist_mask)
        assert np.array_equal(g2.targets, g.targets)
        assert np.array_equal(g2.weights, g.weights)
        stats = graph_structure_stats(g2)
        assert stats["n_edges"] == g.n_edges

        # Build SQLite including symbol-only edge case ("!!!") and Arabic diacritics
        rec_rows = [
            (0, "00000000-0000-0000-0000-000000000000", "a0000000-0000-0000-0000-000000000000", "!!!", "???", 10, 50),
            (1, "00000000-0000-0000-0000-000000000001", "a0000000-0000-0000-0000-000000000000", "!!!", "Song Two", 10, 40),
            (2, "00000000-0000-0000-0000-000000000002", "a0000000-0000-0000-0000-000000000001", "فيروز", "كِيفَك إِنتَ", 20, 30),
            (3, "00000000-0000-0000-0000-000000000003", "a0000000-0000-0000-0000-000000000001", "فيروز", "سألوني الناس", 20, 20),
            (4, "00000000-0000-0000-0000-000000000004", "a0000000-0000-0000-0000-000000000002", "Radiohead", "Creep", -1, 15),
            (5, "00000000-0000-0000-0000-000000000005", "a0000000-0000-0000-0000-000000000003", "Daft Punk", "One More Time", 40, 10),
        ]
        sq_path = bdir / "rec_catalog.sqlite"
        sq_info = build_rec_catalog_sqlite(sq_path, rec_rows, {"schema_version": "1"})
        assert sq_info["n_recordings"] == 6 and sq_info["n_unique_artists"] == 4

        con = sqlite3.connect(str(sq_path))
        assert con.execute("PRAGMA integrity_check;").fetchone()[0] == "ok"
        assert con.execute("SELECT row_id FROM recordings WHERE mbid = ?", (rec_rows[4][1],)).fetchone()[0] == 4
        con.close()

        # Test strict USTAR_FORMAT tar.xz
        arch_path = tmp / "shaudi-rec-graph-v1-1.0.0.tar.xz"
        arch = create_deterministic_tar_xz(bdir, "shaudi-rec-graph-v1", ["rec_graph.csr", "rec_catalog.sqlite"], arch_path)
        assert arch["bytes"] > 0 and len(arch["sha256"]) == 64

        tar_raw = tmp / "out.tar"
        with lzma.open(arch_path, "rb") as src, open(tar_raw, "wb") as dst:
            shutil.copyfileobj(src, dst)
        with tarfile.open(tar_raw, "r:") as tf:
            members = tf.getmembers()
            assert [m.name for m in members] == [
                "shaudi-rec-graph-v1/rec_graph.csr",
                "shaudi-rec-graph-v1/rec_catalog.sqlite",
            ]
            for m in members:
                assert m.isreg() and not m.pax_headers
                assert m.mtime == 0 and m.uid == 0 and m.gid == 0
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    test_fusion_cross_artist_and_per_artist_cap()
    test_csr_binary_roundtrip_and_ustar_tar_xz()
    print("All recording graph unit tests PASSED.")
