//
//  YouTubeMetadataClient.swift
//  Shaudi
//

import Foundation

struct YouTubeMetadata {
    let title: String
    let channelTitle: String?
    let thumbnailURL: URL?
    let duration: TimeInterval?

    init(
        title: String,
        channelTitle: String?,
        thumbnailURL: URL?,
        duration: TimeInterval?
    ) {
        self.title = MusicMetadataText.decoded(title)
        self.channelTitle = channelTitle.map(MusicMetadataText.decoded)
        self.thumbnailURL = thumbnailURL
        self.duration = duration
    }
}

nonisolated struct YouTubeSearchResult: Identifiable, Hashable, Sendable {
    let youtubeVideoID: String
    let title: String
    let channelTitle: String
    let thumbnailURL: URL?
    let duration: TimeInterval?
    let snippetDescription: String?
    let isLiveBroadcast: Bool
    /// What a music service would show, computed once from the original title and channel above (never from the network).
    let cleanedTitle: String
    let cleanedArtist: String

    var id: String {
        youtubeVideoID
    }

    /// The same result with the length YouTube reports for it.
    func withDuration(_ duration: TimeInterval?) -> YouTubeSearchResult {
        YouTubeSearchResult(
            youtubeVideoID: youtubeVideoID, title: title, channelTitle: channelTitle, thumbnailURL: thumbnailURL,
            duration: duration, snippetDescription: snippetDescription, isLiveBroadcast: isLiveBroadcast
        )
    }

    init(
        youtubeVideoID: String,
        title: String,
        channelTitle: String,
        thumbnailURL: URL?
    ) {
        self.init(
            youtubeVideoID: youtubeVideoID,
            title: title,
            channelTitle: channelTitle,
            thumbnailURL: thumbnailURL,
            duration: nil,
            snippetDescription: nil,
            isLiveBroadcast: false
        )
    }

    init(
        youtubeVideoID: String,
        title: String,
        channelTitle: String,
        thumbnailURL: URL?,
        duration: TimeInterval?,
        snippetDescription: String? = nil,
        isLiveBroadcast: Bool = false
    ) {
        self.youtubeVideoID = youtubeVideoID
        self.title = MusicMetadataText.decoded(title)
        self.channelTitle = MusicMetadataText.decoded(channelTitle)
        self.thumbnailURL = thumbnailURL
        self.duration = duration
        self.snippetDescription = snippetDescription.map(MusicMetadataText.decoded)
        self.isLiveBroadcast = isLiveBroadcast
        let cleaned = MusicMetadataNormalizer.normalize(title: self.title, channel: self.channelTitle)
        self.cleanedTitle = cleaned.title
        self.cleanedArtist = cleaned.artist ?? self.channelTitle
    }
}

nonisolated struct YouTubeSearchPage: Sendable {
    let results: [YouTubeSearchResult]
    let nextPageToken: String?
}

struct YouTubeMetadataClient {
    enum ClientError: LocalizedError {
        case missingAPIKey
        case missingBundleIdentifier
        case invalidResponse
        case network(String)
        case api(String)
        case keyDenied(String)
        case quotaExceeded
        case malformedResponse
        case videoUnavailable

        /// The Data API answered but did not serve the request. It can be temporary, so no refusal is ever remembered.
        var isRefusal: Bool {
            switch self {
            case .missingAPIKey, .keyDenied, .api, .quotaExceeded: return true
            default: return false
            }
        }

        /// The key cannot be used at all. A spent quota, "slow down" or a suspension is different: that limit is YouTube's
        /// to lift, and no other source may be used to get around it.
        var isUnusableKey: Bool {
            switch self {
            case .missingAPIKey, .keyDenied: return true
            default: return false
            }
        }

        var errorDescription: String? {
            switch self {
            case .missingAPIKey:
                return "YouTube metadata is unavailable because YOUTUBE_API_KEY is not configured. Add it to the local Secrets.xcconfig file."
            case .missingBundleIdentifier:
                return "YouTube metadata is unavailable because the app bundle identifier could not be determined."
            case .invalidResponse:
                return "YouTube returned an invalid response. Please try again."
            case .network(let message):
                return "Could not reach YouTube: \(message)"
            case .api(let message), .keyDenied(let message):
                return "YouTube could not provide metadata: \(message)"
            case .quotaExceeded:
                return "YouTube Data API search quota is unavailable."
            case .malformedResponse:
                return "YouTube returned metadata in an unexpected format."
            case .videoUnavailable:
                return "This video is unavailable or was not returned by YouTube."
            }
        }
    }

    private static let maxVideosBatchSize = 50
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func search(query: String, pageToken: String? = nil) async throws -> YouTubeSearchPage {
        var queryItems = [
            URLQueryItem(name: "part", value: "snippet"),
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "type", value: "video"),
            URLQueryItem(name: "maxResults", value: "15"),
            URLQueryItem(
                name: "fields",
                value: "nextPageToken,items(id/videoId,snippet(title,channelTitle,description,liveBroadcastContent,thumbnails(default(url),medium(url),high(url))))"
            )
        ]

        if let pageToken, !pageToken.isEmpty {
            queryItems.append(URLQueryItem(name: "pageToken", value: pageToken))
        }

        let data = try await request(endpoint: "search", queryItems: queryItems)
        let decodedResponse: SearchResponse

        do {
            decodedResponse = try JSONDecoder().decode(SearchResponse.self, from: data)
        } catch {
            throw ClientError.malformedResponse
        }

        var seenVideoIDs = Set<String>()
        let results = decodedResponse.items.compactMap { item -> YouTubeSearchResult? in
            let videoID = item.id?.videoId?.trimmingCharacters(
                in: .whitespacesAndNewlines
            ) ?? ""
            let title = item.snippet?.title?.trimmingCharacters(
                in: .whitespacesAndNewlines
            ) ?? ""
            let channelTitle = item.snippet?.channelTitle?.trimmingCharacters(
                in: .whitespacesAndNewlines
            ) ?? ""

            guard
                videoID.range(
                    of: #"^[A-Za-z0-9_-]{11}$"#,
                    options: .regularExpression
                ) != nil,
                !title.isEmpty,
                !channelTitle.isEmpty,
                seenVideoIDs.insert(videoID).inserted
            else {
                return nil
            }

            let description = item.snippet?.description?.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            let broadcast = item.snippet?.liveBroadcastContent?.lowercased() ?? "none"

            return YouTubeSearchResult(
                youtubeVideoID: videoID,
                title: title,
                channelTitle: channelTitle,
                thumbnailURL: item.snippet?.thumbnails?.preferredURL,
                duration: nil,
                snippetDescription: description?.isEmpty == false ? description : nil,
                isLiveBroadcast: broadcast == "live" || broadcast == "upcoming"
            )
        }

        return YouTubeSearchPage(
            results: await withDurations(results),
            nextPageToken: decodedResponse.nextPageToken
        )
    }

    /// What Search shows: the Data API, or, when the key is denied or missing, the keyless search recommendations already
    /// use, so one bad credential cannot take Search away. A quota or rate limit ends the search instead. The fallback is one
    /// request with no further pages, and goes through the resolver, so it stays inside the same 403/429 circuit breaker.
    func searchWithFallback(query: String, pageToken: String? = nil) async throws -> YouTubeSearchPage {
        do {
            return try await search(query: query, pageToken: pageToken)
        } catch let error as ClientError where error.isUnusableKey && pageToken == nil {
            let resolver = await YouTubeRecommendationResolver(
                structuredSearchClient: YouTubeStructuredSearchClient(session: session), dataAPIClient: self
            )
            let results = try await resolver.primaryResults(query: query)
            guard !results.isEmpty else { throw error }
            // These rows are catalogue songs credited to their artist, whose channel the Data API names "Artist - Topic".
            // Everything downstream trusts that name as the artist and a bare one only as an uploader.
            let songs = results.map {
                YouTubeSearchResult(
                    youtubeVideoID: $0.youtubeVideoID, title: $0.title, channelTitle: "\($0.channelTitle) - Topic",
                    thumbnailURL: $0.thumbnailURL, duration: $0.duration
                )
            }
            return YouTubeSearchPage(results: songs, nextPageToken: nil)
        }
    }

    /// `search.list` carries no length. One batched `videos.list` (a single quota unit) for the whole page supplies it,
    /// so videos over ten minutes can be set aside. If it fails the page is returned as it was: a length that is unknown
    /// is never a reason to hide a result.
    private func withDurations(_ results: [YouTubeSearchResult]) async -> [YouTubeSearchResult] {
        guard !results.isEmpty else { return results }
        var seen = Set<String>()
        let uniqueIDs = results.map(\.youtubeVideoID).filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !uniqueIDs.isEmpty else { return results }
        do {
            var seconds: [String: TimeInterval] = [:]
            for start in stride(from: 0, to: uniqueIDs.count, by: Self.maxVideosBatchSize) {
                try Task.checkCancellation()
                let batch = Array(uniqueIDs[start..<min(start + Self.maxVideosBatchSize, uniqueIDs.count)])
                let data = try await request(endpoint: "videos", queryItems: [
                    URLQueryItem(name: "part", value: "contentDetails"),
                    URLQueryItem(name: "id", value: batch.joined(separator: ",")),
                    URLQueryItem(name: "maxResults", value: String(batch.count)),
                    URLQueryItem(name: "fields", value: "items(id,contentDetails(duration))")
                ])
                let response = try JSONDecoder().decode(VideosResponse.self, from: data)
                for item in response.items {
                    if let value = item.contentDetails?.duration.flatMap(YouTubeDuration.seconds(from:)) {
                        seconds[item.id] = value
                    }
                }
            }
            return results.map { seconds[$0.youtubeVideoID].map($0.withDuration) ?? $0 }
        } catch {
            return results
        }
    }

    func metadata(for videoID: String) async throws -> YouTubeMetadata {
        let data = try await request(endpoint: "videos", queryItems: [
            URLQueryItem(name: "part", value: "snippet,contentDetails"),
            URLQueryItem(name: "id", value: videoID),
            URLQueryItem(
                name: "fields",
                value: "items(id,snippet(title,channelTitle,thumbnails(default(url),medium(url),high(url),standard(url),maxres(url))),contentDetails(duration))"
            )
        ])

        let decodedResponse: VideosResponse

        do {
            decodedResponse = try JSONDecoder().decode(VideosResponse.self, from: data)
        } catch {
            throw ClientError.malformedResponse
        }

        guard let item = decodedResponse.items.first else {
            throw ClientError.videoUnavailable
        }

        guard item.id == videoID else {
            throw ClientError.malformedResponse
        }

        let title = item.snippet?.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty else {
            throw ClientError.malformedResponse
        }

        let channelTitle = item.snippet?.channelTitle?.trimmingCharacters(in: .whitespacesAndNewlines)

        return YouTubeMetadata(
            title: title,
            channelTitle: channelTitle?.isEmpty == false ? channelTitle : nil,
            thumbnailURL: item.snippet?.thumbnails?.preferredURL,
            duration: item.contentDetails?.duration.flatMap(YouTubeDuration.seconds(from:))
        )
    }

    /// Batches up to 50 video IDs per YouTube Data API v3 `videos.list` request (1 quota unit per batch).
    func metadata(for videoIDs: [String]) async throws -> [String: YouTubeMetadata] {
        var seen = Set<String>()
        let uniqueIDs = videoIDs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !uniqueIDs.isEmpty else { return [:] }

        var results: [String: YouTubeMetadata] = [:]
        for start in stride(from: 0, to: uniqueIDs.count, by: Self.maxVideosBatchSize) {
            try Task.checkCancellation()
            let batch = Array(uniqueIDs[start..<min(start + Self.maxVideosBatchSize, uniqueIDs.count)])
            let data = try await request(endpoint: "videos", queryItems: [
                URLQueryItem(name: "part", value: "snippet,contentDetails"),
                URLQueryItem(name: "id", value: batch.joined(separator: ",")),
                URLQueryItem(
                    name: "fields",
                    value: "items(id,snippet(title,channelTitle,thumbnails(default(url),medium(url),high(url),standard(url),maxres(url))),contentDetails(duration))"
                )
            ])

            let decodedResponse: VideosResponse
            do {
                decodedResponse = try JSONDecoder().decode(VideosResponse.self, from: data)
            } catch {
                throw ClientError.malformedResponse
            }

            for item in decodedResponse.items {
                let id = item.id.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !id.isEmpty,
                      let title = item.snippet?.title?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !title.isEmpty else {
                    continue
                }
                let channelTitle = item.snippet?.channelTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
                results[id] = YouTubeMetadata(
                    title: title,
                    channelTitle: channelTitle?.isEmpty == false ? channelTitle : nil,
                    thumbnailURL: item.snippet?.thumbnails?.preferredURL,
                    duration: item.contentDetails?.duration.flatMap(YouTubeDuration.seconds(from:))
                )
            }
        }
        return results
    }

    private func request(endpoint: String, queryItems: [URLQueryItem]) async throws -> Data {
        let apiKey = try apiKey()

        guard let bundleIdentifier = Bundle.main.bundleIdentifier, !bundleIdentifier.isEmpty else {
            throw ClientError.missingBundleIdentifier
        }

        var components = URLComponents(
            string: "https://www.googleapis.com/youtube/v3/\(endpoint)"
        )
        components?.queryItems = queryItems + [URLQueryItem(name: "key", value: apiKey)]

        guard let url = components?.url else {
            throw ClientError.invalidResponse
        }

        var request = URLRequest(url: url)
        request.setValue(bundleIdentifier, forHTTPHeaderField: "X-Ios-Bundle-Identifier")

        let data: Data
        let response: URLResponse

        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ClientError.network(error.localizedDescription)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ClientError.invalidResponse
        }

        guard (200..<300).contains(httpResponse.statusCode) else {
            let apiError = try? JSONDecoder().decode(APIErrorEnvelope.self, from: data).error
            if apiError?.isQuotaExceeded == true {
                throw ClientError.quotaExceeded
            }
            if let apiError, apiError.deniesKey {
                throw ClientError.keyDenied(apiError.message)
            }
            throw ClientError.api(apiError?.message ?? "HTTP \(httpResponse.statusCode)")
        }

        return data
    }

    private func apiKey() throws -> String {
        let value = (Bundle.main.object(forInfoDictionaryKey: "YOUTUBE_API_KEY") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard
            let value,
            !value.isEmpty,
            !value.contains("$(YOUTUBE_API_KEY)")
        else {
            throw ClientError.missingAPIKey
        }

        return value
    }
}

enum YouTubeDuration {
    static func seconds(from value: String) -> TimeInterval? {
        let pattern = #"^P(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+(?:\.\d+)?)S)?)?$"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else {
            return nil
        }

        let fullRange = NSRange(value.startIndex..<value.endIndex, in: value)
        guard let match = expression.firstMatch(in: value, range: fullRange) else {
            return nil
        }

        var foundComponent = false

        func component(at index: Int) -> Double {
            let range = match.range(at: index)
            guard range.location != NSNotFound, let swiftRange = Range(range, in: value) else {
                return 0
            }

            foundComponent = true
            return Double(value[swiftRange]) ?? 0
        }

        let days = component(at: 1)
        let hours = component(at: 2)
        let minutes = component(at: 3)
        let seconds = component(at: 4)

        guard foundComponent else {
            return nil
        }

        return days * 86_400 + hours * 3_600 + minutes * 60 + seconds
    }

    static func formatted(_ duration: TimeInterval) -> String {
        let totalSeconds = max(0, Int(duration.rounded()))
        let hours = totalSeconds / 3_600
        let minutes = (totalSeconds % 3_600) / 60
        let seconds = totalSeconds % 60

        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }

        return String(format: "%d:%02d", minutes, seconds)
    }
}

private struct VideosResponse: Decodable {
    let items: [VideoItem]
}

private struct SearchResponse: Decodable {
    let nextPageToken: String?
    let items: [SearchItem]
}

private struct SearchItem: Decodable {
    let id: SearchItemID?
    let snippet: SearchSnippet?
}

private struct SearchItemID: Decodable {
    let videoId: String?
}

private struct SearchSnippet: Decodable {
    let title: String?
    let channelTitle: String?
    let description: String?
    let liveBroadcastContent: String?
    let thumbnails: Thumbnails?
}

private struct VideoItem: Decodable {
    let id: String
    let snippet: Snippet?
    let contentDetails: ContentDetails?
}

private struct Snippet: Decodable {
    let title: String?
    let channelTitle: String?
    let thumbnails: Thumbnails?
}

private struct Thumbnails: Decodable {
    let `default`: Thumbnail?
    let medium: Thumbnail?
    let high: Thumbnail?
    let standard: Thumbnail?
    let maxres: Thumbnail?

    var preferredURL: URL? {
        [maxres, standard, high, medium, `default`]
            .compactMap(\.self)
            .compactMap { URL(string: $0.url) }
            .first
    }
}

private struct Thumbnail: Decodable {
    let url: String
}

private struct ContentDetails: Decodable {
    let duration: String?
}

private struct APIErrorEnvelope: Decodable {
    let error: APIError
}

private struct APIError: Decodable {
    let message: String
    let errors: [APIErrorDetail]?
    let details: [APIErrorInfo]?

    var isQuotaExceeded: Bool {
        message.localizedCaseInsensitiveContains("quota")
            || errors?.contains(where: {
                $0.reason == "quotaExceeded" || $0.reason == "dailyLimitExceeded"
            }) == true
    }

    /// Named reasons only, so anything unfamiliar counts as a limit rather than as a bad key.
    var deniesKey: Bool {
        details?.contains(where: {
            $0.reason == "ACCESS_DENIED" || $0.reason == "SERVICE_DISABLED" || $0.reason?.hasPrefix("API_KEY_") == true
        }) == true
    }
}

private struct APIErrorDetail: Decodable {
    let reason: String
}

private struct APIErrorInfo: Decodable {
    let reason: String?
}
