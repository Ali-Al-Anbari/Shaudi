//
//  RadioControls.swift
//  Shaudi
//

import SwiftUI

// The controls for a station or for the Radio defaults: the dial, and folded under it every number the dial turns at once.
// The same view serves both, so they can never drift apart.

/// What the device can do right now, so a control can say so quietly instead of silently doing nothing.
struct RadioAvailability: Equatable, Sendable {
    var artistModel = true
    var songGraph = true
    var acoustic = true
    /// False while "Learn my taste" is off and nothing was learned before.
    var taste = true

    static func current() async -> RadioAvailability {
        async let artist = RecommendationBundleManager.shared.activeBundle() != nil
        async let graph = RecommendationGraphManager.shared.installedManifest() != nil
        let breaker = await AcousticFeatureService.shared.isBreakerOpen
        let learned = await RecommendationTasteStore.shared.artistCount
        return RadioAvailability(
            artistModel: await artist, songGraph: await graph, acoustic: !breaker,
            taste: learned > 0 || RecommendationHybridMode.current == .hybrid
        )
    }
}

private enum RadioWords {
    static func closeness(_ v: Double) -> String { pick(v, ["Wanders freely", "Loosely tied", "In between", "Close", "Very close"]) }
    static func taste(_ v: Double) -> String { pick(v, ["Song first", "Mostly the song", "Even", "Leans on you", "All you"]) }
    static func discovery(_ v: Double) -> String { pick(v, ["Familiar names", "Mostly known", "A mix", "Newer names", "Deep cuts"]) }
    static func variety(_ v: Double) -> String { pick(v, ["Tight", "Cohesive", "Varied", "Wide", "Always fresh"]) }
    static func seedArtists(_ v: Double) -> String {
        let words = v < 0.005 ? "never" : v >= 0.995 ? "only them"
            : pick(v, ["other artists", "mostly others", "balanced", "more of them", "mostly them"])
        return "\(Int((v * 100).rounded()))%, \(words)"
    }
    static func influence(_ v: Double) -> String { v < 0.03 ? "Off" : pick(v, ["Light", "Light", "Standard", "Strong", "Maximum"]) }
    private static func pick(_ v: Double, _ words: [String]) -> String { words[min(words.count - 1, Int(max(0, min(v, 0.999)) * Double(words.count)))] }
}

struct RadioTuningControls: View {
    @Binding var tuning: RadioTuning
    var availability = RadioAvailability()
    /// Shown under Seed artists, e.g. when a 100% station has played everything its artists offer.
    var seedArtistNote: String?
    /// See `RadioDial`.
    var isLit = true
    var starts = 0

    /// What the controls show. The station hears of a change a quarter of a second after the last one, so turning the dial
    /// does not save the stations and redraw every page with each step.
    @State private var draft: RadioTuning
    @State private var showsFineTuning: Bool
    @State private var showsAdvanced: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(tuning: Binding<RadioTuning>, availability: RadioAvailability = RadioAvailability(), seedArtistNote: String? = nil,
         isLit: Bool = true, starts: Int = 0, startsExpanded: Bool = false) {
        _tuning = tuning
        self.availability = availability
        self.seedArtistNote = seedArtistNote
        self.isLit = isLit
        self.starts = starts
        _draft = State(initialValue: tuning.wrappedValue)
        _showsFineTuning = State(initialValue: startsExpanded)
        _showsAdvanced = State(initialValue: startsExpanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            RadioDial(tuning: $draft, isLit: isLit, starts: starts)
            description
            // Says why the station finds nothing new, so it must not wait inside a closed fold.
            if let seedArtistNote {
                Text(seedArtistNote)
                    .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 8)
            }
            DisclosureGroup("Fine tuning", isExpanded: $showsFineTuning) { fineTuning }
            DisclosureGroup("Advanced options", isExpanded: $showsAdvanced) { advanced }
        }
        .disclosureGroupStyle(FoldStyle())
        .onChange(of: tuning) { _, new in draft = new }
        .task(id: draft) {
            guard draft != tuning else { return }
            try? await Task.sleep(for: .milliseconds(250))
            if !Task.isCancelled { tuning = draft }
        }
        .onDisappear { if draft != tuning { tuning = draft } }
    }

    private var description: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(draft.dialDescription)
                .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                .fixedSize(horizontal: false, vertical: true)
            if !draft.isOnDial {
                Button("Back to \(draft.preset.title)") {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.5, dampingFraction: 0.8)) { draft = draft.applying(draft.preset) }
                }
                .buttonStyle(HeadingButtonStyle())
            }
        }
        .font(ShaudiTheme.bodyFont(size: 17, relativeTo: .body))
        .frame(minHeight: 44)
        .padding(.top, 4)
        .animation(nil, value: draft)
    }

    // MARK: Sliders

    private var fineTuning: some View {
        VStack(alignment: .leading, spacing: 22) {
            slider("Stay close to the song", hint: "How tightly each pick follows the song this began with.",
                   value: $draft.closeness, word: RadioWords.closeness)
            slider("Your taste", hint: "How much your own listening shapes what plays.",
                   value: $draft.personalTaste, word: RadioWords.taste,
                   note: availability.taste ? nil : "Nothing to go by yet. Turn on “Learn my taste” in Settings, under Suggestions.")
            slider("New discoveries", hint: "Lesser-known artists, further from the obvious.",
                   value: $draft.discovery, word: RadioWords.discovery)
            slider("Variety", hint: "How often the same artist or sound may come back.",
                   value: $draft.variety, word: RadioWords.variety)
            slider("Seed artists", hint: "Lower steers toward other artists; higher plays more of the artists this station began with.",
                   value: $draft.seedArtistPreference, word: RadioWords.seedArtists)
        }
        .padding(.vertical, 12)
    }

    private var advanced: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text("How much each source counts. Standard is what Shaudi was tuned with; Off leaves a source out.")
                .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            slider("Songs people play together", hint: "Recordings listeners hear around this song.",
                   value: $draft.songInfluence, word: RadioWords.influence,
                   note: availability.songGraph ? nil : "Still preparing on this device. Radio uses its other sources meanwhile.",
                   isAvailable: availability.songGraph)
            slider("Artists listeners share", hint: "Artists the same listeners follow.",
                   value: $draft.artistInfluence, word: RadioWords.influence,
                   note: availability.artistModel ? nil : "Still preparing on this device. Radio uses its other sources meanwhile.",
                   isAvailable: availability.artistModel)
            slider("Sound and feel", hint: "Energy, mood, rhythm and texture.",
                   value: $draft.acousticInfluence, word: RadioWords.influence,
                   note: availability.acoustic ? nil : "Paused for now. It resumes by itself when the connection allows.",
                   isAvailable: availability.acoustic)
            toggle("Adaptive steering", hint: "Skips and replays nudge what comes next.", isOn: $draft.adaptiveSteering)
            toggle("Learn from this station", hint: "While “Learn my taste” is on in Settings, what you play here shapes it. Your history is kept either way.",
                   isOn: $draft.learnFromStation)
        }
        .padding(.vertical, 12)
    }

    private func slider(
        _ title: String, hint: String, value: Binding<Double>, word: (Double) -> String, note: String? = nil, isAvailable: Bool = true
    ) -> some View {
        let word = word(value.wrappedValue)
        return VStack(alignment: .leading, spacing: 2) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    sliderTitle(title)
                    Spacer(minLength: 0)
                    sliderWord(word)
                }
                VStack(alignment: .leading, spacing: 0) {
                    sliderTitle(title)
                    sliderWord(word)
                }
            }
            Slider(value: value, in: 0...1)
                .tint(ShaudiTheme.accentText)
                .frame(minHeight: 44)
                .sensoryFeedback(.selection, trigger: Int((value.wrappedValue * 10).rounded()))
                .accessibilityLabel(title)
                .accessibilityValue(word)
            Text(hint)
                .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                .fixedSize(horizontal: false, vertical: true)
            if let note {
                Label(note, systemImage: "info.circle")
                    .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                    .foregroundStyle(ShaudiTheme.lavenderText)
                    .padding(.top, 2)
            }
        }
        .opacity(isAvailable ? 1 : 0.62)
    }

    private func sliderTitle(_ title: String) -> some View {
        Text(title)
            .font(ShaudiTheme.bodyFont(size: 18, relativeTo: .headline))
            .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
    }

    private func sliderWord(_ word: String) -> some View {
        Text(word)
            .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .subheadline))
            .foregroundStyle(ShaudiTheme.accentText)
            .accessibilityHidden(true)
    }

    private func toggle(_ title: String, hint: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                sliderTitle(title)
                Text(hint)
                    .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            }
        }
        .tint(ShaudiTheme.accent)
        .sensoryFeedback(.selection, trigger: isOn.wrappedValue)
    }
}
