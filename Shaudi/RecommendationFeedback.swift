import Combine
import Foundation

enum RecommendationFeedbackAction {
    case moreLikeThis
    case lessLikeThis
    case dontRecommendArtist
}

struct RecommendationFeedbackSnapshot: Codable, Equatable {
    struct SongPreference: Codable, Equatable {
        let identityKey: String
        let artistKey: String
        let artist: String
        let title: String

        init(identity: SongIdentity) {
            identityKey = identity.cacheKey
            artistKey = Self.normalizedArtist(identity.artist)
            artist = identity.artist
            title = identity.title
        }

        private static func normalizedArtist(_ artist: String) -> String {
            SongNormalization.text(SongNormalization.humanReadable(artist))
        }
    }

    struct ArtistPreference: Codable, Equatable {
        let artistKey: String
        let artist: String

        init(artist: String) {
            self.artist = SongNormalization.humanReadable(artist)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            artistKey = Self.normalizedArtist(artist)
        }

        private static func normalizedArtist(_ artist: String) -> String {
            SongNormalization.text(SongNormalization.humanReadable(artist))
        }
    }

    private(set) var moreLikeSongs: [String: SongPreference] = [:]
    private(set) var lessLikeSongs: [String: SongPreference] = [:]
    private(set) var excludedArtists: [String: ArtistPreference] = [:]

    var excludedArtistNames: [String] {
        excludedArtists.values.map(\.artist).sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
    }

    var isEmpty: Bool {
        moreLikeSongs.isEmpty && lessLikeSongs.isEmpty && excludedArtists.isEmpty
    }

    /// Also true when an excluded artist shares the credit: "Lead feat. Guest" is by both.
    func isArtistExcluded(_ artist: String) -> Bool {
        !excludedKeys(in: artist).isEmpty
    }

    private func excludedKeys(in credit: String) -> [String] {
        guard !excludedArtists.isEmpty else { return [] }
        let parsed = RecommendationEngine.parseArtistCredit(credit)
        // "and" and "with" are left alone: they are part of too many names.
        let isList = credit.contains { "&,،".contains($0) }
        return Set(([credit] + parsed.explicitArtists + (isList ? parsed.fallbackArtists : [])).map(artistKey))
            .filter { excludedArtists[$0] != nil }
    }

    /// Who is meant when a song's artist is excluded: the first of several, but a band's whole name.
    static func artistToExclude(from credit: String) -> String {
        let parsed = RecommendationEngine.parseArtistCredit(credit)
        if parsed.isExplicitCollaboration { return parsed.explicitArtists[0] }
        return credit.contains("&") ? credit : RecommendationEngine.leadArtist(credit)
    }

    func allowsAutomaticRecommendation(_ identity: SongIdentity) -> Bool {
        !isArtistExcluded(identity.artist)
    }

    func scoreAdjustment(for identity: SongIdentity) -> Double {
        let key = identity.cacheKey
        let candidateArtistKey = artistKey(identity.artist)
        var adjustment = 0.0

        if moreLikeSongs[key] != nil {
            adjustment += 0.06
        }
        if moreLikeSongs.values.contains(where: { $0.artistKey == candidateArtistKey }) {
            adjustment += 0.025
        }
        if lessLikeSongs[key] != nil {
            adjustment -= 0.35
        }
        if lessLikeSongs.values.contains(where: { $0.artistKey == candidateArtistKey }) {
            adjustment -= 0.08
        }
        return adjustment
    }

    mutating func record(_ action: RecommendationFeedbackAction, identity: SongIdentity) {
        let preference = SongPreference(identity: identity)
        switch action {
        case .moreLikeThis:
            lessLikeSongs.removeValue(forKey: preference.identityKey)
            moreLikeSongs[preference.identityKey] = preference
        case .lessLikeThis:
            moreLikeSongs.removeValue(forKey: preference.identityKey)
            lessLikeSongs[preference.identityKey] = preference
        case .dontRecommendArtist:
            let preference = ArtistPreference(artist: identity.artist)
            guard !preference.artistKey.isEmpty else { return }
            excludedArtists[preference.artistKey] = preference
        }
    }

    mutating func removeExcludedArtist(_ artist: String) {
        if excludedArtists.removeValue(forKey: artistKey(artist)) == nil {
            for key in excludedKeys(in: artist) { excludedArtists.removeValue(forKey: key) }
        }
    }

    mutating func clearExcludedArtists() {
        excludedArtists = [:]
    }

    mutating func clearAll() {
        moreLikeSongs = [:]
        lessLikeSongs = [:]
        excludedArtists = [:]
    }

    func normalized() -> RecommendationFeedbackSnapshot {
        var result = RecommendationFeedbackSnapshot()
        for preference in moreLikeSongs.values {
            result.record(
                .moreLikeThis,
                identity: SongIdentity(artist: preference.artist, title: preference.title)
            )
        }
        for preference in lessLikeSongs.values {
            result.record(
                .lessLikeThis,
                identity: SongIdentity(artist: preference.artist, title: preference.title)
            )
        }
        for preference in excludedArtists.values {
            result.record(
                .dontRecommendArtist,
                identity: SongIdentity(artist: preference.artist, title: "")
            )
        }
        return result
    }

    private func artistKey(_ artist: String) -> String {
        SongNormalization.text(SongNormalization.humanReadable(artist))
    }
}

@MainActor
final class RecommendationFeedbackStore: ObservableObject {
    /// Hosted test runs get a separate, clean domain, so no test can read or erase the listener's real feedback. Not limited
    /// to DEBUG: device validation also runs optimized builds.
    static let shared: RecommendationFeedbackStore = {
        guard NSClassFromString("XCTestCase") != nil else { return RecommendationFeedbackStore() }
        let suite = "ShaudiTests.feedback"
        UserDefaults.standard.removePersistentDomain(forName: suite)
        return RecommendationFeedbackStore(defaults: UserDefaults(suiteName: suite)!)
    }()

    @Published private(set) var snapshot: RecommendationFeedbackSnapshot

    private let defaults: UserDefaults
    private let storageKey: String

    init(
        defaults: UserDefaults = .standard,
        storageKey: String = "shaudi.recommendations.feedback.v1"
    ) {
        self.defaults = defaults
        self.storageKey = storageKey
        if
            let data = defaults.data(forKey: storageKey),
            let stored = try? JSONDecoder().decode(
                RecommendationFeedbackSnapshot.self,
                from: data
            )
        {
            snapshot = stored.normalized()
        } else {
            snapshot = RecommendationFeedbackSnapshot()
        }
    }

    func record(_ action: RecommendationFeedbackAction, identity: SongIdentity) {
        if action == .dontRecommendArtist {
            let artist = RecommendationFeedbackSnapshot.artistToExclude(from: identity.artist)
            snapshot.record(action, identity: SongIdentity(artist: artist, title: identity.title))
        } else {
            snapshot.record(action, identity: identity)
        }
        persist()
    }

    func removeExcludedArtist(_ artist: String) {
        snapshot.removeExcludedArtist(artist)
        persist()
    }

    func clearExcludedArtists() {
        snapshot.clearExcludedArtists()
        persist()
    }

    func clearAll() {
        snapshot.clearAll()
        persist()
    }

    func replace(with newSnapshot: RecommendationFeedbackSnapshot) {
        snapshot = newSnapshot.normalized()
        persist()
    }

    func merge(with incoming: RecommendationFeedbackSnapshot) {
        let normalized = incoming.normalized()
        for (key, pref) in normalized.moreLikeSongs where snapshot.moreLikeSongs[key] == nil && snapshot.lessLikeSongs[key] == nil {
            snapshot.record(.moreLikeThis, identity: SongIdentity(artist: pref.artist, title: pref.title))
        }
        for (key, pref) in normalized.lessLikeSongs where snapshot.lessLikeSongs[key] == nil && snapshot.moreLikeSongs[key] == nil {
            snapshot.record(.lessLikeThis, identity: SongIdentity(artist: pref.artist, title: pref.title))
        }
        for (key, pref) in normalized.excludedArtists where snapshot.excludedArtists[key] == nil {
            snapshot.record(.dontRecommendArtist, identity: SongIdentity(artist: pref.artist, title: ""))
        }
        persist()
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(snapshot) else {
            return
        }
        defaults.set(data, forKey: storageKey)
    }
}
