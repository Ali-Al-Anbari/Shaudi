//
//  SongArtworkView.swift
//  Shaudi
//

import SwiftUI
import UIKit

/// Unified, flicker-free song artwork view used across Search, Library, Playlists, Queue,
/// History, MiniPlayer, Now Playing, and Radio.
///
/// Priority order:
///   1. User custom track cover (static photo or animated GIF via `ArtworkStorage`) — always wins synchronously.
///   2. Official release artwork resolved via `OfficialArtworkService` (Deezer -> iTunes -> MusicBrainz/CAA).
///   3. Letterbox-trimmed YouTube thumbnail fallback (`YouTubeArtwork`).
///   4. Caller-supplied placeholder (matching each surface's existing design with zero layout shift).
struct SongArtworkView<Placeholder: View>: View {
    let request: ArtworkLookupRequest
    var customCoverID: UUID? = nil
    var customCoverMedia: TrackCoverMedia? = nil
    var persistedTrack: Track? = nil
    var tier: ArtworkResolutionTier = .thumbnail
    var priority: ArtworkPriority = .normal
    var trimFallbackLetterbox: Bool = true
    @ViewBuilder let placeholder: () -> Placeholder

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var loadedImage: UIImage?
    @State private var loadedKey: String = ""

    private var activeCustomCover: TrackCoverMedia? {
        if let customCoverMedia { return customCoverMedia }
        if let customCoverID { return ArtworkStorage.trackCover(for: customCoverID) }
        return nil
    }

    /// Synchronous cache read prevents placeholder flash on first render when artwork is already cached.
    private var displayedImage: UIImage? {
        if loadedKey == request.stableViewKey, let loadedImage {
            return loadedImage
        }
        return OfficialArtworkService.shared.cachedImage(for: request, tier: tier)
    }

    var body: some View {
        ZStack {
            if let cover = activeCustomCover {
                customCoverView(cover)
            } else if let image = displayedImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .transition(.opacity)
            } else {
                placeholder()
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: displayedImage != nil)
        .task(id: "\(customCoverID?.uuidString ?? "")|\(request.stableViewKey)|\(tier.rawValue)") {
            guard activeCustomCover == nil else {
                loadedImage = nil
                loadedKey = request.stableViewKey
                return
            }

            let targetKey = request.stableViewKey
            if let syncHit = OfficialArtworkService.shared.cachedImage(for: request, tier: tier) {
                loadedImage = syncHit
                loadedKey = targetKey
                return
            }

            // Clear stale image from a different song before starting async load.
            if loadedKey != targetKey {
                loadedImage = nil
            }

            let resolved = await OfficialArtworkService.shared.resolveImage(
                for: request,
                tier: tier,
                priority: priority,
                trimFallbackLetterbox: trimFallbackLetterbox
            )
            guard !Task.isCancelled else { return }

            loadedKey = targetKey
            loadedImage = resolved?.image

            // Gradually persist official matches onto saved Library tracks when they become visible or play.
            if let match = resolved?.match, let track = persistedTrack {
                OfficialArtworkService.shared.applyResolvedArtwork(match, to: track)
            }
        }
    }

    @ViewBuilder
    private func customCoverView(_ cover: TrackCoverMedia) -> some View {
        switch cover {
        case .image(let image):
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
        case .animatedGIF(let image):
            AnimatedPlaylistCoverImage(image: image, showsFirstFrameOnly: reduceMotion)
        }
    }
}
