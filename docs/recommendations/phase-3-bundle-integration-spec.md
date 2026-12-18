# Shaudi Phase 3.2 & 3.3 iOS Integration Specification (`shaudi-rec-bundle-v1`)

This document specifies the exact on-disk formats, checksum verification rules, SQLite schema, and Apple `Accelerate` numerical algorithms required to integrate the Phase 3.1 offline bundle into Shaudi iOS (`RecommendationBundleManager` in Phase 3.2 and `RecommendationLatentModel` in Phase 3.3) with **zero third-party Swift dependencies**.

---

## 1. Distribution & Wi-Fi Atomic Update Contract (Phase 3.2)

### Release Files
Host two static files (e.g., on GitHub Releases for `$0`):
1. `manifest.json` (~2.3 KB)
2. `shaudi-rec-bundle-v1-1.0.0.tar.zst` (~23.38 MB)

### Required Download & Safety Invariants
- **Strict Wi-Fi Only:** Configure `URLSessionConfiguration` with `allowsExpensiveNetworkAccess = false` and `allowsConstrainedNetworkAccess = false`, gated by `NWPathMonitor` (`path.usesInterfaceType(.wifi)`). Never download on cellular.
- **Zero Playback Interference:** Never run bundle extraction or SHA-256 hashing on the main actor or concurrently with HLS playback startup.
- **Verification Before Activation:**
  1. Fetch `manifest.json`; skip if installed `version == manifest.version` and `schema_version == 1`.
  2. Download `archive.filename` to a temporary staging directory under `Application Support/Shaudi/Recommendations/staging/`.
  3. Compute `CryptoKit.SHA256` of the downloaded archive and assert exact lowercase hex match with `manifest.archive.sha256`.
  4. Decompress zstd + untar into `staging/<bundle_name>/` (using Apple's built-in `Compression` framework `COMPRESSION_ZSTD` available on iOS 18+ or standard tar extraction).
  5. Verify byte length and `CryptoKit.SHA256` of **every** entry in `manifest.files` (`artist_factors.i8`, `artist_norms.f16`, `als_yty.f64`, `tag_projector.f32`, `tag_vocab.json`, `catalog.sqlite`).
  6. Atomically swap `Application Support/Shaudi/Recommendations/active/` via `FileManager.replaceItemAt(_:withItemAt:)`, then remove the previous version.
- **Graceful Fallback:** If no bundle is installed, if verification fails, or if any file fails to map, fall back silently to Phase 1/2 Option A+ live retrieval with zero errors surfaced to the listener.

---

## 2. Exact Binary File Layouts

All multi-byte numeric types are **little-endian** (native on ARM64 iOS / Apple Silicon). Let `N = manifest.dimensions.n_artists` (`150,000`), `D = manifest.dimensions.factors` (`64`), and `V = manifest.dimensions.projector_vocab_size` (`3,072`).

### 2.1 `artist_factors.i8` (`N * D` bytes = `9,600,000` bytes)
- Headerless contiguous row-major `Int8` matrix `[N, D]`.
- Load via `Data(contentsOf: url, options: .mappedIfSafe)` so iOS memory-maps the file without copying 9.6 MB into heap RAM.
- Row `i` stores `q_i = round(unit(v_i) * 127.0)` in `[-127, 127]`.

### 2.2 `artist_norms.f16` (`N * 2` bytes = `300,000` bytes)
- Headerless contiguous IEEE-754 `Float16[N]` array (`||v_i||_2`).
- Dequantized ALS factor vector for artist `i`:
  $$\hat{\mathbf{v}}_i = \left(\frac{\text{Float32}(\text{norms}[i])}{127.0}\right) \cdot \text{Float32}(\mathbf{q}_i)$$

### 2.3 `als_yty.f64` (`D * D * 8` bytes = `32,768` bytes)
- Headerless contiguous row-major symmetric positive semi-definite `Float64[64, 64]` Gram matrix $\mathbf{Y}_{\text{collab}}^\top \mathbf{Y}_{\text{collab}}$.

### 2.4 `tag_projector.f32` (`16 + 4*V + 4*V*D + 4*D + 4` bytes = `798,996` bytes) + `tag_vocab.json`
Little-endian binary layout:

| Offset (bytes) | Size (bytes) | Type | Meaning |
| ---: | ---: | :--- | :--- |
| `0` | `4` | ASCII `[UInt8]` | Magic `"SHPR"` |
| `4` | `4` | `UInt32` | Format version (`1`) |
| `8` | `4` | `UInt32` | `V` (`vocab_size = 3072`) |
| `12` | `4` | `UInt32` | `D` (`factors = 64`) |
| `16` | `4 * V` | `Float32[V]` | Smooth IDF vector matching `tag_vocab.json` indices `0..<V` |
| `16 + 4*V` | `4 * V * D` | `Float32[V, D]` | Row-major Ridge projection weights `W` |
| `16 + 4*V*(1+D)` | `4 * D` | `Float32[D]` | Intercept vector `b` |
| `16 + 4*V*(1+D) + 4*D` | `4` | `Float32` | Default `tail_target_norm` (`0.0219`) |

`tag_vocab.json` is a JSON array of `V` strings prefixed by feature namespace:
- `g:<normalized_genre>` — MusicBrainz curated genres (raw TF weight `1 + log1p(count)`)
- `t:<normalized_tag>` — community tags (raw TF weight `0.7 * (1 + log1p(count))`)
- `a:<ISO_COUNTRY>` — uppercase ISO 3166-1 alpha-2 code (raw TF weight `1.0`)
- `e:<DECADE>` — active decade e.g. `e:2020`, clamped to `1900..2020` (raw TF weight `0.7`)
- `k:<artist_type_lower>` — e.g. `k:group`, `k:person` (raw TF weight `0.4`)

---

## 3. `catalog.sqlite` Schema & Lookup Queries

Opened read-only (`SQLITE_OPEN_READONLY`) with `sqlite3`:

```sql
CREATE TABLE bundle_meta (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
);

CREATE TABLE artists (
    row_id INTEGER PRIMARY KEY,       -- 0 .. N-1 (direct row index into artist_factors.i8)
    mbid TEXT NOT NULL UNIQUE,        -- lowercase canonical MusicBrainz UUID
    name TEXT NOT NULL,               -- canonical display name
    norm_name TEXT NOT NULL,          -- Unicode/Arabic/Turkish normalized name
    iso_country TEXT,                 -- ISO 3166-1 alpha-2 country code (nullable)
    era_decade INTEGER,               -- active decade e.g. 1990 (nullable)
    popularity_rank INTEGER NOT NULL, -- 1 .. N (1 = most popular)
    listen_users INTEGER NOT NULL,    -- unique listeners in training corpus (0 if projected tail)
    is_collab INTEGER NOT NULL,       -- 1 = collaborative core, 0 = semantic/graph tail
    top_tags TEXT                     -- pipe-separated top 5 genres/tags (nullable)
);

CREATE TABLE artist_aliases (
    alias_norm TEXT NOT NULL,
    row_id INTEGER NOT NULL
);
-- Indexed on artists(mbid) [UNIQUE], artists(norm_name), and artist_aliases(alias_norm)
```

### Canonical Artist Resolution Order on iOS
1. **By MBID (preferred):** `SELECT row_id, listen_users, is_collab FROM artists WHERE mbid = ?1 LIMIT 1;`
2. **By Normalized Name:** Apply Unicode/Arabic/Turkish folding (matching `rec_builder/normalize.py` and Phase 1 `SongNormalization`), then:
   `SELECT row_id, listen_users, is_collab FROM artists WHERE norm_name = ?1 ORDER BY popularity_rank ASC LIMIT 1;`
3. **By Multilingual Alias:**
   ```sql
   SELECT a.row_id, a.listen_users, a.is_collab
   FROM artist_aliases al
   JOIN artists a ON a.row_id = al.row_id
   WHERE al.alias_norm = ?1
   ORDER BY a.popularity_rank ASC
   LIMIT 1;
   ```
4. **Cold-Start Synthesis Fallback:** If absent from `catalog.sqlite`, project live MusicBrainz genres/tags/country/era through `tag_projector.f32` (Section 5).

---

## 4. On-Device Exact BM25 + 64×64 ALS Fold-In (Phase 3.3)

Read five scalars once from `bundle_meta` (or `manifest.json`):
- `N_users = Double(bundle_meta["n_train_users"])` (`51022`)
- `avg_len = Double(bundle_meta["bm25_avg_user_weight"])` (`297.866974`)
- `K1 = Double(bundle_meta["bm25_k1"])` (`1.2`)
- `B = Double(bundle_meta["bm25_b"])` (`0.75`)
- `reg = Double(bundle_meta["als_regularization"])` (`0.02`)

### Step 1: Bit-Exact Local BM25 Confidence Weights
Given a user's hygienic positive artist history `{(row_id_i, plays_i, listen_users_i)}` (or a playlist cluster's artists):
1. Raw play weight: `r_i = 1.0 + log1p(plays_i)` (with explicit `.moreLikeThis` / library save adding `+1.0` to `plays_i`).
2. User total weight: `S = sum_i r_i`, length norm `L = (1 - B) + B * (S / avg_len)`.
3. Per-artist IDF: `idf_i = max(0.1, log(N_users) - log1p(max(1, listen_users_i)))`.
4. Exact BM25 confidence:
   $$c_i = r_i \cdot \frac{K_1 + 1}{K_1 \cdot L + r_i} \cdot \text{idf}_i$$

### Step 2: Exact 64×64 ALS Ridge Solve (`LAPACK dposv_`, ~0.195 ms)
1. Initialize `A = als_yty.f64` (`64 × 64` Float64) and add `reg` to `A[d, d]` for `d = 0..<64`.
2. Initialize `b = [0.0; 64]` (Float64).
3. For each artist `(idx, c_i)` in the history (or taste cluster / playlist sub-vibe):
   - Reconstruct Float64 vector `v = (Double(norms_f16[idx]) / 127.0) * Double(factors_i8[idx])`.
   - `A += c_i * (v * v^T)`
   - `b += (1.0 + c_i) * v`
4. Solve `A * u = b` in-place with Apple `Accelerate` `dposv_` (compile with `-DACCELERATE_NEW_LAPACK`). Cast `u` to `Float32[64]`.

### Step 3: Chunked `Int8` → AMX Exact Scan (~2.69 ms over 150,000 artists)
Allocate a single reusable `4,096 × 64` `Float32` scratch buffer (`1,024 KB` RAM):
1. Loop chunks `offset = 0, 4096, 8192, ...`:
   - `vDSP_vflt8(factorsPtr + offset * 64, 1, &scratchF32, 1, rows * 64)`
   - `cblas_sgemv(CblasRowMajor, CblasNoTrans, rows, 64, 1.0, scratchF32, 64, u_f32, 1, 0.0, &scores[offset], 1)`
2. Multiply `scores` element-wise by precomputed `scales[i] = Float(norms_f16[i]) / 127.0` (`vDSP_vmul`) for exact ALS dot-product ranking — OR omit the `scales` multiply (using `unit(u_f32)`) for pure cosine similarity!
3. Extract Top-K with a partial heap (`O(N log K)`), filtering excluded/already-seen artist `row_id`s.

Reference Swift implementation verified against the live packaged bundle: [`tools/rec-bundle-builder/verify_swift_bundle.swift`](../../tools/rec-bundle-builder/verify_swift_bundle.swift).

---

## 5. Cold-Start Artist Vector Synthesis (`tag_projector.f32`)

For any brand-new or regional artist absent from `catalog.sqlite`:
1. Build sparse feature weights `f` over tokens present in `tag_vocab.json` using the exact namespace weights from Section 2.4 (`g:`, `t:`, `a:`, `e:`, `k:`).
2. Apply sublinear TF-IDF: `x[col] = (1.0 + log(tf)) * idf[col]`.
3. L2-normalize `x` so `||x||_2 = 1.0`.
4. Compute `v_raw = b + sum_{col in nonzero(x)} x[col] * W[col, :]` (sparse row accumulation — takes `< 10 µs`!).
5. Normalize `v_unit = v_raw / ||v_raw||_2` (for cosine similarity & LinUCB) and optionally scale by `tail_target_norm` for ALS dot-product compatibility.
