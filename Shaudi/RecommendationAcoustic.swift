//
//  RecommendationAcoustic.swift
//  Shaudi
//

import Foundation

// Acoustic intelligence, kept apart from the rest of the recommendation stack.
//
// What it is: nine audio-derived numbers per recording (energy, acousticness, danceability, valence,
// tempo, loudness and so on) fetched from ReccoBeats' `GET /v1/audio-features`, cached on the device,
// and turned into similarity scores between the seed song and Radio's existing candidates.
//
// What it is not: it never generates candidates (ReccoBeats' recommendation endpoint is not used and
// has no code path here), never uploads or downloads audio (its analysis endpoint is not used either),
// and never waits for the network on the Radio or playback path. Candidates come from the live providers
// as before; enrichment runs afterwards in the background and shows up in the next ranking pass.
// A song without features scores zero, which leaves it exactly where the other signals put it.
//
// The provider, the identity resolver and the cache are separate protocols or types so any of them can
// be replaced (a different feature source, a bundled ISRC table) without touching the scoring.

nonisolated enum RecommendationAcousticMode: String, Sendable {
    case off, on

    static let defaultsKey = "shaudi.recommendation.acousticMode"

    static var current: Self {
        UserDefaults.standard.string(forKey: defaultsKey).flatMap(Self.init(rawValue:)) ?? .off
    }
}

// MARK: - Features

/// The nine numbers ReccoBeats reports, after validation. Stored as Float to keep the cache small.
nonisolated struct AcousticFeatures: Codable, Equatable, Sendable {
    var acousticness: Float
    var danceability: Float
    var energy: Float
    var instrumentalness: Float
    var liveness: Float
    var loudness: Float
    var speechiness: Float
    var tempo: Float
    var valence: Float

    private var array: [Float] { [acousticness, danceability, energy, instrumentalness, liveness, loudness, speechiness, tempo, valence] }

    // Stored as a bare array: the cache holds thousands of these and the field names would double its size.
    init(acousticness: Float, danceability: Float, energy: Float, instrumentalness: Float, liveness: Float,
         loudness: Float, speechiness: Float, tempo: Float, valence: Float) {
        self.acousticness = acousticness; self.danceability = danceability; self.energy = energy
        self.instrumentalness = instrumentalness; self.liveness = liveness; self.loudness = loudness
        self.speechiness = speechiness; self.tempo = tempo; self.valence = valence
    }

    init(from decoder: Decoder) throws {
        let a = try decoder.singleValueContainer().decode([Float].self)
        guard a.count == 9, a.allSatisfy(\.isFinite) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "acoustic features"))
        }
        self.init(acousticness: a[0], danceability: a[1], energy: a[2], instrumentalness: a[3], liveness: a[4],
                  loudness: a[5], speechiness: a[6], tempo: a[7], valence: a[8])
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(array)
    }
}

/// A feature row exactly as the provider returned it, before any validation.
nonisolated struct RawAcousticFeatures: Sendable, Equatable {
    var isrc: String
    var values: [String: Double]
}

nonisolated enum AcousticValidator {
    static let fields = ["acousticness", "danceability", "energy", "instrumentalness", "liveness",
                         "loudness", "speechiness", "tempo", "valence"]

    /// Rejects anything that is corrupted, implausible or not about the recording that was asked for.
    /// ReccoBeats occasionally analyses a silent preview, which reads as about -46 dB with no energy;
    /// treating that as real would rank a song by a measurement of silence.
    static func validate(_ raw: RawAcousticFeatures, expectedISRC: String) -> AcousticFeatures? {
        guard raw.isrc.uppercased() == expectedISRC.uppercased() else { return nil }
        var v: [String: Double] = [:]
        for field in fields {
            guard let value = raw.values[field], value.isFinite else { return nil }
            v[field] = value
        }
        for field in ["acousticness", "danceability", "energy", "instrumentalness", "liveness", "speechiness", "valence"] {
            guard (0...1).contains(v[field]!) else { return nil }
        }
        guard (-60...3).contains(v["loudness"]!), (30...260).contains(v["tempo"]!) else { return nil }
        guard v["loudness"]! > -24, v["energy"]! > 0.02 || v["acousticness"]! > 0.5 else { return nil }
        return AcousticFeatures(
            acousticness: Float(v["acousticness"]!), danceability: Float(v["danceability"]!), energy: Float(v["energy"]!),
            instrumentalness: Float(v["instrumentalness"]!), liveness: Float(v["liveness"]!), loudness: Float(v["loudness"]!),
            speechiness: Float(v["speechiness"]!), tempo: Float(v["tempo"]!), valence: Float(v["valence"]!)
        )
    }

    /// One ISRC can appear on several releases. They should agree; when they do not, the match is ambiguous
    /// (a remix filed under the same code, a corrupted analysis) and the recording is treated as unknown.
    static func consensus(_ rows: [RawAcousticFeatures], expectedISRC: String) -> AcousticFeatures? {
        let valid = rows.compactMap { validate($0, expectedISRC: expectedISRC) }
        guard let first = valid.first else { return nil }
        for other in valid.dropFirst() {
            if abs(other.energy - first.energy) > 0.25 || abs(other.valence - first.valence) > 0.35
                || abs(other.acousticness - first.acousticness) > 0.35 || Tempo.distance(other.tempo, first.tempo) > 0.15 {
                return nil
            }
        }
        return first
    }

    nonisolated enum Tempo {
        /// Distance in octaves, ignoring half and double time (detectors disagree about those).
        static func distance(_ a: Float, _ b: Float) -> Float {
            guard a > 0, b > 0 else { return 1 }
            let d = abs(log2(a / b))
            return min(d, abs(d - 1), abs(d + 1))
        }
    }
}

// MARK: - Similarity

/// Four independent facets of acoustic closeness. Each has its own weight so a later Radio setting
/// can turn "same energy" up and "same mood" down without any of them knowing about the others.
nonisolated struct AcousticWeights: Sendable, Equatable {
    var timbre = 0.03      // acousticness, instrumentalness, speechiness
    var energy = 0.04      // energy and loudness
    var mood = 0.02        // valence
    var rhythm = 0.03      // danceability and octave-safe tempo
    static let standard = AcousticWeights()
    static let disabled = AcousticWeights(timbre: 0, energy: 0, mood: 0, rhythm: 0)
}

nonisolated struct AcousticScores: Sendable, Equatable {
    var timbre = 0.0
    var energy = 0.0
    var mood = 0.0
    var rhythm = 0.0

    func weighted(_ w: AcousticWeights) -> Double {
        timbre * w.timbre + energy * w.energy + mood * w.mood + rhythm * w.rhythm
    }
}

nonisolated enum AcousticSimilarity {
    /// Raw closeness in [0, 1] per facet.
    static func facets(_ a: AcousticFeatures, _ b: AcousticFeatures) -> (timbre: Double, energy: Double, mood: Double, rhythm: Double) {
        func closeness(_ pairs: [(Float, Float)]) -> Double {
            1 - Double(pairs.reduce(0) { $0 + abs($1.0 - $1.1) }) / Double(pairs.count)
        }
        func loud(_ x: Float) -> Float { min(max((x + 30) / 30, 0), 1) }
        let tempo = Double(1 - min(1, AcousticValidator.Tempo.distance(a.tempo, b.tempo) / 0.5))
        return (
            closeness([(a.acousticness, b.acousticness), (a.instrumentalness, b.instrumentalness), (a.speechiness, b.speechiness)]),
            closeness([(a.energy, b.energy), (loud(a.loudness), loud(b.loudness))]),
            closeness([(a.valence, b.valence)]),
            (closeness([(a.danceability, b.danceability)]) + tempo) / 2
        )
    }

    /// Scores every candidate against the seed, each facet centred inside the candidate set (the same
    /// outlier-tolerant [-1, 1] scale the artist signals use). Candidates without features are absent
    /// from the result, which every caller treats as zero. Too few scored candidates means no signal at all,
    /// and a thin set is shrunk toward zero.
    static func scores(seed: AcousticFeatures?, candidates: [String: AcousticFeatures]) -> [String: AcousticScores] {
        guard let seed, candidates.count >= 5 else { return [:] }
        let facetValues = candidates.mapValues { facets(seed, $0) }
        func centred(_ keyPath: KeyPath<(timbre: Double, energy: Double, mood: Double, rhythm: Double), Double>) -> [String: Double] {
            let raw = facetValues.mapValues { $0[keyPath: keyPath] }
            let values = Array(raw.values)
            let mean = values.reduce(0, +) / Double(values.count)
            let variance = values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)
            let spread = max(variance.squareRoot(), 0.05)
            return raw.mapValues { tanh(($0 - mean) / spread / 1.5) }
        }
        let timbre = centred(\.timbre), energy = centred(\.energy), mood = centred(\.mood), rhythm = centred(\.rhythm)
        let shrink = min(1, Double(candidates.count) / 15)
        return Dictionary(uniqueKeysWithValues: candidates.keys.map { key in
            (key, AcousticScores(timbre: timbre[key]! * shrink, energy: energy[key]! * shrink, mood: mood[key]! * shrink, rhythm: rhythm[key]! * shrink))
        })
    }
}
