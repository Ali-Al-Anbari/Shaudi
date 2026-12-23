//
//  RadioTuning.swift
//  Shaudi
//

import Foundation

// What a listener can ask of a Radio station, and how each request changes ranking.
//
// Seven numbers in 0...1 and two switches. Four are everyday controls (closeness, personal taste, discovery,
// variety); three are per-source influences (song graph, artist model, acoustic) that live under "Advanced options".
// 0.5 on an influence is the weight the engine was validated with, 0 turns the source off, 1 doubles it.
// Every number reaches ranking through `RadioRankingProfile`, which is pure and tested, so a control that does
// nothing cannot ship unnoticed.

nonisolated enum RadioPreset: String, Codable, CaseIterable, Sendable, Identifiable {
    case sameVibe, balanced, discovery, personal

    var id: String { rawValue }

    var title: String {
        switch self {
        case .sameVibe: "Same Vibe"
        case .balanced: "Balanced"
        case .discovery: "Discovery"
        case .personal: "Personal"
        }
    }

    var tagline: String {
        switch self {
        case .sameVibe: "Stays in the song’s world. Close in sound, familiar names."
        case .balanced: "A steady mix of the familiar and the new."
        case .discovery: "Drifts outward toward artists you haven’t met."
        case .personal: "Leans on what you already love."
        }
    }

    var symbol: String {
        switch self {
        case .sameVibe: "waveform"
        case .balanced: "circle.lefthalf.filled"
        case .discovery: "sparkles"
        case .personal: "heart.fill"
        }
    }

    var tuning: RadioTuning {
        switch self {
        case .sameVibe:
            RadioTuning(preset: self, closeness: 0.90, personalTaste: 0.35, discovery: 0.20, variety: 0.30,
                        songInfluence: 0.70, artistInfluence: 0.50, acousticInfluence: 0.80)
        case .balanced:
            RadioTuning(preset: self, closeness: 0.50, personalTaste: 0.50, discovery: 0.50, variety: 0.50,
                        songInfluence: 0.50, artistInfluence: 0.50, acousticInfluence: 0.50)
        case .discovery:
            RadioTuning(preset: self, closeness: 0.35, personalTaste: 0.35, discovery: 0.90, variety: 0.70,
                        songInfluence: 0.50, artistInfluence: 0.35, acousticInfluence: 0.35)
        case .personal:
            RadioTuning(preset: self, closeness: 0.50, personalTaste: 0.95, discovery: 0.30, variety: 0.50,
                        songInfluence: 0.40, artistInfluence: 0.80, acousticInfluence: 0.40)
        }
    }
}

extension RadioPreset {
    /// The presets as they lie on the dial, from familiar to adventurous.
    nonisolated static let onDial = allCases.sorted { $0.tuning.dialPosition < $1.tuning.dialPosition }
}

nonisolated struct RadioTuning: Codable, Equatable, Sendable {
    var preset: RadioPreset = .balanced
    /// How tightly every pick stays tied to the station's song. Low lets Radio wander from song to song.
    var closeness = 0.50
    /// How much the listener's own taste outweighs the song's neighbourhood.
    var personalTaste = 0.50
    /// Low favours well-known artists, high favours lesser-known ones.
    var discovery = 0.50
    /// How hard Radio works to avoid the same artist and the same sound twice in a row.
    var variety = 0.50
    /// The recording graph: songs listeners play around this song.
    var songInfluence = 0.50
    /// The artist model: artists listeners share.
    var artistInfluence = 0.50
    /// Sound: energy, mood, rhythm and texture.
    var acousticInfluence = 0.50
    /// Independent of every preset: 0 steers away from the station's own artists, 0.5 leaves Radio as validated,
    /// 1 leans heavily on them. Presets never change it.
    var seedArtistPreference = 0.5
    /// Re-ranks what's next from your skips and replays while you listen.
    var adaptiveSteering = true
    /// Lets plays on this station shape your taste profile.
    var learnFromStation = true

    static let standard = RadioPreset.balanced.tuning

    init(preset: RadioPreset = .balanced, closeness: Double = 0.5, personalTaste: Double = 0.5, discovery: Double = 0.5,
         variety: Double = 0.5, songInfluence: Double = 0.5, artistInfluence: Double = 0.5, acousticInfluence: Double = 0.5,
         seedArtistPreference: Double = 0.5, adaptiveSteering: Bool = true, learnFromStation: Bool = true) {
        self.preset = preset; self.closeness = closeness; self.personalTaste = personalTaste; self.discovery = discovery
        self.variety = variety; self.songInfluence = songInfluence; self.artistInfluence = artistInfluence
        self.acousticInfluence = acousticInfluence; self.seedArtistPreference = seedArtistPreference
        self.adaptiveSteering = adaptiveSteering; self.learnFromStation = learnFromStation
    }

    /// Settings saved before a control existed keep working: a missing value is its neutral default.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            preset: try c.decodeIfPresent(RadioPreset.self, forKey: .preset) ?? .balanced,
            closeness: try c.decodeIfPresent(Double.self, forKey: .closeness) ?? 0.5,
            personalTaste: try c.decodeIfPresent(Double.self, forKey: .personalTaste) ?? 0.5,
            discovery: try c.decodeIfPresent(Double.self, forKey: .discovery) ?? 0.5,
            variety: try c.decodeIfPresent(Double.self, forKey: .variety) ?? 0.5,
            songInfluence: try c.decodeIfPresent(Double.self, forKey: .songInfluence) ?? 0.5,
            artistInfluence: try c.decodeIfPresent(Double.self, forKey: .artistInfluence) ?? 0.5,
            acousticInfluence: try c.decodeIfPresent(Double.self, forKey: .acousticInfluence) ?? 0.5,
            seedArtistPreference: try c.decodeIfPresent(Double.self, forKey: .seedArtistPreference) ?? 0.5,
            adaptiveSteering: try c.decodeIfPresent(Bool.self, forKey: .adaptiveSteering) ?? true,
            learnFromStation: try c.decodeIfPresent(Bool.self, forKey: .learnFromStation) ?? true
        )
    }

    /// Clamped so a stored or imported value can never push a weight out of range.
    var clamped: RadioTuning {
        var copy = self
        func unit(_ value: Double) -> Double { value.isFinite ? min(1, max(0, value)) : 0.5 }
        copy.closeness = unit(closeness); copy.personalTaste = unit(personalTaste)
        copy.discovery = unit(discovery); copy.variety = unit(variety)
        copy.songInfluence = unit(songInfluence); copy.artistInfluence = unit(artistInfluence)
        copy.acousticInfluence = unit(acousticInfluence)
        copy.seedArtistPreference = unit(seedArtistPreference)
        return copy
    }

    /// The numbers a preset sets.
    private static var presetNumbers: [WritableKeyPath<RadioTuning, Double>] {
        [\.closeness, \.personalTaste, \.discovery, \.variety, \.songInfluence, \.artistInfluence, \.acousticInfluence]
    }

    private func hasNumbers(of other: RadioTuning) -> Bool {
        Self.presetNumbers.allSatisfy { abs(self[keyPath: $0] - other[keyPath: $0]) < 0.005 }
    }

    /// True when the numbers still match the preset they started from.
    var matchesPreset: Bool { hasNumbers(of: preset.tuning) }

    /// Applies a preset's sliders and keeps the two switches the listener chose.
    func applying(_ preset: RadioPreset) -> RadioTuning {
        var next = preset.tuning
        next.adaptiveSteering = adaptiveSteering
        next.learnFromStation = learnFromStation
        next.seedArtistPreference = seedArtistPreference
        return next
    }

    // MARK: The dial

    /// Where the needle stands between familiar (0) and adventurous (1): mostly how new the artists are, a little how far
    /// the station may wander.
    var dialPosition: Double { min(1, max(0, 0.6 * discovery + 0.4 * (1 - closeness))) }

    /// The needle put at `position`. Every number lies between those of the two presets beside it, so the needle stays
    /// exactly where it was put. The switches and the seed artists stay as they are, as with a preset.
    func turned(to position: Double) -> RadioTuning {
        // Beyond the outermost presets the dial goes on to its very ends.
        var familiar = RadioPreset.sameVibe.tuning, adventurous = RadioPreset.discovery.tuning
        (familiar.closeness, familiar.discovery) = (1, 0)
        (adventurous.closeness, adventurous.discovery) = (0, 1)
        let stops = [familiar] + RadioPreset.onDial.map(\.tuning) + [adventurous]

        let x = min(1, max(0, position))
        let next = max(1, stops.firstIndex { $0.dialPosition >= x } ?? stops.count - 1)
        let (lower, upper) = (stops[next - 1], stops[next])
        let share = (x - lower.dialPosition) / (upper.dialPosition - lower.dialPosition)
        var turned = applying(share < 0.5 ? lower.preset : upper.preset)
        for number in Self.presetNumbers {
            turned[keyPath: number] = lower[keyPath: number] + share * (upper[keyPath: number] - lower[keyPath: number])
        }
        return turned
    }

    /// False once a single slider has been moved away from what the dial would set.
    var isOnDial: Bool { hasNumbers(of: turned(to: dialPosition)) }

    /// What the needle says, for people.
    var dialDescription: String {
        if matchesPreset { return preset.tagline }
        guard isOnDial else { return "Set by hand." }
        let lower = RadioPreset.onDial.last { $0.tuning.dialPosition < dialPosition }
        let upper = RadioPreset.onDial.first { $0.tuning.dialPosition > dialPosition }
        return switch (lower, upper) {
        case (let lower?, let upper?): "Between \(lower.title) and \(upper.title)."
        case (nil, let upper?): "Closer still than \(upper.title)."
        case (let lower?, nil): "Further out than \(lower.title)."
        case (nil, nil): preset.tagline
        }
    }

    /// The station keeps every pick tied to its own song, not to whatever played last.
    var pinsAnchorToSeed: Bool { closeness >= 0.65 }

    /// Compared on what ranking sees, not on the preset label.
    func sameRanking(as other: RadioTuning) -> Bool {
        var lhs = clamped, rhs = other.clamped
        lhs.preset = .balanced; rhs.preset = .balanced
        return lhs == rhs
    }
}

/// The weights the engine actually uses for one request.
nonisolated struct RadioRankingProfile: Equatable, Sendable {
    /// Scales the live providers' relevance for the seed, and the graph's, which is merged into it first.
    var liveScale: Double
    var hybrid: RecommendationHybridWeights
    var useArtistModel: Bool
    var graph: RecommendationGraphWeights
    var useGraph: Bool
    var acoustic: AcousticWeights
    var useAcoustic: Bool
    /// Additive weight on "less well known than the rest of the pool" (negative favours the well known).
    var novelty: Double
    /// Multiplies how strongly recently played songs and artists are pushed down.
    var repetitionAvoidance: Double
    var lambda: Double
    var artistWindow: Int
    /// Multiplies the boost for sharing the seed's tags, country and era (1 is the validated engine).
    var semanticScale: Double
    /// How far down the seed's own artist is pushed (0.12 is the validated engine).
    var seedArtistPenalty: Double

    init(_ tuning: RadioTuning) {
        let t = tuning.clamped
        // Everything derived from the seed shares one factor: 0.2x at closeness 0, 1x at the midpoint, 1.8x at 1.
        let seed = 0.2 + 1.6 * t.closeness
        // Measured: past the midpoint the provider's picks are already the closest, so a bigger seed factor changes
        // almost nothing. The upper half instead tightens what "close" means: shared tags, country and era count
        // for up to nine times as much, and the seed's own artist stops being held back.
        let tightening = max(0, 2 * t.closeness - 1)
        semanticScale = 1 + 8 * tightening
        seedArtistPenalty = 0.12 * (1 - tightening) * min(1, max(0, 1 - 2 * (t.seedArtistPreference - 0.5)))
        let song = 2 * t.songInfluence, artist = 2 * t.artistInfluence
        // Sound is a deliberately small signal at its validated weight, so the top half of its slider reaches 3x.
        let acousticFactor = t.acousticInfluence <= 0.5 ? 2 * t.acousticInfluence : 1 + 4 * (t.acousticInfluence - 0.5)
        let personal = 2 * t.personalTaste

        liveScale = seed
        useArtistModel = t.artistInfluence > 0.001
        let hybridBase = RecommendationHybridWeights.standard
        hybrid = RecommendationHybridWeights(
            seed: hybridBase.seed * artist * seed,
            taste: hybridBase.taste * artist * personal,
            avoid: hybridBase.avoid * artist * personal
        )
        useGraph = t.songInfluence > 0.001
        var graphWeights = RecommendationGraphWeights.standard
        graphWeights.relationship *= song
        // Below the midpoint, favour what is already popular; above it, lesser-known songs.
        let lean = 2 * t.discovery - 1
        graphWeights.discovery = lean >= 0 ? 0.2 * lean : 0.1 * lean
        graph = graphWeights
        useAcoustic = t.acousticInfluence > 0.001
        let base = AcousticWeights.standard
        acoustic = AcousticWeights(
            timbre: base.timbre * acousticFactor * seed, energy: base.energy * acousticFactor * seed,
            mood: base.mood * acousticFactor * seed, rhythm: base.rhythm * acousticFactor * seed
        )
        novelty = 0.5 * lean
        repetitionAvoidance = 0.6 + 0.8 * t.variety
        lambda = 0.90 - 0.36 * t.variety
        artistWindow = 4 + Int((t.variety * 4).rounded())
    }
}

/// Applies the Seed Artist Preference to ranked candidates. Pure, so every point of the slider is testable.
/// Neutral (0.5) returns the candidates untouched; below it the station's own artists sink (and vanish at 0);
/// above it they rise, and their best-known songs join the pool so there is something to rise.
nonisolated enum RadioSeedArtistPreference {
    /// Below this the slider is "never the station's artists".
    static let excludeBelow = 0.005
    /// What the slider shows as 100% (and 0%): "only" and "never", with no cap, spacing or fallback.
    static let exclusiveFrom = 0.995
    static func isExclusive(_ preference: Double) -> Bool { preference >= exclusiveFrom }
    /// Above this the pool is topped up with the seed artists' own songs.
    static let addsSongsAbove = 0.55

    static func isActive(_ preference: Double) -> Bool { abs(preference - 0.5) >= 0.02 }

    static func apply(to candidates: [LastFMSimilarTrack], preference: Double, seedArtistKeys: Set<String>, extra: [LastFMSimilarTrack] = []) -> [LastFMSimilarTrack] {
        guard isActive(preference), !seedArtistKeys.isEmpty else { return candidates }
        func isSeedArtist(_ track: LastFMSimilarTrack) -> Bool {
            seedArtistKeys.contains(RecommendationEngine.leadArtistKey(track.artist))
        }
        func rescored(_ track: LastFMSimilarTrack, _ match: Double) -> LastFMSimilarTrack {
            LastFMSimilarTrack(artist: track.artist, title: track.title, match: match, url: track.url, features: track.features)
        }
        let lean = 2 * min(1, max(0, preference)) - 1
        if lean < 0 {
            // "Never" means never, even when that leaves Radio with nothing to offer.
            if preference <= excludeBelow { return candidates.filter { !isSeedArtist($0) } }
            return candidates.map { isSeedArtist($0) ? rescored($0, $0.match * (1 + 0.9 * lean)) : $0 }
        }
        if isExclusive(preference) {
            // Only the station's artists, in the order they already ranked, with no spacing or fallback.
            var seen = Set<SongIdentity>()
            return (candidates + extra).filter { isSeedArtist($0) && seen.insert(SongIdentity(artist: $0.artist, title: $0.title)).inserted }
                .sorted { $0.match > $1.match }
        }
        var seen = Set(candidates.map { SongIdentity(artist: $0.artist, title: $0.title) })
        let added = extra.filter { isSeedArtist($0) && seen.insert(SongIdentity(artist: $0.artist, title: $0.title)).inserted }
        let boosted = (candidates + added).map { isSeedArtist($0) ? rescored($0, $0.match + 0.7 * lean) : $0 }
            .sorted { $0.match > $1.match }
        return spaced(boosted, maxRun: lean > 0.7 ? 2 : 1)
    }

    /// Keeps Radio's rule that an artist does not play back to back (twice in a row only at the very top of the
    /// slider), so a high setting means more of the artist, not a block of them. Ranks, not order, are what the
    /// service sorts on, so the scores are handed out again in the spaced order.
    static func spaced(_ ranked: [LastFMSimilarTrack], maxRun: Int) -> [LastFMSimilarTrack] {
        var left = ranked, out: [LastFMSimilarTrack] = []
        var run = 0
        while !left.isEmpty {
            let last = out.last.map { RecommendationEngine.leadArtistKey($0.artist) }
            let index = left.firstIndex { RecommendationEngine.leadArtistKey($0.artist) != last || run < maxRun } ?? 0
            let pick = left.remove(at: index)
            run = RecommendationEngine.leadArtistKey(pick.artist) == last ? run + 1 : 1
            out.append(pick)
        }
        return zip(out, ranked).map { LastFMSimilarTrack(artist: $0.artist, title: $0.title, match: $1.match, url: $0.url, features: $0.features) }
    }
}
