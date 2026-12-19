# Unified Official Cover Artwork Resolution

**Date:** 2026-12-19  
**Scope:** Application-wide official single/album cover resolution in `Shaudi`, replacing music-video frames and VEVO-watermarked YouTube thumbnails while preserving all existing UI designs, user custom covers (photos and animated GIFs), playback speed, and zero recurring costs.

---

## 1. Provider Evaluation (65-Song Live Benchmark + Terms Audit)

We evaluated **Deezer Public API**, **Apple / iTunes Search API**, and **MusicBrainz + Cover Art Archive (CAA)** across 65 diverse songs covering mainstream classics (12), 2024–2026 releases (10), Arabic & Middle Eastern (10), international/non-English (9), YouTube-formatted noise (`- Topic`, `VEVO`, `[Official Video]`, `ft.`, 8), version-sensitive tracks (`Live`, `Remix`, `Acoustic`, `Remastered`, 10), and niche/jazz/indie/alt-spelling tracks (6).

### 1.1 Measured Standalone & Chain Results

| Provider | Standalone Coverage (65 tracks) | 2024–26 Releases | Version-Sensitive | Compilations | Median Latency | Image Quality | Access / Terms & Caching |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :--- |
| **Deezer Public API** (`search/track` + `/track/isrc`) | **58/65 (89.2%)** *(59/65 = 90.8% in Swift on-device after Radio Edit fix)* | **10/10** | 9/10 | **0.0%** | **453.5 ms** (Mac) / **220.9 ms** (iPhone) | `500×500` (`cover_big`) & `1000×1000` (`cover_xl`) 1:1 JPG | Free, no key. Already used by `DeezerRecommendationClient` & `AcousticFeatureService`. Terms prohibit building scraped databases/permanent local copies -> reference CDN URLs via bounded TTL metadata cache (`14d`) + standard HTTP `URLCache`. |
| **Apple / iTunes Search API** (`itunes.apple.com/search`) | **55/65 (84.6%)** | 9/10 | **10/10** | **0.0%** | **485.0 ms** (`p95 720.6 ms`) | `600×600bb` & `1000×1000bb` 1:1 JPG | Free, no key (`0` rate-limit hits across 65 queries). Terms disallow caching audio/video previews; artwork URLs are referenced dynamically via bounded TTL (`14d`) + standard HTTP `URLCache` (note: Apple frames API assets as promotional content; used only as secondary fallback). |
| **MusicBrainz + Cover Art Archive** | **8/65 (12.3%)** *(53/65 HTTP 503 rate-limited even at 1.1s spacing; 8/12 = 66.7% on HTTP 200s)* | 1/10 | 1/10 | **0.0%** | `773.4 ms` (`1,896 ms` mean) | `500px` / `1200px` front cover | Free, no key, CC0 metadata + Internet Archive hosting; **local caching (`30d`) explicitly encouraged**. Strict rate limit -> gated tertiary fallback only when both Deezer and iTunes miss (recovers Arabic-script entries like `فيروز - سألوني الناس`). |
| **Final Fallback: YouTube Thumbnail** | Remaining misses | — | — | — | Cached / existing | Letterbox-trimmed `YouTubeArtwork` | Existing fallback retained whenever no official release can be matched with high confidence. |

### 1.2 Measured Provider Order
1. **Deezer Public API (`search/track`, with exact-ISRC `+12` boost when ISRC is already known, plus `/track/isrc:<ISRC>` non-compilation fallback).** Reuses `DeezerRequestGuard` and shares every discovered `(ISRC, coverURL)` bidirectionally with `AcousticFeatureService` and `DeezerRecommendationClient` so no song is searched twice.
2. **Apple / iTunes Search API** (`PoliteProviderGuard`, `0.35s` spacing + 10-min circuit breaker on `403`/`429`).
3. **MusicBrainz + Cover Art Archive** (`PoliteProviderGuard`, `1.5s` spacing + 15-min circuit breaker on `503`, `RecommendationProviderUserAgent.value`).
4. **YouTube Thumbnail (`YouTubeArtwork`)** with `RadioArtworkLoader.trimLetterbox` for square frames.

---

## 2. On-Device iPhone 14 Pro Max Benchmark Results

Executed via `OfficialArtworkLiveBenchmarkTests.testLive65SongArtworkBenchmark()` on Ali's physical iPhone 14 Pro Max (`iOS 26.5`):

- **Official artwork coverage:** **`60 / 65` (`92.3%`)**
  - Mainstream: **`12 / 12` (`100%`)**
  - Recent 2024–2026 releases: **`10 / 10` (`100%`)**
  - Version-sensitive (Live / Remix / Acoustic / Remastered): **`10 / 10` (`100%`)**
  - International / non-English: **`9 / 9` (`100%`)**
  - YouTube-formatted (`- Topic`, `VEVO`, `[Official Video]`, `ft.`): **`8 / 8` (`100%`)**
  - Niche / indie / jazz: **`5 / 6` (`83.3%`)**
  - Arabic & Middle Eastern: **`6 / 10` (`60.0%`)** *(5 misses were cross-script transliterations where MusicBrainz returned HTTP 503; zero wrong artwork shown — fell back cleanly to YouTube thumbnails)*
- **Provider hit split:** Deezer `59/60` (`90.8%` of all 65), iTunes `1/60` (*Daft Punk – Harder, Better, Faster, Stronger (Alive 2007)*), CAA `0` (503 throttled).
- **Acoustic ISRC sharing:** **`59 / 60` (`98.3%`)** captured the exact recording ISRC in the same Deezer call.
- **Compilations selected:** **`0 / 60` (`0.0%`)**.
- **Latency & Cache Effectiveness:**
  - Cold network resolution: **`p50 = 220.9 ms`**, **`mean = 319.7 ms`**, **`p95 = 730.4 ms`**.
  - Warm metadata cache hit: **`p50 = 1.15 ms`** (`60 / 60` cache hits; `0` network calls).
  - Persistent metadata cache footprint: **`29,196` bytes (`28.5 KB`)** for 60 resolved tracks (`~486 B/track`, capped at `2 MB`).
  - Image cache footprint: bounded `NSCache` (`48 MB`, two decode tiers: `240 px` thumbnail vs. `1,000 px` large) + bounded `URLCache` (`20 MB` memory / `80 MB` evictable disk).
- **Search & Playback Impact:** Zero blocking on search result display or playback startup (`PlaybackStartupTests` and all 79 unit + snapshot tests passed with `0` failures). Normal-priority artwork fetches yield while `RecommendationPlaybackActivity.isAudioCritical` is active; currently playing and prepared-next artwork run asynchronously on dedicated priority lanes without ever touching audio stream resolution.

---

## 3. Architecture & Matching Highlights

- **Files Added:**
  - `Shaudi/OfficialArtworkService.swift` — `ArtworkLookupRequest`, `ArtworkIdentityMatcher`, `DeezerArtworkProvider`, `ITunesArtworkProvider`, `MusicBrainzCAAArtworkProvider`, `OfficialArtworkCache` (`14d` commercial / `30d` CAA / `3d` negative TTL), `OfficialArtworkResolver` (global in-flight deduplication, bounded normal concurrency `<= 4`, playback-critical yielding, offline `RecommendationBundle` multilingual alias lookup), and `OfficialArtworkService` (tiered `240 px` / `1,000 px` off-main `CGImageSource` decoding + gradual SwiftData persistence).
  - `Shaudi/SongArtworkView.swift` — Unified flicker-free SwiftUI component checking custom track covers (`photo` and `animatedGIF`) first, synchronous memory cache second, official cover third, letterbox-trimmed YouTube fallback fourth, and stale-response guarding via `.task(id:)`.
  - `ShaudiTests/OfficialArtworkTests.swift` — Unit tests + opt-in live 65-song on-device benchmark.
- **Compilation-Avoidance Catch:** Visual inspection of initial renders caught that Deezer's `/track/isrc:<ISRC>` endpoint can return a streaming-era compilation (*"Songs You Need To Listen To Before You Die"*) sharing the same ISRC as the original album (*A Night At The Opera*). Querying `search/track` first with an exact-ISRC `+12` boost and expanded compilation filtering ensures the original single/album cover consistently wins.
- **Application-Wide Surfaces Updated (Designs Preserved):**
  - Search results (`SearchView.swift`)
  - Now Playing & adjacent swipe pages (`NowPlayingView.swift`)
  - Persistent Playback Bar (`MiniPlayerView.swift`)
  - Lock Screen / Control Center `MPMediaItemArtwork` + prepared-next prefetch (`PlaybackManager.swift`)
  - Library rows with gradual on-visibility persistence (`LibraryTrackRow.swift`, `Models.swift`)
  - Listening History & Stats (`ListeningStatsView.swift`)
  - Up Next Queue (`QueueView.swift`)
  - Playlists, playlist tracks & playlist recommendations (`PlaylistArtworkView.swift`, `PlaylistDetailComponents.swift`)
  - Radio search, seeds, recently played, automatic 2/3/4-seed collages, and `RadioPalette` dominant-color ambient glow (`RadioArtwork.swift`, `RadioView.swift`, `RadioStationView.swift`)
  - Track edit invalidation (`TrackDetailView.swift`, `TrackEditorViews.swift`)
  - Bidirectional ISRC/Deezer sharing (`DeezerRecommendationClient.swift`, `RecommendationAcousticService.swift`, `ShaudiApp.swift`)

---

## 4. Before & After Screenshots (iPhone 14 Pro Max)

Captured via `ScreenSnapshotTests` & `RadioSnapshotTests` on Ali's physical iPhone 14 Pro Max using in-memory sample fixtures (zero personal data):

| Surface | Before (YouTube Thumbnails) | After (Official Cover Artwork) |
| :--- | :--- | :--- |
| **Library & Playlists** | `docs/artwork/screens/before-library.png` | `docs/artwork/screens/after-library.png` |
| **Radio Home (Collages + Custom GIF/Photo)** | `docs/artwork/screens/before-radio-home.png` | `docs/artwork/screens/after-radio-home.png` |
| **Radio Station Page + Dominant Glow** | `docs/artwork/screens/before-radio-station.png` | `docs/artwork/screens/after-radio-station.png` |
| **Persistent Playback Bar** | `docs/artwork/screens/before-playbar.png` | `docs/artwork/screens/after-playbar.png` |
| **Now Playing** | *(YouTube Queen II thumbnail)* | `docs/artwork/screens/after-now-playing.png` |
| **Up Next Queue** | *(YouTube thumbnail)* | `docs/artwork/screens/after-queue.png` |

---

## 5. Remaining Limitations

1. **Cross-Script Transliterations When MusicBrainz Throttles (503):** Queries whose Arabic/Latin transliteration differs completely from the catalog spelling (e.g., `"Wegz - El Bakht"` vs. `"ويجز - البخت"`, `"Umm Kulthum"` vs. `"Oum Kalthoum"`) rely on offline `catalog.sqlite` aliases when the artist bundle is installed or MusicBrainz/CAA fallback; when MusicBrainz returns HTTP 503, they safely fall back to the letterbox-trimmed YouTube thumbnail rather than showing incorrect artwork.
2. **Deezer & iTunes Caching Terms:** Because Deezer and Apple restrict permanent offline databases of their media assets, resolved URLs are cached with bounded TTLs (`14d`) and fetched via standard OS-managed HTTP caching (`URLCache`). Full offline launches without a warm HTTP cache fall back seamlessly to user custom artwork or YouTube thumbnails.
3. **Unofficial Uploads & Unreleased Tracks:** Fan remixes, live bootlegs, unreleased snippets, and custom uploads without official releases intentionally return `nil` (negative-cached for `3d`) and display their YouTube thumbnail.
