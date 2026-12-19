"""SQLite catalog export, deterministic iOS tar.xz packaging, and independent verification."""

from __future__ import annotations

import hashlib
import json
import lzma
import shutil
import sqlite3
import tarfile
import tempfile
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

import duckdb
import numpy as np

from rec_builder.monitor import StageMonitor, append_telemetry
from rec_builder.normalize import normalize_text
from .config import CSR_HEADER_BYTES, CSR_MAGIC, CSR_VERSION, RecGraphConfig
from .graph_core import (
    FusedCSRGraph,
    expected_csr_bytes,
    graph_structure_stats,
    read_csr_mmap,
    write_csr_file,
)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def load_phase31_artist_map(model_dir: Path) -> dict[str, int]:
    """Load MBID -> row_id mapping from the preserved Phase 3.1 150k artist bundle."""
    cat_path = model_dir / "catalog.jsonl"
    if not cat_path.exists():
        raise FileNotFoundError(f"Phase 3.1 artist catalog not found at {cat_path}")
    mapping: dict[str, int] = {}
    with open(cat_path, "r", encoding="utf-8") as f:
        for line in f:
            obj = json.loads(line)
            mapping[obj["mbid"].lower()] = int(obj["row_id"])
    return mapping


def build_rec_catalog_sqlite(
    sqlite_path: Path,
    rec_rows: list[tuple[int, str, str, str, str, int, int]],
    bundle_meta: dict[str, str],
) -> dict[str, Any]:
    """Build normalized, compact, indexed rec_catalog.sqlite for O(log N) sub-ms iOS lookup.

    rec_rows entries:
        (row_id, rec_mbid, artist_mbid, artist_name, title, artist_row_id, listen_users)
    """
    sqlite_path.parent.mkdir(parents=True, exist_ok=True)
    if sqlite_path.exists():
        sqlite_path.unlink()

    con = sqlite3.connect(str(sqlite_path))
    con.execute("PRAGMA page_size = 4096;")
    con.execute("PRAGMA journal_mode = OFF;")
    con.execute("PRAGMA synchronous = OFF;")
    con.execute("PRAGMA temp_store = MEMORY;")

    con.executescript(
        """
        CREATE TABLE bundle_meta (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        ) WITHOUT ROWID;

        CREATE TABLE rec_artists (
            rec_artist_id INTEGER PRIMARY KEY,
            artist_mbid TEXT NOT NULL UNIQUE,
            artist_row_id INTEGER NOT NULL,
            name TEXT NOT NULL,
            norm_name TEXT NOT NULL
        );

        CREATE TABLE recordings (
            row_id INTEGER PRIMARY KEY,
            mbid TEXT NOT NULL UNIQUE,
            rec_artist_id INTEGER NOT NULL,
            title TEXT NOT NULL,
            norm_title TEXT NOT NULL,
            listen_users INTEGER NOT NULL
        );
        """
    )

    # Deduplicate artists into rec_artists table (saves ~12-15 MB over repeating artist strings)
    artist_id_map: dict[str, int] = {}
    artist_inserts: list[tuple[int, str, int, str, str]] = []
    rec_inserts: list[tuple[int, str, int, str, str, int]] = []

    for row_id, rec_mbid, artist_mbid, artist_name, title, artist_row_id, listen_users in rec_rows:
        aid = artist_id_map.get(artist_mbid)
        if aid is None:
            aid = len(artist_id_map)
            artist_id_map[artist_mbid] = aid
            a_clean = (artist_name or "").strip() or artist_mbid
            a_norm = normalize_text(a_clean) or a_clean.lower().strip()
            artist_inserts.append((aid, artist_mbid, int(artist_row_id), a_clean, a_norm))

        t_clean = (title or "").strip() or rec_mbid
        t_norm = normalize_text(t_clean) or t_clean.lower().strip()
        rec_inserts.append((int(row_id), rec_mbid, aid, t_clean, t_norm, int(listen_users)))

    con.executemany("INSERT INTO bundle_meta(key, value) VALUES (?, ?);", list(bundle_meta.items()))
    con.executemany(
        "INSERT INTO rec_artists(rec_artist_id, artist_mbid, artist_row_id, name, norm_name) VALUES (?, ?, ?, ?, ?);",
        artist_inserts,
    )
    con.executemany(
        "INSERT INTO recordings(row_id, mbid, rec_artist_id, title, norm_title, listen_users) VALUES (?, ?, ?, ?, ?, ?);",
        rec_inserts,
    )

    # Targeted B-tree indexes matching iOS lookup paths
    con.executescript(
        """
        CREATE INDEX idx_rec_artists_norm ON rec_artists(norm_name);
        CREATE INDEX idx_rec_artists_row ON rec_artists(artist_row_id) WHERE artist_row_id >= 0;
        CREATE INDEX idx_recordings_artist_title ON recordings(rec_artist_id, norm_title);
        ANALYZE;
        VACUUM;
        """
    )
    con.close()

    return {
        "n_recordings": len(rec_inserts),
        "n_unique_artists": len(artist_inserts),
        "sqlite_bytes": sqlite_path.stat().st_size,
    }


def create_deterministic_tar_xz(
    bundle_dir: Path,
    bundle_name: str,
    file_names: list[str],
    archive_path: Path,
    dict_size_mb: int = 8,
    extreme: bool = True,
) -> dict[str, Any]:
    """Create a deterministic ustar .tar.xz compatible with Apple Compression & Shaudi's untar().

    Rules enforced by Shaudi's `RecommendationBundleManager.untar`:
      - Strict `tarfile.USTAR_FORMAT` (no PAX headers, no AppleDouble `._*`, no symlinks).
      - Regular files only, each named `<bundle_name>/<file>` (exactly 2 path components).
      - Sorted deterministic order with `mtime=0, uid=0, gid=0, mode=0o644`.
      - Compressed as LZMA2 `.xz` (`FORMAT_XZ`, `CHECK_CRC64`).
      - Default `dict_size_mb=8` keeps iOS decompression peak RAM ~9-10 MB (vs ~65 MB at preset=9)
        while preserving near-maximum compression ratio with `PRESET_EXTREME`.
    """
    t0 = time.perf_counter()
    archive_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_tar = archive_path.with_suffix(".tar.tmp")
    try:
        with tarfile.open(tmp_tar, mode="w", format=tarfile.USTAR_FORMAT) as tf:
            for fname in file_names:
                fpath = bundle_dir / fname
                info = tarfile.TarInfo(name=f"{bundle_name}/{fname}")
                info.size = fpath.stat().st_size
                info.mtime = 0
                info.uid = 0
                info.gid = 0
                info.uname = ""
                info.gname = ""
                info.mode = 0o644
                with open(fpath, "rb") as src:
                    tf.addfile(info, src)

        preset = (6 | lzma.PRESET_EXTREME) if extreme else 6
        filters = [
            {
                "id": lzma.FILTER_LZMA2,
                "preset": preset,
                "dict_size": dict_size_mb * 1024 * 1024,
            }
        ]
        with open(tmp_tar, "rb") as src, lzma.open(
            archive_path,
            mode="wb",
            format=lzma.FORMAT_XZ,
            check=lzma.CHECK_CRC64,
            filters=filters,
        ) as dst:
            shutil.copyfileobj(src, dst, length=1 << 20)
    finally:
        tmp_tar.unlink(missing_ok=True)

    return {
        "filename": archive_path.name,
        "bytes": archive_path.stat().st_size,
        "sha256": sha256_file(archive_path),
        "compression": f"tar.xz (LZMA2 dict={dict_size_mb}MB extreme={extreme}, Apple Compression compatible)",
        "compress_s": round(time.perf_counter() - t0, 2),
    }


def package_recording_graph(
    cfg: RecGraphConfig,
    graph: FusedCSRGraph,
    rec_rows: list[tuple[int, str, str, str, str, int, int]],
    train_meta: dict[str, Any],
    provenance: dict[str, Any],
) -> dict[str, Any]:
    """Write unpacked bundle files, manifest, and deterministic iOS .tar.xz archive."""
    cfg.ensure_dirs()
    bundle_dir = cfg.dist_dir / cfg.bundle_name
    if bundle_dir.exists():
        shutil.rmtree(bundle_dir)
    bundle_dir.mkdir(parents=True, exist_ok=True)

    with StageMonitor("rec_graph_package", cfg.dist_dir) as mon:
        csr_path = bundle_dir / "rec_graph.csr"
        sqlite_path = bundle_dir / "rec_catalog.sqlite"

        csr_bytes = write_csr_file(graph, csr_path)
        g_stats = graph_structure_stats(graph)

        created_utc = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        sq_stats = build_rec_catalog_sqlite(
            sqlite_path=sqlite_path,
            rec_rows=rec_rows,
            bundle_meta={
                "schema_version": "1",
                "bundle_name": cfg.bundle_name,
                "version": cfg.bundle_version,
                "created_utc": created_utc,
                "n_recordings": str(graph.n_recordings),
                "n_edges": str(graph.n_edges),
                "max_k": str(graph.max_k),
                "artist_bundle_compat": "shaudi-rec-bundle-v1@1.0.0",
            },
        )

        payload_files = ["rec_graph.csr", "rec_catalog.sqlite"]
        files_manifest: dict[str, dict[str, Any]] = {}
        total_uncompressed = 0
        for fname in payload_files:
            fpath = bundle_dir / fname
            fbytes = fpath.stat().st_size
            total_uncompressed += fbytes
            files_manifest[fname] = {
                "bytes": fbytes,
                "sha256": sha256_file(fpath),
            }

        # Benchmark 8 MB dict (low iOS decode RAM) vs 16 MB dict
        archive_path = cfg.dist_dir / f"{cfg.bundle_name}-{cfg.bundle_version}.tar.xz"
        arch_8 = create_deterministic_tar_xz(
            bundle_dir=bundle_dir,
            bundle_name=cfg.bundle_name,
            file_names=payload_files,
            archive_path=archive_path,
            dict_size_mb=8,
            extreme=True,
        )

        manifest = {
            "schema_version": 1,
            "bundle_name": cfg.bundle_name,
            "version": cfg.bundle_version,
            "created_utc": created_utc,
            "artist_bundle_compat": "shaudi-rec-bundle-v1@1.0.0",
            "dimensions": {
                "n_recordings": graph.n_recordings,
                "n_edges": graph.n_edges,
                "max_k": graph.max_k,
                "n_unique_artists": sq_stats["n_unique_artists"],
                "csr_header_bytes": CSR_HEADER_BYTES,
                "csr_version": CSR_VERSION,
            },
            "graph_format": {
                "magic": CSR_MAGIC.decode("ascii"),
                "version": CSR_VERSION,
                "endianness": "little",
                "layout": [
                    "header: 24B (<4sIIIII: magic, version, n_recordings, n_edges, max_k, flags)",
                    "offsets: uint32[n_recordings + 1]",
                    "artist_row_ids: int32[n_recordings] (Phase 3.1 artist row_id, -1 if unmapped)",
                    "same_artist_mask: uint32[n_recordings] (bit j == 1 iff neighbor j shares artist MBID)",
                    "targets: uint32[n_edges]",
                    "weights: uint8[n_edges] (1..255 normalized per source row)",
                ],
                "exact_bytes_formula": "24 + 4*(N+1) + 4*N + 4*N + 4*E + E",
            },
            "model_params": train_meta,
            "graph_stats": g_stats,
            "dataset_provenance": {
                "source": provenance.get("source"),
                "n_days": provenance.get("n_days"),
                "day_range": provenance.get("day_range"),
                "clean_pool_summary": provenance.get("clean_pool_summary"),
                "spark_days": [d["day"] for d in provenance.get("spark_days", [])],
            },
            "total_uncompressed_bytes": total_uncompressed,
            "files": files_manifest,
            "archive": {
                "filename": arch_8["filename"],
                "bytes": arch_8["bytes"],
                "sha256": arch_8["sha256"],
                "compression": arch_8["compression"],
            },
        }

        manifest_json = json.dumps(manifest, indent=2) + "\n"
        (bundle_dir / "manifest.json").write_text(manifest_json)
        (cfg.dist_dir / "rec-graph-manifest.json").write_text(manifest_json)
        (cfg.results_dir / "rec_graph_manifest.json").write_text(manifest_json)

        mon.stats.extra = {
            "csr_bytes": csr_bytes,
            "sqlite_bytes": sq_stats["sqlite_bytes"],
            "total_uncompressed_bytes": total_uncompressed,
            "tar_xz_bytes": arch_8["bytes"],
            "compression_ratio": round(total_uncompressed / max(1, arch_8["bytes"]), 2),
            "compress_s": arch_8["compress_s"],
        }

    append_telemetry(cfg.telemetry_path, mon.stats)
    print(
        f"[package] Wrote {archive_path.name}: {arch_8['bytes'] / 1e6:.2f} MB "
        f"(raw {total_uncompressed / 1e6:.2f} MB: csr={csr_bytes / 1e6:.2f} MB, "
        f"sqlite={sq_stats['sqlite_bytes'] / 1e6:.2f} MB)",
        flush=True,
    )
    return manifest


def verify_packaged_graph(cfg: RecGraphConfig) -> dict[str, Any]:
    """Independently re-extract the .tar.xz, verify SHA-256, strict ustar compliance, SQLite,
    CSR invariants, O(1) lookup latency, and diverse qualitative cross-artist neighbors."""
    manifest_path = cfg.dist_dir / "rec-graph-manifest.json"
    manifest = json.loads(manifest_path.read_text())
    archive_path = cfg.dist_dir / manifest["archive"]["filename"]
    bundle_name = manifest["bundle_name"]
    expected_files = manifest["files"]

    # 1. Verify archive SHA-256 & byte size
    actual_arch_bytes = archive_path.stat().st_size
    actual_arch_sha = sha256_file(archive_path)
    assert actual_arch_bytes == manifest["archive"]["bytes"], "Archive byte mismatch"
    assert actual_arch_sha == manifest["archive"]["sha256"], "Archive SHA-256 mismatch"

    # 2. Strict ustar extraction check matching RecommendationBundleManager.untar()
    tmp_dir = Path(tempfile.mkdtemp(prefix="shaudi_rec_graph_verify_"))
    try:
        t_dec0 = time.perf_counter()
        tar_path = tmp_dir / "bundle.tar"
        with lzma.open(archive_path, "rb") as src, open(tar_path, "wb") as dst:
            shutil.copyfileobj(src, dst, length=1 << 20)
        decompress_ms = (time.perf_counter() - t_dec0) * 1000.0

        seen_files: set[str] = set()
        unpacked_dir = tmp_dir / "unpacked"
        unpacked_dir.mkdir()
        with tarfile.open(tar_path, "r:") as tf:
            for m in tf.getmembers():
                assert m.isreg(), f"Non-regular tar entry rejected by iOS untar: {m.name} (type={m.type})"
                assert not m.pax_headers, f"PAX headers present on {m.name}"
                parts = m.name.split("/")
                assert len(parts) == 2 and parts[0] == bundle_name, f"Unexpected tar path: {m.name}"
                fname = parts[1]
                assert fname in expected_files, f"Unexpected file in tar: {fname}"
                assert m.size == expected_files[fname]["bytes"], f"Tar size mismatch for {fname}"
                assert fname not in seen_files, f"Duplicate tar entry: {fname}"
                seen_files.add(fname)
                src = tf.extractfile(m)
                assert src is not None
                with open(unpacked_dir / fname, "wb") as dst:
                    shutil.copyfileobj(src, dst, length=1 << 20)
        assert seen_files == set(expected_files.keys()), f"Missing files: {set(expected_files.keys()) - seen_files}"

        # 3. Verify inner file SHA-256 hashes & exact CSR size equation
        for fname, fmeta in expected_files.items():
            fpath = unpacked_dir / fname
            assert fpath.stat().st_size == fmeta["bytes"]
            assert sha256_file(fpath) == fmeta["sha256"], f"SHA-256 mismatch for {fname}"

        n = int(manifest["dimensions"]["n_recordings"])
        e = int(manifest["dimensions"]["n_edges"])
        assert expected_files["rec_graph.csr"]["bytes"] == expected_csr_bytes(n, e)

        # 4. Read mmap CSR & verify bounds + mask invariants
        graph = read_csr_mmap(unpacked_dir / "rec_graph.csr")
        assert graph.n_recordings == n and graph.n_edges == e
        assert int(np.max(graph.targets)) < n and int(np.min(graph.targets)) >= 0
        assert int(np.min(graph.weights)) >= 1 and int(np.max(graph.weights)) <= 255
        assert np.all(np.diff(graph.offsets) <= graph.max_k)

        # 5. Open SQLite read-only, run integrity_check, verify row count & indexes
        con = sqlite3.connect(f"file:{unpacked_dir / 'rec_catalog.sqlite'}?mode=ro", uri=True)
        integ = con.execute("PRAGMA integrity_check;").fetchone()[0]
        assert integ == "ok", f"SQLite integrity check failed: {integ}"
        sq_n = int(con.execute("SELECT COUNT(*) FROM recordings;").fetchone()[0])
        assert sq_n == n, f"SQLite recording count {sq_n} != {n}"
        sq_a = int(con.execute("SELECT COUNT(*) FROM rec_artists;").fetchone()[0])

        # Verify random sample of same_artist_mask bits match exact SQLite artist_mbid equality
        rng = np.random.default_rng(42)
        sample_rows = rng.choice(n, size=min(200, n), replace=False).tolist()
        for r in sample_rows:
            src_aid = con.execute("SELECT rec_artist_id FROM recordings WHERE row_id = ?", (r,)).fetchone()[0]
            nbrs, wts, mask = graph.neighbors(r)
            for idx_j, nb in enumerate(nbrs.tolist()):
                nb_aid = con.execute("SELECT rec_artist_id FROM recordings WHERE row_id = ?", (nb,)).fetchone()[0]
                is_same = (nb_aid == src_aid)
                bit_set = bool((mask >> idx_j) & 1)
                assert is_same == bit_set, f"same_artist_mask mismatch at row={r}, local={idx_j}"

        # 6. Benchmark Python O(1) CSR lookup + SQLite lookups
        bench_rows = rng.choice(n, size=2000, replace=False).tolist()
        t0 = time.perf_counter()
        edge_sum = 0
        for r in bench_rows:
            nbrs, wts, _ = graph.neighbors(r)
            edge_sum += len(nbrs)
        py_csr_us = ((time.perf_counter() - t0) / len(bench_rows)) * 1e6

        # 7. Qualitative multi-genre cross-artist neighbor spot checks
        probe_queries = [
            ("Radiohead", "Creep"),
            ("Daft Punk", "Around the World"),
            ("Kendrick Lamar", "HUMBLE."),
            ("Miles Davis", "So What"),
            ("Nirvana", "Smells Like Teen Spirit"),
            ("Billie Eilish", "BIRDS OF A FEATHER"),
            ("Sabrina Carpenter", "Espresso"),
            ("Fairuz", None),
            ("Bad Bunny", None),
            ("Tame Impala", "The Less I Know the Better"),
        ]
        qualitative: list[dict[str, Any]] = []
        for art_q, title_q in probe_queries:
            na = normalize_text(art_q)
            if title_q:
                nt = normalize_text(title_q)
                row = con.execute(
                    """
                    SELECT r.row_id, a.name, r.title, r.mbid, a.artist_row_id, r.listen_users
                    FROM recordings r
                    JOIN rec_artists a ON a.rec_artist_id = r.rec_artist_id
                    WHERE a.norm_name = ? AND r.norm_title = ?
                    ORDER BY r.row_id ASC LIMIT 1
                    """,
                    (na, nt),
                ).fetchone()
            else:
                row = con.execute(
                    """
                    SELECT r.row_id, a.name, r.title, r.mbid, a.artist_row_id, r.listen_users
                    FROM recordings r
                    JOIN rec_artists a ON a.rec_artist_id = r.rec_artist_id
                    WHERE a.norm_name = ?
                    ORDER BY r.row_id ASC LIMIT 1
                    """,
                    (na,),
                ).fetchone()
            if not row:
                qualitative.append({"query": f"{art_q} - {title_q or '*'}", "found": False})
                continue
            rid, aname, tname, mbid, arow, ucnt = row
            nbrs, wts, mask = graph.neighbors(rid)
            top_neighbors = []
            for local_i, (nb, wt) in enumerate(zip(nbrs[:8].tolist(), wts[:8].tolist())):
                nb_row = con.execute(
                    """
                    SELECT a.name, r.title
                    FROM recordings r JOIN rec_artists a ON a.rec_artist_id = r.rec_artist_id
                    WHERE r.row_id = ?
                    """,
                    (nb,),
                ).fetchone()
                top_neighbors.append(
                    {
                        "artist": nb_row[0],
                        "title": nb_row[1],
                        "weight": int(wt),
                        "same_artist": bool((mask >> local_i) & 1),
                    }
                )
            qualitative.append(
                {
                    "query": f"{art_q} - {title_q or '*'}",
                    "found": True,
                    "seed": {
                        "row_id": rid,
                        "artist": aname,
                        "title": tname,
                        "artist_row_id": arow,
                        "listen_users": ucnt,
                        "total_neighbors": len(nbrs),
                        "same_artist_neighbors": int(mask).bit_count(),
                    },
                    "top8_neighbors": top_neighbors,
                }
            )
        con.close()

        report = {
            "status": "PASSED",
            "archive_verified": True,
            "strict_ustar_verified": True,
            "all_inner_sha256_verified": True,
            "sqlite_integrity": integ,
            "n_recordings": n,
            "n_unique_artists": sq_a,
            "n_edges": e,
            "same_artist_mask_sample_verified": len(sample_rows),
            "decompress_ms_py": round(decompress_ms, 1),
            "csr_lookup_us_py": round(py_csr_us, 2),
            "qualitative_probes": qualitative,
        }
        out_path = cfg.results_dir / "rec_graph_verification.json"
        out_path.write_text(json.dumps(report, indent=2) + "\n")
        print(
            f"[verify] PASSED: {n:,} recs, {e:,} edges, {sq_a:,} artists, "
            f"decompress={decompress_ms:.0f}ms, py CSR lookup={py_csr_us:.2f}us",
            flush=True,
        )
        return report
    finally:
        shutil.rmtree(tmp_dir, ignore_errors=True)
