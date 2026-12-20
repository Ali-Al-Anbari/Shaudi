# Intelligent search

One engine (`IntelligentSearch.swift`) is shared by the universal Library search bar and the Collection filter; the online
searches use its typo-tolerant scoring only to order results they already fetched (`SearchRelevance.swift`).
No YouTube request is ever added, changed or repeated for a spelling.

- **Folding**: case, diacritics, punctuation, `&`/`and`, apostrophes, Arabic alef/yeh/heh/kaf variants, harakat, tatweel,
  Arabic-Indic digits, ligatures.
- **Tiers** (score out of 100): exact 100, same letters without spaces 96, prefix 95, word prefix 88, whole words 85,
  typo (1 edit from 4 letters, 2 from 8) up to 78, sound-alike key across Arabic/Latin 62, inside a word 60. Fuzzy and
  sound-alike run only when fewer than 6 strong hits exist and never on 1–2 letter queries.
- **Aliases**: `RecommendationBundle.aliases(forNames:)` reads the offline catalog's alias table once, only for artists in the
  library; the index is rebuilt with them. Nothing loads until the first search bar is focused.
- **Index**: built off the main thread, rebuilt only when the library's titles/artists/playlists/stations change.
- **Performance** (10,000 songs, optimized build): ~7–17 ms per query; index build ~330 ms (background). Debug builds are ~20× slower.
- **Limits**: transliteration is a sound-alike key, not a dictionary (Arabic names with ع/ا vowels can collide or miss when
  no alias exists); no Arabic root/stem matching; one script per word.

## Search-bar audit

| Bar | Behaviour |
|---|---|
| Library (universal, new) | shared engine, offline, grouped |
| Collection "Search title or artist" | shared engine (typos, aliases, Arabic/English), exact/prefix matches first |
| Search tab, Radio "Start a station", Radio add/replace sheet | online; one YouTube request; results ordered with typo credit; conservative spelling correction (below) |

Other text fields (playlist names, track editor, import URL) are not music search. The add-to-playlist flows have no search field.

## Online query correction (`QueryCorrection.swift`)

Local only: the installed catalog's ~1,600 best-known artists (≥500 listeners; one small query, cached per bundle) plus the
library's artists. A query is changed only when all hold: the words are not already a known name (library, any of 150,000
catalog artists, any alias); exactly one popular artist is one typo away (substitution, insertion, deletion, swap), same first
letter, and no other candidate is within 5× of its popularity; the query is not just an unfinished name ("radioh");
single words need 7+ letters; no quotes, links or Arabic. At most one span changes; the rest of the query is kept.
The corrected words replace the words of the same single request (and its "Search Deeper" page); a notice shows
"Showing results for X · Search instead for “y”", and tapping it makes one deliberate extra request.
Measured on the real catalog: "radiohed", "tame impla", "kendrik lamar", "coldplya", "taylor swfit", "dua lipaa",
"dracula tame impla" are corrected; "kamal haddad", "the weekend" (a real obscure catalog artist), "khalid", "radioh",
"hotline bling", "drake" are left alone. ~0.06 ms per query.
Not corrected: song titles (no local title list is large or reliable enough), misspellings of 2+ letters, short names.

## Known flaky tests (not caused by search)

`YouTubeRequestOptimizationTests.testBackgroundSpacingPacesBackgroundWithoutDelayingHighIntentTargets` and
`testPreResolutionBreakerPersistsRateLimitAcrossCrashAndRelaunch` wait with `settle()` = 25 `Task.yield()` calls, so they depend
on scheduler timing. They failed on this branch while the Mac's load average was 100–340 (concurrent builds), the breaker test
passed on rerun, and the spacing test passed on `main` under lighter load. No search code touches `PreResolutionScheduler`.
Not investigated further; a deterministic wait (await the fake backend) would fix them.
