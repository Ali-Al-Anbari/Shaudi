import XCTest
@testable import Shaudi

final class QueryCorrectionTests: XCTestCase {
    private static let artists: [(String, String, Int)] = [
        ("Radiohead", "radiohead", 6883), ("Tame Impala", "tame impala", 5765), ("Kendrick Lamar", "kendrick lamar", 4886),
        ("Beyoncé", "beyonce", 2255), ("Coldplay", "coldplay", 5203), ("Imagine Dragons", "imagine dragons", 2900),
        ("Khaled", "khaled", 900), ("Khalid", "khalid", 800), ("Alicia Keys", "alicia keys", 1500), ("Alicia Kays", "alicia kays", 700)
    ]
    private var entries: [Character: [QueryLexiconEntry]] {
        var buckets: [Character: [QueryLexiconEntry]] = [:]
        for (display, folded, weight) in Self.artists { buckets[folded.first!, default: []].append(QueryLexiconEntry(folded: folded, display: display, weight: weight)) }
        return buckets
    }
    private func correct(_ query: String, known: Set<String> = []) -> String? {
        let names = Set(Self.artists.map(\.1)).union(known)
        return QueryCorrector.correct(query, entries: entries) { names.contains($0) }?.corrected
    }

    func testConfidentTyposAreCorrected() {
        XCTAssertEqual(correct("radiohed"), "Radiohead")
        XCTAssertEqual(correct("tame impla"), "Tame Impala")
        XCTAssertEqual(correct("kendrik lamar"), "Kendrick Lamar")
        XCTAssertEqual(correct("coldplya"), "Coldplay", "a swapped pair of letters")
        XCTAssertEqual(correct("beyonse"), "Beyoncé")
        XCTAssertEqual(correct("imagin dragons"), "Imagine Dragons")
    }

    func testOnlyTheArtistWordsChangeAndTheRestIsKept() {
        XCTAssertEqual(correct("Dracula tame impla"), "Dracula Tame Impala")
        XCTAssertEqual(correct("tame impla  dracula remix"), "Tame Impala dracula remix")
    }

    func testKnownNamesObscureArtistsAndUnusualQueriesAreLeftAlone() {
        XCTAssertNil(correct("radiohead"), "already right")
        XCTAssertNil(correct("kendrick lamar humble"), "a known artist inside the query")
        XCTAssertNil(correct("radiohed", known: ["radiohed"]), "an obscure real artist, or a library artist, is never overridden")
        XCTAssertNil(correct("kamal haddad"), "nothing close")
        XCTAssertNil(correct("hotline bling"))
        XCTAssertNil(correct("xyzzy plugh"))
    }

    func testUnfinishedNamesAreNotCorrected() {
        XCTAssertNil(correct("radiohe"), "still typing")
        XCTAssertNil(correct("tame impal"), "still typing")
        XCTAssertNil(correct("imagine drago"))
    }

    func testAmbiguousShortAndSpecialQueriesAreLeftAlone() {
        XCTAssertNil(correct("khalod"), "Khaled and Khalid are about as well known")
        XCTAssertNil(correct("coldpl"), "too short to trust")
        XCTAssertNil(correct("“radiohed”"), "quoted: exactly as typed")
        XCTAssertNil(correct("https://youtu.be/radiohed"))
        XCTAssertNil(correct("راديوهيد"), "Arabic is never rewritten")
    }

    @MainActor
    func testReturnDoesNotRepeatARequestThatIsOnItsWay() async {
        var sent = 0
        let song = YouTubeSearchResult(youtubeVideoID: "radio111111", title: "Creep", channelTitle: "Radiohead - Topic", thumbnailURL: nil, duration: 240)
        let vm = SearchViewModel(
            searchOperation: { _, _ in
                sent += 1
                try await Task.sleep(for: .milliseconds(200))
                return YouTubeSearchPage(results: [song], nextPageToken: nil)
            },
            knowledgeProvider: { .none },
            correctionProvider: { _ in nil }
        )
        vm.query = "creep"
        async let first: Void = vm.searchNow()
        async let second: Void = vm.searchNow()
        _ = await (first, second)
        XCTAssertEqual(sent, 1)
        XCTAssertTrue(vm.hasAnyResults)
        XCTAssertFalse(vm.isLoading)
    }

    @MainActor
    func testOnlineSearchSendsOneCorrectedRequestAndTheOriginalOnlyOnRequest() async {
        var sent: [(String, String?)] = []
        let song = YouTubeSearchResult(youtubeVideoID: "radio111111", title: "Creep", channelTitle: "Radiohead - Topic", thumbnailURL: nil, duration: 240)
        let page = YouTubeSearchPage(results: [song], nextPageToken: "next")
        let vm = SearchViewModel(
            searchOperation: { query, token in sent.append((query, token)); return page },
            knowledgeProvider: { .none },
            correctionProvider: { query in query == "radiohed" ? QueryCorrection(original: query, corrected: "Radiohead") : nil }
        )
        vm.query = "radiohed"
        await vm.searchNow()
        XCTAssertEqual(sent.map(\.0), ["Radiohead"], "one request, with the corrected words")
        XCTAssertEqual(vm.correction, QueryCorrection(original: "radiohed", corrected: "Radiohead"))

        vm.searchDeeper()
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(sent.map(\.0), ["Radiohead", "Radiohead"], "pagination continues the corrected search")

        vm.searchOriginal()
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(sent.map(\.0), ["Radiohead", "Radiohead", "radiohed"], "the original is searched once, only because the listener asked")
        XCTAssertNil(vm.correction)

        vm.query = "something else"
        await vm.searchNow()
        XCTAssertNil(vm.correction)
        XCTAssertEqual(sent.count, 4)
    }
}
