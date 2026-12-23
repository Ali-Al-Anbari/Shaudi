import SwiftUI
import XCTest
@testable import Shaudi

/// Opt-in (SHAUDI_SNAPSHOT=1): renders the new controls in each state and attaches PNGs.
@MainActor
final class MetadataSnapshotTests: XCTestCase {
    private func attach(_ data: Data, _ name: String) {
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func actionRow(isOn: Bool, hidden: Int) -> some View {
        HStack(spacing: 10) {
            Button { } label: {
                Label("Add by URL", systemImage: "link").font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                    .lineLimit(1).minimumScaleFactor(0.8).frame(maxWidth: .infinity)
            }.buttonStyle(.bordered).tint(ShaudiTheme.accent)
            SearchFilterToggle(isOn: isOn, hidden: hidden) { }
            Button { } label: {
                Label("Import Playlist", systemImage: "square.and.arrow.down").font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                    .lineLimit(1).minimumScaleFactor(0.8).frame(maxWidth: .infinity)
            }.buttonStyle(.bordered).tint(ShaudiTheme.accent)
        }
    }

    func testSearchToggleAndCleanupSection() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHAUDI_SNAPSHOT"] == "1", "Opt-in; set SHAUDI_SNAPSHOT=1")
        let size = CGSize(width: 430, height: 520)
        let card = { (content: AnyView) in
            content.padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .background(ShaudiTheme.dashboardCard, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .padding(16)
        }
        let search = VStack(alignment: .leading, spacing: 14) {
            Text("Filter on, 4 hidden").font(.caption).foregroundStyle(.secondary)
            actionRow(isOn: true, hidden: 4)
            Text("Filter on, nothing hidden").font(.caption).foregroundStyle(.secondary)
            actionRow(isOn: true, hidden: 0)
            Text("Filter off").font(.caption).foregroundStyle(.secondary)
            actionRow(isOn: false, hidden: 4)
            Label("Filter off for this search · showing all 15 results", systemImage: "line.3.horizontal.decrease.circle")
                .font(ShaudiTheme.bodyFont(size: 13, relativeTo: .footnote)).foregroundStyle(.secondary)
            SongRowLabel(
                title: "A long live set", artist: "Someone", note: SearchFilterReason.longVideo.label,
                request: ArtworkLookupRequest(artist: nil, title: nil)
            )
        }.padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        attach(try await ScreenSnapshot.render(search.tint(AppearanceSettings.shared.primaryColor), size: size, settle: 1), "search-toggle-states")

        let phases: [(String, MetadataCleanupModel.Phase)] = [
            ("cleanup-idle", .idle),
            ("cleanup-running", .running(done: 412, total: 1280)),
            ("cleanup-done", .finished(MetadataCleanupSummary(total: 1280, updated: 311, alreadyClean: 962, keptEdits: 7)))
        ]
        for (name, phase) in phases {
            let view = card(AnyView(MetadataCleanupSection(model: MetadataCleanupModel(phase: phase))
                .font(ShaudiTheme.bodyFont(size: 16, relativeTo: .body)).foregroundStyle(ShaudiTheme.dashboardPrimaryText)))
                .frame(maxHeight: .infinity, alignment: .top)
                .tint(AppearanceSettings.shared.primaryColor)
            attach(try await ScreenSnapshot.render(view, size: CGSize(width: 430, height: 300), settle: 1), name)
        }
    }
}
