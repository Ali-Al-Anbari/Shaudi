# Metadata normalization and Search filtering

## Normalization (`MusicMetadataNormalizer`)
Pure and local. Removes only fully promotional text (bracketed groups or tails after a separator made of nothing but
Official Video / Audio / Lyrics / HD / 4K and their English, Spanish, French, Italian, German, Russian, Arabic, Japanese, Chinese
and Korean equivalents, trailing hashtags, decoration). Splits "Artist - Title" only when the channel confirms the side (or the
channel is a label/lyrics uploader); never guesses when it cannot confirm. Keeps subtitles, parentheses, feat., remix, live,
acoustic, remaster, cover, quotes inside titles. ALL-CAPS is softened only for "ARTIST - TITLE" in capitals. f(f(x)) == f(x).

`Track` keeps `title` / `channelTitle` untouched (identity, artwork, recommendations read them) and stores
`normalizedTitle/Artist` plus the original each came from. A title edited afterwards no longer matches its source, so the edit
is shown and the clean-up skips it. `userArtistOverride` always wins. Every `Track.init` cleans, so Search, Radio, recommendations,
imports and manual adds are covered. Settings > Your Library > Clean Up Song Titles fills older rows (idempotent, batched, progress).
Search and Radio rows use `YouTubeSearchResult.cleanedTitle/cleanedArtist`, computed once at creation.

Known limits: a title the user edited before this feature existed cannot be told apart from a raw one; an artist written in another
script than the channel (Arabic title, Latin channel) is not split; stylised all-caps lone titles are left as they are.

## Search filter
Audit: `search.list` is requested with `part=snippet`, so results never had a duration and nothing checked one; long videos could
not be recognised. The old reveal control was rendered only at the very bottom of the results (below Show More / Search Deeper),
and only when the classifier had rejected something, so on most searches it did not exist.
Now `YouTubeMetadataClient.search` makes one batched `videos.list` (1 quota unit) per page to get durations; failure leaves
durations unknown, and unknown is never hidden. `SearchRelevanceFilter` hides > 600 s first (reason `.longVideo`).
`SearchViewModel.isFilteringEnabled` (default on, reset on every distinct search, never persisted) switches between the ranked list
and the raw results with no request; pagination uses the active list. One toggle sits between Add by URL and Import Playlist;
Radio search keeps its own reveal control.

## Consistency (verified in `MetadataConsistencyTests`)
Library rows, playlists, queue, listening-stats rows, mini-player, Now Playing and the lock screen all read `Track.displayTitle/Artist`
or a `PlayableTrack` built from them (`PlayableTrack(track:)`) or from YouTube metadata (`PlayableTrack(youtubeTitle:...)`, which
keeps `originalTitle/originalChannel`; saving to the library, recommendation seeds and resolution learning use those originals).
Radio, recommendations and listening history show the canonical identity from `RecommendationSeedIdentity`, which was already
cleaned by the earlier rules and agrees with the new ones on the Ice Cube / Tame Impala examples; stored identities are not rewritten.
The Settings clean-up asks for confirmation first and says that songs renamed before this feature may also be tidied.
