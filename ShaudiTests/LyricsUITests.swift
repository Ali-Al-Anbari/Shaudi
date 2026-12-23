import Combine
import SwiftUI
import XCTest
@testable import Shaudi

/// Fixtures use original verses written for these tests.
private struct FixtureLyricsProvider: LyricsProvider {
    enum Kind { case wordSynced, lineSynced, rtlLineSynced, rtlWordSynced, rtlPlain, plain, instrumental, notFound }
    let kind: Kind
    var id: LyricsProviderID { .lrclib }

    func fetchLyrics(for context: LyricsProviderContext) async throws -> LyricsProviderResult {
        func document(_ sync: LyricsSyncKind, _ lines: [LyricsLine], rtl: Bool = false, language: String = "en") -> LyricsDocument {
            LyricsDocument(
                videoID: context.request.videoID, canonicalKey: context.request.canonicalKey, provider: id, syncKind: sync, lines: lines,
                matchedArtist: context.cleaned.artist, matchedTitle: context.cleaned.title, matchedAlbum: nil, lyricsDuration: 200,
                languageCode: language, isRTL: rtl, isNativeVideoTimeline: false, isStudioFallbackForAlternateVersion: false,
                lrcOffsetSeconds: 0, fetchedAt: .now, attributionText: "Lyrics via LRCLIB"
            )
        }
        switch kind {
        case .notFound: return .notFound
        case .instrumental: return .instrumental(document(.instrumental, []))
        case .plain:
            return .matched(document(.plain, Self.english.enumerated().map { LyricsLine(id: $0.offset, text: $0.element) }))
        case .lineSynced:
            return .matched(document(.lineSynced, Self.english.enumerated().map {
                LyricsLine(id: $0.offset, text: $0.element, startTime: 12 + Double($0.offset) * 4, endTime: 15.5 + Double($0.offset) * 4)
            }))
        case .rtlLineSynced:
            return .matched(document(.lineSynced, Self.arabic.enumerated().map {
                LyricsLine(id: $0.offset, text: $0.element, startTime: 10 + Double($0.offset) * 5, endTime: 14 + Double($0.offset) * 5, isRTL: true)
            }, rtl: true, language: "ar"))
        case .rtlPlain:
            return .matched(document(.plain, Self.arabic.enumerated().map { LyricsLine(id: $0.offset, text: $0.element, isRTL: true) }, rtl: true, language: "ar"))
        case .rtlWordSynced:
            return .matched(document(.wordSynced, Self.arabic.enumerated().map { index, text in
                let start = 10 + Double(index) * 5
                let parts = text.split(separator: " ").map(String.init)
                let step = 4 / Double(parts.count)
                return LyricsLine(id: index, text: text, startTime: start, endTime: start + 4, words: parts.enumerated().map { offset, part in
                    LyricsWord(id: offset, text: part, trailingWhitespace: offset == parts.count - 1 ? "" : " ",
                               startTime: start + Double(offset) * step, endTime: start + Double(offset + 1) * step)
                }, isRTL: true)
            }, rtl: true, language: "ar"))
        case .wordSynced:
            var lines: [LyricsLine] = []
            var wordID = 0
            for (index, text) in Self.english.enumerated() {
                let start = 12 + Double(index) * 5
                let parts = text.split(separator: " ").map(String.init)
                let step = 3.8 / Double(parts.count)
                let words = parts.enumerated().map { offset, part -> LyricsWord in
                    wordID += 1
                    return LyricsWord(id: offset, text: part, trailingWhitespace: offset == parts.count - 1 ? "" : " ",
                                      startTime: start + Double(offset) * step, endTime: start + Double(offset + 1) * step)
                }
                lines.append(LyricsLine(id: index, text: text, startTime: start, endTime: start + 3.8, words: words))
            }
            // A long instrumental gap before the last line.
            let last = lines.removeLast()
            lines.append(LyricsLine(id: last.id, text: last.text, startTime: 60, endTime: 64, words: last.words.enumerated().map {
                LyricsWord(id: $0.offset, text: $0.element.text, trailingWhitespace: $0.element.trailingWhitespace,
                           startTime: 60 + Double($0.offset), endTime: 61 + Double($0.offset))
            }))
            return .matched(document(.wordSynced, lines))
        }
    }

    static let english = [
        "Streetlights hum a quiet tune", "Every window learns your name", "I follow the glow of the harbour moon",
        "Where the tide forgets the shame", "Hold the morning in your hands", "We were never meant to wait"
    ]
    static let arabic = ["ليلٌ طويل وقمرٌ بعيد", "أمشي وحدي بين الأضواء", "والقلب يسأل متى اللقاء يا قمر الليالي الطويلة", "وأنا أغني للمساء"]
}

private struct NoTiming: LyricsTimingProvider {
    func fetchOffTopicSegments(videoID: String, videoDuration: TimeInterval?) async throws -> [LyricsTimingSegment] { [] }
}

@MainActor
final class LyricsUITests: XCTestCase {
    private func controller(_ kind: FixtureLyricsProvider.Kind) -> LyricsController {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lyrics-ui-\(UUID().uuidString)")
        let resolver = LyricsResolver(
            providers: [FixtureLyricsProvider(kind: kind)], timingProvider: NoTiming(), cacheRootURL: dir,
            isAudioCritical: { false }, allowsOptionalNetwork: { true }, allowsYouTubeFallback: { false },
            cachedArtworkMatchLookup: { _ in nil }, captionTracksLookup: { _ in [] }
        )
        return LyricsController(resolver: resolver)
    }

    private let request = LyricsLookupRequest(videoID: "fixture0001", title: "Harbour Moon", artist: "Fixture Artist", duration: 200)

    private func loaded(_ kind: FixtureLyricsProvider.Kind) async throws -> LyricsController {
        let controller = controller(kind)
        controller.loadLyrics(for: request)
        for _ in 0..<50 {
            if case .loading = controller.state { try await Task.sleep(nanoseconds: 50_000_000) } else if case .idle = controller.state { try await Task.sleep(nanoseconds: 50_000_000) } else { break }
        }
        return controller
    }

    func testPlayheadPublishesOnlyWhenTheLineChanges() async throws {
        let controller = try await loaded(.lineSynced)
        let playhead = LyricsPlayhead()
        var publishes = 0
        let cancellable = playhead.objectWillChange.sink { publishes += 1 }
        defer { cancellable.cancel() }

        playhead.refresh(controller: controller, videoTime: 5)
        XCTAssertNil(playhead.activeLine, "before the first line")
        XCTAssertEqual(playhead.interlude?.before, 0, "the opening gap shows dots")
        let afterFirst = publishes

        playhead.refresh(controller: controller, videoTime: 13)
        XCTAssertEqual(playhead.activeLine, 0)
        XCTAssertNil(playhead.interlude)
        let enteredLine = publishes
        XCTAssertGreaterThan(enteredLine, afterFirst)

        for time in stride(from: 13.0, through: 14.9, by: 0.2) { playhead.refresh(controller: controller, videoTime: time) }
        XCTAssertEqual(publishes, enteredLine, "ticking inside a line publishes nothing")

        playhead.refresh(controller: controller, videoTime: 17)
        XCTAssertEqual(playhead.activeLine, 1)
        playhead.refresh(controller: controller, videoTime: 1_000)
        XCTAssertNil(playhead.activeLine)
        XCTAssertNil(playhead.interlude, "nothing follows the last line")
    }

    func testInterludeProgressIsQuantizedAndPointsAtTheNextLine() async throws {
        let controller = try await loaded(.wordSynced)
        let playhead = LyricsPlayhead()
        playhead.refresh(controller: controller, videoTime: 40)   // between line 4 (ends 36.8) and the line at 60
        XCTAssertNil(playhead.activeLine)
        XCTAssertEqual(playhead.interlude?.before, 5)
        let progress = try XCTUnwrap(playhead.interlude?.progress)
        XCTAssertEqual(progress * 12, (progress * 12).rounded(), accuracy: 1e-9, "twelfths, so the dots do not redraw every tick")
        XCTAssertGreaterThan(progress, 0.05)
        playhead.refresh(controller: controller, videoTime: 61)
        XCTAssertEqual(playhead.activeLine, 5)
    }

    func testPlainInstrumentalAndMissingLyricsHaveNoPlayhead() async throws {
        let plain = try await loaded(.plain)
        let playhead = LyricsPlayhead()
        playhead.refresh(controller: plain, videoTime: 30)
        XCTAssertNil(playhead.activeLine)
        XCTAssertNil(playhead.interlude)
        if case .loaded(let payload) = plain.state { XCTAssertFalse(payload.document.syncKind.isSynced) } else { XCTFail("plain lyrics should load") }
        if case .instrumental = try await loaded(.instrumental).state {} else { XCTFail("instrumental") }
        if case .unavailable(_, .notFound) = try await loaded(.notFound).state {} else { XCTFail("not found") }
    }

    func testClockStopsWhenNotRunning() {
        let playhead = LyricsPlayhead()
        var ticks = 0
        playhead.run(true, every: 0.05) { ticks += 1 }
        let running = expectation(description: "ticks while running")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { running.fulfill() }
        wait(for: [running], timeout: 2)
        XCTAssertGreaterThan(ticks, 2)
        playhead.run(false) {}
        let stopped = ticks
        let idle = expectation(description: "no ticks when stopped")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { idle.fulfill() }
        wait(for: [idle], timeout: 2)
        XCTAssertEqual(ticks, stopped, "paused or closed lyrics run no timer at all")
    }

    // MARK: Visual (opt-in)

    private func attach(_ data: Data, _ name: String) {
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func screen(_ kind: FixtureLyricsProvider.Kind, time: TimeInterval?, playing: Bool = false) async throws -> Data {
        let controller = try await loaded(kind)
        let view = ZStack {
            ZStack {
                ShaudiTheme.dashboardBackground
                LinearGradient(colors: [ShaudiTheme.lavender.opacity(0.20), ShaudiTheme.dashboardBackground, ShaudiTheme.accent.opacity(0.12)], startPoint: .topLeading, endPoint: .bottomTrailing)
            }.overlay(.black.opacity(0.22)).ignoresSafeArea()
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    RoundedRectangle(cornerRadius: 12).fill(ShaudiTheme.accent.opacity(0.35)).frame(width: 52, height: 52)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Harbour Moon").font(.custom("Snell Roundhand", size: 22)).foregroundStyle(AppearanceSettings.shared.primaryColor)
                        Text("Fixture Artist").font(.custom("Times New Roman", size: 15)).foregroundStyle(.white.opacity(0.68))
                    }
                    Spacer()
                }.frame(height: 56).padding(.top, 70)
                LyricsPanel(playback: PlaybackManager(), controller: controller, videoID: request.videoID, isPlaying: playing, seekToken: 0, request: request, fixedTime: time)
                    .padding(.vertical, 6)
                Capsule().fill(.white.opacity(0.2)).frame(height: 4).padding(.vertical, 10)
                HStack(spacing: 18) {
                    ForEach(["shuffle", "backward.fill", "pause.fill", "forward.fill", "repeat"], id: \.self) { Image(systemName: $0).font(.system(size: 20, weight: .semibold)).frame(width: 46, height: 46).background(.white.opacity(0.08), in: Circle()) }
                }.foregroundStyle(.white).padding(.bottom, 40)
            }.padding(.horizontal, 24)
        }
        .tint(AppearanceSettings.shared.primaryColor)
        return try await ScreenSnapshot.render(view, size: CGSize(width: 430, height: 900), settle: 1.5)
    }

    func testSnapshotsOfEveryLyricsState() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHAUDI_SNAPSHOT"] == "1", "Opt-in; set SHAUDI_SNAPSHOT=1")
        attach(try await screen(.wordSynced, time: 24.4), "lyrics-word-synced-mid-line")
        attach(try await screen(.wordSynced, time: 45), "lyrics-instrumental-gap-dots")
        attach(try await screen(.lineSynced, time: 22), "lyrics-line-synced")
        attach(try await screen(.rtlLineSynced, time: 22), "lyrics-arabic-rtl")
        attach(try await screen(.rtlWordSynced, time: 23.75), "lyrics-arabic-word-synced")
        attach(try await screen(.rtlPlain, time: nil), "lyrics-arabic-plain")
        attach(try await screen(.plain, time: nil), "lyrics-plain")
        attach(try await screen(.instrumental, time: nil), "lyrics-instrumental-track")
        attach(try await screen(.notFound, time: nil), "lyrics-unavailable")
    }

    func testSnapshotOfNowPlayingWithLyricsClosed() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHAUDI_SNAPSHOT"] == "1", "Opt-in; set SHAUDI_SNAPSHOT=1")
        let view = NowPlayingView(playbackManager: PlaybackManager()).environmentObject(AppearanceSettings.shared)
        attach(try await ScreenSnapshot.render(view, size: CGSize(width: 430, height: 900), settle: 1.5), "now-playing-lyrics-closed")
    }
}
