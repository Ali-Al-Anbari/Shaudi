import Compression
import CryptoKit
import Foundation
import SQLite3

// Standalone non-production Swift verifier for Shaudi's sparse recording graph bundle.
// Tests exact iOS runtime compatibility:
//   1. SHA-256 verification of the .tar.xz archive via CryptoKit.
//   2. Streaming LZMA2 (.xz) decompression via Apple's Compression framework (COMPRESSION_LZMA).
//   3. Strict ustar tar extraction matching Shaudi's RecommendationBundleManager.untar().
//   4. Per-file SHA-256 and exact binary CSR byte-formula verification.
//   5. Memory-mapped O(1) rec_graph.csr lookup + read-only SQLite3 metadata lookup benchmarks.
//
// Compile:
//   swiftc -O verify_swift_rec_graph.swift -o work/rec_graph/verify_swift_rec_graph -lsqlite3
// Run:
//   ./work/rec_graph/verify_swift_rec_graph dist/rec-graph-manifest.json dist/shaudi-rec-graph-v1-1.0.0.tar.xz

struct RecGraphManifest: Decodable {
    struct Dimensions: Decodable {
        let nRecordings: Int
        let nEdges: Int
        let maxK: Int
        let nUniqueArtists: Int
        let csrHeaderBytes: Int
        let csrVersion: Int
    }
    struct FileEntry: Decodable {
        let bytes: Int
        let sha256: String
    }
    struct ArchiveEntry: Decodable {
        let filename: String
        let bytes: Int
        let sha256: String
    }
    let schemaVersion: Int
    let bundleName: String
    let version: String
    let dimensions: Dimensions
    let files: [String: FileEntry]
    let archive: ArchiveEntry
}

func nowUs() -> Double {
    Double(DispatchTime.now().uptimeNanoseconds) / 1_000.0
}

func sha256(of url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hasher = SHA256()
    while autoreleasepool(invoking: {
        guard let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty else { return false }
        hasher.update(data: chunk)
        return true
    }) {}
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

/// Exact streaming Apple Compression (COMPRESSION_LZMA) xz decoder matching RecommendationBundleManager.swift.
func decompressXZ(_ source: URL, to destination: URL) throws {
    FileManager.default.createFile(atPath: destination.path, contents: nil)
    let input = try FileHandle(forReadingFrom: source)
    let output = try FileHandle(forWritingTo: destination)
    defer { try? input.close(); try? output.close() }

    let outputSize = 1 << 20
    let outputBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: outputSize)
    defer { outputBuffer.deallocate() }
    let placeholder = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
    defer { placeholder.deallocate() }

    var stream = compression_stream(
        dst_ptr: placeholder, dst_size: 0,
        src_ptr: UnsafePointer(placeholder), src_size: 0,
        state: nil
    )
    guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZMA) == COMPRESSION_STATUS_OK else {
        throw NSError(domain: "VerifyRecGraph", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to init LZMA decoder"])
    }
    defer { compression_stream_destroy(&stream) }

    var finished = false
    while !finished {
        try autoreleasepool {
            let chunk = try input.read(upToCount: 1 << 18) ?? Data()
            let isLast = chunk.isEmpty
            try chunk.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                stream.src_ptr = raw.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(placeholder)
                stream.src_size = raw.count
                repeat {
                    stream.dst_ptr = outputBuffer
                    stream.dst_size = outputSize
                    let status = compression_stream_process(
                        &stream,
                        isLast ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                    )
                    let produced = outputSize - stream.dst_size
                    if produced > 0 {
                        try output.write(contentsOf: Data(bytes: outputBuffer, count: produced))
                    }
                    switch status {
                    case COMPRESSION_STATUS_OK: break
                    case COMPRESSION_STATUS_END: finished = true
                    default:
                        throw NSError(domain: "VerifyRecGraph", code: 2, userInfo: [NSLocalizedDescriptionKey: "LZMA decode error"])
                    }
                } while !finished && (stream.src_size > 0 || stream.dst_size == 0)
            }
            if isLast && !finished {
                throw NSError(domain: "VerifyRecGraph", code: 3, userInfo: [NSLocalizedDescriptionKey: "Truncated xz archive"])
            }
        }
    }
}

/// Strict ustar extractor matching RecommendationBundleManager.untar() rules.
func strictUntar(
    _ tar: URL,
    bundleName: String,
    expecting files: [String: RecGraphManifest.FileEntry],
    into directory: URL
) throws {
    let handle = try FileHandle(forReadingFrom: tar)
    defer { try? handle.close() }
    var seen = Set<String>()
    func field(_ block: Data, _ range: Range<Int>) -> String {
        let bytes = block[block.startIndex + range.lowerBound ..< block.startIndex + range.upperBound]
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }
    while true {
        guard let header = try handle.read(upToCount: 512), header.count == 512 else { break }
        if header.allSatisfy({ $0 == 0 }) { break }
        let prefix = field(header, 345..<500)
        let name = (prefix.isEmpty ? "" : prefix + "/") + field(header, 0..<100)
        let sizeText = field(header, 124..<136).trimmingCharacters(in: .whitespaces)
        let type = header[header.startIndex + 156]
        guard let size = Int(sizeText, radix: 8), size >= 0 else {
            throw NSError(domain: "VerifyRecGraph", code: 4, userInfo: [NSLocalizedDescriptionKey: "Invalid tar size"])
        }
        let padded = (size + 511) / 512 * 512
        guard type == UInt8(ascii: "0") || type == 0 else {
            if type == UInt8(ascii: "5") { continue }
            throw NSError(domain: "VerifyRecGraph", code: 5, userInfo: [NSLocalizedDescriptionKey: "Unsupported tar entry type \(type)"])
        }
        let parts = name.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, parts[0] == bundleName,
              let expected = files[parts[1]], expected.bytes == size,
              seen.insert(parts[1]).inserted else {
            throw NSError(domain: "VerifyRecGraph", code: 6, userInfo: [NSLocalizedDescriptionKey: "Unexpected tar entry \(name)"])
        }
        let destination = directory.appendingPathComponent(parts[1])
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let out = try FileHandle(forWritingTo: destination)
        defer { try? out.close() }
        var remaining = size
        while remaining > 0 {
            try autoreleasepool {
                guard let chunk = try handle.read(upToCount: min(remaining, 1 << 20)), !chunk.isEmpty else {
                    throw NSError(domain: "VerifyRecGraph", code: 7, userInfo: [NSLocalizedDescriptionKey: "Truncated tar"])
                }
                try out.write(contentsOf: chunk)
                remaining -= chunk.count
            }
        }
        if padded > size { _ = try handle.read(upToCount: padded - size) }
    }
    guard seen == Set(files.keys) else {
        throw NSError(domain: "VerifyRecGraph", code: 8, userInfo: [NSLocalizedDescriptionKey: "Missing expected files"])
    }
}

struct MappedCSRGraph {
    let data: Data
    let nRecordings: Int
    let nEdges: Int
    let maxK: Int
    let offsetsPos: Int
    let artistRowsPos: Int
    let sameMaskPos: Int
    let targetsPos: Int
    let weightsPos: Int

    init(url: URL) throws {
        self.data = try Data(contentsOf: url, options: .alwaysMapped)
        guard data.count >= 24 else {
            throw NSError(domain: "VerifyRecGraph", code: 10, userInfo: [NSLocalizedDescriptionKey: "CSR too small"])
        }
        let magic = String(data: data.subdata(in: 0..<4), encoding: .ascii)
        guard magic == "SHRG" else {
            throw NSError(domain: "VerifyRecGraph", code: 11, userInfo: [NSLocalizedDescriptionKey: "Bad magic \(magic ?? "nil")"])
        }
        let (ver, n, e, k, flags) = data.withUnsafeBytes { raw -> (UInt32, UInt32, UInt32, UInt32, UInt32) in
            let p = raw.baseAddress!
            return (
                p.loadUnaligned(fromByteOffset: 4, as: UInt32.self),
                p.loadUnaligned(fromByteOffset: 8, as: UInt32.self),
                p.loadUnaligned(fromByteOffset: 12, as: UInt32.self),
                p.loadUnaligned(fromByteOffset: 16, as: UInt32.self),
                p.loadUnaligned(fromByteOffset: 20, as: UInt32.self)
            )
        }
        precondition(ver == 1 && flags == 1, "Unsupported CSR header version=\(ver) flags=\(flags)")
        self.nRecordings = Int(n)
        self.nEdges = Int(e)
        self.maxK = Int(k)
        self.offsetsPos = 24
        self.artistRowsPos = offsetsPos + 4 * (nRecordings + 1)
        self.sameMaskPos = artistRowsPos + 4 * nRecordings
        self.targetsPos = sameMaskPos + 4 * nRecordings
        self.weightsPos = targetsPos + 4 * nEdges
        precondition(data.count == weightsPos + nEdges, "CSR byte length mismatch")
    }

    /// O(1) zero-allocation-style neighbor lookup directly from memory-mapped pages.
    @inline(__always)
    func neighbors(of row: Int, crossArtistOnly: Bool = false) -> [(target: Int, weight: UInt8, sameArtist: Bool, artistRowId: Int32)] {
        precondition(row >= 0 && row < nRecordings)
        return data.withUnsafeBytes { raw in
            let base = raw.baseAddress!
            let start = Int(base.loadUnaligned(fromByteOffset: offsetsPos + row * 4, as: UInt32.self))
            let end = Int(base.loadUnaligned(fromByteOffset: offsetsPos + (row + 1) * 4, as: UInt32.self))
            let mask = base.loadUnaligned(fromByteOffset: sameMaskPos + row * 4, as: UInt32.self)
            var out: [(Int, UInt8, Bool, Int32)] = []
            out.reserveCapacity(end - start)
            for idx in start..<end {
                let local = idx - start
                let isSame = ((mask >> local) & 1) != 0
                if crossArtistOnly && isSame { continue }
                let target = Int(base.loadUnaligned(fromByteOffset: targetsPos + idx * 4, as: UInt32.self))
                let w = base.load(fromByteOffset: weightsPos + idx, as: UInt8.self)
                let aRow = base.loadUnaligned(fromByteOffset: artistRowsPos + target * 4, as: Int32.self)
                out.append((target, w, isSame, aRow))
            }
            return out
        }
    }
}

func percentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    let idx = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * p)))
    return sorted[idx]
}

guard CommandLine.arguments.count >= 3 else {
    fputs("Usage: verify_swift_rec_graph <manifest.json> <bundle.tar.xz> [output.json]\n", stderr)
    exit(1)
}

let manifestURL = URL(fileURLWithPath: CommandLine.arguments[1])
let archiveURL = URL(fileURLWithPath: CommandLine.arguments[2])
let outJsonURL = CommandLine.arguments.count >= 4 ? URL(fileURLWithPath: CommandLine.arguments[3]) : nil

let decoder = JSONDecoder()
decoder.keyDecodingStrategy = .convertFromSnakeCase
let manifest = try decoder.decode(RecGraphManifest.self, from: Data(contentsOf: manifestURL))

// 1. Archive SHA-256 verification
let tSha0 = nowUs()
let actualArchSha = try sha256(of: archiveURL)
let archShaMs = (nowUs() - tSha0) / 1000.0
precondition(actualArchSha == manifest.archive.sha256, "Archive SHA-256 mismatch!")

// 2. Decompress via Apple Compression (COMPRESSION_LZMA) + strict ustar unpack
let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("shaudi_swift_rec_verify_\(UUID().uuidString)")
try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmpDir) }

let tarURL = tmpDir.appendingPathComponent("bundle.tar")
let unpackedURL = tmpDir.appendingPathComponent("unpacked")
try FileManager.default.createDirectory(at: unpackedURL, withIntermediateDirectories: true)

let tDec0 = nowUs()
try decompressXZ(archiveURL, to: tarURL)
let decompressMs = (nowUs() - tDec0) / 1000.0

let tUntar0 = nowUs()
try strictUntar(tarURL, bundleName: manifest.bundleName, expecting: manifest.files, into: unpackedURL)
let untarMs = (nowUs() - tUntar0) / 1000.0

for (name, expected) in manifest.files {
    let url = unpackedURL.appendingPathComponent(name)
    let size = (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
    let fileSha = try sha256(of: url)
    precondition(size == expected.bytes, "\(name) size mismatch")
    precondition(fileSha == expected.sha256, "\(name) sha256 mismatch")
}

// 3. Memory-map CSR & open SQLite read-only
let graph = try MappedCSRGraph(url: unpackedURL.appendingPathComponent("rec_graph.csr"))
precondition(graph.nRecordings == manifest.dimensions.nRecordings)
precondition(graph.nEdges == manifest.dimensions.nEdges)
precondition(graph.maxK == manifest.dimensions.maxK)

var db: OpaquePointer?
let sqlitePath = unpackedURL.appendingPathComponent("rec_catalog.sqlite").path
precondition(sqlite3_open_v2(sqlitePath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, "Failed to open SQLite")
defer { sqlite3_close(db) }

var mbidStmt: OpaquePointer?
precondition(sqlite3_prepare_v2(db, "SELECT row_id FROM recordings WHERE mbid = ?1 LIMIT 1", -1, &mbidStmt, nil) == SQLITE_OK)
defer { sqlite3_finalize(mbidStmt) }

var nameStmt: OpaquePointer?
precondition(sqlite3_prepare_v2(db, """
    SELECT r.row_id FROM recordings r
    JOIN rec_artists a ON a.rec_artist_id = r.rec_artist_id
    WHERE a.norm_name = ?1 AND r.norm_title = ?2
    ORDER BY r.row_id ASC LIMIT 1
    """, -1, &nameStmt, nil) == SQLITE_OK)
defer { sqlite3_finalize(nameStmt) }

var fetchStmt: OpaquePointer?
precondition(sqlite3_prepare_v2(db, """
    SELECT r.row_id, a.name, r.title, a.artist_row_id
    FROM recordings r JOIN rec_artists a ON a.rec_artist_id = r.rec_artist_id
    WHERE r.row_id = ?1
    """, -1, &fetchStmt, nil) == SQLITE_OK)
defer { sqlite3_finalize(fetchStmt) }

// Sample 1000 real MBIDs + (norm_artist, norm_title) pairs spread across the full catalog
var sampleMBIDs: [(Int, String, String, String)] = []
var sampleStmt: OpaquePointer?
let step = max(1, graph.nRecordings / 1000)
let sampleSQL = """
    SELECT r.row_id, r.mbid, a.norm_name, r.norm_title
    FROM recordings r JOIN rec_artists a ON a.rec_artist_id = r.rec_artist_id
    WHERE r.row_id % \(step) = 0 LIMIT 1000
    """
precondition(sqlite3_prepare_v2(db, sampleSQL, -1, &sampleStmt, nil) == SQLITE_OK)
while sqlite3_step(sampleStmt) == SQLITE_ROW {
    let rid = Int(sqlite3_column_int(sampleStmt, 0))
    let mbid = String(cString: sqlite3_column_text(sampleStmt, 1))
    let na = String(cString: sqlite3_column_text(sampleStmt, 2))
    let nt = String(cString: sqlite3_column_text(sampleStmt, 3))
    sampleMBIDs.append((rid, mbid, na, nt))
}
sqlite3_finalize(sampleStmt)

// 4. Benchmark O(1) CSR neighbor lookup (10,000 queries across full catalog)
var rngState: UInt64 = 0x123456789abcdef0
func nextRand(_ bound: Int) -> Int {
    rngState ^= rngState >> 12
    rngState ^= rngState << 25
    rngState ^= rngState >> 27
    return Int((rngState &* 0x2545F4914F6CDD1D) % UInt64(bound))
}

// Warmup
var sinkEdges = 0
for i in 0..<200 {
    sinkEdges += graph.neighbors(of: (i * 97) % graph.nRecordings).count
}

var csrTimesUs: [Double] = []
csrTimesUs.reserveCapacity(10_000)
for _ in 0..<10_000 {
    let row = nextRand(graph.nRecordings)
    let t0 = nowUs()
    let nbrs = graph.neighbors(of: row, crossArtistOnly: false)
    let dt = nowUs() - t0
    sinkEdges += nbrs.count
    csrTimesUs.append(dt)
}
csrTimesUs.sort()

// 5. Benchmark SQLite MBID lookup, (norm_artist, norm_title) lookup, and full E2E (seed -> 24 hydrated tracks)
let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
var mbidTimesUs: [Double] = []
var nameTimesUs: [Double] = []
var e2eTimesUs: [Double] = []

for (expectedRow, mbid, na, nt) in sampleMBIDs {
    // MBID lookup
    let t0 = nowUs()
    sqlite3_reset(mbidStmt)
    sqlite3_bind_text(mbidStmt, 1, mbid, -1, SQLITE_TRANSIENT)
    precondition(sqlite3_step(mbidStmt) == SQLITE_ROW)
    let gotRow = Int(sqlite3_column_int(mbidStmt, 0))
    mbidTimesUs.append(nowUs() - t0)
    precondition(gotRow == expectedRow)

    // (norm_artist, norm_title) lookup
    let t1 = nowUs()
    sqlite3_reset(nameStmt)
    sqlite3_bind_text(nameStmt, 1, na, -1, SQLITE_TRANSIENT)
    sqlite3_bind_text(nameStmt, 2, nt, -1, SQLITE_TRANSIENT)
    precondition(sqlite3_step(nameStmt) == SQLITE_ROW)
    _ = sqlite3_column_int(nameStmt, 0)
    nameTimesUs.append(nowUs() - t1)

    // End-to-end: (norm_artist, norm_title) -> O(1) CSR expand -> hydrate top 12 cross-artist tracks from SQLite
    let t2 = nowUs()
    sqlite3_reset(nameStmt)
    sqlite3_bind_text(nameStmt, 1, na, -1, SQLITE_TRANSIENT)
    sqlite3_bind_text(nameStmt, 2, nt, -1, SQLITE_TRANSIENT)
    if sqlite3_step(nameStmt) == SQLITE_ROW {
        let seedRow = Int(sqlite3_column_int(nameStmt, 0))
        let xart = graph.neighbors(of: seedRow, crossArtistOnly: true)
        for nb in xart.prefix(12) {
            sqlite3_reset(fetchStmt)
            sqlite3_bind_int(fetchStmt, 1, Int32(nb.target))
            if sqlite3_step(fetchStmt) == SQLITE_ROW {
                sinkEdges += Int(sqlite3_column_int(fetchStmt, 0))
            }
        }
    }
    e2eTimesUs.append(nowUs() - t2)
}
mbidTimesUs.sort()
nameTimesUs.sort()
e2eTimesUs.sort()

let result: [String: Any] = [
    "status": "PASSED",
    "apple_compression_lzma_verified": true,
    "strict_ustar_verified": true,
    "n_recordings": graph.nRecordings,
    "n_edges": graph.nEdges,
    "max_k": graph.maxK,
    "archive_sha256_ms": (archShaMs * 10).rounded() / 10,
    "apple_lzma_decompress_ms": (decompressMs * 10).rounded() / 10,
    "strict_untar_ms": (untarMs * 10).rounded() / 10,
    "csr_mmap_lookup_us": [
        "n_queries": csrTimesUs.count,
        "mean": (csrTimesUs.reduce(0, +) / Double(csrTimesUs.count) * 100).rounded() / 100,
        "p50": (percentile(csrTimesUs, 0.50) * 100).rounded() / 100,
        "p95": (percentile(csrTimesUs, 0.95) * 100).rounded() / 100,
        "p99": (percentile(csrTimesUs, 0.99) * 100).rounded() / 100,
    ],
    "sqlite_mbid_lookup_us": [
        "n_queries": mbidTimesUs.count,
        "p50": (percentile(mbidTimesUs, 0.50) * 100).rounded() / 100,
        "p95": (percentile(mbidTimesUs, 0.95) * 100).rounded() / 100,
        "p99": (percentile(mbidTimesUs, 0.99) * 100).rounded() / 100,
    ],
    "sqlite_artist_title_lookup_us": [
        "n_queries": nameTimesUs.count,
        "p50": (percentile(nameTimesUs, 0.50) * 100).rounded() / 100,
        "p95": (percentile(nameTimesUs, 0.95) * 100).rounded() / 100,
        "p99": (percentile(nameTimesUs, 0.99) * 100).rounded() / 100,
    ],
    "e2e_seed_to_12_hydrated_xart_tracks_us": [
        "n_queries": e2eTimesUs.count,
        "p50": (percentile(e2eTimesUs, 0.50) * 100).rounded() / 100,
        "p95": (percentile(e2eTimesUs, 0.95) * 100).rounded() / 100,
        "p99": (percentile(e2eTimesUs, 0.99) * 100).rounded() / 100,
    ],
    "sink_check": sinkEdges,
]

let jsonData = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
let jsonString = String(data: jsonData, encoding: .utf8)! + "\n"
print(jsonString, terminator: "")
if let outJsonURL {
    try jsonString.write(to: outJsonURL, atomically: true, encoding: .utf8)
}
