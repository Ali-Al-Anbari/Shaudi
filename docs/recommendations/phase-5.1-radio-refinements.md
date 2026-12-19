# Phase 5.1: Radio refinements

What changed on top of [Radio](phase-5-radio-experience.md). The Radio visual identity is unchanged; the additions reuse
Shaudi's own components (playlist artwork storage, crop editor, `PlaylistVibeClustering`, glass surfaces, script titles).

## What the listener gets

| Area | Behaviour |
|---|---|
| Stations | Rename (empty name restores the default), pin / unpin (pinned first, then most recently played), duplicate, delete. Context menu on a tile and a menu on the station page. |
| Artwork | Photo or animated GIF through the playlist cover flow (picker, crop, GIF kept as GIF), restore automatic artwork. Multi-seed stations without custom artwork get a collage of their songs. |
| Resume | Last song **and** the second it was left (saved every 4 s while playing and on pause, backgrounding and resign-active; ignored in the first 3 s and last 8 s of a song). |
| Several songs | A station has 1–12 seed songs. Add, replace, remove at any time, during playback included. Playlist → station via representative anchors. |
| Song menus | "Start a Radio" and "Add to Radio Station" in the menu of every song: Search, Library, Playlists, History, Queue, Now Playing, track detail. While a station plays: "Add to Station Seeds", "Never Play This Song Here", "Never Play This Artist Here" (Queue, Now Playing). "Why This Song?" in Queue and Now Playing. |
| Playback bar | The On Air card is gone. The original bar shows a signal mark + station name in the accent colour next to the artist; tapping it opens the station. The name truncates to 150 pt and the artist keeps a minimum width. |
| Refresh | "Refresh Upcoming Songs" re-chooses songs after the prepared-next one; manual queue entries and the prepared song are kept. |
| Closeness | Meaningful across its whole range (below). |

## How it works

* **Station model v2** (`RadioStation.swift`): `seeds`, `name`, `isPinned`, `artworkID`, `exclusions`, `position`. Old files
  load unchanged (legacy single-seed keys are decoded, and still written so an older build can read the file). On the first
  migration the v1 file is copied once to `stations.v1.backup.json`; an unreadable file is copied to
  `stations.unreadable.json` and never overwritten. Decoding is per station, so one damaged station cannot hide the rest.
* **Multi-seed mix** (`RadioSeedMix.swift`): per epoch at most 4 seeds are selected (the one playing first, then a rotation
  that prefers distinct artists), fetched with **at most 2 concurrent engine calls**, so requests are bounded whatever the
  seed count (12 seeds cost the same as 4). The per-seed pools are clustered with `PlaylistVibeClustering`; the result is
  interleaved by cluster instead of averaged, with a small bonus (0.25 per extra seed) for songs several seeds support. A
  seed that fails is tolerated; only all failing is an error.
* **Live edits**: seed and exclusion edits go to the running session (`updateRadioStation`). Excluded upcoming songs are
  removed, never the prepared-next or manual ones; a debounced replan follows. Replanning waits (up to 30 s) while
  `RecommendationPlaybackActivity.isAudioCritical`.
* **Exclusions** are per station (songs by identity, artists by lead-artist key) and never touch global feedback.
* **Why This Song?** reports only recorded evidence: which seeds support the song, which channels returned it, tags,
  country, steering. The footnote says that taste and sound are not itemised.

## Closeness fix

The old control saturated: above 0.5 the seed factor kept growing but candidates were already dominated by the seed's own
neighbourhood. Above the midpoint it now also tightens the semantic (tag / country / era) boost
(`semanticScale = 1 + 8·t`, `t = max(0, 2c−1)`) and removes the seed-artist penalty, so tags decide. Balanced is unchanged.

Live sweep on the phone, 30 seeds (mean pool 77 candidates, ranking ≈ 24 ms):

| closeness | semantic agreement | overlap with Balanced |
|---|---|---|
| 0.5 | 0.046 | 1.00 |
| 0.6 | 0.054 | 0.92 |
| 0.7 | 0.061 | 0.87 |
| 0.8 | 0.064 | 0.84 |
| 0.9 | 0.067 | 0.81 |
| 1.0 | 0.069 | 0.79 |

Monotone across the whole upper half (previously 0.9 and 1.0 were identical).

## Validation (Ali's iPhone 14 Pro Max, no Simulator)

* New unit tests (stations, migration, artwork/GIF persistence, seeds, exclusions, resume rules, closeness, mixing,
  explanations, player edits): all pass. Full suite from a scratch copy (throwaway feedback key, banner test skipped):
  726 run, 18 skipped (opt-in live tests), **1 failure**: `PlaylistArtworkStorageTests.testLargeSourceGIFIsDownsampledForTrackAndPlaylist`
  (1080 > 900), which fails identically on the previous commit.
* Live, 3-seed station, muted: starts in **2.9 s**, queue filled and next song prepared in **7.8 s**; adding a seed,
  excluding an artist, removing a seed and refreshing never changed the playing song, the prepared-next song, the first
  queued song, the listener's queued song or playback; resume landed on the same song at **19.219 s** (saved 19.219 s).
* Screenshots (`radio-screens/`) are in-process renders of the real views on the phone.

## Audit corrections (second pass)

A requirement-by-requirement audit of the first delivery found and fixed:

* **Two song lists had no Radio menu**: Top Tracks / Most Listened rows (Listening stats) and "Recently on this station".
* **GIF covers were decoded at 1,080 px** (the banner's size) instead of the 900 px cover size, which is why
  `PlaylistArtworkStorageTests.testLargeSourceGIFIsDownsampledForTrackAndPlaylist` failed. Covers and track covers now
  decode at 900 px; the banner keeps 1,080. The test passes.
* **"Why this song" could name the wrong song**: it used the epoch's *current* anchor, and claimed "your songs" for
  anchors that were songs Radio itself had played. The anchor is now recorded with each pick, and the wording is "close to
  *X*" / "fits several songs at once". Countries are named ("United Kingdom"), not coded, and worldwide/unknown regions
  are not mentioned.
* **The playback-bar station name measured 2.7 : 1** (12 pt text) in a muted accent. The mark and capsule keep the exact
  accent; the text is lifted toward white only as far as needed for 4.5 : 1. The chip's touch target is taller than its
  22 pt capsule and its type stops growing at the default size (the bar has a fixed height).
* **The station glow ignored custom artwork**: a purple GIF cover glowed olive from its song's art. The glow now comes
  from what is shown.
* **A failed write of `stations.json` was silent**; it now says so.
* **Live evidence of multi-direction mixing** (`testIncompatibleSeedsStayDistinctDirections`, real network, shipped
  model and graph): Fairuz, Amr Diab and Queen formed 3 directions; the first 12 songs were 5 / 4 / 4 from each seed
  (Western rock only from Queen's direction, Levantine and Egyptian pop from the others), none blended; songs several
  seeds support were placed first.

## Limitations

* The bar has a fixed 48 pt height, so at the largest accessibility text sizes the artist line and the chip's lower edge
  clip (the artist line did before this work).
* "Add to Radio Station" does not mark stations that already contain the song; choosing one says so instead.
* A playlist station keeps the anchors chosen when it was made; it does not follow later playlist edits.
* The phone cannot be tapped from the command line, so navigation (chip → station, menus, photo picker, GIF crop UI) is
  covered by renders, unit tests and code paths, not by a person tapping. The photo picker itself was not driven.
* Playlist radio uses the playlist's representative anchors; a playlist with no usable songs gets no station (the menu item says so).
* Station artwork collage uses seed artwork URLs (network on first view).
* Resume position is saved every 4 s, so a crash can lose up to that much.
* Excluding the artist of the prepared-next song waits until that song has played.
