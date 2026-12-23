//
//  YouTubePlaylistImportView.swift
//  Shaudi
//

import SwiftData
import SwiftUI

/// Brings a YouTube playlist into Shaudi: paste its link, look over the songs and choose where they go, done.
struct YouTubePlaylistImportView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    @Query(sort: \Playlist.dateCreated, order: .reverse)
    private var existingPlaylists: [Playlist]

    private enum Step {
        case input
        case fetching
        case review
        case saving
        case result
    }

    private enum DestinationSelection: Hashable {
        case libraryOnly
        case newPlaylist
        case existingPlaylist(PersistentIdentifier)
    }

    // Input state
    @State private var urlText = ""
    @State private var step: Step = .input
    @State private var errorMessage: String?

    // Fetch state
    @State private var fetchTask: Task<Void, Never>?
    @State private var fetchedItemsLoadedCount = 0

    // Extracted data
    @State private var extractedPlaylist: ExtractedYouTubePlaylist?
    @State private var pendingItems: [PendingYouTubePlaylistItem] = []

    // Destination state: a playlist from YouTube becomes a playlist here, unless the listener says otherwise.
    @State private var destinationSelection: DestinationSelection = .libraryOnly
    @State private var newPlaylistName = ""

    // Result state
    @State private var importSummary: YouTubePlaylistImportSummary?

    private let extractionClient = YouTubePlaylistExtractionClient()

    var body: some View {
        NavigationStack {
            Group {
                switch step {
                case .input: inputView
                case .fetching: waitingView(
                    "Looking up the playlist…",
                    detail: fetchedItemsLoadedCount > 0 ? "\(fetchedItemsLoadedCount) songs so far" : nil
                )
                case .review: reviewView
                case .saving: waitingView("Saving your songs…", detail: nil)
                case .result: resultView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .shaudiTitle(step == .result ? "All here" : "From YouTube")
            .toolbar { toolbarContent }
            .shaudiSheet()
            .alert(
                "Couldn’t Import",
                isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
        }
        .interactiveDismissDisabled(step == .review || step == .saving)
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            switch step {
            case .input:
                Button("Cancel") { dismiss() }
            case .fetching:
                Button("Cancel") {
                    fetchTask?.cancel()
                    step = .input
                }
            case .review:
                Button("Back") { step = .input }
            case .saving, .result:
                EmptyView()
            }
        }
    }

    // MARK: - Link

    private var inputView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Paste the link of a public or unlisted playlist. You can look over its songs before anything is saved.")
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)

                HStack(spacing: 6) {
                    TextField("Playlist link", text: $urlText, prompt: Text("Playlist link").foregroundStyle(ShaudiTheme.dashboardSecondaryText))
                        .accessibilityLabel("Playlist link")
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .onSubmit(startFetch)
                    if urlText.isEmpty {
                        PasteButton(payloadType: String.self) { texts in
                            Task { @MainActor in
                                urlText = (texts.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                        }
                        .labelStyle(.titleOnly)
                        .buttonBorderShape(.capsule)
                        .tint(ShaudiTheme.accent)
                    } else {
                        ClearTextButton(name: "Clear link", text: $urlText)
                            .padding(.trailing, -10)
                    }
                }
                .sheetField()

                Button("Look Up Playlist", action: startFetch)
                    .buttonStyle(MainButtonStyle())
                    .disabled(!canStartFetch)

                Text("Links from YouTube and YouTube Music work, also the link of a single video that was opened from a playlist.")
                    .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            }
            .padding(ShaudiTheme.margin)
        }
    }

    private var canStartFetch: Bool {
        !urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func waitingView(_ title: String, detail: String?) -> some View {
        VStack(spacing: 14) {
            ProgressView().controlSize(.large)
            Text(title)
                .font(ShaudiTheme.bodyFont(size: 19, relativeTo: .headline).weight(.semibold))
            if let detail {
                Text(detail)
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                    .contentTransition(.numericText())
            }
        }
        .padding()
    }

    // MARK: - Review

    private var reviewView: some View {
        List {
            Section {
                destinationRow("A new playlist", systemImage: "plus", isSelected: destinationSelection == .newPlaylist) {
                    destinationSelection = .newPlaylist
                }
                if destinationSelection == .newPlaylist {
                    HStack {
                        TextField("Playlist name", text: $newPlaylistName, axis: .vertical)
                            .accessibilityLabel("Playlist name")
                            .font(ShaudiTheme.scriptFont(size: 28, relativeTo: .title2, for: newPlaylistName))
                            .frame(minHeight: 48)
                        Image(systemName: "pencil")
                            .foregroundStyle(ShaudiTheme.accentText)
                            .accessibilityHidden(true)
                    }
                }
                if !existingPlaylists.isEmpty {
                    destinationRow("One of your playlists", systemImage: "music.note.list", isSelected: isExistingPlaylistSelected) {
                        if !isExistingPlaylistSelected, let first = existingPlaylists.first {
                            destinationSelection = .existingPlaylist(first.persistentModelID)
                        }
                    }
                    if isExistingPlaylistSelected {
                        ForEach(existingPlaylists) { playlist in existingPlaylistRow(playlist) }
                    }
                }
                destinationRow("Only your Library", systemImage: "music.note.house", isSelected: destinationSelection == .libraryOnly) {
                    destinationSelection = .libraryOnly
                }
            } header: {
                SectionTitle("Where to?")
                    .padding(.top, 10)
                    .padding(.bottom, 4)
                    .listRowInsets(EdgeInsets())
            }
            .shaudiCard()

            Section {
                ForEach(pendingItems) { item in
                    songRow(item)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button("Leave Out", systemImage: "minus.circle", role: .destructive) { remove(item) }
                        }
                }
                if pendingItems.isEmpty {
                    Text("Every song has been left out.").foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                }
            } header: {
                VStack(alignment: .leading, spacing: 8) {
                    SectionTitle(pendingItems.count == 1 ? "1 song" : "\(pendingItems.count) songs")
                    if let note = skippedNote {
                        Text(note)
                            .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                            .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                    }
                    HStack(spacing: 10) {
                        if removedCount > 0 {
                            Button("Bring All Back") { withAnimation { pendingItems = extractedPlaylist?.items ?? [] } }
                        }
                        if !pendingItems.isEmpty {
                            Button("Leave All Out") { withAnimation { pendingItems.removeAll() } }
                        }
                    }
                    .buttonStyle(QuietButtonStyle())
                }
                .textCase(nil)
                .padding(.bottom, 6)
                .listRowInsets(EdgeInsets())
            }
            .shaudiCard()
        }
        .listStyle(.insetGrouped)
        .bottomAction {
            Button(pendingItems.count == 1 ? "Import 1 Song" : (pendingItems.isEmpty ? "Import Songs" : "Import \(pendingItems.count) Songs"), action: executeImport)
                .buttonStyle(MainButtonStyle())
                .disabled(!canProceedWithImport)
        }
    }

    private func destinationRow(
        _ title: String, systemImage: String, isSelected: Bool, action: @escaping () -> Void
    ) -> some View {
        Button {
            withAnimation(.easeOut(duration: 0.18)) { action() }
        } label: {
            HStack(spacing: 14) {
                Image(systemName: systemImage)
                    .foregroundStyle(ShaudiTheme.accentText)
                    .frame(width: 28)
                    .accessibilityHidden(true)
                Text(title)
                Spacer()
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? ShaudiTheme.accentText : ShaudiTheme.dashboardSecondaryText)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func existingPlaylistRow(_ playlist: Playlist) -> some View {
        let isSelected = destinationSelection == .existingPlaylist(playlist.persistentModelID)
        return Button {
            destinationSelection = .existingPlaylist(playlist.persistentModelID)
        } label: {
            HStack(spacing: 14) {
                PlaylistArtworkView(playlist: playlist)
                    .frame(width: 44, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .accessibilityHidden(true)
                Text(playlist.name)
                    .font(ShaudiTheme.scriptFont(size: 22, relativeTo: .title3, for: playlist.name))
                    .lineLimit(2)
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(ShaudiTheme.accentText)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func songRow(_ item: PendingYouTubePlaylistItem) -> some View {
        HStack(spacing: 14) {
            // The video's own small picture: these songs are not in the Library yet, so no cover is looked up for them.
            AsyncImage(url: item.thumbnailURL) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                Image(systemName: "music.note")
                    .foregroundStyle(ShaudiTheme.lavenderText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(ShaudiTheme.dashboardPlaceholder)
            }
            .frame(width: 46, height: 46)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).lineLimit(2)
                if let artist = item.artist, !artist.isEmpty {
                    Text(artist)
                        .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
                        .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 0)

            Button { remove(item) } label: {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Leave out \(item.title)")
            .padding(.trailing, -10)
        }
    }

    private func remove(_ item: PendingYouTubePlaylistItem) {
        withAnimation(.easeInOut(duration: 0.2)) {
            pendingItems.removeAll { $0.videoID == item.videoID }
        }
    }

    private var removedCount: Int { max(0, (extractedPlaylist?.items.count ?? 0) - pendingItems.count) }

    /// What is missing from the list, and why.
    private var skippedNote: String? {
        let unavailable = extractedPlaylist?.unavailableSkippedCount ?? 0
        let duplicates = extractedPlaylist?.duplicateSkippedCount ?? 0
        let parts = [
            removedCount > 0 ? "\(removedCount) left out by you" : nil,
            unavailable > 0 ? "\(unavailable) no longer on YouTube" : nil,
            duplicates > 0 ? "\(duplicates) listed twice" : nil
        ].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    private var isExistingPlaylistSelected: Bool {
        if case .existingPlaylist = destinationSelection { return true }
        return false
    }

    private var canProceedWithImport: Bool {
        guard !pendingItems.isEmpty else { return false }
        guard case .newPlaylist = destinationSelection else { return true }
        return !newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - Result

    private var resultView: some View {
        ScrollView {
            VStack(spacing: 24) {
                Image(systemName: "heart.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(ShaudiTheme.accentText)
                    .padding(.top, 28)
                    .accessibilityHidden(true)

                if let summary = importSummary {
                    VStack(spacing: 6) {
                        Text(summary.destinationTitle)
                            .font(ShaudiTheme.scriptFont(size: 38, relativeTo: .largeTitle, for: summary.destinationTitle))
                        Text(summary.selectedSongCount == 1 ? "1 song is ready to play." : "\(summary.selectedSongCount) songs are ready to play.")
                            .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                    }
                    .multilineTextAlignment(.center)

                    VStack(spacing: 12) {
                        resultRow("New in your Library", summary.newSongsAddedCount)
                        resultRow("Already in your Library", summary.existingSongsReusedCount)
                        if !summary.isLibraryOnly {
                            resultRow("Added to the playlist", summary.playlistMembershipsAddedCount)
                            resultRow("Already in the playlist", summary.duplicateMembershipsSkippedCount)
                        }
                        resultRow("No longer on YouTube", summary.unavailableVideosSkippedCount)
                        resultRow("Left out by you", summary.removedBeforeImportCount)
                    }
                    .padding(18)
                    .background(ShaudiTheme.dashboardCard, in: RoundedRectangle(cornerRadius: ShaudiTheme.cardRadius, style: .continuous))
                }

                Button("Done") { dismiss() }
                    .buttonStyle(MainButtonStyle())
            }
            .padding(ShaudiTheme.margin)
        }
    }

    @ViewBuilder
    private func resultRow(_ label: String, _ value: Int) -> some View {
        if value > 0 {
            HStack {
                Text(label).foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                Spacer()
                Text(value, format: .number).fontWeight(.semibold)
            }
            .accessibilityElement(children: .combine)
        }
    }

    // MARK: - Actions
    private func startFetch() {
        let trimmed = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        step = .fetching
        fetchedItemsLoadedCount = 0
        errorMessage = nil

        fetchTask = Task { @MainActor in
            do {
                let playlist = try await extractionClient.fetchPlaylist(from: trimmed) { count in
                    Task { @MainActor in
                        self.fetchedItemsLoadedCount = count
                    }
                }
                guard !Task.isCancelled else { return }
                // YouTube's own title is the obvious first name, unless the listener already wrote another.
                if newPlaylistName.isEmpty || newPlaylistName == extractedPlaylist?.title {
                    newPlaylistName = playlist.title ?? ""
                }
                self.extractedPlaylist = playlist
                self.pendingItems = playlist.items
                self.step = .review
            } catch is CancellationError {
                // Cancelled by user
                self.step = .input
            } catch {
                guard !Task.isCancelled else { return }
                self.errorMessage = error.localizedDescription
                self.step = .input
            }
        }
    }

    private func executeImport() {
        guard !pendingItems.isEmpty else { return }

        let originalTotal = extractedPlaylist?.items.count ?? pendingItems.count
        let unavailable = extractedPlaylist?.unavailableSkippedCount ?? 0

        let destination: YouTubePlaylistDestination
        switch destinationSelection {
        case .libraryOnly:
            destination = .libraryOnly
        case .newPlaylist:
            let name = newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines)
            destination = .newPlaylist(name: name)
        case .existingPlaylist(let id):
            destination = .existingPlaylist(id)
        }

        step = .saving

        Task { @MainActor in
            do {
                let summary = try YouTubePlaylistImporter.apply(
                    items: pendingItems,
                    originalFetchedCount: originalTotal,
                    unavailableSkippedCount: unavailable,
                    destination: destination,
                    in: modelContext
                )
                self.importSummary = summary
                self.step = .result
            } catch {
                self.errorMessage = error.localizedDescription
                self.step = .review
            }
        }
    }
}
