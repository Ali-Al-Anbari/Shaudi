//
//  RadioControls.swift
//  Shaudi
//

import SwiftUI

// The controls for a station or for the Radio defaults: presets, four everyday sliders, and everything else
// folded under "Advanced Options". The same view serves both, so they can never drift apart.

/// What the device can do right now, so a control can say so quietly instead of silently doing nothing.
struct RadioAvailability: Equatable, Sendable {
    var artistModel = true
    var songGraph = true
    var acoustic = true

    static func current() async -> RadioAvailability {
        async let artist = RecommendationBundleManager.shared.activeBundle() != nil
        async let graph = RecommendationGraphManager.shared.installedManifest() != nil
        let breaker = await AcousticFeatureService.shared.isBreakerOpen
        return RadioAvailability(artistModel: await artist, songGraph: await graph, acoustic: !breaker)
    }
}

private enum RadioWords {
    static func closeness(_ v: Double) -> String { pick(v, ["Wanders freely", "Loosely tied", "In between", "Close", "Very close"]) }
    static func taste(_ v: Double) -> String { pick(v, ["Song first", "Mostly the song", "Even", "Leans on you", "All you"]) }
    static func discovery(_ v: Double) -> String { pick(v, ["Familiar names", "Mostly known", "A mix", "Newer names", "Deep cuts"]) }
    static func variety(_ v: Double) -> String { pick(v, ["Tight", "Cohesive", "Varied", "Wide", "Always fresh"]) }
    static func seedArtists(_ v: Double) -> String {
        let percent = "\(Int((v * 100).rounded()))%"
        if v < 0.005 { return percent + " · Never" }
        if v >= 0.995 { return percent + " · Only them" }
        return percent + " · " + pick(v, ["Other artists", "Mostly others", "Balanced", "More of them", "Mostly them"])
    }
    static func influence(_ v: Double) -> String { v < 0.03 ? "Off" : pick(v, ["Light", "Light", "Standard", "Strong", "Maximum"]) }
    private static func pick(_ v: Double, _ words: [String]) -> String { words[min(words.count - 1, Int(max(0, min(v, 0.999)) * Double(words.count)))] }
}

struct RadioTuningControls: View {
    @Binding var tuning: RadioTuning
    var availability: RadioAvailability
    /// Shown under Seed artists, e.g. when a 100% station has played everything its artists offer.
    var seedArtistNote: String?
    /// Called with the preset name when a preset is chosen, for haptics and the caller's own bookkeeping.
    var onPreset: ((RadioPreset) -> Void)?

    @State private var showsAdvanced: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(tuning: Binding<RadioTuning>, availability: RadioAvailability = RadioAvailability(), seedArtistNote: String? = nil, startsExpanded: Bool = false, onPreset: ((RadioPreset) -> Void)? = nil) {
        _tuning = tuning
        self.availability = availability
        self.onPreset = onPreset
        self.seedArtistNote = seedArtistNote
        _showsAdvanced = State(initialValue: startsExpanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 26) {
            presets
            VStack(spacing: 22) {
                slider("Stay close to the song", hint: "How tightly each pick follows the song this began with.",
                       value: $tuning.closeness, word: RadioWords.closeness(tuning.closeness))
                slider("Your taste", hint: "How much your own listening shapes what plays.",
                       value: $tuning.personalTaste, word: RadioWords.taste(tuning.personalTaste))
                slider("New discoveries", hint: "Lesser-known artists, further from the obvious.",
                       value: $tuning.discovery, word: RadioWords.discovery(tuning.discovery))
                slider("Variety", hint: "How often the same artist or sound may come back.",
                       value: $tuning.variety, word: RadioWords.variety(tuning.variety))
                slider("Seed artists", hint: "Lower steers toward other artists; higher plays more of the artists this station began with.",
                       value: $tuning.seedArtistPreference, word: RadioWords.seedArtists(tuning.seedArtistPreference),
                       note: seedArtistNote)
            }
            advanced
        }
    }

    // MARK: Presets

    private var presets: some View {
        VStack(alignment: .leading, spacing: 12) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: dynamicTypeSize.isAccessibilitySize ? 1 : 2), spacing: 10) {
                ForEach(RadioPreset.allCases) { preset in
                    presetChip(preset)
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if tuning.matchesPreset {
                    Text(tuning.preset.tagline)
                } else {
                    Text("Adjusted from \(tuning.preset.title).")
                    Button("Reset") { choose(tuning.preset) }
                        .buttonStyle(.plain)
                        .foregroundStyle(ShaudiTheme.accentText)
                        .frame(minHeight: 44)
                        .accessibilityLabel("Reset to \(tuning.preset.title)")
                }
            }
            .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
            .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            .fixedSize(horizontal: false, vertical: true)
            .animation(nil, value: tuning.preset)
        }
    }

    private func presetChip(_ preset: RadioPreset) -> some View {
        let selected = tuning.preset == preset
        return Button { choose(preset) } label: {
            HStack(spacing: 8) {
                Image(systemName: preset.symbol).font(.system(size: 15, weight: .semibold))
                Text(preset.title).font(ShaudiTheme.bodyFont(size: 17, relativeTo: .headline).weight(.semibold))
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 50)
            .foregroundStyle(selected ? Color.black : Color.white.opacity(0.86))
            .background {
                Capsule().fill(selected ? ShaudiTheme.accent : ShaudiTheme.dashboardCard)
            }
            .overlay {
                if selected && !tuning.matchesPreset {
                    Capsule().strokeBorder(.black.opacity(0.35), style: StrokeStyle(lineWidth: 1.5, dash: [3, 3])).padding(3)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.selection, trigger: selected)
        .accessibilityLabel(preset.title)
        .accessibilityHint(preset.tagline)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func choose(_ preset: RadioPreset) {
        withAnimation(reduceMotion ? nil : .spring(response: 0.5, dampingFraction: 0.82)) {
            tuning = tuning.applying(preset)
        }
        onPreset?(preset)
    }

    // MARK: Sliders

    private func slider(_ title: String, hint: String, value: Binding<Double>, word: String, note: String? = nil, dimmed: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(ShaudiTheme.bodyFont(size: 18, relativeTo: .headline))
                    .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                Spacer(minLength: 12)
                Text(word)
                    .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .subheadline))
                    .foregroundStyle(ShaudiTheme.accentText)
                    .contentTransition(.opacity)
                    .animation(.easeOut(duration: 0.15), value: word)
            }
            Slider(value: value, in: 0...1)
                .tint(ShaudiTheme.accentText)
                .frame(minHeight: 44)
                .sensoryFeedback(.selection, trigger: Int((value.wrappedValue * 10).rounded()))
                .accessibilityLabel(title)
                .accessibilityValue(word)
            Text(hint)
                .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote))
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            if let note {
                Label(note, systemImage: "info.circle")
                    .font(ShaudiTheme.bodyFont(size: 13, relativeTo: .footnote))
                    .foregroundStyle(ShaudiTheme.lavender.opacity(0.9))
                    .padding(.top, 1)
            }
        }
        .opacity(dimmed ? 0.62 : 1)
    }

    // MARK: Advanced

    private var advanced: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.88)) { showsAdvanced.toggle() }
            } label: {
                HStack {
                    Text("Advanced Options")
                        .font(ShaudiTheme.bodyFont(size: 18, relativeTo: .headline).weight(.semibold))
                        .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                    Spacer()
                    Image(systemName: "chevron.down")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(ShaudiTheme.accentText)
                        .rotationEffect(.degrees(showsAdvanced ? 180 : 0))
                }
                .frame(minHeight: 52)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(showsAdvanced ? "Expanded" : "Collapsed")
            .accessibilityHint("Shows how much each source of recommendations counts")

            if showsAdvanced {
                VStack(alignment: .leading, spacing: 22) {
                    Text("How much each source counts. Standard is what Shaudi was tuned with; Off leaves a source out.")
                        .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote))
                        .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                    slider("Songs people play together", hint: "Recordings listeners hear around this song.",
                           value: $tuning.songInfluence, word: RadioWords.influence(tuning.songInfluence),
                           note: availability.songGraph ? nil : "Still preparing on this device. Radio uses its other sources meanwhile.",
                           dimmed: !availability.songGraph)
                    slider("Artists listeners share", hint: "Artists the same listeners follow.",
                           value: $tuning.artistInfluence, word: RadioWords.influence(tuning.artistInfluence),
                           note: availability.artistModel ? nil : "Still preparing on this device. Radio uses its other sources meanwhile.",
                           dimmed: !availability.artistModel)
                    slider("Sound and feel", hint: "Energy, mood, rhythm and texture.",
                           value: $tuning.acousticInfluence, word: RadioWords.influence(tuning.acousticInfluence),
                           note: availability.acoustic ? nil : "Paused for now. It resumes by itself when the connection allows.",
                           dimmed: !availability.acoustic)
                    toggle("Adaptive steering", hint: "Skips and replays nudge what comes next.", isOn: $tuning.adaptiveSteering)
                    toggle("Learn from this station", hint: "What you play here can shape your taste profile. Your history is kept either way.", isOn: $tuning.learnFromStation)
                }
                .padding(.top, 6)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
        .background(ShaudiTheme.dashboardCard.opacity(0.7), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .padding(.bottom, showsAdvanced ? 0 : 0)
    }

    private func toggle(_ title: String, hint: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(ShaudiTheme.bodyFont(size: 18, relativeTo: .headline)).foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                Text(hint).font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote)).foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            }
        }
        .tint(ShaudiTheme.accentText)
        .frame(minHeight: 52)
        .padding(.bottom, 8)
        .sensoryFeedback(.selection, trigger: isOn.wrappedValue)
    }
}
