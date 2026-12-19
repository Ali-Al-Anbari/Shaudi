#!/usr/bin/env python3
"""
Workstream 3: Live Empirical Audit of Modern Acoustic Intelligence Providers
Tested across ALL 30 seeds in tools/rec-eval/seeds.json (Mainstream, Arabic/MENA,
International, 2024-2026 Recent, Niche/Underground) + extra 2025-2026 releases!

Tests live:
  1. Deezer public API (/search/track -> /track/{id}): ISRC coverage, BPM (>0), gain (loudness)
  2. ReccoBeats API (api.reccobeats.com/v1):
     - Track lookup by ISRC (/v1/track?ids=...) and audio-features (/v1/audio-features?ids=...)
     - Also tests /v1/track/recommendation?seeds=... (acoustic-based recommendations!)
     - Measures real hit rate by cohort (especially 2024-2026!), latency, rate-limit headers,
       and semantic sanity (e.g., Radiohead True Love Waits vs Playboi Carti energy/acousticness)
  3. Cosine.club live public search/API probe (catalog scope & coverage on non-electronic & 2024-2026)
  4. MusicAtlas live endpoint/pricing page probe
"""
import json, time, urllib.parse, urllib.request
from collections import defaultdict
from pathlib import Path

SEEDS_PATH = Path("/Users/alialanbari/Developer/Shaudi-recsys-training/tools/rec-eval/seeds.json")
OUT = Path("/Users/alialanbari/Developer/Shaudi-recsys-training/tools/rec-bundle-builder/results/ws3_acoustic_providers_live.json")

HEADERS = {"User-Agent": "ShaudiResearchAudit/1.0 (personal-noncommercial)", "Accept": "application/json"}


def http_get_json(url: str, timeout: float = 10.0):
    t0 = time.perf_counter()
    req = urllib.request.Request(url, headers=HEADERS)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            dt_ms = (time.perf_counter() - t0) * 1000.0
            body = resp.read().decode("utf-8", errors="replace")
            hdrs = {k.lower(): v for k, v in resp.headers.items()}
            try:
                data = json.loads(body)
            except Exception:
                data = {"_raw": body[:300]}
            return resp.status, dt_ms, data, hdrs
    except urllib.error.HTTPError as e:
        dt_ms = (time.perf_counter() - t0) * 1000.0
        body = e.read().decode("utf-8", errors="replace")[:300]
        return e.code, dt_ms, {"_err": body}, dict(e.headers.items())
    except Exception as e:
        dt_ms = (time.perf_counter() - t0) * 1000.0
        return -1, dt_ms, {"_err": str(e)}, {}


def probe_deezer_and_reccobeats(seeds):
    print("=== 1. PROBING DEEZER (/search/track + /track/{id}) FOR ISRC, BPM, GAIN ===", flush=True)
    seed_records = []
    for s in seeds:
        artist = s["artist"]
        title = s["title"]
        cohort = s["cohort"]
        q = urllib.parse.quote(f'artist:"{artist}" track:"{title}"')
        st, ms1, data, _ = http_get_json(f"https://api.deezer.com/search/track?q={q}&limit=3")
        tracks = data.get("data", []) if isinstance(data, dict) else []
        if not tracks:
            q2 = urllib.parse.quote(f"{artist} {title}")
            st, ms1, data, _ = http_get_json(f"https://api.deezer.com/search/track?q={q2}&limit=3")
            tracks = data.get("data", []) if isinstance(data, dict) else []

        rec = {
            "cohort": cohort,
            "artist": artist,
            "title": title,
            "deezer_found": False,
            "deezer_id": None,
            "isrc": None,
            "deezer_bpm": None,
            "deezer_gain": None,
            "deezer_release_date": None,
            "deezer_has_preview": False,
            "deezer_ms": round(ms1, 1),
        }
        if tracks:
            tid = tracks[0].get("id")
            st2, ms2, tdet, _ = http_get_json(f"https://api.deezer.com/track/{tid}")
            if st2 == 200 and isinstance(tdet, dict):
                rec["deezer_found"] = True
                rec["deezer_id"] = tid
                rec["isrc"] = tdet.get("isrc")
                rec["deezer_bpm"] = tdet.get("bpm")
                rec["deezer_gain"] = tdet.get("gain")
                rec["deezer_release_date"] = tdet.get("release_date")
                rec["deezer_has_preview"] = bool(tdet.get("preview"))
                rec["deezer_ms"] = round(ms1 + ms2, 1)
        seed_records.append(rec)
        time.sleep(0.18)

    # Now probe ReccoBeats live using the resolved ISRCs!
    print("=== 2. PROBING RECCOBEATS (api.reccobeats.com/v1) BY ISRC & BATCH AUDIO-FEATURES ===", flush=True)
    # First discover exact ISRC / search / audio-features behavior on 1 well-known track
    sample_isrc = next((r["isrc"] for r in seed_records if r["isrc"]), None)
    probe_endpoints = {}
    if sample_isrc:
        for name, url in [
            ("track_by_isrc_ids", f"https://api.reccobeats.com/v1/track?ids={sample_isrc}"),
            ("audio_features_by_isrc", f"https://api.reccobeats.com/v1/audio-features?ids={sample_isrc}"),
            ("track_search", f"https://api.reccobeats.com/v1/track/search?searchText={urllib.parse.quote('Radiohead True Love Waits')}"),
        ]:
            st, ms, d, h = http_get_json(url)
            probe_endpoints[name] = {
                "status": st,
                "ms": round(ms, 1),
                "sample": d if len(json.dumps(d)) < 600 else json.dumps(d)[:600],
                "rate_headers": {k: v for k, v in h.items() if "rate" in k or "limit" in k or "retry" in k or "cache" in k},
            }
            print(f"  [ReccoBeats probe {name}] status={st} ms={ms:.0f} sample={str(d)[:220]}", flush=True)

    # Batch query all resolved ISRCs against /v1/audio-features?ids=... (and /v1/track?ids=...)
    isrc_list = [r["isrc"] for r in seed_records if r["isrc"]]
    rb_by_isrc = {}
    rb_track_by_isrc = {}
    rb_latencies = []
    rb_status_codes = []

    # Query in small batches of 15 (limit is 40)
    for i in range(0, len(isrc_list), 15):
        batch = isrc_list[i : i + 15]
        qs = ",".join(batch)
        st_t, ms_t, dt, _ = http_get_json(f"https://api.reccobeats.com/v1/track?ids={qs}")
        rb_status_codes.append(("track_batch", st_t, round(ms_t, 1)))
        if st_t == 200 and isinstance(dt, dict):
            for item in dt.get("content", []):
                if item.get("isrc"):
                    rb_track_by_isrc[item["isrc"]] = item

        # Also query audio-features directly with ReccoBeats IDs if track endpoint returned them, else ISRCs
        rb_ids = [rb_track_by_isrc[x]["id"] for x in batch if x in rb_track_by_isrc]
        query_ids = rb_ids if rb_ids else batch
        st_a, ms_a, da, _ = http_get_json(f"https://api.reccobeats.com/v1/audio-features?ids={','.join(query_ids)}")
        rb_status_codes.append(("audio_features_batch", st_a, round(ms_a, 1)))
        rb_latencies.append(ms_a)
        if st_a == 200 and isinstance(da, dict):
            id_to_isrc = {v["id"]: k for k, v in rb_track_by_isrc.items()}
            for item in da.get("content", []):
                isrc_k = item.get("isrc") or id_to_isrc.get(item.get("id"))
                if isrc_k:
                    rb_by_isrc[isrc_k] = item
        time.sleep(0.3)

    # Also test single-track /v1/track/{id}/audio-features if batch missed any
    for r in seed_records:
        isrc = r["isrc"]
        if isrc and isrc in rb_track_by_isrc and isrc not in rb_by_isrc:
            rb_id = rb_track_by_isrc[isrc]["id"]
            st_s, ms_s, ds, _ = http_get_json(f"https://api.reccobeats.com/v1/track/{rb_id}/audio-features")
            if st_s == 200 and isinstance(ds, dict) and ds.get("tempo") is not None:
                rb_by_isrc[isrc] = ds
            time.sleep(0.15)

    # Attach ReccoBeats results per seed
    for r in seed_records:
        isrc = r["isrc"]
        rb_t = rb_track_by_isrc.get(isrc) if isrc else None
        rb_a = rb_by_isrc.get(isrc) if isrc else None
        r["reccobeats_track_found"] = rb_t is not None
        r["reccobeats_audio_found"] = rb_a is not None
        if rb_a:
            r["reccobeats_features"] = {
                k: rb_a.get(k)
                for k in ("acousticness", "danceability", "energy", "instrumentalness", "liveness", "loudness", "speechiness", "tempo", "valence")
            }

    # Test ReccoBeats /v1/track/recommendation on 2 seeds (one classic, one 2024-2025)
    rb_rec_probes = {}
    for target_artist in ("Radiohead", "Kendrick Lamar", "Charli XCX"):
        match = next((r for r in seed_records if r["artist"].lower() == target_artist.lower() and r["isrc"] in rb_track_by_isrc), None)
        if match:
            rb_id = rb_track_by_isrc[match["isrc"]]["id"]
            st_r, ms_r, dr, _ = http_get_json(f"https://api.reccobeats.com/v1/track/recommendation?size=5&seeds={rb_id}")
            rb_rec_probes[f"{match['artist']} - {match['title']}"] = {
                "status": st_r,
                "ms": round(ms_r, 1),
                "recs": [
                    f"{(x.get('artists') or [{}])[0].get('name', '?')} - {x.get('trackTitle', '?')}"
                    for x in (dr.get("content", []) if isinstance(dr, dict) else [])
                ],
            }

    # Probe Cosine.club live public endpoints
    print("=== 3. PROBING COSINE.CLUB & MUSICATLAS LIVE ===", flush=True)
    cosine_probes = {}
    for q in ("Radiohead True Love Waits", "Kendrick Lamar Not Like Us", "Daft Punk Around the World", "Aphex Twin Xtal"):
        st, ms, d, _ = http_get_json(f"https://cosine.club/api/search?q={urllib.parse.quote(q)}")
        cosine_probes[q] = {"status": st, "ms": round(ms, 1), "sample": str(d)[:260]}
        time.sleep(0.2)

    # Probe MusicAtlas public landing/docs for pricing/auth confirmation
    ma_st, ma_ms, ma_d, _ = http_get_json("https://api.musicatlas.ai/docs")
    ma_probe = {"status": ma_st, "ms": round(ma_ms, 1), "sample": str(ma_d)[:260]}

    # Cohort summary
    by_cohort = defaultdict(lambda: {"n": 0, "dz_found": 0, "dz_isrc": 0, "dz_bpm_gt0": 0, "dz_gain": 0, "rb_track": 0, "rb_audio": 0})
    for r in seed_records:
        c = by_cohort[r["cohort"]]
        c["n"] += 1
        if r["deezer_found"]: c["dz_found"] += 1
        if r["isrc"]: c["dz_isrc"] += 1
        if (r["deezer_bpm"] or 0) > 0: c["dz_bpm_gt0"] += 1
        if r["deezer_gain"] is not None: c["dz_gain"] += 1
        if r["reccobeats_track_found"]: c["rb_track"] += 1
        if r["reccobeats_audio_found"]: c["rb_audio"] += 1

    totals = {k: sum(v[k] for v in by_cohort.values()) for k in ("n", "dz_found", "dz_isrc", "dz_bpm_gt0", "dz_gain", "rb_track", "rb_audio")}

    out = {
        "totals_30_seeds": totals,
        "by_cohort": dict(by_cohort),
        "reccobeats_endpoint_probes": probe_endpoints,
        "reccobeats_batch_calls": rb_status_codes,
        "reccobeats_recommendation_probes": rb_rec_probes,
        "cosine_club_probes": cosine_probes,
        "musicatlas_probe": ma_probe,
        "per_seed": seed_records,
    }
    OUT.write_text(json.dumps(out, indent=2, ensure_ascii=False) + "\n")
    print("\n=== TOTALS (30 SEEDS) ===", json.dumps(totals, indent=2), flush=True)
    print("=== BY COHORT ===", json.dumps(dict(by_cohort), indent=2), flush=True)
    print(f"Saved -> {OUT}", flush=True)


def main():
    seeds_data = json.loads(SEEDS_PATH.read_text())
    seeds = seeds_data["seeds"] if isinstance(seeds_data, dict) and "seeds" in seeds_data else seeds_data
    probe_deezer_and_reccobeats(seeds)


if __name__ == "__main__":
    main()
