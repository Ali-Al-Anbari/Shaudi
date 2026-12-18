"""Streaming, low-disk, resumable MetaBrainz & ListenBrainz ETL for 8 GB Mac."""

from __future__ import annotations

import csv
import hashlib
import json
import os
import re
import shutil
import subprocess
import tarfile
import time
from collections import defaultdict
from pathlib import Path
from typing import Any

import duckdb

from .config import (
    BuildConfig,
    LB_FEEDBACK_SHA256_URL,
    LB_FEEDBACK_URL,
    LB_FEEDBACK_VERSION,
    MB_AREA_URL,
    MB_ARTIST_URL,
    MB_JSON_DUMP_VERSION,
    SparkDumpSpec,
)
from .monitor import StageMonitor, append_telemetry
from .normalize import normalize_tag, normalize_text

UUID_RE = re.compile(
    r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"
)

# Relation types between artists that carry strong musical similarity signal
USEFUL_ARTIST_REL_TYPES = {
    "member of band",
    "collaboration",
    "subgroup",
    "supporting musician",
    "tribute",
    "vocal supporting musician",
    "instrumental supporting musician",
    "is person",
    "founder",
    "teacher",
    "conductor position",
    "artistic director",
    "composer-in-residence",
}


def _duckdb_connect(cfg: BuildConfig) -> duckdb.DuckDBPyConnection:
    tmp_dir = cfg.work_dir / "duckdb_tmp"
    tmp_dir.mkdir(parents=True, exist_ok=True)
    con = duckdb.connect()
    con.execute(f"SET memory_limit='{cfg.duckdb_memory_limit}'")
    con.execute(f"SET threads={cfg.duckdb_threads}")
    con.execute(f"SET temp_directory='{tmp_dir}'")
    return con


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(4 * 1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def download_file(url: str, dest: Path, sha256_url: str | None = None) -> str:
    """Resumable curl download with optional SHA-256 verification."""
    dest.parent.mkdir(parents=True, exist_ok=True)
    expected_sha: str | None = None
    if sha256_url:
        sha_path = Path(str(dest) + ".sha256")
        if not sha_path.exists():
            subprocess.run(
                ["curl", "-fL", "-sS", "--retry", "4", "--retry-delay", "3", "-o", str(sha_path), sha256_url],
                check=True,
            )
        raw_sha = sha_path.read_text().strip().split()[0].lower()
        if len(raw_sha) == 64:
            expected_sha = raw_sha

    if dest.exists() and expected_sha:
        actual = sha256_file(dest)
        if actual == expected_sha:
            print(f"[download] Verified existing {dest.name} ({actual[:12]}...)", flush=True)
            return actual
        print(f"[download] Checksum mismatch on {dest.name}, resuming/retrying...", flush=True)

    for attempt in range(1, 5):
        cmd = [
            "curl",
            "-fL",
            "-C",
            "-",
            "--retry",
            "5",
            "--retry-delay",
            "4",
            "--connect-timeout",
            "30",
            "--speed-limit",
            "10240",
            "--speed-time",
            "60",
            "-o",
            str(dest),
            url,
        ]
        print(f"[download] Fetching {dest.name} (attempt {attempt})...", flush=True)
        res = subprocess.run(cmd)
        if res.returncode == 0:
            if expected_sha:
                actual = sha256_file(dest)
                if actual == expected_sha:
                    print(f"[download] OK {dest.name} sha256={actual[:12]}...", flush=True)
                    return actual
                print(
                    f"[download] SHA-256 mismatch on {dest.name}: got {actual[:12]}, expected {expected_sha[:12]}; restarting",
                    flush=True,
                )
                dest.unlink(missing_ok=True)
            else:
                return sha256_file(dest)
        else:
            print(f"[download] curl exited {res.returncode}, sleeping before retry...", flush=True)
            time.sleep(5)
    raise RuntimeError(f"Failed to download {url} to {dest}")


def ingest_mb_areas(cfg: BuildConfig) -> dict[str, Any]:
    """Stream area.tar.xz -> mb_areas.parquet with resolved ISO-3166-1 country codes."""
    out_parquet = cfg.parquet_dir / "mb_areas.parquet"
    if out_parquet.exists():
        con = _duckdb_connect(cfg)
        cnt = con.execute(f"SELECT COUNT(*) FROM read_parquet('{out_parquet}')").fetchone()[0]
        con.close()
        print(f"[areas] Reusing {out_parquet} ({cnt:,} rows)", flush=True)
        return {"rows": int(cnt), "reused": True}

    with StageMonitor("ingest_mb_areas", cfg.work_dir) as mon:
        raw_path = cfg.raw_dir / "area.tar.xz"
        if not raw_path.exists():
            download_file(MB_AREA_URL, raw_path)

        area_iso1: dict[str, str] = {}
        area_iso2: dict[str, str] = {}
        area_parent: dict[str, str] = {}
        area_meta: dict[str, tuple[str, str]] = {}

        proc = subprocess.Popen(
            ["tar", "-xOJf", str(raw_path), "mbdump/area"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            errors="replace",
        )
        assert proc.stdout is not None
        total = 0
        for line in proc.stdout:
            line = line.strip()
            if not line:
                continue
            obj = json.loads(line)
            aid = obj.get("id")
            if not aid:
                continue
            total += 1
            area_meta[aid] = (obj.get("name") or "", obj.get("type") or "")
            codes1 = obj.get("iso-3166-1-codes") or []
            if codes1:
                area_iso1[aid] = str(codes1[0]).upper()
            codes2 = obj.get("iso-3166-2-codes") or []
            if codes2:
                area_iso2[aid] = str(codes2[0]).split("-")[0].upper()
            for rel in obj.get("relations") or []:
                if rel.get("type") == "part of" and rel.get("direction") == "backward":
                    parent_obj = rel.get("area") or {}
                    pid = parent_obj.get("id")
                    if pid:
                        area_parent[aid] = pid
                        p_codes1 = parent_obj.get("iso-3166-1-codes") or []
                        if p_codes1 and pid not in area_iso1:
                            area_iso1[pid] = str(p_codes1[0]).upper()
                        p_codes2 = parent_obj.get("iso-3166-2-codes") or []
                        if p_codes2 and pid not in area_iso2:
                            area_iso2[pid] = str(p_codes2[0]).split("-")[0].upper()
                        break
        proc.wait()
        if proc.returncode != 0:
            err = proc.stderr.read() if proc.stderr else ""
            raise RuntimeError(f"tar area.tar.xz failed ({proc.returncode}): {err}")

        # Resolve every area upward to its ISO-3166-1 country code
        resolved: dict[str, str] = {}

        def resolve_country(aid: str) -> str:
            if aid in resolved:
                return resolved[aid]
            visited: list[str] = []
            cur = aid
            found = ""
            for _ in range(12):
                if cur in area_iso1:
                    found = area_iso1[cur]
                    break
                if cur in resolved:
                    found = resolved[cur]
                    break
                if cur in area_iso2 and not found:
                    found = area_iso2[cur]
                if cur in visited:
                    break
                visited.append(cur)
                nxt = area_parent.get(cur)
                if not nxt:
                    break
                cur = nxt
            for v in visited:
                resolved[v] = found
            resolved[aid] = found
            return found

        tmp_tsv = cfg.work_dir / "mb_areas.tsv"
        with open(tmp_tsv, "w", newline="", encoding="utf-8") as f:
            w = csv.writer(f, delimiter="\t", quoting=csv.QUOTE_ALL)
            w.writerow(["area_id", "name", "area_type", "iso_country"])
            for aid, (name, atype) in area_meta.items():
                iso = resolve_country(aid)
                w.writerow([aid, name.replace("\t", " ").replace("\r", " ").replace("\n", " "), atype, iso])

        cfg.parquet_dir.mkdir(parents=True, exist_ok=True)
        con = _duckdb_connect(cfg)
        con.execute(
            f"""
            COPY (
                SELECT area_id, name, area_type, NULLIF(iso_country, '') AS iso_country
                FROM read_csv('{tmp_tsv}', delim='\t', header=true, quote='"', escape='"', all_varchar=true)
            ) TO '{out_parquet}' (FORMAT PARQUET, COMPRESSION ZSTD)
            """
        )
        resolved_cnt = con.execute(
            f"SELECT COUNT(*) FROM read_parquet('{out_parquet}') WHERE iso_country IS NOT NULL"
        ).fetchone()[0]
        con.close()
        tmp_tsv.unlink(missing_ok=True)
        if cfg.cleanup_raw:
            raw_path.unlink(missing_ok=True)

        mon.stats.extra = {"total_areas": total, "resolved_iso_country": int(resolved_cnt)}
    append_telemetry(cfg.telemetry_path, mon.stats)
    print(f"[areas] Wrote {out_parquet}: {total:,} areas ({resolved_cnt:,} with ISO country)", flush=True)
    return mon.stats.to_dict()


def _parse_year(val: Any) -> int | None:
    if not val or not isinstance(val, str):
        return None
    m = re.match(r"^(\d{4})", val.strip())
    if not m:
        return None
    yr = int(m.group(1))
    if 1600 <= yr <= 2030:
        return yr
    return None


def ingest_mb_artists(cfg: BuildConfig) -> dict[str, Any]:
    """Stream artist.tar.xz directly to compact mb_artists.parquet without unpacking JSON to disk."""
    out_parquet = cfg.parquet_dir / "mb_artists.parquet"
    if out_parquet.exists():
        con = _duckdb_connect(cfg)
        cnt = con.execute(f"SELECT COUNT(*) FROM read_parquet('{out_parquet}')").fetchone()[0]
        con.close()
        print(f"[artists] Reusing {out_parquet} ({cnt:,} rows)", flush=True)
        return {"rows": int(cnt), "reused": True}

    areas_parquet = cfg.parquet_dir / "mb_areas.parquet"
    con = _duckdb_connect(cfg)
    area_to_iso = dict(
        con.execute(
            f"SELECT area_id, iso_country FROM read_parquet('{areas_parquet}') WHERE iso_country IS NOT NULL"
        ).fetchall()
    )
    con.close()

    with StageMonitor("ingest_mb_artists", cfg.work_dir) as mon:
        raw_path = cfg.raw_dir / "artist.tar.xz"
        download_file(MB_ARTIST_URL, raw_path)

        chunks_dir = cfg.work_dir / "mb_artist_chunks"
        if chunks_dir.exists():
            shutil.rmtree(chunks_dir)
        chunks_dir.mkdir(parents=True, exist_ok=True)

        proc = subprocess.Popen(
            ["tar", "-xOJf", str(raw_path), "mbdump/artist"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            errors="replace",
        )
        assert proc.stdout is not None

        con = _duckdb_connect(cfg)
        batch_rows: list[tuple[Any, ...]] = []
        chunk_idx = 0
        total = 0
        with_genres = 0
        with_tags = 0
        with_country = 0
        with_rels = 0
        with_aliases = 0
        t_start = time.time()

        def flush_batch() -> None:
            nonlocal chunk_idx, batch_rows
            if not batch_rows:
                return
            tsv_path = chunks_dir / f"batch_{chunk_idx:04d}.tsv"
            pq_path = chunks_dir / f"batch_{chunk_idx:04d}.parquet"
            with open(tsv_path, "w", newline="", encoding="utf-8") as f:
                w = csv.writer(f, delimiter="\t", quoting=csv.QUOTE_ALL)
                w.writerow(
                    [
                        "artist_mbid",
                        "name",
                        "norm_name",
                        "artist_type",
                        "iso_country",
                        "begin_year",
                        "end_year",
                        "era_decade",
                        "genres_json",
                        "tags_json",
                        "aliases_json",
                        "rel_mbids_json",
                        "meta_richness",
                    ]
                )
                w.writerows(batch_rows)
            con.execute(
                f"""
                COPY (
                    SELECT
                        artist_mbid,
                        name,
                        norm_name,
                        NULLIF(artist_type, '') AS artist_type,
                        NULLIF(iso_country, '') AS iso_country,
                        TRY_CAST(NULLIF(begin_year, '') AS SMALLINT) AS begin_year,
                        TRY_CAST(NULLIF(end_year, '') AS SMALLINT) AS end_year,
                        TRY_CAST(NULLIF(era_decade, '') AS SMALLINT) AS era_decade,
                        genres_json,
                        tags_json,
                        aliases_json,
                        rel_mbids_json,
                        CAST(meta_richness AS INTEGER) AS meta_richness
                    FROM read_csv('{tsv_path}', delim='\t', header=true, quote='"', escape='"', all_varchar=true)
                ) TO '{pq_path}' (FORMAT PARQUET, COMPRESSION ZSTD)
                """
            )
            tsv_path.unlink(missing_ok=True)
            batch_rows = []
            chunk_idx += 1

        for line in proc.stdout:
            line = line.strip()
            if not line:
                continue
            obj = json.loads(line)
            mbid = obj.get("id")
            name = (obj.get("name") or "").strip()
            if not mbid or not name:
                continue
            total += 1
            norm_name = normalize_text(name) or name.lower().strip()
            atype = obj.get("type") or ""

            # Resolve ISO country from area -> begin-area -> country field
            iso = ""
            for area_key in ("area", "begin-area"):
                aobj = obj.get(area_key)
                if isinstance(aobj, dict):
                    codes = aobj.get("iso-3166-1-codes") or []
                    if codes:
                        iso = str(codes[0]).upper()
                        break
                    aid = aobj.get("id")
                    if aid and aid in area_to_iso:
                        iso = area_to_iso[aid]
                        break
            if not iso and obj.get("country"):
                iso = str(obj["country"]).upper()
            if iso:
                with_country += 1

            ls = obj.get("life-span") or {}
            byr = _parse_year(ls.get("begin"))
            eyr = _parse_year(ls.get("end"))
            # Heuristic active decade: for groups use begin year; for person prefer begin+22 (career start) if plausible
            decade: int | None = None
            if byr is not None:
                if atype == "Person" and byr <= 2008:
                    active_yr = min(2025, byr + 22)
                    if eyr is not None and active_yr > eyr:
                        active_yr = byr
                    decade = (active_yr // 10) * 10
                else:
                    decade = (byr // 10) * 10
            elif eyr is not None:
                decade = (eyr // 10) * 10

            # Curated genres (count > 0)
            genres: list[list[Any]] = []
            for g in obj.get("genres") or []:
                gname = normalize_tag(g.get("name") or "")
                gcnt = int(g.get("count") or 0)
                if gname and gcnt > 0:
                    genres.append([gname, gcnt])
            genres.sort(key=lambda x: -x[1])
            genres = genres[:12]
            if genres:
                with_genres += 1

            # Community tags (count > 0)
            tags: list[list[Any]] = []
            for t in obj.get("tags") or []:
                tname = normalize_tag(t.get("name") or "")
                tcnt = int(t.get("count") or 0)
                if tname and tcnt > 0:
                    tags.append([tname, tcnt])
            tags.sort(key=lambda x: -x[1])
            tags = tags[:16]
            if tags:
                with_tags += 1

            # Multilingual aliases (distinct normalized forms != canonical norm_name)
            seen_alias_norms = {norm_name}
            aliases: list[str] = []
            raw_aliases = obj.get("aliases") or []
            # Prioritize primary aliases and aliases with locale
            raw_aliases.sort(
                key=lambda a: (
                    0 if a.get("primary") else 1,
                    0 if a.get("locale") else 1,
                    0 if a.get("type") == "Artist name" else 1,
                )
            )
            for al in raw_aliases:
                aname = (al.get("name") or "").strip()
                anorm = normalize_text(aname)
                if anorm and anorm not in seen_alias_norms and len(anorm) >= 2:
                    seen_alias_norms.add(anorm)
                    aliases.append(anorm)
                    if len(aliases) >= 8:
                        break
            if aliases:
                with_aliases += 1

            # Artist-to-artist relationships
            rel_mbids: list[str] = []
            seen_rel: set[str] = set()
            for rel in obj.get("relations") or []:
                if rel.get("target-type") != "artist":
                    continue
                rtype = (rel.get("type") or "").lower()
                if rtype not in USEFUL_ARTIST_REL_TYPES:
                    continue
                target = rel.get("artist") or {}
                tid = target.get("id")
                if tid and tid != mbid and tid not in seen_rel:
                    seen_rel.add(tid)
                    rel_mbids.append(tid)
                    if len(rel_mbids) >= 32:
                        break
            if rel_mbids:
                with_rels += 1

            richness = (
                len(genres) * 3
                + min(sum(g[1] for g in genres), 20)
                + len(tags) * 2
                + len(rel_mbids) * 2
                + len(aliases)
                + (1 if iso else 0)
                + (1 if decade is not None else 0)
            )

            batch_rows.append(
                (
                    mbid,
                    name.replace("\t", " ").replace("\n", " "),
                    norm_name,
                    atype,
                    iso,
                    "" if byr is None else str(byr),
                    "" if eyr is None else str(eyr),
                    "" if decade is None else str(decade),
                    json.dumps(genres, ensure_ascii=False, separators=(",", ":")),
                    json.dumps(tags, ensure_ascii=False, separators=(",", ":")),
                    json.dumps(aliases, ensure_ascii=False, separators=(",", ":")),
                    json.dumps(rel_mbids, ensure_ascii=False, separators=(",", ":")),
                    str(richness),
                )
            )
            if len(batch_rows) >= 150_000:
                flush_batch()
                elapsed = time.time() - t_start
                print(f"[artists] Streamed {total:,} artists in {elapsed:.1f}s...", flush=True)

        flush_batch()
        proc.wait()
        if proc.returncode != 0:
            err = proc.stderr.read() if proc.stderr else ""
            raise RuntimeError(f"tar artist.tar.xz failed ({proc.returncode}): {err}")

        # Merge chunk parquets cleanly into single sorted Parquet
        con.execute(
            f"""
            COPY (
                SELECT * FROM read_parquet('{chunks_dir}/*.parquet')
            ) TO '{out_parquet}' (FORMAT PARQUET, COMPRESSION ZSTD)
            """
        )
        con.close()
        shutil.rmtree(chunks_dir, ignore_errors=True)
        if cfg.cleanup_raw:
            raw_path.unlink(missing_ok=True)

        mon.stats.extra = {
            "mb_dump_version": MB_JSON_DUMP_VERSION,
            "total_artists": total,
            "with_genres": with_genres,
            "with_tags": with_tags,
            "with_country": with_country,
            "with_relations": with_rels,
            "with_aliases": with_aliases,
        }
    append_telemetry(cfg.telemetry_path, mon.stats)
    print(
        f"[artists] Wrote {out_parquet}: {total:,} artists "
        f"(genres={with_genres:,}, tags={with_tags:,}, country={with_country:,}, rels={with_rels:,})",
        flush=True,
    )
    return mon.stats.to_dict()


def ingest_spark_incrementals(cfg: BuildConfig) -> dict[str, Any]:
    """
    Stream daily ListenBrainz Spark incremental dumps one-by-one:
      download -> verify SHA-256 -> extract parquet -> aggregate via DuckDB -> delete raw tar & parquet.
    """
    cfg.daily_dir.mkdir(parents=True, exist_ok=True)
    rec_map_dir = cfg.parquet_dir / "rec_map_daily"
    rec_map_dir.mkdir(parents=True, exist_ok=True)
    user_map_dir = cfg.parquet_dir / "user_map_daily"
    user_map_dir.mkdir(parents=True, exist_ok=True)

    dumps = cfg.selected_spark_dumps
    day_summaries: list[dict[str, Any]] = []

    with StageMonitor("ingest_spark_incrementals", cfg.work_dir) as mon:
        for spec in dumps:
            out_daily = cfg.daily_dir / f"day_{spec.day}.parquet"
            out_rec_map = rec_map_dir / f"rec_{spec.day}.parquet"
            out_user_map = user_map_dir / f"usr_{spec.day}.parquet"

            if out_daily.exists() and out_rec_map.exists():
                con = _duckdb_connect(cfg)
                r = con.execute(
                    f"SELECT COUNT(*), SUM(play_count), COUNT(DISTINCT user_id), COUNT(DISTINCT artist_mbid) "
                    f"FROM read_parquet('{out_daily}')"
                ).fetchone()
                con.close()
                print(
                    f"[spark {spec.day}] Reusing {out_daily.name}: pairs={r[0]:,}, plays={r[1]:,}, users={r[2]:,}, artists={r[3]:,}",
                    flush=True,
                )
                day_summaries.append(
                    {
                        "day": spec.day,
                        "filename": spec.filename,
                        "pairs": int(r[0]),
                        "plays": int(r[1]),
                        "users": int(r[2]),
                        "artists": int(r[3]),
                        "reused": True,
                    }
                )
                continue

            raw_tar = cfg.raw_dir / spec.filename
            sha = download_file(spec.url, raw_tar, sha256_url=spec.sha256_url)

            tmp_pq_dir = cfg.work_dir / f"tmp_spark_{spec.day}"
            if tmp_pq_dir.exists():
                shutil.rmtree(tmp_pq_dir)
            tmp_pq_dir.mkdir(parents=True, exist_ok=True)

            t_ext = time.time()
            n_pq = 0
            with tarfile.open(raw_tar, "r") as tf:
                for member in tf.getmembers():
                    if member.isfile() and member.name.endswith(".parquet"):
                        out_p = tmp_pq_dir / f"{n_pq:04d}_{Path(member.name).name}"
                        src = tf.extractfile(member)
                        if src is not None:
                            with open(out_p, "wb") as dst:
                                shutil.copyfileobj(src, dst, length=4 * 1024 * 1024)
                            n_pq += 1
            if n_pq == 0:
                raise RuntimeError(f"No parquet files found in {raw_tar}")

            con = _duckdb_connect(cfg)
            pq_glob = str(tmp_pq_dir / "*.parquet")
            cols = [r[0] for r in con.execute(f"DESCRIBE SELECT * FROM read_parquet('{pq_glob}')").fetchall()]
            raw_listens = int(con.execute(f"SELECT COUNT(*) FROM read_parquet('{pq_glob}')").fetchone()[0])

            # Aggregate (user_id, primary artist_mbid) per day with timestamps for strict temporal splits
            con.execute(
                f"""
                COPY (
                    SELECT
                        '{spec.day}' AS day,
                        CAST(user_id AS BIGINT) AS user_id,
                        LOWER(CAST(artist_credit_mbids[1] AS VARCHAR)) AS artist_mbid,
                        CAST(COUNT(*) AS INTEGER) AS play_count,
                        CAST(MIN(epoch(listened_at)) AS BIGINT) AS first_ts,
                        CAST(MAX(epoch(listened_at)) AS BIGINT) AS last_ts
                    FROM read_parquet('{pq_glob}')
                    WHERE user_id IS NOT NULL
                      AND artist_credit_mbids IS NOT NULL
                      AND len(artist_credit_mbids) > 0
                      AND artist_credit_mbids[1] IS NOT NULL
                      AND length(CAST(artist_credit_mbids[1] AS VARCHAR)) = 36
                    GROUP BY 2, 3
                ) TO '{out_daily}' (FORMAT PARQUET, COMPRESSION ZSTD)
                """
            )

            # Extract compact recording_mbid -> primary artist_mbid map (for linking explicit feedback)
            if "recording_mbid" in cols:
                con.execute(
                    f"""
                    COPY (
                        SELECT DISTINCT
                            LOWER(CAST(recording_mbid AS VARCHAR)) AS recording_mbid,
                            LOWER(CAST(artist_credit_mbids[1] AS VARCHAR)) AS artist_mbid
                        FROM read_parquet('{pq_glob}')
                        WHERE recording_mbid IS NOT NULL
                          AND length(CAST(recording_mbid AS VARCHAR)) = 36
                          AND artist_credit_mbids IS NOT NULL
                          AND len(artist_credit_mbids) > 0
                          AND length(CAST(artist_credit_mbids[1] AS VARCHAR)) = 36
                    ) TO '{out_rec_map}' (FORMAT PARQUET, COMPRESSION ZSTD)
                    """
                )

            # Also check if user_name is present so feedback (keyed by user_name) can join to user_id
            if "user_name" in cols:
                con.execute(
                    f"""
                    COPY (
                        SELECT DISTINCT
                            CAST(user_id AS BIGINT) AS user_id,
                            CAST(user_name AS VARCHAR) AS user_name
                        FROM read_parquet('{pq_glob}')
                        WHERE user_id IS NOT NULL AND user_name IS NOT NULL
                    ) TO '{out_user_map}' (FORMAT PARQUET, COMPRESSION ZSTD)
                    """
                )

            agg_stats = con.execute(
                f"SELECT COUNT(*), SUM(play_count), COUNT(DISTINCT user_id), COUNT(DISTINCT artist_mbid) "
                f"FROM read_parquet('{out_daily}')"
            ).fetchone()
            con.close()

            # Immediately clean up extracted parquets and raw tar to stay within <2.5 GB peak disk
            shutil.rmtree(tmp_pq_dir, ignore_errors=True)
            if cfg.cleanup_raw:
                raw_tar.unlink(missing_ok=True)
                Path(str(raw_tar) + ".sha256").unlink(missing_ok=True)

            dt = time.time() - t_ext
            print(
                f"[spark {spec.day}] raw={raw_listens:,} -> mbid_plays={agg_stats[1]:,}, "
                f"pairs={agg_stats[0]:,}, users={agg_stats[2]:,}, artists={agg_stats[3]:,} "
                f"({dt:.1f}s, cols={len(cols)})",
                flush=True,
            )
            day_summaries.append(
                {
                    "day": spec.day,
                    "filename": spec.filename,
                    "sha256": sha,
                    "raw_listens": raw_listens,
                    "mbid_plays": int(agg_stats[1]),
                    "pairs": int(agg_stats[0]),
                    "users": int(agg_stats[2]),
                    "artists": int(agg_stats[3]),
                    "columns": cols,
                }
            )

        # Build deduplicated recording_mbid -> artist_mbid table
        rec_all = cfg.parquet_dir / "recording_to_artist.parquet"
        con = _duckdb_connect(cfg)
        con.execute(
            f"""
            COPY (
                SELECT recording_mbid, any_value(artist_mbid) AS artist_mbid
                FROM read_parquet('{rec_map_dir}/*.parquet')
                GROUP BY recording_mbid
            ) TO '{rec_all}' (FORMAT PARQUET, COMPRESSION ZSTD)
            """
        )
        rec_cnt = int(con.execute(f"SELECT COUNT(*) FROM read_parquet('{rec_all}')").fetchone()[0])

        # Build deduplicated user_name -> user_id table if available
        user_files = list(user_map_dir.glob("*.parquet"))
        user_cnt = 0
        if user_files:
            usr_all = cfg.parquet_dir / "user_name_to_id.parquet"
            con.execute(
                f"""
                COPY (
                    SELECT user_name, any_value(user_id) AS user_id
                    FROM read_parquet('{user_map_dir}/*.parquet')
                    GROUP BY user_name
                ) TO '{usr_all}' (FORMAT PARQUET, COMPRESSION ZSTD)
                """
            )
            user_cnt = int(con.execute(f"SELECT COUNT(*) FROM read_parquet('{usr_all}')").fetchone()[0])

        totals = con.execute(
            f"""
            SELECT
                SUM(play_count) AS total_mbid_plays,
                COUNT(DISTINCT user_id) AS total_users,
                COUNT(DISTINCT artist_mbid) AS total_artists
            FROM read_parquet('{cfg.daily_dir}/*.parquet')
            """
        ).fetchone()
        con.close()

        mon.stats.extra = {
            "days_ingested": len(day_summaries),
            "total_mbid_plays": int(totals[0]),
            "unique_users": int(totals[1]),
            "unique_mbid_artists": int(totals[2]),
            "recording_to_artist_rows": rec_cnt,
            "user_name_to_id_rows": user_cnt,
            "daily_dumps": day_summaries,
        }
    append_telemetry(cfg.telemetry_path, mon.stats)
    print(
        f"[spark total] days={len(day_summaries)}, mbid_plays={totals[0]:,}, "
        f"users={totals[1]:,}, artists={totals[2]:,}, rec_map={rec_cnt:,}",
        flush=True,
    )
    return mon.stats.to_dict()


def ingest_feedback(cfg: BuildConfig) -> dict[str, Any]:
    """Stream ListenBrainz feedback dump and join recording_mbid feedback to artist_mbid."""
    out_parquet = cfg.parquet_dir / "feedback_artist.parquet"
    if out_parquet.exists():
        con = _duckdb_connect(cfg)
        cnt = int(con.execute(f"SELECT COUNT(*) FROM read_parquet('{out_parquet}')").fetchone()[0])
        con.close()
        print(f"[feedback] Reusing {out_parquet} ({cnt:,} rows)", flush=True)
        return {"rows": cnt, "reused": True}

    with StageMonitor("ingest_feedback", cfg.work_dir) as mon:
        raw_path = cfg.raw_dir / "feedback.tar.zst"
        if not raw_path.exists():
            download_file(LB_FEEDBACK_URL, raw_path, sha256_url=LB_FEEDBACK_SHA256_URL)

        # Stream tar.zst via system zstd + tarfile pipe into a compact temp TSV, then join in DuckDB (low RAM!)
        proc = subprocess.Popen(
            ["zstd", "-dc", str(raw_path)],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        assert proc.stdout is not None

        raw_fb_tsv = cfg.work_dir / "feedback_raw.tsv"
        total_records = 0
        kept_mbid_records = 0

        with open(raw_fb_tsv, "w", newline="", encoding="utf-8") as out_f:
            w = csv.writer(out_f, delimiter="\t", quoting=csv.QUOTE_ALL)
            w.writerow(["user_name", "recording_mbid", "sign"])
            with tarfile.open(fileobj=proc.stdout, mode="r|") as tf:
                for member in tf:
                    if not member.isfile() or not member.name.endswith("data.json"):
                        continue
                    src = tf.extractfile(member)
                    if src is None:
                        continue
                    for raw_line in src:
                        if not raw_line:
                            continue
                        try:
                            obj = json.loads(raw_line)
                        except Exception:
                            continue
                        total_records += 1
                        rmbid = obj.get("recording_mbid")
                        if not rmbid or rmbid == "None" or len(str(rmbid)) != 36:
                            continue
                        fb = obj.get("feedback")
                        if fb in (1, "love", "like"):
                            sign = 1
                        elif fb in (-1, "dislike", "hate", "bad_recommendation"):
                            sign = -1
                        else:
                            continue
                        uname = (obj.get("user_name") or "").replace("\t", " ").replace("\n", " ")
                        w.writerow([uname, str(rmbid).lower(), sign])
                        kept_mbid_records += 1
        proc.wait()

        rec_map_path = cfg.parquet_dir / "recording_to_artist.parquet"
        usr_map_path = cfg.parquet_dir / "user_name_to_id.parquet"
        con = _duckdb_connect(cfg)
        con.execute(
            f"""
            COPY (
                SELECT
                    r.artist_mbid,
                    CAST(SUM(CASE WHEN f.sign = 1 THEN 1 ELSE 0 END) AS INTEGER) AS pos_feedback,
                    CAST(SUM(CASE WHEN f.sign = -1 THEN 1 ELSE 0 END) AS INTEGER) AS neg_feedback
                FROM read_csv('{raw_fb_tsv}', delim='\t', header=true, quote='"', escape='"',
                              columns={{'user_name': 'VARCHAR', 'recording_mbid': 'VARCHAR', 'sign': 'TINYINT'}}) f
                JOIN read_parquet('{rec_map_path}') r ON f.recording_mbid = r.recording_mbid
                GROUP BY 1
            ) TO '{out_parquet}' (FORMAT PARQUET, COMPRESSION ZSTD)
            """
        )
        matched_summary = con.execute(
            f"SELECT COUNT(*), COALESCE(SUM(pos_feedback + neg_feedback), 0) FROM read_parquet('{out_parquet}')"
        ).fetchone()
        n_artists_fb = int(matched_summary[0])
        matched_rec_mbid = int(matched_summary[1])

        ua_out = cfg.parquet_dir / "feedback_user_artist_love.parquet"
        n_ua_pairs = 0
        if usr_map_path.exists():
            con.execute(
                f"""
                COPY (
                    SELECT
                        u.user_id,
                        r.artist_mbid,
                        CAST(COUNT(*) AS INTEGER) AS love_count
                    FROM read_csv('{raw_fb_tsv}', delim='\t', header=true, quote='"', escape='"',
                                  columns={{'user_name': 'VARCHAR', 'recording_mbid': 'VARCHAR', 'sign': 'TINYINT'}}) f
                    JOIN read_parquet('{rec_map_path}') r ON f.recording_mbid = r.recording_mbid
                    JOIN read_parquet('{usr_map_path}') u ON f.user_name = u.user_name
                    WHERE f.sign = 1
                    GROUP BY 1, 2
                ) TO '{ua_out}' (FORMAT PARQUET, COMPRESSION ZSTD)
                """
            )
            n_ua_pairs = int(con.execute(f"SELECT COUNT(*) FROM read_parquet('{ua_out}')").fetchone()[0])
        con.close()
        raw_fb_tsv.unlink(missing_ok=True)

        if cfg.cleanup_raw:
            raw_path.unlink(missing_ok=True)
            Path(str(raw_path) + ".sha256").unlink(missing_ok=True)

        mon.stats.extra = {
            "feedback_version": LB_FEEDBACK_VERSION,
            "total_feedback_records_scanned": total_records,
            "recording_mbid_feedback_records": kept_mbid_records,
            "matched_recording_mbid_records": matched_rec_mbid,
            "artists_with_feedback": n_artists_fb,
            "user_artist_love_pairs": n_ua_pairs,
        }
    append_telemetry(cfg.telemetry_path, mon.stats)
    print(
        f"[feedback] Scanned {total_records:,} records ({kept_mbid_records:,} with recording_mbid) -> "
        f"matched {matched_rec_mbid:,} ({n_artists_fb:,} artists, {n_ua_pairs:,} user-artist loves)",
        flush=True,
    )
    return mon.stats.to_dict()


def run_ingest(cfg: BuildConfig) -> dict[str, Any]:
    """Run all streaming ETL steps in storage-safe order."""
    cfg.work_dir.mkdir(parents=True, exist_ok=True)
    cfg.raw_dir.mkdir(parents=True, exist_ok=True)
    cfg.parquet_dir.mkdir(parents=True, exist_ok=True)
    cfg.results_dir.mkdir(parents=True, exist_ok=True)

    res: dict[str, Any] = {}
    res["areas"] = ingest_mb_areas(cfg)
    res["artists"] = ingest_mb_artists(cfg)
    res["spark"] = ingest_spark_incrementals(cfg)
    res["feedback"] = ingest_feedback(cfg)

    prov_path = cfg.results_dir / "dataset_provenance.json"
    prov = {
        "musicbrainz_json_dump": MB_JSON_DUMP_VERSION,
        "listenbrainz_feedback_dump": LB_FEEDBACK_VERSION,
        "spark_incremental_days": [d.day for d in cfg.selected_spark_dumps],
        "spark_incremental_files": [d.filename for d in cfg.selected_spark_dumps],
        "ingest_summary": res,
    }
    prov_path.write_text(json.dumps(prov, indent=2) + "\n")
    return prov
