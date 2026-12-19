#!/usr/bin/env python3
"""Compares the hybrid engine with the Phase 2 engine on the same live pools.

Input is the `hybrid-bench.json` attached by
`RecommendationHybridBenchmarkTests/testHybridAgainstPhase2OnLivePools`. Every seed is ranked three
ways from one cached pool: `phase2` (model off), `hybrid_seed_only` (the playlist configuration)
and `hybrid_personal` (the Radio configuration, with an invented listener).

The metrics here describe how the lists differ and whether they stay safe (size, back-to-back
artists, latency). They cannot say which list is better: the model-space cosines are the quantity
the hybrid optimises, so a rise there is expected and proves nothing about taste. Use `--blind`
to write a shuffled A/B sheet and judge by listening.

  python3 -I compare_hybrid.py hybrid-bench.json [--blind sheet.md --key key.json --top 10]
"""
import argparse
import json
import random
import statistics
from collections import defaultdict

VARIANTS = ("phase2", "hybrid_seed_only", "hybrid_personal")


def artist_of(item: str) -> str:
    return item.split(" - ", 1)[0]


def back_to_back(items) -> int:
    artists = [artist_of(i).casefold() for i in items]
    return sum(1 for a, b in zip(artists, artists[1:]) if a == b)


def repeats_within(items, window=6) -> int:
    artists = [artist_of(i).casefold() for i in items]
    return sum(1 for i, a in enumerate(artists) if a in artists[max(0, i - window + 1):i])


def mean(values):
    values = [v for v in values if v is not None]
    return statistics.fmean(values) if values else float("nan")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("bench")
    parser.add_argument("--blind")
    parser.add_argument("--key")
    parser.add_argument("--top", type=int, default=10)
    parser.add_argument("--variant", default="hybrid_personal", choices=VARIANTS[1:])
    args = parser.parse_args()

    data = json.load(open(args.bench))
    rows = data["results"]
    print(f"{len(rows)} seeds, device thermal state {data.get('thermal', '?')}\n")

    fields = [
        ("ms", "latency ms (pool already cached)", False), ("count", "candidates returned", False),
        ("unique_artists_top20", "unique artists in top 20", False), ("new_artists_vs_phase2", "artists not in Phase 2 top 20", False),
        ("catalog_coverage", "top-20 artists known to the catalog", True),
        ("mean_seed_cosine", "mean cosine to the seed (model space)", True), ("mean_persona_cosine", "mean cosine to the invented listener", True),
        ("mean_pairwise_distance", "mean pairwise distance in the list (diversity)", True),
    ]
    print(f"{'metric':52s}" + "".join(f"{v:>20s}" for v in VARIANTS))
    for key, label, fractional in fields:
        cells = []
        for variant in VARIANTS:
            value = mean(r[variant].get(key) for r in rows if variant in r)
            cells.append(f"{value:20.3f}" if fractional else f"{value:20.1f}")
        print(f"{label:52s}" + "".join(cells))

    print("\nSafety checks")
    for variant in VARIANTS:
        lists = [r[variant]["list"] for r in rows]
        print(f"  {variant:18s} >=10 candidates: {sum(len(l) >= 10 for l in lists)}/{len(lists)}   "
              f"back-to-back artists: {sum(back_to_back(l) for l in lists)}   "
              f"repeat within 6: {sum(repeats_within(l) for l in lists)}   "
              f"errors: {sum('error' in r[variant] for r in rows)}")
    latencies = sorted(r["hybrid_personal"]["ms"] for r in rows)
    base = sorted(r["phase2"]["ms"] for r in rows)
    p90 = lambda v: v[int(0.9 * (len(v) - 1))]
    cold = sorted(r.get("cold_pool_ms", 0) for r in rows)
    print(f"  cached-pool latency p90: phase2 {p90(base)} ms, hybrid {p90(latencies)} ms; "
          f"hybrid model work median {statistics.median(r['hybrid_seed_only'].get('model_ms', 0) for r in rows):.0f} ms "
          f"(first call for a seed), cold pool build p90 {p90(cold)} ms")

    print("\nPer cohort: top-10 overlap with Phase 2, and seeds the catalog does not know")
    by_cohort = defaultdict(list)
    for r in rows:
        by_cohort[r["cohort"]].append(r)
    for cohort, group in by_cohort.items():
        overlap = mean(g.get("top10_overlap_phase2_vs_personal") for g in group)
        unknown = sum(not g["seed_in_catalog"] for g in group)
        print(f"  {cohort:20s} overlap {overlap:4.1f}/10   seeds not in catalog {unknown}/{len(group)}")

    if args.blind:
        rng = random.Random(20260101)
        sheet = ["# Blind comparison\n", "For each seed, list A and list B are the Phase 2 and hybrid rankings in random order. "
                 "Mark which one you would rather hear after that song. `key` reveals the order.\n"]
        key = {}
        for index, r in enumerate(rows, 1):
            first, second = r["phase2"]["list"][:args.top], r[args.variant]["list"][:args.top]
            swap = rng.random() < 0.5
            a, b = (second, first) if swap else (first, second)
            key[index] = {"seed": f"{r['artist']} - {r['title']}", "A": args.variant if swap else "phase2", "B": "phase2" if swap else args.variant}
            sheet.append(f"\n## {index}. {r['artist']} - {r['title']}  ({r['cohort']})\n")
            sheet.append("| # | A | B |\n|---|---|---|")
            for i in range(args.top):
                sheet.append(f"| {i + 1} | {a[i] if i < len(a) else ''} | {b[i] if i < len(b) else ''} |")
        open(args.blind, "w").write("\n".join(sheet) + "\n")
        if args.key:
            json.dump(key, open(args.key, "w"), indent=1)
        print(f"\nWrote {args.blind}" + (f" and {args.key}" if args.key else ""))


if __name__ == "__main__":
    main()
