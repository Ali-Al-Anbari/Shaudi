//
//  RecommendationIdentityTests.swift
//  ShaudiTests
//

import XCTest
@testable import Shaudi

@MainActor
final class RecommendationIdentityTests: XCTestCase {
    func testParamoreOfficialVideoIdentity() {
        let seed = manualSeed(
            title: "Paramore - That's What You Get [OFFICIAL VIDEO]",
            channel: "Paramore"
        )

        XCTAssertEqual(seed.cleanedArtist, "Paramore")
        XCTAssertEqual(seed.cleanedTitle, "That's What You Get")
    }

    func testShakiraLyricsUploadUsesMusicalIdentity() {
        let seed = manualSeed(
            title: "Shakira - Hips Don't Lie (Lyrics) ft. Wyclef Jean",
            channel: "7clouds Rock"
        )

        XCTAssertEqual(seed.cleanedArtist, "Shakira")
        XCTAssertEqual(seed.cleanedTitle, "Hips Don't Lie")
        XCTAssertEqual(seed.fallbackTitle, "Hips Don't Lie ft. Wyclef Jean")
    }

    func testBanditUsesTitleArtistInsteadOfUploader() {
        let seed = manualSeed(
            title: "Juice WRLD - Bandit ft. NBA Youngboy (Official Music Video)",
            channel: "Lyrical Lemonade"
        )

        XCTAssertEqual(seed.cleanedArtist, "Juice WRLD")
        XCTAssertEqual(seed.cleanedTitle, "Bandit")
    }

    func testRealDeviceWainedSongFirstIdentityRejectsUploader() {
        let seed = manualSeed(
            title: "wained // lana del rey",
            channel: "melancholia"
        )

        XCTAssertEqual(seed.cleanedArtist, "Lana Del Rey")
        XCTAssertEqual(seed.cleanedTitle, "wained")
        XCTAssertEqual(seed.artistSource, .titleSongArtist)
        XCTAssertEqual(seed.identityConfidence, .high)
    }

    func testRealDeviceWayamayaCompactDashIdentityRejectsUploader() {
        let seed = manualSeed(
            title: "Lana Del Rey- Wayamaya",
            channel: "zumra del rey"
        )

        XCTAssertEqual(seed.cleanedArtist, "Lana Del Rey")
        XCTAssertEqual(seed.cleanedTitle, "Wayamaya")
        XCTAssertEqual(seed.artistSource, .titleArtistSong)
        XCTAssertEqual(seed.identityConfidence, .high)
    }

    func testArtistFirstDashSpacingVariants() {
        for title in [
            "Lana Del Rey - Wayamaya",
            "Lana Del Rey- Wayamaya",
            "Lana Del Rey -Wayamaya",
            "Lana Del Rey-Wayamaya"
        ] {
            let seed = manualSeed(title: title, channel: "Archive Uploader")
            XCTAssertEqual(seed.cleanedArtist, "Lana Del Rey", title)
            XCTAssertEqual(seed.cleanedTitle, "Wayamaya", title)
        }
    }

    func testArtistFirstUnicodeDashVariants() {
        for title in [
            "Lana Del Rey – Wayamaya",
            "Lana Del Rey–Wayamaya",
            "Lana Del Rey — Wayamaya",
            "Lana Del Rey—Wayamaya"
        ] {
            let seed = manualSeed(title: title, channel: "Archive Uploader")
            XCTAssertEqual(seed.cleanedArtist, "Lana Del Rey", title)
            XCTAssertEqual(seed.cleanedTitle, "Wayamaya", title)
        }
    }

    func testHyphenatedArtistNamesUseStructuralBoundary() {
        let blink = manualSeed(
            title: "blink-182 - All the Small Things",
            channel: "Fan Archive"
        )
        let jayZ = manualSeed(
            title: "Jay-Z - 99 Problems",
            channel: "Fan Archive"
        )

        XCTAssertEqual(blink.cleanedArtist, "blink-182")
        XCTAssertEqual(blink.cleanedTitle, "All the Small Things")
        XCTAssertEqual(jayZ.cleanedArtist, "Jay-Z")
        XCTAssertEqual(jayZ.cleanedTitle, "99 Problems")
    }

    func testSongFirstSeparatorsResolveArtistOnRight() {
        for title in [
            "West Coast // Lana Del Rey",
            "West Coast | Lana Del Rey",
            "West Coast • Lana Del Rey",
            "West Coast by Lana Del Rey"
        ] {
            let seed = manualSeed(title: title, channel: "melancholia")
            XCTAssertEqual(seed.cleanedArtist, "Lana Del Rey", title)
            XCTAssertEqual(seed.cleanedTitle, "West Coast", title)
            XCTAssertEqual(seed.artistSource, .titleSongArtist, title)
        }
    }

    func testColonArtistFirstPattern() {
        let seed = manualSeed(
            title: "Lana Del Rey: West Coast",
            channel: "Archive"
        )

        XCTAssertEqual(seed.cleanedArtist, "Lana Del Rey")
        XCTAssertEqual(seed.cleanedTitle, "West Coast")
    }

    func testChannelAgreementCanResolveAmbiguousDashAsSongFirst() {
        let seed = manualSeed(
            title: "West Coast - Lana Del Rey",
            channel: "Lana Del Rey"
        )

        XCTAssertEqual(seed.cleanedArtist, "Lana Del Rey")
        XCTAssertEqual(seed.cleanedTitle, "West Coast")
        XCTAssertEqual(seed.artistSource, .titleSongArtist)
        XCTAssertEqual(seed.identityConfidence, .high)
    }

    func testStructuredArtistMetadataOutranksConflictingTitleAndUploader() {
        let seed = RecommendationSeed(
            youtubeVideoID: "structured1",
            rawTitle: "Wrong Artist - West Coast",
            displayedArtist: "Uploader",
            sourceChannel: "Uploader",
            userArtistOverride: nil,
            structuredArtist: "Lana Del Rey"
        )

        XCTAssertEqual(seed.cleanedArtist, "Lana Del Rey")
        XCTAssertEqual(seed.artistSource, .structuredArtist)
        XCTAssertEqual(seed.identityConfidence, .high)
    }

    func testVEVOChannelProvidesConservativeHighConfidenceArtist() {
        let seed = manualSeed(title: "West Coast", channel: "LanaDelReyVEVO")

        XCTAssertEqual(seed.cleanedArtist, "Lana Del Rey")
        XCTAssertEqual(seed.cleanedTitle, "West Coast")
        XCTAssertEqual(seed.artistSource, .vevoChannel)
        XCTAssertEqual(seed.identityConfidence, .high)
    }

    /// Playing from Search cleans what is shown; the song must still be identified from what YouTube called it.
    func testPlayingASearchResultIdentifiesTheSongFromItsOriginalMetadata() {
        for (title, channel, artist) in [
            ("white tee (feat. Lil Tracy)", "Lil Peep - Topic", "Lil Peep"),
            ("Lil Peep & Lil Tracy - White Tee (Official Video)", "LiL PEEP", "Lil Peep & Lil Tracy"),
            ("West Coast", "LanaDelReyVEVO", "Lana Del Rey")
        ] {
            let manager = PlaybackManager()
            manager.testStreamURLProvider = { _ in throw URLError(.notConnectedToInternet) }
            manager.play(PlayableTrack(youtubeVideoID: "abcdefghijk", youtubeTitle: title, youtubeChannel: channel, thumbnailURL: nil, duration: 133))
            let playing = manager.currentPlayableTrack
            XCTAssertEqual(playing.flatMap { manager.radioSong(for: $0) }?.identity.artist, artist)
            XCTAssertEqual(playing?.channelTitle, artist)
            XCTAssertEqual(playing?.sourceChannel, channel, "Saving the playing song must keep its original channel")
            manager.stop()
        }
    }

    func testPlayingAnUnidentifiedUploadStillShowsWhoUploadedIt() {
        let manager = PlaybackManager()
        manager.testStreamURLProvider = { _ in throw URLError(.notConnectedToInternet) }
        manager.play(PlayableTrack(youtubeVideoID: "abcdefghijk", youtubeTitle: "West Coast", youtubeChannel: "melancholia", thumbnailURL: nil, duration: 133))
        XCTAssertEqual(manager.currentPlayableTrack?.channelTitle, "melancholia")
        XCTAssertNil(manager.currentPlayableTrack.flatMap { manager.radioSong(for: $0) })
        manager.stop()
    }

    func testFanUploaderDoesNotBecomeCanonicalArtist() {
        let seed = manualSeed(title: "West Coast", channel: "melancholia")

        XCTAssertEqual(seed.cleanedArtist, "")
        XCTAssertEqual(seed.cleanedTitle, "West Coast")
        XCTAssertEqual(seed.artistSource, .channelFallback)
        XCTAssertEqual(seed.identityConfidence, .low)
        XCTAssertNil(seed.confidentSongIdentityForCaching)
    }

    func testOfficialLabelsArePresentationOnlyDuringIdentityResolution() {
        for title in [
            "Lana Del Rey - West Coast (Official Audio)",
            "Lana Del Rey - West Coast [Official Video]"
        ] {
            let seed = manualSeed(title: title, channel: "Uploader")
            XCTAssertEqual(seed.cleanedArtist, "Lana Del Rey", title)
            XCTAssertEqual(seed.cleanedTitle, "West Coast", title)
        }
    }

    func testFeatureAndProducerCreditsNeverBecomePrimaryArtist() {
        let featured = manualSeed(
            title: "Artist - Song (feat. Guest)",
            channel: "Uploader"
        )
        let produced = manualSeed(
            title: "Artist - Song (prod. Producer)",
            channel: "Uploader"
        )
        let producedDash = manualSeed(
            title: "Artist - Song - Produced by Producer",
            channel: "Uploader"
        )

        XCTAssertEqual(featured.cleanedArtist, "Artist")
        XCTAssertEqual(featured.cleanedTitle, "Song")
        XCTAssertEqual(produced.cleanedArtist, "Artist")
        XCTAssertEqual(produced.cleanedTitle, "Song")
        XCTAssertEqual(producedDash.cleanedArtist, "Artist")
        XCTAssertEqual(producedDash.cleanedTitle, "Song")
    }

    func testCollaborativeArtistStringsRemainIntact() {
        for artist in ["Artist A & Artist B", "Artist A x Artist B"] {
            let seed = manualSeed(title: "\(artist) - Song", channel: "Uploader")
            XCTAssertEqual(seed.cleanedArtist, artist)
            XCTAssertEqual(seed.cleanedTitle, "Song")
        }
    }

    func testVersionMarkersDoNotCorruptArtistRecognition() {
        for version in [
            "Live", "Remix", "Demo", "Unreleased", "Leak", "Slowed", "Sped-Up"
        ] {
            let seed = manualSeed(
                title: "Lana Del Rey - West Coast (\(version))",
                channel: "Uploader"
            )
            XCTAssertEqual(seed.cleanedArtist, "Lana Del Rey", version)
            XCTAssertTrue(seed.cleanedTitle.contains("West Coast"), version)
        }
    }

    func testAmbiguousSingleWordDashIdentityIsNotPersistable() {
        let seed = manualSeed(title: "Midnight - Phoenix", channel: "Archive")

        XCTAssertEqual(seed.cleanedArtist, "Midnight")
        XCTAssertEqual(seed.cleanedTitle, "Phoenix")
        XCTAssertEqual(seed.identityConfidence, .medium)
        XCTAssertNil(seed.confidentSongIdentityForCaching)
    }

    func testManualSearchQueryCanStrengthenCompactSingleWordBoundary() {
        let seed = manualSeed(
            title: "Artist-Song",
            channel: "Archive",
            searchQuery: "artist song"
        )

        XCTAssertEqual(seed.cleanedArtist, "Artist")
        XCTAssertEqual(seed.cleanedTitle, "Song")
        XCTAssertEqual(seed.identityConfidence, .high)
    }

    func testFamousDexTrailingProductionCreditIsRemoved() {
        for credit in [
            "(Prod. JGramm)", "(prod. JGramm)",
            "(Produced by JGramm)", "[Prod. JGramm]"
        ] {
            let seed = manualSeed(
                title: "Famous Dex - Japan \(credit) [Official Lyric Video]",
                channel: "Famous Dex"
            )

            XCTAssertEqual(seed.cleanedArtist, "Famous Dex")
            XCTAssertEqual(seed.cleanedTitle, "Japan")
        }
    }

    func testProductionCleanupDoesNotStripMusicalVersions() {
        for version in [
            "Acoustic", "Remix", "Live", "Remastered 2011", "From \"Movie\""
        ] {
            let seed = manualSeed(
                title: "Artist - Song (\(version))",
                channel: "Artist"
            )
            XCTAssertEqual(seed.cleanedTitle, "Song (\(version))")
        }
    }

    func testLastFMIdentityIsNotReparsed() {
        let seed = RecommendationSeed(
            youtubeVideoID: "abcdefghijk",
            canonicalIdentity: SongIdentity(
                artist: "Lil Peep",
                title: "Falling Down - Bonus Track"
            ),
            youtubeTitle: "Falling Down - Bonus Track",
            youtubeChannel: "Lil Peep"
        )

        XCTAssertEqual(seed.cleanedArtist, "Lil Peep")
        XCTAssertEqual(seed.cleanedTitle, "Falling Down - Bonus Track")
        XCTAssertEqual(seed.artistSource, .lastFM)
    }

    func testLastFMIdentityRemainsAuthoritativeThroughConfirmedPlayback() {
        var session = RecommendationRadioSession(anchor: banditSeed())
        for index in 1..<RecommendationRadioPolicy.epochLength {
            _ = session.confirmedRecommendationPlayback(seed: canonicalSeed(index: index))
        }
        let fallingDown = RecommendationSeed(
            youtubeVideoID: "falling0001",
            canonicalIdentity: SongIdentity(
                artist: "Lil Peep",
                title: "Falling Down - Bonus Track"
            ),
            youtubeTitle: "Lil Peep & XXXTENTACION - Falling Down (Official Video)",
            youtubeChannel: "Lil Peep"
        )

        guard case .startNewEpoch(_, let anchor) =
            session.confirmedRecommendationPlayback(seed: fallingDown) else {
            return XCTFail("Expected the confirmed track to become the next epoch anchor")
        }
        XCTAssertEqual(anchor.cleanedArtist, "Lil Peep")
        XCTAssertEqual(anchor.cleanedTitle, "Falling Down - Bonus Track")
        XCTAssertEqual(anchor.artistSource, .lastFM)
    }

    func testTopicChannelSuffixIsRemoved() {
        let seed = manualSeed(title: "A Song", channel: "Artist Name - Topic")

        XCTAssertEqual(seed.cleanedArtist, "Artist Name")
        XCTAssertEqual(seed.cleanedTitle, "A Song")
        XCTAssertEqual(seed.artistSource, .topicChannel)
    }

    func testCanonicalTitleContainingHyphenIsPreserved() {
        let seed = RecommendationSeed(
            youtubeVideoID: "abcdefghijk",
            canonicalIdentity: SongIdentity(
                artist: "An Artist",
                title: "Part One - Part Two"
            ),
            youtubeTitle: "Part One - Part Two",
            youtubeChannel: "An Artist"
        )

        XCTAssertEqual(seed.cleanedArtist, "An Artist")
        XCTAssertEqual(seed.cleanedTitle, "Part One - Part Two")
    }

    func testExplicitArtistOverridePreventsHyphenReparse() {
        let seed = RecommendationSeed(
            youtubeVideoID: "abcdefghijk",
            rawTitle: "Falling Down - Bonus Track",
            displayedArtist: "Uploader",
            sourceChannel: "Uploader",
            userArtistOverride: "Lil Peep"
        )

        XCTAssertEqual(seed.cleanedArtist, "Lil Peep")
        XCTAssertEqual(seed.cleanedTitle, "Falling Down - Bonus Track")
        XCTAssertEqual(seed.artistSource, .userOverride)
    }

    func testOfficialAudioAndVisualizerArePresentationOnly() {
        XCTAssertEqual(
            manualSeed(title: "Artist - Song (Official Audio)", channel: "Uploader").cleanedTitle,
            "Song"
        )
        XCTAssertEqual(
            manualSeed(title: "Artist - Song [Visualizer]", channel: "Uploader").cleanedTitle,
            "Song"
        )
    }

    func testFeaturedArtistProducesOneBoundedAlternate() {
        let seed = manualSeed(
            title: "Artist - Song feat. Guest",
            channel: "Uploader"
        )

        XCTAssertEqual(seed.cleanedTitle, "Song")
        XCTAssertEqual(seed.fallbackTitle, "Song feat. Guest")
        XCTAssertEqual(
            SongNormalization.baseTitle("Song (feat. Guest)"),
            SongNormalization.baseTitle("Song")
        )
    }

    func testHTMLEntitiesAndTypographyNormalizeForIdentity() {
        let html = SongIdentity(artist: "Guns N&#39; Roses", title: "Don&#39;t Cry")
        let unicode = SongIdentity(artist: "Guns N’ Roses", title: "Don’t Cry")

        XCTAssertEqual(html.artist, "Guns N' Roses")
        XCTAssertEqual(html, unicode)
        XCTAssertEqual(
            manualSeed(title: "Artist — Song [4K]", channel: "Uploader").cleanedTitle,
            "Song"
        )
    }

    func testTrackNotFoundPermitsOnlyBoundedSeedFallback() {
        let error = SimilarSongsError.api(
            code: 6,
            message: "Track not found"
        )
        let networkError = SimilarSongsError.network("offline")

        XCTAssertTrue(error.permitsAlternateSeedRetry)
        XCTAssertFalse(networkError.permitsAlternateSeedRetry)
    }

    func testYouTubeCanonicalMatchMissingIsRejected() {
        let wrongSong = YouTubeSearchResult(
            youtubeVideoID: "abcdefghijk",
            title: "Artist - Completely Different Song (Official Video)",
            channelTitle: "Artist",
            thumbnailURL: nil
        )
        let target = LastFMSimilarTrack(
            artist: "Artist",
            title: "Wanted Song",
            match: 1,
            url: nil
        )

        XCTAssertNil(RecommendationService().youtubeScore(wrongSong, target: target))
    }

    func testHarmlessYouTubeFormattingStillMatchesCanonicalSong() {
        let result = YouTubeSearchResult(
            youtubeVideoID: "abcdefghijk",
            title: "Guns N’ Roses – Sweet Child O&#39; Mine (Official 4K Video)",
            channelTitle: "Guns N' Roses",
            thumbnailURL: nil
        )
        let target = LastFMSimilarTrack(
            artist: "Guns N' Roses",
            title: "Sweet Child O' Mine",
            match: 1,
            url: nil
        )

        XCTAssertNotNil(RecommendationService().youtubeScore(result, target: target))
    }

    func testCollaborativeArtistCreditParsingProtectsBandsAndGeneralizesFormats() {
        // Explicit collaboration formats
        let wSlash = RecommendationEngine.parseArtistCredit("Lil Peep w/ Yung Bruh")
        XCTAssertTrue(wSlash.isExplicitCollaboration)
        XCTAssertEqual(wSlash.explicitArtists, ["Lil Peep", "Yung Bruh"])

        let feat = RecommendationEngine.parseArtistCredit("Drake feat. Rihanna")
        XCTAssertEqual(feat.explicitArtists, ["Drake", "Rihanna"])

        let xCollab = RecommendationEngine.parseArtistCredit("Lil Peep x Lil Tracy")
        XCTAssertEqual(xCollab.explicitArtists, ["Lil Peep", "Lil Tracy"])

        let bracketed = RecommendationEngine.parseArtistCredit("Lil Peep (feat. Yung Bruh & Lil Tracy)")
        XCTAssertEqual(bracketed.explicitArtists, ["Lil Peep", "Yung Bruh", "Lil Tracy"])

        let withProd = RecommendationEngine.parseArtistCredit("Lil Peep w/ Yung Bruh (prod. Nedarb)")
        XCTAssertEqual(withProd.explicitArtists, ["Lil Peep", "Yung Bruh"])

        // Display metadata normalization preserves full collaborative artist credit
        let normalized = MusicMetadataNormalizer.normalize(
            title: "Lil Peep w/ Yung Bruh - White Tee (Official Video)",
            channel: "Lil Peep"
        )
        XCTAssertEqual(normalized.artist, "Lil Peep w/ Yung Bruh")
        XCTAssertEqual(normalized.title, "White Tee")

        // Legitimate bands: never marked as explicit collaborations
        for band in [
            "Simon & Garfunkel",
            "Hall & Oates",
            "Florence + The Machine",
            "Tyler, The Creator",
            "Mumford & Sons",
            "Nick Cave & The Bad Seeds",
            "Of Monsters and Men",
            "Sleeping with Sirens",
            "Lil Nas X"
        ] {
            let parsed = RecommendationEngine.parseArtistCredit(band)
            XCTAssertFalse(parsed.isExplicitCollaboration, "\(band) must not be treated as an explicit collaboration")
        }

        // Collective band patterns are also protected from fallback splitting
        for collective in ["Tyler, The Creator", "Florence + The Machine", "Nick Cave & The Bad Seeds", "Mumford & Sons", "Of Monsters and Men"] {
            let parsed = RecommendationEngine.parseArtistCredit(collective)
            XCTAssertFalse(parsed.hasFallbackSplit, "\(collective) must be protected from fallback split")
            XCTAssertEqual(RecommendationEngine.leadArtist(collective), collective)
        }
    }

    func testLeadArtistKeepsWholeNamesAndStillSeparatesCredits() {
        for name in ["AC/DC", "Sleeping with Sirens", "Iron and Wine", "Tyler, The Creator", "+44"] {
            XCTAssertEqual(RecommendationEngine.leadArtist(name), name)
        }
        XCTAssertFalse(RecommendationEngine.parseArtistCredit("AC/DC").hasFallbackSplit)
        XCTAssertEqual(RecommendationEngine.leadArtist("Lil Peep & Lil Tracy"), "Lil Peep")
        XCTAssertEqual(RecommendationEngine.leadArtist("Drake, Rihanna"), "Drake")
        XCTAssertEqual(RecommendationEngine.leadArtist("Lil Peep w/ Yung Bruh"), "Lil Peep")
        XCTAssertEqual(RecommendationEngine.parseArtistCredit("Lil Peep / Lil Tracy").fallbackArtists, ["Lil Peep", "Lil Tracy"])
    }

    func testCollaborativeSeedDrawsRecommendationsFromBothIndividualArtists() async throws {
        let peepMBID = UUID()
        let bruhMBID = UUID()
        let whiteTeeMBID = UUID()
        let peepRadioRec = UUID()
        let bruhRadioRec = UUID()

        actor QueryLog {
            var deezerQueries: [[String]] = []
            var radioMBIDs: [UUID] = []
            func addDeezer(_ names: [String]) { deezerQueries.append(names) }
            func addRadio(_ id: UUID) { radioMBIDs.append(id) }
        }
        let log = QueryLog()

        let services = RecommendationEngineServices(
            artistProfile: { _ in nil },
            recordingSearch: { query in
                if query.lowercased().contains("lil peep") && query.lowercased().contains("white tee") {
                    return [ListenBrainzSimilarRecording(
                        recordingMBID: whiteTeeMBID,
                        title: "White Tee",
                        artist: "Lil Peep & Yung Bruh",
                        artistMBIDs: [peepMBID, bruhMBID],
                        score: 100
                    )]
                }
                return []
            },
            recordingLookup: { _, _ in nil },
            similarRecordings: { mbid, _ in
                guard mbid == whiteTeeMBID else { return [] }
                return [ListenBrainzSimilarRecording(recordingMBID: UUID(), title: "Witchblades", artist: "Lil Peep", artistMBIDs: [peepMBID], score: 90)]
            },
            artistRadio: { mbid in
                await log.addRadio(mbid)
                if mbid == peepMBID { return [ListenBrainzRadioRecording(recordingMBID: peepRadioRec, artistMBID: nil, artistName: "Brennan Savage", listenCount: 100)] }
                if mbid == bruhMBID { return [ListenBrainzRadioRecording(recordingMBID: bruhRadioRec, artistMBID: nil, artistName: "Black Kray", listenCount: 95)] }
                return []
            },
            recordingMetadata: { _ in
                [
                    peepRadioRec: ListenBrainzRecordingMetadata(json: [
                        "recording": ["name": "Look at Me Now"],
                        "artist": ["name": "Brennan Savage", "artists": [["country": "US", "begin_year": 2017]]],
                        "tag": ["artist": [["tag": "emo rap"]]]
                    ])!,
                    bruhRadioRec: ListenBrainzRecordingMetadata(json: [
                        "recording": ["name": "Hydrocodone"],
                        "artist": ["name": "Black Kray", "artists": [["country": "US", "begin_year": 2015]]],
                        "tag": ["artist": [["tag": "cloud rap"]]]
                    ])!
                ]
            },
            deezerArtist: { names, _ in
                await log.addDeezer(names)
                if names.contains("Lil Peep") { return .init(id: 101, name: "Lil Peep") }
                if names.contains("Yung Bruh") { return .init(id: 202, name: "Yung Bruh") }
                return nil
            },
            deezerRadio: { artist, _ in
                if artist.id == 101 {
                    return [
                        RecommendationChannelItem(artist: "Lil Peep", title: "White Tee"), // seed itself — must be excluded
                        RecommendationChannelItem(artist: "Juice WRLD", title: "Lean Wit Me")
                    ]
                }
                if artist.id == 202 {
                    return [RecommendationChannelItem(artist: "Lil Tracy", title: "Heart")]
                }
                return []
            },
            deezerRelated: { _ in [] },
            fatigue: { Array(repeating: (0, 0), count: $0.count) },
            resourcePolicy: { RecommendationResourcePolicy(isLowPowerMode: false, thermalState: .nominal) }
        )

        let tempCache = RecommendationChannelCache(
            fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("collab-test-\(UUID().uuidString).json")
        )
        let engine = RecommendationEngine(
            services: services,
            cache: tempCache,
            budget: 3,
            hybrid: RecommendationHybridProvider(mode: { .off }),
            acoustic: nil,
            graph: nil
        )

        let tracks = try await engine.candidates(artist: "Lil Peep w/ Yung Bruh", title: "White Tee", limit: 10)
        let artists = Set(tracks.map { $0.artist })

        XCTAssertTrue(artists.contains("Brennan Savage") || artists.contains("Juice WRLD"), "Expected recommendations from Lil Peep")
        XCTAssertTrue(artists.contains("Black Kray") || artists.contains("Lil Tracy"), "Expected recommendations from Yung Bruh")
        XCTAssertFalse(tracks.contains { $0.title == "White Tee" }, "Seed track itself must be excluded")

        let deezerQueries = await log.deezerQueries
        XCTAssertFalse(deezerQueries.flatMap { $0 }.contains("Lil Peep w/ Yung Bruh"), "Explicit collaboration should not waste a Deezer lookup on the unsplit w/ string")
        let radioMBIDs = await log.radioMBIDs
        XCTAssertEqual(Set(radioMBIDs), Set([peepMBID, bruhMBID]))
    }

    func testLegitimateBandResolvesIntactWithoutExtraRequests() async throws {
        let bandMBID = UUID()
        let songMBID = UUID()

        actor QueryLog {
            var deezerQueries: [[String]] = []
            var profileQueries: [String] = []
            func addDeezer(_ names: [String]) { deezerQueries.append(names) }
            func addProfile(_ name: String) { profileQueries.append(name) }
        }
        let log = QueryLog()

        let services = RecommendationEngineServices(
            artistProfile: { name in
                await log.addProfile(name)
                return nil
            },
            recordingSearch: { query in
                if query.contains("Simon & Garfunkel") {
                    return [ListenBrainzSimilarRecording(
                        recordingMBID: songMBID,
                        title: "The Sound of Silence",
                        artist: "Simon & Garfunkel",
                        artistMBIDs: [bandMBID],
                        score: 100
                    )]
                }
                return []
            },
            recordingLookup: { _, _ in nil },
            similarRecordings: { _, _ in
                [ListenBrainzSimilarRecording(recordingMBID: UUID(), title: "Landslide", artist: "Fleetwood Mac", artistMBIDs: nil, score: 95)]
            },
            artistRadio: { _ in [] },
            recordingMetadata: { _ in [:] },
            deezerArtist: { names, _ in
                await log.addDeezer(names)
                if names.contains("Simon & Garfunkel") { return .init(id: 555, name: "Simon & Garfunkel") }
                return nil
            },
            deezerRadio: { artist, _ in
                guard artist.id == 555 else { return [] }
                return [RecommendationChannelItem(artist: "Cat Stevens", title: "Wild World")]
            },
            deezerRelated: { _ in [] },
            fatigue: { Array(repeating: (0, 0), count: $0.count) },
            resourcePolicy: { RecommendationResourcePolicy(isLowPowerMode: false, thermalState: .nominal) }
        )

        let tempCache = RecommendationChannelCache(
            fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("band-test-\(UUID().uuidString).json")
        )
        let engine = RecommendationEngine(
            services: services,
            cache: tempCache,
            budget: 3,
            hybrid: RecommendationHybridProvider(mode: { .off }),
            acoustic: nil,
            graph: nil
        )

        let tracks = try await engine.candidates(artist: "Simon & Garfunkel", title: "The Sound of Silence", limit: 10)
        XCTAssertTrue(tracks.contains { $0.artist == "Cat Stevens" })
        XCTAssertTrue(tracks.contains { $0.artist == "Fleetwood Mac" })

        let deezerQueries = await log.deezerQueries
        XCTAssertEqual(deezerQueries, [["Simon & Garfunkel"]], "Legitimate band must resolve in one query without splitting into Simon / Garfunkel")
        let profileQueries = await log.profileQueries
        XCTAssertTrue(profileQueries.isEmpty, "No fallback MusicBrainz profile queries should fire when band resolves intact")
    }

}
