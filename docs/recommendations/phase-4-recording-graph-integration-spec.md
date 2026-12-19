# Phase 4 Recording Relationship Graph — iOS Integration Specification

**Bundle:** `shaudi-rec-graph-v1` (Schema `v1`, Version `1.0.0`)  
**Companion Artist Model:** `shaudi-rec-bundle-v1@1.0.0` (Phase 3.1 150,000-artist ALS, preserved unchanged)  
**Distribution:** Shipped directly inside the iOS app bundle (`Shaudi/RecommendationModel/`), zero external hosting or runtime model downloads.

---

## 1. App-Bundle Assets & Installation Compatibility

Copy these two files into `Shaudi/RecommendationModel/` alongside the existing artist bundle assets:

1. `rec-graph-manifest.json` (source: `tools/rec-bundle-builder/dist/rec-graph-manifest.json`)
2. `shaudi-rec-graph-v1-1.0.0.tar.xz` (source: `tools/rec-bundle-builder/dist/shaudi-rec-graph-v1-1.0.0.tar.xz`, `27,419,984` bytes)

### Archive Compatibility with `RecommendationBundleManager.swift`
The archive is built to satisfy every invariant of Shaudi's existing `RecommendationBundleManager.decompress(_:to:)` and `RecommendationBundleManager.untar(_:bundleName:expecting:into:)`:

- **Compression:** Standard `.xz` (`FORMAT_XZ`, `CHECK_CRC64`, `LZMA2` with **`8 MB` dictionary** and `PRESET_EXTREME`) — verified directly against Apple's `Compression` framework (`COMPRESSION_LZMA`). The 8 MB dictionary keeps peak iOS decompression RAM to **~9–10 MB**.
- **Tar Format:** Strict `USTAR_FORMAT` (`mtime=0`, `uid=0`, `gid=0`, `mode=0o644`), zero PAX extended headers, zero AppleDouble `._*` files, zero symlinks or directory entries.
- **Entries:** Exactly two regular files matching `manifest.files`:
  - `shaudi-rec-graph-v1/rec_graph.csr`
  - `shaudi-rec-graph-v1/rec_catalog.sqlite`
- **Install Root:** Install atomically into `Application Support/Shaudi/Recommendations/graph/active` (keeping the artist bundle's `active` directory independent so either bundle can upgrade or fail gracefully without affecting the other).
- **Playback Gating:** Gate background install on the existing `RecommendationResourcePolicy.current.allowsOptionalChannels && !RecommendationPlaybackActivity.isAudioCritical` check. Never block app launch or audio playback; if absent or installing, recommendations fall back seamlessly to Phase 3.1 artist ALS + live providers.

---

## 2. Manifest Schema & Self-Consistency Validation

Decode `rec-graph-manifest.json` with `JSONDecoder` (`.convertFromSnakeCase`):

```swift
nonisolated struct RecordingGraphManifest: Codable, Sendable, Equatable {
    struct Dimensions: Codable, Sendable, Equatable {
        let nRecordings: Int
        let nEdges: Int
        let maxK: Int
        let nUniqueArtists: Int
        let csrHeaderBytes: Int
        let csrVersion: Int
    }
    struct File: Codable, Sendable, Equatable {
        let bytes: Int
        let sha256: String
    }
    struct Archive: Codable, Sendable, Equatable {
        let filename: String
        let bytes: Int
        let sha256: String
    }

    let schemaVersion: Int
    let bundleName: String
    let version: String
    let artistBundleCompat: String
    let dimensions: Dimensions
    let files: [String: File]
    let archive: Archive

    static let supportedSchema = 1
    static let requiredFiles = ["rec_graph.csr", "rec_catalog.sqlite"]

    func validate() throws {
        let n = dimensions.nRecordings
        let e = dimensions.nEdges
        let k = dimensions.maxK
        let expectedCSR = 24 + 4 * (n + 1) + 4 * n + 4 * n + 4 * e + e
        guard schemaVersion == Self.supportedSchema,
              dimensions.csrVersion == 1,
              dimensions.csrHeaderBytes == 24,
              n > 0, e > 0, k > 0, k <= 32,
              !bundleName.isEmpty, !bundleName.contains("/"), !version.isEmpty,
              Set(files.keys) == Set(Self.requiredFiles),
              files["rec_graph.csr"]?.bytes == expectedCSR,
              (files["rec_catalog.sqlite"]?.bytes ?? 0) > 4096,
              files.values.allSatisfy({ $0.sha256.count == 64 }),
              archive.sha256.count == 64, !archive.filename.contains("/"), archive.bytes > 0
        else { throw RecommendationBundleError.malformed("recording graph manifest") }
    }
}
```

---

## 3. Binary CSR Layout (`rec_graph.csr`) — Zero-Copy `O(1)` Lookup

Open `rec_graph.csr` read-only with `Data(contentsOf: url, options: .alwaysMapped)`. All integers are **little-endian** and 4-byte aligned up to `weights`:

| Section | Byte Offset | Type & Count | Description |
| :--- | :--- | :--- | :--- |
| **Header** | `0` | `24 B`: `<4sIIIII` | `magic="SHRG"`, `version=1`, `n_recordings=N`, `n_edges=E`, `max_k=K` (`24`), `flags=1` |
| **`offsets`** | `24` | `UInt32[N + 1]` | Neighbor slice for recording `row` is `offsets[row] ..< offsets[row + 1]` |
| **`artist_row_ids`** | `24 + 4*(N + 1)` | `Int32[N]` | Phase 3.1 `catalog.sqlite` `row_id` (`0..<150000`), or `-1` if artist not in 150k artist bundle (`99.98%` mapped) |
| **`same_artist_mask`** | `24 + 4*(2N + 1)` | `UInt32[N]` | Bit `localIdx` (`0 <= localIdx < deg`) is `1` iff neighbor `targets[start + localIdx]` shares the exact same primary `artist_mbid` as `row` |
| **`targets`** | `24 + 4*(3N + 1)` | `UInt32[E]` | Neighbor `rec_row_id` in `0 ..< N`, sorted descending by quantized weight |
| **`weights`** | `24 + 4*(3N + 1) + 4*E` | `UInt8[E]` | Quantized neighbor strength `1..255` (normalized per source row; divide by `255.0` for `[0, 1]`) |

**Exact File Size Invariant:** `bytes == 24 + 4*(N + 1) + 4*N + 4*N + 4*E + E`.

### Swift `O(1)` Expansion & Phase 3.1 ALS Fusion (Zero SQLite Needed Until Final Hydration!)
Because `artist_row_ids` and `same_artist_mask` live inside the memory-mapped CSR file:
1. Resolve seed track -> `seedRow` via 1 SQLite lookup (`~3–8 µs`).
2. Read `offsets[seedRow] ..< offsets[seedRow + 1]` directly from mmap (`~0.6 µs` on M2; `< 0.2 ms` cold on iPhone).
3. Filter `same_artist` edges in-register via `((mask >> localIdx) & 1) == 0` (no SQLite needed!).
4. Optionally re-score the `<= 24` candidate tracks against the user's Phase 3.1 64-dim ALS taste vector using `artist_row_ids[target]` (direct index into `artist_factors.i8` — still zero SQLite needed!).
5. Hydrate ONLY the final `10–20` winning `row_id`s from `rec_catalog.sqlite` in a single query.

---

## 4. SQLite Schema & Query Patterns (`rec_catalog.sqlite`)

Open read-only (`SQLITE_OPEN_READONLY`). `recordings.row_id` is `0 ..< N` ordered by descending popularity (`0` = most popular recording) and equals the exact row index in `rec_graph.csr`.

```sql
CREATE TABLE bundle_meta (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
) WITHOUT ROWID;

CREATE TABLE rec_artists (
    rec_artist_id INTEGER PRIMARY KEY,
    artist_mbid TEXT NOT NULL UNIQUE,
    artist_row_id INTEGER NOT NULL,   -- Phase 3.1 artist row_id, or -1
    name TEXT NOT NULL,
    norm_name TEXT NOT NULL           -- Unicode/Arabic/NFKD normalized (matching Phase 3.1)
);
CREATE INDEX idx_rec_artists_norm ON rec_artists(norm_name);
CREATE INDEX idx_rec_artists_row ON rec_artists(artist_row_id) WHERE artist_row_id >= 0;

CREATE TABLE recordings (
    row_id INTEGER PRIMARY KEY,       -- 0..<N, equals rec_graph.csr row index & popularity rank
    mbid TEXT NOT NULL UNIQUE,        -- lowercase 36-char recording MBID
    rec_artist_id INTEGER NOT NULL,
    title TEXT NOT NULL,
    norm_title TEXT NOT NULL,
    listen_users INTEGER NOT NULL     -- 15-day organic listener count (for optional novelty control)
);
CREATE INDEX idx_recordings_artist_title ON recordings(rec_artist_id, norm_title);
```

### Canonical Queries
1. **Seed lookup by Recording MBID (`~2.5 µs` p50):**
   ```sql
   SELECT row_id FROM recordings WHERE mbid = ?1 LIMIT 1;
   ```
2. **Seed lookup by normalized `(artist, title)` (`~7.7 µs` p50):**
   Use the exact same Unicode/Arabic/NFKD text normalizer as Phase 3.1 (`normalizeArtistName` / `normalize_text`):
   ```sql
   SELECT r.row_id
   FROM recordings r
   JOIN rec_artists a ON a.rec_artist_id = r.rec_artist_id
   WHERE a.norm_name = ?1 AND r.norm_title = ?2
   ORDER BY r.row_id ASC
   LIMIT 1;
   ```
3. **Hydrate winning neighbor `row_id`s (single batched query):**
   ```sql
   SELECT r.row_id, r.mbid, r.title, a.name, a.artist_mbid, a.artist_row_id, r.listen_users
   FROM recordings r
   JOIN rec_artists a ON a.rec_artist_id = r.rec_artist_id
   WHERE r.row_id IN (?1, ?2, ...);
   ```
4. **Optional artist-to-top-tracks fallback (via `idx_rec_artists_row`):**
   ```sql
   SELECT r.row_id, r.title, a.name
   FROM recordings r
   JOIN rec_artists a ON a.rec_artist_id = r.rec_artist_id
   WHERE a.artist_row_id = ?1
   ORDER BY r.row_id ASC
   LIMIT 5;
   ```

---

## 5. Runtime Integration & Safety Rules

1. **Scope Isolation:** Use the recording graph for **Dedicated Radio** (seed continuation & session steering) and optional playlist/related-song expansion. Do **not** alter normal Search or Search recommendations with Radio settings.
2. **Same-Artist & Edition Dedup:**
   - Use `same_artist_mask` to enforce Radio's artist variety budget (`crossArtistOnly: true` or scaled same-artist weight).
   - Deduplicate final candidates by normalized `(norm_artist, norm_title)` so alternate MusicBrainz editions/remasters of the same song never appear twice in a Radio queue.
   - In strict cross-artist Radio mode, optionally exclude candidates whose `norm_artist` contains the seed's `norm_artist` (catches ensemble/featured co-credits such as `"Miles Davis Quintet"` or `"Justice & Tame Impala"`).
3. **Dynamic Popularity / Discovery Steering:** The static graph uses `pop_debias_gamma = 0.0` for maximum baseline precision. To implement Radio's *Discovery vs. Familiarity* slider without retraining, apply a lightweight runtime multiplier using `listen_users` (e.g., `score * pow(Double(listenUsers), -sliderGamma)` where `sliderGamma` ranges from `0.0` [Familiar] to `0.20` [Deep Discovery]).
4. **Zero Playback Interference:**
   - All graph queries run off the main actor inside `RecommendationEngine` / Radio queue preparation with explicit `Task` cancellation and strict deadlines (`<= 25 ms` budget for local graph + ALS candidate generation).
   - Playback, HLS resolution, prepared-next, and manual queues never wait for graph installation or graph scoring.

---

## 6. Reproducible Verification Tools

- **Python unit tests:** `PYTHONPATH=. .venv/bin/python tests/test_rec_graph.py`
- **Python full archive & integrity verifier:** `PYTHONPATH=. .venv/bin/python build_rec_graph.py --stage verify`
- **Compiled native Swift verifier (Apple `Compression` + `CryptoKit` + `SQLite3` + `mmap`):**
  ```sh
  cd tools/rec-bundle-builder
  swiftc -O verify_swift_rec_graph.swift -o work/rec_graph/verify_swift_rec_graph -lsqlite3
  ./work/rec_graph/verify_swift_rec_graph dist/rec-graph-manifest.json dist/shaudi-rec-graph-v1-1.0.0.tar.xz results/swift_rec_graph_verification.json
  ```
