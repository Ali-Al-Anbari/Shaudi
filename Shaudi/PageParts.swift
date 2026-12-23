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
    var strength = 1.0

    var body: some View {
        ShaudiTheme.dashboardBackground
            .overlay(alignment: .top) {
                LinearGradient(
                    colors: [light ?? ShaudiTheme.roomLight(ShaudiTheme.accent).opacity(0.7), .clear],
                    startPoint: .top, endPoint: .bottom
                )
                .frame(height: 320)
                .opacity(strength)
            }
            .ignoresSafeArea()
    }
}

extension View {
    /// The room around a scrolling page: its light, a fade that keeps the clock readable, and an end above the tray.
    func pageRoom(light: Color? = nil) -> some View {
        scrollContentBackground(.hidden).modifier(PageRoom(light: light, drawsLight: true))
    }

    /// The same for a page that brings its own light. Its picture passes clear behind the clock for the first `picture`
    /// points; the fade comes with the songs.
    func clockFade(after picture: CGFloat, light: Color) -> some View {
        modifier(PageRoom(light: light, drawsLight: false, picture: picture))
    }

    /// Ends a page above the tray instead of behind it, keeps it beside the notch in landscape, lets it know when it is
    /// out of sight, and answers a second tap on the open tab. Every page inside a tab needs this or one of the two above.
    /// `goBack` is for a first page that has something of its own to close.
    func clearsTray(goBack: (() -> Void)? = nil) -> some View { modifier(TrayClearance(goBack: goBack)) }
}

/// Stands in for a page whose playlist or song has been deleted, and closes it once its tab is in sight: closing it
/// earlier would let a text field behind it take the keyboard and pull its tab onto the screen.
struct GonePage: View {
    @Environment(AppNavigator.self) private var navigator: AppNavigator?
    @Environment(\.rootTab) private var tab
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        PageBackground()
            .onChange(of: tab == nil || navigator?.tab == tab, initial: true) { _, isInSight in
                if isInSight { dismiss() }
            }
    }
}

private struct TrayClearance: ViewModifier {
    let goBack: (() -> Void)?
    @Environment(AppNavigator.self) private var navigator: AppNavigator?
    @Environment(\.rootTab) private var tab
    @Environment(\.isPresented) private var isAboveAnother
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isCovered = false

    func body(content: Content) -> some View {
        let trayHeight = navigator?.trayHeight ?? 0
        ScrollViewReader { page in
            content
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    Color.clear.frame(height: trayHeight > 0 ? trayHeight + 12 : 0).allowsHitTesting(false)
                }
                .safeAreaPadding(.horizontal, navigator?.sideInset ?? 0)
                .transformEnvironment(\.dynamicTypeSize) { [textSize = navigator?.textSize] in $0 = textSize ?? $0 }
                .environment(\.isTabVisible, navigator.map { !$0.isPlayerOpen && (tab == nil || tab == $0.tab) } ?? true)
                .onChange(of: navigator?.returns) {
                    guard tab == navigator?.tab else { return }
                    if isAboveAnother {
                        dismiss()
                    } else if !isCovered, let goBack {
                        goBack()
                    } else if !isCovered {
                        withAnimation(reduceMotion ? nil : .default) { page.scrollTo(PageTop.id, anchor: .top) }
                    }
                }
        }
        .onAppear { isCovered = false }
        .onDisappear { isCovered = true }
    }
}

private struct PageRoom: ViewModifier {
    let light: Color?
    let drawsLight: Bool
    var picture: CGFloat = 0
    /// The first stretch of scrolling, in coarse steps: the light goes down with the title, and the fade behind the clock
    /// comes up. Further on nothing here changes any more.
    @State private var offset: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: CGFloat.self) {
                (min(max($0.contentOffset.y + $0.contentInsets.top, 0), picture + 160) / 8).rounded() * 8
            } action: { _, value in offset = value }
            .clearsTray()
            .background {
                if drawsLight { PageBackground(light: light, strength: 1 - offset / 160) }
            }
            .overlay(alignment: .top) {
                let past = offset - picture
                ZStack(alignment: .top) {
                    if #unavailable(iOS 26), picture > 0, let light { CornerShade(color: light).opacity(past < 0 ? 1 : 0) }
                    TopFade(strength: min(1, max(0, past / 24)))
                }
            }
    }
}

/// Marks the first thing on a page, where a second tap on its tab leads.
enum PageTop { static let id = "page top" }

/// A page's name, with the page's own buttons beside it.
struct PageTitle<Actions: View>: View {
    let title: String
    @ViewBuilder var actions: Actions
    @Environment(\.verticalSizeClass) private var verticalSizeClass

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
        // Lying on its side the phone has no clock above the title.
        .padding(.top, verticalSizeClass == .compact ? 14 : 0)
        .id(PageTop.id)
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
            // Beyond this the symbols would outgrow their targets and touch each other.
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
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

/// Stands where a song's cover will be, or where there is none.
struct CoverPlaceholder: View {
    var font = Font.body

    var body: some View {
        Image(systemName: "music.note")
            .font(font)
            .foregroundStyle(ShaudiTheme.accentText)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ShaudiTheme.dashboardPlaceholder)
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
                .foregroundStyle(ShaudiTheme.accentText)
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

/// The one main action of a page or window, filled with the listener's colour, or red when it takes something away.
struct MainButtonStyle: ButtonStyle {
    var fillsWidth = true
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let takesAway = configuration.role == .destructive
        configuration.label
            .font(ShaudiTheme.bodyFont(size: 18, relativeTo: .headline).weight(.semibold))
            .foregroundStyle(takesAway ? .white : ShaudiTheme.onAccent)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 24)
            .frame(maxWidth: fillsWidth ? .infinity : nil, minHeight: 52)
            .background(takesAway ? ShaudiTheme.danger : ShaudiTheme.accent, in: Capsule())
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
            .background(ShaudiTheme.quietGround, in: Capsule())
            .contentShape(Capsule())
            .opacity(isEnabled ? 1 : 0.4)
            .modifier(PressEffect(isPressed: configuration.isPressed))
    }
}

/// Words beside a heading that change what is listed under it.
struct HeadingButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .subheadline).weight(.semibold))
            .foregroundStyle(ShaudiTheme.accentText)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .modifier(PressEffect(isPressed: configuration.isPressed))
    }
}

/// Empties a text field. All of its 44 points react, not only the small cross.
struct ClearTextButton: View {
    let name: String
    @Binding var text: String

    var body: some View {
        Button { text = "" } label: {
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
    }
}

/// Two or three words to choose between, all of them in sight: the system's segmented control in the listener's own font.
struct WordSwitch<Value: Hashable & CaseIterable & RawRepresentable>: View where Value.RawValue == String {
    let title: String
    @Binding var selection: Value
    @Namespace private var thumb
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(Value.allCases), id: \.self) { value in
                Button {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.32)) { selection = value }
                } label: {
                    Text(value.rawValue)
                        .fixedSize()
                        .foregroundStyle(value == selection ? ShaudiTheme.dashboardPrimaryText : ShaudiTheme.dashboardSecondaryText)
                        .padding(.horizontal, 16)
                        .frame(minHeight: 44)
                        .background {
                            if value == selection {
                                Capsule().fill(ShaudiTheme.accentText.opacity(0.28)).padding(.vertical, 6).padding(.horizontal, 2)
                                    .matchedGeometryEffect(id: "thumb", in: thumb)
                            }
                        }
                        .contentShape(Rectangle())
                }
            }
        }
        .buttonStyle(.plain)
        .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .subheadline).weight(.semibold))
        .background { Capsule().fill(.white.opacity(0.07)).padding(.vertical, 4) }
        .sensoryFeedback(.selection, trigger: selection)
        .accessibilityRepresentation {
            Picker(title, selection: $selection) {
                ForEach(Array(Value.allCases), id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
        }
    }
}

/// A heading that opens what lies under it.
struct FoldStyle: DisclosureGroupStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.3)) { configuration.isExpanded.toggle() }
            } label: {
                HStack {
                    configuration.label
                        .font(ShaudiTheme.bodyFont(size: 18, relativeTo: .headline).weight(.semibold))
                        .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                    Spacer()
                    Image(systemName: "chevron.down")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(ShaudiTheme.accentText)
                        .rotationEffect(.degrees(configuration.isExpanded ? 180 : 0))
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 50)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(configuration.isExpanded ? "Expanded" : "Collapsed")
            if configuration.isExpanded {
                configuration.content.transition(.opacity)
            }
        }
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
        safeAreaInset(edge: .bottom, spacing: 0) { BottomAction { button() } }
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

/// A main button at the lower edge, with the list fading into `ground` behind it.
struct BottomAction<Content: View>: View {
    var ground = ShaudiTheme.sheetBackground
    @ViewBuilder let button: Content

    var body: some View {
        button
            .frame(maxWidth: .infinity)
            .padding(.horizontal, ShaudiTheme.margin)
            .padding(.top, 26)
            .padding(.bottom, 8)
            .background {
                // The list is gone where the button begins; it would show through while the button cannot be pressed.
                VStack(spacing: 0) {
                    LinearGradient(colors: [ground.opacity(0), ground], startPoint: .top, endPoint: .bottom).frame(height: 26)
                    ground
                }
                .ignoresSafeArea(edges: .bottom)
            }
    }
}
