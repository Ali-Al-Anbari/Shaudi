//
//  PageParts.swift
//  Shaudi
//

import SwiftUI

// The few parts every page is made of. A page has one handwritten title, sections with handwritten headings, one kind of
// main button, and the same way of saying that something is empty or went wrong.

/// The night behind a page without a picture, with a little of the listener's own colour falling from the top.
struct PageBackground: View {
    var light: Color?

    var body: some View {
        ShaudiTheme.dashboardBackground
            .overlay(alignment: .top) {
                LinearGradient(
                    colors: [light ?? ShaudiTheme.roomLight(ShaudiTheme.accent).opacity(0.7), .clear],
                    startPoint: .top, endPoint: .bottom
                )
                .frame(height: 320)
            }
            .ignoresSafeArea()
    }
}

extension View {
    /// The room around a scrolling page: its light, and a fade that keeps the clock readable once something passes behind it.
    func pageRoom(light: Color? = nil) -> some View { modifier(PageRoom(light: light)) }
}

private struct PageRoom: ViewModifier {
    let light: Color?
    @ObservedObject private var appearance = AppearanceSettings.shared
    @State private var isScrolled = false

    func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
            .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top > 6 } action: { _, value in
                withAnimation(.easeOut(duration: 0.2)) { isScrolled = value }
            }
            .background { PageBackground(light: light) }
            .overlay(alignment: .top) { TopFade(strength: isScrolled ? 1 : 0) }
    }
}

/// A page's name, with the page's own buttons beside it.
struct PageTitle<Actions: View>: View {
    let title: String
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(spacing: 4) {
            Text(title)
                .font(ShaudiTheme.scriptFont(size: 42, relativeTo: .largeTitle))
                .foregroundStyle(ShaudiTheme.accentText)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            actions
        }
        .frame(minHeight: 52)
    }
}

extension PageTitle where Actions == EmptyView {
    init(_ title: String) { self.init(title: title) { EmptyView() } }
}

/// A symbol in a page's title row: a full touch target with a spoken name.
struct PageAction: View {
    let title: String
    let systemImage: String

    var body: some View {
        Image(systemName: systemImage)
            .font(.title3.weight(.semibold))
            .foregroundStyle(ShaudiTheme.accentText)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .accessibilityLabel(title)
    }
}

struct SectionTitle: View {
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .font(ShaudiTheme.scriptFont(size: 29, relativeTo: .title2))
            .foregroundStyle(ShaudiTheme.accentText)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Empty, offline, not found, failed: what happened, and the one thing that helps.
struct QuietNote: View {
    let systemImage: String
    let title: String
    var message: String?
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(ShaudiTheme.lavenderText)
                .accessibilityHidden(true)
            Text(title)
                .font(ShaudiTheme.bodyFont(size: 20, relativeTo: .title3).weight(.semibold))
                .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
            if let message {
                Text(message)
                    .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .body))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            }
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(MainButtonStyle(fillsWidth: false))
                    .padding(.top, 8)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 320)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
    }
}

/// The one main action of a page or window, filled with the listener's colour.
struct MainButtonStyle: ButtonStyle {
    var fillsWidth = true
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(ShaudiTheme.bodyFont(size: 18, relativeTo: .headline).weight(.semibold))
            .foregroundStyle(ShaudiTheme.onAccent)
            .padding(.horizontal, 24)
            .frame(maxWidth: fillsWidth ? .infinity : nil, minHeight: 52)
            .background(ShaudiTheme.accent, in: Capsule())
            .contentShape(Capsule())
            .opacity(isEnabled ? 1 : 0.4)
            .modifier(PressEffect(isPressed: configuration.isPressed))
    }
}

/// Everything beside the main action.
struct QuietButtonStyle: ButtonStyle {
    var fillsWidth = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .body).weight(.semibold))
            .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
            .padding(.horizontal, 18)
            .frame(maxWidth: fillsWidth ? .infinity : nil, minHeight: 46)
            .background(.white.opacity(0.09), in: Capsule())
            .contentShape(Capsule())
            .opacity(isEnabled ? 1 : 0.4)
            .modifier(PressEffect(isPressed: configuration.isPressed))
    }
}

struct PressEffect: ViewModifier {
    let isPressed: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .scaleEffect(isPressed && !reduceMotion ? 0.97 : 1)
            .opacity(isPressed ? 0.88 : 1)
            .animation(.easeOut(duration: 0.14), value: isPressed)
    }
}

extension View {
    /// A line of a page's list: on the page's margin, with nothing drawn around it.
    func pageRow(top: CGFloat = 0, bottom: CGFloat = 0) -> some View {
        listRowInsets(EdgeInsets(top: top, leading: ShaudiTheme.margin, bottom: bottom, trailing: ShaudiTheme.margin))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }

    /// The inside of a window: Shaudi's colours and text font instead of the system's grey.
    func shaudiSheet() -> some View {
        scrollContentBackground(.hidden)
            .background(ShaudiTheme.sheetBackground)
            .font(ShaudiTheme.bodyFont(size: 17))
            .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
            .tint(ShaudiTheme.accentText)
            .presentationBackground(ShaudiTheme.sheetBackground)
            // Rows pass under the title, so the bar needs a ground of its own.
            .toolbarBackground(ShaudiTheme.sheetBackground, for: .navigationBar)
            .toolbarBackgroundVisibility(.visible, for: .navigationBar)
    }

    /// The window's main button, kept at its lower edge; the list fades out behind it.
    func bottomAction(@ViewBuilder _ button: () -> some View) -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) {
            button()
                .frame(maxWidth: .infinity)
                .padding(.horizontal, ShaudiTheme.margin)
                .padding(.top, 26)
                .padding(.bottom, 8)
                .background {
                    LinearGradient(
                        stops: [
                            .init(color: ShaudiTheme.sheetBackground.opacity(0), location: 0),
                            .init(color: ShaudiTheme.sheetBackground, location: 0.45)
                        ],
                        startPoint: .top, endPoint: .bottom
                    )
                    .ignoresSafeArea(edges: .bottom)
                }
        }
    }

    /// A text field inside such a window.
    func sheetField() -> some View {
        padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(ShaudiTheme.dashboardCard, in: RoundedRectangle(cornerRadius: ShaudiTheme.cardRadius, style: .continuous))
    }

    /// Rows of a form inside such a window.
    func shaudiCard() -> some View {
        listRowBackground(ShaudiTheme.dashboardCard)
            .listRowSeparatorTint(ShaudiTheme.hairline)
    }

    /// A window's title, written like every other name.
    func shaudiTitle(_ title: String) -> some View {
        navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text(title)
                        .font(ShaudiTheme.scriptFont(size: 25, relativeTo: .headline))
                        .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .accessibilityAddTraits(.isHeader)
                }
            }
    }
}
