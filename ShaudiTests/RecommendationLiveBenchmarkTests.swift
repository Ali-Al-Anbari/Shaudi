import Foundation
import XCTest
@testable import Shaudi

// Opt-in live benchmark for the Radio engine. It talks to the real ListenBrainz,
// MusicBrainz, Deezer and YouTube endpoints, so it never runs by default:
//
//   TEST_RUNNER_SHAUDI_LIVE_BENCH=1 xcodebuild test -only-testing:ShaudiTests/RecommendationLiveBenchmarkTests ...
//
// It uses throwaway cache files and an isolated feedback store, writes nothing to the
// app's real data, and attaches its results as JSON for tools/rec-eval/evaluate.py.
// Records when each outbound call starts and how long it takes, to show where time goes.
private final class CallLog: @unchecked Sendable {
    private let lock = NSLock()
    private let origin = Date()
    private var rows: [[String: Any]] = []
    func record(_ name: String, from start: Date) {
        lock.lock(); defer { lock.unlock() }
        rows.append(["call": name, "start_ms": Int(start.timeIntervalSince(origin) * 1000), "ms": Int(Date().timeIntervalSince(start) * 1000)])
    }
    var all: [[String: Any]] { lock.lock(); defer { lock.unlock() }; return rows }
}

private func timed(_ services: RecommendationEngineServices, _ log: CallLog) -> RecommendationEngineServices {
    func wrap<A, R>(_ name: String, _ call: @escaping @Sendable (A) async throws -> R) -> @Sendable (A) async throws -> R {
        { argument in
            let start = Date()
            do {
                let result = try await call(argument)
                log.record(name, from: start)
                return result
            } catch {
                log.record("\(name) ERROR \(error.localizedDescription)", from: start)
                throw error
            }
        }
    }
    var s = services
    let original = services
    s.artistProfile = wrap("mb-artist", original.artistProfile)
    s.recordingSearch = wrap("lb-search", original.recordingSearch)
    s.recordingLookup = { a, t in let r = wrap("mb-recording") { (p: [String]) in try await original.recordingLookup(p[0], p[1]) }; return try await r([a, t]) }
    s.similarRecordings = { m, a in let r = wrap("lb-similar") { (p: (UUID, String)) in try await original.similarRecordings(p.0, p.1) }; return try await r((m, a)) }
    s.artistRadio = wrap("lb-radio", original.artistRadio)
    s.recordingMetadata = wrap("lb-metadata", original.recordingMetadata)
    s.deezerArtist = { n, t in let r = wrap("dz-artist") { (p: ([String], String)) in try await original.deezerArtist(p.0, p.1) }; return try await r((n, t)) }
    s.deezerRadio = { a, k in let r = wrap("dz-radio") { (p: (RecommendationEngineServices.DeezerArtist, Set<String>)) in try await original.deezerRadio(p.0, p.1) }; return try await r((a, k)) }
    s.deezerRelated = wrap("dz-related", original.deezerRelated)
    return s
}

@MainActor
final class RecommendationLiveBenchmarkTests: XCTestCase {
    // Keep in sync with tools/rec-eval/seeds.json.
    private static let seeds: [(cohort: String, artist: String, title: String)] = [
        ("mainstream_western", "Lil Uzi Vert", "Silly Watch"),
        ("mainstream_western", "Playboi Carti", "R.I.P."),
        ("mainstream_western", "Queen", "Bohemian Rhapsody"),
        ("mainstream_western", "Radiohead", "True Love Waits"),
        ("mainstream_western", "Frank Ocean", "Nights"),
        ("mainstream_western", "The Weeknd", "After Hours"),
        ("arabic_mena", "Fairuz", "Kifak Inta"),
        ("arabic_mena", "فيروز", "سألوني الناس"),
        ("arabic_mena", "Amr Diab", "Tamally Maak"),
        ("arabic_mena", "Mashrou' Leila", "Shim El Yasmine"),
        ("arabic_mena", "Cairokee", "Ya El Midan"),
        ("arabic_mena", "Wegz", "El Bakht"),
        ("international", "Hikaru Utada", "First Love"),
        ("international", "Lamp", "Yume Utsutsu"),
        ("international", "Burna Boy", "Last Last"),
        ("international", "Bad Bunny", "Tití Me Preguntó"),
        ("international", "Altın Gün", "Goca Dünya"),
        ("international", "Stromae", "Alors on danse"),
        ("recent_2024_2026", "Kendrick Lamar", "Not Like Us"),
        ("recent_2024_2026", "Charli XCX", "360"),
        ("recent_2024_2026", "Billie Eilish", "BIRDS OF A FEATHER"),
        ("recent_2024_2026", "Chappell Roan", "Good Luck, Babe!"),
        ("recent_2024_2026", "Bad Bunny", "DtMF"),
        ("recent_2024_2026", "Playboi Carti", "EVILJ0RDAN"),
        ("niche_underground", "Shabjdeed", "Inn Ann"),
        ("niche_underground", "Saint Levant", "Very Few Friends"),
        ("niche_underground", "Oklou", "family and friends"),
        ("niche_underground", "Mk.gee", "Alesis"),
        ("niche_underground", "Khruangbin", "Time (You and I)"),
        ("niche_underground", "Omar Souleyman", "Warni Warni")
    ]

    private func tempFile(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("rec-bench-\(UUID())-\(name).json")
    }

    func testLiveBenchmark() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["SHAUDI_LIVE_BENCH"] == "1",
            "Opt-in live benchmark; set SHAUDI_LIVE_BENCH=1"
        )
        var rows: [[String: Any]] = []
        var lastFMCalls = 0
        let started = Date()

        // SHAUDI_LIVE_BENCH_ONLY="2,7,18" runs just those seeds, for profiling.
        let only = ProcessInfo.processInfo.environment["SHAUDI_LIVE_BENCH_ONLY"]
            .map { Set($0.split(separator: ",").compactMap { Int($0) }) }
        for (index, seed) in Self.seeds.enumerated() where only?.contains(index) ?? true {
            let callLog = CallLog()
            var services = timed(.live(), callLog)
            services.fatigue = { _, _ in (0, 0) }
            let engine = RecommendationEngine(
                services: services,
                cache: RecommendationChannelCache(fileURL: tempFile("channels")),
                budget: 6
            )

            // Engine alone: retrieval, fusion and diversity.
            let engineStart = Date()
            var tracks: [LastFMSimilarTrack] = []
            var engineError: String?
            do { tracks = try await engine.candidates(artist: seed.artist, title: seed.title) } catch {
                engineError = error.localizedDescription
            }
            let engineMs = Date().timeIntervalSince(engineStart) * 1000
            let engineCalls = callLog.all

            // Whole Radio pipeline: engine plus resolving the first songs to playable videos.
            let service = RecommendationService(
                similarTracks: { _, _, _ in lastFMCalls += 1; return [] },
                topTracks: { _, _ in lastFMCalls += 1; return [] },
                videoResolver: YouTubeRecommendationResolver(),
                resolutionCache: MemoryYouTubeResolutionCache(),
                feedbackStore: RecommendationFeedbackStore(defaults: UserDefaults(suiteName: UUID().uuidString)!),
                personalizationStore: RecommendationPersonalizationStore(),
                radioEngine: RecommendationEngine(
                    services: services,
                    cache: RecommendationChannelCache(fileURL: tempFile("pipeline")),
                    budget: 6
                )
            )
            let radioSeed = RecommendationSeed(
                youtubeVideoID: "bench\(String(format: "%02d", index))seed",
                rawTitle: "\(seed.artist) - \(seed.title)",
                displayedArtist: seed.artist, sourceChannel: "\(seed.artist) - Topic", userArtistOverride: nil
            )
            let pipelineStart = Date()
            var resolved: [String] = []
            var pipelineError: String?
            do {
                let batch = try await service.recommendations(
                    for: radioSeed, excludingVideoIDs: [], excludingSongIdentities: [],
                    context: RecommendationResolutionContext(sessionID: UUID(), epochID: UUID(), upcomingCount: 0)
                )
                resolved = batch.recommendations.map { "\($0.artist) - \($0.title)" }
            } catch {
                pipelineError = error.localizedDescription
            }
            let pipelineMs = Date().timeIntervalSince(pipelineStart) * 1000

            rows.append([
                "cohort": seed.cohort, "artist": seed.artist, "title": seed.title,
                "engine_ms": Int(engineMs), "pipeline_ms": Int(pipelineMs), "engine_calls": engineCalls,
                "engine_error": engineError as Any, "pipeline_error": pipelineError as Any,
                "playable_top": resolved,
                "tracks": tracks.map { track in
                    [
                        "artist": track.artist, "title": track.title,
                        "channels": track.features?.channels ?? [],
                        "tags": Array((track.features?.tags ?? []).prefix(4)),
                        "country": track.features?.country as Any
                    ] as [String: Any]
                }
            ])
            print("[bench] \(index + 1)/\(Self.seeds.count) \(seed.artist) - \(seed.title) engine=\(tracks.count)@\(Int(engineMs))ms playable=\(resolved.count)@\(Int(pipelineMs))ms")
        }

        let payload: [String: Any] = [
            "generated": ISO8601DateFormatter().string(from: .now),
            "device": ProcessInfo.processInfo.processorCount,
            "last_fm_calls": lastFMCalls,
            "wall_seconds": Int(Date().timeIntervalSince(started)),
            "results": rows
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "rec-bench.json"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertEqual(lastFMCalls, 0, "Radio must make zero Last.fm requests")
    }
}
