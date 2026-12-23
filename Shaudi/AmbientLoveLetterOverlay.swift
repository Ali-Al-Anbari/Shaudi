import Combine
import SwiftUI

enum LoveLetterPolicy {
    nonisolated static let minimumDelay: TimeInterval = 2.5 * 60
    nonisolated static let maximumDelay: TimeInterval = 6 * 60
    nonisolated static let fadeDuration: TimeInterval = 1
    nonisolated static let visibleDuration: TimeInterval = 5
}

enum LoveLetterScheduler {
    static let messages = [
        "you are my favorite person",
        "life without you would be ass lowkey",
        "if you see this screenshot it and ill send you $10",
        "huge ass on you ngl",
        "you're cool ig",
        "betray me, AND DIE!!!!!",
        "send toe pic please",
        "hey guess what? chicken butt",
        "don't forget to love me",
        "if I ever mess up, just know that no I didn't",
        "you fell for it pussyfart",
        "ok ok i love ya"
    ]

    static func nextMessageIndex(
        count: Int,
        lastIndex: Int?,
        randomIndex: Int
    ) -> Int? {
        guard count > 0 else {
            return nil
        }
        let selected = min(max(0, randomIndex), count - 1)
        guard count > 1, selected == lastIndex else {
            return selected
        }
        return (selected + 1) % count
    }

    static func canSchedule(
        isEnabled: Bool,
        isAppActive: Bool
    ) -> Bool {
        isEnabled && isAppActive && !messages.isEmpty
    }
}

@MainActor
final class AmbientLoveLetterCoordinator: ObservableObject {
    struct Letter: Identifiable {
        let id = UUID()
        let message: String
    }

    @Published private(set) var visibleLetter: Letter?
    private(set) var isPresentationScheduled = false

    private var lastMessageIndex: Int?
    private var pendingTask: Task<Void, Never>?
    private var dismissalTask: Task<Void, Never>?
    private var isEnabled = true
    private var isAppActive = true
    private let delayProvider: () -> TimeInterval
    private let messageIndexProvider: (Int) -> Int
    private let fadeDuration: TimeInterval
    private let visibleDuration: TimeInterval

    init(
        delayProvider: @escaping () -> TimeInterval = {
            Double.random(in: LoveLetterPolicy.minimumDelay...LoveLetterPolicy.maximumDelay)
        },
        messageIndexProvider: @escaping (Int) -> Int = { Int.random(in: 0..<$0) },
        fadeDuration: TimeInterval = LoveLetterPolicy.fadeDuration,
        visibleDuration: TimeInterval = LoveLetterPolicy.visibleDuration
    ) {
        self.delayProvider = delayProvider
        self.messageIndexProvider = messageIndexProvider
        self.fadeDuration = fadeDuration
        self.visibleDuration = visibleDuration
    }

    func update(isEnabled: Bool, isAppActive: Bool) {
        self.isEnabled = isEnabled
        self.isAppActive = isAppActive

        guard LoveLetterScheduler.canSchedule(
            isEnabled: isEnabled,
            isAppActive: isAppActive
        ) else {
            cancelAndHide()
            return
        }

        guard visibleLetter == nil else {
            return
        }
        scheduleNextAppearanceIfNeeded()
    }

    func presentScheduledLetter() {
        guard
            isPresentationScheduled,
            LoveLetterScheduler.canSchedule(
                isEnabled: isEnabled,
                isAppActive: isAppActive
            ),
            let messageIndex = LoveLetterScheduler.nextMessageIndex(
                count: LoveLetterScheduler.messages.count,
                lastIndex: lastMessageIndex,
                randomIndex: messageIndexProvider(LoveLetterScheduler.messages.count)
            )
        else {
            return
        }

        pendingTask?.cancel()
        pendingTask = nil
        isPresentationScheduled = false
        lastMessageIndex = messageIndex

        let message = LoveLetterScheduler.messages[messageIndex]
        withAnimation(.easeInOut(duration: fadeDuration)) {
            visibleLetter = Letter(message: message)
        }

        // Spoken only when VoiceOver has nothing else to say.
        var announcement = AttributedString("Love letter: \(message)")
        announcement.accessibilitySpeechAnnouncementPriority = .low
        AccessibilityNotification.Announcement(announcement).post()

        dismissalTask?.cancel()
        let visibleDuration = self.visibleDuration
        dismissalTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(visibleDuration * 1_000_000_000))
            guard !Task.isCancelled else {
                return
            }
            self?.hideThenScheduleNext()
        }
    }

    private func scheduleNextAppearanceIfNeeded() {
        guard !isPresentationScheduled, pendingTask == nil else {
            return
        }
        isPresentationScheduled = true
        let delay = delayProvider()
        pendingTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
            guard !Task.isCancelled else {
                return
            }
            self?.presentScheduledLetter()
        }
    }

    private func hideThenScheduleNext() {
        withAnimation(.easeInOut(duration: fadeDuration)) {
            visibleLetter = nil
        }
        let fadeDuration = self.fadeDuration
        dismissalTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(fadeDuration * 1_000_000_000))
            guard !Task.isCancelled, let self else {
                return
            }
            self.dismissalTask = nil
            self.scheduleNextAppearanceIfNeeded()
        }
    }

    private func cancelAndHide() {
        pendingTask?.cancel()
        pendingTask = nil
        dismissalTask?.cancel()
        dismissalTask = nil
        isPresentationScheduled = false
        withAnimation(.easeInOut(duration: fadeDuration)) {
            visibleLetter = nil
        }
    }
}

struct AmbientLoveLetterOverlay: View {
    @ObservedObject var coordinator: AmbientLoveLetterCoordinator
    let isEnabled: Bool
    let isAppActive: Bool
    /// Where the heart of the open tab is, across the screen, and how tall the tray is: on the tabs a letter rises out of
    /// that heart and rests above the tray. nil over the player, where it comes down from the top.
    var heart: (position: CGFloat, trayHeight: CGFloat)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: heart == nil ? .top : .bottom) {
            Color.clear
            if let letter = coordinator.visibleLetter {
                LoveLetterCard(message: letter.message)
                    .padding(.top, heart == nil ? 8 : 0)
                    .padding(.bottom, heart.map { $0.trayHeight + 12 } ?? 0)
                    .transition(transition)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear(perform: refresh)
        .onChange(of: isEnabled) { _, _ in refresh() }
        .onChange(of: isAppActive) { _, _ in refresh() }
    }

    private var transition: AnyTransition {
        if reduceMotion { return .opacity }
        guard let heart else { return .move(edge: .top).combined(with: .opacity) }
        return .scale(scale: 0.05, anchor: UnitPoint(x: heart.position, y: 1)).combined(with: .opacity)
    }

    private func refresh() {
        coordinator.update(
            isEnabled: isEnabled,
            isAppActive: isAppActive
        )
    }
}

private struct LoveLetterCard: View {
    let message: String
    @ObservedObject private var appearance = AppearanceSettings.shared

    private let shape = RoundedRectangle(cornerRadius: ShaudiTheme.cardRadius, style: .continuous)

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: "heart.fill")
                .font(.subheadline)
                .foregroundStyle(ShaudiTheme.lavenderText)
            VStack(alignment: .leading, spacing: 1) {
                Text("Love letter")
                    .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote).italic())
                    .foregroundStyle(ShaudiTheme.lavenderText)
                Text(message)
                    .font(ShaudiTheme.scriptFont(size: 27, relativeTo: .title3))
                    .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(maxWidth: 400, alignment: .leading)
        .background(ShaudiTheme.lavender.opacity(0.2), in: shape)
        .background(ShaudiTheme.dashboardCard, in: shape)
        .overlay { shape.strokeBorder(ShaudiTheme.lavenderText.opacity(0.35), lineWidth: 1) }
        .shadow(color: .black.opacity(0.45), radius: 18, y: 6)
        .padding(.horizontal, ShaudiTheme.margin)
        .frame(maxWidth: .infinity)
    }
}
