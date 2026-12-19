import Foundation
import SwiftData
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
            services.fatigue = { $0.map { _ in (0, 0) } }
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

    // MARK: Playlists

    private static let playlists: [(name: String, songs: [(String, String)])] = [
        ("late_night_drive", [("Frank Ocean", "Nights"), ("The Weeknd", "After Hours"), ("Radiohead", "True Love Waits"), ("Oklou", "family and friends"), ("Mk.gee", "Alesis"), ("Khruangbin", "Time (You and I)")]),
        ("levant_and_beyond", [("Fairuz", "Kifak Inta"), ("Mashrou' Leila", "Shim El Yasmine"), ("Saint Levant", "Very Few Friends"), ("Shabjdeed", "Inn Ann"), ("Omar Souleyman", "Warni Warni"), ("Altın Gün", "Goca Dünya")]),
        ("gym_and_rage", [("Playboi Carti", "R.I.P."), ("Lil Uzi Vert", "Silly Watch"), ("Kendrick Lamar", "Not Like Us"), ("Burna Boy", "Last Last"), ("Bad Bunny", "DtMF"), ("Wegz", "El Bakht")]),
        ("pop_now", [("Charli XCX", "360"), ("Billie Eilish", "BIRDS OF A FEATHER"), ("Chappell Roan", "Good Luck, Babe!"), ("Hikaru Utada", "First Love"), ("Stromae", "Alors on danse"), ("Queen", "Bohemian Rhapsody")]),
        ("arabic_classics_and_pop", [("فيروز", "سألوني الناس"), ("Amr Diab", "Tamally Maak"), ("Cairokee", "Ya El Midan"), ("Wegz", "El Bakht"), ("Fairuz", "Kifak Inta"), ("Mashrou' Leila", "Shim El Yasmine")]),
        ("coherent_classic_rock", [("Queen", "Bohemian Rhapsody"), ("Led Zeppelin", "Stairway to Heaven"), ("Pink Floyd", "Comfortably Numb"), ("The Rolling Stones", "Paint It Black"), ("Fleetwood Mac", "Dreams"), ("Eagles", "Hotel California")]),
        ("coherent_arabic_tarab", [("Fairuz", "Kifak Inta"), ("فيروز", "سألوني الناس"), ("Umm Kulthum", "Alf Leila Wa Leila"), ("Abdel Halim Hafez", "Gabbar"), ("Warda", "Batwanes Beek"), ("Majida El Roumi", "Kalimat")]),
        ("coherent_recent_rap", [("Kendrick Lamar", "Not Like Us"), ("Playboi Carti", "EVILJ0RDAN"), ("Travis Scott", "FE!N"), ("Tyler, The Creator", "Noid"), ("Future", "Mask Off"), ("Lil Uzi Vert", "Silly Watch")]),
        ("three_worlds_repeat_artists", [("Radiohead", "Reckoner"), ("Radiohead", "Weird Fishes/Arpeggi"), ("Radiohead", "Nude"), ("Arctic Monkeys", "R U Mine?"), ("The Strokes", "Reptilia"), ("Tame Impala", "The Less I Know the Better"), ("Fairuz", "Kifak Inta"), ("Umm Kulthum", "Alf Leila Wa Leila"), ("Cairokee", "Ya El Midan"), ("Daft Punk", "One More Time"), ("Four Tet", "Baby"), ("Burial", "Archangel")])
    ]

    func testLivePlaylistBenchmark() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["SHAUDI_LIVE_BENCH"] == "1",
            "Opt-in live benchmark; set SHAUDI_LIVE_BENCH=1"
        )
        let container = try ModelContainer(for: Track.self, Playlist.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        var rows: [[String: Any]] = []
        let only = ProcessInfo.processInfo.environment["SHAUDI_LIVE_BENCH_PLAYLISTS_ONLY"]
            .map { Set($0.split(separator: ",").compactMap { Int($0) }) }
        for (index, playlist) in Self.playlists.enumerated() where only?.contains(index) ?? true {
            let callLog = CallLog()
            let services = timed(.live(), callLog)
            let engine = RecommendationEngine(services: services, cache: RecommendationChannelCache(fileURL: tempFile("pl")), budget: 6)
            let recService = RecommendationService(
                similarTracks: { _, _, _ in [] }, topTracks: { _, _ in [] },
                videoResolver: YouTubeRecommendationResolver(), resolutionCache: MemoryYouTubeResolutionCache(),
                feedbackStore: RecommendationFeedbackStore(defaults: UserDefaults(suiteName: UUID().uuidString)!),
                personalizationStore: RecommendationPersonalizationStore(), radioEngine: engine
            )
            let defaults = UserDefaults(suiteName: UUID().uuidString)!
            let service = PlaylistRecommendationService(
                similarTracks: { artist, title, limit, _ in try await engine.candidates(artist: artist, title: title, limit: limit) },
                safeResolve: { try await recService.resolveOnYouTube($0, attempt: .primaryOnly()) },
                officialResolve: { _ in nil },
                feedbackStore: RecommendationFeedbackStore(defaults: defaults),
                personalizationStore: RecommendationPersonalizationStore(),
                rejectionStore: PlaylistRejectionStore(defaults: defaults),
                cache: PlaylistRecommendationCache()
            )
            let tracks = playlist.songs.enumerated().map { offset, song -> Track in
                let id = "pl\(index)x\(offset)"
                let track = Track(
                    title: song.1, youtubeURL: URL(string: "https://www.youtube.com/watch?v=\(id)")!, youtubeVideoID: id,
                    dateAdded: .now, channelTitle: song.0, thumbnailURL: nil, duration: 200, metadataLastRefreshed: .now,
                    authoritativeRecommendationTitle: song.1, authoritativeRecommendationArtist: song.0
                )
                container.mainContext.insert(track)
                return track
            }
            // Saved, as a real playlist's songs are: the request check compares persistent IDs.
            try container.mainContext.save()
            let profile = PlaylistVibeProfile.build(from: tracks)
            let started = Date()
            var visible: [[String: Any]] = []
            var spare = 0
            var failure: String?
            var rankMs = 0
            var rankedTop: [[String: Any]] = []
            do {
                let ranked = try await service.fetchAndRankCandidates(profile: profile)
                rankMs = Int(Date().timeIntervalSince(started) * 1000)
                rankedTop = ranked.prefix(12).map {
                    ["artist": $0.identity.artist, "title": $0.identity.title,
                     "tags": Array(($0.track.features?.tags ?? []).prefix(3)), "country": $0.track.features?.country as Any]
                }
                let features = Dictionary(ranked.map { ($0.identity, $0.track.features) }, uniquingKeysWith: { first, _ in first })
                let result = try await service.recommendations(for: tracks, forceRefresh: true)
                spare = result.spareResolved.count
                visible = result.visibleRecommendations.map {
                    let f = features[$0.songIdentity] ?? nil
                    return ["artist": $0.artist, "title": $0.title, "tags": Array((f?.tags ?? []).prefix(4)), "country": f?.country as Any]
                }
            } catch { failure = error.localizedDescription }
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            rows.append([
                "playlist": playlist.name, "tracks": tracks.count, "anchors": profile.representativeAnchors.count,
                "ms": ms, "rank_ms": rankMs, "engine_calls": callLog.all, "vibes": service.lastVibes.map { ["anchors": $0.anchors, "share": ($0.share * 100).rounded() / 100] }, "ranked_top": rankedTop, "visible": visible, "spare": spare, "error": failure as Any,
                "playlist_artists": Array(Set(playlist.songs.map { $0.0 })).sorted()
            ])
            print("[bench-playlist] \(playlist.name) visible=\(visible.count) spare=\(spare) \(ms)ms \(visible.map { "\($0["artist"] ?? "")" })")
        }
        let data = try JSONSerialization.data(withJSONObject: ["results": rows], options: [.prettyPrinted, .sortedKeys])
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "playlist-bench.json"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // MARK: Genres

    func testLiveGenreEnrichment() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["SHAUDI_LIVE_BENCH"] == "1",
            "Opt-in live benchmark; set SHAUDI_LIVE_BENCH=1"
        )
        let songs = Self.seeds.filter { ["mainstream_western", "arabic_mena", "international", "niche_underground"].contains($0.cohort) }
        let service = OpenGenreTagService()
        var rows: [[String: Any]] = []
        for song in songs {
            let started = Date()
            var tags: [GenreTag] = []
            var failure: String?
            do { tags = try await service.topTags(artist: song.artist, title: song.title) } catch { failure = "\(error)" }
            rows.append(["error": failure as Any, 
                "cohort": song.cohort, "artist": song.artist, "title": song.title,
                "ms": Int(Date().timeIntervalSince(started) * 1000),
                "genres": GenreTagNormalizer.normalizedGenres(from: tags),
                "raw": tags.prefix(5).map(\.name)
            ])
        }
        let data = try JSONSerialization.data(withJSONObject: ["results": rows], options: [.prettyPrinted, .sortedKeys])
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "genre-bench.json"
        attachment.lifetime = .keepAlways
        add(attachment)
        let tagged = rows.filter { !(($0["genres"] as? [String]) ?? []).isEmpty }.count
        XCTAssertGreaterThanOrEqual(Double(tagged) / Double(rows.count), 0.8, "at least 80% of songs should get a genre")
    }
}
