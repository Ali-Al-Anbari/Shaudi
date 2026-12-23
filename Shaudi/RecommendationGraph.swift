//
//  RecommendationGraph.swift
//  Shaudi
//

import Foundation
import SQLite3

// The recording relationship graph (`shaudi-rec-graph-v1`): for each of 200,000 popular recordings, the
// recordings listeners play around it (BM25 item-KNN fused with session co-occurrence, up to 24 per
// recording). It ships inside the app, installs in the background beside the artist model and is read
// without any network: a memory-mapped CSR file for the neighbours and a read-only SQLite catalog for names.
//
// It adds candidates to Radio's pool, never replaces it. A seed the graph does not know, a graph that is
// not installed, or the setting being off all leave the existing engine exactly as it was.

nonisolated enum RecommendationGraphMode: String, Sendable {
    case off, on

    static let defaultsKey = "shaudi.recommendation.graphMode"

    static var current: Self {
        UserDefaults.standard.string(forKey: defaultsKey).flatMap(Self.init(rawValue:)) ?? .off
    }
}

// MARK: - Manifest

nonisolated struct RecommendationGraphManifest: Codable, Sendable, Equatable {
    struct Dimensions: Codable, Sendable, Equatable {
        let nRecordings: Int
        let nEdges: Int
        let maxK: Int
        let nUniqueArtists: Int
        let csrHeaderBytes: Int
        let csrVersion: Int
    }

    let schemaVersion: Int
    let bundleName: String
    let version: String
    let artistBundleCompat: String
    let dimensions: Dimensions
    let files: [String: RecommendationBundleManifest.File]
    let archive: RecommendationBundleManifest.Archive

    static let supportedSchema = 1
    static let requiredFiles = ["rec_graph.csr", "rec_catalog.sqlite"]

    static func decode(_ data: Data) throws -> RecommendationGraphManifest {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let manifest: RecommendationGraphManifest
        do { manifest = try decoder.decode(RecommendationGraphManifest.self, from: data) } catch {
            throw RecommendationBundleError.malformed("graph manifest")
        }
        try manifest.validate()
        return manifest
    }

    /// The CSR size follows from the dimensions, so a manifest that disagrees with itself is rejected unopened.
    func validate() throws {
        let n = dimensions.nRecordings, e = dimensions.nEdges, k = dimensions.maxK
        let expectedCSR = 24 + 4 * (n + 1) + 4 * n + 4 * n + 4 * e + e
        guard schemaVersion == Self.supportedSchema, dimensions.csrVersion == 1, dimensions.csrHeaderBytes == 24,
              n > 0, e > 0, k > 0, k <= 32, !bundleName.isEmpty, !bundleName.contains("/"), !version.isEmpty,
              Set(files.keys) == Set(Self.requiredFiles),
              files["rec_graph.csr"]?.bytes == expectedCSR,
              (files["rec_catalog.sqlite"]?.bytes ?? 0) > 4096,
              files.values.allSatisfy({ $0.sha256.count == 64 }),
              archive.sha256.count == 64, !archive.filename.contains("/"), archive.bytes > 0
        else { throw RecommendationBundleError.malformed("graph manifest dimensions") }
    }
}

// MARK: - Reader

nonisolated struct GraphRecording: Sendable, Equatable {
    let row: Int
    let mbid: String
    let title: String
    let artist: String
    let artistMBID: String
    /// The artist model's `row_id`, or -1 when the artist is not in the 150,000-artist model.
    let artistRow: Int
    let listenUsers: Int
}

nonisolated struct GraphNeighbor: Sendable, Equatable {
    let row: Int
    /// 1...255, normalised per source recording.
    let weight: Int
    let sameArtist: Bool
}

nonisolated final class RecommendationGraph: @unchecked Sendable {
    let manifest: RecommendationGraphManifest
    let count: Int
    private let csr: Data     // memory-mapped, never copied
    private let offsetsStart = 24
    private let artistRowsStart: Int
    private let masksStart: Int
    private let targetsStart: Int
    private let weightsStart: Int
    private var db: OpaquePointer?
    private let lock = NSLock()

    init(directory: URL, manifest: RecommendationGraphManifest) throws {
        self.manifest = manifest
        let n = manifest.dimensions.nRecordings, e = manifest.dimensions.nEdges
        count = n
        let csrURL = directory.appendingPathComponent("rec_graph.csr")
        csr = try Data(contentsOf: csrURL, options: .alwaysMapped)
        artistRowsStart = 24 + 4 * (n + 1)
        masksStart = artistRowsStart + 4 * n
        targetsStart = masksStart + 4 * n
        weightsStart = targetsStart + 4 * e
        guard csr.count == weightsStart + e, csr.count == manifest.files["rec_graph.csr"]?.bytes else {
            throw RecommendationBundleError.malformed("graph size")
        }
        let header = csr.withUnsafeBytes { raw in (0..<6).map { raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self) } }
        guard String(decoding: csr.prefix(4), as: UTF8.self) == "SHRG", header[1] == 1, Int(header[2]) == n,
              Int(header[3]) == e, Int(header[4]) == manifest.dimensions.maxK
        else { throw RecommendationBundleError.malformed("graph header") }
        // Offsets must start at zero, end at the edge count and never decrease or exceed K.
        try csr.withUnsafeBytes { raw in
            var previous = raw.loadUnaligned(fromByteOffset: 24, as: UInt32.self)
            guard previous == 0 else { throw RecommendationBundleError.malformed("graph offsets") }
            for row in 1...n {
                let value = raw.loadUnaligned(fromByteOffset: 24 + 4 * row, as: UInt32.self)
                guard value >= previous, Int(value - previous) <= manifest.dimensions.maxK else { throw RecommendationBundleError.malformed("graph offsets") }
                previous = value
            }
            guard Int(previous) == e else { throw RecommendationBundleError.malformed("graph offsets") }
        }

        let path = directory.appendingPathComponent("rec_catalog.sqlite").path
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            throw RecommendationBundleError.malformed("graph catalog")
        }
        var rows = 0
        try Self.query(db, "SELECT COUNT(*) FROM recordings") { rows = Int(sqlite3_column_int64($0, 0)) }
        guard rows == n else { throw RecommendationBundleError.malformed("graph catalog rows") }
        // It must also answer a real question before it may replace a working graph.
        guard !(try neighborsChecked(of: 0)).isEmpty else { throw RecommendationBundleError.malformed("graph neighbours") }
        guard hydrate(rows: [0]).count == 1 else { throw RecommendationBundleError.malformed("graph hydrate") }
    }

    deinit { sqlite3_close(db) }

    // MARK: CSR

    func neighbors(of row: Int) -> [GraphNeighbor] {
        (try? neighborsChecked(of: row)) ?? []
    }

    private func neighborsChecked(of row: Int) throws -> [GraphNeighbor] {
        guard row >= 0, row < count else { throw RecommendationBundleError.malformed("graph row") }
        let e = manifest.dimensions.nEdges
        return try csr.withUnsafeBytes { raw in
            let start = Int(raw.loadUnaligned(fromByteOffset: offsetsStart + 4 * row, as: UInt32.self))
            let end = Int(raw.loadUnaligned(fromByteOffset: offsetsStart + 4 * (row + 1), as: UInt32.self))
            guard start <= end, end <= e else { throw RecommendationBundleError.malformed("graph slice") }
            let mask = raw.loadUnaligned(fromByteOffset: masksStart + 4 * row, as: UInt32.self)
            var result: [GraphNeighbor] = []
            result.reserveCapacity(end - start)
            for index in start..<end {
                let target = Int(raw.loadUnaligned(fromByteOffset: targetsStart + 4 * index, as: UInt32.self))
                guard target < count else { continue }
                let weight = Int(raw[weightsStart + index])
                let local = index - start
                result.append(GraphNeighbor(row: target, weight: weight, sameArtist: local < 32 && (mask >> UInt32(local)) & 1 == 1))
            }
            return result
        }
    }

    /// The artist model's row for a recording, or nil when it has none.
    func artistRow(of row: Int) -> Int? {
        guard row >= 0, row < count else { return nil }
        let value = csr.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: artistRowsStart + 4 * row, as: Int32.self)) }
        return value >= 0 ? value : nil
    }

    // MARK: Catalog

    /// The graph row for a song: exact normalised title first, then the title without version and
    /// featuring suffixes. The most popular edition (lowest row) wins.
    func row(artistNames: [String], title: String) -> Int? {
        lock.lock(); defer { lock.unlock() }
        let titleKey = SongNormalization.text(title)
        let songKey = GraphTitle.key(title)
        guard !titleKey.isEmpty else { return nil }
        var best: Int?
        var seenArtists = Set<String>()
        for name in artistNames {
            let key = SongNormalization.text(name)
            guard !key.isEmpty, seenArtists.insert(key).inserted else { continue }
            for artistID in Self.ints(db, "SELECT rec_artist_id FROM rec_artists WHERE norm_name = ?1", key) {
                // The played edition and the plain title are both tried; the most popular row has the richest neighbours.
                var found = [titleKey, songKey].compactMap {
                    Self.ints(db, "SELECT row_id FROM recordings WHERE rec_artist_id = ?1 AND norm_title = ?2 ORDER BY row_id LIMIT 1", artistID, $0).first
                }.min()
                if found == nil, !songKey.isEmpty {
                    // Editions with other suffixes ("(feat. X)", "- 2011 Remaster") share a title key.
                    for candidate in Self.rows(db, "SELECT row_id, title FROM recordings WHERE rec_artist_id = ?1 ORDER BY row_id LIMIT 600", artistID) {
                        if GraphTitle.key(candidate.1) == songKey { found = candidate.0; break }
                    }
                }
                if let found, best == nil || found < best! { best = found }
            }
        }
        return best
    }

    func row(mbid: UUID) -> Int? {
        lock.lock(); defer { lock.unlock() }
        return Self.ints(db, "SELECT row_id FROM recordings WHERE mbid = ?1 LIMIT 1", mbid.uuidString.lowercased()).first
    }

    /// An artist's songs, most played first. Several editions of one song count once.
    func songs(ofArtist mbid: UUID, limit: Int) -> [GraphRecording] {
        lock.lock()
        let rows = Self.ints(db, """
            SELECT r.row_id FROM recordings r JOIN rec_artists a ON a.rec_artist_id = r.rec_artist_id
            WHERE a.artist_mbid = ?1 ORDER BY r.row_id LIMIT ?2
            """, mbid.uuidString.lowercased(), limit * 2)
        lock.unlock()
        var seen = Set<String>()
        return Array(hydrate(rows: rows).filter { seen.insert(GraphTitle.key($0.title)).inserted }.prefix(limit))
    }

    func hydrate(rows: [Int]) -> [GraphRecording] {
        guard !rows.isEmpty else { return [] }
        lock.lock(); defer { lock.unlock() }
        let marks = rows.indices.map { "?\($0 + 1)" }.joined(separator: ",")
        let sql = """
            SELECT r.row_id, r.mbid, r.title, a.name, a.artist_mbid, a.artist_row_id, r.listen_users
            FROM recordings r JOIN rec_artists a ON a.rec_artist_id = r.rec_artist_id WHERE r.row_id IN (\(marks))
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        for (index, row) in rows.enumerated() { sqlite3_bind_int64(statement, Int32(index + 1), Int64(row)) }
        var found: [Int: GraphRecording] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            let row = Int(sqlite3_column_int64(statement, 0))
            found[row] = GraphRecording(
                row: row, mbid: Self.text(statement, 1) ?? "", title: Self.text(statement, 2) ?? "", artist: Self.text(statement, 3) ?? "",
                artistMBID: Self.text(statement, 4) ?? "", artistRow: Int(sqlite3_column_int64(statement, 5)),
                listenUsers: Int(sqlite3_column_int64(statement, 6))
            )
        }
        return rows.compactMap { found[$0] }
    }

    // MARK: SQLite helpers

    private static func text(_ statement: OpaquePointer?, _ column: Int32) -> String? {
        sqlite3_column_text(statement, column).map { String(cString: $0) }
    }

    private static func bind(_ statement: OpaquePointer?, _ arguments: [Any]) {
        for (index, argument) in arguments.enumerated() {
            if let text = argument as? String {
                sqlite3_bind_text(statement, Int32(index + 1), text, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            } else if let number = argument as? Int {
                sqlite3_bind_int64(statement, Int32(index + 1), Int64(number))
            }
        }
    }

    private static func ints(_ db: OpaquePointer?, _ sql: String, _ arguments: Any...) -> [Int] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        bind(statement, arguments)
        var result: [Int] = []
        while sqlite3_step(statement) == SQLITE_ROW { result.append(Int(sqlite3_column_int64(statement, 0))) }
        return result
    }

    private static func rows(_ db: OpaquePointer?, _ sql: String, _ arguments: Any...) -> [(Int, String)] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        bind(statement, arguments)
        var result: [(Int, String)] = []
        while sqlite3_step(statement) == SQLITE_ROW { result.append((Int(sqlite3_column_int64(statement, 0)), text(statement, 1) ?? "")) }
        return result
    }

    private static func query(_ db: OpaquePointer?, _ sql: String, row: (OpaquePointer?) -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw RecommendationBundleError.malformed("graph query") }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW { row(statement) }
    }
}

// MARK: - Titles

/// MusicBrainz files remasters, singles and album cuts as separate recordings, and `SongNormalization.baseTitle`
/// leaves "Remastered 2011" in place, so the graph compares songs by a key that also drops those suffixes.
/// Live, remix, acoustic and similar versions are different songs for this purpose and keep their markers.
nonisolated enum GraphTitle {
    private static let normalizedSuffixes = [
        #" (?:19|20)\d{2} remaster(?:ed)?(?: version)?$"#,
        #" remaster(?:ed)?(?: (?:19|20)\d{2})?(?: version)?$"#,
        #" (?:mono|stereo)(?: version| mix)?$"#,
        #" (?:album|single|radio|explicit|clean) (?:version|edit|edition)$"#,
        #" (?:deluxe|expanded|anniversary)(?: edition| version)?$"#
    ]

    static func key(_ title: String) -> String {
        var text = SongNormalization.baseTitle(title)
        for _ in 0..<3 {
            var changed = false
            for pattern in normalizedSuffixes {
                let stripped = text.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
                if stripped != text, !stripped.isEmpty { text = stripped; changed = true }
            }
            if !changed { break }
        }
        return text
    }

    /// The title as it should be searched and shown: without "- Remastered 2011" style suffixes.
    static func display(_ title: String) -> String {
        let patterns = [
            #"(?i)\s*[-–—]\s*(?:(?:19|20)\d{2}\s+)?(?:remaster(?:ed)?|mono|stereo)\b.*$"#,
            #"(?i)\s*[\(\[]\s*(?:(?:19|20)\d{2}\s+)?(?:remaster(?:ed)?|mono|stereo)\b[^\)\]]*[\)\]]\s*$"#
        ]
        var result = title
        for pattern in patterns {
            let stripped = result.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
            if !stripped.trimmingCharacters(in: .whitespaces).isEmpty { result = stripped }
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    /// Identity of a song for removing duplicates across sources: lead artist plus title key.
    static func songKey(artist: String, title: String) -> String {
        RecommendationEngine.leadArtistKey(artist) + "\u{1F}" + key(title)
    }
}

// MARK: - Candidates

nonisolated struct RecommendationGraphWeights: Sendable, Equatable {
    /// How much a graph neighbour contributes to a candidate's relevance (live relevance is 0...1).
    var relationship = 0.55
    /// Multiplies same-artist and collaboration neighbours, which carry inflated edge weights.
    var sameArtist = 0.35
    /// Exponent applied to `listen_users` for the future Discovery setting: 0 leaves popularity alone,
    /// 0.2 favours lesser-known songs. Not used by default.
    var discovery = 0.0
    static let standard = RecommendationGraphWeights()
}

nonisolated struct GraphCandidate: Sendable, Equatable {
    let recording: GraphRecording
    /// Position among the kept neighbours of its kind (1 = strongest).
    let rank: Int
    let weight: Double
    let sameArtist: Bool
    /// The relationship signal before weighting, in (0, 1]: rank-based, so it is comparable with other channels.
    let signal: Double
}

nonisolated struct GraphExpansion: Sendable {
    let seed: GraphRecording
    let candidates: [GraphCandidate]
    let droppedDuplicates: Int
    let droppedSeedEditions: Int
}

nonisolated enum RecommendationGraphSelector {
    /// Rank constant shared with the live channels' reciprocal-rank fusion.
    static let rankConstant = RecommendationEngine.rrfK
    static let maxSameArtist = 2
    static let maxPerOtherArtist = 2

    /// A credit that includes the seed's artist ("Justice & Tame Impala" for a Tame Impala seed, "Miles Davis
    /// Quintet" for Miles Davis) is the seed's own territory for the purpose of variety, even though the graph
    /// files it under a different artist id.
    static func isSeedCredit(_ credit: String, seedKeys: [String]) -> Bool {
        let key = SongNormalization.text(credit)
        guard !key.isEmpty else { return false }
        let words = " " + key + " "
        return seedKeys.contains { !$0.isEmpty && (key == $0 || words.contains(" " + $0 + " ")) }
    }

    static func expand(graph: RecommendationGraph, artistNames: [String], title: String, limit: Int = 24, weights: RecommendationGraphWeights = .standard) -> GraphExpansion? {
        guard let seedRow = graph.row(artistNames: artistNames, title: title) else { return nil }
        let neighbors = graph.neighbors(of: seedRow)
        guard !neighbors.isEmpty else { return nil }
        let recordings = Dictionary(uniqueKeysWithValues: graph.hydrate(rows: [seedRow] + neighbors.map(\.row)).map { ($0.row, $0) })
        guard let seed = recordings[seedRow] else { return nil }
        let seedKeys = Set(artistNames.map(SongNormalization.text) + [SongNormalization.text(seed.artist)]).filter { !$0.isEmpty }.sorted()
        let seedBase = GraphTitle.key(seed.title)
        var seen = Set<String>()
        var perArtist: [String: Int] = [:]
        var crossRank = 0, sameRank = 0, sameKept = 0
        var duplicates = 0, editions = 0
        var kept: [GraphCandidate] = []
        for neighbor in neighbors {
            guard let recording = recordings[neighbor.row] else { continue }
            let artistKey = SongNormalization.text(recording.artist)
            let base = GraphTitle.key(recording.title)
            guard !artistKey.isEmpty, !base.isEmpty else { continue }
            let sameCredit = neighbor.sameArtist || artistKey == SongNormalization.text(seed.artist) || isSeedCredit(recording.artist, seedKeys: seedKeys)
            // Another edition of the seed itself (remaster, single, live) is not a recommendation.
            if base == seedBase, sameCredit { editions += 1; continue }
            // The same song filed under several recording ids (single, album, remaster) appears once.
            guard seen.insert(RecommendationEngine.leadArtistKey(recording.artist) + "\u{1F}" + base).inserted else { duplicates += 1; continue }
            if sameCredit {
                guard sameKept < maxSameArtist else { continue }
                sameKept += 1; sameRank += 1
            } else {
                guard perArtist[artistKey, default: 0] < maxPerOtherArtist else { continue }
                perArtist[artistKey, default: 0] += 1; crossRank += 1
            }
            let rank = sameCredit ? sameRank : crossRank
            // Reciprocal-rank signal, normalised so the strongest cross-artist neighbour is 1. Same-artist
            // edges are weighted down because album listening inflates them.
            var signal = (1 / (rankConstant + Double(rank))) / (1 / (rankConstant + 1))
            if sameCredit { signal *= weights.sameArtist }
            if weights.discovery != 0 { signal *= pow(Double(max(recording.listenUsers, 1)), -weights.discovery) / pow(Double(max(seed.listenUsers, 1)), -weights.discovery) }
            kept.append(GraphCandidate(recording: recording, rank: rank, weight: Double(neighbor.weight) / 255, sameArtist: sameCredit, signal: min(signal, 1.25)))
            if kept.count >= limit { break }
        }
        return GraphExpansion(seed: seed, candidates: kept, droppedDuplicates: duplicates, droppedSeedEditions: editions)
    }

    /// Adds graph candidates to a live pool. A song both sources suggest gains relevance; a song only the
    /// graph suggests enters with its calibrated signal. Nothing is removed and the seed never appears.
    static func merge(
        pool: [RecommendationPoolEntry], expansion: GraphExpansion, weights: RecommendationGraphWeights,
        labels: (GraphRecording) -> (country: String?, decade: Int?)? = { _ in nil }
    ) -> (pool: [RecommendationPoolEntry], added: Int, boosted: Int) {
        // The live channels file a remaster, a single and an album cut under different titles. A graph boost would lift
        // one of them past its twin, so twins are folded into the stronger entry first.
        var entries: [RecommendationPoolEntry] = []
        var index: [String: Int] = [:]
        for entry in pool {
            let key = GraphTitle.songKey(artist: entry.artist, title: entry.title)
            if let position = index[key] {
                if entry.features.relevance > entries[position].features.relevance {
                    var stronger = entry
                    stronger.features.channels = Array(Set(entries[position].features.channels + entry.features.channels)).sorted()
                    stronger.recordingMBID = entry.recordingMBID ?? entries[position].recordingMBID
                    entries[position] = stronger
                } else {
                    entries[position].features.channels = Array(Set(entries[position].features.channels + entry.features.channels)).sorted()
                    entries[position].recordingMBID = entries[position].recordingMBID ?? entry.recordingMBID
                }
            } else {
                index[key] = entries.count
                entries.append(entry)
            }
        }
        var added = 0, boosted = 0
        for candidate in expansion.candidates {
            let recording = candidate.recording
            let songKey = GraphTitle.songKey(artist: recording.artist, title: recording.title)
            let gain = weights.relationship * candidate.signal
            if let position = index[songKey] {
                entries[position].features.relevance += gain
                entries[position].features.channels.append("rec_graph")
                if entries[position].recordingMBID == nil { entries[position].recordingMBID = UUID(uuidString: recording.mbid) }
                boosted += 1
            } else {
                var features = RecommendationCandidateFeatures(channels: ["rec_graph"], relevance: gain)
                if let found = labels(recording) {
                    features.country = found.country
                    features.beginYear = found.decade
                }
                var entry = RecommendationPoolEntry(artist: recording.artist, title: GraphTitle.display(recording.title), recordingMBID: UUID(uuidString: recording.mbid), features: features)
                entry.features.relevance = gain
                index[songKey] = entries.count
                entries.append(entry)
                added += 1
            }
        }
        return (entries.sorted { $0.features.relevance > $1.features.relevance }, added, boosted)
    }
}

// MARK: - Provider for the engine

nonisolated struct RecommendationGraphProvider: Sendable {
    var mode: @Sendable () -> RecommendationGraphMode = { .current }
    /// Same gate as every optional recommendation stage: not during start, buffering, seeking or retrying,
    /// not in Low Power Mode, not when the device is hot.
    var allowsWork: @Sendable () -> Bool = {
        RecommendationResourcePolicy.current.allowsOptionalChannels && !RecommendationPlaybackActivity.isAudioCritical
    }
    var graph: @Sendable () async -> RecommendationGraph? = { await RecommendationGraphManager.shared.activeGraph() }
    var artistBundle: @Sendable () async -> RecommendationBundle? = { await RecommendationBundleManager.shared.activeBundle() }
    var weights = RecommendationGraphWeights.standard
    var report: (@Sendable (RecommendationGraphReport) -> Void)?

    static let live = RecommendationGraphProvider()

    /// The pool with graph candidates added, or the pool unchanged.
    func merged(pool: [RecommendationPoolEntry], artist: String, title: String, aliases: [String]) async -> [RecommendationPoolEntry] {
        guard mode() == .on, allowsWork(), let graph = await graph() else { return pool }
        let started = Date()
        var report = RecommendationGraphReport()
        let names = [artist, RecommendationEngine.leadArtist(artist)] + aliases
        guard let expansion = RecommendationGraphSelector.expand(graph: graph, artistNames: names, title: title, weights: weights) else {
            report.milliseconds = Date().timeIntervalSince(started) * 1000
            self.report?(report)
            return pool
        }
        guard !Task.isCancelled, allowsWork() else { return pool }
        // Artist-model labels (country, decade) help steering and the semantic boost, but only when the graph's
        // artist rows really refer to the installed artist model.
        let compatible = await artistBundle().flatMap { bundle -> RecommendationBundle? in
            "\(bundle.manifest.bundleName)@\(bundle.manifest.version)" == graph.manifest.artistBundleCompat ? bundle : nil
        }
        let result = RecommendationGraphSelector.merge(pool: pool, expansion: expansion, weights: weights, labels: { recording in
            guard let compatible, recording.artistRow >= 0, let found = compatible.artist(row: recording.artistRow) else { return nil }
            return (found.country, found.decade)
        })
        report.seedFound = true
        report.candidates = expansion.candidates.count
        report.added = result.added
        report.boosted = result.boosted
        report.milliseconds = Date().timeIntervalSince(started) * 1000
        self.report?(report)
        return result.pool
    }
}

nonisolated struct RecommendationGraphReport: Sendable {
    var seedFound = false
    var candidates = 0
    var added = 0
    var boosted = 0
    var milliseconds = 0.0
}

// MARK: - Installation

/// Installs the graph shipped in the app, beside (and independently of) the artist model, reusing the same
/// verified, atomic, playback-gated machinery.
actor RecommendationGraphManager {
    static let shared = RecommendationGraphManager()
    static let manifestResource = "rec-graph-manifest.json"

    let root: URL
    private let environment: RecommendationBundleManager.Environment
    private var loaded: RecommendationGraph?
    private var isInstalling = false

    init(root: URL = RecommendationGraphManager.defaultRoot, environment: RecommendationBundleManager.Environment = .live) {
        self.root = root
        self.environment = environment
    }

    nonisolated static var defaultRoot: URL {
        RecommendationBundleManager.defaultRoot.appendingPathComponent("graph", isDirectory: true)
    }

    nonisolated var activeURL: URL { root.appendingPathComponent("active", isDirectory: true) }
    private var stagingURL: URL { root.appendingPathComponent("staging", isDirectory: true) }

    func installedManifest() -> RecommendationGraphManifest? {
        guard let data = try? Data(contentsOf: activeURL.appendingPathComponent("manifest.json")) else { return nil }
        return try? RecommendationGraphManifest.decode(data)
    }

    /// The graph mapped for use, or nil when none is installed or it fails to open.
    func activeGraph() -> RecommendationGraph? {
        if let loaded { return loaded }
        guard let manifest = installedManifest() else { return nil }
        loaded = try? RecommendationGraph(directory: activeURL, manifest: manifest)
        return loaded
    }

    func diskUsage() -> Int {
        guard let files = try? FileManager.default.contentsOfDirectory(at: activeURL, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        return files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    func removeAll() {
        loaded = nil
        try? FileManager.default.removeItem(at: activeURL)
        try? FileManager.default.removeItem(at: stagingURL)
    }

    func installBundledGraphIfNeeded(force: Bool = false) -> RecommendationBundleUpdateOutcome {
        guard !isInstalling else { return .skipped("already installing") }
        guard environment.allowsHeavyWork() else { return .skipped("device is busy") }
        guard let resources = environment.bundledResources else { return .skipped("no graph in this app") }
        isInstalling = true
        defer { isInstalling = false }
        let folders = [resources, resources.appendingPathComponent(RecommendationBundleManager.resourceFolder, isDirectory: true)]
        guard let folder = folders.first(where: {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent(Self.manifestResource).path)
        }) else { return .skipped("no graph in this app") }
        do {
            let manifestData = try Data(contentsOf: folder.appendingPathComponent(Self.manifestResource))
            let manifest = try RecommendationGraphManifest.decode(manifestData)
            if !force, let installed = installedManifest(), installed.version == manifest.version,
               installed.schemaVersion == manifest.schemaVersion, activeGraph() != nil {
                return .upToDate(installed.version)
            }
            try install(archive: folder.appendingPathComponent(manifest.archive.filename), manifest: manifest, manifestData: manifestData)
            return .installed(manifest.version)
        } catch is CancellationError {
            try? FileManager.default.removeItem(at: stagingURL)
            return .skipped("device is busy")
        } catch {
            try? FileManager.default.removeItem(at: stagingURL)
            return .failed("\(error)")
        }
    }

    func ensureBundledGraph(retryDelay: Duration = .seconds(20), attempts: Int = 15) async {
        for attempt in 0..<attempts {
            switch installBundledGraphIfNeeded() {
            case .skipped(let reason) where reason == "device is busy" || reason == "already installing":
                if attempt + 1 < attempts { try? await Task.sleep(for: retryDelay) }
            default:
                return
            }
            if Task.isCancelled { return }
        }
    }

    func install(archive: URL, manifest: RecommendationGraphManifest, manifestData: Data) throws {
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: stagingURL)
        try fileManager.createDirectory(at: stagingURL, withIntermediateDirectories: true)
        DeviceBackupExclusion.exclude(root)
        DeviceBackupExclusion.exclude(stagingURL)
        defer { try? fileManager.removeItem(at: stagingURL) }

        try requireIdle()
        guard try RecommendationBundleManager.sha256(of: archive) == manifest.archive.sha256 else { throw RecommendationBundleError.checksum("graph archive") }
        try requireIdle()
        let tar = stagingURL.appendingPathComponent("graph.tar")
        try RecommendationBundleManager.decompress(archive, to: tar)
        try requireIdle()
        let unpacked = stagingURL.appendingPathComponent("unpacked", isDirectory: true)
        try fileManager.createDirectory(at: unpacked, withIntermediateDirectories: true)
        try RecommendationBundleManager.untar(tar, bundleName: manifest.bundleName, expecting: manifest.files, into: unpacked)
        try? fileManager.removeItem(at: tar)
        for (name, expected) in manifest.files {
            try requireIdle()
            let url = unpacked.appendingPathComponent(name)
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
            guard size == expected.bytes else { throw RecommendationBundleError.checksum("\(name) size") }
            guard try RecommendationBundleManager.sha256(of: url) == expected.sha256 else { throw RecommendationBundleError.checksum(name) }
        }
        try manifestData.write(to: unpacked.appendingPathComponent("manifest.json"), options: .atomic)
        try requireIdle()
        _ = try RecommendationGraph(directory: unpacked, manifest: manifest)

        loaded = nil
        if fileManager.fileExists(atPath: activeURL.path) {
            _ = try fileManager.replaceItemAt(activeURL, withItemAt: unpacked)
        } else {
            try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
            try fileManager.moveItem(at: unpacked, to: activeURL)
        }
        DeviceBackupExclusion.exclude(root)
        DeviceBackupExclusion.exclude(activeURL)
    }

    private func requireIdle() throws {
        try Task.checkCancellation()
        if !environment.allowsHeavyWork() { throw CancellationError() }
    }
}
