# The redesign (Phase 5)

December 2026. Base: `0aa695a`. The pictures in `screens/` show the old app on the left and the new one on the right, taken in the Simulator (iPhone 16 Plus, iOS 26.5) with invented sample data.

## The idea

**Night, lit by the music; names written by hand.**

1. **The picture is the lamp.** Every page takes its light from its own cover: a playlist, a station, a song, the player.
2. **Script is for names and titles only**, and then large. Everything else is set in the text font the listener chose.
3. **Rose answers, lavender speaks.** Rose is for titles, for what can be pressed and for what is playing. Lavender is for love notes, album headings and hearts. Both colours stay the listener's choice.
4. **One dark world.** The app stays night when the phone is in light mode.
5. **Songs are lines, settings and letters lie on cards.** Before, everything was a rounded card of the same weight.
6. **One quiet voice.** Sentence case for headings, Title Case for commands, "song" instead of "track", "link" instead of "URL". Errors say what happened and what helps.
7. **The heart marks where you are:** under the open tab, on the song's line, on the launch screen.

Two things are allowed to be bold: Radio's dial and Wrapped's photo album. Everything around them stays quiet.

## Screen by screen

### Playlists

The old shelf was a plain list inside a card. The old page squeezed the cover and the name into one bar above a table, and long names were cut off. Now the shelf is a stack of tapes labelled by hand: the one played last lies open on top, the others show spines lit by their covers. A tap opens the cover into its page. There the cover runs to the edges, the name is written across it, and the songs follow in its light. The small title and a play button take over once the name has scrolled away.

![Playlists](screens/playlists.jpg)
![A playlist](screens/playlist-page.jpg)
![A long name](screens/playlist-long-name.jpg)
![Suggestions in a playlist](screens/playlist-suggestions.jpg)
![An empty playlist](screens/playlist-empty.jpg)
![Adding songs](screens/playlist-add-songs.jpg)
![Import from YouTube](screens/playlist-import.jpg)

### Library, Collection and search

The Library opens with the banner and its line of the day, continues with the playlist played last, and lists what is played most. It ends signed, with all six love lines. The Collection says in one sentence what is shown and in which order; that sentence opens the choices. One search answers with songs, artists, playlists and stations. The Search tab shows your own songs above YouTube's.

![Library](screens/library.jpg)
![The end of the Library](screens/library-end.jpg)
![Collection](screens/collection.jpg)
![Search in the Library](screens/library-search.jpg)
![Search](screens/search.jpg)

### Player, tray, lyrics and queue

The song that is playing and the five tabs share one tray; the line between them is the song's progress. The player is the cover, its light and three rows of controls. "Hey Shaudi, I LOVE YOU!!" lights up word by word as each song plays. Lyrics keep word timing and now set Arabic on the right. The queue marks the current song and shows its grips.

![Player](screens/player.jpg)
![Tray](screens/tray.jpg)
![Lyrics](screens/lyrics.jpg)
![Lyrics timing](screens/lyrics-timing.jpg)
![Queue](screens/queue.jpg)

### Radio

The four sounds and the hidden sliders became one dial that can be turned. The fine sliders wait below it. A station is a page like a playlist, with the songs it was built on and what it played.

![Radio](screens/radio.jpg)
![A station](screens/station.jpg)
![Further down](screens/station-lower.jpg)
![Defaults for new stations](screens/radio-defaults.jpg)

### Statistics, history and Wrapped

Totals are one sentence instead of three tiles. Wrapped is a photo album: prints with corners, dots for days, flowers for genres and a letter at the end.

![Statistics](screens/stats.jpg)
![Further down](screens/stats-lower.jpg)
![Listening history](screens/history.jpg)
![Wrapped, cover](screens/wrapped-cover.jpg)
![Wrapped, time](screens/wrapped-time.jpg)
![Wrapped, song](screens/wrapped-song.jpg)
![Wrapped, artists](screens/wrapped-artists.jpg)
![Wrapped, genres](screens/wrapped-genres.jpg)
![Wrapped, letter](screens/wrapped-end.jpg)

### Settings and backup

Settings is a dressing table: a living miniature of the Library on top, and fonts, colours and icons below it that change it at once. Backup says in words how things stand and what a restore would replace.

![Settings](screens/settings.jpg)
![Further down](screens/settings-lower.jpg)
![Suggestions](screens/suggestions.jpg)
![Backup](screens/backup.jpg)
![Restore](screens/restore.jpg)

### Song page and editors

A song has a page of its own. Trimming happens on a strip of tape that shows both ends and the needle.

![Song](screens/song.jpg)
![Edit](screens/song-edit.jpg)
![Trim](screens/song-trim.jpg)
![Add to playlists](screens/song-add-to-playlist.jpg)
![Add by link](screens/song-by-link.jpg)

### First launch, empty pages, very large text

![Launch](screens/launch.jpg)
![Empty Library](screens/empty-library.jpg)
![Empty Radio](screens/empty-radio.jpg)
![Empty playlists](screens/empty-playlists.jpg)
![Player at a very large text size](screens/large-player.jpg)
![Playlists at a very large text size](screens/large-playlists.jpg)

## Shared parts

| Part | Where | What it is for |
| --- | --- | --- |
| Colours, fonts, margin (20 pt), light | `ShaudiTheme` | The one place for measures. `roomLight` darkens any cover colour enough for white text. |
| `PageTitle`, `SectionTitle`, `QuietNote`, `RowCard`, button styles | `PageParts` | Titles, empty and failed states, cards, the four kinds of button. |
| `CoverPage`, `NameScrim` | `CoverPage` | Every page that belongs to a picture, and the ground behind a name written on one. |
| `SongRow`, `SongMenuItems`, `songRoutes` | `SongRow`, `SongMenu` | A saved song looks the same and offers the same everywhere. |
| `AppNavigator`, `BottomTray` | `ContentView` | Open tab, height of the tray, second tap on a tab. |

## Kept on purpose

- All settings keys and the backup format, the six Library lines, the twelve love letters and their timing, "Hey Shaudi, I LOVE YOU!!", "made with all my love, for you." and Wrapped's personality texts.
- Fonts, both colours, picture and GIF covers, banner, app icons.
- The rules from Phases 1 to 4: the player redraws only its progress while a song plays, lyrics only the sung word, long lists are lazy and use small covers, cover downloads wait while a song starts, YouTube is asked once after a pause in typing.

## Works differently now

- **Playlist page:** Play pauses and resumes. "Play from the Start" is in the menu.
- **Order:** the playlist and the station played last come first.
- **Queue:** a song is removed by swiping it to the left or through its menu; the red minus in front of each row is gone. A song is held for a moment, then dragged to another place.
- **Add to playlists:** a second tap on a ticked playlist takes the song out of it. The song stays in the Library.
- **Library:** a tap on a song queues the rest in the order chosen in My Collection, there also as filtered. Before, it was always newest first. A to Z goes by the title on screen.
- **Playlist suggestions:** "Find More" adds up to five songs below the ones shown. Before, the button never appeared.
- **Listening stats:** the totals include what Radio and Search played.
- **The heart line:** "♡" is drawn as three loose hearts, so it is not taken for a Like button.
- **History and Wrapped:** a tap on a song plays it.
- **Settings:** the two resets for suggestions are one, and an export starts at once.

## Checked

- 878 automatic tests pass (one of them after its expected wording was updated), 13 are skipped because they need the internet, a phone or picture rendering.
- Every page was opened and used in the Simulator: iPhone 16 Plus upright and partly in landscape, iPhone SE (3rd generation), very large text, light mode, Reduce Motion, an empty Library, Arabic names and lyrics.
- Two independent reviews of the finished app (design, code) and one check of every old function against the new app. What they found and what held up was corrected.

## Limits

- Not tried on a real iPhone, not on iOS 18 (no such Simulator is installed; newer calls are guarded), and not listened to with VoiceOver, only its labels and target sizes were read.
- Battery and memory were not measured again after the redesign. Large moving covers are new on the playlist, station and player pages.
