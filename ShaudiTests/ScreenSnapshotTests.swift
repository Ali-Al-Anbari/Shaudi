import SwiftData
import SwiftUI
import UIKit
import ImageIO
import XCTest
@testable import Shaudi

// Opt-in: renders real app views on the physical device and attaches PNGs (SHAUDI_SNAPSHOT=1).
// Uses an in-memory store with sample songs, so no personal data is read.

@MainActor
enum ScreenSnapshot {
    static let samples: [(id: String, title: String, artist: String)] = [
        ("fJ9rUzIMcZQ", "Bohemian Rhapsody", "Queen"), ("kXYiU_JCYtU", "Numb", "Linkin Park"),
        ("JGwWNGJdvx8", "Shape of You", "Ed Sheeran"), ("hT_nvWreIhg", "Counting Stars", "OneRepublic"),
        ("YQHsXMglC9A", "Hello", "Adele"), ("OPf0YbXqDm0", "Uptown Funk", "Mark Ronson"),
        ("09R8_2nJtjg", "Sugar", "Maroon 5"), ("CevxZvSJLk8", "Roar", "Katy Perry")
    ]

    static func container() throws -> ModelContainer {
        let container = try ModelContainer(
            for: Track.self, Playlist.self, ListeningHistoryEntry.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let tracks = samples.map {
            Track(title: $0.title, youtubeURL: URL(string: "https://youtu.be/\($0.id)")!, youtubeVideoID: $0.id, channelTitle: $0.artist,
                  thumbnailURL: URL(string: "https://i.ytimg.com/vi/\($0.id)/hqdefault.jpg"), duration: 240)
        }
        tracks.forEach { container.mainContext.insert($0) }
        let playlist = Playlist(name: "Late Night Drives", tracks: Array(tracks.prefix(4)))
        container.mainContext.insert(playlist)
        try container.mainContext.save()
        return container
    }

    /// Renders `view` full-screen in a window of `size` and returns PNG data.
    static func render<V: View>(_ view: V, size: CGSize, settle: TimeInterval = 3, safe: UIEdgeInsets = UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)) async throws -> Data {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        let host = UIHostingController(rootView: view.environment(\.colorScheme, .dark))
        host.view.backgroundColor = UIColor(ShaudiTheme.dashboardBackground)
        host.additionalSafeAreaInsets = safe
        window.rootViewController = host
        window.overrideUserInterfaceStyle = .dark
        window.isHidden = false
        window.layoutIfNeeded()
        try await Task.sleep(for: .seconds(settle))
        window.layoutIfNeeded()
        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        window.isHidden = true
        return try XCTUnwrap(image.pngData())
    }
}

@MainActor
final class ScreenSnapshotTests: XCTestCase {
    private func attach(_ data: Data, _ name: String) {
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testExistingScreens() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHAUDI_SNAPSHOT"] == "1", "Opt-in; set SHAUDI_SNAPSHOT=1")
        await OfficialArtworkResolver.shared.clearCache()
        OfficialArtworkService.shared.clearMemoryCaches()
        let container = try ScreenSnapshot.container()
        let playback = PlaybackManager()
        let size = CGSize(width: 430, height: 932)
        func wrap<V: View>(_ view: V) -> some View {
            view.environmentObject(playback).environmentObject(AppearanceSettings.shared).modelContainer(container)
                .tint(AppearanceSettings.shared.primaryColor).background(ShaudiTheme.dashboardBackground)
        }
        attach(try await ScreenSnapshot.render(wrap(LibraryView()), size: size), "existing-library")
        attach(try await ScreenSnapshot.render(wrap(SearchView()), size: size), "existing-search")
        attach(try await ScreenSnapshot.render(wrap(PlaylistsView()), size: size), "existing-playlists")
        attach(try await ScreenSnapshot.render(wrap(SettingsView()), size: size), "existing-settings")
    }

    func testNowPlayingAndQueueArtworkScreens() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHAUDI_SNAPSHOT"] == "1", "Opt-in; set SHAUDI_SNAPSHOT=1")
        let container = try ScreenSnapshot.container()
        let playback = PlaybackManager()
        let sample = ScreenSnapshot.samples[0] // Queen - Bohemian Rhapsody
        let thumb = URL(string: "https://i.ytimg.com/vi/\(sample.id)/hqdefault.jpg")
        playback.seedManualSearchForTesting(
            PlayableTrack(youtubeVideoID: sample.id, title: sample.title, channelTitle: sample.artist, thumbnailURL: thumb, duration: 354)
        )
        let size = CGSize(width: 430, height: 932)
        func wrap<V: View>(_ view: V) -> some View {
            view.environmentObject(playback).environmentObject(AppearanceSettings.shared).modelContainer(container)
                .tint(AppearanceSettings.shared.primaryColor).background(ShaudiTheme.dashboardBackground)
        }
        attach(try await ScreenSnapshot.render(wrap(NowPlayingView(playbackManager: playback)), size: size, settle: 4), "artwork-now-playing")
        attach(try await ScreenSnapshot.render(wrap(QueueView(playbackManager: playback)), size: size, settle: 4), "artwork-queue")
    }
}

@MainActor
final class RadioSnapshotTests: XCTestCase {
    private func attach(_ data: Data, _ name: String) {
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func art(_ id: String) -> URL? { URL(string: "https://i.ytimg.com/vi/\(id)/hqdefault.jpg") }

    private func store(populated: Bool) -> (RadioStationStore, [RadioStation]) {
        let store = RadioStationStore(fileURL: nil, userDefaults: UserDefaults(suiteName: "radio-snap-\(UUID())")!)
        var made: [RadioStation] = []
        if populated {
            let s = ScreenSnapshot.samples
            // 0: a mix of four songs, named, pinned, with a few songs and exclusions.
            let mix = store.station(seededBy: s.prefix(4).map { RadioSeed(artist: $0.artist, title: $0.title, videoID: $0.id, artworkURL: art($0.id)) }, name: "Late Night Drives")!
            store.setPinned(true, for: mix.id)
            store.exclude(artist: "Katy Perry", from: mix.id)
            store.exclude(song: SongIdentity(artist: "Ed Sheeran", title: "Perfect"), from: mix.id)
            made.append(mix)
            // 1: a single-song station with its own settings.
            made.append(store.station(seededBy: SongIdentity(artist: s[4].artist, title: s[4].title), videoID: s[4].id, artworkURL: art(s[4].id)))
            var custom = RadioPreset.discovery.tuning; custom.variety = 0.85
            store.setOverride(custom, for: made[1].id)
            // 2: two songs.  3, 4: single songs.
            made.append(store.station(seededBy: [s[5], s[6]].map { RadioSeed(artist: $0.artist, title: $0.title, videoID: $0.id, artworkURL: art($0.id)) })!)
            made.append(store.station(seededBy: SongIdentity(artist: s[7].artist, title: s[7].title), videoID: s[7].id, artworkURL: art(s[7].id)))
            for (i, sample) in s.dropFirst().prefix(4).enumerated() {
                store.recordPlayed(stationID: made[0].id, identity: SongIdentity(artist: sample.artist, title: sample.title), videoID: sample.id,
                                   artworkURL: art(sample.id), at: Date().addingTimeInterval(Double(-i) * 600))
            }
            store.recordPlayed(stationID: made[3].id, identity: SongIdentity(artist: s[7].artist, title: s[7].title), videoID: s[7].id, artworkURL: art(s[7].id), at: Date().addingTimeInterval(-90))
        }
        return (store, made)
    }

    func testRadioScreens() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHAUDI_SNAPSHOT"] == "1", "Opt-in; set SHAUDI_SNAPSHOT=1")
        let container = try ScreenSnapshot.container()
        let playback = PlaybackManager()
        let sizes: [(String, CGSize)] = [("14pm", CGSize(width: 430, height: 932)), ("16", CGSize(width: 393, height: 852))]
        func wrap<V: View>(_ view: V) -> some View {
            view.environmentObject(playback).environmentObject(AppearanceSettings.shared).modelContainer(container)
                .tint(AppearanceSettings.shared.primaryColor).background(ShaudiTheme.dashboardBackground)
        }
        let (empty, _) = store(populated: false)
        let (full, stations) = store(populated: true)
        // A station whose artwork the listener chose (a generated gradient, saved by the shared artwork storage).
        let artworkID = UUID(); defer { ArtworkStorage.deletePlaylistImage(for: artworkID) }
        let gradient = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 600)).image { ctx in
            let colors = [UIColor(red: 0.95, green: 0.45, blue: 0.55, alpha: 1).cgColor, UIColor(red: 0.30, green: 0.18, blue: 0.55, alpha: 1).cgColor]
            let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1])!
            ctx.cgContext.drawLinearGradient(g, start: .zero, end: CGPoint(x: 600, y: 600), options: [])
        }
        try ArtworkStorage.savePlaylistImage(gradient, for: artworkID)
        full.setArtwork(artworkID, for: stations[3].id)
        full.rename(stations[3].id, to: "Sunday Morning")
        // And one whose artwork is an animated GIF, framed with a crop (the screenshot shows its first frame).
        let gifID = UUID(); defer { ArtworkStorage.deletePlaylistImage(for: gifID) }
        let gifData = NSMutableData()
        let dest = CGImageDestinationCreateWithData(gifData, "com.compuserve.gif" as CFString, 4, nil)!
        CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        for frame in 0..<4 {
            let img = UIGraphicsImageRenderer(size: CGSize(width: 480, height: 480)).image { ctx in
                let hue = CGFloat(frame) / 4
                let colors = [UIColor(hue: hue, saturation: 0.7, brightness: 0.95, alpha: 1).cgColor, UIColor(hue: hue + 0.25, saturation: 0.8, brightness: 0.5, alpha: 1).cgColor]
                ctx.cgContext.drawLinearGradient(CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1])!, start: .zero, end: CGPoint(x: 480, y: 480), options: [])
                UIColor.white.withAlphaComponent(0.9).setFill()
                ctx.cgContext.fillEllipse(in: CGRect(x: 90 + CGFloat(frame) * 40, y: 170, width: 140, height: 140))
            }
            CGImageDestinationAddImage(dest, img.cgImage!, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.2]] as CFDictionary)
        }
        CGImageDestinationFinalize(dest)
        try ArtworkStorage.savePlaylistGIF(gifData as Data, crop: ArtworkCrop(scale: 1.4, normalizedOffsetX: 0.1, normalizedOffsetY: 0), for: gifID)
        full.setArtwork(gifID, for: stations[1].id)

        for (label, size) in sizes {
            attach(try await ScreenSnapshot.render(wrap(RadioView(store: empty)), size: size), "radio-empty-\(label)")
            playback.setActiveRadioStationForTesting(stations[0].id)
            attach(try await ScreenSnapshot.render(wrap(RadioView(store: full)), size: size), "radio-home-\(label)")
            playback.setActiveRadioStationForTesting(nil)
            let tall = CGSize(width: size.width, height: 2700)
            attach(try await ScreenSnapshot.render(wrap(NavigationStack { RadioStationView(stationID: stations[0].id, store: full) }), size: size), "radio-station-mix-\(label)")
            attach(try await ScreenSnapshot.render(wrap(NavigationStack { RadioStationView(stationID: stations[0].id, startsExpanded: true, store: full) }), size: tall), "radio-station-mix-full-\(label)")
            attach(try await ScreenSnapshot.render(wrap(NavigationStack { RadioStationView(stationID: stations[1].id, startsExpanded: true, store: full) }), size: tall), "radio-station-single-full-\(label)")
            attach(try await ScreenSnapshot.render(wrap(RadioDefaultsView(store: full)), size: size), "radio-defaults-\(label)")
        }
    }

    /// The playback bar with a station playing: short name, a long name, and the bar without Radio for comparison.
    func testPlaybackBar() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHAUDI_SNAPSHOT"] == "1", "Opt-in; set SHAUDI_SNAPSHOT=1")
        await OfficialArtworkResolver.shared.clearCache()
        OfficialArtworkService.shared.clearMemoryCaches()
        let container = try ScreenSnapshot.container()
        let (store, stations) = store(populated: true)
        let long = store.station(seededBy: SongIdentity(artist: "Fairuz", title: "Sa’alouni El Nas"), videoID: "x", artworkURL: nil)
        store.rename(long.id, to: "Songs for a very long Sunday drive through the mountains")
        let playback = PlaybackManager()
        playback.seedManualSearchForTesting(PlayableTrack(youtubeVideoID: "fJ9rUzIMcZQ", title: "Bohemian Rhapsody", channelTitle: "Queen", thumbnailURL: art("fJ9rUzIMcZQ"), duration: 354))
        let longArtist = PlaybackManager()
        longArtist.seedManualSearchForTesting(PlayableTrack(youtubeVideoID: "kXYiU_JCYtU", title: "Numb", channelTitle: "Linkin Park & Jay-Z & Paul McCartney & Friends", thumbnailURL: art("kXYiU_JCYtU"), duration: 185))
        let size = CGSize(width: 393, height: 160)
        func bar(_ manager: PlaybackManager, station: UUID?) -> some View {
            manager.setActiveRadioStationForTesting(station)
            return VStack { Spacer(); MiniPlayerView(playbackManager: manager, radioStore: store, onOpen: {}, onOpenStation: { _ in }).padding(.horizontal, 8).padding(.bottom, 8) }
                .environmentObject(AppearanceSettings.shared).tint(AppearanceSettings.shared.primaryColor).background(ShaudiTheme.dashboardBackground)
        }
        attach(try await ScreenSnapshot.render(bar(playback, station: stations[0].id), size: size, safe: .zero), "playbar-radio-short")
        attach(try await ScreenSnapshot.render(bar(playback, station: long.id), size: size, safe: .zero), "playbar-radio-long-name")
        attach(try await ScreenSnapshot.render(bar(longArtist, station: long.id), size: size, safe: .zero), "playbar-radio-long-artist-and-name")
        attach(try await ScreenSnapshot.render(bar(playback, station: nil), size: size, safe: .zero), "playbar-no-radio")
        attach(try await ScreenSnapshot.render(bar(playback, station: stations[0].id).environment(\.dynamicTypeSize, .accessibility2), size: size, safe: .zero), "playbar-radio-ax2")
    }

    /// The "Why this song?" sheet, the seed picker and a confirmation, as the listener sees them.
    func testRadioSheets() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHAUDI_SNAPSHOT"] == "1", "Opt-in; set SHAUDI_SNAPSHOT=1")
        let (store, stations) = store(populated: true)
        var features = RecommendationCandidateFeatures(tags: ["classic rock", "glam rock"], country: "GB", channels: ["lb_rec_180", "rec_graph"], relevance: 0.8)
        features.supportedBy = ["Bohemian Rhapsody", "Numb"]
        let why = RadioExplanation.make(song: SongIdentity(artist: "Led Zeppelin", title: "Kashmir"), features: features, anchor: "Bohemian Rhapsody",
                                        seeds: ["Bohemian Rhapsody", "Numb"], steering: 0.1)
        let size = CGSize(width: 393, height: 852)
        let playback = PlaybackManager()
        func wrap<V: View>(_ view: V) -> some View {
            view.environmentObject(playback).environmentObject(AppearanceSettings.shared).tint(AppearanceSettings.shared.primaryColor).background(ShaudiTheme.dashboardBackground)
        }
        attach(try await ScreenSnapshot.render(wrap(RadioWhyView(explanation: why)), size: size), "radio-why")
        attach(try await ScreenSnapshot.render(wrap(RadioSeedPicker(mode: .add, stationID: stations[0].id, store: store)), size: size, settle: 1.5), "radio-seed-picker")
        store.notice = nil
        let toast = ZStack { ShaudiTheme.dashboardBackground; VStack { Spacer(); Text("Added to Late Night Drives").font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline).weight(.semibold)).foregroundStyle(.white).padding(.horizontal, 16).padding(.vertical, 11).shaudiGlassSurface(in: Capsule(), tint: ShaudiTheme.accent.opacity(0.25)).padding(.bottom, 120) } }
        attach(try await ScreenSnapshot.render(wrap(toast), size: size), "radio-confirmation")
    }

    /// The real app shell with the new tab bar (Library selected).
    func testTabBar() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHAUDI_SNAPSHOT"] == "1", "Opt-in; set SHAUDI_SNAPSHOT=1")
        let container = try ScreenSnapshot.container()
        let playback = PlaybackManager()
        for (label, size) in [("14pm", CGSize(width: 430, height: 932)), ("16", CGSize(width: 393, height: 852))] {
            let view = ContentView().environmentObject(playback).environmentObject(AppearanceSettings.shared).modelContainer(container)
                .tint(AppearanceSettings.shared.primaryColor)
            attach(try await ScreenSnapshot.render(view, size: size), "shell-\(label)")
        }
    }

    /// Accessibility text sizes must not break layout.
    func testRadioLargeText() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHAUDI_SNAPSHOT"] == "1", "Opt-in; set SHAUDI_SNAPSHOT=1")
        let container = try ScreenSnapshot.container()
        let playback = PlaybackManager()
        let (full, stations) = store(populated: true)
        let size = CGSize(width: 393, height: 852)
        func wrap<V: View>(_ view: V) -> some View {
            view.environment(\.dynamicTypeSize, .accessibility3).environmentObject(playback).environmentObject(AppearanceSettings.shared)
                .modelContainer(container).tint(AppearanceSettings.shared.primaryColor).background(ShaudiTheme.dashboardBackground)
        }
        playback.setActiveRadioStationForTesting(stations[0].id)
        attach(try await ScreenSnapshot.render(wrap(RadioView(store: full)), size: size), "radio-home-ax3")
        playback.setActiveRadioStationForTesting(nil)
        attach(try await ScreenSnapshot.render(wrap(NavigationStack { RadioStationView(stationID: stations[1].id, startsExpanded: true, store: full) }), size: CGSize(width: 393, height: 2600)), "radio-station-ax3")
    }
}
