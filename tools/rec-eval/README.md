# Radio recommendation evaluation

Offline-friendly harness for judging Radio candidate quality against the pre-redesign
baseline (commit `1eca1da`). It exists so every later change to Radio is measured on the
same 30 seeds instead of by feel.

| File | Purpose |
| --- | --- |
| `seeds.json` | 30 seeds in 5 cohorts (mainstream Western, Arabic/MENA incl. native script, international, 2024-26 releases, niche) and 5 multi-vibe playlists. |
| `baseline.py` | Re-measures the `1eca1da` candidate chain live, for a same-day baseline. `--shaudi-backup <csv>` adds seeds from a local Shaudi Backup CSV; nothing is uploaded. |
| `baseline-1eca1da-reference.json` | The original 2025 measurement of that baseline (10 of 30 seeds returned 3 or more candidates). |
| `evaluate.py` | Scores an engine run against the Phase 1 acceptance gates and the baseline. |

## Run

```sh
# 1. Engine run on a physical iPhone. The test only runs when the variable is set, uses
#    throwaway caches and an isolated feedback store, and attaches rec-bench.json.
TEST_RUNNER_SHAUDI_LIVE_BENCH=1 xcodebuild test -project Shaudi.xcodeproj -scheme Shaudi \
  -destination 'platform=iOS,id=<device id>' -only-testing:ShaudiTests/RecommendationLiveBenchmarkTests \
  -resultBundlePath bench.xcresult
xcrun xcresulttool export attachments --path bench.xcresult --output-path bench-attachments

# 2. Baseline and scoring
python3 baseline.py --out baseline.json
python3 evaluate.py --engine bench-attachments/<rec-bench attachment>.json --baseline baseline.json
```

Do not run the full `ShaudiTests` suite on a phone that holds real data: some existing
tests clear the shared feedback store and the banner image. Use the live benchmark test
alone, or run the suite from a scratch copy whose feedback store points at a throwaway key.

## Gates (Phase 1)

At least 27 of 30 seeds return 10 or more candidates; at least 5 of 6 Arabic and 5 of 6
2024-26 seeds do; engine p90 under 2 s; zero Last.fm requests; no artist back to back and
none twice within six songs; at least 90% of seeds yield 3 playable videos. Relevance to a
listener's taste and 7-day repetition cannot be machine-checked in one run: judge the first
by blind listening and the second from real use.

## Playlists and genres (Phase 2)

`testLivePlaylistBenchmark` builds nine playlists (five eclectic, three coherent, one with
repeated artists) in an in-memory store, runs the real playlist pipeline on the shared
engine, resolves the cards on YouTube and attaches `playlist-bench.json`.
`SHAUDI_LIVE_BENCH_PLAYLISTS_ONLY="4,8"` limits it to those playlists.

```sh
python3 evaluate_playlists.py playlist-bench.json
```

Gates: every playlist shows 5 cards, from at least 4 artists, at most one by an artist
already in the playlist, and eclectic playlists are split into at least 2 vibes. Whether the
cards suit the playlist is for a listener to judge; the script prints them with the vibes
found.

`testLiveGenreEnrichment` looks up genres for 24 songs through ListenBrainz and MusicBrainz
and requires at least 80% to get one (`genre-bench.json` lists them).

## On-device model (Phase 3.2)

`RecommendationHybridBenchmarkTests` needs the real bundle on the phone. Copy the
`manifest.json` and archive from `repackage_xz.py` into the app container (the test installs them into a temporary
folder, so the app's own model and taste profile are not touched):

```sh
for f in manifest.json shaudi-rec-bundle-v1-1.0.0.tar.xz; do
  xcrun devicectl device copy to --device <device id> --source dist/release/$f \
    --destination Documents/qa-bundle/$f --domain-type appDataContainer --domain-identifier Ali.Shaudi
done
TEST_RUNNER_SHAUDI_LIVE_BENCH=1 xcodebuild test -scheme Shaudi -destination 'id=<device id>' \
  -only-testing:ShaudiTests/RecommendationHybridBenchmarkTests -resultBundlePath hybrid.xcresult
xcrun xcresulttool export attachments --path hybrid.xcresult --output-path hybrid-attachments
python3 -I compare_hybrid.py hybrid-attachments/<hybrid-bench>.json --blind blind.md --key blind-key.json
```

* `testModelPerformanceOnDevice`: install time, open time, catalog lookups, the 150,000-artist scan,
  fold-in, taste rebuild, an end-to-end hybrid pass, main-thread stalls, memory, CPU and thermal state.
* `testHybridAgainstPhase2OnLivePools`: ranks each of the 30 seeds with the model off, seed-only (the
  playlist configuration) and personal (Radio, with an invented listener) from one cached live pool.

Measure speed with an optimised build. The Debug test configuration is 10-400x slower for this code.
`compare_hybrid.py` reports list differences and safety gates; only blind listening can say which is better.
