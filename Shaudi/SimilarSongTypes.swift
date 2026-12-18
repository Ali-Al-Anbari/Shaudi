//
//  SimilarSongTypes.swift
//  Shaudi
//

import Foundation

nonisolated struct LastFMSimilarTrack: Hashable {
    let artist: String
    let title: String
    let match: Double
    let url: URL?
    // Set by the Radio engine; Last.fm-sourced candidates have none.
    var features: RecommendationCandidateFeatures? = nil
}

struct LastFMTopTrack: Hashable {
    let artist: String
    let title: String
}

/// A provider's answer that a seed song is unknown or unusable. Only "not found" permits trying
/// the bounded alternate seed; anything else is a real failure.
enum SimilarSongsError: LocalizedError {
    case network(String)
    case api(code: Int?, message: String)

    var errorDescription: String? {
        switch self {
        case .network(let message): "Could not reach the recommendation service: \(message)"
        case .api(_, let message): "The recommendation service could not provide songs: \(message)"
        }
    }

    var permitsAlternateSeedRetry: Bool {
        guard case .api(let code, let message) = self else { return false }
        return code == 7 || message.localizedCaseInsensitiveContains("not found")
    }
}
