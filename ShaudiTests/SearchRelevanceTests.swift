//
//  SearchRelevanceTests.swift
//  ShaudiTests
//

import Foundation
import XCTest
@testable import Shaudi

final class SearchRelevanceTests: XCTestCase {

    private func item(
        id: String,
        title: String,
        channel: String,
        desc: String? = nil,
        live: Bool = false
    ) -> YouTubeSearchResult {
        YouTubeSearchResult(
            youtubeVideoID: id,
            title: title,
            channelTitle: channel,
            thumbnailURL: nil,
            duration: nil,
            snippetDescription: desc,
            isLiveBroadcast: live
        )
    }

    // MARK: Non-Music Filtering

    func testFiltersNonMusicVideosAndRetainsThemWithReason() {
        let input = [
            item(id: "gossip11111", title: "🚨 KANYE WEST GOES BERSERK ON KRIS JENNER… DARK PAST", channel: "Hustl"),
            item(id: "react111111", title: "50 Cent's Reaction To \"Not Like Us\" by Kendrick Lamar", channel: "BigBoyTV Plus", desc: "This Episode is a special part..."),
            item(id: "review11111", title: "Frank Ocean - Blonde ALBUM REVIEW", channel: "theneedledrop"),
            item(id: "tutor111111", title: "NOT LIKE US - Easy piano tutorial Kendrick Lamar", channel: "Shown The Way Piano"),
            item(id: "expl1111111", title: "Kendrick Lamar's \"Not Like Us\" explained line by line", channel: "Touré"),
            item(id: "live1111111", title: "24/7 Hip Hop Stream", channel: "LiveStreams", live: true),
            item(id: "song1111111", title: "Kanye West - Can't Tell Me Nothing", channel: "KanyeWestVEVO")
        ]

        let outcome = SearchRelevanceFilter.process(query: "kanye west", results: input)
        XCTAssertEqual(outcome.rankedResults.map(\.youtubeVideoID), ["song1111111"])
        XCTAssertEqual(outcome.filteredResults.count, 6)
        XCTAssertEqual(outcome.nonMusicCount, 6)
        XCTAssertEqual(outcome.cleanVersionCount, 0)
        XCTAssertTrue(outcome.filteredResults.allSatisfy { $0.reason == .nonMusic })
    }

    func testRespectsExplicitUserNonMusicIntent() {
        let input = [
            item(id: "rev11111111", title: "Frank Ocean - Blonde ALBUM REVIEW", channel: "theneedledrop"),
            item(id: "song1111111", title: "Nights", channel: "Frank Ocean - Topic")
        ]
        let outcome = SearchRelevanceFilter.process(query: "frank ocean blonde album review", results: input)
        XCTAssertEqual(outcome.filteredResults.count, 0)
        XCTAssertEqual(outcome.rankedResults.count, 2)
    }

    // MARK: Clean / Censored Filtering & False-Positive Traps

    func testFiltersCleanAndEditedRecordingsByDefault() {
        let input = [
            item(id: "clean111111", title: "Travis Scott - SICKO MODE (Clean - Lyrics) ft. Drake", channel: "Polar Records"),
            item(id: "edit1111111", title: "A Milli (Album Version (Edited))", channel: "Lil Wayne - Topic"),
            item(id: "desc1111111", title: "Nujabes - Feather", channel: "SakaMoto", desc: "I edit songs into clean versions for my own use."),
            item(id: "chan1111111", title: "Kendrick Lamar - HUMBLE.", channel: "Clean Rap Weekly"),
            item(id: "studio11111", title: "SICKO MODE", channel: "Travis Scott - Topic", desc: "Provided to YouTube by Cactus Jack / Epic")
        ]

        let outcome = SearchRelevanceFilter.process(query: "travis scott sicko mode", results: input)
        XCTAssertEqual(outcome.rankedResults.map(\.youtubeVideoID), ["studio11111"])
        XCTAssertEqual(outcome.cleanVersionCount, 4)
        XCTAssertTrue(outcome.filteredResults.allSatisfy { $0.reason == .cleanVersion })
    }

    func testPreservesSongsLiterallyTitledCleanOrRadioAndNaturallyNonExplicitMusic() {
        let cleanTitleResults = [
            item(id: "ts111111111", title: "Clean", channel: "Taylor Swift - Topic", desc: "Provided to YouTube by Republic Records"),
            item(id: "ts222222222", title: "Taylor Swift - Clean (Taylor's Version) (Lyric Video)", channel: "Taylor Swift")
        ]
        let cleanOutcome = SearchRelevanceFilter.process(query: "taylor swift clean", results: cleanTitleResults)
        XCTAssertEqual(cleanOutcome.filteredResults.count, 0)
        XCTAssertEqual(cleanOutcome.rankedResults.count, 2)

        let radioTitleResults = [
            item(id: "lr111111111", title: "Radio", channel: "Lana Del Rey - Topic", desc: "Provided to YouTube by Universal Music Group"),
            item(id: "lr222222222", title: "Lana Del Rey - Radio (Lyrics)", channel: "Unique Sound")
        ]
        let radioOutcome = SearchRelevanceFilter.process(query: "lana del rey radio", results: radioTitleResults)
        XCTAssertEqual(radioOutcome.filteredResults.count, 0)
        XCTAssertEqual(radioOutcome.rankedResults.first?.youtubeVideoID, "lr111111111")

        let nonExplicit = [
            item(id: "ad111111111", title: "Adele - Hello (Official Music Video)", channel: "Adele"),
            item(id: "fz111111111", title: "Konna Netlaka", channel: "Fairuz - Topic", desc: "Provided to YouTube by Modissa")
        ]
        XCTAssertEqual(SearchRelevanceFilter.process(query: "adele hello", results: nonExplicit).filteredResults.count, 0)
    }

    func testExplicitUserCleanQueryPreservesAndRanksCleanVersionFirst() {
        let input = [
            item(id: "exp11111111", title: "HUMBLE.", channel: "Kendrick Lamar - Topic", desc: "Provided to YouTube by UMG"),
            item(id: "cln11111111", title: "Kendrick Lamar - Humble (Clean Lyrics)", channel: "nolo8w")
        ]
        let outcome = SearchRelevanceFilter.process(query: "kendrick lamar humble clean", results: input)
        XCTAssertEqual(outcome.filteredResults.count, 0)
        XCTAssertEqual(outcome.rankedResults.first?.youtubeVideoID, "cln11111111")
    }

    // MARK: Underground, Unreleased & Ranking Quality

    func testPreservesUnreleasedUndergroundAndObscureMusicWithoutPenalty() {
        let input = [
            item(id: "snip1111111", title: "Playboi Carti - Cancun (60 FPS Snippet)", channel: "yo"),
            item(id: "full1111111", title: "Playboi Carti - Cancun (Unreleased)", channel: "vault uploads"),
            item(id: "react222222", title: "Canadian Girls React to Playboi Carti Cancun (Unreleased)", channel: "alexdiiane")
        ]
        let outcome = SearchRelevanceFilter.process(query: "playboi carti cancun unreleased", results: input)
        XCTAssertEqual(outcome.rankedResults.map(\.youtubeVideoID), ["full1111111", "snip1111111"])
        XCTAssertEqual(outcome.filteredResults.map(\.result.youtubeVideoID), ["react222222"])
    }

    func testRanksStrongStudioMatchesAboveLyricsDerivativesAndUnwantedAcoustic() {
        let knowledge = SearchLocalKnowledge(
            isKnownArtist: { SongNormalization.text($0) == "radiohead" },
            isKnownRecording: { SongNormalization.text($0) == "radiohead" && SongNormalization.baseTitle($1) == "creep" }
        )
        let input = [
            item(id: "lyr11111111", title: "Radiohead - Creep (Lyrics)", channel: "LyricsZone"),
            item(id: "slw11111111", title: "Radiohead - Creep (Slowed + Reverb)", channel: "vibes"),
            item(id: "aco11111111", title: "Creep (Acoustic)", channel: "Radiohead - Topic"),
            item(id: "std11111111", title: "Radiohead - Creep", channel: "Radiohead")
        ]
        let outcome = SearchRelevanceFilter.process(query: "radiohead creep", results: input, knowledge: knowledge)
        XCTAssertEqual(outcome.rankedResults.first?.youtubeVideoID, "std11111111")
        XCTAssertEqual(outcome.rankedResults.last?.youtubeVideoID, "slw11111111")
    }

    // MARK: SearchViewModel Integration (Zero Extra API Calls on Reveal & Cache)

    @MainActor
    func testSearchViewModelExposesFilteredResultsAndRevealsWithZeroExtraNetworkCalls() async {
        var callCount = 0
        let page1 = YouTubeSearchPage(
            results: [
                item(id: "gossip11111", title: "Kanye West Goes Berserk... You Won't Believe This", channel: "DramaNews"),
                item(id: "clean111111", title: "Kanye West - Stronger (Clean Version)", channel: "CleanEdits"),
                item(id: "song1111111", title: "Stronger", channel: "Kanye West - Topic", desc: "Provided to YouTube by UMG")
            ],
            nextPageToken: "page2"
        )

        let vm = SearchViewModel(
            searchOperation: { _, _ in
                callCount += 1
                return page1
            },
            knowledgeProvider: { .none }
        )

        vm.query = "kanye west stronger"
        await vm.searchNow()

        XCTAssertEqual(callCount, 1)
        XCTAssertEqual(vm.results.map(\.youtubeVideoID), ["song1111111"])
        XCTAssertEqual(vm.filteredResults.count, 2)
        XCTAssertEqual(vm.nonMusicFilteredCount, 1)
        XCTAssertEqual(vm.cleanVersionFilteredCount, 1)
        XCTAssertTrue(vm.isFilteringEnabled)

        // Turning the filter off must NOT trigger another API call, and shows every original result.
        vm.toggleFiltering()
        XCTAssertFalse(vm.isFilteringEnabled)
        XCTAssertEqual(vm.activeResults.count, 3)
        XCTAssertEqual(callCount, 1)

        // Re-running the same query hits cache with zero extra network calls and preserves filtered results.
        vm.query = ""
        vm.queryDidChange()
        vm.query = "kanye west stronger"
        await vm.searchNow()
        XCTAssertEqual(callCount, 1)
        XCTAssertEqual(vm.results.map(\.youtubeVideoID), ["song1111111"])
        XCTAssertEqual(vm.filteredResults.count, 2)
    }

    // MARK: Long videos and the unified filter toggle

    private func long(_ id: String, minutes: Double, title: String = "Some Song", channel: String = "Artist - Topic") -> YouTubeSearchResult {
        YouTubeSearchResult(youtubeVideoID: id, title: title, channelTitle: channel, thumbnailURL: nil, duration: minutes * 60)
    }

    func testVideosOverTenMinutesAreHiddenWhateverTheirClassificationOrTheQuery() {
        let input = [
            long("ok111111111", minutes: 3.5),
            long("edge1111111", minutes: 10),
            long("over1111111", minutes: 10.01),
            long("album111111", minutes: 55, title: "Artist - Full Album (Official Audio)", channel: "Artist - Topic"),
            long("unknown1111", minutes: 0).withDuration(nil)
        ]
        let outcome = SearchRelevanceFilter.process(query: "artist full album official audio", results: input)
        XCTAssertEqual(Set(outcome.rankedResults.map(\.youtubeVideoID)), ["ok111111111", "edge1111111", "unknown1111"], "10:00 stays; unknown length is never a reason to hide")
        XCTAssertEqual(Set(outcome.filteredResults.filter { $0.reason == .longVideo }.map(\.result.youtubeVideoID)), ["over1111111", "album111111"])
    }

    @MainActor
    func testFilterToggleIsInstantPaginatesAndResetsOnTheNextDistinctSearch() async {
        var calls = 0
        let page = YouTubeSearchPage(
            results: (0..<8).map { long("vid\($0)aaaaaaa".prefix(11).description, minutes: $0 % 2 == 0 ? 3 : 30) },
            nextPageToken: nil
        )
        let vm = SearchViewModel(searchOperation: { _, _ in calls += 1; return page }, knowledgeProvider: { .none })
        vm.query = "some song"
        await vm.searchNow()
        XCTAssertTrue(vm.isFilteringEnabled)
        XCTAssertEqual(vm.results.count, 4)
        XCTAssertEqual(vm.hiddenCount, 4)
        XCTAssertEqual(vm.visibleResults.count, 4)
        XCTAssertFalse(vm.canShowMore)

        vm.toggleFiltering()
        XCTAssertEqual(vm.activeResults.count, 8)
        XCTAssertEqual(vm.visibleResults.count, 5, "pagination follows the active list")
        XCTAssertTrue(vm.canShowMore)
        vm.showMore()
        XCTAssertEqual(vm.visibleResults.count, 8)
        vm.toggleFiltering()
        XCTAssertEqual(vm.activeResults.count, 4)
        XCTAssertLessThanOrEqual(vm.visibleResults.count, 4)
        XCTAssertEqual(calls, 1, "toggling never searches")

        vm.toggleFiltering()
        XCTAssertFalse(vm.isFilteringEnabled)
        vm.query = "another song"
        await vm.searchNow()
        XCTAssertTrue(vm.isFilteringEnabled, "re-enabled automatically for the next distinct search")
        XCTAssertEqual(calls, 2)
    }
}
