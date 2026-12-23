//
//  TrackEditorViews.swift
//  Shaudi
//

import PhotosUI
import SwiftUI

struct TrackEditorView: View {
    struct SaveRequest {
        let title: String
        let youtubeVideo: YouTubeURLParser.Video
        let metadata: YouTubeMetadata?
    }

    @Environment(\.dismiss) private var dismiss

    let title: String
    let actionTitle: String
    let onSave: (SaveRequest) -> String?

    @State private var trackTitle: String
    @State private var youtubeURLText: String
    @State private var metadata: YouTubeMetadata?
    @State private var previewedURL: URL?
    @State private var isLoadingMetadata = false
    @State private var errorMessage: String?

    private let initialYouTubeURL: URL?
    private let metadataClient = YouTubeMetadataClient()

    init(
        title: String,
        actionTitle: String,
        initialTrackTitle: String = "",
        initialYouTubeURL: URL? = nil,
        onSave: @escaping (SaveRequest) -> String?
    ) {
        self.title = title
        self.actionTitle = actionTitle
        self.initialYouTubeURL = initialYouTubeURL
        self.onSave = onSave
        _trackTitle = State(initialValue: initialTrackTitle)
        _youtubeURLText = State(initialValue: initialYouTubeURL?.absoluteString ?? "")
    }

    private var trimmedTitle: String {
        trackTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedURLText: String {
        youtubeURLText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var parsedYouTubeVideo: YouTubeURLParser.Video? {
        YouTubeURLParser.parse(trimmedURLText)
    }

    private var isCreating: Bool {
        initialYouTubeURL == nil
    }

    private var requiresMetadataFetch: Bool {
        guard let parsedYouTubeVideo else {
            return true
        }

        return isCreating || parsedYouTubeVideo.url != initialYouTubeURL
    }

    private var hasCurrentPreview: Bool {
        metadata != nil && previewedURL == parsedYouTubeVideo?.url
    }

    private var canSave: Bool {
        guard !trimmedTitle.isEmpty, parsedYouTubeVideo != nil, !isLoadingMetadata else {
            return false
        }

        return !requiresMetadataFetch || hasCurrentPreview
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 10) {
                        TextField("YouTube link", text: $youtubeURLText)
                            .accessibilityLabel("YouTube link")
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        PasteButton(payloadType: String.self) { texts in
                            Task { @MainActor in youtubeURLText = texts.first ?? "" }
                        }
                        .labelStyle(.titleOnly)
                        .buttonBorderShape(.capsule)
                        .tint(ShaudiTheme.accent)
                    }
                    .sheetField()

                    status

                    Button(actionTitle, action: save)
                        .buttonStyle(MainButtonStyle())
                        .disabled(!canSave)
                }
                .padding(ShaudiTheme.margin)
            }
            .shaudiTitle(title)
            .onChange(of: youtubeURLText) {
                metadata = nil
                previewedURL = nil
                errorMessage = nil

                if isCreating {
                    trackTitle = ""
                }
            }
            // A complete link is looked up by itself; there is nothing to decide in between.
            .task(id: parsedYouTubeVideo?.url) {
                if requiresMetadataFetch, parsedYouTubeVideo != nil { fetchMetadata() }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .shaudiSheet()
        }
        .presentationDetents([.medium, .large])
    }

    @ViewBuilder
    private var status: some View {
        if isLoadingMetadata {
            HStack(spacing: 10) {
                ProgressView()
                Text("Looking up the video…").foregroundStyle(ShaudiTheme.dashboardSecondaryText)
            }
        } else if let errorMessage {
            VStack(alignment: .leading, spacing: 12) {
                Text(errorMessage).foregroundStyle(ShaudiTheme.dangerText)
                if requiresMetadataFetch, parsedYouTubeVideo != nil, !hasCurrentPreview {
                    Button("Try Again", action: fetchMetadata).buttonStyle(QuietButtonStyle())
                }
            }
        } else if let metadata, hasCurrentPreview {
            YouTubeMetadataView(
                title: metadata.title,
                channelTitle: metadata.channelTitle,
                thumbnailURL: metadata.thumbnailURL,
                duration: metadata.duration
            )
        } else if !trimmedURLText.isEmpty, parsedYouTubeVideo == nil {
            Text("This isn’t a link to a YouTube video yet.").foregroundStyle(ShaudiTheme.dashboardSecondaryText)
        }
    }

    private func save() {
        guard let youtubeVideo = parsedYouTubeVideo else {
            return
        }

        let saveError = onSave(
            SaveRequest(
                title: trimmedTitle,
                youtubeVideo: youtubeVideo,
                metadata: hasCurrentPreview ? metadata : nil
            )
        )

        if let saveError {
            errorMessage = saveError
        } else {
            dismiss()
        }
    }

    private func fetchMetadata() {
        guard let youtubeVideo = parsedYouTubeVideo else {
            errorMessage = "This isn’t a link to a YouTube video."
            return
        }

        let requestedURL = youtubeVideo.url
        isLoadingMetadata = true
        errorMessage = nil
        metadata = nil
        previewedURL = nil

        Task {
            do {
                let fetchedMetadata = try await metadataClient.metadata(for: youtubeVideo.id)
                guard parsedYouTubeVideo?.url == requestedURL else {
                    isLoadingMetadata = false
                    return
                }

                metadata = fetchedMetadata
                previewedURL = requestedURL

                if isCreating {
                    trackTitle = fetchedMetadata.title
                }
            } catch {
                guard parsedYouTubeVideo?.url == requestedURL else {
                    isLoadingMetadata = false
                    return
                }

                errorMessage = error.localizedDescription
            }

            isLoadingMetadata = false
        }
    }
}

struct SongEditorView: View {
    @Environment(\.dismiss) private var dismiss

    let track: Track

    @State private var title: String
    @State private var artist: String
    @State private var selectedCover: PhotosPickerItem?
    @State private var pendingCoverData: Data?
    @State private var pendingCover: UIImage?
    @State private var shouldRemoveCustomCover = false
    @State private var errorMessage: String?

    init(track: Track) {
        self.track = track
        _title = State(initialValue: track.displayTitle)
        _artist = State(initialValue: track.displayArtist ?? "")
    }

    private var trimmedTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedArtist: String {
        artist.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasCustomCover: Bool { pendingCoverData != nil || (track.customCoverID != nil && !shouldRemoveCustomCover) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    PhotosPicker(selection: $selectedCover, matching: .images) {
                        cover
                            .frame(width: 190, height: 190)
                            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                            .overlay(alignment: .bottomTrailing) {
                                Image(systemName: "photo")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(ShaudiTheme.onAccent)
                                    .frame(width: 44, height: 44)
                                    .background(ShaudiTheme.accent, in: Circle())
                                    .padding(8)
                            }
                    }
                    .accessibilityLabel("Choose a cover")

                    if hasCustomCover {
                        Button("Use the Original Cover") {
                            pendingCoverData = nil
                            pendingCover = nil
                            shouldRemoveCustomCover = track.customCoverID != nil
                        }
                        .buttonStyle(QuietButtonStyle())
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        TextField("Title", text: $title, axis: .vertical)
                            .accessibilityLabel("Title")
                            .font(ShaudiTheme.scriptFont(size: 28, relativeTo: .title, for: title))
                            .sheetField()
                        TextField("Artist", text: $artist)
                            .accessibilityLabel("Artist")
                            .sheetField()
                    }

                    if let errorMessage {
                        Text(errorMessage).foregroundStyle(ShaudiTheme.dangerText)
                    }

                    Button("Save", action: save)
                        .buttonStyle(MainButtonStyle())
                        .disabled(trimmedTitle.isEmpty)
                }
                .padding(ShaudiTheme.margin)
            }
            .shaudiTitle("Edit song")
            .onChange(of: selectedCover) { _, selection in
                loadSelectedCover(selection)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .shaudiSheet()
        }
    }

    @ViewBuilder
    private var cover: some View {
        if let pendingCover {
            Image(uiImage: pendingCover).resizable().scaledToFill()
        } else {
            SongArtworkView(
                request: ArtworkLookupRequest(track: track), customCoverID: shouldRemoveCustomCover ? nil : track.customCoverID,
                persistedTrack: track, tier: .large, priority: .normal
            ) {
                Image(systemName: "music.note")
                    .font(.largeTitle)
                    .foregroundStyle(ShaudiTheme.lavenderText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(ShaudiTheme.dashboardPlaceholder)
            }
        }
    }

    private func loadSelectedCover(_ selection: PhotosPickerItem?) {
        guard let selection else {
            return
        }

        Task { @MainActor in
            defer { selectedCover = nil }
            guard let data = try? await selection.loadTransferable(type: Data.self) else {
                errorMessage = "That picture couldn’t be opened. Please choose another one."
                return
            }

            pendingCoverData = data
            pendingCover = await UIImage(data: data)?.byPreparingThumbnail(ofSize: CGSize(width: 600, height: 600))
            shouldRemoveCustomCover = false
            errorMessage = nil
        }
    }

    private func save() {
        guard !trimmedTitle.isEmpty else {
            return
        }

        do {
            if shouldRemoveCustomCover, let coverID = track.customCoverID {
                ArtworkStorage.deleteTrackCover(for: coverID)
                track.customCoverID = nil
            } else if let pendingCoverData {
                let coverID = track.customCoverID ?? UUID()
                try ArtworkStorage.saveTrackCover(data: pendingCoverData, for: coverID)
                track.customCoverID = coverID
            }

            // Only what was changed is written: an untouched name keeps YouTube's original underneath.
            if trimmedTitle != track.displayTitle {
                track.title = trimmedTitle
                track.clearResolvedOfficialArtwork()
            }
            if trimmedArtist != track.displayArtist ?? "" {
                track.userArtistOverride = trimmedArtist.isEmpty ? nil : trimmedArtist
                track.clearResolvedOfficialArtwork()
            }
            dismiss()
        } catch {
            errorMessage = "The cover couldn’t be saved. Please try again."
#if DEBUG
            print("[Artwork] Track cover save failed: \(error.localizedDescription)")
#endif
        }
    }
}

struct YouTubeMetadataView: View {
    let title: String
    let channelTitle: String?
    let thumbnailURL: URL?
    let duration: TimeInterval?

    var body: some View {
        HStack(spacing: 14) {
            AsyncImage(url: thumbnailURL) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                Image(systemName: "music.note")
                    .foregroundStyle(ShaudiTheme.lavenderText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(ShaudiTheme.dashboardPlaceholder)
            }
            .frame(width: 72, height: 72)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(ShaudiTheme.bodyFont(size: 17, relativeTo: .headline).weight(.semibold))
                if let channelTitle {
                    Text(channelTitle).foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                }
                if let duration {
                    Text(YouTubeDuration.formatted(duration)).foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                }
            }
            .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline))
        }
        .accessibilityElement(children: .combine)
    }
}
