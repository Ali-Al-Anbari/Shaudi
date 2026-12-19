import SwiftData
import SwiftUI
import UIKit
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
}

@MainActor
final class RadioSnapshotTests: XCTestCase {
    private func attach(_ data: Data, _ name: String) {
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func store(populated: Bool) -> (RadioStationStore, [RadioStation]) {
        let store = RadioStationStore(fileURL: nil, userDefaults: UserDefaults(suiteName: "radio-snap-\(UUID())")!)
        var made: [RadioStation] = []
        if populated {
            for sample in ScreenSnapshot.samples.prefix(5) {
                let url = URL(string: "https://i.ytimg.com/vi/\(sample.id)/hqdefault.jpg")
                made.append(store.station(seededBy: SongIdentity(artist: sample.artist, title: sample.title), videoID: sample.id, artworkURL: url))
            }
            for (i, sample) in ScreenSnapshot.samples.dropFirst().prefix(4).enumerated() {
                store.recordPlayed(stationID: made[0].id, identity: SongIdentity(artist: sample.artist, title: sample.title), videoID: sample.id,
                                   artworkURL: URL(string: "https://i.ytimg.com/vi/\(sample.id)/hqdefault.jpg"), at: Date().addingTimeInterval(Double(-i) * 600))
            }
            var custom = RadioPreset.discovery.tuning; custom.variety = 0.85
            store.setOverride(custom, for: made[1].id)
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
        for (label, size) in sizes {
            attach(try await ScreenSnapshot.render(wrap(RadioView(store: empty)), size: size), "radio-empty-\(label)")
            playback.setActiveRadioStationForTesting(nil)
            attach(try await ScreenSnapshot.render(wrap(RadioView(store: full)), size: size), "radio-home-\(label)")
            playback.setActiveRadioStationForTesting(stations[0].id)
            attach(try await ScreenSnapshot.render(wrap(RadioView(store: full)), size: size), "radio-home-onair-\(label)")
            playback.setActiveRadioStationForTesting(nil)
            let tall = CGSize(width: size.width, height: 2300)
            attach(try await ScreenSnapshot.render(wrap(NavigationStack { RadioStationView(stationID: stations[0].id, store: full) }), size: size), "radio-station-\(label)")
            attach(try await ScreenSnapshot.render(wrap(NavigationStack { RadioStationView(stationID: stations[1].id, startsExpanded: true, store: full) }), size: tall), "radio-station-full-\(label)")
            attach(try await ScreenSnapshot.render(wrap(RadioDefaultsView(store: full)), size: size), "radio-defaults-\(label)")
        }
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
