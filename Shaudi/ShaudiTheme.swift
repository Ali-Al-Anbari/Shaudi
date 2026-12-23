import SwiftUI
import UIKit

/// One night for every page. The listener's two colours and two fonts come from `AppearanceSettings`; everything else is
/// fixed, so every page reads as the same room.
@MainActor
enum ShaudiTheme {
    // MARK: Colour

    /// The listener's own colours, exactly as chosen: filled buttons, glows, the playing song.
    static var accent: Color { AppearanceSettings.shared.primaryColor }
    static var lavender: Color { AppearanceSettings.shared.secondaryColor }
    /// The same colours as text or small symbols, lifted just far enough to be read.
    static var accentText: Color { AppearanceSettings.shared.primaryTextColor }
    static var lavenderText: Color { AppearanceSettings.shared.secondaryTextColor }
    /// Text and symbols on a shape filled with the accent.
    static var onAccent: Color { AppearanceSettings.shared.onPrimaryColor }

    static let dashboardBackground = Color(red: 0.035, green: 0.028, blue: 0.045)
    /// Windows that lie over a page, one step lighter than it.
    static let sheetBackground = Color(red: 0.078, green: 0.068, blue: 0.092)
    static let dashboardCard = Color(red: 0.105, green: 0.095, blue: 0.12)
    /// Where a picture belongs: night with a breath of the listener's first colour.
    static var dashboardPlaceholder: Color { AppearanceSettings.shared.placeholderColor }
    /// The ground of a button beside the main one.
    static var quietGround: Color { accentText.opacity(0.17) }
    static let dashboardPrimaryText = Color(white: 0.96)
    static let dashboardSecondaryText = Color(red: 0.71, green: 0.67, blue: 0.71)
    static let hairline = Color.white.opacity(0.09)
    /// The ground of a button that takes something away; white reads on it.
    static let danger = Color(red: 0.76, green: 0.16, blue: 0.21)
    /// Words that say what went wrong.
    static let dangerText = Color(red: 1, green: 0.53, blue: 0.5)

    // MARK: Measure

    /// The left and right edge of every page.
    static let margin: CGFloat = 20
    /// Fields, settings and letters. Songs have no card.
    static let cardRadius: CGFloat = 18

    /// Bigger pictures have rounder corners, so a small cover never turns into a pill.
    static func coverRadius(_ side: CGFloat) -> CGFloat { min(24, max(7, side * 0.13)) }

    // MARK: Type

    /// Names and page titles, in the listener's heading font. `text` lets a name the font has no letters for, such as an
    /// Arabic one, be written by hand as well.
    static func scriptFont(size: CGFloat, relativeTo textStyle: Font.TextStyle = .title, for text: String? = nil) -> Font {
        let font = AppearanceSettings.shared.primaryFont
        let choice = text.map(LyricsTextNormalizer.containsArabic) == true ? font.arabic : font.latin(size: size)
        guard UIFont(name: choice.name, size: size) != nil else {
            return .system(size: size, weight: .semibold, design: .rounded)
        }
        return .custom(choice.name, size: (size * choice.scale).rounded(), relativeTo: textStyle)
    }

    /// Everything else, in the listener's text font.
    static func bodyFont(size: CGFloat, relativeTo textStyle: Font.TextStyle = .body) -> Font {
        let font = AppearanceSettings.shared.secondaryFont
        guard UIFont(name: font.fontName, size: size) != nil else { return .system(size: size, design: .serif) }
        return .custom(font.fontName, size: (size * font.scale).rounded(), relativeTo: textStyle)
    }

    // MARK: Contrast

    /// `color` lifted toward white only as far as small text needs to reach 4.5:1 on Shaudi's cards and bars.
    static func legible(_ color: Color) -> Color {
        guard let (r, g, b) = components(color) else { return color }
        let barLuminance: CGFloat = 0.02
        for step in 0...12 {
            let t = CGFloat(step) * 0.05
            let (lr, lg, lb) = (r + (1 - r) * t, g + (1 - g) * t, b + (1 - b) * t)
            if (luminance(lr, lg, lb) + 0.05) / (barLuminance + 0.05) >= 4.5 { return Color(red: lr, green: lg, blue: lb) }
        }
        return Color(red: r + (1 - r) * 0.6, green: g + (1 - g) * 0.6, blue: b + (1 - b) * 0.6)
    }

    /// White or black, whichever reads better on `color`.
    static func contrasting(_ color: Color) -> Color {
        guard let (r, g, b) = components(color) else { return .white }
        let l = luminance(r, g, b)
        return 1.05 / (l + 0.05) >= (l + 0.05) / 0.05 ? .white : .black
    }

    /// Nearly black in the hue of `color`, so white, grey and coloured text all read on it.
    static func placeholder(_ color: Color) -> Color {
        guard let (r, g, b) = components(color) else { return dashboardCard }
        return Color(red: 0.03 + r * 0.075, green: 0.03 + g * 0.075, blue: 0.03 + b * 0.075)
    }

    /// A picture's colour as light for a whole page: dimmed until white and grey text stay readable on it.
    static func roomLight(_ color: Color) -> Color {
        guard let (r, g, b) = components(color) else { return color }
        let maximum: CGFloat = 0.045
        let l = luminance(r, g, b)
        guard l > maximum else { return color }
        // Luminance follows roughly the 2.2nd power of the stored value.
        let k = pow(maximum / l, 1 / 2.2)
        return Color(red: r * k, green: g * k, blue: b * k)
    }

    private static func components(_ color: Color) -> (CGFloat, CGFloat, CGFloat)? {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        return UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a) ? (r, g, b) : nil
    }

    private static func luminance(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGFloat {
        func lin(_ v: CGFloat) -> CGFloat { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
    }
}
