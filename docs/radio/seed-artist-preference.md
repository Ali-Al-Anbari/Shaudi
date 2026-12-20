# Seed Artist Preference and Show Filtered Videos

## Seed Artist Preference (`RadioTuning.seedArtistPreference`, 0...1, default 0.5)
- Independent of presets (presets never change it, `matchesPreset` ignores it). Old saved settings decode as 0.5.
- Applied after ranking in `RecommendationService.rankedCandidates` via `RadioSeedArtistPreference.apply`, on every
  seed artist of the station (multi-seed too), not only the song an epoch is anchored on.
- 0.5 untouched. Below: seed artists' scores shrink; at <= 0.02 they are removed (never if that leaves nothing).
  Above 0.55: Deezer top songs of up to 3 seed artists (rotating) are added. One `artist/top` request each, remembered in
  `RecommendationChannelCache` (`seedtop|artist`), so slider changes cost no further requests. Boost is +0.7 * lean.
- Radio's no-back-to-back rule is kept (`spaced`): runs of 1, or 2 above 0.85. Service cap of 2 per artist per batch
  (batch = 3 songs) therefore allows at most 2 of 3 at the top, and the reservoir follows the spaced order.
- Settings changes replan through `updateRadioTuning` (700 ms debounce, waits while audio is critical, keeps the playing
  song, the prepared-next song and every manual queue entry).

## Exclusive ends (revision)
- 100% (>= 0.995): only the station's artists, every seed artist (up to 12; one remembered Deezer `artist/top` list of up to
  100 songs each), no per-artist cap, no spacing, no fallback. Seed songs themselves are allowed. If they run out the batch
  reports `seedArtistsExhausted`, `PlaybackManager.radioSeedArtistsExhausted` turns on and the station page shows a note under the slider.
- 0% (<= 0.005): seed artists are removed even if nothing else is left. 50% is unchanged; 1-99% keep the spaced, capped progression.
- Station exclusions and manual queue entries are untouched (same replan path).
- Device check for Gemini: at 100% every upcoming song is by a seed artist (multi-seed: all of them appear); once exhausted
  the note appears and no other artist plays.

## Show Filtered Videos
`FilteredVideosControl` (RadioView.swift), used by Search, the Radio tab and the station Add/Replace sheet. Filtered results come from
the one request already made (`SearchRelevanceFilter`); toggling never searches again. Rejected results are never restored
automatically; an empty ranked list shows "Nothing close was found." plus the control.

## Validated on Simulator
Unit tests: `RadioSeedArtistPreferenceTests` (range, zero, spacing, persistence, multi-seed), existing Radio tests, `SearchRelevanceTests`.

## Verified on physical device
iPhone 14 Pro Max (cellular, Low Power Mode on), verified via `RadioDeviceVerificationTests` (`SHAUDI_RADIO_DEVICE_CHECKS=1`) and `BackgroundResourceOptimizationTests`:
1. Single-seed 50% -> 100% live drag (`0.65 -> 0.80 -> 0.90 -> 1.0`): single debounced replan, playing song never stuttered (`0/99` non-playing samples, `0` AVPlayer stalls), prepared-next and manually queued song stayed intact, and all replaced upcoming songs were by the seed artist.
2. 100% -> 0%: zero seed-artist songs in replaced upcoming entries; prepared-next and manual queue preserved.
3. Multi-seed station (Radiohead + Daft Punk) at 100%: both seed artists appeared (`recCount=3`, `reservoir=50`) with zero unrelated artists; when exhausted at 100%, `radioSeedArtistsExhausted` turned on and zero unrelated artists were queued.
4. Dragging and audio-critical protection: rapid slider steps triggered only one replan, cached `seedtop|artist` prevented repeated Deezer `artist/top` requests, and a `.seeking` audio-critical lease deferred replanning until playback settled. Also changed `seedArtistTracks` to gate on `allowsMicroRefresh` (matching `replanRadioUpcoming`) so explicit Seed Artist Preference works in Low Power Mode instead of falsely exhausting.
5. Radio search (`Kendrick Lamar Not Like Us`): returned 8 ranked + 1 filtered (`Clean / edited`) collapsed by default (`showsFiltered = false`), revealing without another search.
