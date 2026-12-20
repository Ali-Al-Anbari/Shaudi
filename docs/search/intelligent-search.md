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
