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
    @State private var loadedCustomCover: TrackCoverMedia?
    @State private var loadedCustomCoverID: UUID?

    private var activeCustomCover: TrackCoverMedia? {
        if let customCoverMedia { return customCoverMedia }
        guard let customCoverID else { return nil }
        if let cached = ArtworkStorage.cachedTrackCover(for: customCoverID) {
            return cached
        }
        if loadedCustomCoverID == customCoverID, let loadedCustomCover {
            return loadedCustomCover
        }
        return nil
    }

    private var isAwaitingCustomCover: Bool {
        guard customCoverMedia == nil, let customCoverID else { return false }
        return activeCustomCover == nil && loadedCustomCoverID != customCoverID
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
            } else if isAwaitingCustomCover {
                placeholder()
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
            if customCoverMedia != nil {
                loadedImage = nil
                loadedKey = request.stableViewKey
                return
            }

            if let customCoverID {
                if let cached = ArtworkStorage.cachedTrackCover(for: customCoverID) {
                    loadedCustomCover = cached
                    loadedCustomCoverID = customCoverID
                    loadedImage = nil
                    loadedKey = request.stableViewKey
                    return
                }
                if loadedCustomCoverID != customCoverID {
                    loadedCustomCover = nil
                }
                let decoded = await ArtworkStorage.loadTrackCover(for: customCoverID)
                guard !Task.isCancelled else { return }
                loadedCustomCover = decoded
                loadedCustomCoverID = customCoverID
                if decoded != nil {
                    loadedImage = nil
                    loadedKey = request.stableViewKey
                    return
                }
            } else {
                loadedCustomCover = nil
                loadedCustomCoverID = nil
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
