//
//  LyricsBackendTests.swift
//  ShaudiTests
//

import Foundation
import XCTest
@testable import Shaudi
import YouTubeKit

final class LyricsBackendTests: XCTestCase {

    // MARK: - 1. Parsers (LRCLIB YAML, LRC, ELRC, YouTube json3)

    func testLRCLIBYAMLParserHandlesExplicitAndOmittedWordEndTimesAndQuotes() throws {
        let yaml = """
        version: '1.0'
        metadata:
          title: Creep
          artist: Radiohead
          duration_ms: 239000
          instrumental: false
          language: en
        lines:
        - text: Couldn't look you in the eye
          start_ms: 26140
          end_ms: 31690
          words:
          - text: 'Couldn''t '
            start_ms: 26140
          - text: 'look '
            start_ms: 26848
          - text: 'you '
            start_ms: 27173
            end_ms: 27423
          - text: "in \\"the\\" "
            start_ms: 27423
          - text: eye
            start_ms: 27754
        """

        let parsed = try XCTUnwrap(LyricsParser.parseLRCLIBLyricsfile(yaml))
        XCTAssertEqual(parsed.syncKind, .wordSynced)
        XCTAssertEqual(parsed.languageCode, "en")
        XCTAssertFalse(parsed.isRTL)
        XCTAssertEqual(parsed.lines.count, 1)

        let line = parsed.lines[0]
        XCTAssertEqual(line.text, "Couldn't look you in the eye")
        XCTAssertEqual(line.words.count, 5)
        XCTAssertEqual(line.words[0].text, "Couldn't")
        XCTAssertEqual(line.words[0].trailingWhitespace, " ")
        XCTAssertEqual(line.words[0].startTime, 26.140, accuracy: 0.001)
        // Omitted end_ms inferred cleanly from next word's start_ms
        XCTAssertEqual(line.words[0].endTime, 26.848, accuracy: 0.001)
        // Double-quoted escaped quotes unescaped properly
        XCTAssertEqual(line.words[3].text, #"in "the""#)
        // Final word's omitted end_ms inferred from line's end_ms
        XCTAssertEqual(line.words[4].endTime, 31.690, accuracy: 0.001)
        XCTAssertEqual(line.words[0].progress(atLyricTime: 26.494), 0.5, accuracy: 0.01)
    }

    func testStandardAndEnhancedLRCParserExpandsMultiTimestampsAndOffset() throws {
        let lrc = """
        [offset:+500]
        [00:10.00][01:05.50]Repeated chorus line
        [00:20.250]<00:20.250>Hello <00:21.000>world
        """

        let parsed = try XCTUnwrap(LyricsParser.parseLRC(lrc))
        XCTAssertEqual(parsed.syncKind, .wordSynced)
        XCTAssertEqual(parsed.lrcOffsetSeconds, 0.5, accuracy: 0.001)
        XCTAssertEqual(parsed.lines.count, 3)
        XCTAssertEqual(parsed.lines[0].startTime ?? -1, 10.0, accuracy: 0.001)
        XCTAssertEqual(parsed.lines[1].startTime ?? -1, 20.25, accuracy: 0.001)
        XCTAssertEqual(parsed.lines[1].words.count, 2)
        XCTAssertEqual(parsed.lines[1].words[0].text, "Hello")
        XCTAssertEqual(parsed.lines[1].words[0].trailingWhitespace, " ")
        XCTAssertEqual(parsed.lines[1].words[1].text, "world")
        XCTAssertEqual(parsed.lines[2].startTime ?? -1, 65.5, accuracy: 0.001)
    }

    func testYouTubeJSON3CaptionParserStripsSFXAndDetectsArabicRTL() throws {
        let json = """
        {
          "events": [
            {"tStartMs": 1000, "dDurationMs": 2000, "segs": [{"utf8": "[Music]"}]},
            {"tStartMs": 45920, "dDurationMs": 2800, "segs": [{"utf8": "♪ تملي معاك ♪"}]},
            {"tStartMs": 48770, "dDurationMs": 4200, "segs": [{"utf8": "ولو حتى بعيد عني\\nفي قلبي هواك"}]},
            {"tStartMs": 54600, "dDurationMs": 2500, "segs": [{"utf8": "تملي معاك"}]},
            {"tStartMs": 54800, "dDurationMs": 2200, "segs": [{"utf8": "تملي معاك"}]},
            {"tStartMs": 57480, "dDurationMs": 4000, "segs": [{"utf8": "تملي في بالي وفي قلبي ولا بنساك"}]}
          ]
        }
        """

        let parsed = try XCTUnwrap(LyricsParser.parseYouTubeJSON3(Data(json.utf8), languageCode: "ar"))
        XCTAssertEqual(parsed.syncKind, .lineSynced)
        XCTAssertEqual(parsed.languageCode, "ar")
        XCTAssertTrue(parsed.isRTL)
        // [Music] stripped and duplicate roll-up cue at 54.8s deduplicated -> 4 clean lines.
        XCTAssertEqual(parsed.lines.count, 4)
        XCTAssertEqual(parsed.lines[0].text, "تملي معاك")
        XCTAssertTrue(parsed.lines[0].isRTL)
        XCTAssertEqual(parsed.lines[0].startTime ?? -1, 45.92, accuracy: 0.01)
        XCTAssertEqual(parsed.lines[1].text, "ولو حتى بعيد عني في قلبي هواك")
    }

    // MARK: - 2. Arabic Normalization & Strict Recording Matching

    func testArabicNormalizationAndPerLineRTLDetection() {
        XCTAssertEqual(LyricsTextNormalizer.normalizeArabic("كِيفَك إِنتَ"), "كيفك انت")
        XCTAssertEqual(LyricsTextNormalizer.normalizeArabic("آه ونص"), "اه ونص")
        XCTAssertEqual(LyricsTextNormalizer.normalizeArabic("إليسا — بتمون"), "اليسا — بتمون")
        XCTAssertEqual(LyricsTextNormalizer.normalizeArabic("تملّي معاك"), "تملي معاك")
        XCTAssertEqual(LyricsTextNormalizer.normalizeArabic("ليلة"), "ليله")

        XCTAssertTrue(LyricsTextNormalizer.isRTLDominant("تملي في بالي وفي قلبي"))
        XCTAssertTrue(LyricsTextNormalizer.isRTLDominant("Wegz - البخت"))
        XCTAssertFalse(LyricsTextNormalizer.isRTLDominant("When you were here before"))
    }

    func testMatcherRejectsAcousticLiveKaraokeAndPrefersUncensored() {
        let studioQueryFlags = ArtworkIdentityMatcher.versionFlags(of: "Creep")

        let acousticCand = LyricsCandidateMatcher.Candidate(
            artist: "Radiohead",
            title: "Creep (Acoustic)",
            album: "Pablo Honey",
            duration: 259,
            syncKind: .wordSynced,
            isInstrumental: false,
            isCensored: false
        )
        XCTAssertNil(
            LyricsCandidateMatcher.evaluate(
                queryArtist: "Radiohead",
                queryTitle: "Creep",
                queryDuration: 239,
                queryFlags: studioQueryFlags,
                candidate: acousticCand
            ),
            "Studio query must reject acoustic version"
        )

        let karaokeCand = LyricsCandidateMatcher.Candidate(
            artist: "Radiohead Tribute",
            title: "Creep (Karaoke Version)",
            album: "Karaoke Hits",
            duration: 239,
            syncKind: .lineSynced,
            isInstrumental: false,
            isCensored: false
        )
        XCTAssertNil(
            LyricsCandidateMatcher.evaluate(
                queryArtist: "Radiohead",
                queryTitle: "Creep",
                queryDuration: 239,
                queryFlags: studioQueryFlags,
                candidate: karaokeCand
            )
        )

        let cleanCand = LyricsCandidateMatcher.Candidate(
            artist: "Radiohead",
            title: "Creep (Radio Edit)",
            album: "Pablo Honey",
            duration: 239,
            syncKind: .wordSynced,
            isInstrumental: false,
            isCensored: true
        )
        let explicitCand = LyricsCandidateMatcher.Candidate(
            artist: "Radiohead",
            title: "Creep",
            album: "Pablo Honey",
            duration: 239,
            syncKind: .wordSynced,
            isInstrumental: false,
            isCensored: false
        )
        let cleanDecision = LyricsCandidateMatcher.evaluate(
            queryArtist: "Radiohead",
            queryTitle: "Creep",
            queryDuration: 239,
            queryFlags: studioQueryFlags,
            candidate: cleanCand
        )
        let explicitDecision = LyricsCandidateMatcher.evaluate(
            queryArtist: "Radiohead",
            queryTitle: "Creep",
            queryDuration: 239,
            queryFlags: studioQueryFlags,
            candidate: explicitCand
        )
        XCTAssertNotNil(explicitDecision)
        if let cleanDecision, let explicitDecision {
            XCTAssertGreaterThan(explicitDecision.score, cleanDecision.score)
        }
    }

    func testMatcherRejectsMisalignedSyncedStudioForLiveButAllowsPlainFallback() {
        let liveFlags = ArtworkIdentityMatcher.versionFlags(of: "Hello (Live at the Royal Albert Hall)")
        let syncedStudio = LyricsCandidateMatcher.Candidate(
            artist: "Adele",
            title: "Hello",
            album: "25",
            duration: 295,
            syncKind: .wordSynced,
            isInstrumental: false,
            isCensored: false
        )
        XCTAssertNil(
            LyricsCandidateMatcher.evaluate(
                queryArtist: "Adele",
                queryTitle: "Hello (Live at the Royal Albert Hall)",
                queryDuration: 330,
                queryFlags: liveFlags,
                candidate: syncedStudio
            )
        )

        let plainStudio = LyricsCandidateMatcher.Candidate(
            artist: "Adele",
            title: "Hello",
            album: "25",
            duration: 295,
            syncKind: .plain,
            isInstrumental: false,
            isCensored: false
        )
        let decision = LyricsCandidateMatcher.evaluate(
            queryArtist: "Adele",
            queryTitle: "Hello (Live at the Royal Albert Hall)",
            queryDuration: 330,
            queryFlags: liveFlags,
            candidate: plainStudio,
            allowRelaxedMVDuration: true
        )
        XCTAssertNotNil(decision)
        XCTAssertEqual(decision?.isStudioFallbackForAlternateVersion, true)
    }

    // MARK: - 3. Piecewise SponsorBlock Timeline & Inverse Seek Math

    func testPiecewiseSponsorBlockForwardAndInverseSeekRoundTrip() {
        let segments = [
            LyricsTimingSegment(startTime: 0, endTime: 20.0),
            LyricsTimingSegment(startTime: 100.0, endTime: 115.0)
        ]
        let timing = LyricsTimingAdjustment(
            source: .sponsorBlock,
            skippedSegments: segments,
            staticOffsetSeconds: 0,
            manualOffsetSeconds: 0.5,
            autoSyncConfidence: .high
        )
        let mapper = LyricsTimelineMapper(timing: timing, isNativeVideoTimeline: false)

        // During leading 20s intro: off-topic == true, mapped lyric time pinned to 0 + manualOffset(0.5)
        XCTAssertTrue(mapper.isInOffTopicSegment(atVideoTime: 10.0))
        XCTAssertEqual(mapper.lyricTime(forVideoTime: 10.0), 0.5, accuracy: 0.001)

        // After intro (video 50s -> music 30s -> lyric 30.5s)
        XCTAssertFalse(mapper.isInOffTopicSegment(atVideoTime: 50.0))
        XCTAssertEqual(mapper.lyricTime(forVideoTime: 50.0), 30.5, accuracy: 0.001)
        XCTAssertEqual(mapper.videoTime(forLyricTime: 30.5), 50.0, accuracy: 0.001)

        // During mid-song skit (video 108s -> music stays at 80s -> lyric 80.5s)
        XCTAssertTrue(mapper.isInOffTopicSegment(atVideoTime: 108.0))
        XCTAssertEqual(mapper.lyricTime(forVideoTime: 108.0), 80.5, accuracy: 0.001)

        // After mid-song skit (video 125s -> skipped 20 + 15 = 35s -> music 90s -> lyric 90.5s)
        XCTAssertFalse(mapper.isInOffTopicSegment(atVideoTime: 125.0))
        XCTAssertEqual(mapper.lyricTime(forVideoTime: 125.0), 90.5, accuracy: 0.001)
        XCTAssertEqual(mapper.videoTime(forLyricTime: 90.5), 125.0, accuracy: 0.001)

        // One-tap syncLine computes exact manual offset needed
        let line = LyricsLine(id: 0, text: "Verse 2", startTime: 92.0, endTime: 96.0)
        let needed = mapper.manualOffsetNeeded(toAlignLine: line, toVideoTime: 125.0)
        XCTAssertEqual(needed ?? -999, 2.0, accuracy: 0.001)
    }

    func testNativeVideoTimelineNeverAppliesSponsorBlockSegments() {
        let timing = LyricsTimingAdjustment(
            source: .sponsorBlock,
            skippedSegments: [LyricsTimingSegment(startTime: 0, endTime: 30.0)],
            staticOffsetSeconds: 1.0,
            manualOffsetSeconds: -0.25
        )
        let mapper = LyricsTimelineMapper(timing: timing, isNativeVideoTimeline: true)
        XCTAssertFalse(mapper.isInOffTopicSegment(atVideoTime: 10.0))
        XCTAssertEqual(mapper.lyricTime(forVideoTime: 45.0), 44.75, accuracy: 0.001)
        XCTAssertEqual(mapper.videoTime(forLyricTime: 44.75), 45.0, accuracy: 0.001)
    }

    func testTimelineSnapshotBinarySearchAndInterludeGap() {
        let lines = [
            LyricsLine(
                id: 0,
                text: "First line",
                startTime: 10.0,
                endTime: 14.0,
                words: [
                    LyricsWord(id: 0, text: "First", trailingWhitespace: " ", startTime: 10.0, endTime: 12.0),
                    LyricsWord(id: 1, text: "line", trailingWhitespace: "", startTime: 12.0, endTime: 14.0)
                ]
            ),
            LyricsLine(id: 1, text: "After long interlude", startTime: 25.0, endTime: 29.0)
        ]
        let doc = LyricsDocument(
            videoID: "vid1",
            canonicalKey: "artist\u{1F}song",
            provider: .lrclib,
            syncKind: .wordSynced,
            lines: lines,
            matchedArtist: "Artist",
            matchedTitle: "Song",
            matchedAlbum: nil,
            lyricsDuration: 180,
            languageCode: "en",
            isRTL: false,
            isNativeVideoTimeline: false,
            isStudioFallbackForAlternateVersion: false,
            lrcOffsetSeconds: 0,
            fetchedAt: .now,
            attributionText: nil
        )
        let mapper = LyricsTimelineMapper(timing: LyricsTimingAdjustment())

        let before = mapper.snapshot(atVideoTime: 5.0, in: doc)
        XCTAssertTrue(before.isBeforeFirstLine)
        XCTAssertNil(before.activeLineIndex)

        let midWord = mapper.snapshot(atVideoTime: 11.0, in: doc)
        XCTAssertEqual(midWord.activeLineIndex, 0)
        XCTAssertEqual(midWord.activeWordIndex, 0)
        XCTAssertEqual(midWord.activeWordProgress, 0.5, accuracy: 0.01)

        // 11-second instrumental gap between 14s and 25s -> clears highlight cleanly after 14.5s
        let interlude = mapper.snapshot(atVideoTime: 18.0, in: doc)
        XCTAssertNil(interlude.activeLineIndex)
        XCTAssertFalse(interlude.isAfterLastLine)

        let line2 = mapper.snapshot(atVideoTime: 26.0, in: doc)
        XCTAssertEqual(line2.activeLineIndex, 1)

        let after = mapper.snapshot(atVideoTime: 35.0, in: doc)
        XCTAssertNil(after.activeLineIndex)
        XCTAssertTrue(after.isAfterLastLine)
    }

    // MARK: - 4. Caching, Persistence, Deduplication, Playback & Rate-Limit Isolation

    func testDiskCachePersistsAcrossRelaunchAndPreservesManualOffsets() async {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShaudiLyricsTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let primary = MockLyricsProvider(id: .lrclib, behavior: .wordSynced(duration: 200))
        let timing = MockTimingProvider(segments: [LyricsTimingSegment(startTime: 0, endTime: 20.0)])

        let resolver1 = LyricsResolver(
            providers: [primary],
            timingProvider: timing,
            cacheRootURL: tempDir,
            isAudioCritical: { false },
            allowsOptionalNetwork: { true },
            allowsYouTubeFallback: { true },
            cachedArtworkMatchLookup: { _ in nil },
            captionTracksLookup: { _ in [] }
        )

        let req = LyricsLookupRequest(
            videoID: "mv123456789",
            title: "The Weeknd - Blinding Lights (Official Video)",
            artist: "TheWeekndVEVO",
            duration: 220
        )
        let first = await resolver1.resolve(req)
        guard case .loaded(let firstPayload) = first else {
            return XCTFail("Expected .loaded, got \(first)")
        }
        XCTAssertFalse(firstPayload.fromCache)
        XCTAssertEqual(firstPayload.timing.source, .sponsorBlock)
        XCTAssertEqual(firstPayload.timing.autoSyncConfidence, .high)
        let callsAfterFirst = await primary.callCount
        let sbCallsAfterFirst = await timing.callCount
        XCTAssertEqual(callsAfterFirst, 1)
        XCTAssertEqual(sbCallsAfterFirst, 1)

        _ = await resolver1.setManualOffset(-0.75, forVideoID: req.videoID)

        // Simulate app relaunch with brand new LyricsResolver pointing at the same disk cache directory
        let resolver2 = LyricsResolver(
            providers: [primary],
            timingProvider: timing,
            cacheRootURL: tempDir,
            isAudioCritical: { false },
            allowsOptionalNetwork: { true },
            allowsYouTubeFallback: { true },
            cachedArtworkMatchLookup: { _ in nil },
            captionTracksLookup: { _ in [] }
        )

        let second = await resolver2.resolve(req)
        guard case .loaded(let secondPayload) = second else {
            return XCTFail("Expected cached .loaded, got \(second)")
        }
        XCTAssertTrue(secondPayload.fromCache)
        XCTAssertEqual(secondPayload.timing.manualOffsetSeconds, -0.75, accuracy: 0.001)
        XCTAssertEqual(secondPayload.timing.source, .sponsorBlock)
        // Zero additional network calls after relaunch!
        let callsAfterSecond = await primary.callCount
        let sbCallsAfterSecond = await timing.callCount
        XCTAssertEqual(callsAfterSecond, 1)
        XCTAssertEqual(sbCallsAfterSecond, 1)

        // Clearing document cache preserves user's manual offset!
        await resolver2.clearCache(preserveManualOffsets: true)
        let preservedOffset = await resolver2.manualOffset(forVideoID: req.videoID)
        XCTAssertEqual(preservedOffset, -0.75, accuracy: 0.001)
    }

    func testInstrumentalShortCircuitsWaterfallAndNegativeCachePreventsRepeatCalls() async {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShaudiLyricsInst-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let primaryInst = MockLyricsProvider(id: .lrclib, behavior: .instrumental)
        let secondary = MockLyricsProvider(id: .youtubeCaptions, behavior: .wordSynced(duration: 180))

        let resolver = LyricsResolver(
            providers: [primaryInst, secondary],
            timingProvider: MockTimingProvider(segments: []),
            cacheRootURL: tempDir,
            isAudioCritical: { false },
            allowsOptionalNetwork: { true },
            allowsYouTubeFallback: { true },
            cachedArtworkMatchLookup: { _ in nil },
            captionTracksLookup: { _ in [] }
        )

        let instReq = LyricsLookupRequest(videoID: "inst1", title: "Avril 14th", artist: "Aphex Twin", duration: 125)
        let state = await resolver.resolve(instReq)
        guard case .instrumental(let doc) = state else {
            return XCTFail("Expected .instrumental, got \(state)")
        }
        XCTAssertEqual(doc.provider, .lrclib)
        let secCalls = await secondary.callCount
        XCTAssertEqual(secCalls, 0, "Instrumental short-circuit must never call fallback providers")

        // Negative cache test
        let missPrimary = MockLyricsProvider(id: .lrclib, behavior: .notFound)
        let missResolver = LyricsResolver(
            providers: [missPrimary],
            timingProvider: MockTimingProvider(segments: []),
            cacheRootURL: tempDir,
            isAudioCritical: { false },
            allowsOptionalNetwork: { true },
            allowsYouTubeFallback: { true },
            cachedArtworkMatchLookup: { _ in nil },
            captionTracksLookup: { _ in [] }
        )
        let missReq = LyricsLookupRequest(videoID: "miss1", title: "Obscure Demo", artist: "Unknown", duration: 180)
        _ = await missResolver.resolve(missReq)
        _ = await missResolver.resolve(missReq)
        let missCallsBeforeForce = await missPrimary.callCount
        XCTAssertEqual(missCallsBeforeForce, 1, "Second lookup must hit negative cache")

        // Explicit forceRefresh bypasses negative cache
        _ = await missResolver.resolve(missReq, forceRefresh: true)
        let missCallsAfterForce = await missPrimary.callCount
        XCTAssertEqual(missCallsAfterForce, 2)
    }

    func testDeduplicationPlaybackYieldAndControllerStaleResponseGuard() async {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShaudiLyricsDedup-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let slowProvider = MockLyricsProvider(id: .lrclib, behavior: .wordSynced(duration: 200), delayNs: 120_000_000)

        // 1. Background prefetch yields completely when playback is audio-critical
        let criticalResolver = LyricsResolver(
            providers: [slowProvider],
            timingProvider: MockTimingProvider(segments: []),
            cacheRootURL: tempDir,
            isAudioCritical: { true },
            allowsOptionalNetwork: { true },
            allowsYouTubeFallback: { false },
            cachedArtworkMatchLookup: { _ in nil },
            captionTracksLookup: { _ in [] }
        )
        let bgState = await criticalResolver.resolve(
            LyricsLookupRequest(videoID: "bg1", title: "Song", artist: "Artist", duration: 200),
            priority: .background
        )
        if case .unavailable(_, .cancelled) = bgState {} else {
            XCTFail("Expected background prefetch to yield cleanly during audioCritical, got \(bgState)")
        }
        let callsDuringCritical = await slowProvider.callCount
        XCTAssertEqual(callsDuringCritical, 0)

        // 2. Concurrent deduplication: 4 parallel resolves -> 1 provider call
        let resolver = LyricsResolver(
            providers: [slowProvider],
            timingProvider: MockTimingProvider(segments: []),
            cacheRootURL: tempDir,
            isAudioCritical: { false },
            allowsOptionalNetwork: { true },
            allowsYouTubeFallback: { true },
            cachedArtworkMatchLookup: { _ in nil },
            captionTracksLookup: { _ in [] }
        )
        let req = LyricsLookupRequest(videoID: "dedup1", title: "Song", artist: "Artist", duration: 200)
        async let r1 = resolver.resolve(req)
        async let r2 = resolver.resolve(req)
        async let r3 = resolver.resolve(req)
        async let r4 = resolver.resolve(req)
        let results = await [r1, r2, r3, r4]
        XCTAssertEqual(results.count, 4)
        let callsAfterDedup = await slowProvider.callCount
        XCTAssertEqual(callsAfterDedup, 1, "4 concurrent requests must collapse into 1 provider call")

        // 3. Stale-response guard on @MainActor LyricsController (rapid switch A -> B)
        let controller = await MainActor.run { LyricsController(resolver: resolver) }
        let reqA = LyricsLookupRequest(videoID: "songA", title: "Slow Song A", artist: "Artist A", duration: 200)
        let reqB = LyricsLookupRequest(videoID: "songB", title: "Fast Song B", artist: "Artist B", duration: 200)

        await MainActor.run {
            controller.loadLyrics(for: reqA)
            controller.loadLyrics(for: reqB)
        }
        try? await Task.sleep(nanoseconds: 280_000_000)

        let finalState = await MainActor.run { controller.state }
        XCTAssertEqual(finalState.videoID, "songB", "Delayed response from Song A must never overwrite Song B")
    }

    func testYouTubeCaptionProviderRespectsRateLimitBreaker() async throws {
        let provider = YouTubeCaptionLyricsProvider()
        let caption = YouTubeCaptionTrack(
            baseURL: URL(string: "https://www.youtube.com/api/timedtext?v=test123&lang=ar")!,
            languageCode: "ar",
            name: "Arabic",
            kind: nil
        )
        let req = LyricsLookupRequest(videoID: "test123", title: "عمرو دياب - تملي معاك", artist: "Amr Diab", duration: 260)
        let ctx = LyricsProviderContext(
            request: req,
            cleaned: ArtworkIdentityMatcher.cleanedIdentity(artist: req.artist, title: req.title),
            canonicalArtworkMatch: nil,
            cachedCaptionTracks: [caption],
            allowsYouTubeNetworkFallback: false,
            allowsOptionalNetwork: true,
            priority: .userInitiated
        )
        let res = try await provider.fetchLyrics(for: ctx)
        XCTAssertEqual(res, .notFound)
        let usage = await provider.usageSnapshot()
        XCTAssertEqual(usage.requests, 0, "Must make 0 requests when YouTube breaker/fallback is disabled")
    }

    func testSponsorBlockDistinguishesAlreadyMVTimedFromStudioTimedWithMVDuration() async {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShaudiLyricsMVDist-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Case A: Already MV-timed (Drake Hotline Bling: dur=296, firstLine=22.3s, SB intro=20.15s -> DO NOT double-shift!)
        let mvTimedProvider = MockLyricsProvider(id: .lrclib, behavior: .wordSynced(duration: 296, firstLineStart: 22.32))
        let drakeSB = MockTimingProvider(segments: [LyricsTimingSegment(startTime: 0, endTime: 20.15)])
        let drakeResolver = LyricsResolver(
            providers: [mvTimedProvider],
            timingProvider: drakeSB,
            cacheRootURL: tempDir.appendingPathComponent("a", isDirectory: true),
            isAudioCritical: { false },
            allowsOptionalNetwork: { true },
            allowsYouTubeFallback: { true },
            cachedArtworkMatchLookup: { _ in nil },
            captionTracksLookup: { _ in [] }
        )
        let drakeState = await drakeResolver.resolve(
            LyricsLookupRequest(videoID: "uxpDa-c-4Mc", title: "Drake - Hotline Bling (Official Video)", artist: "DrakeVEVO", duration: 295)
        )
        guard case .loaded(let drakePayload) = drakeState else { return XCTFail("Expected loaded") }
        XCTAssertEqual(drakePayload.timing.source, .none, "Already MV-timed lyrics must not be double-shifted by SponsorBlock")
        XCTAssertEqual(drakePayload.timing.autoSyncConfidence, .exact)

        // Case B: Falsely MV-duration-tagged studio lyrics (Adele Hello: dur=366, firstLine=5.82s, SB intro=74.94s -> APPLY leading intro!)
        let studioTaggedProvider = MockLyricsProvider(id: .lrclib, behavior: .wordSynced(duration: 366, firstLineStart: 5.82))
        let adeleSB = MockTimingProvider(segments: [LyricsTimingSegment(startTime: 0, endTime: 74.94)])
        let adeleResolver = LyricsResolver(
            providers: [studioTaggedProvider],
            timingProvider: adeleSB,
            cacheRootURL: tempDir.appendingPathComponent("b", isDirectory: true),
            isAudioCritical: { false },
            allowsOptionalNetwork: { true },
            allowsYouTubeFallback: { true },
            cachedArtworkMatchLookup: { _ in nil },
            captionTracksLookup: { _ in [] }
        )
        let adeleState = await adeleResolver.resolve(
            LyricsLookupRequest(videoID: "YQHsXMglC9A", title: "Adele - Hello (Official Music Video)", artist: "AdeleVEVO", duration: 367)
        )
        guard case .loaded(let adelePayload) = adeleState else { return XCTFail("Expected loaded") }
        XCTAssertEqual(adelePayload.timing.source, .sponsorBlock, "Studio lyrics starting at 5.8s inside a 74.9s intro must apply SponsorBlock")
        XCTAssertEqual(adelePayload.timing.totalSkippedDuration, 74.94, accuracy: 0.05)
        XCTAssertEqual(adelePayload.mapper.videoTime(forLyricTime: 5.82), 80.76, accuracy: 0.05)
    }
}

// MARK: - Deterministic Test Doubles

private actor MockLyricsProvider: LyricsProvider {
    enum Behavior: Sendable {
        case wordSynced(duration: TimeInterval, firstLineStart: TimeInterval = 10.0)
        case instrumental
        case notFound
    }

    nonisolated let id: LyricsProviderID
    private let behavior: Behavior
    private let delayNs: UInt64
    private(set) var callCount = 0

    init(id: LyricsProviderID, behavior: Behavior, delayNs: UInt64 = 0) {
        self.id = id
        self.behavior = behavior
        self.delayNs = delayNs
    }

    func fetchLyrics(for context: LyricsProviderContext) async throws -> LyricsProviderResult {
        callCount += 1
        if delayNs > 0 {
            try await Task.sleep(nanoseconds: delayNs)
        }
        try Task.checkCancellation()
        switch behavior {
        case .notFound:
            return .notFound
        case .instrumental:
            return .instrumental(
                LyricsDocument(
                    videoID: context.request.videoID,
                    canonicalKey: context.request.canonicalKey,
                    provider: id,
                    syncKind: .instrumental,
                    lines: [],
                    matchedArtist: context.cleaned.artist,
                    matchedTitle: context.cleaned.title,
                    matchedAlbum: nil,
                    lyricsDuration: context.request.duration,
                    languageCode: nil,
                    isRTL: false,
                    isNativeVideoTimeline: false,
                    isStudioFallbackForAlternateVersion: false,
                    lrcOffsetSeconds: 0,
                    fetchedAt: .now,
                    attributionText: "Mock Instrumental"
                )
            )
        case .wordSynced(let duration, let firstStart):
            let lines = [
                LyricsLine(
                    id: 0,
                    text: "Sample synced line",
                    startTime: firstStart,
                    endTime: firstStart + 4.0,
                    words: [
                        LyricsWord(id: 0, text: "Sample", trailingWhitespace: " ", startTime: firstStart, endTime: firstStart + 1.5),
                        LyricsWord(id: 1, text: "synced", trailingWhitespace: " ", startTime: firstStart + 1.5, endTime: firstStart + 3.0),
                        LyricsWord(id: 2, text: "line", trailingWhitespace: "", startTime: firstStart + 3.0, endTime: firstStart + 4.0)
                    ]
                )
            ]
            return .matched(
                LyricsDocument(
                    videoID: context.request.videoID,
                    canonicalKey: context.request.canonicalKey,
                    provider: id,
                    syncKind: .wordSynced,
                    lines: lines,
                    matchedArtist: context.cleaned.artist,
                    matchedTitle: context.cleaned.title,
                    matchedAlbum: nil,
                    lyricsDuration: duration,
                    languageCode: "en",
                    isRTL: false,
                    isNativeVideoTimeline: false,
                    isStudioFallbackForAlternateVersion: false,
                    lrcOffsetSeconds: 0,
                    fetchedAt: .now,
                    attributionText: "Mock"
                )
            )
        }
    }
}

private actor MockTimingProvider: LyricsTimingProvider {
    private let segments: [LyricsTimingSegment]
    private(set) var callCount = 0

    init(segments: [LyricsTimingSegment]) {
        self.segments = segments
    }

    func fetchOffTopicSegments(videoID: String, videoDuration: TimeInterval?) async throws -> [LyricsTimingSegment] {
        callCount += 1
        return segments
    }
}
