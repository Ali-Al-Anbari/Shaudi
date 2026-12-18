import Accelerate
import Foundation

// Standalone non-production Swift Accelerate verifier for Phase 3.1 packaged bundles.
// Verifies byte-level compatibility of artist_factors.i8, artist_norms.f16, als_yty.f64,
// and tag_projector.f32, and benchmarks exact chunked Int8->AMX scan + LAPACK dposv_ fold-in.

struct BundleManifest: Decodable {
    struct Dimensions: Decodable {
        let n_artists: Int
        let factors: Int
        let projector_vocab_size: Int
    }
    struct ModelParams: Decodable {
        let regularization: Double
    }
    let version: String
    let dimensions: Dimensions
    let model_params: ModelParams
}

func nowMs() -> Double {
    Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000.0
}

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: verify_swift_bundle <path/to/shaudi-rec-bundle-v1>\n", stderr)
    exit(1)
}

let bundleDir = URL(fileURLWithPath: CommandLine.arguments[1])
let manifestData = try Data(contentsOf: bundleDir.appendingPathComponent("manifest.json"))
let manifest = try JSONDecoder().decode(BundleManifest.self, from: manifestData)

let N = manifest.dimensions.n_artists
let D = manifest.dimensions.factors
let V = manifest.dimensions.projector_vocab_size
let reg = manifest.model_params.regularization

// 1. Memory-map raw binary tensors exactly as iOS will
let factorsData = try Data(contentsOf: bundleDir.appendingPathComponent("artist_factors.i8"), options: .mappedIfSafe)
let normsData = try Data(contentsOf: bundleDir.appendingPathComponent("artist_norms.f16"), options: .mappedIfSafe)
let ytyData = try Data(contentsOf: bundleDir.appendingPathComponent("als_yty.f64"))
let projData = try Data(contentsOf: bundleDir.appendingPathComponent("tag_projector.f32"))

precondition(factorsData.count == N * D, "artist_factors.i8 byte count mismatch: \(factorsData.count) != \(N * D)")
precondition(normsData.count == N * 2, "artist_norms.f16 byte count mismatch: \(normsData.count) != \(N * 2)")
precondition(ytyData.count == D * D * 8, "als_yty.f64 byte count mismatch")

// Verify tag_projector.f32 binary header
let magic = String(data: projData.subdata(in: 0..<4), encoding: .ascii)
precondition(magic == "SHPR", "Unexpected tag_projector magic: \(magic ?? "nil")")
let expectedProjBytes = 16 + V * 4 + V * D * 4 + D * 4 + 4
precondition(projData.count == expectedProjBytes, "tag_projector.f32 size mismatch: \(projData.count) != \(expectedProjBytes)")

// 2. Load Y^T Y (Float64[D x D]) and run exact 64x64 ALS fold-in via LAPACK dposv_
var yty = [Double](repeating: 0.0, count: D * D)
_ = yty.withUnsafeMutableBytes { dst in ytyData.copyBytes(to: dst) }

// Synthetic 15-artist user history (rows 0..<15 with weights 5.0)
let sampleHistory = Array(0..<min(15, N))
let sampleWeights = [Double](repeating: 5.0, count: sampleHistory.count)

func solveExactFoldIn(indices: [Int], weights: [Double]) -> [Float] {
    var A = yty // symmetric positive semi-definite
    for i in 0..<D {
        A[i * D + i] += reg
    }
    var b = [Double](repeating: 0.0, count: D)

    factorsData.withUnsafeBytes { fRaw in
        normsData.withUnsafeBytes { nRaw in
            let fPtr = fRaw.bindMemory(to: Int8.self).baseAddress!
            let nPtr = nRaw.bindMemory(to: Float16.self).baseAddress!
            var v = [Double](repeating: 0.0, count: D)
            for (idx, c) in zip(indices, weights) {
                let scale = Double(Float(nPtr[idx])) / 127.0
                let rowOff = idx * D
                for d in 0..<D {
                    v[d] = Double(fPtr[rowOff + d]) * scale
                    b[d] += (1.0 + c) * v[d]
                }
                for r in 0..<D {
                    let cvr = c * v[r]
                    let rOff = r * D
                    for col in 0..<D {
                        A[rOff + col] += cvr * v[col]
                    }
                }
            }
        }
    }

    var uplo: Int8 = Int8(UnicodeScalar("U").value)
    var n = __CLPK_integer(D)
    var nrhs: __CLPK_integer = 1
    var lda = n
    var ldb = n
    var info: __CLPK_integer = 0
    dposv_(&uplo, &n, &nrhs, &A, &lda, &b, &ldb, &info)
    precondition(info == 0, "LAPACK dposv_ failed with info=\(info)")
    return b.map { Float($0) }
}

// Warmup + benchmark LAPACK fold-in
var userVec = solveExactFoldIn(indices: sampleHistory, weights: sampleWeights)
let tFold0 = nowMs()
for _ in 0..<50 {
    userVec = solveExactFoldIn(indices: sampleHistory, weights: sampleWeights)
}
let foldMs = (nowMs() - tFold0) / 50.0

// 3. Benchmark chunked Int8 -> AMX exact dot-product scan over all N artists
let chunkRows = 4096
var scratchF32 = [Float](repeating: 0.0, count: chunkRows * D)
var scores = [Float](repeating: 0.0, count: N)
var scales = [Float](repeating: 0.0, count: N)
normsData.withUnsafeBytes { nRaw in
    let nPtr = nRaw.bindMemory(to: Float16.self).baseAddress!
    for i in 0..<N {
        scales[i] = Float(nPtr[i]) / 127.0
    }
}

func scanAllArtists(query: [Float]) -> (Int, Float) {
    factorsData.withUnsafeBytes { fRaw in
        let fPtr = fRaw.bindMemory(to: Int8.self).baseAddress!
        var offset = 0
        while offset < N {
            let rows = min(chunkRows, N - offset)
            vDSP_vflt8(fPtr.advanced(by: offset * D), 1, &scratchF32, 1, vDSP_Length(rows * D))
            cblas_sgemv(
                CblasRowMajor,
                CblasNoTrans,
                Int32(rows),
                Int32(D),
                1.0,
                scratchF32,
                Int32(D),
                query,
                1,
                0.0,
                &scores[offset],
                1
            )
            offset += rows
        }
    }
    vDSP_vmul(scores, 1, scales, 1, &scores, 1, vDSP_Length(N))
    var bestIdx = 0
    var bestVal: Float = -Float.greatestFiniteMagnitude
    for i in 0..<N {
        if scores[i] > bestVal {
            bestVal = scores[i]
            bestIdx = i
        }
    }
    return (bestIdx, bestVal)
}

_ = scanAllArtists(query: userVec)
let tScan0 = nowMs()
var topResult = (0, Float(0))
for _ in 0..<10 {
    topResult = scanAllArtists(query: userVec)
}
let scanMs = (nowMs() - tScan0) / 10.0

let out: [String: Any] = [
    "swift_accelerate_verified": true,
    "bundle_version": manifest.version,
    "n_artists": N,
    "factors": D,
    "projector_vocab_size": V,
    "lapack_dposv_foldin_ms": round(foldMs * 1000.0) / 1000.0,
    "chunked_int8_amx_scan_ms": round(scanMs * 1000.0) / 1000.0,
    "scratch_ram_kb": (chunkRows * D * 4) / 1024,
    "top_row_id": topResult.0,
    "top_score": round(Double(topResult.1) * 10000.0) / 10000.0,
]
let json = try JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys])
print(String(data: json, encoding: .utf8)!)
