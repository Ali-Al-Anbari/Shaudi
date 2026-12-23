//
//  LookChoices.swift
//  Shaudi
//

import SwiftUI

/// The listener's fonts, colours and icon, each shown as what it is instead of by name.
struct LookChoices: View {
    @Bindable private var appearance = AppearanceSettings.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var isAskingToReset = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ChoiceRow(title: "Names") {
                ForEach(AppearanceSettings.PrimaryFont.allCases) { font in
                    let cut = font.latin(size: 27)
                    choice(font.rawValue, sample: "Shaudi", font: .custom(cut.name, size: 27 * cut.scale, relativeTo: .title2), isChosen: appearance.primaryFont == font) {
                        appearance.primaryFont = font
                    }
                }
            }
            ChoiceRow(title: "Text") {
                ForEach(AppearanceSettings.SecondaryFont.allCases) { font in
                    choice(font.rawValue, sample: "for you", font: .custom(font.fontName, size: 21 * font.scale, relativeTo: .title3), isChosen: appearance.secondaryFont == font) {
                        appearance.secondaryFont = font
                    }
                }
            }
            ChoiceRow(title: "Colors") {
                color("Main", use: "Titles, buttons", selection: $appearance.primaryColor)
                color("Second", use: "Hearts, notes", selection: $appearance.secondaryColor)
            }
            ChoiceRow(title: "Icon") { AppIconChoices() }

            if !appearance.isOriginal {
                Button("Back to the Original Look") { isAskingToReset = true }
                    .buttonStyle(QuietButtonStyle(fillsWidth: true))
                    .confirmationDialog("Back to the original look?", isPresented: $isAskingToReset, titleVisibility: .visible) {
                        Button("Use the Original Look", role: .destructive) { appearance.restoreDefaults() }
                    } message: {
                        Text("Fonts and colors go back to the ones Shaudi came with. Your picture and icon stay.")
                    }
                    .padding(.top, 4)
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: appearance.isOriginal)
        .sensoryFeedback(.selection, trigger: appearance.primaryFont)
        .sensoryFeedback(.selection, trigger: appearance.secondaryFont)
    }

    private func choice(_ name: String, sample: String, font: Font, isChosen: Bool, choose: @escaping () -> Void) -> some View {
        Button(action: choose) {
            VStack(spacing: 1) {
                Text(sample)
                    .font(font)
                    .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                    .lineLimit(1)
                Text(name)
                    .font(ShaudiTheme.bodyFont(size: 13, relativeTo: .caption))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    .multilineTextAlignment(.center)
            }
            .minimumScaleFactor(0.7)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, minHeight: 66, maxHeight: .infinity)
            .modifier(ChoiceTile(isChosen: isChosen))
        }
        .buttonStyle(RadioPressStyle())
        .accessibilityLabel(name)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }

    private func color(_ name: String, use: String, selection: Binding<Color>) -> some View {
        ColorPicker(selection: selection, supportsOpacity: false) {
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                    .font(ShaudiTheme.bodyFont(size: 17))
                    .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                Text(use)
                    .font(ShaudiTheme.bodyFont(size: 13, relativeTo: .caption))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            }
            .minimumScaleFactor(0.8)
        }
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .frame(maxWidth: .infinity, minHeight: 62, maxHeight: .infinity)
        .modifier(ChoiceTile(isChosen: false))
    }
}

/// A line of the table: what is chosen, and the choices beside it. Very large text puts them below.
private struct ChoiceRow<Choices: View>: View {
    let title: String
    @ViewBuilder let choices: Choices
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .subheadline) private var titleWidth = 48.0

    var body: some View {
        let isLarge = dynamicTypeSize.isAccessibilitySize
        let layout = isLarge ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 10))
        layout {
            Text(title)
                .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .subheadline))
                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                .frame(width: isLarge ? nil : titleWidth, alignment: .leading)
            // All of them are as high as the highest.
            HStack(spacing: 10) { choices }.fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }
}

/// The ground of a choice, with a ring around the one that is in use.
struct ChoiceTile: ViewModifier {
    let isChosen: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        content
            .background(isChosen ? ShaudiTheme.accent.opacity(0.22) : .white.opacity(0.06), in: shape)
            .overlay { shape.strokeBorder(ShaudiTheme.accentText, lineWidth: isChosen ? 2 : 0) }
            .contentShape(shape)
    }
}
