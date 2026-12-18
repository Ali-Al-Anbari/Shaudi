#!/usr/bin/env python3
"""Scores a live engine run (the JSON attached by RecommendationLiveBenchmarkTests) against
the Phase 1 acceptance gates, and optionally against a baseline.json from baseline.py.

    python3 evaluate.py --engine rec-bench.json [--baseline baseline.json]

Metrics that need a human (relevance, "does this feel right") or days of real use
(7-day repetition) are reported as not machine-verifiable rather than guessed.
"""
import argparse, json, math, statistics, unicodedata
from collections import Counter, defaultdict


def norm(s):
    s = "".join(c for c in unicodedata.normalize("NFKD", s or "") if not unicodedata.combining(c)).lower()
    return " ".join("".join(c if c.isalnum() else " " for c in s).split())


def p90(values):
    values = sorted(values)
    return values[min(len(values) - 1, math.ceil(0.9 * len(values)) - 1)] if values else float("nan")


def artist_violations(tracks, window=6):
    keys = [norm(t["artist"]) for t in tracks]
    back_to_back = sum(1 for a, b in zip(keys, keys[1:]) if a == b)
    in_window = sum(1 for i in range(len(keys)) if keys[i] in keys[max(0, i - window + 1):i])
    return back_to_back, in_window


def cohort_rows(results, count):
    groups = defaultdict(list)
    for r in results:
        groups[r["cohort"]].append(r)
    return groups


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--engine", required=True)
    ap.add_argument("--baseline")
    args = ap.parse_args()
    eng = json.load(open(args.engine))
    rows = eng["results"]
    base = {(r["artist"], r["title"]): r for r in json.load(open(args.baseline))["results"]} if args.baseline else {}

    n = len(rows)
    ge10 = [len(r["tracks"]) >= 10 for r in rows]
    hard = [r for r in rows if r["cohort"] in ("arabic_mena", "recent_2024_2026")]
    hard_ge10 = sum(len(r["tracks"]) >= 10 for r in hard)
    lat = [r["engine_ms"] for r in rows]
    pipe = [r["pipeline_ms"] for r in rows]
    playable = sum(len(r.get("playable_top", [])) >= 3 for r in rows)
    b2b = sum(artist_violations(r["tracks"])[0] for r in rows)
    win = sum(artist_violations(r["tracks"])[1] for r in rows)

    print(f"Engine run: {eng.get('generated')}  wall {eng.get('wall_seconds')} s  seeds {n}\n")
    print(f"{'cohort':<20}{'n':>3}{'>=10':>6}{'avg':>6}{'uniq art':>9}{'ms avg':>8}{'ms p90':>8}{'playable>=3':>12}" + (f"{'base >=10':>10}{'base ms':>9}" if base else ""))
    for cohort, group in sorted(cohort_rows(rows, n).items()):
        line = (f"{cohort:<20}{len(group):>3}{sum(len(r['tracks']) >= 10 for r in group):>6}"
                f"{statistics.mean(len(r['tracks']) for r in group):>6.1f}"
                f"{statistics.mean(len({norm(t['artist']) for t in r['tracks']}) for r in group):>9.1f}"
                f"{statistics.mean(r['engine_ms'] for r in group):>8.0f}{p90([r['engine_ms'] for r in group]):>8.0f}"
                f"{sum(len(r.get('playable_top', [])) >= 3 for r in group):>12}")
        if base:
            b = [base[(r["artist"], r["title"])] for r in group if (r["artist"], r["title"]) in base]
            line += f"{sum(len(x['tracks']) >= 10 for x in b):>10}{statistics.mean(x['latency_ms'] for x in b):>9.0f}"
        print(line)

    if base:
        overlaps = []
        for r in rows:
            b = base.get((r["artist"], r["title"]))
            if b and len(b["tracks"]) >= 10 and len(r["tracks"]) >= 10:
                e = {(norm(t["artist"]), norm(t["title"])) for t in r["tracks"][:20]}
                o = {(norm(t["artist"]), norm(t["title"])) for t in b["tracks"][:50]}
                overlaps.append(len(e & o) / 20)
        if overlaps:
            print(f"\nAgreement with baseline neighbours where both exist: mean {statistics.mean(overlaps):.2f} of the engine's top 20 (n={len(overlaps)})")

    countries = Counter(t.get("country") for r in rows if r["cohort"] in ("arabic_mena", "international") for t in r["tracks"] if t.get("country"))
    print("\nInternational coverage, countries seen in non-Western cohorts:", dict(countries.most_common(8)))
    channels = Counter(c for r in rows for t in r["tracks"] for c in t.get("channels", []))
    print("Channel contribution (tracks carrying each channel):", dict(channels.most_common()))

    gates = [
        ("seeds returning >= 10 candidates >= 90%", f"{sum(ge10)}/{n}", sum(ge10) / n >= 0.9),
        ("Arabic + 2024-26 seeds >= 10 candidates >= 83%", f"{hard_ge10}/{len(hard)}", hard and hard_ge10 / len(hard) >= 0.83),
        ("engine latency p90 < 2.0 s (cold, phone, Wi-Fi)", f"{p90(lat) / 1000:.2f} s", p90(lat) < 2000),
        ("Last.fm requests == 0", str(eng.get("last_fm_calls")), eng.get("last_fm_calls") == 0),
        ("back-to-back same artist == 0", str(b2b), b2b == 0),
        ("same artist more than once per 6-song window == 0", str(win), win == 0),
        ("seeds with >= 3 playable results (full pipeline)", f"{playable}/{n}", playable / n >= 0.9),
    ]
    print("\nGate                                                   result      pass")
    for name, value, ok in gates:
        print(f"{name:<55}{value:>9}   {'PASS' if ok else 'FAIL'}")
    print(f"\nPipeline (engine + YouTube resolution of 3 songs) avg {statistics.mean(pipe):.0f} ms, p90 {p90(pipe):.0f} ms")
    print("Not machine-verifiable here: relevance to a listener's taste (needs blind listening), 7-day repetition (needs days of real use),")
    print("and negative-skip hygiene / skip recovery (covered by RecommendationRedesignGateTests).")


if __name__ == "__main__":
    main()
