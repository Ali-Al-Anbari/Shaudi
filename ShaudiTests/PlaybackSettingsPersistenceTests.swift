import XCTest
@testable import Shaudi

@MainActor
final class PlaybackSettingsPersistenceTests: XCTestCase {
    private func settingsSuite() -> String {
        let suite = UUID().uuidString
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return suite
    }

    func testDefaultManagerIgnoresTheUsersSavedPlaybackSettings() {
        let real = UserDefaults.standard
        let saved = (real.object(forKey: "shaudi.playback.shuffleEnabled"), real.object(forKey: "shaudi.playback.repeatMode"))
        let manager = PlaybackManager()
        manager.toggleShuffle()
        manager.toggleRepeatMode()

        XCTAssertFalse(PlaybackManager().isShuffleEnabled, "Each default manager starts clean")
        XCTAssertEqual(real.object(forKey: "shaudi.playback.shuffleEnabled") as? Bool, saved.0 as? Bool)
        XCTAssertEqual(real.object(forKey: "shaudi.playback.repeatMode") as? String, saved.1 as? String)
    }

    private func settings(_ suite: String) -> AppearanceSettings {
        AppearanceSettings(defaults: UserDefaults(suiteName: suite)!)
    }

    func testFreshSettingsUsePlaybackDefaults() {
        let manager = PlaybackManager(appearanceSettings: settings(settingsSuite()))
        XCTAssertFalse(manager.isShuffleEnabled)
        XCTAssertEqual(manager.repeatMode, .off)
    }

    func testShuffleRestoresAcrossManagerInitialization() {
        let suite = settingsSuite()
        let settings = settings(suite)
        let first = PlaybackManager(appearanceSettings: settings)
        first.toggleShuffle()

        XCTAssertTrue(PlaybackManager(appearanceSettings: self.settings(suite)).isShuffleEnabled)
    }

    func testEveryRepeatModeRestoresAcrossManagerInitialization() {
        let suite = settingsSuite()
        let manager = PlaybackManager(appearanceSettings: settings(suite))

        // off -> playlist -> one -> off, each written by the manager itself.
        for expected in [PlaybackManager.RepeatMode.playlist, .one, .off] {
            manager.toggleRepeatMode()
            XCTAssertEqual(manager.repeatMode, expected)
            XCTAssertEqual(PlaybackManager(appearanceSettings: settings(suite)).repeatMode, expected)
        }
    }
}
