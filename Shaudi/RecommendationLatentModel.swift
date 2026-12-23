//
//  RecommendationLatentModel.swift
//  Shaudi
//

import Accelerate
import Foundation
import SQLite3

// The 150,000-artist BM25-ALS model: int8 factors memory-mapped from disk, an exact ALS fold-in
// against the supplied Gram matrix, a chunked Accelerate scan for nearest artists, and a
// tag/country/era projector that places artists the catalog has never seen into the same space.
// Everything here is synchronous and takes a few milliseconds; callers run it off the main actor.

nonisolated struct CatalogArtist: Sendable, Equatable {
    let row: Int
    let name: String
    let country: String?
    let decade: Int?
    let listenUsers: Int
    let isCollaborative: Bool
}

nonisolated final class RecommendationBundle: @unchecked Sendable {
    static let factors = 64
    static let scanChunk = 4096

    let manifest: RecommendationBundleManifest
    let count: Int
    private let factorData: Data      // memory-mapped, N x 64 int8, rows are unit directions x 127
    private let scales: [Float]       // norm / 127 per artist
    private let gram: [Double]        // 64 x 64
    private let reg: Double, k1: Double, b: Double, users: Double, averageWeight: Double
    private let tailNorm: Float
    private let idf: [Float]
    private let weights: [Float]      // V x 64, row-major
    private let intercept: [Float]
    private let vocabulary: [String: Int]
    private var db: OpaquePointer?
    private let lock = NSLock()

    init(directory: URL, manifest: RecommendationBundleManifest) throws {
        self.manifest = manifest
        let n = manifest.dimensions.nArtists, d = Self.factors, v = manifest.dimensions.projectorVocabSize
        count = n
        func read(_ name: String, options: Data.ReadingOptions = []) throws -> Data {
            do { return try Data(contentsOf: directory.appendingPathComponent(name), options: options) } catch {
                throw RecommendationBundleError.malformed(name)
            }
        }
        factorData = try read("artist_factors.i8", options: .alwaysMapped)
        let normData = try read("artist_norms.f16")
        let gramData = try read("als_yty.f64")
        let projector = try read("tag_projector.f32")
        let vocabData = try read("tag_vocab.json")
        guard factorData.count == n * d, normData.count == n * 2, gramData.count == d * d * 8,
              projector.count == 16 + 4 * v * (1 + d) + 4 * d + 4
        else { throw RecommendationBundleError.malformed("sizes") }

        scales = normData.withUnsafeBytes { raw in
            (0..<n).map { Float(Float16(bitPattern: raw.loadUnaligned(fromByteOffset: $0 * 2, as: UInt16.self))) / 127 }
        }
        gram = gramData.withUnsafeBytes { raw in (0..<d * d).map { raw.loadUnaligned(fromByteOffset: $0 * 8, as: Double.self) } }

        let header = projector.prefix(16)
        let magic = String(decoding: header.prefix(4), as: UTF8.self)
        func word(_ offset: Int) -> Int { Int(header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }) }
        guard magic == "SHPR", word(4) == 1, word(8) == v, word(12) == d else { throw RecommendationBundleError.malformed("projector header") }
        func floats(_ start: Int, _ length: Int) -> [Float] {
            projector.withUnsafeBytes { raw in (0..<length).map { raw.loadUnaligned(fromByteOffset: start + $0 * 4, as: Float.self) } }
        }
        idf = floats(16, v)
        weights = floats(16 + 4 * v, v * d)
        intercept = floats(16 + 4 * v * (1 + d), d)
        tailNorm = floats(16 + 4 * v * (1 + d) + 4 * d, 1)[0]
        guard let tokens = try? JSONDecoder().decode([String].self, from: vocabData), tokens.count == v else {
            throw RecommendationBundleError.malformed("vocabulary")
        }
        var vocabulary: [String: Int] = [:]
        for (column, token) in tokens.enumerated() { vocabulary[token] = column }
        self.vocabulary = vocabulary

        let path = directory.appendingPathComponent("catalog.sqlite").path
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            throw RecommendationBundleError.malformed("catalog")
        }
        var meta: [String: String] = [:]
        try Self.query(db, "SELECT key, value FROM bundle_meta") { statement in
            meta[Self.text(statement, 0) ?? ""] = Self.text(statement, 1)
        }
        guard let usersText = meta["n_train_users"], let users = Double(usersText),
              let averageText = meta["bm25_avg_user_weight"], let average = Double(averageText),
              let k1 = Double(meta["bm25_k1"] ?? ""), let b = Double(meta["bm25_b"] ?? ""),
              let reg = Double(meta["als_regularization"] ?? "")
        else { throw RecommendationBundleError.malformed("bundle_meta") }
        self.users = users; averageWeight = average; self.k1 = k1; self.b = b; self.reg = reg
        var rows = 0
        try Self.query(db, "SELECT COUNT(*) FROM artists") { rows = Int(sqlite3_column_int64($0, 0)) }
        guard rows == n else { throw RecommendationBundleError.malformed("catalog rows") }
    }

    deinit { sqlite3_close(db) }

    // MARK: Catalog

    /// Resolution order from the integration spec: MusicBrainz id, then normalised name, then alias.
    func artist(mbid: UUID? = nil, name: String? = nil) -> CatalogArtist? {
        lock.lock(); defer { lock.unlock() }
        let select = "SELECT a.row_id, a.name, a.iso_country, a.era_decade, a.listen_users, a.is_collab FROM artists a "
        if let mbid, let found = firstArtist(select + "WHERE a.mbid = ?1 LIMIT 1", mbid.uuidString.lowercased()) { return found }
        guard let name else { return nil }
        let key = SongNormalization.text(name)
        guard !key.isEmpty else { return nil }
        return firstArtist(select + "WHERE a.norm_name = ?1 ORDER BY a.popularity_rank LIMIT 1", key)
            ?? firstArtist(select + "JOIN artist_aliases al ON al.row_id = a.row_id WHERE al.alias_norm = ?1 ORDER BY a.popularity_rank LIMIT 1", key)
    }

    /// Other names the catalog knows these artists by ("Ye" for Kanye West, "عمرو دياب" for Amr Diab), keyed by the
    /// name asked about. One pass over the alias table, only for the names asked about; nothing is kept in memory.
    func aliases(forNames names: [String], perArtist: Int = 8) -> [String: [String]] {
        lock.lock(); defer { lock.unlock() }
        var rowOfName: [String: Int] = [:]
        var namesOfRow: [Int: [String]] = [:]
        for name in names {
            let key = SongNormalization.text(name)
            guard !key.isEmpty, rowOfName[name] == nil else { continue }
            let select = "SELECT a.row_id, a.name, a.iso_country, a.era_decade, a.listen_users, a.is_collab FROM artists a "
            guard let found = firstArtist(select + "WHERE a.norm_name = ?1 ORDER BY a.popularity_rank LIMIT 1", key)
                    ?? firstArtist(select + "JOIN artist_aliases al ON al.row_id = a.row_id WHERE al.alias_norm = ?1 ORDER BY a.popularity_rank LIMIT 1", key)
            else { continue }
            rowOfName[name] = found.row
            namesOfRow[found.row, default: []].append(name)
            if SongNormalization.text(found.name) != key { namesOfRow[found.row, default: []].append(found.name) }
        }
        guard !namesOfRow.isEmpty else { return [:] }
        var byRow: [Int: [String]] = [:]
        try? Self.query(db, "SELECT row_id, alias_norm FROM artist_aliases") { statement in
            let row = Int(sqlite3_column_int64(statement, 0))
            guard namesOfRow[row] != nil, let alias = Self.text(statement, 1), (byRow[row]?.count ?? 0) < perArtist else { return }
            byRow[row, default: []].append(alias)
        }
        var result: [String: [String]] = [:]
        for (name, row) in rowOfName {
            let own = SongNormalization.text(name)
            result[name] = (byRow[row] ?? []).filter { $0 != own } + (namesOfRow[row] ?? []).filter { SongNormalization.text($0) != own }
        }
        return result
    }

    /// The few thousand best-known artists (name as displayed, folded name, listeners), for correcting an obviously
    /// misspelled search before it is sent. A small read, not the 150,000-row catalog.
    func popularArtists(minimumListeners: Int) -> [(name: String, norm: String, listeners: Int)] {
        lock.lock(); defer { lock.unlock() }
        var found: [(name: String, norm: String, listeners: Int)] = []
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT name, norm_name, listen_users FROM artists WHERE listen_users >= ?1", -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(minimumListeners))
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let name = Self.text(statement, 0), let norm = Self.text(statement, 1) else { continue }
            found.append((name, norm, Int(sqlite3_column_int64(statement, 2))))
        }
        return found
    }

    /// Every artist with this name (or, if there is none, this alias), best known first.
    func artists(named name: String, limit: Int = 8) -> [(ref: ArtistRef, listeners: Int)] {
        let key = SongNormalization.text(name)
        guard !key.isEmpty else { return [] }
        lock.lock(); defer { lock.unlock() }
        let named = refs("WHERE a.norm_name = ?1", key: key, limit: limit)
        return named.isEmpty ? refs("JOIN artist_aliases al ON al.row_id = a.row_id WHERE al.alias_norm = ?1", key: key, limit: limit) : named
    }

    func ref(row: Int) -> (ref: ArtistRef, listeners: Int)? {
        lock.lock(); defer { lock.unlock() }
        return refs("WHERE a.row_id = ?1", key: row, limit: 1).first
    }

    private func refs(_ condition: String, key: Any, limit: Int) -> [(ref: ArtistRef, listeners: Int)] {
        var found: [(ref: ArtistRef, listeners: Int)] = []
        var statement: OpaquePointer?
        let sql = "SELECT DISTINCT a.mbid, a.name, a.listen_users FROM artists a \(condition) ORDER BY a.popularity_rank LIMIT \(limit)"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        if let text = key as? String {
            sqlite3_bind_text(statement, 1, text, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        } else if let row = key as? Int {
            sqlite3_bind_int64(statement, 1, Int64(row))
        }
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let id = Self.text(statement, 0).flatMap(UUID.init), let name = Self.text(statement, 1) else { continue }
            found.append((ArtistRef(mbid: id, name: name), Int(sqlite3_column_int64(statement, 2))))
        }
        return found
    }

    func artist(row: Int) -> CatalogArtist? {
        lock.lock(); defer { lock.unlock() }
        return firstArtist("SELECT a.row_id, a.name, a.iso_country, a.era_decade, a.listen_users, a.is_collab FROM artists a WHERE a.row_id = ?1", row)
    }

    private func firstArtist(_ sql: String, _ argument: Any) -> CatalogArtist? {
        var result: CatalogArtist?
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        if let text = argument as? String {
            sqlite3_bind_text(statement, 1, text, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        } else if let number = argument as? Int {
            sqlite3_bind_int64(statement, 1, Int64(number))
        }
        if sqlite3_step(statement) == SQLITE_ROW {
            result = CatalogArtist(
                row: Int(sqlite3_column_int64(statement, 0)), name: Self.text(statement, 1) ?? "",
                country: Self.text(statement, 2),
                decade: sqlite3_column_type(statement, 3) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(statement, 3)),
                listenUsers: Int(sqlite3_column_int64(statement, 4)), isCollaborative: sqlite3_column_int64(statement, 5) == 1
            )
        }
        return result
    }

    private static func text(_ statement: OpaquePointer?, _ column: Int32) -> String? {
        sqlite3_column_text(statement, column).map { String(cString: $0) }
    }

    private static func query(_ db: OpaquePointer?, _ sql: String, row: (OpaquePointer?) -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw RecommendationBundleError.malformed("query") }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW { row(statement) }
    }

    // MARK: Vectors

    /// The artist's direction as a unit vector (quantisation leaves it within 0.02% of unit).
    func unitVector(row: Int) -> [Float] {
        let d = Self.factors
        return factorData.withUnsafeBytes { raw in
            let base = raw.baseAddress!.assumingMemoryBound(to: Int8.self) + row * d
            var vector = [Float](repeating: 0, count: d)
            vDSP_vflt8(base, 1, &vector, 1, vDSP_Length(d))
            var scale: Float = 1.0 / 127
            vDSP_vsmul(vector, 1, &scale, &vector, 1, vDSP_Length(d))
            return vector
        }
    }

    /// The ALS factor: direction times the stored norm.
    func factor(row: Int) -> [Double] {
        let scale = Double(scales[row]) * 127
        return unitVector(row: row).map { Double($0) * scale }
    }

    // MARK: Exact fold-in

    struct HistoryItem: Sendable {
        let row: Int
        let plays: Double
        let listenUsers: Int
    }

    /// The ALS factor as stored: direction times norm. Taste vectors from `foldIn` live in this
    /// space, so they must be scored against it, not against the unit direction.
    func scaledVector(row: Int) -> [Float] {
        var vector = unitVector(row: row)
        var scale = scales[row] * 127
        vDSP_vsmul(vector, 1, &scale, &vector, 1, vDSP_Length(Self.factors))
        return vector
    }

    /// The listener's (or a playlist vibe's) 64-d taste vector: the exact ridge solution
    /// `(YtY + sum c v v^T + reg I) u = sum (1 + c) v` with BM25 confidence from the bundle's own
    /// corpus statistics, as in the integration specification. The accumulation is one BLAS
    /// matrix product and the solve is LAPACK's Cholesky (`dposv`).
    func foldIn(_ history: [HistoryItem]) -> [Float]? {
        let d = Self.factors
        let items = history.filter { $0.plays > 0 && $0.row >= 0 && $0.row < count }
        guard !items.isEmpty else { return nil }
        let raw = items.map { 1.0 + log1p($0.plays) }
        let total = raw.reduce(0, +)
        let lengthNorm = (1 - b) + b * (total / averageWeight)
        var a = gram
        for i in 0..<d { a[i * d + i] += reg }
        var rhs = [Double](repeating: 0, count: d)
        // Rows of W are sqrt(c) * v, so that W^T W = sum c v v^T.
        var w = [Double](repeating: 0, count: items.count * d)
        for (index, item) in items.enumerated() {
            let r = raw[index]
            let idf = max(0.1, log(users) - log1p(Double(max(1, item.listenUsers))))
            let c = r * (k1 + 1) / (k1 * lengthNorm + r) * idf
            let v = factor(row: item.row)
            let root = c.squareRoot()
            for i in 0..<d {
                w[index * d + i] = root * v[i]
                rhs[i] += (1 + c) * v[i]
            }
        }
        cblas_dgemm(CblasRowMajor, CblasTrans, CblasNoTrans, Int32(d), Int32(d), Int32(items.count), 1, w, Int32(d), w, Int32(d), 1, &a, Int32(d))
        guard let solution = Self.solveSymmetric(&a, rhs, n: d) else { return nil }
        return solution.map { Float($0) }
    }

    /// Solves a symmetric positive-definite system with LAPACK; nil if it is not positive definite.
    /// `a` is overwritten with its factor.
    static func solveSymmetric(_ a: inout [Double], _ b: [Double], n: Int) -> [Double]? {
        var uplo = CChar(UInt8(ascii: "L"))
        var order = __LAPACK_int(n), rhsCount = __LAPACK_int(1), info = __LAPACK_int(0)
        var x = b
        dposv_(&uplo, &order, &rhsCount, &a, &order, &x, &order, &info)
        return info == 0 ? x : nil
    }

    // MARK: Nearest-artist scan

    enum Scoring { case dot, cosine }

    /// Exact top-k over every artist: int8 rows are widened a chunk at a time into a 1 MB scratch
    /// buffer and multiplied by the query with one matrix-vector product per chunk.
    func nearest(to query: [Float], count k: Int, excluding excluded: Set<Int> = [], scoring: Scoring = .cosine) -> [(row: Int, score: Float)] {
        let d = Self.factors
        var q = query
        if scoring == .cosine {
            var norm: Float = 0
            vDSP_svesq(q, 1, &norm, vDSP_Length(d))
            if norm > 0 { var scale = 1 / norm.squareRoot(); vDSP_vsmul(q, 1, &scale, &q, 1, vDSP_Length(d)) }
        }
        let scratch = UnsafeMutablePointer<Float>.allocate(capacity: Self.scanChunk * d)
        defer { scratch.deallocate() }
        var chunkScores = [Float](repeating: 0, count: Self.scanChunk)
        var best: [(row: Int, score: Float)] = []
        var floor = -Float.infinity

        factorData.withUnsafeBytes { raw in
            let base = raw.baseAddress!.assumingMemoryBound(to: Int8.self)
            var offset = 0
            while offset < count {
                let rows = min(Self.scanChunk, count - offset)
                vDSP_vflt8(base + offset * d, 1, scratch, 1, vDSP_Length(rows * d))
                vDSP_mmul(scratch, 1, q, 1, &chunkScores, 1, vDSP_Length(rows), 1, vDSP_Length(d))
                for i in 0..<rows {
                    let row = offset + i
                    // Int8 rows hold unit directions x 127: cosine needs 1/127, the ALS dot also the norm.
                    let score = scoring == .cosine ? chunkScores[i] / 127 : chunkScores[i] * scales[row]
                    guard score > floor || best.count < k, !excluded.contains(row) else { continue }
                    if best.count < k {
                        best.append((row, score))
                        if best.count == k { floor = best.map(\.score).min() ?? floor }
                    } else if let worst = best.indices.min(by: { best[$0].score < best[$1].score }) {
                        best[worst] = (row, score)
                        floor = best.map(\.score).min() ?? floor
                    }
                }
                offset += rows
            }
        }
        return best.sorted { $0.score > $1.score }
    }

    // MARK: Cold start

    /// An artist the catalog lacks: its tags, country and era projected into the same space.
    /// Returns a unit vector, or nil when nothing it carries is in the projector's vocabulary.
    func synthesize(genres: [String], country: String?, decade: Int?, type: String? = nil) -> [Float]? {
        var counts: [Int: Double] = [:]
        func add(_ token: String, _ weight: Double) {
            if let column = vocabulary[token] { counts[column, default: 0] += weight }
        }
        for (rank, tag) in genres.prefix(10).enumerated() {
            let key = Self.projectorTag(tag)
            guard !key.isEmpty else { continue }
            let pseudoCount = Double(max(1, 10 - rank))
            add("g:" + key, 1 + log1p(pseudoCount))
            add("t:" + key, 0.7 * (1 + log1p(pseudoCount)))
        }
        if let country, country.count == 2 { add("a:" + country.uppercased(), 1) }
        if let decade { add("e:\(min(2020, max(1900, decade / 10 * 10)))", 0.7) }
        if let type { add("k:" + type.lowercased(), 0.4) }
        guard !counts.isEmpty else { return nil }

        let d = Self.factors
        var x: [(column: Int, value: Float)] = counts.map { ($0.key, Float(1 + log($0.value)) * idf[$0.key]) }
        let norm = x.reduce(0) { $0 + $1.value * $1.value }.squareRoot()
        guard norm > 0 else { return nil }
        x = x.map { ($0.column, $0.value / norm) }
        var vector = intercept
        for (column, value) in x {
            for i in 0..<d { vector[i] += value * weights[column * d + i] }
        }
        let length = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        guard length > 0 else { return nil }
        return vector.map { $0 / length }
    }

    /// Tags in the vocabulary are normalised like `SongNormalization.text` (lower case, folded, no punctuation).
    private static func projectorTag(_ tag: String) -> String { SongNormalization.text(tag) }

    /// The default norm assigned to artists synthesised from metadata alone.
    var syntheticNorm: Float { tailNorm }
}

/// MusicBrainz areas arrive as English names; the model's vocabulary uses ISO codes.
nonisolated enum CountryCodes {
    private static let byName: [String: String] = {
        let english = Locale(identifier: "en_US")
        var result: [String: String] = [:]
        for code in Locale.Region.isoRegions.map(\.identifier) where code.count == 2 {
            if let name = english.localizedString(forRegionCode: code) { result[SongNormalization.text(name)] = code }
        }
        for (alias, code) in ["united states": "US", "usa": "US", "uk": "GB", "united kingdom": "GB", "england": "GB", "scotland": "GB",
                              "wales": "GB", "russia": "RU", "south korea": "KR", "north korea": "KP", "palestine": "PS", "czechia": "CZ",
                              "czech republic": "CZ", "turkey": "TR", "turkiye": "TR", "ivory coast": "CI", "burma": "MM", "iran": "IR",
                              "syria": "SY", "laos": "LA", "moldova": "MD", "macedonia": "MK", "swaziland": "SZ"] { result[alias] = code }
        return result
    }()

    static func iso(_ area: String) -> String? {
        area.count == 2 ? area.uppercased() : byName[SongNormalization.text(area)]
    }
}
