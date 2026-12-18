#!/usr/bin/env python3
"""Scores the playlist benchmark (testLivePlaylistBenchmark's playlist-bench.json).

Usage: python3 evaluate_playlists.py playlist-bench.json

Gates: every playlist yields 5 visible cards; at least 4 distinct artists among them; at most one
card by an artist already in the playlist; eclectic playlists show at least 2 vibes; no error.
Relevance still needs a listener: read the printed cards.
"""
import json, statistics, sys

rows = json.load(open(sys.argv[1]))["results"]
failures = 0
for r in rows:
    visible = r["visible"]
    artists = [v["artist"] for v in visible]
    own = {a.lower() for a in r["playlist_artists"]}
    repeats = sum(1 for a in artists if a.lower() in own)
    checks = {
        "5 cards": len(visible) == 5,
        ">=4 artists": len(set(artists)) >= 4,
        "<=1 known artist": repeats <= 1,
        "no error": not r.get("error"),
    }
    if not r["playlist"].startswith("coherent"):
        checks[">=2 vibes"] = len(r["vibes"]) >= 2
    failed = [name for name, ok in checks.items() if not ok]
    failures += bool(failed)
    print(f"{r['playlist']:<30} {r['ms']:>6} ms  vibes={len(r['vibes'])}  {'PASS' if not failed else 'FAIL ' + ', '.join(failed)}")
    for v in r["vibes"]:
        print(f"     vibe {v['share']:.2f}: {', '.join(v['anchors'])}")
    print("     cards:", "; ".join(f"{v['artist']} - {v['title']}" for v in visible))
times = [r["ms"] for r in rows]
print(f"\n{len(rows) - failures}/{len(rows)} playlists pass; latency median {statistics.median(times):.0f} ms, max {max(times)} ms (cold, includes resolving 7 songs on YouTube)")
sys.exit(1 if failures else 0)
