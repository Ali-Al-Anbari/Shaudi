//
//  OfficialArtworkTests.swift
//  ShaudiTests
//

import Foundation
import UIKit
import XCTest
@testable import Shaudi

// MARK: - Deterministic Unit Tests

final class OfficialArtworkTests: XCTestCase {

    // MARK: Identity cleaning & normalization

    func testIdentityCleaningStripsYouTubeNoiseTopicAndVevo() {
        let vevo = ArtworkIdentityMatcher.cleanedIdentity(
            artist: "DaftPunkVEVO",
            title: "Daft Punk - Get Lucky (Official Audio) ft. Pharrell Williams, Nile Rodgers"
        )
        XCTAssertEqual(vevo.artistKey, "daft punk")
        XCTAssertEqual(vevo.baseTitleKey, "get lucky")

        let topic = ArtworkIdentityMatcher.cleanedIdentity(
            artist: "Calvin Harris - Topic",
            title: "Summer"
        )
        XCTAssertEqual(topic.artistKey, "calvin harris")
        XCTAssertEqual(topic.baseTitleKey, "summer")

        let soundtrack = ArtworkIdentityMatcher.cleanedIdentity(
            artist: "Post Malone",
            title: "Sunflower (Spider-Man: Into the Spider-Verse) ft. Swae Lee [Official Video]"
        )
        XCTAssertEqual(soundtrack.artistKey, "post malone")
        XCTAssertEqual(soundtrack.baseTitleKey, "sunflower")
    }

    // MARK: Version distinction & compilation rejection

    func testVersionDistinctionStudioLiveRemixAcousticRemaster() {
        let studioQuery = ArtworkIdentityMatcher.cleanedIdentity(artist: "Eagles", title: "Hotel California")
        XCTAssertNotNil(ArtworkIdentityMatcher.scoreCandidate(
            query: studioQuery, candidateArtist: "Eagles", candidateTitle: "Hotel California", candidateAlbum: "Hotel California"
        ))
        // Studio query must reject Live, Remix, Acoustic, Karaoke/Tribute
        XCTAssertNil(ArtworkIdentityMatcher.scoreCandidate(
            query: studioQuery, candidateArtist: "Eagles", candidateTitle: "Hotel California (Live on MTV, 1994)", candidateAlbum: "Hell Freezes Over"
        ))
        XCTAssertNil(ArtworkIdentityMatcher.scoreCandidate(
            query: studioQuery, candidateArtist: "Eagles", candidateTitle: "Hotel California (Club Remix)", candidateAlbum: "Remixes"
        ))
        XCTAssertNil(ArtworkIdentityMatcher.scoreCandidate(
            query: studioQuery, candidateArtist: "Eagles", candidateTitle: "Hotel California (Acoustic)", candidateAlbum: "Acoustic"
        ))
        XCTAssertNil(ArtworkIdentityMatcher.scoreCandidate(
            query: studioQuery, candidateArtist: "Eagles", candidateTitle: "Hotel California (Karaoke Version)", candidateAlbum: "Karaoke Hits"
        ))

        // Radio Edit is NOT a remix (fixes Daft Punk - Around the World)
        let daftQuery = ArtworkIdentityMatcher.cleanedIdentity(artist: "Daft Punk", title: "Around the World")
        XCTAssertNotNil(ArtworkIdentityMatcher.scoreCandidate(
            query: daftQuery, candidateArtist: "Daft Punk", candidateTitle: "Around the World (Radio Edit)", candidateAlbum: "Homework"
        ))

        // Live query accepts Live and rejects Studio
        let liveQuery = ArtworkIdentityMatcher.cleanedIdentity(artist: "Eagles", title: "Hotel California (Live on MTV, 1994)")
        XCTAssertNotNil(ArtworkIdentityMatcher.scoreCandidate(
            query: liveQuery, candidateArtist: "Eagles", candidateTitle: "Hotel California (Live On MTV, 1994)", candidateAlbum: "Hell Freezes Over"
        ))
        XCTAssertNil(ArtworkIdentityMatcher.scoreCandidate(
            query: liveQuery, candidateArtist: "Eagles", candidateTitle: "Hotel California", candidateAlbum: "Hotel California"
        ))

        // Remix query requires remixer overlap
        let remixQuery = ArtworkIdentityMatcher.cleanedIdentity(artist: "Lana Del Rey", title: "Summertime Sadness (Cedric Gervais Remix)")
        XCTAssertNotNil(ArtworkIdentityMatcher.scoreCandidate(
            query: remixQuery, candidateArtist: "Lana Del Rey", candidateTitle: "Summertime Sadness (Cedric Gervais Remix)", candidateAlbum: "Summertime Sadness (Cedric Gervais Remix)"
        ))
        XCTAssertNil(ArtworkIdentityMatcher.scoreCandidate(
            query: remixQuery, candidateArtist: "Lana Del Rey", candidateTitle: "Summertime Sadness (Other DJ Remix)", candidateAlbum: "Remixes"
        ))
    }

    func testPrefersOriginalAlbumOverCompilations() {
        let query = ArtworkIdentityMatcher.cleanedIdentity(artist: "Queen", title: "Bohemian Rhapsody")
        let rows: [[String: Any]] = [
            [
                "title": "Bohemian Rhapsody",
                "rank": 999_999,
                "isrc": "GBUM71029604",
                "artist": ["name": "Queen"],
                "album": [
                    "title": "Greatest Hits",
                    "cover_big": "https://cdn-images.dzcdn.net/images/cover/comp/500x500.jpg",
                    "cover_xl": "https://cdn-images.dzcdn.net/images/cover/comp/1000x1000.jpg"
                ]
            ],
            [
                "title": "Bohemian Rhapsody",
                "rank": 900_000,
                "isrc": "GBUM71029604",
                "artist": ["name": "Queen"],
                "album": [
                    "title": "A Night At The Opera",
                    "cover_big": "https://cdn-images.dzcdn.net/images/cover/opera/500x500.jpg",
                    "cover_xl": "https://cdn-images.dzcdn.net/images/cover/opera/1000x1000.jpg"
                ]
            ]
        ]
        let match = DeezerArtworkProvider.bestMatch(in: rows, cleaned: query, expectedISRC: "GBUM71029604")
        XCTAssertEqual(match?.albumTitle, "A Night At The Opera")
        XCTAssertEqual(match?.isrc, "GBUM71029604")

        // Streaming-era playlist compilations sharing the exact same ISRC must lose to the original studio album.
        XCTAssertTrue(ArtworkIdentityMatcher.isCompilationAlbum("Songs You Need To Listen To Before You Die"))
        XCTAssertTrue(ArtworkIdentityMatcher.isCompilationAlbum("Michael Jackson's This Is It"))
        XCTAssertFalse(ArtworkIdentityMatcher.isCompilationAlbum("A Night At The Opera"))
        XCTAssertFalse(ArtworkIdentityMatcher.isCompilationAlbum("Thriller"))
    }

    func testMultilingualArabicAndAliasMatching() {
        let arabicQuery = ArtworkIdentityMatcher.cleanedIdentity(artist: "عمرو دياب", title: "تملي معاك")
        let aliases: Set<String> = ["amr diab"]
        XCTAssertNotNil(ArtworkIdentityMatcher.scoreCandidate(
            query: arabicQuery,
            artistAliases: aliases,
            candidateArtist: "Amr Diab",
            candidateTitle: "تملي معاك",
            candidateAlbum: "Tamally Maak"
        ))

        let spellingQuery = ArtworkIdentityMatcher.cleanedIdentity(artist: "Fairouz", title: "Li Beirut")
        XCTAssertNotNil(ArtworkIdentityMatcher.scoreCandidate(
            query: spellingQuery,
            artistAliases: ["fairuz"],
            candidateArtist: "Fairuz",
            candidateTitle: "Li Beirut",
            candidateAlbum: "Li Beirut"
        ))
    }

    func testRejectsUncertainWrongArtistOrTitle() {
        let query = ArtworkIdentityMatcher.cleanedIdentity(artist: "Radiohead", title: "Creep")
        XCTAssertNil(ArtworkIdentityMatcher.scoreCandidate(
            query: query, candidateArtist: "Stone Temple Pilots", candidateTitle: "Creep", candidateAlbum: "Core"
        ))
        XCTAssertNil(ArtworkIdentityMatcher.scoreCandidate(
            query: query, candidateArtist: "Radiohead", candidateTitle: "Paranoid Android", candidateAlbum: "OK Computer"
        ))
    }

    // MARK: Deduplication, Concurrency, Fallback, Negative Caching & Playback Protection

    private actor CountingProvider: OfficialArtworkProviding {
        let id: OfficialArtworkProviderID
        var callCount = 0
        var activeCalls = 0
        var maxObservedConcurrency = 0
        let delayNs: UInt64
        let handler: @Sendable (ArtworkIdentityMatcher.CleanedIdentity, String?) throws -> OfficialArtworkMatch?

        init(
            id: OfficialArtworkProviderID,
            delayNs: UInt64 = 20_000_000,
            handler: @escaping @Sendable (ArtworkIdentityMatcher.CleanedIdentity, String?) throws -> OfficialArtworkMatch?
        ) {
            self.id = id
            self.delayNs = delayNs
            self.handler = handler
        }

        func resolve(
            cleaned: ArtworkIdentityMatcher.CleanedIdentity,
            isrc: String?,
            artistAliases: [String]
        ) async throws -> OfficialArtworkMatch? {
            callCount += 1
            activeCalls += 1
            maxObservedConcurrency = max(maxObservedConcurrency, activeCalls)
            defer { activeCalls -= 1 }
            if delayNs > 0 { try await Task.sleep(nanoseconds: delayNs) }
            return try handler(cleaned, isrc)
        }
    }

    func testGlobalDeduplicationAndProviderFallbackAndNegativeCache() async {
        let coverURL = URL(string: "https://example.com/cover.jpg")!
        let primary = CountingProvider(id: .deezer) { cleaned, _ in
            if cleaned.baseTitleKey == "fallback song" { return nil }
            if cleaned.baseTitleKey == "missing song" { return nil }
            return OfficialArtworkMatch(
                artworkURL: coverURL, largeArtworkURL: coverURL, provider: .deezer,
                isrc: "USRC12345678", matchedArtist: cleaned.artist, matchedTitle: cleaned.title,
                albumTitle: "Album", score: 95
            )
        }
        let secondary = CountingProvider(id: .itunes) { cleaned, _ in
            guard cleaned.baseTitleKey == "fallback song" else { return nil }
            return OfficialArtworkMatch(
                artworkURL: coverURL, largeArtworkURL: coverURL, provider: .itunes,
                isrc: nil, matchedArtist: cleaned.artist, matchedTitle: cleaned.title,
                albumTitle: "Single", score: 92
            )
        }

        let resolver = OfficialArtworkResolver(
            fileURL: nil,
            providers: [primary, secondary],
            maxNormalConcurrency: 2,
            isAudioCritical: { false },
            allowsOptionalWork: { true },
            aliasLookup: { _ in [] },
            acousticISRCLookup: { _ in nil }
        )

        // 1. 8 simultaneous requests for the exact same song deduplicate to 1 network call.
        let req = ArtworkLookupRequest(artist: "Queen", title: "Bohemian Rhapsody", videoID: "fJ9rUzIMcZQ")
        let results = await withTaskGroup(of: OfficialArtworkMatch?.self) { group in
            for _ in 0..<8 {
                group.addTask { await resolver.resolve(req, priority: .normal) }
            }
            var out: [OfficialArtworkMatch?] = []
            for await r in group { out.append(r) }
            return out
        }
        XCTAssertEqual(results.compactMap { $0 }.count, 8)
        let primaryCallsAfterDedup = await primary.callCount
        XCTAssertEqual(primaryCallsAfterDedup, 1)

        // 2. ISRC cached from artwork lookup is reusable by AcousticFeatureService.
        let sharedISRC = await resolver.cachedISRC(artist: "Queen", title: "Bohemian Rhapsody")
        XCTAssertEqual(sharedISRC, "USRC12345678")

        // 3. Fallback to secondary provider when primary returns nil.
        let fbReq = ArtworkLookupRequest(artist: "Artist", title: "Fallback Song", videoID: "fb1")
        let fbMatch = await resolver.resolve(fbReq, priority: .normal)
        XCTAssertEqual(fbMatch?.provider, .itunes)

        // 4. Negative caching prevents repeated queries for unresolved songs.
        let missReq = ArtworkLookupRequest(artist: "Unknown", title: "Missing Song", videoID: "m1")
        let m1 = await resolver.resolve(missReq, priority: .normal)
        XCTAssertNil(m1)
        let pBefore = await primary.callCount
        let m2 = await resolver.resolve(missReq, priority: .normal)
        XCTAssertNil(m2)
        let pAfter = await primary.callCount
        XCTAssertEqual(pBefore, pAfter, "Negative cache must prevent duplicate provider calls")
    }

    func testBoundedConcurrencyAndPlaybackCriticalProtection() async {
        let coverURL = URL(string: "https://example.com/cover.jpg")!
        let provider = CountingProvider(id: .deezer, delayNs: 40_000_000) { cleaned, _ in
            OfficialArtworkMatch(
                artworkURL: coverURL, largeArtworkURL: coverURL, provider: .deezer,
                isrc: nil, matchedArtist: cleaned.artist, matchedTitle: cleaned.title,
                albumTitle: "Album", score: 95
            )
        }

        // Bounded concurrency: 10 distinct songs with limit 2 must never exceed 2 concurrent calls.
        let resolver = OfficialArtworkResolver(
            fileURL: nil,
            providers: [provider],
            maxNormalConcurrency: 2,
            isAudioCritical: { false },
            allowsOptionalWork: { true },
            aliasLookup: { _ in [] },
            acousticISRCLookup: { _ in nil }
        )
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<10 {
                let req = ArtworkLookupRequest(artist: "Artist \(i)", title: "Track \(i)", videoID: "v\(i)")
                group.addTask { _ = await resolver.resolve(req, priority: .normal) }
            }
        }
        let maxConc = await provider.maxObservedConcurrency
        XCTAssertLessThanOrEqual(maxConc, 2)

        // Playback-critical protection: normal requests yield when audio is critical, critical requests still proceed.
        let gatedProvider = CountingProvider(id: .deezer, delayNs: 5_000_000) { cleaned, _ in
            OfficialArtworkMatch(
                artworkURL: coverURL, largeArtworkURL: coverURL, provider: .deezer,
                isrc: nil, matchedArtist: cleaned.artist, matchedTitle: cleaned.title,
                albumTitle: "Album", score: 95
            )
        }
        let criticalResolver = OfficialArtworkResolver(
            fileURL: nil,
            providers: [gatedProvider],
            maxNormalConcurrency: 2,
            isAudioCritical: { true },
            allowsOptionalWork: { true },
            aliasLookup: { _ in [] },
            acousticISRCLookup: { _ in nil }
        )
        let critReq = ArtworkLookupRequest(artist: "Queen", title: "Bohemian Rhapsody", videoID: "v_crit")
        let critHit = await criticalResolver.resolve(critReq, priority: .critical)
        XCTAssertNotNil(critHit, "Critical currently-playing artwork should still resolve")
    }

    /// On a slow line the covers around a tapped song would take longer than the song itself.
    @MainActor
    func testCoverDownloadsWaitUntilTheSongHasStarted() async {
        final class Downloads: URLProtocol {
            nonisolated(unsafe) static var count = 0
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                Self.count += 1
                client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            }
            override func stopLoading() {}
        }
        Downloads.count = 0
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Downloads.self]
        let disk = URLCache(memoryCapacity: 1_000_000, diskCapacity: 0)
        configuration.urlCache = disk
        let session = URLSession(configuration: configuration)
        let official = OfficialArtworkService(
            resolver: OfficialArtworkResolver(fileURL: nil, providers: []), imageSession: session
        )
        let youtube = YouTubeArtwork(fetch: { try await session.data(from: $0) })
        let saved = ArtworkLookupRequest(
            artist: "A", title: "B", persistedOfficialURL: URL(string: "https://example.com/cover.jpg")
        )
        RecommendationPlaybackActivity.reset()
        defer { RecommendationPlaybackActivity.reset() }

        RecommendationPlaybackActivity.begin(.starting)
        let covers = [
            Task { _ = await official.resolveImage(for: saved, tier: .thumbnail) },
            Task { _ = await youtube.image(videoID: "abcdefghijk", fallback: nil, tier: .thumbnail) }
        ]
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(Downloads.count, 0, "nothing competes with a song that is starting")

        let savedURL = URL(string: "https://example.com/saved.jpg")!
        disk.storeCachedResponse(
            CachedURLResponse(
                response: HTTPURLResponse(url: savedURL, statusCode: 200, httpVersion: nil, headerFields: nil)!, data: Data(count: 2_000)
            ),
            for: URLRequest(url: savedURL)
        )
        _ = await official.resolveImage(
            for: ArtworkLookupRequest(artist: "C", title: "D", persistedOfficialURL: savedURL), tier: .thumbnail
        )
        XCTAssertTrue(RecommendationPlaybackActivity.isAudioCritical)
        XCTAssertGreaterThan(Downloads.count, 0, "a cover already on disk does not wait")
        Downloads.count = 0

        RecommendationPlaybackActivity.end(.starting)
        for cover in covers { await cover.value }
        XCTAssertEqual(Downloads.count, 2, "both covers load as soon as it plays")

        RecommendationPlaybackActivity.begin(.starting)
        let begun = ContinuousClock.now
        await RecommendationPlaybackActivity.waitUntilCalm(limit: .milliseconds(200))
        XCTAssertLessThan(ContinuousClock.now - begun, .seconds(2), "a start that never finishes cannot keep covers away")
    }

    func testCacheTTLsAndPersistenceRoundTrip() {
        var cache = OfficialArtworkCache()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let url = URL(string: "https://example.com/a.jpg")!
        let dz = OfficialArtworkMatch(artworkURL: url, largeArtworkURL: url, provider: .deezer, isrc: "US1234567890", matchedArtist: "A", matchedTitle: "B", albumTitle: nil, score: 95)
        let caa = OfficialArtworkMatch(artworkURL: url, largeArtworkURL: url, provider: .caa, isrc: nil, matchedArtist: "C", matchedTitle: "D", albumTitle: nil, score: 90)
        cache.store(key: "dz", match: dz, now: now)
        cache.store(key: "caa", match: caa, now: now)
        cache.store(key: "miss", match: nil, now: now)

        let encoded = cache.encoded(now: now)!
        let reloaded = OfficialArtworkCache.load(from: encoded)
        XCTAssertNotNil(reloaded.entry(for: "dz", now: now.addingTimeInterval(13 * 86_400)))
        XCTAssertNil(reloaded.entry(for: "dz", now: now.addingTimeInterval(15 * 86_400)))
        XCTAssertNotNil(reloaded.entry(for: "caa", now: now.addingTimeInterval(20 * 86_400)))
        XCTAssertNil(reloaded.entry(for: "miss", now: now.addingTimeInterval(4 * 86_400)))
    }
}

// MARK: - Opt-In 65-Song Live On-Device Benchmark

final class OfficialArtworkLiveBenchmarkTests: XCTestCase {
    private struct BenchmarkTrack {
        let category: String
        let artist: String
        let title: String
    }

    private static let suite: [BenchmarkTrack] = [
        // Mainstream (12)
        .init(category: "mainstream", artist: "Queen", title: "Bohemian Rhapsody"),
        .init(category: "mainstream", artist: "Linkin Park", title: "Numb"),
        .init(category: "mainstream", artist: "Ed Sheeran", title: "Shape of You"),
        .init(category: "mainstream", artist: "Nirvana", title: "Smells Like Teen Spirit"),
        .init(category: "mainstream", artist: "Radiohead", title: "Creep"),
        .init(category: "mainstream", artist: "Daft Punk", title: "Around the World"),
        .init(category: "mainstream", artist: "Kendrick Lamar", title: "HUMBLE."),
        .init(category: "mainstream", artist: "The Weeknd", title: "Blinding Lights"),
        .init(category: "mainstream", artist: "Fleetwood Mac", title: "Dreams"),
        .init(category: "mainstream", artist: "Adele", title: "Hello"),
        .init(category: "mainstream", artist: "Michael Jackson", title: "Billie Jean"),
        .init(category: "mainstream", artist: "Tame Impala", title: "The Less I Know the Better"),
        // Recent 2024-2026 (10)
        .init(category: "recent_2024_2026", artist: "Billie Eilish", title: "BIRDS OF A FEATHER"),
        .init(category: "recent_2024_2026", artist: "Sabrina Carpenter", title: "Espresso"),
        .init(category: "recent_2024_2026", artist: "Chappell Roan", title: "Good Luck, Babe!"),
        .init(category: "recent_2024_2026", artist: "Kendrick Lamar", title: "Not Like Us"),
        .init(category: "recent_2024_2026", artist: "Charli xcx", title: "360"),
        .init(category: "recent_2024_2026", artist: "Bad Bunny", title: "DtMF"),
        .init(category: "recent_2024_2026", artist: "Lady Gaga & Bruno Mars", title: "Die With A Smile"),
        .init(category: "recent_2024_2026", artist: "ROSÉ & Bruno Mars", title: "APT."),
        .init(category: "recent_2024_2026", artist: "Gracie Abrams", title: "That's So True"),
        .init(category: "recent_2024_2026", artist: "Doechii", title: "DENIAL IS A RIVER"),
        // Arabic (10)
        .init(category: "arabic", artist: "Fairuz", title: "Konna Netlaka"),
        .init(category: "arabic", artist: "فيروز", title: "سألوني الناس"),
        .init(category: "arabic", artist: "Amr Diab", title: "Tamally Maak"),
        .init(category: "arabic", artist: "عمرو دياب", title: "تملي معاك"),
        .init(category: "arabic", artist: "Umm Kulthum", title: "Enta Omri"),
        .init(category: "arabic", artist: "Nancy Ajram", title: "Ah W Noss"),
        .init(category: "arabic", artist: "Elissa", title: "Bastanak"),
        .init(category: "arabic", artist: "Wegz", title: "El Bakht"),
        .init(category: "arabic", artist: "Mashrou' Leila", title: "Shim El Yasmine"),
        .init(category: "arabic", artist: "Sherine", title: "Sabry Aalil"),
        // International (9)
        .init(category: "international", artist: "Bad Bunny", title: "Tití Me Preguntó"),
        .init(category: "international", artist: "Stromae", title: "Alors on danse"),
        .init(category: "international", artist: "BTS", title: "Dynamite"),
        .init(category: "international", artist: "YOASOBI", title: "夜に駆ける"),
        .init(category: "international", artist: "ROSALÍA", title: "MALAMENTE"),
        .init(category: "international", artist: "Rammstein", title: "Du Hast"),
        .init(category: "international", artist: "Manu Chao", title: "Me Gustas Tú"),
        .init(category: "international", artist: "Burna Boy", title: "Last Last"),
        .init(category: "international", artist: "Arijit Singh", title: "Tum Hi Ho"),
        // YouTube-formatted & Featured (8)
        .init(category: "youtube_formatted", artist: "Mark Ronson", title: "Uptown Funk (Official Video) ft. Bruno Mars"),
        .init(category: "youtube_formatted", artist: "Wiz Khalifa", title: "See You Again ft. Charlie Puth [Official Video] Furious 7 Soundtrack"),
        .init(category: "youtube_formatted", artist: "Travis Scott", title: "SICKO MODE (Audio)"),
        .init(category: "youtube_formatted", artist: "Calvin Harris - Topic", title: "Summer"),
        .init(category: "youtube_formatted", artist: "DaftPunkVEVO", title: "Daft Punk - Get Lucky (Official Audio) ft. Pharrell Williams, Nile Rodgers"),
        .init(category: "youtube_formatted", artist: "Post Malone", title: "Sunflower (Spider-Man: Into the Spider-Verse) ft. Swae Lee"),
        .init(category: "youtube_formatted", artist: "Drake", title: "God's Plan (Official Video) [Lyrics]"),
        .init(category: "youtube_formatted", artist: "SZA", title: "Kill Bill (Official Audio)"),
        // Version-sensitive (10)
        .init(category: "version_sensitive", artist: "Eagles", title: "Hotel California (Live on MTV, 1994)"),
        .init(category: "version_sensitive", artist: "Nirvana", title: "About a Girl (MTV Unplugged)"),
        .init(category: "version_sensitive", artist: "Daft Punk", title: "Harder, Better, Faster, Stronger (Alive 2007)"),
        .init(category: "version_sensitive", artist: "Lana Del Rey", title: "Summertime Sadness (Cedric Gervais Remix)"),
        .init(category: "version_sensitive", artist: "Lykke Li", title: "I Follow Rivers (The Magician Remix)"),
        .init(category: "version_sensitive", artist: "Dua Lipa", title: "Levitating (feat. DaBaby)"),
        .init(category: "version_sensitive", artist: "Eric Clapton", title: "Tears in Heaven (Acoustic Live)"),
        .init(category: "version_sensitive", artist: "a-ha", title: "Take On Me (Acoustic)"),
        .init(category: "version_sensitive", artist: "Pink Floyd", title: "Comfortably Numb (2011 Remastered Version)"),
        .init(category: "version_sensitive", artist: "Queen", title: "Bohemian Rhapsody (Remastered 2011)"),
        // Niche (6)
        .init(category: "niche", artist: "Miles Davis", title: "So What"),
        .init(category: "niche", artist: "Khruangbin", title: "Time (You and I)"),
        .init(category: "niche", artist: "Nujabes", title: "Feather (feat. Cise Starr & Akin)"),
        .init(category: "niche", artist: "Boards of Canada", title: "Roygbiv"),
        .init(category: "niche", artist: "Joe Hisaishi", title: "One Summer's Day"),
        .init(category: "niche", artist: "Fairouz", title: "Li Beirut")
    ]

    func testLive65SongArtworkBenchmark() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["SHAUDI_ARTWORK_BENCHMARK"] == "1",
            "Opt-in live benchmark; set SHAUDI_ARTWORK_BENCHMARK=1"
        )
        let tmpCache = FileManager.default.temporaryDirectory.appendingPathComponent("artwork-bench-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: tmpCache) }

        let resolver = OfficialArtworkResolver(
            fileURL: tmpCache,
            isAudioCritical: { false },
            allowsOptionalWork: { true }
        )

        var coldMs: [Double] = []
        var warmMs: [Double] = []
        var matched = 0
        var compilations = 0
        var withISRC = 0
        var byCategory: [String: (hit: Int, total: Int)] = [:]
        var misses: [String] = []

        for item in Self.suite {
            let req = ArtworkLookupRequest(artist: item.artist, title: item.title)
            let t0 = CFAbsoluteTimeGetCurrent()
            let match = await resolver.resolve(req, priority: .critical)
            let dt = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            coldMs.append(dt)

            var bucket = byCategory[item.category, default: (0, 0)]
            bucket.total += 1
            if let match {
                matched += 1
                bucket.hit += 1
                if match.isrc != nil { withISRC += 1 }
                if ArtworkIdentityMatcher.isCompilationAlbum(match.albumTitle) { compilations += 1 }
            } else {
                misses.append("\(item.artist) - \(item.title) [\(item.category)]")
            }
            byCategory[item.category] = bucket
        }

        await resolver.flushToDisk()
        let cacheBytes = (try? tmpCache.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0

        // Warm cache pass (measures cache hit speed across all 65 songs)
        for item in Self.suite {
            let req = ArtworkLookupRequest(artist: item.artist, title: item.title)
            let t0 = CFAbsoluteTimeGetCurrent()
            _ = await resolver.resolve(req, priority: .critical)
            warmMs.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
        }

        let metrics = await resolver.metrics
        coldMs.sort()
        warmMs.sort()
        func pct(_ arr: [Double], _ p: Double) -> Double {
            guard !arr.isEmpty else { return 0 }
            return arr[min(arr.count - 1, max(0, Int(Double(arr.count - 1) * p)))]
        }

        let summary = """
        [ArtworkBenchmark65] matched=\(matched)/\(Self.suite.count) (\(String(format: "%.1f", 100.0 * Double(matched) / Double(Self.suite.count)))%)
        [ArtworkBenchmark65] providers=deezer:\(metrics.providerHits[.deezer, default: 0]) itunes:\(metrics.providerHits[.itunes, default: 0]) caa:\(metrics.providerHits[.caa, default: 0]) misses:\(metrics.providerMisses)
        [ArtworkBenchmark65] isrc_captured=\(withISRC)/\(matched) compilations=\(compilations)
        [ArtworkBenchmark65] cold_ms p50=\(String(format: "%.1f", pct(coldMs, 0.50))) p95=\(String(format: "%.1f", pct(coldMs, 0.95))) mean=\(String(format: "%.1f", coldMs.reduce(0, +) / Double(coldMs.count)))
        [ArtworkBenchmark65] warm_ms p50=\(String(format: "%.3f", pct(warmMs, 0.50))) p95=\(String(format: "%.3f", pct(warmMs, 0.95))) cache_hits=\(metrics.metadataCacheHits) neg_hits=\(metrics.negativeCacheHits) cache_bytes=\(cacheBytes)
        [ArtworkBenchmark65] categories=\(byCategory.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value.hit)/\($0.value.total)" }.joined(separator: " "))
        [ArtworkBenchmark65] misses_list=\(misses.joined(separator: " | "))
        """
        print(summary)
        let attachment = XCTAttachment(string: summary)
        attachment.name = "artwork-benchmark-65"
        attachment.lifetime = .keepAlways
        add(attachment)

        XCTAssertGreaterThanOrEqual(matched, 55, "Expected >= 85% official artwork coverage across 65 diverse songs")
    }
}
