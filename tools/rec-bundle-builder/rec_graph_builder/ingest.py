"""Streaming organic ListenBrainz recording ingestion for 8 GB / low-disk hosts."""

from __future__ import annotations

import hashlib
import json
import shutil
import subprocess
import tarfile
import urllib.request
from pathlib import Path
from typing import Any

import duckdb

from rec_builder.monitor import StageMonitor, append_telemetry
from .config import RecGraphConfig


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(4 * 1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def fetch_expected_sha256(url: str) -> str | None:
    try:
        with urllib.request.urlopen(url, timeout=30) as resp:
            text = resp.read().decode("utf-8", errors="ignore").strip()
            token = text.split()[0] if text else ""
            if len(token) == 64:
                return token.lower()
    except Exception:
        return None
    return None


def download_file(url: str, dest: Path) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    cmd = [
        "curl",
        "-fL",
        "-C",
        "-",
        "--retry",
        "5",
        "--retry-delay",
        "3",
        "--connect-timeout",
        "30",
        "-o",
        str(dest),
        url,
    ]
    subprocess.run(cmd, check=True)


def run_ingest(cfg: RecGraphConfig, keep_raw: bool = False) -> dict[str, Any]:
    """Stream 15 consecutive Spark incremental dumps one-by-one into compact organic Parquets.

    Filters strictly to organic real-time listens (`created - listened_at BETWEEN -3600 AND 172800`)
    and deletes each raw tar + temporary parquet shard immediately after compaction so peak working
    disk stays under ~2 GB.
    """
    cfg.ensure_dirs()
    prov_path = cfg.results_dir / "rec_graph_provenance.json"
    existing_days: dict[str, dict[str, Any]] = {}
    if prov_path.exists():
        try:
            prev = json.loads(prov_path.read_text())
            for d in prev.get("spark_days", []):
                existing_days[d["day"]] = d
        except Exception:
            pass

    dumps = cfg.active_spark_dumps()
    day_records: list[dict[str, Any]] = []

    with StageMonitor("rec_graph_ingest", cfg.work_dir) as mon:
        con = duckdb.connect()
        con.execute(f"SET memory_limit='{cfg.duckdb_memory_limit}'")
        con.execute(f"SET threads={cfg.duckdb_threads}")
        con.execute(f"SET temp_directory='{cfg.duckdb_tmp_dir}'")

        for spec in dumps:
            out_pq = cfg.organic_dir / f"org_{spec.day}.parquet"
            if out_pq.exists() and out_pq.stat().st_size > 100_000:
                cnt, n_u, n_r, min_ts, max_ts = con.execute(
                    f"""
                    SELECT COUNT(*), COUNT(DISTINCT user_id), COUNT(DISTINCT rec_mbid),
                           MIN(ts), MAX(ts)
                    FROM read_parquet('{out_pq}')
                    """
                ).fetchone()
                prev_rec = existing_days.get(spec.day, {})
                rec = {
                    "day": spec.day,
                    "directory": spec.directory,
                    "filename": spec.filename,
                    "archive_sha256": prev_rec.get("archive_sha256"),
                    "raw_rows": prev_rec.get("raw_rows"),
                    "organic_rows": int(cnt),
                    "organic_users": int(n_u),
                    "organic_recordings": int(n_r),
                    "min_listened_at": int(min_ts) if min_ts is not None else 0,
                    "max_listened_at": int(max_ts) if max_ts is not None else 0,
                    "parquet_bytes": out_pq.stat().st_size,
                }
                day_records.append(rec)
                print(
                    f"[ingest] Reusing {out_pq.name}: {cnt:,} organic listens, "
                    f"{n_u:,} users, {n_r:,} recs ({out_pq.stat().st_size / 1e6:.1f} MB)",
                    flush=True,
                )
                continue

            tar_path = cfg.work_dir / spec.filename
            print(f"[ingest] Downloading {spec.day} (~{spec.approx_size_mb} MB)...", flush=True)
            download_file(spec.url, tar_path)

            expected_sha = fetch_expected_sha256(spec.sha256_url)
            actual_sha = sha256_file(tar_path)
            if expected_sha and actual_sha != expected_sha:
                tar_path.unlink(missing_ok=True)
                raise RuntimeError(
                    f"SHA-256 mismatch for {spec.filename}: got {actual_sha}, expected {expected_sha}"
                )

            tmp_pq = cfg.work_dir / f"tmp_{spec.day}"
            if tmp_pq.exists():
                shutil.rmtree(tmp_pq)
            tmp_pq.mkdir(parents=True, exist_ok=True)

            n_pq = 0
            with tarfile.open(tar_path, "r") as tf:
                for member in tf.getmembers():
                    if member.isfile() and member.name.endswith(".parquet"):
                        src = tf.extractfile(member)
                        if src is not None:
                            with open(tmp_pq / f"{n_pq:04d}.parquet", "wb") as dst:
                                shutil.copyfileobj(src, dst, length=4 * 1024 * 1024)
                            n_pq += 1
            if not keep_raw:
                tar_path.unlink(missing_ok=True)

            if n_pq == 0:
                shutil.rmtree(tmp_pq, ignore_errors=True)
                raise RuntimeError(f"No parquet shards found inside {spec.filename}")

            raw_rows = int(
                con.execute(f"SELECT COUNT(*) FROM read_parquet('{tmp_pq}/*.parquet')").fetchone()[0]
            )

            tmp_out = cfg.organic_dir / f"org_{spec.day}.parquet.tmp"
            con.execute(
                f"""
                COPY (
                    SELECT
                        CAST(user_id AS BIGINT) AS user_id,
                        LOWER(CAST(recording_mbid AS VARCHAR)) AS rec_mbid,
                        LOWER(CAST(artist_credit_mbids[1] AS VARCHAR)) AS artist_mbid,
                        TRIM(COALESCE(CAST(recording_name AS VARCHAR), '')) AS recording_name,
                        TRIM(COALESCE(CAST(artist_name AS VARCHAR), '')) AS artist_name,
                        CAST(epoch(listened_at) AS BIGINT) AS ts
                    FROM read_parquet('{tmp_pq}/*.parquet')
                    WHERE user_id IS NOT NULL
                      AND recording_mbid IS NOT NULL
                      AND length(CAST(recording_mbid AS VARCHAR)) = 36
                      AND artist_credit_mbids IS NOT NULL
                      AND len(artist_credit_mbids) > 0
                      AND length(CAST(artist_credit_mbids[1] AS VARCHAR)) = 36
                      AND recording_name IS NOT NULL
                      AND length(TRIM(CAST(recording_name AS VARCHAR))) > 0
                      AND artist_name IS NOT NULL
                      AND length(TRIM(CAST(artist_name AS VARCHAR))) > 0
                      AND epoch(created) - epoch(listened_at)
                          BETWEEN {cfg.organic_min_lag_s} AND {cfg.organic_max_lag_s}
                ) TO '{tmp_out}' (FORMAT PARQUET, COMPRESSION ZSTD)
                """
            )
            tmp_out.replace(out_pq)
            shutil.rmtree(tmp_pq, ignore_errors=True)

            cnt, n_u, n_r, min_ts, max_ts = con.execute(
                f"""
                SELECT COUNT(*), COUNT(DISTINCT user_id), COUNT(DISTINCT rec_mbid),
                       MIN(ts), MAX(ts)
                FROM read_parquet('{out_pq}')
                """
            ).fetchone()

            rec = {
                "day": spec.day,
                "directory": spec.directory,
                "filename": spec.filename,
                "archive_sha256": actual_sha,
                "raw_rows": raw_rows,
                "organic_rows": int(cnt),
                "organic_pct": round(100.0 * int(cnt) / max(1, raw_rows), 2),
                "organic_users": int(n_u),
                "organic_recordings": int(n_r),
                "min_listened_at": int(min_ts) if min_ts is not None else 0,
                "max_listened_at": int(max_ts) if max_ts is not None else 0,
                "parquet_bytes": out_pq.stat().st_size,
            }
            day_records.append(rec)
            print(
                f"[ingest] Compacted {spec.day}: {cnt:,}/{raw_rows:,} ({rec['organic_pct']}%) organic, "
                f"{n_u:,} users, {n_r:,} recs ({out_pq.stat().st_size / 1e6:.1f} MB)",
                flush=True,
            )

        # Compute clean global organic summary (deduplicated + burst-bot filtered)
        pq_glob = str(cfg.organic_dir / "org_*.parquet")
        summary = con.execute(
            f"""
            WITH dedup AS (
                SELECT DISTINCT user_id, rec_mbid, artist_mbid, ts
                FROM read_parquet('{pq_glob}')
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
            ),
            clean_ev AS (
                SELECT d.*
                FROM dedup d
                JOIN clean_u u ON d.user_id = u.user_id
            )
            SELECT
                COUNT(*) AS clean_listens,
                COUNT(DISTINCT user_id) AS clean_users,
                COUNT(DISTINCT rec_mbid) AS clean_recordings,
                COUNT(DISTINCT artist_mbid) AS clean_artists,
                MIN(ts) AS min_ts,
                MAX(ts) AS max_ts
            FROM clean_ev
            """
        ).fetchone()
        con.close()

        provenance = {
            "source": "ListenBrainz Spark Daily Incremental Dumps (CC0)",
            "n_days": len(day_records),
            "day_range": [day_records[0]["day"], day_records[-1]["day"]] if day_records else [],
            "organic_filter": {
                "created_minus_listened_at_min_s": cfg.organic_min_lag_s,
                "created_minus_listened_at_max_s": cfg.organic_max_lag_s,
                "min_user_plays": cfg.min_user_plays,
                "max_user_plays_total": cfg.max_user_plays_total,
                "max_user_plays_per_day": cfg.max_user_plays_per_day,
            },
            "clean_pool_summary": {
                "clean_listens": int(summary[0]),
                "clean_users": int(summary[1]),
                "clean_recordings": int(summary[2]),
                "clean_artists": int(summary[3]),
                "min_listened_at": int(summary[4]),
                "max_listened_at": int(summary[5]),
                "span_days": round((int(summary[5]) - int(summary[4])) / 86400.0, 2),
            },
            "spark_days": day_records,
        }
        mon.stats.extra = provenance["clean_pool_summary"]

    append_telemetry(cfg.telemetry_path, mon.stats)
    prov_path.write_text(json.dumps(provenance, indent=2) + "\n")
    print(
        f"[ingest] Clean 15-day pool: {provenance['clean_pool_summary']['clean_listens']:,} listens, "
        f"{provenance['clean_pool_summary']['clean_users']:,} users, "
        f"{provenance['clean_pool_summary']['clean_recordings']:,} recs, "
        f"{provenance['clean_pool_summary']['clean_artists']:,} artists",
        flush=True,
    )
    return provenance
