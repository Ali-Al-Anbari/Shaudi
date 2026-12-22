//
//  RecommendationBundleManager.swift
//  Shaudi
//

import Compression
import CryptoKit
import Foundation
import SQLite3

// The offline recommendation model ships inside the app as a versioned archive (`shaudi-rec-bundle-v1`):
// artist factors, norms, the ALS Gram matrix, the tag projector and a catalog. The manager
// unpacks it in the background after launch, verifies every byte, and swaps it in atomically.
// Whatever goes wrong, the previously active bundle (or none) keeps working, and nothing is
// ever shown to the listener: recommendations simply use the live providers alone.

nonisolated struct RecommendationBundleManifest: Codable, Sendable, Equatable {
    struct Dimensions: Codable, Sendable, Equatable {
        let nArtists: Int
        let factors: Int
        let projectorVocabSize: Int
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
    let dimensions: Dimensions
    let files: [String: File]
    let archive: Archive

    static let supportedSchema = 1
    static let requiredFiles = [
        "artist_factors.i8", "artist_norms.f16", "als_yty.f64", "tag_projector.f32", "tag_vocab.json", "catalog.sqlite"
    ]

    static func decode(_ data: Data) throws -> RecommendationBundleManifest {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let manifest: RecommendationBundleManifest
        do { manifest = try decoder.decode(RecommendationBundleManifest.self, from: data) } catch {
            throw RecommendationBundleError.malformed("manifest")
        }
        try manifest.validate()
        return manifest
    }

    // Sizes follow from the dimensions, so a manifest that disagrees with itself is rejected
    // before anything is unpacked or opened.
    func validate() throws {
        let n = dimensions.nArtists, d = dimensions.factors, v = dimensions.projectorVocabSize
        guard schemaVersion == Self.supportedSchema, d == 64, n > 0, v > 0,
              !bundleName.isEmpty, !bundleName.contains("/"), !version.isEmpty,
              Set(files.keys) == Set(Self.requiredFiles),
              files["artist_factors.i8"]?.bytes == n * d,
              files["artist_norms.f16"]?.bytes == n * 2,
              files["als_yty.f64"]?.bytes == d * d * 8,
              files["tag_projector.f32"]?.bytes == 16 + 4 * v * (1 + d) + 4 * d + 4,
              files.values.allSatisfy({ $0.sha256.count == 64 }),
              archive.sha256.count == 64, !archive.filename.contains("/"), archive.bytes > 0
        else { throw RecommendationBundleError.malformed("manifest dimensions") }
    }
}

nonisolated enum RecommendationBundleError: Error, Equatable {
    case notAllowed(String)
    case malformed(String)
    case checksum(String)
    case extraction(String)
}

nonisolated enum RecommendationBundleUpdateOutcome: Equatable, Sendable {
    case upToDate(String)
    case installed(String)
    case skipped(String)
    case failed(String)
}

actor RecommendationBundleManager {
    static let shared = RecommendationBundleManager()

    /// Names of the model files inside the app bundle.
    static let manifestResource = "rec-model-manifest.json"
    static let resourceFolder = "RecommendationModel"

    struct Environment: Sendable {
        /// True when optional heavy work may run now (not Low Power, cool enough, audio not at a delicate moment).
        var allowsHeavyWork: @Sendable () -> Bool
        /// The app's resource folder, where the shipped model archive and manifest live.
        var bundledResources: URL?

        static let live = Environment(
            allowsHeavyWork: { RecommendationResourcePolicy.current.allowsOptionalChannels && !RecommendationPlaybackActivity.isAudioCritical },
            bundledResources: Bundle.main.resourceURL
        )
    }

    let root: URL
    private let environment: Environment
    private var loaded: RecommendationBundle?
    private var isInstalling = false

    init(
        root: URL = RecommendationBundleManager.defaultRoot,
        environment: Environment = .live
    ) {
        self.root = root
        self.environment = environment
    }

    nonisolated static var defaultRoot: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Shaudi/Recommendations", isDirectory: true)
    }

    nonisolated var activeURL: URL { root.appendingPathComponent("active", isDirectory: true) }
    private var stagingURL: URL { root.appendingPathComponent("staging", isDirectory: true) }

    // MARK: Reading what is installed

    func installedManifest() -> RecommendationBundleManifest? {
        guard let data = try? Data(contentsOf: activeURL.appendingPathComponent("manifest.json")) else { return nil }
        return try? RecommendationBundleManifest.decode(data)
    }

    /// The active bundle mapped for use, or nil when none is installed or it fails to open.
    /// A bundle that fails to open is left alone: the next update replaces it.
    func activeBundle() -> RecommendationBundle? {
        if let loaded { return loaded }
        guard let manifest = installedManifest() else { return nil }
        loaded = try? RecommendationBundle(directory: activeURL, manifest: manifest)
        return loaded
    }

    func diskUsage() -> Int {
        guard let files = try? FileManager.default.contentsOfDirectory(at: activeURL, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        return files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    /// Removes the active bundle and anything half-installed.
    func removeAll() {
        loaded = nil
        try? FileManager.default.removeItem(at: activeURL)
        try? FileManager.default.removeItem(at: stagingURL)
    }

    // MARK: Installing the model shipped with the app

    /// Installs the model inside the app when none is installed, when the app carries a different
    /// version (an app update), or when the installed copy no longer opens. Needs no network. Safe to
    /// call at any time: it does nothing while playback needs the device, and a failure leaves the
    /// previous model, or none, in place.
    func installBundledModelIfNeeded(force: Bool = false) -> RecommendationBundleUpdateOutcome {
        guard !isInstalling else { return .skipped("already installing") }
        guard environment.allowsHeavyWork() else { return .skipped("device is busy") }
        guard let resources = environment.bundledResources else { return .skipped("no model in this app") }
        isInstalling = true
        defer { isInstalling = false }
        let folders = [resources, resources.appendingPathComponent(Self.resourceFolder, isDirectory: true)]
        guard let folder = folders.first(where: {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent(Self.manifestResource).path)
        }) else { return .skipped("no model in this app") }
        do {
            let manifestData = try Data(contentsOf: folder.appendingPathComponent(Self.manifestResource))
            let manifest = try RecommendationBundleManifest.decode(manifestData)
            if !force, let installed = installedManifest(), installed.version == manifest.version,
               installed.schemaVersion == manifest.schemaVersion, activeBundle() != nil {
                return .upToDate(installed.version)
            }
            try install(archive: folder.appendingPathComponent(manifest.archive.filename), manifest: manifest, manifestData: manifestData)
            return .installed(manifest.version)
        } catch is CancellationError {
            cleanStaging()
            return .skipped("device is busy")
        } catch {
            cleanStaging()
            return .failed("\(error)")
        }
    }

    /// Launch-time entry point: retries while playback or the device is busy, never blocks anything.
    func ensureBundledModel(retryDelay: Duration = .seconds(20), attempts: Int = 15) async {
        for attempt in 0..<attempts {
            switch installBundledModelIfNeeded() {
            case .skipped(let reason) where reason == "device is busy" || reason == "already installing":
                if attempt + 1 < attempts { try? await Task.sleep(for: retryDelay) }
            default:
                return
            }
            if Task.isCancelled { return }
        }
    }

    /// Verifies the archive, unpacks it into a private staging folder, verifies every file, and
    /// only then replaces the active bundle. Any failure leaves the active bundle untouched.
    func install(archive: URL, manifest: RecommendationBundleManifest, manifestData: Data) throws {
        let fileManager = FileManager.default
        cleanStaging()
        try fileManager.createDirectory(at: stagingURL, withIntermediateDirectories: true)
        DeviceBackupExclusion.exclude(stagingURL)
        defer { cleanStaging() }

        // Each heavy step first checks that playback does not need the device; if it does, the
        // install is abandoned (staging removed) and simply tried again later.
        try requireIdle()
        guard try Self.sha256(of: archive) == manifest.archive.sha256 else { throw RecommendationBundleError.checksum("archive") }
        try requireIdle()
        let tar = stagingURL.appendingPathComponent("bundle.tar")
        try Self.decompress(archive, to: tar)
        try requireIdle()
        let unpacked = stagingURL.appendingPathComponent("unpacked", isDirectory: true)
        try fileManager.createDirectory(at: unpacked, withIntermediateDirectories: true)
        try Self.untar(tar, bundleName: manifest.bundleName, expecting: manifest.files, into: unpacked)
        try? fileManager.removeItem(at: tar)

        for (name, expected) in manifest.files {
            try requireIdle()
            let url = unpacked.appendingPathComponent(name)
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
            guard size == expected.bytes else { throw RecommendationBundleError.checksum("\(name) size") }
            guard try Self.sha256(of: url) == expected.sha256 else { throw RecommendationBundleError.checksum(name) }
        }
        try manifestData.write(to: unpacked.appendingPathComponent("manifest.json"), options: .atomic)
        try requireIdle()
        // Must open and answer a query before it is allowed to replace a working bundle.
        _ = try RecommendationBundle(directory: unpacked, manifest: manifest)

        loaded = nil
        if fileManager.fileExists(atPath: activeURL.path) {
            _ = try fileManager.replaceItemAt(activeURL, withItemAt: unpacked)
        } else {
            try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
            try fileManager.moveItem(at: unpacked, to: activeURL)
        }
        DeviceBackupExclusion.exclude(activeURL)
    }

    private func requireIdle() throws {
        try Task.checkCancellation()
        if !environment.allowsHeavyWork() { throw CancellationError() }
    }

    private func cleanStaging() {
        try? FileManager.default.removeItem(at: stagingURL)
    }

    // MARK: Hashing, decompression, tar

    nonisolated static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        // Chunks are autoreleased: without a pool per chunk a 20 MB archive would sit in memory.
        while try autoreleasepool(invoking: {
            guard let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            return true
        }) { try Task.checkCancellation() }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Streams an xz (LZMA2) file through Apple's Compression framework to disk.
    nonisolated static func decompress(_ source: URL, to destination: URL) throws {
        let fileManager = FileManager.default
        fileManager.createFile(atPath: destination.path, contents: nil)
        let input = try FileHandle(forReadingFrom: source)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? input.close(); try? output.close() }

        let outputSize = 1 << 20
        let outputBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: outputSize)
        defer { outputBuffer.deallocate() }
        let placeholder = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { placeholder.deallocate() }
        var stream = compression_stream(dst_ptr: placeholder, dst_size: 0, src_ptr: UnsafePointer(placeholder), src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZMA) == COMPRESSION_STATUS_OK else {
            throw RecommendationBundleError.extraction("decoder")
        }
        defer { compression_stream_destroy(&stream) }

        var finished = false
        var sawInput = false
        while !finished {
            try Task.checkCancellation()
            try autoreleasepool {
                let chunk = try input.read(upToCount: 1 << 18) ?? Data()
                let isLast = chunk.isEmpty
                sawInput = sawInput || !isLast
                try chunk.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                    stream.src_ptr = raw.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(placeholder)
                    stream.src_size = raw.count
                    repeat {
                        stream.dst_ptr = outputBuffer
                        stream.dst_size = outputSize
                        let status = compression_stream_process(&stream, isLast ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                        let produced = outputSize - stream.dst_size
                        if produced > 0 { try output.write(contentsOf: Data(bytes: outputBuffer, count: produced)) }
                        switch status {
                        case COMPRESSION_STATUS_OK: break
                        case COMPRESSION_STATUS_END: finished = true
                        default: throw RecommendationBundleError.extraction("decode")
                        }
                    } while !finished && (stream.src_size > 0 || stream.dst_size == 0)
                }
                if isLast && !finished { throw RecommendationBundleError.extraction("truncated archive") }
            }
        }
        guard sawInput else { throw RecommendationBundleError.extraction("empty archive") }
    }

    /// Minimal ustar reader: regular files named `<bundle>/<expected file>` only. Anything else
    /// (links, absolute or parent paths, unexpected names, sizes that disagree) is rejected.
    nonisolated static func untar(
        _ tar: URL, bundleName: String, expecting files: [String: RecommendationBundleManifest.File], into directory: URL
    ) throws {
        let handle = try FileHandle(forReadingFrom: tar)
        defer { try? handle.close() }
        var seen = Set<String>()
        func field(_ block: Data, _ range: Range<Int>) -> String {
            let bytes = block[block.startIndex + range.lowerBound ..< block.startIndex + range.upperBound]
            return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        while true {
            try Task.checkCancellation()
            guard let header = try handle.read(upToCount: 512), header.count == 512 else { break }
            if header.allSatisfy({ $0 == 0 }) { break }
            let prefix = field(header, 345..<500)
            let name = (prefix.isEmpty ? "" : prefix + "/") + field(header, 0..<100)
            let sizeText = field(header, 124..<136).trimmingCharacters(in: .whitespaces)
            let type = header[header.startIndex + 156]
            guard let size = Int(sizeText, radix: 8), size >= 0 else { throw RecommendationBundleError.extraction("tar size") }
            let padded = (size + 511) / 512 * 512
            guard type == UInt8(ascii: "0") || type == 0 else {
                if type == UInt8(ascii: "5") { continue }   // a directory entry has no body
                throw RecommendationBundleError.extraction("tar entry type")
            }
            let parts = name.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 2, parts[0] == bundleName, let expected = files[parts[1]], expected.bytes == size,
                  seen.insert(parts[1]).inserted
            else { throw RecommendationBundleError.extraction("unexpected entry \(name)") }

            let destination = directory.appendingPathComponent(parts[1])
            FileManager.default.createFile(atPath: destination.path, contents: nil)
            let out = try FileHandle(forWritingTo: destination)
            defer { try? out.close() }
            var remaining = size
            while remaining > 0 {
                try autoreleasepool {
                    guard let chunk = try handle.read(upToCount: min(remaining, 1 << 20)), !chunk.isEmpty else {
                        throw RecommendationBundleError.extraction("truncated tar")
                    }
                    try out.write(contentsOf: chunk)
                    remaining -= chunk.count
                }
            }
            if padded > size { _ = try handle.read(upToCount: padded - size) }
        }
        guard seen == Set(files.keys) else { throw RecommendationBundleError.extraction("missing files") }
    }
}

// MARK: - Playback gate

/// Playback tells the recommendation model when audio is at a delicate moment. While any of these
/// holds, optional model work (installs, taste rebuilds, hybrid scoring) is deferred or skipped:
/// starting a song, buffering or stall recovery, seeking, and retrying a failed stream.
/// Every reason is a lease that lapses on its own, so a missed "finished" event cannot leave the
/// model switched off.
nonisolated enum RecommendationPlaybackActivity {
    enum Reason: Int, CaseIterable { case starting, buffering, seeking, retrying }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var leases: [Reason: Date] = [:]

    private static let maximum: [Reason: TimeInterval] = [.starting: 90, .buffering: 60, .seeking: 3, .retrying: 30]

    /// True while playback needs the device to itself.
    static var isAudioCritical: Bool {
        let now = Date()
        lock.lock(); defer { lock.unlock() }
        return leases.contains { $0.value > now }
    }

    static func begin(_ reason: Reason, now: Date = .now) {
        lock.lock(); leases[reason] = now.addingTimeInterval(maximum[reason] ?? 30); lock.unlock()
    }

    static func end(_ reason: Reason) {
        lock.lock(); leases[reason] = nil; lock.unlock()
    }

    static func set(_ reason: Reason, _ active: Bool) { active ? begin(reason) : end(reason) }

    static func reset() { lock.lock(); leases = [:]; lock.unlock() }

    /// Holds an image download back while a song needs the connection. On a slow line the covers around a tapped
    /// song take longer than the song itself. An image already on disk never waits, and no image waits longer than `limit`.
    @concurrent
    static func waitUntilCalm(limit: Duration = .seconds(20), unlessCached requests: [URLRequest] = [], in cache: URLCache? = nil) async {
        guard isAudioCritical, !requests.contains(where: { cache?.cachedResponse(for: $0) != nil }) else { return }
        let deadline = ContinuousClock.now + limit
        while isAudioCritical, !Task.isCancelled, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}
