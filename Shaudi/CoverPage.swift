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
            let isPastName = offset > (isLandscape ? 120 : coverHeight - 96)
            if scroll.isPastName != isPastName { scroll.isPastName = isPastName }
        }
        .clearsTray()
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
        .overlay(alignment: .top) { TopFade(strength: scroll.isPastName ? 1 : 0.5) }
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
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
            // Night reaches down over the top, so a white cover does not glare behind the clock and the buttons.
            .overlay {
                LinearGradient(
                    stops: [
                        .init(color: ShaudiTheme.dashboardBackground.opacity(0.6), location: 0),
                        .init(color: ShaudiTheme.dashboardBackground.opacity(0.2), location: 0.45)
                    ],
                    startPoint: .top, endPoint: .bottom
                )
            }
            .padding(.horizontal, -ShaudiTheme.margin)
            .accessibilityHidden(true)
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
