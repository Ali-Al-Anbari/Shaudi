import Combine
import SwiftUI
import UIKit

/// Observable, so every view that uses one of the listener's fonts or colours through `ShaudiTheme` is redrawn when it
/// changes, however small it is. `ObservableObject` only lets it travel as an environment object.
@MainActor @Observable
final class AppearanceSettings: ObservableObject {
    enum PrimaryFont: String, CaseIterable, Identifiable {
        case snellRoundhand = "Snell Roundhand"
        case baskerville = "Baskerville"
        case georgia = "Georgia"

        var id: String { rawValue }

        var fontName: String {
            switch self {
            case .snellRoundhand:
                return "SnellRoundhand"
            case .baskerville:
                return "Baskerville"
            case .georgia:
                return "Georgia"
            }
        }

        /// The cut and size for Latin names. A script's hairlines vanish when it is small, so there it uses its
        /// heavier cut. The sizes make the three fonts look equally large: Georgia's letters are a third taller.
        func latin(size: CGFloat) -> (name: String, scale: CGFloat) {
            switch self {
            case .snellRoundhand: (size < 44 ? "SnellRoundhand-Bold" : fontName, 1)
            case .baskerville: (size < 30 ? "Baskerville-SemiBold" : fontName, 0.9)
            case .georgia: (fontName, 0.8)
            }
        }

        /// None of the three has Arabic letters. Mishafi is written with a pen, like Snell Roundhand.
        var arabic: (name: String, scale: CGFloat) {
            self == .snellRoundhand ? ("DiwanMishafi", 1.25) : ("TimesNewRomanPSMT", 0.9)
        }
    }

    enum SecondaryFont: String, CaseIterable, Identifiable {
        case timesNewRoman = "Times New Roman"
        case avenirNext = "Avenir Next"
        case georgia = "Georgia"

        var id: String { rawValue }

        var fontName: String {
            switch self {
            case .timesNewRoman:
                return "Times New Roman"
            case .avenirNext:
                return "Avenir Next"
            case .georgia:
                return "Georgia"
            }
        }

        /// The letters of the other two are larger than those of Times New Roman, for which every size was chosen.
        var scale: CGFloat { self == .timesNewRoman ? 1 : 0.93 }
    }

    static let shared = AppearanceSettings()

    /// Where PlaybackManager keeps shuffle and repeat. Hosted test runs get a clean,
    /// separate domain so they never read or change the user's saved choices.
    static var playback: AppearanceSettings {
#if DEBUG
        if NSClassFromString("XCTestCase") != nil {
            let suite = "ShaudiTests.playback"
            UserDefaults.standard.removePersistentDomain(forName: suite)
            return AppearanceSettings(defaults: UserDefaults(suiteName: suite)!)
        }
#endif
        return shared
    }

    static let defaultPrimaryColor = Color(red: 0.62, green: 0.34, blue: 0.48)
    static let defaultSecondaryColor = Color(red: 0.58, green: 0.51, blue: 0.72)

    var primaryFont: PrimaryFont {
        didSet {
            defaults.set(primaryFont.rawValue, forKey: Keys.primaryFont)
        }
    }

    var secondaryFont: SecondaryFont {
        didSet {
            defaults.set(secondaryFont.rawValue, forKey: Keys.secondaryFont)
        }
    }

    var primaryColor: Color {
        didSet {
            save(primaryColor, forKey: Keys.primaryColor)
            primaryTextColor = ShaudiTheme.legible(primaryColor)
            onPrimaryColor = ShaudiTheme.contrasting(primaryColor)
            placeholderColor = ShaudiTheme.placeholder(primaryColor)
        }
    }

    var secondaryColor: Color {
        didSet {
            save(secondaryColor, forKey: Keys.secondaryColor)
            secondaryTextColor = ShaudiTheme.legible(secondaryColor)
        }
    }

    /// The two colours as readable text, and the text that reads on the first one. Worked out once per change.
    private(set) var primaryTextColor: Color
    private(set) var onPrimaryColor: Color
    private(set) var placeholderColor: Color
    private(set) var secondaryTextColor: Color

    var loveLettersEnabled: Bool {
        didSet {
            defaults.set(loveLettersEnabled, forKey: Keys.loveLettersEnabled)
        }
    }

    var shuffleEnabled: Bool {
        didSet { defaults.set(shuffleEnabled, forKey: Keys.shuffleEnabled) }
    }

    var repeatMode = "off" {
        didSet { defaults.set(repeatMode, forKey: Keys.repeatMode) }
    }

    private(set) var bannerRevision = UUID()

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        primaryFont = PrimaryFont(
            rawValue: defaults.string(forKey: Keys.primaryFont) ?? ""
        ) ?? .snellRoundhand
        secondaryFont = SecondaryFont(
            rawValue: defaults.string(forKey: Keys.secondaryFont) ?? ""
        ) ?? .timesNewRoman
        let primary = Self.loadColor(
            forKey: Keys.primaryColor,
            defaultValue: Self.defaultPrimaryColor,
            defaults: defaults
        )
        let secondary = Self.loadColor(
            forKey: Keys.secondaryColor,
            defaultValue: Self.defaultSecondaryColor,
            defaults: defaults
        )
        primaryColor = primary
        secondaryColor = secondary
        primaryTextColor = ShaudiTheme.legible(primary)
        onPrimaryColor = ShaudiTheme.contrasting(primary)
        placeholderColor = ShaudiTheme.placeholder(primary)
        secondaryTextColor = ShaudiTheme.legible(secondary)
        loveLettersEnabled = defaults.object(forKey: Keys.loveLettersEnabled) as? Bool ?? true
        shuffleEnabled = defaults.object(forKey: Keys.shuffleEnabled) as? Bool ?? false
        repeatMode = defaults.string(forKey: Keys.repeatMode) ?? "off"
    }

    /// Whether fonts and colours are the ones the app came with. Only the picker's rounding may differ.
    var isOriginal: Bool {
        primaryFont == .snellRoundhand && secondaryFont == .timesNewRoman
            && Self.isSame(primaryColor, Self.defaultPrimaryColor) && Self.isSame(secondaryColor, Self.defaultSecondaryColor)
    }

    private static func isSame(_ first: Color, _ second: Color) -> Bool {
        let (a, b) = (first.resolve(in: EnvironmentValues()), second.resolve(in: EnvironmentValues()))
        return abs(a.red - b.red) < 0.004 && abs(a.green - b.green) < 0.004 && abs(a.blue - b.blue) < 0.004
    }

    func restoreDefaults() {
        primaryFont = .snellRoundhand
        secondaryFont = .timesNewRoman
        primaryColor = Self.defaultPrimaryColor
        secondaryColor = Self.defaultSecondaryColor
    }

    func bannerDidChange() {
        bannerRevision = UUID()
    }

    /// Re-reads all persisted appearance and playback preferences from UserDefaults (e.g. after backup restore).
    func reloadFromDefaults() {
        primaryFont = PrimaryFont(
            rawValue: defaults.string(forKey: Keys.primaryFont) ?? ""
        ) ?? .snellRoundhand
        secondaryFont = SecondaryFont(
            rawValue: defaults.string(forKey: Keys.secondaryFont) ?? ""
        ) ?? .timesNewRoman
        primaryColor = Self.loadColor(
            forKey: Keys.primaryColor,
            defaultValue: Self.defaultPrimaryColor,
            defaults: defaults
        )
        secondaryColor = Self.loadColor(
            forKey: Keys.secondaryColor,
            defaultValue: Self.defaultSecondaryColor,
            defaults: defaults
        )
        loveLettersEnabled = defaults.object(forKey: Keys.loveLettersEnabled) as? Bool ?? true
        shuffleEnabled = defaults.object(forKey: Keys.shuffleEnabled) as? Bool ?? false
        repeatMode = defaults.string(forKey: Keys.repeatMode) ?? "off"
        bannerRevision = UUID()
    }

    private enum Keys {
        static let primaryFont = "shaudi.appearance.primaryFont"
        static let secondaryFont = "shaudi.appearance.secondaryFont"
        static let primaryColor = "shaudi.appearance.primaryColor"
        static let secondaryColor = "shaudi.appearance.secondaryColor"
        static let loveLettersEnabled = "shaudi.appearance.loveLettersEnabled"
        static let shuffleEnabled = "shaudi.playback.shuffleEnabled"
        static let repeatMode = "shaudi.playback.repeatMode"
    }

    private struct ColorComponents: Codable {
        let red: Double
        let green: Double
        let blue: Double
        let alpha: Double
    }

    private func save(_ color: Color, forKey key: String) {
        let uiColor = UIColor(color)
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0

        guard uiColor.getRed(&red, green: &green, blue: &blue, alpha: &alpha),
              let data = try? JSONEncoder().encode(
                ColorComponents(
                    red: Double(red),
                    green: Double(green),
                    blue: Double(blue),
                    alpha: Double(alpha)
                )
              )
        else {
            return
        }

        defaults.set(data, forKey: key)
    }

    private static func loadColor(
        forKey key: String,
        defaultValue: Color,
        defaults: UserDefaults
    ) -> Color {
        guard
            let data = defaults.data(forKey: key),
            let components = try? JSONDecoder().decode(ColorComponents.self, from: data)
        else {
            return defaultValue
        }

        return Color(
            .sRGB,
            red: components.red,
            green: components.green,
            blue: components.blue,
            opacity: components.alpha
        )
    }
}
