//
//  LibraryBanner.swift
//  Shaudi
//

import PhotosUI
import SwiftUI

/// The listener's own picture, still or moving, in the framing they chose. Until there is one, an invitation to pick it.
struct LibraryBanner: View {
    /// The picture's own colour, for the light on the page around it.
    @Binding var light: Color?
    let onChoose: () -> Void
    @ObservedObject private var appearance = AppearanceSettings.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var media: BannerMedia?
    @State private var isEmpty = false

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                if let media {
                    picture(media, in: geometry.size)
                        .accessibilityElement()
                        .accessibilityLabel("Library picture")
                        .accessibilityAddTraits(.isImage)
                        .accessibilityAction(named: "Change Picture", onChoose)
                } else if isEmpty {
                    Button(action: onChoose) {
                        LinearGradient(
                            colors: [ShaudiTheme.lavender.opacity(0.8), ShaudiTheme.accent.opacity(0.85)],
                            startPoint: .topLeading, endPoint: .bottomTrailing
                        )
                        .overlay {
                            Image(systemName: "photo.badge.plus")
                                .font(.system(size: 34, weight: .light))
                                .foregroundStyle(.white)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Choose a picture for your Library")
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
        .contextMenu {
            Button("Change Picture", systemImage: "photo", action: onChoose)
        }
        .task(id: appearance.bannerRevision) {
            let loaded = await Self.load()
            guard !Task.isCancelled else { return }
            media = loaded
            isEmpty = loaded == nil
            light = await RadioPalette.shared.color(for: loaded)
        }
    }

    @ViewBuilder
    private func picture(_ media: BannerMedia, in viewportSize: CGSize) -> some View {
        switch media {
        case .image(let image):
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: viewportSize.width, height: viewportSize.height)
                .clipped()
        case .animatedGIF(let image, let crop):
            let baseSize = ArtworkCrop.baseImageSize(for: image.size, in: viewportSize)
            let effectiveScale = max(1, crop.scale)
            let scaledSize = CGSize(
                width: baseSize.width * effectiveScale,
                height: baseSize.height * effectiveScale
            )

            AnimatedPlaylistCoverImage(
                image: image,
                showsFirstFrameOnly: reduceMotion
            )
            .frame(width: baseSize.width, height: baseSize.height)
            .scaleEffect(effectiveScale)
            .offset(crop.clampedOffset(scaledSize: scaledSize, viewportSize: viewportSize))
            .frame(width: viewportSize.width, height: viewportSize.height)
            .clipped()
        }
    }

    private static func load() async -> BannerMedia? {
        if let cached = ArtworkStorage.cachedBannerMedia() { return cached }
        if let stored = await ArtworkStorage.loadBannerMedia() { return stored }

        // Pictures chosen in the first versions of the app were kept elsewhere; they move over once.
        guard let legacyImage = await Task.detached(priority: .utility, operation: {
            ArtworkStorage.migratedLegacyBannerImage()
        }).value else { return nil }
        do {
            try await Task.detached(priority: .utility) {
                try ArtworkStorage.saveBannerImage(legacyImage)
                ArtworkStorage.clearLegacyBannerStorage()
            }.value
        } catch {
#if DEBUG
            print("[Artwork] Banner migration failed: \(error.localizedDescription)")
#endif
        }
        return .image(legacyImage)
    }
}

extension View {
    /// Choosing and framing a new Library picture.
    func bannerPicker(isPresented: Binding<Bool>) -> some View { modifier(BannerPicker(isPresented: isPresented)) }
}

private struct BannerPicker: ViewModifier {
    @Binding var isPresented: Bool
    @State private var selectedPhoto: PhotosPickerItem?
    @State private var editingImage: UIImage?
    @State private var pendingGIFData: Data?
    @State private var isShowingCropEditor = false
    @State private var errorMessage: String?

    func body(content: Content) -> some View {
        content
            .photosPicker(isPresented: $isPresented, selection: $selectedPhoto, matching: .images)
            .onChange(of: selectedPhoto) { _, photo in
                guard let photo else { return }
                Task { @MainActor in
                    defer { selectedPhoto = nil }
                    do {
                        let picked = try await PickedArtwork.load(photo)
                        pendingGIFData = picked.gifData
                        editingImage = picked.image
                        isShowingCropEditor = true
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            }
            .sheet(isPresented: $isShowingCropEditor) {
                editingImage = nil
                pendingGIFData = nil
            } content: {
                if let editingImage {
                    ImageCropEditor(
                        image: editingImage,
                        title: "Library picture",
                        cropAspectRatio: ArtworkStorage.bannerAspectRatio,
                        outputSize: ArtworkStorage.bannerOutputSize,
                        cornerRadius: 18,
                        onSave: { image in save { try ArtworkStorage.saveBannerImage(image) } },
                        onSaveCrop: pendingGIFData.map { data in
                            { crop in save { try ArtworkStorage.saveBannerGIF(data, crop: crop) } }
                        }
                    )
                }
            }
            .alert(
                "Couldn’t Change the Picture",
                isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "Please choose a different image.")
            }
    }

    private func save(_ write: () throws -> Void) {
        do {
            try write()
            ArtworkStorage.clearLegacyBannerStorage()
            AppearanceSettings.shared.bannerDidChange()
        } catch {
            errorMessage = error.localizedDescription
#if DEBUG
            print("[Artwork] Banner save failed: \(error.localizedDescription)")
#endif
        }
    }
}
