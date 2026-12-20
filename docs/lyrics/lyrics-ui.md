# Lyrics UI (Now Playing)

Branch `feature/lyrics-ui`, based on `feature/lyrics-backend` @ `09f4de3`. Backend untouched.

**Entry**: a lyrics button at the trailing end of Now Playing's footer line. Closed, Now Playing is unchanged (nothing is mounted,
no timers). Open, the artwork steps aside for a compact song header + the lyrics panel; transport controls stay.

**States** (`LyricsResolutionState`): loading skeleton · word-synced (words fill as sung; the sung word lifts and glows) ·
line-synced · plain (no sync/seek/timing controls) · instrumental · unavailable (not found / offline / busy / unidentifiable, with Try again).
Per-line RTL, Arabic and mixed lines follow `line.isRTL`; dots mark instrumental gaps ≥5 s and fill as the gap passes; an "Intro" label
shows during SponsorBlock off-topic segments.

**Interaction**: auto-scroll follows the active line; touching the list pauses following and shows "Follow along"; following resumes by
itself 4.5 s after the finger lifts, or on tap. Tap a line to seek (`playbackManager.seek(toLyricLine:)`). Long-press a line → "Start this
line now" (`syncLine`). The Sync button opens a sheet: Earlier/Later by 0.25 s, Reset; a dot marks uncertain auto-sync or an applied offset.

**Battery/performance**: the panel is mounted only while lyrics are visible and is not observed by playback state; the root 0.25 s timer is
untouched. `LyricsPlayhead` ticks at 5 Hz only while playing in the foreground on synced lyrics (no timer when paused, backgrounded, plain, or
closed) and publishes only when the active line / gap changes. Only the active word-synced line is redrawn (TimelineView at 30 fps, paused
when playback is paused). No per-frame blur. Lyrics are fetched only when the panel opens or the song changes while it is open; an unfinished
lookup is cancelled on close.

**Integration with `main`**: `main` now contains intelligent search (`b4fa578`). `git merge-tree` of this branch with `main` is conflict-free;
the search work does not touch Now Playing, `PlaybackManager` or the lyrics files.

**Device checks for Gemini**: real playback sync feel at 30 fps, scroll/resume behavior with a finger, tap-to-seek on trimmed tracks,
battery/thermal with lyrics open for several minutes, Arabic songs with SponsorBlock offsets, timing sheet nudges against real audio.
