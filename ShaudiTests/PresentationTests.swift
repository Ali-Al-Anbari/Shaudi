import SwiftUI
import XCTest
@testable import Shaudi

/// The small rules behind the design: how a title is split, how a length is written, how a colour stays readable.
@MainActor
final class PresentationTests: XCTestCase {
    func testTitleIsSplitWithoutLosingWords() {
        let cases: [(title: String, name: String, detail: String?)] = [
            ("Bohemian Rhapsody (Official Video Remastered)", "Bohemian Rhapsody", "(Official Video Remastered)"),
            ("Tamally Maak | Official Music Video", "Tamally Maak", "Official Music Video"),
            ("Yellow - [Live]", "Yellow", "[Live]"),
            ("Fleetwood Mac - Dreams", "Fleetwood Mac - Dreams", nil),
            ("(I Can't Get No) Satisfaction", "(I Can't Get No) Satisfaction", nil),
            ("1999 (Remastered)", "1999 (Remastered)", nil),
            ("تملي معاك (حفلة)", "تملي معاك", "(حفلة)"),
            ("", "", nil)
        ]
        for item in cases {
            let result = MusicMetadataText.nameAndDetail(item.title)
            XCTAssertEqual(result.name, item.name, item.title)
            XCTAssertEqual(result.detail, item.detail, item.title)
        }
    }

    func testTapeMarksNeverRunIntoEachOther() {
        for duration in [1.5, 45, 200, 360, 3_600, 36_000] as [TimeInterval] {
            let (step, labelled) = TrimTape.scale(duration: duration, width: 346)
            XCTAssertGreaterThanOrEqual(step * 346 / duration, 7, "\(duration)")
            XCTAssertGreaterThanOrEqual(labelled * 346 / duration, 50, "\(duration)")
            XCTAssertEqual(labelled.truncatingRemainder(dividingBy: step), 0, "\(duration)")
        }
        XCTAssertEqual(TrimTape.scale(duration: 360, width: 346).labelled, 60)
    }

    func testPlaylistLengthIsLeftOutWhileASongsLengthIsUnknown() {
        XCTAssertEqual(PlaylistLength.text(durations: []), "No songs yet")
        XCTAssertEqual(PlaylistLength.text(durations: [30]), "1 song, 1 minute")
        XCTAssertEqual(PlaylistLength.text(durations: [180, nil]), "2 songs")
        XCTAssertEqual(PlaylistLength.text(durations: [3600, 3600]), "2 songs, 2 h")
        XCTAssertEqual(PlaylistLength.text(durations: [3600, 2100]), "2 songs, 1 h 35 min")
    }

    func testAnyChosenColourStaysReadable() {
        let colours: [Color] = [
            AppearanceSettings.defaultPrimaryColor, AppearanceSettings.defaultSecondaryColor,
            .black, .white, Color(red: 0, green: 0, blue: 1), Color(red: 1, green: 1, blue: 0), Color(red: 0.4, green: 0, blue: 0)
        ]
        for colour in colours {
            XCTAssertGreaterThanOrEqual(contrast(ShaudiTheme.legible(colour), ShaudiTheme.dashboardCard), 4.5, "\(colour) as text on a card")
            XCTAssertGreaterThanOrEqual(contrast(ShaudiTheme.contrasting(colour), colour), 4.5, "text on \(colour)")
            XCTAssertGreaterThanOrEqual(contrast(.white, ShaudiTheme.roomLight(colour)), 7, "white text in the light of \(colour)")
            XCTAssertGreaterThanOrEqual(contrast(ShaudiTheme.dashboardSecondaryText, ShaudiTheme.roomLight(colour)), 4.5, "grey text in the light of \(colour)")
        }
    }

    func testTheNeedleStaysWhereItIsPut() {
        var tuning = RadioTuning.standard
        tuning.adaptiveSteering = false
        tuning.learnFromStation = false
        tuning.seedArtistPreference = 0.9
        for step in 0...100 {
            let position = Double(step) / 100
            let turned = tuning.turned(to: position)
            XCTAssertEqual(turned.dialPosition, position, accuracy: 0.0001)
            XCTAssertTrue(turned.isOnDial)
            XCTAssertEqual(turned, turned.clamped, "every number stays between 0 and 1")
            XCTAssertFalse(turned.adaptiveSteering || turned.learnFromStation, "the switches stay as they were")
            XCTAssertEqual(turned.seedArtistPreference, 0.9)
        }
        for preset in RadioPreset.allCases {
            let turned = tuning.turned(to: preset.tuning.dialPosition)
            XCTAssertEqual(turned.preset, preset)
            XCTAssertTrue(turned.matchesPreset)
            XCTAssertEqual(turned.dialDescription, preset.tagline)
        }
        XCTAssertEqual(tuning.turned(to: -3).dialPosition, 0)
        XCTAssertEqual(tuning.turned(to: 3).dialPosition, 1)
        XCTAssertEqual(tuning.turned(to: 0.44).dialDescription, "Between Personal and Balanced.")
        XCTAssertEqual(tuning.turned(to: 0.05).dialDescription, "Closer still than Same Vibe.")
        XCTAssertEqual(tuning.turned(to: 0.95).dialDescription, "Further out than Discovery.")

        tuning.variety = 0.9
        XCTAssertFalse(tuning.isOnDial)
        XCTAssertEqual(tuning.dialDescription, "Set by hand.")
    }

    private func contrast(_ a: Color, _ b: Color) -> Double {
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    private func luminance(_ color: Color) -> Double {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
        func linear(_ v: CGFloat) -> Double { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }

    func testListeningTimeReadsWell() {
        XCTAssertEqual(TimeInterval(0).listeningTime, "0\u{A0}min")
        XCTAssertEqual(TimeInterval(20).listeningTime, "1\u{A0}min")
        XCTAssertEqual(TimeInterval(5_700).listeningTime, "1\u{A0}h\u{A0}35\u{A0}min")
        XCTAssertEqual(TimeInterval(7_200).listeningTime, "2\u{A0}h")
        XCTAssertEqual(TimeInterval(3_660).listeningTimeInWords, "1\u{A0}hour and 1\u{A0}minute")
        XCTAssertEqual(TimeInterval(84_780).listeningTimeInWords, "23\u{A0}hours and 33\u{A0}minutes")
        XCTAssertEqual(TimeInterval(7_200).listeningTimeInWords, "2\u{A0}hours")
    }

    func testGenreNoteAccountsForEverythingTheBarsLeaveOut() {
        let genre = { (name: String, percent: Int) in FavoriteGenre(name: name, listeningDuration: Double(percent), percentage: percent) }
        let five = [genre("Indie", 19), genre("Pop", 13), genre("Soul", 9), genre("Alternative", 9), genre("Dream Pop", 9)]
        XCTAssertTrue(GenreShare.note(for: five + [genre("Folk", 21), genre("Jazz", 20)]).hasPrefix("2 more genres make up the other 41%."))
        XCTAssertTrue(GenreShare.note(for: five + [genre("Folk", 41)]).hasPrefix("One more genre makes up the other 41%."))
        XCTAssertFalse(GenreShare.note(for: five).contains("more"))
    }
}
