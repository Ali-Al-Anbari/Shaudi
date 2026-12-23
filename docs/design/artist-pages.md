# Artist and album pages

An artist's page: photograph, popular songs, latest release, recent songs, the listener's own songs, albums, singles and EPs, compilations, live records, songs with others, similar artists. An album's page: its songs in order, a choice of editions, and a button that saves it as a playlist.

They open from Search, the Library and its search, every song menu, the player, the queue, Radio stations and the listening statistics. A song with several artists offers a choice, and so does a name that several artists share.

![Artist pages](screens/artist-page.jpg)
![An album saved as a playlist, its editions, and the player](screens/album-page.jpg)
![Namesakes, and an artist opened from the player](screens/artist-choice.jpg)
![Search within a playlist](screens/playlist-search.jpg)

## Where the facts come from

| What | Source | Kept for |
| --- | --- | --- |
| Photograph, popular songs | Deezer | 1 day |
| Albums, singles, track lists, related artists | Deezer | 7 days |
| Who a name means | Deezer, then the catalog on the device | 30 days |
| Songs with others | Deezer's popular songs, completed from iTunes | 7 days |
| Order of the similar artists | 0.55 Deezer, 0.35 shared listeners on the device, 0.10 the listener's Library | not kept |

Answers are kept in one folder of at most 4 MB that is not backed up. Nothing stays longer than 30 days.

Opening an artist asks Deezer three things at most: the photograph, fifteen songs and the first hundred releases. Similar artists and iTunes are asked only when the listener scrolls there, the other songs when all are shown or played, and further releases when all singles are shown. An album takes one request. Requests go through the shared `DeezerRequestGuard` and `PoliteProviderGuard.itunes`, which space them and stop after failures; covers and ISRCs that arrive are handed to the artwork cache.

Without a connection, or when Deezer is unavailable, popular songs come from the catalog on the device, and so do similar artists, which also do on Low Data Mode. MusicBrainz and ListenBrainz are not asked.

Deezer's published terms restrict keeping its data and using it beside another service's playback. The project's owner reports a verbal authorization for this integration; nothing in this repository documents its scope.

### Records

Deezer files live records and collections as albums. `CatalogKind` tells them apart by title. Editions of an album ("Deluxe", "2007 Remaster") are one entry, dated by the earliest, with the plain one first; the album's page offers the others. The latest release is never a remaster, a live record, a remix or something only announced.

## From a song to its video

Songs on these pages have no video. One is looked for only when the song is played, saved or used for a station, and for the one song that comes next. Opening pages asks YouTube nothing; `testBrowsingAsksYouTubeNothingAndLittleElsewhere` holds that for the data the artist page loads.

A result counts only with the same title, the same artist, the same kind of take (live, remix, demo and so on) and nearly the same length. If nothing qualifies the song says "This exact recording isn't on YouTube", and a queue goes on to the next one.

## Artist Radio

A station starts with up to five of the artist's own popular songs; songs they are only a guest on are left out, and so are songs with a guest the listener never wants suggested. Starting it again continues the same station with its settings and exclusions.

## Saved albums

A saved album is a playlist with `songOrder` and `catalogAlbumID`. Each edition is saved by itself. Songs already in the Library are used as they are, with their dates. Backups carry both values.

## Limits

- Live records and collections whose titles do not say so stand among the albums.
- At most 1,000 releases an artist are read.
- Between a clean and an explicit release of the same name, the explicit one is shown.
- A live song plays only if its video says that it is live.
- The choice between namesakes is not remembered.
- "In your Library" goes by the artist's name, so namesakes are mixed there.
- A recent single is known by its title until it is played; its length and guests are read then.
