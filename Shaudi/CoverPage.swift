//
//  CoverPage.swift
//  Shaudi
//

import SwiftUI

/// How far the page has scrolled. Only `CoverLight` follows the offset, so scrolling never redraws the songs.
@Observable
final class CoverScroll {
    fileprivate(set) var offset: CGFloat = 0
    /// True once the name has left the screen; the bar then shows it instead.
    fileprivate(set) var isPastName = false
}

/// A page that belongs to a picture: a playlist, a station. The picture runs from edge to edge behind the clock, its name
/// is written across the lower edge, and its colour falls on down the page.
struct CoverPage<Cover: View, Details: View, Controls: View, BarButton: View, Rows: View>: View {
    let name: String
    /// The picture's own colour; nil until it is known, or when the picture has none.
    let light: Color?
    /// False while there is nothing to show; the name then starts near the top.
    var hasCover = true
    @ViewBuilder let cover: Cover
    @ViewBuilder let details: Details
    @ViewBuilder let controls: Controls
    /// Shown beside the small name once the big one has scrolled away.
    @ViewBuilder let barButton: BarButton
    @ViewBuilder let rows: Rows

    private let appearance = AppearanceSettings.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scroll = CoverScroll()
    @State private var size = CGSize(width: 393, height: 852)

    private var isLandscape: Bool { size.width > size.height }
    private var coverHeight: CGFloat { hasCover ? min(size.width * 0.94, size.height * 0.46) : size.height * 0.26 }

    var body: some View {
        let light = ShaudiTheme.roomLight(light ?? appearance.primaryColor)
        List {
            header(light)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            rows
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 1)
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { _, offset in
            scroll.offset = offset
            // A window that is still opening has no height yet; without a floor, its top would count as scrolled.
            let isPastName = offset > (isLandscape ? 120 : max(coverHeight - 96, 60))
            if scroll.isPastName != isPastName { scroll.isPastName = isPastName }
        }
        .clearsTray()
        .modifier(ClearUpperEdge())
        .ignoresSafeArea(.container, edges: .top)
        .onGeometryChange(for: CGSize.self) { proxy in
            CGSize(
                width: proxy.size.width,
                height: proxy.size.height + proxy.safeAreaInsets.top + proxy.safeAreaInsets.bottom
            )
        } action: { size = $0 }
        .background {
            CoverLight(color: light, height: isLandscape ? 360 : max(coverHeight * 2, size.height * 0.6), scroll: scroll)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.5), value: light)
        }
        .overlay(alignment: .top) {
            let showsPicture = hasCover && !isLandscape && !scroll.isPastName
            ZStack(alignment: .top) {
                TopFade(strength: scroll.isPastName ? 1 : 0.5).opacity(showsPicture ? 0 : 1)
                // From iOS 26 on, the clock and the buttons turn dark or light by themselves, as the picture behind them asks.
                if #unavailable(iOS 26) { CornerShade(color: light, reach: 2.8).opacity(showsPicture ? 1 : 0) }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: showsPicture)
        }
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text(name)
                    .font(ShaudiTheme.scriptFont(size: 23, relativeTo: .headline, for: name))
                    .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                    .lineLimit(1)
                    .opacity(scroll.isPastName ? 1 : 0)
                    .accessibilityHidden(!scroll.isPastName)
            }
            if scroll.isPastName {
                ToolbarItem(placement: .topBarTrailing) { barButton }
            }
        }
    }

    @ViewBuilder
    private func header(_ light: Color) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            if isLandscape {
                HStack(alignment: .bottom, spacing: 22) {
                    if hasCover {
                        cover
                            .frame(width: 150, height: 150)
                            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                            .accessibilityHidden(true)
                    }
                    title
                }
                .padding(.top, 80)
            } else {
                title
                    .background { if hasCover { NameScrim(color: light).padding(.horizontal, -ShaudiTheme.margin) } }
                    .frame(maxWidth: .infinity, minHeight: coverHeight, alignment: .bottom)
                    .background { if hasCover { picture } }
            }
            controls
        }
        .padding(.horizontal, ShaudiTheme.margin)
        .padding(.bottom, 14)
    }

    /// An Arabic name starts on the right, and what is said about it follows.
    private var title: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name)
                // A long name is written smaller, so it stays on the picture instead of covering it.
                .font(ShaudiTheme.scriptFont(size: name.count > 20 ? 42 : 56, relativeTo: .largeTitle, for: name))
                .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                .lineLimit(4)
                .minimumScaleFactor(0.5)
                .shadow(color: ShaudiTheme.dashboardBackground.opacity(0.6), radius: 8)
                .accessibilityAddTraits(.isHeader)
            details
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.layoutDirection, LyricsTextNormalizer.containsArabic(name) ? .rightToLeft : .leftToRight)
    }

    private var picture: some View {
        cover
            // Pulling the page down stretches the picture instead of tearing it off the top edge.
            .visualEffect { content, proxy in
                let pull = max(0, proxy.frame(in: .scrollView).minY)
                return content.scaleEffect(1 + pull / max(1, proxy.size.height), anchor: .bottom)
            }
            .padding(.horizontal, -ShaudiTheme.margin)
            .accessibilityHidden(true)
    }
}

/// The system blurs whatever scrolls under the bar, which would veil the top of every picture.
struct ClearUpperEdge: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) { content.scrollEdgeEffectHidden(true, for: .top) } else { content }
    }
}

/// For a page with a picture at the top and no buttons above it. From iOS 26 on, a bar that is there but empty takes no room
/// and lets the clock turn dark or light as the picture behind it asks.
struct EmptyBarOverPicture: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content
                .modifier(ClearUpperEdge())
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
        } else {
            content.toolbarVisibility(.hidden, for: .navigationBar)
        }
    }
}

/// Lies behind a name written on a picture and belongs to the name, so it reaches as high as the name needs. Dense enough
/// that lettering in the picture does not run through the name, short enough to leave the rest of the picture clear. Plain
/// gradients, not a mask, so a moving cover stays cheap to draw.
struct NameScrim: View {
    /// The page's own colour, in which the picture ends.
    let color: Color
    private let rise: CGFloat = 84

    var body: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [color.opacity(0), color.opacity(0.8)], startPoint: .top, endPoint: .bottom)
                .frame(height: rise)
            LinearGradient(
                stops: [.init(color: color.opacity(0.8), location: 0), .init(color: color, location: 0.7)],
                startPoint: .top, endPoint: .bottom
            )
        }
        .padding(.top, -rise)
    }
}

/// The night behind such a page. The light travels with the picture and leaves plain night behind.
private struct CoverLight: View {
    let color: Color
    let height: CGFloat
    let scroll: CoverScroll

    var body: some View {
        ShaudiTheme.dashboardBackground
            .overlay(alignment: .top) {
                LinearGradient(
                    stops: [
                        .init(color: color, location: 0), .init(color: color, location: 0.5),
                        .init(color: color.opacity(0), location: 1)
                    ],
                    startPoint: .top, endPoint: .bottom
                )
                .frame(height: height)
                .offset(y: -scroll.offset)
            }
            .clipped()
            .ignoresSafeArea()
    }
}

/// Before iOS 26 the clock is always white. It and the battery stand on a picture's two upper corners; only these darken, as
/// in an old photograph and in the page's own colour.
struct CornerShade: View {
    let color: Color
    /// How far down it goes, in heights of the clock's strip.
    var reach = 1.7

    var body: some View {
        GeometryReader { proxy in
            HStack(spacing: 0) {
                corner(.topLeading)
                Spacer(minLength: 0)
                corner(.topTrailing)
            }
            .frame(height: proxy.safeAreaInsets.top * reach)
            .ignoresSafeArea(edges: .top)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func corner(_ corner: UnitPoint) -> some View {
        // Darker than the page, so it cannot be seen at all on a dark picture.
        let shade = color.mix(with: .black, by: 0.65)
        return EllipticalGradient(
            stops: [
                .init(color: shade.opacity(0.62), location: 0), .init(color: shade.opacity(0.5), location: 0.4),
                .init(color: shade.opacity(0.14), location: 0.75), .init(color: shade.opacity(0), location: 1)
            ],
            center: corner, startRadiusFraction: 0, endRadiusFraction: 1
        )
        .frame(width: 176)
    }
}

/// Keeps the clock and the bar's buttons readable over whatever scrolls behind them.
struct TopFade: View {
    /// Light over a picture, solid once songs pass behind the bar.
    var strength: Double = 1

    var body: some View {
        GeometryReader { proxy in
            LinearGradient(
                stops: [
                    .init(color: ShaudiTheme.dashboardBackground.opacity(strength), location: 0),
                    .init(color: ShaudiTheme.dashboardBackground.opacity(strength * 0.96), location: 0.72),
                    .init(color: ShaudiTheme.dashboardBackground.opacity(0), location: 1)
                ],
                startPoint: .top, endPoint: .bottom
            )
            .frame(height: proxy.safeAreaInsets.top + 18)
            .ignoresSafeArea(edges: .top)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
