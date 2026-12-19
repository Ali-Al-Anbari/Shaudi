import SQLite3
import XCTest
@testable import Shaudi

/// A small recording graph in the real file formats, with the traps the production graph has:
/// other editions of the seed, one song under two recording ids, many same-artist neighbours, a collaboration
/// credit, and several neighbours from one artist.
nonisolated enum SyntheticGraph {
    struct Row { let artist: String; let artistMBID: String; let title: String; let artistRow: Int; let users: Int }

    static let rows: [Row] = [
        Row(artist: "Seed Artist", artistMBID: "a0", title: "Seed Song", artistRow: 5, users: 900),                         // 0
        Row(artist: "Seed Artist", artistMBID: "a0", title: "Seed Song - Remastered 2011", artistRow: 5, users: 200),        // 1 edition of the seed
        Row(artist: "Other A", artistMBID: "a1", title: "Song A1", artistRow: 6, users: 500),                                // 2
        Row(artist: "Other A", artistMBID: "a1", title: "Song A2", artistRow: 6, users: 400),                                // 3
        Row(artist: "Other A", artistMBID: "a1", title: "Song A3", artistRow: 6, users: 300),                                // 4 over the per-artist cap
        Row(artist: "Other B", artistMBID: "a2", title: "Song B", artistRow: -1, users: 100),                                // 5
        Row(artist: "Seed Artist & Friend", artistMBID: "a3", title: "Collab Song", artistRow: -1, users: 250),              // 6 collaboration
        Row(artist: "Seed Artist", artistMBID: "a0", title: "Same One", artistRow: 5, users: 800),                           // 7
        Row(artist: "Seed Artist", artistMBID: "a0", title: "Same Two", artistRow: 5, users: 700),                           // 8
        Row(artist: "Seed Artist", artistMBID: "a0", title: "Same Three", artistRow: 5, users: 600),                         // 9
        Row(artist: "Other C", artistMBID: "a4", title: "Dup Song", artistRow: 7, users: 350),                               // 10
        Row(artist: "Other C", artistMBID: "a4", title: "Dup Song - Remastered 2011", artistRow: 7, users: 50),              // 11 same song, other id
        Row(artist: "Other D", artistMBID: "a5", title: "Song D", artistRow: 8, users: 20),                                  // 12
        Row(artist: "Isolated", artistMBID: "a6", title: "Alone", artistRow: -1, users: 10)                                  // 13
    ]
    /// Seed neighbours, strongest first, with the same-artist bit for those the graph itself files under the seed's artist.
    static let seedNeighbors: [(row: Int, weight: Int, same: Bool)] = [
        (7, 250, true), (1, 240, true), (2, 160, false), (8, 230, true), (3, 150, false), (6, 140, false), (4, 130, false),
        (9, 220, true), (5, 120, false), (10, 110, false), (11, 100, false), (12, 90, false)
    ]

    static func write(into directory: URL, version: String = "1.0.0", mutateCSR: (inout Data) -> Void = { _ in }) throws -> (manifest: RecommendationGraphManifest, manifestData: Data, archive: URL) {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let n = rows.count
        var neighbors: [[(row: Int, weight: Int, same: Bool)]] = Array(repeating: [], count: n)
        neighbors[0] = seedNeighbors
        for row in 1..<n where row != 13 { neighbors[row] = [(0, 200, false)] }
        let e = neighbors.reduce(0) { $0 + $1.count }

        var csr = Data()
        func put(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { csr.append(contentsOf: $0) } }
        csr.append(contentsOf: Array("SHRG".utf8))
        [1, UInt32(n), UInt32(e), 24, 1].forEach(put)
        var running: UInt32 = 0
        put(0)
        for list in neighbors { running += UInt32(list.count); put(running) }
        for row in rows { put(UInt32(bitPattern: Int32(row.artistRow))) }
        for list in neighbors {
            var mask: UInt32 = 0
            for (index, item) in list.enumerated() where item.same { mask |= 1 << UInt32(index) }
            put(mask)
        }
        for list in neighbors { for item in list { put(UInt32(item.row)) } }
        for list in neighbors { for item in list { csr.append(UInt8(item.weight)) } }
        mutateCSR(&csr)

        let sqliteURL = directory.appendingPathComponent("rec_catalog.sqlite")
        try? FileManager.default.removeItem(at: sqliteURL)
        var db: OpaquePointer?
        guard sqlite3_open(sqliteURL.path, &db) == SQLITE_OK else { throw RecommendationBundleError.malformed("test db") }
        var statements = [
            "CREATE TABLE bundle_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID",
            "CREATE TABLE rec_artists (rec_artist_id INTEGER PRIMARY KEY, artist_mbid TEXT NOT NULL UNIQUE, artist_row_id INTEGER NOT NULL, name TEXT NOT NULL, norm_name TEXT NOT NULL)",
            "CREATE INDEX idx_rec_artists_norm ON rec_artists(norm_name)",
            "CREATE TABLE recordings (row_id INTEGER PRIMARY KEY, mbid TEXT NOT NULL UNIQUE, rec_artist_id INTEGER NOT NULL, title TEXT NOT NULL, norm_title TEXT NOT NULL, listen_users INTEGER NOT NULL)",
            "CREATE INDEX idx_recordings_artist_title ON recordings(rec_artist_id, norm_title)"
        ]
        var artistIDs: [String: Int] = [:]
        for row in rows where artistIDs[row.artistMBID] == nil {
            let id = artistIDs.count; artistIDs[row.artistMBID] = id
            statements.append("INSERT INTO rec_artists VALUES (\(id), '\(row.artistMBID)', \(row.artistRow), '\(row.artist)', '\(SongNormalization.text(row.artist))')")
        }
        for (index, row) in rows.enumerated() {
            let mbid = String(format: "00000000-0000-0000-0000-%012d", index)
            statements.append("INSERT INTO recordings VALUES (\(index), '\(mbid)', \(artistIDs[row.artistMBID]!), '\(row.title)', '\(SongNormalization.text(row.title))', \(row.users))")
        }
        // Padding so the file clears the manifest's minimum size even with so few rows.
        statements.append("CREATE TABLE padding (x BLOB)")
        statements.append("INSERT INTO padding VALUES (zeroblob(8192))")
        for sql in statements { guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { sqlite3_close(db); throw RecommendationBundleError.malformed("test sql \(sql)") } }
        sqlite3_close(db)
        let csrURL = directory.appendingPathComponent("rec_graph.csr")
        try csr.write(to: csrURL)
        let sqliteData = try Data(contentsOf: sqliteURL)

        let bundleName = "synthetic-graph"
        let tar = SyntheticBundle.tar(bundleName: bundleName, files: [("\(bundleName)/rec_graph.csr", csr), ("\(bundleName)/rec_catalog.sqlite", sqliteData)])
        let compressed = SyntheticBundle.compress(tar)
        let archive = directory.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".tar.xz")
        try compressed.write(to: archive)
        let manifest = RecommendationGraphManifest(
            schemaVersion: 1, bundleName: bundleName, version: version, artistBundleCompat: "x@1",
            dimensions: .init(nRecordings: n, nEdges: e, maxK: 24, nUniqueArtists: artistIDs.count, csrHeaderBytes: 24, csrVersion: 1),
            files: [
                "rec_graph.csr": .init(bytes: csr.count, sha256: SyntheticBundle.sha256(csr)),
                "rec_catalog.sqlite": .init(bytes: sqliteData.count, sha256: SyntheticBundle.sha256(sqliteData))
            ],
            archive: .init(filename: archive.lastPathComponent, bytes: compressed.count, sha256: SyntheticBundle.sha256(compressed))
        )
        let encoder = JSONEncoder(); encoder.keyEncodingStrategy = .convertToSnakeCase
        return (manifest, try encoder.encode(manifest), archive)
    }
}

final class RecommendationGraphTests: XCTestCase {
    private func open(_ work: URL) throws -> RecommendationGraph {
        let built = try SyntheticGraph.write(into: work.appendingPathComponent("g"))
        return try RecommendationGraph(directory: work.appendingPathComponent("g"), manifest: built.manifest)
    }

    // MARK: Manifest and reader

    func testManifestRejectsInconsistentDimensionsAndFiles() throws {
        let work = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: work) }
        let built = try SyntheticGraph.write(into: work.appendingPathComponent("g"))
        XCTAssertNoThrow(try RecommendationGraphManifest.decode(built.manifestData))
        var text = String(decoding: built.manifestData, as: UTF8.self)
        text = text.replacingOccurrences(of: "\"n_edges\":\(built.manifest.dimensions.nEdges)", with: "\"n_edges\":\(built.manifest.dimensions.nEdges + 1)")
        XCTAssertThrowsError(try RecommendationGraphManifest.decode(Data(text.utf8)))
        XCTAssertThrowsError(try RecommendationGraphManifest.decode(Data("{}".utf8)))
    }

    func testReaderLooksUpSongsAndReadsNeighboursWithoutTheNetwork() throws {
        let work = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: work) }
        let graph = try open(work)
        XCTAssertEqual(graph.row(artistNames: ["Seed Artist"], title: "Seed Song"), 0)
        XCTAssertEqual(graph.row(artistNames: ["seed artist"], title: "Seed Song (Remastered 2011)"), 0, "an edition resolves to the base song")
        XCTAssertEqual(graph.row(artistNames: ["Nobody", "Seed Artist"], title: "Seed Song"), 0, "aliases are tried")
        XCTAssertNil(graph.row(artistNames: ["Seed Artist"], title: "Unknown Song"))
        XCTAssertNil(graph.row(artistNames: ["Unknown"], title: "Seed Song"))
        let neighbors = graph.neighbors(of: 0)
        XCTAssertEqual(neighbors.count, SyntheticGraph.seedNeighbors.count)
        XCTAssertEqual(neighbors.first, GraphNeighbor(row: 7, weight: 250, sameArtist: true))
        XCTAssertFalse(neighbors.first { $0.row == 2 }!.sameArtist)
        XCTAssertEqual(graph.artistRow(of: 0), 5)
        XCTAssertNil(graph.artistRow(of: 5))
        XCTAssertEqual(graph.hydrate(rows: [2, 5]).map(\.title), ["Song A1", "Song B"])
        XCTAssertTrue(graph.neighbors(of: 9_999).isEmpty)
        XCTAssertEqual(graph.row(mbid: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!), 3)
    }

    func testReaderRejectsTruncatedOrCorruptedFiles() throws {
        let work = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: work) }
        let built = try SyntheticGraph.write(into: work.appendingPathComponent("g"))
        let csrURL = work.appendingPathComponent("g/rec_graph.csr")
        var data = try Data(contentsOf: csrURL)
        try data.dropLast(10).write(to: csrURL)
        XCTAssertThrowsError(try RecommendationGraph(directory: work.appendingPathComponent("g"), manifest: built.manifest))
        data[0] = 0x58   // wrong magic
        try data.write(to: csrURL)
        XCTAssertThrowsError(try RecommendationGraph(directory: work.appendingPathComponent("g"), manifest: built.manifest))
    }

    // MARK: Candidate selection

    func testExpansionKeepsVarietyAndDropsEditionsDuplicatesAndCollaborationsOfTheSeedArtist() throws {
        let work = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: work) }
        let graph = try open(work)
        let expansion = try XCTUnwrap(RecommendationGraphSelector.expand(graph: graph, artistNames: ["Seed Artist"], title: "Seed Song"))
        let titles = expansion.candidates.map(\.recording.title)
        XCTAssertFalse(titles.contains("Seed Song - Remastered 2011"), "another edition of the seed")
        XCTAssertEqual(expansion.droppedSeedEditions, 1)
        XCTAssertEqual(titles.filter { $0.hasPrefix("Dup Song") }.count, 1, "one song, one entry")
        XCTAssertEqual(expansion.droppedDuplicates, 1)
        XCTAssertLessThanOrEqual(expansion.candidates.filter { $0.recording.artist == "Other A" }.count, RecommendationGraphSelector.maxPerOtherArtist)
        let same = expansion.candidates.filter(\.sameArtist)
        XCTAssertLessThanOrEqual(same.count, RecommendationGraphSelector.maxSameArtist, "album-order trap")
        XCTAssertTrue(same.contains { $0.recording.title == "Collab Song" } || same.count == RecommendationGraphSelector.maxSameArtist,
                      "a credit that includes the seed artist counts as the seed's own")
        XCTAssertEqual(expansion.candidates.first { !$0.sameArtist }?.signal, 1, "the strongest cross-artist neighbour is 1")
        for candidate in expansion.candidates where candidate.sameArtist { XCTAssertLessThan(candidate.signal, 0.4) }
        // Cross-artist neighbours come out in weight order.
        let cross = expansion.candidates.filter { !$0.sameArtist }.map(\.signal)
        XCTAssertEqual(cross, cross.sorted(by: >))
        XCTAssertNil(RecommendationGraphSelector.expand(graph: graph, artistNames: ["Seed Artist"], title: "Not In The Graph"))
        XCTAssertNil(RecommendationGraphSelector.expand(graph: graph, artistNames: ["Isolated"], title: "Alone"), "no neighbours")
    }

    func testSeedCreditDetectionIsWordBased() {
        XCTAssertTrue(RecommendationGraphSelector.isSeedCredit("Justice & Tame Impala", seedKeys: ["tame impala"]))
        XCTAssertTrue(RecommendationGraphSelector.isSeedCredit("Miles Davis Quintet", seedKeys: ["miles davis"]))
        XCTAssertFalse(RecommendationGraphSelector.isSeedCredit("Mileseyes", seedKeys: ["miles"]))
        XCTAssertFalse(RecommendationGraphSelector.isSeedCredit("Other A", seedKeys: ["seed artist"]))
    }

    func testMergeBoostsKnownSongsAddsNewOnesAndNeverTheSeed() throws {
        let work = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: work) }
        let graph = try open(work)
        let expansion = try XCTUnwrap(RecommendationGraphSelector.expand(graph: graph, artistNames: ["Seed Artist"], title: "Seed Song"))
        var live = RecommendationCandidateFeatures(channels: ["deezer_radio"]); live.relevance = 0.5
        let pool = [RecommendationPoolEntry(artist: "Other A", title: "Song A1", features: live),
                    RecommendationPoolEntry(artist: "Live Only", title: "Elsewhere", features: .init(channels: ["deezer_radio"], relevance: 0.9))]
        let result = RecommendationGraphSelector.merge(pool: pool, expansion: expansion, weights: .standard, labels: { _ in ("LB", 1990) })
        XCTAssertEqual(result.boosted, 1)
        XCTAssertEqual(result.added, expansion.candidates.count - 1)
        let boosted = try XCTUnwrap(result.pool.first { $0.title == "Song A1" })
        XCTAssertEqual(boosted.features.relevance, 0.5 + RecommendationGraphWeights.standard.relationship, accuracy: 1e-9)
        XCTAssertTrue(boosted.features.channels.contains("rec_graph") && boosted.features.channels.contains("deezer_radio"))
        let added = try XCTUnwrap(result.pool.first { $0.title == "Song B" })
        XCTAssertEqual(added.features.channels, ["rec_graph"])
        XCTAssertEqual(added.features.country, "LB")
        XCTAssertNotNil(added.recordingMBID)
        XCTAssertFalse(result.pool.contains { $0.title.hasPrefix("Seed Song") })
        XCTAssertTrue(result.pool.contains { $0.title == "Elsewhere" }, "live candidates are kept")
        XCTAssertEqual(result.pool.map(\.features.relevance), result.pool.map(\.features.relevance).sorted(by: >))
        // Calibrated: nothing from the graph alone outranks a strong live candidate by itself.
        XCTAssertLessThan(added.features.relevance, 0.9)
    }

    func testMergeFoldsTwinsInTheLivePoolSoABoostCannotLiftBoth() throws {
        let work = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: work) }
        let graph = try open(work)
        let expansion = try XCTUnwrap(RecommendationGraphSelector.expand(graph: graph, artistNames: ["Seed Artist"], title: "Seed Song"))
        let pool = [RecommendationPoolEntry(artist: "Other A", title: "Song A1", features: .init(channels: ["listenbrainz"], relevance: 0.4)),
                    RecommendationPoolEntry(artist: "Other A", title: "Song A1 - Remastered 2011", features: .init(channels: ["deezer_radio"], relevance: 0.6))]
        let result = RecommendationGraphSelector.merge(pool: pool, expansion: expansion, weights: .standard)
        let twins = result.pool.filter { GraphTitle.key($0.title) == "song a1" }
        XCTAssertEqual(twins.count, 1)
        XCTAssertEqual(Set(twins[0].features.channels), ["listenbrainz", "deezer_radio", "rec_graph"])
    }

    func testProviderLeavesThePoolUntouchedWhenOffBusyOrWithoutAGraph() async throws {
        let work = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: work) }
        let graph = try open(work)
        let pool = [RecommendationPoolEntry(artist: "Live", title: "Song", features: .init(channels: ["deezer_radio"], relevance: 1))]
        func provider(mode: RecommendationGraphMode, busy: Bool = false, withGraph: Bool = true) -> RecommendationGraphProvider {
            var p = RecommendationGraphProvider()
            p.mode = { mode }; p.allowsWork = { !busy }; p.graph = { withGraph ? graph : nil }; p.artistBundle = { nil }
            return p
        }
        for p in [provider(mode: .off), provider(mode: .on, busy: true), provider(mode: .on, withGraph: false)] {
            let result = await p.merged(pool: pool, artist: "Seed Artist", title: "Seed Song", aliases: [])
            XCTAssertEqual(result, pool)
        }
        let unknown = await provider(mode: .on).merged(pool: pool, artist: "Nobody", title: "Nothing", aliases: [])
        XCTAssertEqual(unknown, pool, "unsupported seeds keep the existing engine")
        let merged = await provider(mode: .on).merged(pool: pool, artist: "Seed Artist", title: "Seed Song", aliases: [])
        XCTAssertGreaterThan(merged.count, pool.count)
    }

    func testGraphModeIsOffByDefault() {
        let key = RecommendationGraphMode.defaultsKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        UserDefaults.standard.removeObject(forKey: key)
        XCTAssertEqual(RecommendationGraphMode.current, .off)
    }

    // MARK: Installation

    func testBundledGraphInstallsOnceUpgradesAndKeepsThePreviousOneWhenTheNewOneIsDamaged() async throws {
        let work = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: work) }
        func resources(_ built: (manifest: RecommendationGraphManifest, manifestData: Data, archive: URL), name: String) throws -> URL {
            let folder = work.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: built.archive, to: folder.appendingPathComponent(built.manifest.archive.filename))
            try built.manifestData.write(to: folder.appendingPathComponent(RecommendationGraphManager.manifestResource))
            return folder
        }
        let v1 = try resources(try SyntheticGraph.write(into: work.appendingPathComponent("s1"), version: "1.0.0"), name: "r1")
        let v2 = try resources(try SyntheticGraph.write(into: work.appendingPathComponent("s2"), version: "1.1.0"), name: "r2")
        let bad = try resources(try SyntheticGraph.write(into: work.appendingPathComponent("s3"), version: "2.0.0", mutateCSR: { $0[$0.count - 1] ^= 0xFF; $0[$0.count - 2] ^= 0xFF }), name: "r3")
        // A damaged archive whose checksum still matches its manifest would pass verification, so damage the archive itself.
        let badArchive = bad.appendingPathComponent(try RecommendationGraphManifest.decode(try Data(contentsOf: bad.appendingPathComponent(RecommendationGraphManager.manifestResource))).archive.filename)
        var archiveBytes = try Data(contentsOf: badArchive); archiveBytes[archiveBytes.count / 2] ^= 0xFF; try archiveBytes.write(to: badArchive)

        let root = work.appendingPathComponent("root")
        func manager(_ resources: URL?, busy: Bool = false) -> RecommendationGraphManager {
            RecommendationGraphManager(root: root, environment: .init(allowsHeavyWork: { !busy }, bundledResources: resources))
        }
        let busy = await manager(v1, busy: true).installBundledGraphIfNeeded()
        XCTAssertEqual(busy, .skipped("device is busy"))
        let none = await manager(nil).installBundledGraphIfNeeded()
        XCTAssertEqual(none, .skipped("no graph in this app"))
        let missing = await manager(v1).activeGraph()
        XCTAssertNil(missing)
        let first = await manager(v1).installBundledGraphIfNeeded()
        XCTAssertEqual(first, .installed("1.0.0"))
        let again = await manager(v1).installBundledGraphIfNeeded()
        XCTAssertEqual(again, .upToDate("1.0.0"))
        let upgraded = await manager(v2).installBundledGraphIfNeeded()
        XCTAssertEqual(upgraded, .installed("1.1.0"))
        let failed = await manager(bad).installBundledGraphIfNeeded()
        guard case .failed = failed else { return XCTFail("\(failed)") }
        let current = manager(v2)
        let version = await current.installedManifest()?.version
        XCTAssertEqual(version, "1.1.0", "the working graph stays")
        let graph = await current.activeGraph()
        XCTAssertNotNil(graph)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("staging").path), "staging cleaned up")
        // It does not share a folder with the artist model.
        XCTAssertNotEqual(RecommendationGraphManager.defaultRoot, RecommendationBundleManager.defaultRoot)
    }

    // MARK: The graph shipped in this build

    func testShippedGraphInstallsFromTheAppAndAnswersRealQueries() async throws {
        let root = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let manager = RecommendationGraphManager(root: root, environment: .init(allowsHeavyWork: { true }, bundledResources: Bundle.main.resourceURL))
        let start = Date()
        let outcome = await manager.installBundledGraphIfNeeded()
        print("[shipped-graph] \(outcome) in \(Date().timeIntervalSince(start)) s")
        guard case .installed = outcome else { return XCTFail("\(outcome)") }
        let active = await manager.activeGraph()
        let graph = try XCTUnwrap(active)
        XCTAssertEqual(graph.count, 200_000)
        let row = try XCTUnwrap(graph.row(artistNames: ["Radiohead"], title: "Creep"))
        let expansion = try XCTUnwrap(RecommendationGraphSelector.expand(graph: graph, artistNames: ["Radiohead"], title: "Creep"))
        XCTAssertEqual(expansion.seed.row, row)
        XCTAssertGreaterThanOrEqual(expansion.candidates.count, 10)
        XCTAssertLessThanOrEqual(expansion.candidates.filter(\.sameArtist).count, RecommendationGraphSelector.maxSameArtist)
        let second = await manager.installBundledGraphIfNeeded()
        XCTAssertEqual(second, .upToDate("1.0.0"))
    }
}
