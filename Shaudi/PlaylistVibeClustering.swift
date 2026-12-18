//
//  PlaylistVibeClustering.swift
//  Shaudi
//

import Foundation

/// Finds the distinct musical vibes of an eclectic playlist and orders recommendations so the
/// cards shown match the playlist's mixture of them. Pure functions: the playlist service
/// feeds in what the shared recommendation engine returned for each anchor song.
nonisolated enum PlaylistVibeClustering {
    static let maximumClusters = 3
    /// Two anchors whose neighbourhoods are at least this similar (cosine) are one vibe.
    static let mergeThreshold = 0.30

    /// Cluster id per anchor, 0-based and ordered by total weight. An anchor with an empty
    /// neighbourhood gets -1: it says nothing about which vibe it belongs to.
    /// Average-linkage agglomeration: merge the most similar pair until it is below the
    /// threshold and at most `maximumClusters` remain.
    static func clusters(of vectors: [[String: Double]], weights: [Double]) -> [Int] {
        var groups: [[Int]] = vectors.indices.filter { !vectors[$0].isEmpty }.map { [$0] }
        func similarity(_ a: [Int], _ b: [Int]) -> Double {
            var total = 0.0
            for i in a { for j in b { total += cosine(vectors[i], vectors[j]) } }
            return total / Double(a.count * b.count)
        }
        while groups.count > 1 {
            var best = (i: 0, j: 1, sim: -1.0)
            for i in groups.indices {
                for j in groups.indices where j > i {
                    let sim = similarity(groups[i], groups[j])
                    if sim > best.sim { best = (i, j, sim) }
                }
            }
            guard best.sim >= mergeThreshold || groups.count > maximumClusters else { break }
            groups[best.i] += groups[best.j]
            groups.remove(at: best.j)
        }
        groups.sort { lhs, rhs in lhs.reduce(0.0) { $0 + weights[$1] } > rhs.reduce(0.0) { $0 + weights[$1] } }
        var result = [Int](repeating: -1, count: vectors.count)
        for (id, group) in groups.enumerated() { for index in group { result[index] = id } }
        return result
    }

    struct Item {
        let score: Double
        /// Share of this candidate that belongs to each cluster; sums to 1.
        let affinity: [Double]
        let artistKey: String
    }

    /// Steck's calibrated recommendation, greedy: each pick maximises relevance minus the KL
    /// divergence between the playlist's vibe mixture and the mixture of what is chosen so far.
    /// Artists already common in the playlist are held back so the cards add something new.
    static func order(
        _ items: [Item],
        share: [Double],
        playlistArtistCounts: [String: Int],
        calibration: Double = 0.45,
        window: Int = 60
    ) -> [Int] {
        let ranked = items.indices.sorted { items[$0].score > items[$1].score }
        // The best overall plus the best of every vibe: a smaller vibe's candidates may all score
        // below a bigger one's, and would otherwise never be considered.
        var considered = Set(ranked.prefix(window))
        let dominant = items.map { item in item.affinity.indices.max { item.affinity[$0] < item.affinity[$1] } ?? 0 }
        for cluster in share.indices {
            considered.formUnion(ranked.filter { dominant[$0] == cluster }.prefix(window / 3))
        }
        var remaining = ranked.filter(considered.contains)
        let tail = ranked.filter { !considered.contains($0) }
        var chosen: [Int] = []
        var counts = [Double](repeating: 0, count: share.count)
        var pickedArtists: [String: Int] = [:]
        while !remaining.isEmpty {
            var bestPosition = 0
            var bestValue = -Double.infinity
            for (position, index) in remaining.enumerated() {
                let item = items[index]
                var mixture = counts
                for c in mixture.indices { mixture[c] += item.affinity[c] }
                let divergence = share.count > 1 ? klDivergence(share, mixture) : 0
                let saturation = 0.15 * Double(min(playlistArtistCounts[item.artistKey, default: 0], 3))
                let repeatPenalty = 0.5 * Double(pickedArtists[item.artistKey, default: 0])
                let value = (1 - calibration) * (item.score - saturation - repeatPenalty) - calibration * divergence
                if value > bestValue { bestValue = value; bestPosition = position }
            }
            let index = remaining.remove(at: bestPosition)
            for c in counts.indices { counts[c] += items[index].affinity[c] }
            pickedArtists[items[index].artistKey, default: 0] += 1
            chosen.append(index)
        }
        return chosen + tail
    }

    private static func klDivergence(_ share: [Double], _ counts: [Double]) -> Double {
        let total = counts.reduce(0, +)
        guard total > 0 else { return 0 }
        var result = 0.0
        for c in share.indices where share[c] > 0 {
            // Smoothed toward the target so an empty cluster costs a lot but not infinity.
            let q = 0.99 * counts[c] / total + 0.01 * share[c]
            result += share[c] * log(share[c] / q)
        }
        return result
    }

    private static func cosine(_ a: [String: Double], _ b: [String: Double]) -> Double {
        var dot = 0.0
        for (key, value) in a { if let other = b[key] { dot += value * other } }
        let norm = a.values.reduce(0) { $0 + $1 * $1 }.squareRoot() * b.values.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return norm > 0 ? dot / norm : 0
    }
}
