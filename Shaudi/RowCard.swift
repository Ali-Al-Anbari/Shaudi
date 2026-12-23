//
//  RowCard.swift
//  Shaudi
//

import SwiftUI

/// Lines that belong together on one card, with a hairline between them.
struct RowCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            Group(subviews: content) { rows in
                ForEach(rows) { row in
                    if row.id != rows.first?.id {
                        Rectangle().fill(ShaudiTheme.hairline).frame(height: 1).accessibilityHidden(true)
                    }
                    row
                }
            }
        }
        .padding(.horizontal, 16)
        .background(ShaudiTheme.dashboardCard, in: RoundedRectangle(cornerRadius: ShaudiTheme.cardRadius, style: .continuous))
    }
}

/// One line of such a card: what it is, and a word about what it does or how things stand. Its right edge says what a tap
/// does: a switch, an arrow to another page, or a verb.
struct CardRow: View {
    let title: String
    var note: String?
    var systemImage: String?
    var opensPage = false
    var verb: String?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var symbolWidth = 26.0

    var body: some View {
        HStack(spacing: 14) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: min(symbolWidth * 0.72, 30)))
                    .foregroundStyle(ShaudiTheme.accentText)
                    .frame(width: min(symbolWidth, 44))
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(ShaudiTheme.bodyFont(size: 17))
                    .foregroundStyle(ShaudiTheme.dashboardPrimaryText)
                if let note {
                    Text(note)
                        .font(ShaudiTheme.bodyFont(size: 14, relativeTo: .footnote))
                        .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                }
                if dynamicTypeSize.isAccessibilitySize { verbLabel }
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if !dynamicTypeSize.isAccessibilitySize { verbLabel }
            if opensPage {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 10)
        .frame(minHeight: 56)
        .contentShape(Rectangle())
    }

    @ViewBuilder private var verbLabel: some View {
        if let verb {
            Text(verb)
                .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .subheadline).weight(.semibold))
                .foregroundStyle(ShaudiTheme.accentText)
                .fixedSize()
        }
    }
}
