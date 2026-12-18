#!/usr/bin/env python3
"""Re-measures Radio's pre-redesign candidate source (commit 1eca1da) on seeds.json.

1eca1da asked ListenBrainz Labs for the 9000-day dataset, resolved the recording through
Labs search and then MusicBrainz (refusing when more than one recording matched), and
returned the neighbours. This reproduces that chain, politely rate limited, so the engine
can be compared against a same-day baseline instead of a months-old one.

    python3 baseline.py --out baseline.json [--shaudi-backup "Shaudi Backup 2026-01-01.csv"]

--shaudi-backup reads a Shaudi Backup CSV locally and adds its first songs as extra seeds;
nothing from it is uploaded anywhere.
"""
import argparse, csv, json, re, time, unicodedata, urllib.parse, urllib.request
from collections import defaultdict
from pathlib import Path

UA = {"User-Agent": "ShaudiRecEval/1.0 (https://github.com/Ali-Al-Anbari/Shaudi/issues)", "Accept": "application/json"}
ALGO = "session_based_days_9000_session_300_contribution_5_threshold_15_limit_50_skip_30"
_last = defaultdict(float)


def get(url, host, gap):
    wait = gap - (time.monotonic() - _last[host])
    if wait > 0:
        time.sleep(wait)
    _last[host] = time.monotonic()
    try:
        with urllib.request.urlopen(urllib.request.Request(url, headers=UA), timeout=10) as r:
            return json.loads(r.read())
    except Exception:
        return None


def norm(s):
    s = "".join(c for c in unicodedata.normalize("NFKD", s or "") if not unicodedata.combining(c)).lower()
    return " ".join("".join(c if c.isalnum() else " " for c in s).split())


def lead(artist):
    return re.split(r"(?i)(?:\s+(?:feat\.?|ft\.?|featuring|x)\s+|\s*[,&]\s*)", artist)[0].strip()


def similar(mbid):
    q = urllib.parse.urlencode({"recording_mbids": mbid, "algorithm": ALGO})
    rows = get(f"https://labs.api.listenbrainz.org/similar-recordings/json?{q}", "lb", 0.55)
    return rows if isinstance(rows, list) else []


def run(artist, title):
    t0 = time.monotonic()
    rows = get("https://labs.api.listenbrainz.org/recording-search/json?" + urllib.parse.urlencode({"query": f"{artist} {title}"}), "lb", 0.55)
    mbids = []
    if isinstance(rows, list):
        hit = [r for r in rows if norm(r.get("recording_name")) == norm(title)]
        for r in [r for r in hit if norm(r.get("artist_credit_name")) == norm(artist)] + [r for r in hit if norm(lead(r.get("artist_credit_name", ""))) == norm(lead(artist))]:
            if r.get("recording_mbid") and r["recording_mbid"] not in mbids:
                mbids.append(r["recording_mbid"])
    for mbid in mbids[:3]:
        sim = similar(mbid)
        if sim:
            return finish(sim, t0)
    q = urllib.parse.urlencode({"query": f'recording:"{title}" AND artist:"{artist}"', "fmt": "json", "limit": "10"})
    mb = get(f"https://musicbrainz.org/ws/2/recording/?{q}", "mb", 1.05)
    ids = []
    for rec in (mb or {}).get("recordings", []):
        credit = [c for c in rec.get("artist-credit", []) if isinstance(c, dict) and c.get("artist")]
        if int(rec.get("score", 0)) >= 95 and not rec.get("video") and norm(rec.get("title")) == norm(title) and credit:
            names = [credit[0]["artist"].get("name", ""), credit[0].get("name", "")] + [a.get("name", "") for a in credit[0]["artist"].get("aliases") or []]
            if any(norm(n) == norm(artist) for n in names):
                ids.append(rec["id"])
    if len(ids) == 1 and ids[0] not in mbids:  # the "exactly one match" rule that blacks out popular songs
        sim = similar(ids[0])
        if sim:
            return finish(sim, t0)
    return finish([], t0)


def finish(rows, t0):
    seen, tracks = set(), []
    for r in rows:
        a, t = (r.get("artist_credit_name") or "").strip(), (r.get("recording_name") or "").strip()
        if a and t and (norm(a), norm(t)) not in seen:
            seen.add((norm(a), norm(t)))
            tracks.append({"artist": a, "title": t})
    return {"tracks": tracks, "latency_ms": round((time.monotonic() - t0) * 1000)}


def backup_seeds(path, limit=15):
    out, seen = [], set()
    with open(path, newline="", encoding="utf-8") as f:
        for row in csv.DictReader(f):
            a, s = (row.get("Artist") or "").strip(), (row.get("Song") or "").strip()
            if a and s and (norm(a), norm(s)) not in seen:
                seen.add((norm(a), norm(s)))
                out.append({"cohort": "user_backup", "artist": a, "title": s})
            if len(out) >= limit:
                break
    return out


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True)
    ap.add_argument("--seeds", default=str(Path(__file__).with_name("seeds.json")))
    ap.add_argument("--shaudi-backup")
    args = ap.parse_args()
    seeds = json.load(open(args.seeds))["seeds"]
    if args.shaudi_backup:
        seeds = backup_seeds(args.shaudi_backup) + seeds
    results = []
    for i, s in enumerate(seeds, 1):
        r = {**s, **run(s["artist"], s["title"])}
        results.append(r)
        print(f"[{i}/{len(seeds)}] {s['cohort']:<20} {s['artist']} - {s['title']}: {len(r['tracks'])} candidates, {r['latency_ms']} ms", flush=True)
    Path(args.out).write_text(json.dumps({"source": "1eca1da reproduction", "results": results}, indent=2, ensure_ascii=False))
