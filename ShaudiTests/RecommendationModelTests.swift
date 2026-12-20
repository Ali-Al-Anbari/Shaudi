import Compression
import CryptoKit
import Foundation
import Network
import SQLite3
import XCTest
@testable import Shaudi

// Phase 3.2 gates: bundle installation and the latent model's maths. Everything runs on a small
// synthetic bundle in temporary folders.

// MARK: - Synthetic bundle

nonisolated enum SyntheticBundle {
    static let d = 64
    static let vocabulary = ["g:rock", "g:jazz", "a:US", "e:1990"]

    /// `n` artists in two taste clusters: even rows near direction A, odd rows near direction B.
    static func factors(n: Int) -> [[Double]] {
        var generator = SeededGenerator(seed: 7)
        let a = (0..<d).map { $0 < 32 ? 1.0 : 0.0 }, b = (0..<d).map { $0 >= 32 ? 1.0 : 0.0 }
        return (0..<n).map { row in
            let base = row % 2 == 0 ? a : b
            let noisy = base.map { $0 + Double.random(in: -0.35...0.35, using: &generator) }
            let norm = noisy.reduce(0) { $0 + $1 * $1 }.squareRoot()
            return noisy.map { $0 / norm }
        }
    }

    static func write(into directory: URL, n: Int = 40, name: String = "synthetic-bundle", version: String = "1.0.0") throws -> (manifest: RecommendationBundleManifest, unit: [[Double]]) {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let unit = factors(n: n)
        var i8 = Data()
        var quantised: [[Double]] = []
        for row in unit {
            let q = row.map { Int8(max(-127, min(127, ($0 * 127).rounded()))) }
            i8.append(contentsOf: q.map { UInt8(bitPattern: $0) })
            quantised.append(q.map { Double($0) / 127 })
        }
        // Artists differ in popularity, so their stored norms differ: 0.5, 1, 1.5, 2 by row.
        var norms = Data()
        for row in 0..<n { var half = Float16(0.5 + Double(row % 4) * 0.5).bitPattern; withUnsafeBytes(of: &half) { norms.append(contentsOf: $0) } }
        var gram = [Double](repeating: 0, count: d * d)
        for (row, unitRow) in quantised.enumerated() {
            let norm = 0.5 + Double(row % 4) * 0.5
            let v = unitRow.map { $0 * norm }
            for i in 0..<d { for j in 0..<d { gram[i * d + j] += v[i] * v[j] } }
        }
        var gramData = Data()
        for var value in gram { withUnsafeBytes(of: &value) { gramData.append(contentsOf: $0) } }

        let v = vocabulary.count
        var projector = Data("SHPR".utf8)
        for var word in [UInt32(1), UInt32(v), UInt32(d)] { withUnsafeBytes(of: &word) { projector.append(contentsOf: $0) } }
        var generator = SeededGenerator(seed: 11)
        func appendFloats(_ values: [Float]) { for var f in values { withUnsafeBytes(of: &f) { projector.append(contentsOf: $0) } } }
        appendFloats([Float](repeating: 1, count: v))
        // "rock" and "US" point at cluster A, "jazz" and "1990" at cluster B.
        appendFloats((0..<v * d).map { index in
            let token = index / d, dim = index % d
            let isA = token == 0 || token == 2
            return ((isA ? dim < 32 : dim >= 32) ? 0.3 : 0.0) + Float.random(in: -0.01...0.01, using: &generator)
        })
        appendFloats([Float](repeating: 0, count: d))
        appendFloats([0.0219])

        let vocabData = try JSONEncoder().encode(vocabulary)
        let catalog = directory.appendingPathComponent("catalog.sqlite")
        try? FileManager.default.removeItem(at: catalog)
        var db: OpaquePointer?
        guard sqlite3_open(catalog.path, &db) == SQLITE_OK else { throw RecommendationBundleError.malformed("test db") }
        func run(_ sql: String) { sqlite3_exec(db, sql, nil, nil, nil) }
        run("CREATE TABLE bundle_meta(key TEXT PRIMARY KEY, value TEXT)")
        run("CREATE TABLE artists(row_id INTEGER PRIMARY KEY, mbid TEXT, name TEXT, norm_name TEXT, iso_country TEXT, era_decade INTEGER, popularity_rank INTEGER, listen_users INTEGER, is_collab INTEGER, top_tags TEXT)")
        run("CREATE TABLE artist_aliases(alias_norm TEXT, row_id INTEGER)")
        for (key, value) in [("n_train_users", "1000"), ("bm25_avg_user_weight", "50"), ("bm25_k1", "1.2"), ("bm25_b", "0.75"), ("als_regularization", "0.02")] {
            run("INSERT INTO bundle_meta VALUES('\(key)','\(value)')")
        }
        for row in 0..<n {
            run("INSERT INTO artists VALUES(\(row),'00000000-0000-0000-0000-\(String(format: "%012d", row))','Artist \(row)','artist \(row)','US',1990,\(row),\(100 + row),1,'')")
        }
        run("INSERT INTO artist_aliases VALUES('nickname zero',0)")
        sqlite3_close(db)

        let files: [String: Data] = [
            "artist_factors.i8": i8, "artist_norms.f16": norms, "als_yty.f64": gramData,
            "tag_projector.f32": projector, "tag_vocab.json": vocabData, "catalog.sqlite": try Data(contentsOf: catalog)
        ]
        for (fileName, data) in files { try data.write(to: directory.appendingPathComponent(fileName)) }
        let manifest = RecommendationBundleManifest(
            schemaVersion: 1, bundleName: name, version: version,
            dimensions: .init(nArtists: n, factors: d, projectorVocabSize: v),
            files: files.mapValues { .init(bytes: $0.count, sha256: sha256($0)) },
            archive: .init(filename: "x.tar.xz", bytes: 1, sha256: String(repeating: "0", count: 64))
        )
        return (manifest, unit)
    }

    static func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    static func tar(bundleName: String, files: [(name: String, data: Data)]) -> Data {
        var out = Data()
        for file in files {
            var header = [UInt8](repeating: 0, count: 512)
            func put(_ text: String, at offset: Int) { for (i, b) in text.utf8.enumerated() { header[offset + i] = b } }
            put(file.name, at: 0)
            put("0000644", at: 100); put("0000000", at: 108); put("0000000", at: 116)
            put(String(file.data.count, radix: 8).leftPad(11), at: 124)
            put("00000000000", at: 136)
            put("        ", at: 148)
            header[156] = UInt8(ascii: "0")
            put("ustar", at: 257); put("00", at: 263)
            let sum = header.reduce(0) { $0 + Int($1) }
            put(String(sum, radix: 8).leftPad(6) + "\0 ", at: 148)
            out.append(contentsOf: header)
            out.append(file.data)
            out.append(Data(repeating: 0, count: (512 - file.data.count % 512) % 512))
        }
        out.append(Data(repeating: 0, count: 1024))
        return out
    }

    static func compress(_ data: Data) -> Data {
        let capacity = data.count + 4096
        var out = Data(count: capacity)
        let size = out.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, capacity, src.bindMemory(to: UInt8.self).baseAddress!, data.count, nil, COMPRESSION_LZMA)
            }
        }
        return out.prefix(size)
    }

    /// A valid archive for the manifest, plus the manifest rewritten to describe that archive.
    static func archive(of directory: URL, manifest: RecommendationBundleManifest, mutate: (inout [(name: String, data: Data)]) -> Void = { _ in }) throws -> (archive: URL, manifest: RecommendationBundleManifest, manifestData: Data) {
        var entries = try manifest.files.keys.sorted().map { (name: "\(manifest.bundleName)/\($0)", data: try Data(contentsOf: directory.appendingPathComponent($0))) }
        mutate(&entries)
        let compressed = compress(tar(bundleName: manifest.bundleName, files: entries))
        let url = directory.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".tar.xz")
        try compressed.write(to: url)
        let rewritten = RecommendationBundleManifest(
            schemaVersion: manifest.schemaVersion, bundleName: manifest.bundleName, version: manifest.version,
            dimensions: manifest.dimensions, files: manifest.files,
            archive: .init(filename: url.lastPathComponent, bytes: compressed.count, sha256: sha256(compressed))
        )
        let encoder = JSONEncoder(); encoder.keyEncodingStrategy = .convertToSnakeCase
        return (url, rewritten, try encoder.encode(rewritten))
    }
}

private extension String {
    func leftPad(_ width: Int) -> String { String(repeating: "0", count: max(0, width - count)) + self }
}

nonisolated struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed &* 0x9E3779B97F4A7C15 | 1 }
    mutating func next() -> UInt64 {
        state ^= state << 13; state ^= state >> 7; state ^= state << 17
        return state
    }
}

func temporaryDirectory() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("shaudi-model-tests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private let unmetered = RecommendationBundleManager.Environment(allowsHeavyWork: { true }, bundledResources: nil)

// MARK: - Installation

final class RecommendationBundleInstallTests: XCTestCase {
    func testInstallVerifiesAndActivatesBundle() async throws {
        let work = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: work) }
        let source = work.appendingPathComponent("source")
        let (manifest, _) = try SyntheticBundle.write(into: source)
        let built = try SyntheticBundle.archive(of: source, manifest: manifest)
        let manager = RecommendationBundleManager(root: work.appendingPathComponent("root"), environment: unmetered)

        let before = await manager.activeBundle()
        XCTAssertNil(before)
        try await manager.install(archive: built.archive, manifest: built.manifest, manifestData: built.manifestData)
        let installed = await manager.installedManifest()
        XCTAssertEqual(installed?.version, "1.0.0")
        let bundle = await manager.activeBundle()
        XCTAssertEqual(bundle?.count, 40)
        XCTAssertEqual(bundle?.artist(name: "Artist 3")?.row, 3)
        XCTAssertEqual(bundle?.artist(name: "nickname zero")?.row, 0, "aliases resolve")
        let aliases = bundle?.aliases(forNames: ["Artist 0", "Artist 3", "Nobody Known"]) ?? [:]
        XCTAssertEqual(aliases["Artist 0"], ["nickname zero"], "search learns aliases for the library's artists only")
        XCTAssertEqual(aliases["Artist 3"] ?? [], [])
        XCTAssertNil(aliases["Nobody Known"])
        let staging = work.appendingPathComponent("root/staging").path
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging), "staging is cleaned up")
    }

    func testCorruptArchiveKeepsPreviousBundleAndLeavesNoDebris() async throws {
        let work = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: work) }
        let source = work.appendingPathComponent("source")
        let (manifest, _) = try SyntheticBundle.write(into: source)
        let manager = RecommendationBundleManager(root: work.appendingPathComponent("root"), environment: unmetered)
        let good = try SyntheticBundle.archive(of: source, manifest: manifest)
        try await manager.install(archive: good.archive, manifest: good.manifest, manifestData: good.manifestData)

        // A newer version whose one file was altered after the manifest was written.
        let newer = RecommendationBundleManifest(
            schemaVersion: 1, bundleName: manifest.bundleName, version: "2.0.0", dimensions: manifest.dimensions,
            files: manifest.files, archive: manifest.archive
        )
        let tampered = try SyntheticBundle.archive(of: source, manifest: newer) { entries in
            let index = entries.firstIndex { $0.name.hasSuffix("tag_vocab.json") }!
            entries[index].data[entries[index].data.startIndex] ^= 0x01
        }
        do {
            try await manager.install(archive: tampered.archive, manifest: tampered.manifest, manifestData: tampered.manifestData)
            XCTFail("a tampered file must be rejected")
        } catch { XCTAssertTrue(error is RecommendationBundleError) }
        let version = await manager.installedManifest()?.version
        XCTAssertEqual(version, "1.0.0")
        let bundle = await manager.activeBundle()
        XCTAssertNotNil(bundle, "the previous bundle still works")
        XCTAssertFalse(FileManager.default.fileExists(atPath: work.appendingPathComponent("root/staging").path))
    }

    func testArchiveChecksumMismatchTruncationAndUnsafePathsAreRejected() async throws {
        let work = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: work) }
        let source = work.appendingPathComponent("source")
        let (manifest, _) = try SyntheticBundle.write(into: source)
        let manager = RecommendationBundleManager(root: work.appendingPathComponent("root"), environment: unmetered)
        let good = try SyntheticBundle.archive(of: source, manifest: manifest)

        var wrongHash = good.manifest
        wrongHash = RecommendationBundleManifest(schemaVersion: 1, bundleName: wrongHash.bundleName, version: "9", dimensions: wrongHash.dimensions, files: wrongHash.files,
            archive: .init(filename: "x", bytes: 1, sha256: String(repeating: "a", count: 64)))
        await assertInstallFails(manager, good.archive, wrongHash, good.manifestData)

        let truncated = work.appendingPathComponent("truncated.tar.xz")
        let bytes = try Data(contentsOf: good.archive)
        try bytes.prefix(bytes.count / 2).write(to: truncated)
        let truncatedManifest = RecommendationBundleManifest(schemaVersion: 1, bundleName: manifest.bundleName, version: "9", dimensions: manifest.dimensions, files: manifest.files,
            archive: .init(filename: "t", bytes: bytes.count / 2, sha256: SyntheticBundle.sha256(Data(bytes.prefix(bytes.count / 2)))))
        await assertInstallFails(manager, truncated, truncatedManifest, good.manifestData)

        for hostile in ["../escape.bin", "/etc/passwd", "\(manifest.bundleName)/../../escape", "\(manifest.bundleName)/unexpected.bin"] {
            let built = try SyntheticBundle.archive(of: source, manifest: manifest) { $0.append((hostile, Data([1, 2, 3]))) }
            await assertInstallFails(manager, built.archive, built.manifest, built.manifestData)
        }
        let leaked = FileManager.default.fileExists(atPath: work.appendingPathComponent("escape.bin").path)
        XCTAssertFalse(leaked)
        let none = await manager.activeBundle()
        XCTAssertNil(none, "failed installs never create an active bundle")
    }

    func testManifestValidationRejectsInconsistentSizesAndSchemas() throws {
        let work = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: work) }
        let (manifest, _) = try SyntheticBundle.write(into: work.appendingPathComponent("s"))
        var files = manifest.files
        files["artist_factors.i8"] = .init(bytes: 5, sha256: String(repeating: "0", count: 64))
        let bad = RecommendationBundleManifest(schemaVersion: 1, bundleName: "b", version: "1", dimensions: manifest.dimensions, files: files, archive: manifest.archive)
        XCTAssertThrowsError(try bad.validate())
        let future = RecommendationBundleManifest(schemaVersion: 2, bundleName: "b", version: "1", dimensions: manifest.dimensions, files: manifest.files, archive: manifest.archive)
        XCTAssertThrowsError(try future.validate())
        XCTAssertThrowsError(try RecommendationBundleManifest.decode(Data("{}".utf8)))
    }

    /// A folder shaped like the app's resources: the manifest and its archive.
    private func appResources(_ source: URL, version: String, mutate: (inout [(name: String, data: Data)]) -> Void = { _ in }) throws -> URL {
        let (manifest, _) = try SyntheticBundle.write(into: source, version: version)
        let built = try SyntheticBundle.archive(of: source, manifest: manifest, mutate: mutate)
        let folder = source.deletingLastPathComponent().appendingPathComponent("resources-\(version)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: built.archive, to: folder.appendingPathComponent(built.manifest.archive.filename))
        try built.manifestData.write(to: folder.appendingPathComponent(RecommendationBundleManager.manifestResource))
        return folder
    }

    func testBundledModelInstallsOnceWithoutAnyNetworkAndUpgradesWithTheApp() async throws {
        let work = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: work) }
        let v1 = try appResources(work.appendingPathComponent("s1"), version: "1.0.0")
        let v2 = try appResources(work.appendingPathComponent("s2"), version: "1.1.0")
        let root = work.appendingPathComponent("root")
        func manager(_ resources: URL?, busy: Bool = false) -> RecommendationBundleManager {
            RecommendationBundleManager(root: root, environment: .init(allowsHeavyWork: { !busy }, bundledResources: resources))
        }

        let none = await manager(nil).installBundledModelIfNeeded()
        XCTAssertEqual(none, .skipped("no model in this app"))
        let busy = await manager(v1, busy: true).installBundledModelIfNeeded()
        XCTAssertEqual(busy, .skipped("device is busy"))
        let missing = await manager(v1).activeBundle()
        XCTAssertNil(missing, "nothing is installed until the install runs")

        let first = await manager(v1).installBundledModelIfNeeded()
        XCTAssertEqual(first, .installed("1.0.0"))
        let again = await manager(v1).installBundledModelIfNeeded()
        XCTAssertEqual(again, .upToDate("1.0.0"))
        // An app update that carries a newer model replaces it, as a fresh process would see it.
        let updated = await manager(v2).installBundledModelIfNeeded()
        XCTAssertEqual(updated, .installed("1.1.0"))
        let version = await manager(v2).installedManifest()?.version
        XCTAssertEqual(version, "1.1.0")

        // A damaged installed model is repaired from the app on the next launch.
        try Data("broken".utf8).write(to: root.appendingPathComponent("active/catalog.sqlite"))
        let repaired = await manager(v2).installBundledModelIfNeeded()
        XCTAssertEqual(repaired, .installed("1.1.0"))
        let reopened = await manager(v2).activeBundle()
        XCTAssertNotNil(reopened)
    }

    /// The real model shipped in this build: found in the app, unpacked, verified and opened without any network use.
    func testShippedModelInstallsFromTheAppBundle() async throws {
        let root = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let path = await withCheckedContinuation { (continuation: CheckedContinuation<NWPath.Status, Never>) in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { monitor.cancel(); continuation.resume(returning: $0.status) }
            monitor.start(queue: DispatchQueue(label: "shaudi.test.path"))
        }
        print("[shipped-model] network path status: \(path)")
        let manager = RecommendationBundleManager(root: root, environment: .init(allowsHeavyWork: { true }, bundledResources: Bundle.main.resourceURL))
        let start = Date()
        let outcome = await manager.installBundledModelIfNeeded()
        print("[shipped-model] outcome \(outcome) in \(Date().timeIntervalSince(start)) s")
        guard case .installed(let version) = outcome else { return XCTFail("\(outcome)") }
        let bundle = await manager.activeBundle()
        XCTAssertEqual(bundle?.count, 150_000)
        XCTAssertEqual(bundle?.manifest.version, version)
        XCTAssertEqual(bundle?.artist(name: "Radiohead")?.name, "Radiohead")
        let second = await manager.installBundledModelIfNeeded()
        XCTAssertEqual(second, .upToDate(version))
    }

    func testDamagedBundledModelFallsBackToThePreviousOne() async throws {
        let work = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: work) }
        let good = try appResources(work.appendingPathComponent("s1"), version: "1.0.0")
        let bad = try appResources(work.appendingPathComponent("s2"), version: "2.0.0") { entries in
            let index = entries.firstIndex { $0.name.hasSuffix("als_yty.f64") }!
            entries[index].data[entries[index].data.startIndex] ^= 0x01
        }
        let root = work.appendingPathComponent("root")
        let environment = { (resources: URL) in RecommendationBundleManager.Environment(allowsHeavyWork: { true }, bundledResources: resources) }
        let installed = await RecommendationBundleManager(root: root, environment: environment(good)).installBundledModelIfNeeded()
        XCTAssertEqual(installed, .installed("1.0.0"))
        let manager = RecommendationBundleManager(root: root, environment: environment(bad))
        let outcome = await manager.installBundledModelIfNeeded()
        guard case .failed = outcome else { return XCTFail("\(outcome)") }
        let version = await manager.installedManifest()?.version
        XCTAssertEqual(version, "1.0.0")
        let still = await manager.activeBundle()
        XCTAssertNotNil(still, "the previous model keeps working")
    }

    func testLearnedTasteSurvivesAModelUpdate() async throws {
        let work = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: work) }
        let v1 = try appResources(work.appendingPathComponent("s1"), version: "1.0.0")
        let v2 = try appResources(work.appendingPathComponent("s2"), version: "1.1.0")
        let root = work.appendingPathComponent("root")
        func manager(_ r: URL) -> RecommendationBundleManager { RecommendationBundleManager(root: root, environment: .init(allowsHeavyWork: { true }, bundledResources: r)) }
        let first = manager(v1)
        _ = await first.installBundledModelIfNeeded()
        let taste = RecommendationTasteStore(fileURL: work.appendingPathComponent("taste.json"), bundle: { await manager(v2).activeBundle() })
        let now = Date()
        await taste.rebuild(from: (0..<12).map { RecommendationListeningEvent(
            identity: SongIdentity(artist: "Artist \($0)", title: "S"), listenedDuration: 190, authoritativeDuration: 200,
            startedAt: now, completionOutcome: .naturalCompletion, confirmedPlay: true, source: .recommendations) }, now: now)
        await taste.record(.moreLikeThis, artist: "Artist 3")
        let before = await taste.snapshot()
        let vectorsBefore = await taste.vectors()
        XCTAssertNotNil(vectorsBefore)

        _ = await manager(v2).installBundledModelIfNeeded()
        let after = await taste.snapshot()
        XCTAssertEqual(before, after, "evidence is kept by artist, not by model version")
        let vectorsAfter = await taste.vectors()
        XCTAssertNotNil(vectorsAfter, "interests are rebuilt against the new model")
    }

    private func assertInstallFails(_ manager: RecommendationBundleManager, _ archive: URL, _ manifest: RecommendationBundleManifest, _ data: Data, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await manager.install(archive: archive, manifest: manifest, manifestData: data)
            XCTFail("install should have failed", file: file, line: line)
        } catch {}
    }
}

// MARK: - Latent model maths

final class RecommendationLatentModelTests: XCTestCase {
    private func makeBundle(n: Int = 40) throws -> (RecommendationBundle, [[Double]], URL) {
        let directory = temporaryDirectory()
        let (manifest, unit) = try SyntheticBundle.write(into: directory, n: n)
        return (try RecommendationBundle(directory: directory, manifest: manifest), unit, directory)
    }

    func testFoldInMatchesAnIndependentSolve() throws {
        let (bundle, _, directory) = try makeBundle(); defer { try? FileManager.default.removeItem(at: directory) }
        let history = [0, 2, 4, 6].map { RecommendationBundle.HistoryItem(row: $0, plays: Double($0 + 1), listenUsers: 100 + $0) }
        let vector = try XCTUnwrap(bundle.foldIn(history))

        // Independent reference: normal equations built straight from the definition and solved by Gauss-Jordan.
        let d = 64
        let reg = 0.02, k1 = 1.2, b = 0.75, users = 1000.0, avg = 50.0
        let raw = history.map { 1 + log1p($0.plays) }
        let length = (1 - b) + b * raw.reduce(0, +) / avg
        let rows = (0..<40).map { bundle.factor(row: $0) }
        var a = [[Double]](repeating: [Double](repeating: 0, count: d + 1), count: d)
        for r in rows { for i in 0..<d { for j in 0..<d { a[i][j] += r[i] * r[j] } } }
        for i in 0..<d { a[i][i] += reg }
        for (index, item) in history.enumerated() {
            let idf = max(0.1, log(users) - log1p(Double(item.listenUsers)))
            let c = raw[index] * (k1 + 1) / (k1 * length + raw[index]) * idf
            let v = rows[item.row]
            for i in 0..<d { for j in 0..<d { a[i][j] += c * v[i] * v[j] }; a[i][d] += (1 + c) * v[i] }
        }
        for col in 0..<d {
            let pivot = (col..<d).max { abs(a[$0][col]) < abs(a[$1][col]) }!
            a.swapAt(col, pivot)
            let p = a[col][col]
            for j in 0...d { a[col][j] /= p }
            for row in 0..<d where row != col {
                let f = a[row][col]
                if f != 0 { for j in 0...d { a[row][j] -= f * a[col][j] } }
            }
        }
        for i in 0..<d { XCTAssertEqual(Double(vector[i]), a[i][d], accuracy: 2e-4) }
        XCTAssertNil(bundle.foldIn([]))
        XCTAssertNil(bundle.foldIn([.init(row: 9999, plays: 3, listenUsers: 10)]))
    }

    func testChunkedScanEqualsBruteForceAcrossChunkBoundaries() throws {
        let (bundle, unit, directory) = try makeBundle(n: 9_000); defer { try? FileManager.default.removeItem(at: directory) }
        let query = unit[1234].map { Float($0) }
        let queryNorm = query.reduce(0) { $0 + $1 * $1 }.squareRoot()
        let unitQuery = query.map { $0 / queryNorm }
        let found = bundle.nearest(to: query, count: 10, excluding: [1234])
        var expected = (0..<9_000).filter { $0 != 1234 }.map { row -> (Int, Double) in
            // The scan's own definition: the dot product of the stored int8 direction with the unit query.
            let v = bundle.unitVector(row: row)
            return (row, Double(zip(v, unitQuery).reduce(0) { $0 + $1.0 * $1.1 }))
        }
        expected.sort { $0.1 > $1.1 }
        XCTAssertEqual(found.map(\.row), expected.prefix(10).map(\.0))
        XCTAssertEqual(found.first.map { Double($0.score) } ?? 0, expected[0].1, accuracy: 1e-3)
    }

    func testClustersSeparateAndColdStartProjectionLandsInTheRightCluster() throws {
        let (bundle, _, directory) = try makeBundle(); defer { try? FileManager.default.removeItem(at: directory) }
        let neighbours = bundle.nearest(to: bundle.unitVector(row: 0), count: 10, excluding: [0])
        XCTAssertTrue(neighbours.allSatisfy { $0.row % 2 == 0 }, "the neighbours of an A artist are A artists")
        let rock = try XCTUnwrap(bundle.synthesize(genres: ["Rock"], country: "US", decade: nil))
        let jazz = try XCTUnwrap(bundle.synthesize(genres: ["Jazz"], country: nil, decade: 1990))
        XCTAssertEqual(bundle.nearest(to: rock, count: 5).map { $0.row % 2 }, [0, 0, 0, 0, 0])
        XCTAssertEqual(bundle.nearest(to: jazz, count: 5).map { $0.row % 2 }, [1, 1, 1, 1, 1])
        XCTAssertNil(bundle.synthesize(genres: ["unknown genre"], country: nil, decade: nil))
    }

    func testCountryNamesMapToIsoCodes() {
        XCTAssertEqual(CountryCodes.iso("Turkey"), "TR")
        XCTAssertEqual(CountryCodes.iso("United States"), "US")
        XCTAssertEqual(CountryCodes.iso("Egypt"), "EG")
        XCTAssertEqual(CountryCodes.iso("jp"), "JP")
        XCTAssertNil(CountryCodes.iso("Atlantis"))
    }
}
