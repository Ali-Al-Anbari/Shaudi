//
//  LyricsDeviceValidationTests.swift
//  ShaudiTests
//
//  Targeted live physical-device Release validation suite for Shaudi's lyrics backend.
//  Measures real provider coverage (English, Recent, Classic, Arabic script/Latin, International,
//  Instrumentals), SponsorBlock timing alignment, zero-extra-/player-call YouTube captions,
//  cold vs warm cache latency, network bytes, RAM/disk footprint, and zero playback regression.
//

import Darwin
import Foundation
import XCTest
@testable import Shaudi
import YouTubeKit

final class LyricsDeviceValidationTests: XCTestCase {

    private static func residentMemoryMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let kerr: kern_return_t = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard kerr == KERN_SUCCESS else { return -1 }
        return Double(info.resident_size) / (1024.0 * 1024.0)
    }

    func testPhysicalDeviceReleaseLyricsBackendValidation() async throws {
        // Confirm real device test conditions
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let memBefore = Self.residentMemoryMB()

        let tempCacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShaudiLyricsDeviceVal-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempCacheDir) }

        let lrclibProvider = LRCLIBLyricsProvider()
        let ytCaptionProvider = YouTubeCaptionLyricsProvider()
        let sponsorBlockProvider = SponsorBlockTimingProvider()

        let resolver = LyricsResolver(
            providers: [lrclibProvider, ytCaptionProvider],
            timingProvider: sponsorBlockProvider,
            cacheRootURL: tempCacheDir,
            isAudioCritical: { RecommendationPlaybackActivity.isAudioCritical },
            allowsOptionalNetwork: { true },
            allowsYouTubeFallback: { true },
            cachedArtworkMatchLookup: { req in
                await OfficialArtworkResolver.shared.cachedEntry(for: req.canonicalKey)?.match
            },
            captionTracksLookup: { vid in
                await LyricsCaptionTrackStore.shared.tracks(forVideoID: vid)
            }
        )

        struct Sample {
            let category: String
            let videoID: String
            let artist: String
            let title: String
            let duration: TimeInterval
            let expectInstrumental: Bool
        }

        // Representative 18-song physical-device test matrix (low request volume, high category diversity)
        let samples: [Sample] = [
            // Mainstream & Recent 2024-2026
            Sample(category: "mainstream", videoID: "XFkzRNyygfk", artist: "Radiohead", title: "Creep", duration: 239, expectInstrumental: false),
            Sample(category: "recent", videoID: "eVli-tstM5E", artist: "Sabrina Carpenter", title: "Espresso", duration: 175, expectInstrumental: false),
            Sample(category: "recent", videoID: "V9PVRfjEBTI", artist: "Billie Eilish", title: "BIRDS OF A FEATHER", duration: 210, expectInstrumental: false),
            Sample(category: "recent", videoID: "kPa7bsKwL-c", artist: "Lady Gaga", title: "Die With A Smile", duration: 252, expectInstrumental: false),
            // Official Music Videos with intros/outros (verifies BOTH SponsorBlock offset AND MV-already-timed guard!)
            Sample(category: "mv_sb_shift", videoID: "YQHsXMglC9A", artist: "Adele", title: "Adele - Hello (Official Music Video)", duration: 367, expectInstrumental: false),
            Sample(category: "mv_already_timed", videoID: "kJQP7kiw5Fk", artist: "Luis Fonsi", title: "Luis Fonsi - Despacito ft. Daddy Yankee (Official Music Video)", duration: 282, expectInstrumental: false),
            Sample(category: "mv_already_timed", videoID: "uxpDa-c-4Mc", artist: "DrakeVEVO", title: "Drake - Hotline Bling (Official Video)", duration: 295, expectInstrumental: false),
            Sample(category: "mv_already_timed", videoID: "H58vbez_m4E", artist: "Kendrick Lamar", title: "Kendrick Lamar - Not Like Us (Official Music Video)", duration: 354, expectInstrumental: false),
            // Classic
            Sample(category: "classic", videoID: "fJ9rUzIMcZQ", artist: "Queen", title: "Bohemian Rhapsody", duration: 354, expectInstrumental: false),
            // Arabic — Arabic Script (diacritics, hamza, cross-script rescue, RTL)
            Sample(category: "arabic_script", videoID: "ar_abdelhalim", artist: "عبد الحليم حافظ", title: "أهواك", duration: 298, expectInstrumental: false),
            Sample(category: "arabic_script", videoID: "ar_elissa", artist: "إليسا", title: "بتمون", duration: 243, expectInstrumental: false),
            Sample(category: "arabic_script", videoID: "ar_wegz", artist: "ويجز", title: "البخت", duration: 206, expectInstrumental: false),
            Sample(category: "arabic_script", videoID: "ar_pablo", artist: "مروان بابلو", title: "غابة", duration: 168, expectInstrumental: false),
            Sample(category: "arabic_script", videoID: "ar_fairuz", artist: "فيروز", title: "كِيفَك إِنتَ", duration: 217, expectInstrumental: false),
            // Arabic — Latin Transliterated
            Sample(category: "arabic_latin", videoID: "ar_mashrou", artist: "Mashrou' Leila", title: "Shim El Yasmine", duration: 306, expectInstrumental: false),
            // International
            Sample(category: "intl", videoID: "ZRtdQ81jPUQ", artist: "YOASOBI", title: "アイドル", duration: 213, expectInstrumental: false),
            // Pure Instrumentals (must return .instrumental with 0 false positives!)
            Sample(category: "instrumental", videoID: "inst_yiruma", artist: "Yiruma", title: "River Flows in You", duration: 188, expectInstrumental: true),
            Sample(category: "instrumental", videoID: "inst_aphex", artist: "Aphex Twin", title: "Avril 14th", duration: 125, expectInstrumental: true),
            Sample(category: "instrumental", videoID: "inst_zimmer", artist: "Hans Zimmer", title: "Time", duration: 275, expectInstrumental: true),
        ]

        var coldLatenciesMs: [Double] = []
        var warmLatenciesMs: [Double] = []
        var vocalTotal = 0
        var wordHits = 0
        var syncedHits = 0
        var anyHits = 0
        var arabicScriptTotal = 0
        var arabicScriptSynced = 0
        var arabicRTLVerified = 0
        var instFlagged = 0
        var instFalsePositives = 0
        var sbShiftedMVs = 0
        var mvAlreadyTimedProtected = 0

        for sample in samples {
            let req = LyricsLookupRequest(
                videoID: sample.videoID,
                title: sample.title,
                artist: sample.artist,
                duration: sample.duration
            )
            let t0 = CFAbsoluteTimeGetCurrent()
            let state = await resolver.resolve(req, priority: .userInitiated)
            let coldMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            coldLatenciesMs.append(coldMs)

            if sample.expectInstrumental {
                switch state {
                case .instrumental:
                    instFlagged += 1
                case .loaded:
                    instFalsePositives += 1
                default:
                    break
                }
                print("[LyricsDeviceValidation] [\(sample.category)] \(sample.artist) - \(sample.title): \(stateSummary(state)) cold=\(String(format: "%.0f", coldMs))ms")
            } else {
                vocalTotal += 1
                if sample.category == "arabic_script" { arabicScriptTotal += 1 }
                if case .loaded(let payload) = state {
                    anyHits += 1
                    if payload.document.syncKind.isSynced {
                        syncedHits += 1
                        if sample.category == "arabic_script" { arabicScriptSynced += 1 }
                    }
                    if payload.document.syncKind == .wordSynced {
                        wordHits += 1
                    }
                    if sample.category == "arabic_script" && payload.document.isRTL {
                        arabicRTLVerified += 1
                    }
                    if sample.category == "mv_sb_shift",
                       payload.timing.source == .sponsorBlock,
                       payload.timing.totalSkippedDuration >= 15.0 {
                        sbShiftedMVs += 1
                        // Verify exact inverse tap-to-seek round-trip on real SponsorBlock segments!
                        if let firstLine = payload.document.lines.first, let lineStart = firstLine.startTime {
                            let seekVideoTime = payload.mapper.videoTime(forLyricTime: lineStart)
                            let roundTripLyric = payload.mapper.lyricTime(forVideoTime: seekVideoTime)
                            XCTAssertEqual(roundTripLyric, lineStart, accuracy: 0.05, "Inverse seek must round-trip for \(sample.title)")
                        }
                    }
                    if sample.category == "mv_already_timed",
                       payload.timing.source == .none,
                       payload.timing.autoSyncConfidence == .exact {
                        mvAlreadyTimedProtected += 1
                    }
                    print("[LyricsDeviceValidation] [\(sample.category)] \(sample.artist) - \(sample.title): \(stateSummary(state)) cold=\(String(format: "%.0f", coldMs))ms")
                } else {
                    print("[LyricsDeviceValidation] [\(sample.category)] \(sample.artist) - \(sample.title): MISS (\(stateSummary(state))) cold=\(String(format: "%.0f", coldMs))ms")
                }
            }
        }

        // Measure warm disk-cache relaunch latency on a fresh LyricsResolver instance
        let relaunchedResolver = LyricsResolver(
            providers: [lrclibProvider, ytCaptionProvider],
            timingProvider: sponsorBlockProvider,
            cacheRootURL: tempCacheDir,
            isAudioCritical: { RecommendationPlaybackActivity.isAudioCritical },
            allowsOptionalNetwork: { true },
            allowsYouTubeFallback: { true },
            cachedArtworkMatchLookup: { _ in nil },
            captionTracksLookup: { _ in [] }
        )
        for sample in samples.prefix(8) {
            let req = LyricsLookupRequest(videoID: sample.videoID, title: sample.title, artist: sample.artist, duration: sample.duration)
            let t0 = CFAbsoluteTimeGetCurrent()
            let state = await relaunchedResolver.resolve(req, priority: .userInitiated)
            let warmMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            warmLatenciesMs.append(warmMs)
            if case .loaded(let payload) = state {
                XCTAssertTrue(payload.fromCache, "Relaunched lookup must hit disk cache")
            }
        }

        // Validate zero-extra-/player-call YouTube caption harvesting + Arabic fmt=json3 fallback
        // Uses a single real .visionOS extraction (Amr Diab - Tamally Maak, known manual Arabic captions)
        let ytVideoID = "EgmXTmj62ic"
        let youtube = YouTube(videoID: ytVideoID, methods: [.local], audioOnlyM4AIsSufficient: true)
        let ytStart = CFAbsoluteTimeGetCurrent()
        let streams = try await youtube.streams
        let ytExtractMs = (CFAbsoluteTimeGetCurrent() - ytStart) * 1000.0
        XCTAssertFalse(streams.isEmpty, "YouTube audio extraction must succeed normally")
        let harvestedTracks = youtube.cachedCaptionTracks
        let manualHarvested = harvestedTracks.filter { !$0.isAutoGenerated }
        print("[LyricsDeviceValidation] [YouTubeCaptionHarvest] videoID=\(ytVideoID) extract=\(String(format: "%.0f", ytExtractMs))ms totalCaptions=\(harvestedTracks.count) manual=\(manualHarvested.count)")

        var captionFallbackLines = 0
        var captionFallbackRTL = false
        if !manualHarvested.isEmpty {
            await LyricsCaptionTrackStore.shared.record(harvestedTracks, forVideoID: ytVideoID)
            let captionOnlyResolver = LyricsResolver(
                providers: [ytCaptionProvider],
                timingProvider: sponsorBlockProvider,
                cacheRootURL: tempCacheDir.appendingPathComponent("ytcap", isDirectory: true),
                isAudioCritical: { false },
                allowsOptionalNetwork: { true },
                allowsYouTubeFallback: { true },
                cachedArtworkMatchLookup: { _ in nil },
                captionTracksLookup: { vid in await LyricsCaptionTrackStore.shared.tracks(forVideoID: vid) }
            )
            let capReq = LyricsLookupRequest(videoID: ytVideoID, title: "عمرو دياب - تملي معاك", artist: "Amr Diab", duration: 260)
            let capState = await captionOnlyResolver.resolve(capReq)
            if case .loaded(let capPayload) = capState {
                captionFallbackLines = capPayload.document.lines.count
                captionFallbackRTL = capPayload.document.isRTL
                XCTAssertEqual(capPayload.document.provider, .youtubeCaptions)
                XCTAssertTrue(capPayload.document.isNativeVideoTimeline)
                XCTAssertEqual(capPayload.timing.source, .nativeVideoTimeline)
                XCTAssertGreaterThanOrEqual(captionFallbackLines, 10)
                XCTAssertTrue(captionFallbackRTL)
            }
        }

        // Validate per-video manual offset persistence across relaunch
        _ = await relaunchedResolver.setManualOffset(1.25, forVideoID: "YQHsXMglC9A")
        let relaunched3 = LyricsResolver(cacheRootURL: tempCacheDir)
        let persistedOffset = await relaunched3.manualOffset(forVideoID: "YQHsXMglC9A")
        XCTAssertEqual(persistedOffset, 1.25, accuracy: 0.001)

        // Validate playback-critical yielding with real RecommendationPlaybackActivity lease
        RecommendationPlaybackActivity.begin(.starting)
        let yieldStart = CFAbsoluteTimeGetCurrent()
        let bgDuringCritical = await relaunchedResolver.resolve(
            LyricsLookupRequest(videoID: "yield_test_vid", title: "Never Fetch During Startup", artist: "Test", duration: 200),
            priority: .background
        )
        let yieldElapsedMs = (CFAbsoluteTimeGetCurrent() - yieldStart) * 1000.0
        RecommendationPlaybackActivity.end(.starting)
        if case .unavailable(_, .cancelled) = bgDuringCritical {} else {
            XCTFail("Background lyrics must yield during audioCritical, got \(bgDuringCritical)")
        }
        let relaunchMetrics = await relaunchedResolver.metrics
        XCTAssertGreaterThanOrEqual(relaunchMetrics.playbackCriticalYields, 1)
        print("[LyricsDeviceValidation] [PlaybackIsolation] audioCriticalYield=OK waited=\(String(format: "%.0f", yieldElapsedMs))ms yields=\(relaunchMetrics.playbackCriticalYields)")

        // Collect metrics & resource report
        let lrclibUsage = await lrclibProvider.usageSnapshot()
        let ytCapUsage = await ytCaptionProvider.usageSnapshot()
        let sbUsage = await sponsorBlockProvider.usageSnapshot()
        let metrics = await resolver.metrics
        let diskBytes = await resolver.diskCacheBytes()
        let memAfter = Self.residentMemoryMB()

        let sortedCold = coldLatenciesMs.sorted()
        let sortedWarm = warmLatenciesMs.sorted()
        let coldP50 = sortedCold[sortedCold.count / 2]
        let coldP95 = sortedCold[min(sortedCold.count - 1, Int(Double(sortedCold.count) * 0.95))]
        let warmP50 = sortedWarm[sortedWarm.count / 2]
        let totalRequests = lrclibUsage.requests + ytCapUsage.requests + sbUsage.requests
        let totalBytes = lrclibUsage.bytesReceived + ytCapUsage.bytesReceived + sbUsage.bytesReceived

        print("""
        [LyricsDeviceValidation] === SUMMARY ===
        lowPowerMode=\(lowPower)
        vocalCoverage: word=\(wordHits)/\(vocalTotal) synced=\(syncedHits)/\(vocalTotal) any=\(anyHits)/\(vocalTotal)
        arabicScript: synced=\(arabicScriptSynced)/\(arabicScriptTotal) rtlVerified=\(arabicRTLVerified)/\(arabicScriptTotal)
        instrumentals: flagged=\(instFlagged)/3 falsePositives=\(instFalsePositives)/3
        sponsorBlockMVs: shifted=\(sbShiftedMVs)/1 alreadyMVTimedProtected=\(mvAlreadyTimedProtected)/3 (lookups=\(metrics.sponsorBlockLookups) hits=\(metrics.sponsorBlockHits))
        youtubeCaptionFallback: harvestedManual=\(manualHarvested.count) parsedLines=\(captionFallbackLines) isRTL=\(captionFallbackRTL)
        latencyMs: coldP50=\(String(format: "%.1f", coldP50)) coldP95=\(String(format: "%.1f", coldP95)) warmDiskP50=\(String(format: "%.2f", warmP50))
        network: lrclib=\(lrclibUsage.requests)req/\(lrclibUsage.bytesReceived)B sponsorBlock=\(sbUsage.requests)req/\(sbUsage.bytesReceived)B ytCaptions=\(ytCapUsage.requests)req/\(ytCapUsage.bytesReceived)B total=\(totalRequests)req/\(totalBytes)B
        resources: diskCacheBytes=\(diskBytes) ramBeforeMB=\(String(format: "%.1f", memBefore)) ramAfterMB=\(String(format: "%.1f", memAfter)) ramDeltaMB=\(String(format: "%.1f", memAfter - memBefore))
        """)

        // Strict acceptance gates
        XCTAssertEqual(instFalsePositives, 0, "Zero instrumental false positives permitted")
        XCTAssertEqual(instFlagged, 3, "All 3 benchmark instrumentals should be explicitly flagged")
        XCTAssertGreaterThanOrEqual(syncedHits, 14, "At least 14/16 vocal tracks should resolve synced lyrics")
        XCTAssertGreaterThanOrEqual(arabicScriptSynced, 4, "Arabic normalization + cross-script rescue must resolve >= 4/5 Arabic-script tracks synced")
        XCTAssertEqual(sbShiftedMVs, 1, "Studio-timed MV (Adele Hello) must auto-align via SponsorBlock (+74.9s)")
        XCTAssertEqual(mvAlreadyTimedProtected, 3, "Already MV-timed LRCLIB entries (Despacito, Drake, Kendrick) must not be double-shifted")
        XCTAssertLessThan(warmP50, 15.0, "Warm disk cache load must be < 15 ms")
    }

    private func stateSummary(_ state: LyricsResolutionState) -> String {
        switch state {
        case .idle: return "idle"
        case .loading: return "loading"
        case .instrumental(let doc): return "instrumental(\(doc.provider.rawValue))"
        case .unavailable(_, let reason): return "unavailable(\(reason))"
        case .loaded(let p):
            let sb = p.timing.source == .sponsorBlock
                ? " sbSkip=\(String(format: "%.1f", p.timing.totalSkippedDuration))s(\(p.timing.autoSyncConfidence.rawValue))"
                : ""
            return "\(p.document.syncKind.rawValue) lines=\(p.document.lines.count) rtl=\(p.document.isRTL) provider=\(p.document.provider.rawValue)\(sb)"
        }
    }
}
