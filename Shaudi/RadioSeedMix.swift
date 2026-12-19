//
//  RadioSeedMix.swift
//  Shaudi
//

import Foundation

// Radio stations built on several songs.
//
// Each seed's neighbourhood comes from the same engine a single-song station uses, so nothing about how a song's
// neighbours are found changes. What is new is how they are put together: the seeds are grouped into distinct
// musical directions with the playlist vibe clustering, and the merged list is ordered so each direction is heard in
// proportion to its seeds. Averaging the seeds would land between incompatible songs and fit none of them.

/// Everything Radio needs, beyond the one song an epoch is anchored on, to build a station's candidates.
struct RadioSeedMix {
    /// All of the station's songs; the engine reads at most `RadioSeedMixer.seedsPerEpoch` of them each time.
    var seeds: [RecommendationSeed]
    /// Changes every epoch so that, over a session, every seed gets its turn.
    var rotation: Int
    var exclusions: RadioExclusions

    var isMultiSeed: Bool { seeds.count > 1 }
}

enum RadioSeedMixer {
    /// The most seeds one epoch looks at, however many the station has. Each costs one pool of network requests.
    static let seedsPerEpoch = 4
    /// How many of those pools are fetched at once.
    static let concurrency = 2
    /// A candidate that fits several seeds is worth more than one that fits a single seed.
    static let sharedSeedBonus = 0.25

    struct Neighbourhood {
        let seed: RecommendationSeed
        let tracks: [LastFMSimilarTrack]
    }

    /// The seeds an epoch will ask about: the epoch's anchor first, then the station's songs from a rotating start,
    /// at most one per artist before any artist repeats, so a station of ten songs by two artists still hears both.
    static func select(seeds: [RecommendationSeed], anchor: RecommendationSeed, rotation: Int, limit: Int = seedsPerEpoch) -> [RecommendationSeed] {
        var chosen = [anchor]
        var songs: Set<SongIdentity> = [anchor.songIdentity]
        var artists: Set<String> = [RecommendationEngine.leadArtistKey(anchor.cleanedArtist)]
        guard !seeds.isEmpty else { return chosen }
        let start = ((rotation % seeds.count) + seeds.count) % seeds.count
        let turn = Array(seeds[start...] + seeds[..<start])
        for pass in 0..<2 {
            for seed in turn where chosen.count < limit && !songs.contains(seed.songIdentity) {
                let artist = RecommendationEngine.leadArtistKey(seed.cleanedArtist)
                if pass == 0, artists.contains(artist) { continue }
                songs.insert(seed.songIdentity); artists.insert(artist)
                chosen.append(seed)
            }
        }
        return chosen
    }

    /// What each seed's neighbourhood looks like: the artists it is made of and the tags, country and era its songs share.
    private static func directionVectors(_ neighbourhoods: [Neighbourhood]) -> [[String: Double]] {
        neighbourhoods.map { neighbourhood in
            var vector: [String: Double] = [:]
            for track in neighbourhood.tracks {
                vector["a:" + SongNormalization.text(track.artist), default: 0] += track.match
                for key in track.features?.keys ?? [] { vector[key, default: 0] += track.match * 0.5 }
            }
            return vector
        }
    }

    /// Which musical direction each seed belongs to (equal numbers: the same direction). Seeds without songs are left out.
    static func directions(of neighbourhoods: [Neighbourhood]) -> [Int] {
        let live = neighbourhoods.filter { !$0.tracks.isEmpty }
        return PlaylistVibeClustering.clusters(of: directionVectors(live), weights: [Double](repeating: 1, count: live.count))
    }

    /// Puts the neighbourhoods together. Pure: the caller supplies what the engine returned for each seed.
    static func merge(_ neighbourhoods: [Neighbourhood], exclusions: RadioExclusions = RadioExclusions()) -> [LastFMSimilarTrack] {
        let live = neighbourhoods.filter { !$0.tracks.isEmpty }
        guard live.count > 1 else { return live.first?.tracks ?? [] }
        let seedIdentities = Set(live.map(\.seed.songIdentity))

        var tracks: [SongIdentity: LastFMSimilarTrack] = [:]
        var best: [SongIdentity: Double] = [:]
        var support: [SongIdentity: [Int: Double]] = [:]
        for (index, neighbourhood) in live.enumerated() {
            for track in neighbourhood.tracks {
                let identity = SongIdentity(artist: track.artist, title: track.title)
                guard !seedIdentities.contains(identity), !exclusions.excludes(identity) else { continue }
                support[identity, default: [:]][index] = max(support[identity]?[index] ?? 0, track.match)
                best[identity] = max(best[identity] ?? 0, track.match)
                if var kept = tracks[identity] {
                    if let extra = track.features { kept.features = merged(kept.features, extra) }
                    tracks[identity] = kept
                } else {
                    tracks[identity] = track
                }
            }
        }
        guard !tracks.isEmpty else { return [] }

        let weights = [Double](repeating: 1, count: live.count)
        let clusterOfSeed = PlaylistVibeClustering.clusters(of: directionVectors(live), weights: weights)
        var share = [Double](repeating: 0, count: max((clusterOfSeed.max() ?? -1) + 1, 1))
        for (index, cluster) in clusterOfSeed.enumerated() where cluster >= 0 { share[cluster] += weights[index] }
        let total = share.reduce(0, +)
        share = total > 0 ? share.map { $0 / total } : [1]

        // A stable order before calibration, so equal scores always resolve the same way.
        let identities = tracks.keys.sorted { ($0.artist, $0.title) < ($1.artist, $1.title) }
        var items: [PlaylistVibeClustering.Item] = []
        for identity in identities {
            let seen = support[identity] ?? [:]
            let score = (best[identity] ?? 0) + Double(max(0, seen.count - 1)) * sharedSeedBonus
            var affinity = [Double](repeating: 0, count: share.count)
            for (index, match) in seen where clusterOfSeed[index] >= 0 { affinity[clusterOfSeed[index]] += match }
            let sum = affinity.reduce(0, +)
            affinity = sum > 0 ? affinity.map { $0 / sum } : share
            items.append(.init(score: score, affinity: affinity, artistKey: RecommendationEngine.leadArtistKey(identity.artist)))
        }
        let order = PlaylistVibeClustering.order(items, share: share, playlistArtistCounts: [:])
        return order.enumerated().map { position, itemIndex in
            let identity = identities[itemIndex]
            var track = tracks[identity]!
            var features = track.features ?? RecommendationCandidateFeatures()
            features.supportedBy = (support[identity] ?? [:]).keys.sorted().map { live[$0].seed.cleanedTitle }
            track.features = features
            return LastFMSimilarTrack(
                artist: track.artist, title: track.title, match: max(0.3, 0.95 - Double(position) * 0.008), url: track.url, features: features
            )
        }
    }

    private static func merged(_ lhs: RecommendationCandidateFeatures?, _ rhs: RecommendationCandidateFeatures) -> RecommendationCandidateFeatures {
        guard var result = lhs else { return rhs }
        result.channels = Array(Set(result.channels + rhs.channels)).sorted()
        if result.tags.isEmpty { result.tags = rhs.tags }
        result.country = result.country ?? rhs.country
        result.beginYear = result.beginYear ?? rhs.beginYear
        result.relevance = max(result.relevance, rhs.relevance)
        return result
    }
}

// MARK: - Why this song?

/// What Radio can honestly say about a song it chose: only evidence it kept when it chose it.
struct RadioExplanation: Equatable, Identifiable {
    var id: String { headline }
    var headline: String
    var reasons: [String]
    var footnote: String?

    private static let channelWords: [String: String] = [
        "lb_rec_180": "Listeners on ListenBrainz play it around this music",
        "lb_rec_7500": "Listeners on ListenBrainz play it around this music",
        "lb_rec_9000": "Listeners on ListenBrainz play it around this music",
        "lb_rec_mlhd": "Listeners on ListenBrainz play it around this music",
        "lb_radio_artist": "It comes up in ListenBrainz radio for the artist",
        "deezer_radio": "It comes up in Deezer’s radio for the artist",
        "deezer_related": "Deezer lists its artist as related",
        "rec_graph": "It is often played right after songs like these (Shaudi’s on-device song graph)"
    ]

    static func make(
        song: SongIdentity, features: RecommendationCandidateFeatures?,
        anchor: String, seeds: [String], steering: Double
    ) -> RadioExplanation {
        var reasons: [String] = []
        var seen = Set<String>()
        let supporters = features?.supportedBy ?? []
        if supporters.count > 1 {
            reasons.append("It fits several songs at once: \(list(supporters.prefix(3))).")
        } else if let only = supporters.first {
            reasons.append("It is close to \(only).")
        } else {
            reasons.append("It is close to \(anchor).")
        }
        for channel in features?.channels ?? [] {
            if let words = channelWords[channel], seen.insert(words).inserted { reasons.append("\(words).") }
        }
        if let tags = features?.tags.prefix(3), !tags.isEmpty { reasons.append("Tagged \(list(tags)).") }
        if let country = features?.country, country.count == 2, !country.hasPrefix("X"),
           let place = Locale.current.localizedString(forRegionCode: country) {
            reasons.append("From \(place).")
        }
        if steering > 0.02 { reasons.append("You have been replaying similar songs in this session.") }
        let headline = "Why “\(song.title)”?"
        let footnote = (features == nil)
            ? "Radio did not keep more detail about this pick."
            : "Your taste and the song’s sound also count; Radio does not itemise those."
        return RadioExplanation(headline: headline, reasons: reasons, footnote: footnote)
    }

    private static func list<S: Sequence>(_ items: S) -> String where S.Element == String {
        let array = Array(items)
        switch array.count {
        case 0: return ""
        case 1: return array[0]
        case 2: return "\(array[0]) and \(array[1])"
        default: return array.dropLast().joined(separator: ", ") + " and " + array.last!
        }
    }
}
