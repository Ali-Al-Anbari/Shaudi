//
//  LookPreview.swift
//  Shaudi
//

import SwiftData
import SwiftUI

/// The Library in small. Whatever is chosen below it shows here at once, in the place where it will be seen.
struct LookPreview: View {
    let onChoosePicture: () -> Void
    private let appearance = AppearanceSettings.shared
    @Query(Self.mostPlayed) private var songs: [Track]
    @State private var light: Color?
    @State private var isAskingToRemove = false

    private static var mostPlayed: FetchDescriptor<Track> {
        var descriptor = FetchDescriptor<Track>(sortBy: [SortDescriptor(\.playCount, order: .reverse)])
        descriptor.fetchLimit = 1
        return descriptor
    }

    var body: some View {
        let room = ShaudiTheme.roomLight(light ?? appearance.primaryColor)
        VStack(alignment: .leading, spacing: 0) {
            picture(room)
            VStack(alignment: .leading, spacing: 0) {
                Text("My Collection")
                    .font(ShaudiTheme.scriptFont(size: 27, relativeTo: .title2))
                    .foregroundStyle(ShaudiTheme.accentText)
                HStack {
                    if let song = songs.first {
                        SongRowLabel(track: song)
                    } else {
                        SongRowLabel(
                            title: "Your favorite song", artist: "Whoever sings it",
                            request: ArtworkLookupRequest(artist: nil, title: nil)
                        )
                    }
                    Image(systemName: "heart.fill")
                        .foregroundStyle(ShaudiTheme.lavenderText)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .padding(.bottom, 7)
            .accessibilityHidden(true)
        }
        .background(LinearGradient(colors: [room, ShaudiTheme.dashboardPlaceholder], startPoint: .center, endPoint: .bottom))
        .clipShape(shape)
        .overlay { shape.strokeBorder(ShaudiTheme.hairline) }
        // On a phone lying on its side it stays a miniature.
        .frame(maxWidth: 440)
        .frame(maxWidth: .infinity)
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 24, style: .continuous) }

    private func picture(_ room: Color) -> some View {
        LibraryBanner(light: $light, onChoose: onChoosePicture)
            .aspectRatio(ArtworkStorage.bannerAspectRatio, contentMode: .fit)
            .overlay {
                LinearGradient(
                    stops: [.init(color: room.opacity(0), location: 0.4), .init(color: room.opacity(0.75), location: 0.78), .init(color: room, location: 1)],
                    startPoint: .top, endPoint: .bottom
                )
                .allowsHitTesting(false)
            }
            .overlay(alignment: .bottomLeading) {
                Text(LibraryView.loveMessages[0])
                    .font(ShaudiTheme.scriptFont(size: 32, relativeTo: .title))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .padding(.horizontal, 16)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .overlay(alignment: .topTrailing) {
                Menu {
                    Button("Choose a Picture or GIF", systemImage: "photo", action: onChoosePicture)
                    // The colour is known once there is a picture.
                    if light != nil {
                        Button("Remove Picture", systemImage: "trash", role: .destructive) { isAskingToRemove = true }
                    }
                } label: {
                    Label("Picture", systemImage: "photo")
                        .font(ShaudiTheme.bodyFont(size: 15, relativeTo: .subheadline).weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                        .background(.black.opacity(0.45), in: Capsule())
                        .contentShape(Capsule())
                }
                .confirmationDialog("Take this picture down?", isPresented: $isAskingToRemove, titleVisibility: .visible) {
                    Button("Remove Picture", role: .destructive) {
                        ArtworkStorage.resetBannerImage()
                        appearance.bannerDidChange()
                    }
                } message: {
                    Text("Your Library will have no picture until you choose another one. The original in Photos stays where it is.")
                }
                .padding(10)
            }
    }
}
