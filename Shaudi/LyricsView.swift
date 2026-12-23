//
//  LyricsView.swift
//  Shaudi
//

import Combine
import SwiftUI
import UIKit

// The lyrics experience inside Now Playing. Nothing here exists until the listener opens lyrics: the panel is mounted
// only while visible, its clock runs only while a synced song is playing in the foreground, and only the line being
// sung is redrawn at animation rate. See docs/lyrics/lyrics-ui.md.

// MARK: - Playhead

/// Follows the song for the lyrics list. It publishes only when something the list shows actually changes (the active
/// line, an instrumental gap, an intro), so a song sitting on one line costs nothing between line changes.
@MainActor
final class LyricsPlayhead: ObservableObject {
    struct Interlude: Equatable {
        let before: Int
        /// 0...1 in twelfths, so the dots fill in steps instead of redrawing every tick.
        let progress: Double
    }

    @Published private(set) var activeLine: Int?
    @Published private(set) var interlude: Interlude?
    @Published private(set) var isInOffTopicSegment = false

    private var timer: Timer?
    private var tick: (() -> Void)?

    /// Re-reads the song position and publishes any change. `time` is raw video time (never trim-shifted progress).
    func refresh(controller: LyricsController, videoTime: TimeInterval?) {
        guard case .loaded(let payload) = controller.state, payload.document.syncKind.isSynced,
              let videoTime, let snapshot = controller.timelineSnapshot(atVideoTime: videoTime)
        else {
            set(nil, nil, false)
            return
        }
        if let index = snapshot.activeLineIndex {
            set(index, nil, snapshot.isInOffTopicSegment)
            return
        }
        if snapshot.isAfterLastLine { set(nil, nil, false); return }
        let lines = payload.document.lines
        let next = lines.firstIndex { ($0.startTime ?? .infinity) > snapshot.lyricTime } ?? lines.count
        guard next < lines.count, let start = lines[next].startTime else { set(nil, nil, snapshot.isInOffTopicSegment); return }
        let previousEnd = next > 0 ? (lines[next - 1].endTime ?? lines[next - 1].startTime ?? 0) : 0
        let span = max(0.1, start - previousEnd)
        let fraction = min(1, max(0, (snapshot.lyricTime - previousEnd) / span))
        set(nil, Interlude(before: next, progress: (fraction * 12).rounded(.down) / 12), snapshot.isInOffTopicSegment)
    }

    private func set(_ line: Int?, _ interlude: Interlude?, _ offTopic: Bool) {
        if activeLine != line { activeLine = line }
        if self.interlude != interlude { self.interlude = interlude }
        if isInOffTopicSegment != offTopic { isInOffTopicSegment = offTopic }
    }

    /// 5 Hz while running; no timer at all otherwise (paused, backgrounded, plain lyrics, or lyrics closed).
    func run(_ running: Bool, every interval: TimeInterval = 0.2, _ tick: @escaping () -> Void) {
        timer?.invalidate()
        timer = nil
        self.tick = tick
        guard running else { return }
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick?() }
        }
        timer.tolerance = interval * 0.25
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    deinit { timer?.invalidate() }
}

// MARK: - Panel

struct LyricsPanel: View {
    /// Not observed: the panel never redraws because playback state or time changed. The parent passes what matters.
    let playback: PlaybackManager
    @ObservedObject var controller: LyricsController
    let videoID: String?
    let isPlaying: Bool
    /// Bumped by the parent when the listener scrubs, so a paused lyric view follows.
    let seekToken: Int
    /// What to look up. Passed in (not read here) so the panel only redraws when it changes.
    let request: LyricsLookupRequest?
    /// Previews and tests pin the song position; playback never sets this.
    var fixedTime: TimeInterval?

    @Environment(\.scenePhase) private var scenePhase
    @State private var showsTiming = false

    var body: some View {
        VStack(spacing: 0) {
            if case .loaded(let payload) = controller.state, payload.document.syncKind.isSynced, payload.document.videoID == videoID {
                HStack { Spacer(); timingButton(payload) }
                    .frame(height: 38)
            }
            content
        }
        .task(id: videoID) {
            guard videoID != nil, let request else { return }
            controller.loadLyrics(for: request)
        }
        .onDisappear {
            // An unfinished lookup is not worth finishing for a closed panel; a finished one stays cached.
            if case .loading = controller.state { controller.cancelActiveLoad() }
        }
        .sheet(isPresented: $showsTiming) {
            if case .loaded(let payload) = controller.state {
                LyricsTimingSheet(controller: controller, payload: payload)
                    .presentationDetents([.height(330)])
                    .presentationDragIndicator(.visible)
                    .presentationBackground(ShaudiTheme.dashboardBackground)
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        let state = controller.state
        if videoID == nil || request == nil {
            LyricsMessageView(
                symbol: "text.quote", title: "Lyrics unavailable", detail: "Shaudi couldn’t identify this track well enough to look up its lyrics.", retry: nil
            )
        } else if state.videoID != nil, state.videoID != videoID {
            // The previous song's state, for the instant before the new lookup starts.
            LyricsSkeleton()
        } else {
            switch state {
            case .idle, .loading:
                LyricsSkeleton()
            case .loaded(let payload):
                if payload.document.syncKind.isSynced {
                    SyncedLyricsView(
                        playback: playback, controller: controller, payload: payload,
                        isPlaying: isPlaying && scenePhase == .active, seekToken: seekToken, fixedTime: fixedTime
                    )
                    .id(payload.document.videoID)
                } else {
                    PlainLyricsView(payload: payload)
                }
            case .instrumental:
                LyricsMessageView(symbol: "waveform", title: "Instrumental", detail: "This one speaks for itself.", retry: nil, isInstrumental: true)
            case .unavailable(_, let reason):
                unavailable(reason)
            }
        }
    }

    @ViewBuilder
    private func unavailable(_ reason: LyricsUnavailableReason) -> some View {
        let retry: (() -> Void)? = request.map { request in { controller.refreshLyrics(for: request) } }
        switch reason {
        case .notFound:
            LyricsMessageView(symbol: "text.quote", title: "Lyrics unavailable", detail: "There are no lyrics for this song yet.", retry: retry)
        case .offline:
            LyricsMessageView(symbol: "wifi.slash", title: "You’re offline", detail: "Connect to the internet to load lyrics.", retry: retry)
        case .rateLimited:
            LyricsMessageView(symbol: "hourglass", title: "Lyrics are busy", detail: "Too many lookups just now. Try again in a moment.", retry: retry)
        case .insufficientMetadata:
            LyricsMessageView(symbol: "text.quote", title: "Lyrics unavailable", detail: "Shaudi couldn’t identify this track well enough to look up its lyrics.", retry: nil)
        case .cancelled:
            LyricsSkeleton()
        }
    }

    private func timingButton(_ payload: LyricsResolvedPayload) -> some View {
        let needsAttention = payload.timing.autoSyncConfidence == .uncertain && !payload.timing.hasUserManualOffset
        return Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            showsTiming = true
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "slider.horizontal.3").font(.system(size: 13, weight: .semibold))
                Text("Sync").font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote).weight(.semibold))
                if needsAttention || payload.timing.hasUserManualOffset {
                    Circle().fill(ShaudiTheme.accent).frame(width: 6, height: 6)
                }
            }
            .foregroundStyle(.white.opacity(0.86))
            .padding(.horizontal, 12).frame(height: 32)
            .background(.white.opacity(0.10), in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.10), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Adjust lyrics timing")
        .accessibilityHint(needsAttention ? "These lyrics may be slightly out of sync" : "")
    }
}

// MARK: - Synced lyrics

private struct SyncedLyricsView: View {
    let playback: PlaybackManager
    @ObservedObject var controller: LyricsController
    let payload: LyricsResolvedPayload
    let isPlaying: Bool
    let seekToken: Int
    let fixedTime: TimeInterval?

    @StateObject private var playhead = LyricsPlayhead()
    @ObservedObject private var appearanceSettings = AppearanceSettings.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isManual = false
    @State private var resumeTask: Task<Void, Never>?

    private var document: LyricsDocument { payload.document }
    private var videoTime: TimeInterval? { fixedTime ?? playback.currentPlaybackTime }
    private static let interludeGap: TimeInterval = 5

    private enum Item: Identifiable {
        case dots(before: Int)
        case line(Int)
        var id: String {
            switch self {
            case .dots(let index): "dots-\(index)"
            case .line(let index): "line-\(index)"
            }
        }
    }

    private var items: [Item] {
        var result: [Item] = []
        var previousEnd: TimeInterval = 0
        for line in document.lines {
            if let start = line.startTime, start - previousEnd >= Self.interludeGap { result.append(.dots(before: line.id)) }
            result.append(.line(line.id))
            previousEnd = line.endTime ?? line.startTime ?? previousEnd
        }
        return result
    }

    private var scrollTarget: String? {
        if let line = playhead.activeLine { return "line-\(line)" }
        if let interlude = playhead.interlude { return "dots-\(interlude.before)" }
        return nil
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    Color.clear.frame(height: 36)
                    if playhead.isInOffTopicSegment, playhead.activeLine == nil {
                        Label("Intro", systemImage: "play.rectangle")
                            .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote).weight(.semibold))
                            .foregroundStyle(.white.opacity(0.5))
                            .padding(.bottom, 8)
                    }
                    ForEach(items) { item in
                        switch item {
                        case .dots(let before):
                            InterludeDots(progress: playhead.interlude?.before == before ? playhead.interlude?.progress : nil,
                                          isPast: (playhead.activeLine ?? -1) >= before)
                                .frame(maxWidth: .infinity, alignment: document.isRTL ? .trailing : .leading)
                                .id(item.id)
                        case .line(let index):
                            row(document.lines[index], index: index)
                                .id(item.id)
                        }
                    }
                    attribution
                    Color.clear.frame(height: 160)
                }
                .padding(.horizontal, 4)
            }
            .scrollIndicators(.hidden)
            .onScrollPhaseChange { _, phase in
                switch phase {
                case .interacting, .decelerating:
                    resumeTask?.cancel()
                    if !isManual { withAnimation(.easeOut(duration: 0.2)) { isManual = true } }
                case .idle:
                    if isManual { scheduleResume(proxy) }
                default:
                    break
                }
            }
            .mask(edgeFade)
            .overlay(alignment: .bottom) { resumePill(proxy) }
            .onChange(of: scrollTarget) { _, target in
                guard !isManual, let target else { return }
                scroll(proxy, to: target)
            }
            .onAppear {
                refresh()
                if let target = scrollTarget { scroll(proxy, to: target, animated: false) }
            }
        }
        .onChange(of: isPlaying, initial: true) { _, _ in configureClock() }
        .onChange(of: seekToken) { _, _ in refresh() }
        .onChange(of: payload.timing.manualOffsetSeconds) { _, _ in refresh() }
        .onDisappear { playhead.run(false) {}; resumeTask?.cancel() }
    }

    // MARK: Rows

    @ViewBuilder
    private func row(_ line: LyricsLine, index: Int) -> some View {
        let active = playhead.activeLine == index
        let distance = playhead.activeLine.map { index - $0 }
        Button {
            guard line.isSynced else { return }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            playback.seek(toLyricLine: line)
            isManual = false
            resumeTask?.cancel()
            // The seek lands a moment later; the clock (or a paused refresh) picks it up.
            Task { try? await Task.sleep(nanoseconds: 180_000_000); refresh() }
        } label: {
            LyricLine(
                line: line, isActive: active, distance: distance, isWordSynced: document.syncKind == .wordSynced,
                accentColor: appearanceSettings.primaryColor,
                playback: playback, controller: controller, isPlaying: isPlaying, seekToken: seekToken, fixedTime: fixedTime
            )
            .frame(maxWidth: .infinity, alignment: line.isRTL ? .trailing : .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(LyricPressStyle())
        .contextMenu {
            if line.isSynced {
                Button {
                    if let time = videoTime {
                        controller.syncLine(line, toVideoTime: time, forVideoID: document.videoID)
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                    }
                } label: { Label("Start this line now", systemImage: "scope") }
            }
        }
        .accessibilityLabel(line.text)
        .accessibilityHint(line.isSynced ? "Plays from this line" : "")
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    @ViewBuilder
    private var attribution: some View {
        let parts = [document.isStudioFallbackForAlternateVersion ? "Studio lyrics" : nil, document.attributionText,
                     payload.timing.source == .sponsorBlock ? "Timing via SponsorBlock" : nil].compactMap { $0 }
        if !parts.isEmpty {
            Text(parts.joined(separator: " · "))
                .font(ShaudiTheme.bodyFont(size: 12, relativeTo: .caption2))
                .foregroundStyle(.white.opacity(0.36))
                .padding(.top, 28)
                .frame(maxWidth: .infinity)
        }
    }

    private var edgeFade: some View {
        LinearGradient(stops: [
            .init(color: .clear, location: 0), .init(color: .black, location: 0.07),
            .init(color: .black, location: 0.9), .init(color: .clear, location: 1)
        ], startPoint: .top, endPoint: .bottom)
    }

    // MARK: Following

    private func refresh() { playhead.refresh(controller: controller, videoTime: videoTime) }

    private func configureClock() {
        refresh()
        playhead.run(isPlaying) { [weak playhead, weak playback, weak controller] in
            guard let playhead, let playback, let controller else { return }
            playhead.refresh(controller: controller, videoTime: playback.currentPlaybackTime)
        }
    }

    private func scroll(_ proxy: ScrollViewProxy, to id: String, animated: Bool = true) {
        let anchor = UnitPoint(x: 0.5, y: 0.3)
        if animated && !reduceMotion {
            withAnimation(.smooth(duration: 0.6)) { proxy.scrollTo(id, anchor: anchor) }
        } else {
            proxy.scrollTo(id, anchor: anchor)
        }
    }

    /// After the listener stops scrolling, following resumes by itself unless they are still looking around.
    private func scheduleResume(_ proxy: ScrollViewProxy) {
        resumeTask?.cancel()
        resumeTask = Task {
            try? await Task.sleep(nanoseconds: 4_500_000_000)
            guard !Task.isCancelled else { return }
            resume(proxy)
        }
    }

    private func resume(_ proxy: ScrollViewProxy) {
        resumeTask?.cancel()
        withAnimation(.easeOut(duration: 0.25)) { isManual = false }
        if let target = scrollTarget { scroll(proxy, to: target) }
    }

    @ViewBuilder
    private func resumePill(_ proxy: ScrollViewProxy) -> some View {
        if isManual, scrollTarget != nil {
            Button {
                UIImpactFeedbackGenerator(style: .soft).impactOccurred()
                resume(proxy)
            } label: {
                Label("Follow along", systemImage: "arrow.down.circle.fill")
                    .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline).weight(.semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 16).frame(height: 38)
                    .background(ShaudiTheme.accent, in: Capsule())
                    .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
            }
            .buttonStyle(.plain)
            .padding(.bottom, 14)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

// MARK: - A line

private struct LyricLine: View {
    let line: LyricsLine
    let isActive: Bool
    let distance: Int?
    let isWordSynced: Bool
    let accentColor: Color
    let playback: PlaybackManager
    let controller: LyricsController
    let isPlaying: Bool
    let seekToken: Int
    let fixedTime: TimeInterval?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let size: CGFloat = 30

    var body: some View {
        Group {
            if isActive, isWordSynced, line.hasWordTimings {
                ActiveWordLine(line: line, accentColor: accentColor, playback: playback, controller: controller, isPlaying: isPlaying, seekToken: seekToken, fixedTime: fixedTime, size: Self.size)
            } else {
                Text(line.text)
                    .font(ShaudiTheme.bodyFont(size: Self.size, relativeTo: .title).weight(.bold))
                    .foregroundStyle(isActive ? accentColor : .white)
                    .multilineTextAlignment(line.isRTL ? .trailing : .leading)
            }
        }
        .environment(\.layoutDirection, line.isRTL ? .rightToLeft : .leftToRight)
        .opacity(opacity)
        .scaleEffect(isActive || reduceMotion ? 1 : 0.93, anchor: line.isRTL ? .trailing : .leading)
        .padding(.vertical, 7)
        .animation(reduceMotion ? nil : .smooth(duration: 0.45), value: isActive)
    }

    private var opacity: Double {
        if isActive { return 1 }
        guard let distance else { return 0.5 }
        switch abs(distance) {
        case 1: return 0.5
        case 2: return 0.4
        default: return 0.3
        }
    }
}

/// The line being sung: each word fills as it is sung. Only this view redraws at animation rate, and only while playing.
private struct ActiveWordLine: View {
    let line: LyricsLine
    let accentColor: Color
    let playback: PlaybackManager
    let controller: LyricsController
    let isPlaying: Bool
    let seekToken: Int
    let fixedTime: TimeInterval?
    let size: CGFloat

    var body: some View {
        // The still copy holds the line's size and the fill is laid over it: animated in place, every frame made SwiftUI
        // lay out the whole lyrics list again.
        words { Text($0.text).font(ShaudiTheme.bodyFont(size: size, relativeTo: .title).weight(.bold)) }
            .hidden()
            .overlay {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isPlaying)) { _ in
                    let lyricTime = (fixedTime ?? playback.currentPlaybackTime).flatMap { controller.timelineSnapshot(atVideoTime: $0)?.lyricTime } ?? 0
                    words { WordFill(text: $0.text, progress: $0.progress(atLyricTime: lyricTime), isRTL: line.isRTL, size: size, accentColor: accentColor) }
                }
                .id(seekToken)
            }
    }

    private func words<Word: View>(@ViewBuilder _ content: @escaping (LyricsWord) -> Word) -> some View {
        WordFlow(isRTL: line.isRTL, spacing: size * 0.27, lineSpacing: 2) {
            ForEach(line.words) { word in
                content(word).layoutValue(key: WordGapKey.self, value: !word.trailingWhitespace.isEmpty)
            }
        }
    }
}

private struct WordFill: View {
    let text: String
    let progress: Double
    let isRTL: Bool
    let size: CGFloat
    let accentColor: Color

    private static let feather = 0.35

    /// The word being sung lifts and glows slightly. Finished and upcoming words rest as plain text: a mask and a glow for
    /// every word of the line would be composited on every frame.
    var body: some View {
        let word = Text(text).font(ShaudiTheme.bodyFont(size: size, relativeTo: .title).weight(.bold))
        if progress <= 0 {
            word.foregroundStyle(.white.opacity(0.42))
        } else if progress >= 1 {
            word.foregroundStyle(accentColor)
        } else {
            word.foregroundStyle(.white.opacity(0.42))
                .overlay {
                    word.foregroundStyle(accentColor)
                        .mask(
                            LinearGradient(
                                stops: stops, startPoint: isRTL ? .trailing : .leading, endPoint: isRTL ? .leading : .trailing
                            )
                        )
                        .shadow(color: accentColor.opacity(0.55), radius: 9)
                }
                .offset(y: -1.5)
        }
    }

    private var stops: [Gradient.Stop] {
        let edge = progress * (1 + Self.feather)
        let start = min(1, max(0, edge - Self.feather))
        let end = min(1, max(start, edge))
        return [.init(color: .white, location: 0), .init(color: .white, location: start), .init(color: .clear, location: end), .init(color: .clear, location: 1)]
    }
}

private struct WordGapKey: LayoutValueKey { static let defaultValue = true }

/// Wraps words like text does, from the leading edge (or the trailing edge for right-to-left lines).
private struct WordFlow: Layout {
    let isRTL: Bool
    let spacing: CGFloat
    let lineSpacing: CGFloat

    private struct Row { var items: [(index: Int, size: CGSize, gap: CGFloat)] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func rows(_ subviews: Subviews, width: CGFloat) -> [Row] {
        var rows: [Row] = [Row()]
        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(.unspecified)
            let gap = subview[WordGapKey.self] ? spacing : 0
            var row = rows[rows.count - 1]
            if !row.items.isEmpty, row.width + size.width > width {
                rows[rows.count - 1] = row
                row = Row()
                rows.append(row)
            }
            row = rows[rows.count - 1]
            row.items.append((index, size, gap))
            row.width += size.width + gap
            row.height = max(row.height, size.height)
            rows[rows.count - 1] = row
        }
        return rows
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let rows = rows(subviews, width: width)
        let height = rows.reduce(0) { $0 + $1.height } + CGFloat(max(0, rows.count - 1)) * lineSpacing
        let used = rows.map { $0.width - ($0.items.last?.gap ?? 0) }.max() ?? 0
        return CGSize(width: proposal.width ?? used, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(subviews, width: bounds.width) {
            var x = isRTL ? bounds.maxX : bounds.minX
            for item in row.items {
                let origin = CGPoint(x: isRTL ? x - item.size.width : x, y: y + (row.height - item.size.height) / 2)
                subviews[item.index].place(at: origin, proposal: ProposedViewSize(item.size))
                x += (isRTL ? -1 : 1) * (item.size.width + item.gap)
            }
            y += row.height + lineSpacing
        }
    }
}

private struct LyricPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.7 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Three dots that fill across an instrumental gap, so the wait is felt rather than mistaken for a stall.
private struct InterludeDots: View {
    let progress: Double?
    let isPast: Bool

    var body: some View {
        HStack(spacing: 9) {
            ForEach(0..<3, id: \.self) { index in
                let fill = progress.map { min(1, max(0, $0 * 3 - Double(index))) } ?? (isPast ? 1 : 0)
                Circle()
                    .fill(.white.opacity(0.22 + 0.7 * fill))
                    .frame(width: 11, height: 11)
                    .scaleEffect(0.82 + 0.18 * fill)
            }
        }
        .padding(.vertical, 12)
        .opacity(progress == nil ? 0.55 : 1)
        .animation(.easeOut(duration: 0.2), value: progress)
        .accessibilityHidden(true)
    }
}

// MARK: - Plain lyrics

private struct PlainLyricsView: View {
    let payload: LyricsResolvedPayload

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                Color.clear.frame(height: 30)
                ForEach(payload.document.lines) { line in
                    if line.text.trimmingCharacters(in: .whitespaces).isEmpty {
                        Color.clear.frame(height: 14)
                    } else {
                        Text(line.text)
                            .font(ShaudiTheme.bodyFont(size: 22, relativeTo: .title3).weight(.semibold))
                            .foregroundStyle(.white.opacity(0.88))
                            .multilineTextAlignment(line.isRTL ? .trailing : .leading)
                            .frame(maxWidth: .infinity, alignment: line.isRTL ? .trailing : .leading)
                            .environment(\.layoutDirection, line.isRTL ? .rightToLeft : .leftToRight)
                    }
                }
                Text(["Not synced", payload.document.isStudioFallbackForAlternateVersion ? "Studio lyrics" : nil, payload.document.attributionText]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(ShaudiTheme.bodyFont(size: 12, relativeTo: .caption2))
                    .foregroundStyle(.white.opacity(0.36))
                    .frame(maxWidth: .infinity)
                    .padding(.top, 24)
                Color.clear.frame(height: 80)
            }
            .padding(.horizontal, 4)
        }
        .scrollIndicators(.hidden)
        .mask(
            LinearGradient(stops: [
                .init(color: .clear, location: 0), .init(color: .black, location: 0.06),
                .init(color: .black, location: 0.92), .init(color: .clear, location: 1)
            ], startPoint: .top, endPoint: .bottom)
        )
    }
}

// MARK: - Empty states

private struct LyricsMessageView: View {
    let symbol: String
    let title: String
    let detail: String
    let retry: (() -> Void)?
    var isInstrumental = false

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: isInstrumental ? 44 : 32, weight: .light))
                .foregroundStyle(ShaudiTheme.accentText.opacity(0.85))
                .symbolEffect(.variableColor.iterative, isActive: false)
            Text(title)
                .font(ShaudiTheme.scriptFont(size: isInstrumental ? 34 : 28, relativeTo: .title))
                .foregroundStyle(ShaudiTheme.accentText)
            Text(detail)
                .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                .foregroundStyle(.white.opacity(0.6))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
            if let retry {
                Button(action: retry) {
                    Label("Try again", systemImage: "arrow.clockwise")
                        .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline).weight(.semibold))
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 16).frame(height: 36)
                        .background(.white.opacity(0.10), in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}

private struct LyricsSkeleton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false
    private let widths: [CGFloat] = [0.82, 0.6, 0.9, 0.7, 0.5, 0.78]

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            ForEach(widths.indices, id: \.self) { index in
                GeometryReader { proxy in
                    Capsule().fill(.white.opacity(dim ? 0.07 : 0.14))
                        .frame(width: proxy.size.width * widths[index], height: 22)
                }
                .frame(height: 22)
            }
        }
        .padding(.horizontal, 6).padding(.top, 36)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { dim = true }
        }
        .accessibilityLabel("Loading lyrics")
    }
}

// MARK: - Timing

struct LyricsTimingSheet: View {
    @ObservedObject var controller: LyricsController
    let payload: LyricsResolvedPayload

    private var offset: TimeInterval { controller.state.payload?.timing.manualOffsetSeconds ?? payload.timing.manualOffsetSeconds }
    private var videoID: String { payload.document.videoID }

    var body: some View {
        VStack(spacing: 18) {
            VStack(spacing: 4) {
                Text("Lyrics timing")
                    .font(ShaudiTheme.scriptFont(size: 28, relativeTo: .title2))
                    .foregroundStyle(ShaudiTheme.accentText)
                Text(summary)
                    .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.7))
                    .contentTransition(.numericText())
                    .animation(.snappy(duration: 0.2), value: offset)
            }
            HStack(spacing: 14) {
                nudge("Later", symbol: "minus", delta: -0.25, hint: "Lyrics show too soon")
                nudge("Earlier", symbol: "plus", delta: 0.25, hint: "Lyrics show too late")
            }
            Text("Long-press a line the moment it is sung to snap the lyrics to it.")
                .font(ShaudiTheme.bodyFont(size: 13, relativeTo: .footnote))
                .foregroundStyle(.white.opacity(0.5))
                .multilineTextAlignment(.center)
            Button("Reset timing") {
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
                controller.resetManualOffset(forVideoID: videoID)
            }
            .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline).weight(.semibold))
            .foregroundStyle(offset == 0 ? .white.opacity(0.3) : ShaudiTheme.accentText)
            .disabled(offset == 0)
        }
        .padding(.horizontal, 24).padding(.top, 26)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .foregroundStyle(.white)
    }

    private var summary: String {
        if abs(offset) < 0.005 { return payload.timing.autoSyncConfidence == .uncertain ? "Automatic · may be slightly off" : "Automatic" }
        return String(format: "%.2f s %@", abs(offset), offset > 0 ? "earlier" : "later")
    }

    private func nudge(_ title: String, symbol: String, delta: TimeInterval, hint: String) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            controller.nudgeManualOffset(by: delta, forVideoID: videoID)
        } label: {
            VStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 22, weight: .bold))
                Text(title).font(ShaudiTheme.bodyFont(size: 16, relativeTo: .body).weight(.semibold))
                Text("0.25 s").font(ShaudiTheme.bodyFont(size: 12, relativeTo: .caption).monospacedDigit()).foregroundStyle(.white.opacity(0.5))
            }
            .frame(maxWidth: .infinity).frame(height: 86)
            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title) by a quarter second")
        .accessibilityHint(hint)
    }
}
