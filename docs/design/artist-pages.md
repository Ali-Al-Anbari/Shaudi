# Artist and album pages

An artist's page: photograph, popular songs, latest release, recent songs, the listener's own songs, albums, singles and EPs, compilations, live records, songs with others, similar artists. An album's page: its songs in order, a choice of editions, and a button that saves it as a playlist.

They open from Search, the Library and its search, every song menu, the player, the queue, Radio stations and the listening statistics. A song with several artists offers a choice, and so does a name that several artists share.

![Artist pages](screens/artist-page.jpg)
![An album, its editions, saved as a playlist, and a song with two artists](screens/album-page.jpg)
![Namesakes, the queue, an artist's station](screens/artist-choice.jpg)
![Search within a playlist](screens/playlist-search.jpg)

## Where the facts come from

| What | Source | Kept for |
| --- | --- | --- |
| Popular songs, similar artists | the catalog on the device | always |
| Names, albums, editions, recent songs, guest songs | MusicBrainz | 1 to 30 days |
| Lengths, credits and albums of popular songs | ListenBrainz | 30 days |
| Covers | Cover Art Archive | image cache |
| Photographs, with their credit | Wikidata, Wikimedia Commons | 30 days |

Deezer was planned as the main source and is not used here: its terms do not allow keeping its data on the device or using it beside another service's playback.

## From a song to its video

Songs on these pages have no video. One is looked for only when the song is played, saved or used for a station, and for the one song that comes next. Opening pages asks YouTube nothing; `testBrowsingAsksYouTubeNothing` holds that for the data the artist page loads.

A result counts only with the same title, the same artist, the same kind of take (live, remix, demo and so on) and nearly the same length. If nothing qualifies the song says "This exact recording isn't on YouTube", and a queue goes on to the next one.

## Saved albums

A saved album is a playlist with `songOrder` and `albumID`. Songs already in the Library are used as they are, with their dates. Backups carry both values.

## Limits

- Artists missing from the catalog on the device have few or no popular songs.
- At most 500 releases an artist and 250 pressings an album are read.
- Clean and explicit versions are not told apart.
- A live song plays only if its video says that it is live.
- The choice between namesakes is not remembered.
- "In your Library" goes by the artist's name, so namesakes are mixed there.
