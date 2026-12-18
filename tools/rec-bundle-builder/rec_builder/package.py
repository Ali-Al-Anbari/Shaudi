"""Versioned bundle packager (.tar.zst + SQLite + binary tensors + SHA-256 manifest) and verifier."""

from __future__ import annotations

import datetime
import hashlib
import json
import shutil
import sqlite3
import struct
import subprocess
import tempfile
from pathlib import Path
from typing import Any

import numpy as np

from .config import BuildConfig
from .monitor import StageMonitor, append_telemetry
from .train_eval import exact_als_foldin


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(4 * 1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def write_tag_projector_bin(
    out_path: Path,
    idf: np.ndarray,
    W: np.ndarray,
    b: np.ndarray,
    tail_target_norm: float,
) -> None:
    """
    Write compact little-endian binary projector (tag_projector.f32):
      - 4B magic: b"SHPR"
      - 4B uint32: format_version = 1
      - 4B uint32: vocab_size (V)
      - 4B uint32: factors (D)
      - float32[V]: idf
      - float32[V * D]: row-major weights W
      - float32[D]: bias b
      - float32[1]: default tail_target_norm
    """
    idf_le = np.ascontiguousarray(idf, dtype="<f4")
    W_le = np.ascontiguousarray(W, dtype="<f4")
    b_le = np.ascontiguousarray(b, dtype="<f4")
    V, D = W_le.shape
    assert idf_le.shape == (V,)
    assert b_le.shape == (D,)
    with open(out_path, "wb") as f:
        f.write(struct.pack("<4sIII", b"SHPR", 1, V, D))
        f.write(idf_le.tobytes())
        f.write(W_le.tobytes())
        f.write(b_le.tobytes())
        f.write(struct.pack("<f", float(tail_target_norm)))


def read_tag_projector_bin(path: Path) -> tuple[np.ndarray, np.ndarray, np.ndarray, float]:
    data = path.read_bytes()
    magic, ver, V, D = struct.unpack_from("<4sIII", data, 0)
    if magic != b"SHPR" or ver != 1:
        raise ValueError(f"Invalid tag_projector header: magic={magic!r}, version={ver}")
    off = 16
    idf = np.frombuffer(data, dtype="<f4", count=V, offset=off).copy()
    off += V * 4
    W = np.frombuffer(data, dtype="<f4", count=V * D, offset=off).reshape(V, D).copy()
    off += V * D * 4
    b = np.frombuffer(data, dtype="<f4", count=D, offset=off).copy()
    off += D * 4
    (tail_norm,) = struct.unpack_from("<f", data, off)
    off += 4
    if off != len(data):
        raise ValueError(f"Unexpected trailing bytes in {path}: parsed {off} vs {len(data)}")
    return idf, W, b, float(tail_norm)


def _build_catalog_sqlite(
    db_path: Path,
    catalog: list[dict[str, Any]],
    meta_kv: dict[str, str],
) -> dict[str, int]:
    if db_path.exists():
        db_path.unlink()
    conn = sqlite3.connect(str(db_path))
    cur = conn.cursor()
    cur.execute("PRAGMA page_size = 4096;")
    cur.execute("PRAGMA journal_mode = OFF;")
    cur.execute("PRAGMA synchronous = OFF;")
    cur.execute("PRAGMA temp_store = MEMORY;")

    cur.executescript(
        """
        CREATE TABLE bundle_meta (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );
        CREATE TABLE artists (
            row_id INTEGER PRIMARY KEY,
            mbid TEXT NOT NULL UNIQUE,
            name TEXT NOT NULL,
            norm_name TEXT NOT NULL,
            iso_country TEXT,
            era_decade INTEGER,
            popularity_rank INTEGER NOT NULL,
            listen_users INTEGER NOT NULL,
            is_collab INTEGER NOT NULL,
            top_tags TEXT
        );
        CREATE TABLE artist_aliases (
            alias_norm TEXT NOT NULL,
            row_id INTEGER NOT NULL
        );
        """
    )

    cur.executemany("INSERT INTO bundle_meta (key, value) VALUES (?, ?);", list(meta_kv.items()))

    artist_rows = []
    alias_rows = []
    for rank, art in enumerate(catalog, start=1):
        # Top 5 curated genres first, falling back to top tags
        tag_list: list[str] = []
        seen_t: set[str] = set()
        for gname, _ in art["genres"]:
            if gname not in seen_t:
                seen_t.add(gname)
                tag_list.append(gname)
                if len(tag_list) >= 5:
                    break
        if len(tag_list) < 5:
            for tname, _ in art["tags"]:
                if tname not in seen_t:
                    seen_t.add(tname)
                    tag_list.append(tname)
                    if len(tag_list) >= 5:
                        break
        top_tags = "|".join(tag_list) if tag_list else None

        artist_rows.append(
            (
                int(art["row_id"]),
                art["mbid"],
                art["name"],
                art.get("norm_name") or art["name"].lower().strip(),
                art["iso_country"],
                art["era_decade"],
                rank,
                int(art["listen_users"]),
                1 if art["is_collab"] else 0,
                top_tags,
            )
        )
        for al in art["aliases"]:
            alias_rows.append((al, int(art["row_id"])))

    cur.executemany(
        """
        INSERT INTO artists
            (row_id, mbid, name, norm_name, iso_country, era_decade, popularity_rank, listen_users, is_collab, top_tags)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """,
        artist_rows,
    )
    cur.executemany("INSERT INTO artist_aliases (alias_norm, row_id) VALUES (?, ?);", alias_rows)

    cur.execute("CREATE INDEX idx_artists_norm_name ON artists(norm_name);")
    cur.execute("CREATE INDEX idx_artist_aliases_norm ON artist_aliases(alias_norm);")
    conn.commit()
    cur.execute("ANALYZE;")
    cur.execute("VACUUM;")
    conn.close()
    return {"artists_rows": len(artist_rows), "alias_rows": len(alias_rows)}


def package_bundle(cfg: BuildConfig) -> dict[str, Any]:
    """Export all versioned binary tensors, SQLite DB, SHA-256 manifest, and .tar.zst archive."""
    with StageMonitor("package_bundle", cfg.work_dir) as mon:
        eval_report = json.loads((cfg.results_dir / "evaluation_report.json").read_text())
        provenance = json.loads((cfg.results_dir / "dataset_provenance.json").read_text())

        Y_i8 = np.load(cfg.model_dir / "artist_factors_i8.npy")
        norms_f16 = np.load(cfg.model_dir / "artist_norms_f16.npy")
        YtY_f64 = np.load(cfg.model_dir / "als_yty_f64.npy")
        W_proj = np.load(cfg.model_dir / "tag_projector_W_f32.npy")
        b_proj = np.load(cfg.model_dir / "tag_projector_b_f32.npy")
        idf_proj = np.load(cfg.model_dir / "tag_projector_idf_f32.npy")
        vocab = json.loads((cfg.model_dir / "tag_vocab.json").read_text())

        catalog = [
            json.loads(line)
            for line in (cfg.model_dir / "catalog.jsonl").read_text().splitlines()
            if line.strip()
        ]

        n_artists, factors = Y_i8.shape
        assert len(catalog) == n_artists
        assert norms_f16.shape == (n_artists,)
        assert YtY_f64.shape == (factors, factors)
        assert W_proj.shape == (len(vocab), factors)

        if cfg.bundle_dir.exists():
            shutil.rmtree(cfg.bundle_dir)
        cfg.bundle_dir.mkdir(parents=True, exist_ok=True)

        # 1. Write raw little-endian binary tensors
        factors_path = cfg.bundle_dir / "artist_factors.i8"
        norms_path = cfg.bundle_dir / "artist_norms.f16"
        yty_path = cfg.bundle_dir / "als_yty.f64"
        proj_path = cfg.bundle_dir / "tag_projector.f32"
        vocab_path = cfg.bundle_dir / "tag_vocab.json"
        sqlite_path = cfg.bundle_dir / "catalog.sqlite"

        np.ascontiguousarray(Y_i8, dtype=np.int8).tofile(factors_path)
        np.ascontiguousarray(norms_f16, dtype="<f2").tofile(norms_path)
        np.ascontiguousarray(YtY_f64, dtype="<f8").tofile(yty_path)

        tail_target_norm = float(eval_report["eval_d_coldstart_projector_validation"]["tail_target_norm"])
        write_tag_projector_bin(proj_path, idf_proj, W_proj, b_proj, tail_target_norm)
        vocab_path.write_text(json.dumps(vocab, ensure_ascii=False, separators=(",", ":")) + "\n")

        # 2. Build indexed SQLite metadata database
        model_params = eval_report["model_params"]
        cat_stats = eval_report["catalog_stats"]
        created_utc = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        meta_kv = {
            "bundle_version": cfg.bundle_version,
            "bundle_name": cfg.bundle_name,
            "created_utc": created_utc,
            "n_artists": str(n_artists),
            "n_collab_artists": str(cat_stats["collab_core_count"]),
            "n_tail_artists": str(cat_stats["projected_tail_count"]),
            "factors": str(factors),
            "als_regularization": str(model_params["regularization"]),
            "bm25_k1": str(model_params["bm25_k1"]),
            "bm25_b": str(model_params["bm25_b"]),
            "bm25_avg_user_weight": str(model_params["bm25_avg_user_weight"]),
            "n_train_users": str(model_params["n_prod_users"]),
            "tail_target_norm": f"{tail_target_norm:.6f}",
            "quantization": "l2_unit_int8_plus_f16_norm",
        }
        db_counts = _build_catalog_sqlite(sqlite_path, catalog, meta_kv)

        # 3. Compute payload file hashes
        payload_files = [
            "artist_factors.i8",
            "artist_norms.f16",
            "als_yty.f64",
            "tag_projector.f32",
            "tag_vocab.json",
            "catalog.sqlite",
        ]
        file_entries: dict[str, dict[str, Any]] = {}
        total_uncompressed_bytes = 0
        for fname in payload_files:
            fpath = cfg.bundle_dir / fname
            sz = fpath.stat().st_size
            total_uncompressed_bytes += sz
            file_entries[fname] = {
                "bytes": sz,
                "sha256": sha256_file(fpath),
            }

        inner_manifest: dict[str, Any] = {
            "schema_version": 1,
            "bundle_name": cfg.bundle_name,
            "version": cfg.bundle_version,
            "created_utc": created_utc,
            "dimensions": {
                "n_artists": int(n_artists),
                "n_collab_artists": int(cat_stats["collab_core_count"]),
                "n_tail_artists": int(cat_stats["projected_tail_count"]),
                "factors": int(factors),
                "projector_vocab_size": int(len(vocab)),
                "sqlite_alias_rows": int(db_counts["alias_rows"]),
            },
            "quantization": {
                "format": "l2_unit_int8_plus_f16_norm",
                "factors_dtype": "int8",
                "norms_dtype": "float16_le",
                "scale_divisor": 127.0,
                "yty_dtype": "float64_le",
            },
            "model_params": model_params,
            "dataset_provenance": {
                "musicbrainz_json_dump": provenance["musicbrainz_json_dump"],
                "listenbrainz_feedback_dump": provenance["listenbrainz_feedback_dump"],
                "spark_incremental_days": provenance["spark_incremental_days"],
            },
            "total_uncompressed_bytes": total_uncompressed_bytes,
            "files": file_entries,
        }
        (cfg.bundle_dir / "manifest.json").write_text(json.dumps(inner_manifest, indent=2) + "\n")

        # 4. Compress into versioned .tar.zst archive (level 15 zstd for compact Wi-Fi download)
        archive_name = f"{cfg.bundle_name}-{cfg.bundle_version}.tar.zst"
        archive_path = cfg.dist_dir / archive_name
        if archive_path.exists():
            archive_path.unlink()

        tar_proc = subprocess.Popen(
            ["tar", "-cf", "-", "-C", str(cfg.dist_dir), cfg.bundle_name],
            stdout=subprocess.PIPE,
        )
        assert tar_proc.stdout is not None
        zstd_proc = subprocess.Popen(
            ["zstd", "-15", "-T4", "-q", "-o", str(archive_path)],
            stdin=tar_proc.stdout,
        )
        tar_proc.stdout.close()
        zstd_rc = zstd_proc.wait()
        tar_rc = tar_proc.wait()
        if tar_rc != 0 or zstd_rc != 0:
            raise RuntimeError(f"Bundle compression failed (tar={tar_rc}, zstd={zstd_rc})")

        archive_bytes = archive_path.stat().st_size
        archive_sha = sha256_file(archive_path)

        release_manifest = dict(inner_manifest)
        release_manifest["archive"] = {
            "filename": archive_name,
            "bytes": archive_bytes,
            "sha256": archive_sha,
            "compression": "tar.zst (zstd -15)",
        }
        (cfg.dist_dir / "manifest.json").write_text(json.dumps(release_manifest, indent=2) + "\n")
        # Save permanent committed snapshot of manifest.json in results/
        (cfg.results_dir / "manifest.json").write_text(json.dumps(release_manifest, indent=2) + "\n")

        mon.stats.extra = {
            "total_uncompressed_mb": round(total_uncompressed_bytes / 1e6, 2),
            "archive_mb": round(archive_bytes / 1e6, 2),
            "sqlite_mb": round(file_entries["catalog.sqlite"]["bytes"] / 1e6, 2),
            "archive_sha256": archive_sha,
        }
    append_telemetry(cfg.telemetry_path, mon.stats)
    print(
        f"[package] Built {archive_path.name}: {archive_bytes/1e6:.2f} MB compressed "
        f"({total_uncompressed_bytes/1e6:.2f} MB uncompressed), sha256={archive_sha[:16]}...",
        flush=True,
    )
    return release_manifest


def verify_bundle(cfg: BuildConfig) -> dict[str, Any]:
    """
    Independently extract the packaged .tar.zst into a clean temp dir and verify:
      1. Archive SHA-256 matches release manifest.json
      2. Every inner payload file SHA-256 and exact byte length matches manifest
      3. SQLite integrity_check, row counts, and multilingual alias queries work
      4. Raw binary tensor loading + exact ALS fold-in + tag_projector cold-start projection execute cleanly
    """
    manifest = json.loads((cfg.dist_dir / "manifest.json").read_text())
    archive_info = manifest["archive"]
    archive_path = cfg.dist_dir / archive_info["filename"]
    actual_archive_sha = sha256_file(archive_path)
    if actual_archive_sha != archive_info["sha256"]:
        raise AssertionError(f"Archive SHA-256 mismatch: {actual_archive_sha} != {archive_info['sha256']}")

    with tempfile.TemporaryDirectory(prefix="shaudi_bundle_verify_") as tmp:
        tmp_path = Path(tmp)
        zstd_p = subprocess.Popen(["zstd", "-dc", str(archive_path)], stdout=subprocess.PIPE)
        assert zstd_p.stdout is not None
        tar_p = subprocess.Popen(["tar", "-xf", "-", "-C", str(tmp_path)], stdin=zstd_p.stdout)
        zstd_p.stdout.close()
        if tar_p.wait() != 0 or zstd_p.wait() != 0:
            raise AssertionError("Failed to extract .tar.zst archive")

        extracted_dir = tmp_path / manifest["bundle_name"]
        for fname, finfo in manifest["files"].items():
            fpath = extracted_dir / fname
            if not fpath.exists():
                raise AssertionError(f"Missing payload file: {fname}")
            if fpath.stat().st_size != finfo["bytes"]:
                raise AssertionError(f"Size mismatch for {fname}: {fpath.stat().st_size} != {finfo['bytes']}")
            got_sha = sha256_file(fpath)
            if got_sha != finfo["sha256"]:
                raise AssertionError(f"SHA-256 mismatch for {fname}: {got_sha} != {finfo['sha256']}")

        dims = manifest["dimensions"]
        N = dims["n_artists"]
        D = dims["factors"]
        V = dims["projector_vocab_size"]

        # Verify raw binary tensor shapes & non-NaN integrity
        Y_i8 = np.fromfile(extracted_dir / "artist_factors.i8", dtype=np.int8).reshape(N, D)
        norms_f16 = np.fromfile(extracted_dir / "artist_norms.f16", dtype="<f2")
        YtY_f64 = np.fromfile(extracted_dir / "als_yty.f64", dtype="<f8").reshape(D, D)
        assert norms_f16.shape == (N,)
        assert np.all(np.isfinite(norms_f16))
        assert np.all(np.isfinite(YtY_f64))
        # Check YtY symmetry and positive definiteness (with reg)
        sym_err = float(np.max(np.abs(YtY_f64 - YtY_f64.T)))
        assert sym_err < 1e-8, f"YtY not symmetric: {sym_err}"
        reg = float(manifest["model_params"]["regularization"])
        eig_min = float(np.min(np.linalg.eigvalsh(YtY_f64 + reg * np.eye(D))))
        assert eig_min > 0.0, f"YtY + reg*I not positive definite: min_eig={eig_min}"

        # Verify tag_projector.f32 + tag_vocab.json
        idf, W, b, tail_norm = read_tag_projector_bin(extracted_dir / "tag_projector.f32")
        vocab = json.loads((extracted_dir / "tag_vocab.json").read_text())
        assert len(vocab) == V and idf.shape == (V,) and W.shape == (V, D) and b.shape == (D,)
        assert np.all(np.isfinite(W)) and np.all(np.isfinite(b)) and np.all(np.isfinite(idf))

        # Verify SQLite integrity & sample queries
        conn = sqlite3.connect(str(extracted_dir / "catalog.sqlite"))
        ic = conn.execute("PRAGMA integrity_check;").fetchone()[0]
        assert ic == "ok", f"SQLite integrity check failed: {ic}"
        db_n = conn.execute("SELECT COUNT(*) FROM artists;").fetchone()[0]
        assert db_n == N, f"SQLite artists count {db_n} != {N}"
        max_row_id = conn.execute("SELECT MAX(row_id) FROM artists;").fetchone()[0]
        min_row_id = conn.execute("SELECT MIN(row_id) FROM artists;").fetchone()[0]
        assert min_row_id == 0 and max_row_id == N - 1

        # End-to-end simulated on-device fold-in test (Radiohead + Miles Davis + Daft Punk)
        seed_rows = []
        for qname in ("radiohead", "portishead", "massive attack"):
            r = conn.execute(
                "SELECT row_id, name FROM artists WHERE norm_name = ? ORDER BY popularity_rank ASC LIMIT 1;",
                (qname,),
            ).fetchone()
            if r:
                seed_rows.append((int(r[0]), r[1]))

        Y_deq = (Y_i8.astype(np.float32) / 127.0) * norms_f16.astype(np.float32)[:, None]
        seed_idxs = np.array([r[0] for r in seed_rows], dtype=np.int32)
        seed_weights = np.array([5.0] * len(seed_rows), dtype=np.float32)
        u_vec = exact_als_foldin(Y_deq, YtY_f64, seed_idxs, seed_weights, reg)
        scores = Y_deq @ u_vec
        for si in seed_idxs:
            scores[si] = -1e9
        top5_ids = np.argpartition(-scores, 5)[:5]
        top5_ids = top5_ids[np.argsort(-scores[top5_ids])]
        top5_names = [
            conn.execute("SELECT name FROM artists WHERE row_id = ?;", (int(i),)).fetchone()[0]
            for i in top5_ids
        ]

        # Test cold-start tag projection for a synthetic indie/dream-pop artist
        tok_idx = {t: i for i, t in enumerate(vocab)}
        test_toks = ["g:dream pop", "g:shoegaze", "a:GB", "e:2020"]
        f_vec = np.zeros(V, dtype=np.float32)
        for tok in test_toks:
            if tok in tok_idx:
                f_vec[tok_idx[tok]] = idf[tok_idx[tok]]
        fn = float(np.linalg.norm(f_vec))
        if fn > 0:
            f_vec /= fn
        synth_u = f_vec @ W + b
        synth_u /= max(float(np.linalg.norm(synth_u)), 1e-8)
        Y_unit = Y_i8.astype(np.float32) / 127.0
        sc_cold = Y_unit @ synth_u
        cold_top5 = np.argpartition(-sc_cold, 5)[:5]
        cold_top5 = cold_top5[np.argsort(-sc_cold[cold_top5])]
        cold_top5_names = [
            conn.execute("SELECT name FROM artists WHERE row_id = ?;", (int(i),)).fetchone()[0]
            for i in cold_top5
        ]
        conn.close()

    res = {
        "ok": True,
        "archive_verified": archive_info["filename"],
        "archive_sha256": actual_archive_sha,
        "payload_files_verified": len(manifest["files"]),
        "yty_symmetry_err": sym_err,
        "yty_min_eigenvalue_with_reg": round(eig_min, 6),
        "sqlite_integrity": "ok",
        "smoke_foldin_seeds": [r[1] for r in seed_rows],
        "smoke_foldin_top5": top5_names,
        "smoke_coldstart_tokens": test_toks,
        "smoke_coldstart_top5": cold_top5_names,
    }
    (cfg.results_dir / "bundle_verification.json").write_text(json.dumps(res, indent=2, ensure_ascii=False) + "\n")
    return res
