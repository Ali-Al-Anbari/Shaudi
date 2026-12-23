//
//  RadioArtwork.swift
//  Shaudi
//

import SwiftUI
import UIKit

// The pieces Radio is drawn with: artwork, the colour taken from it, the broadcast mark, the on-air bars and the
// tuning dial. Everything is drawn in the app's own palette; the only colour that comes from outside is the
// glow behind a station's artwork, taken from the artwork itself.

@MainActor
final class RadioPalette {
    static let shared = RadioPalette()
    private static let maximumEntries = 128
    private var cache: [String: Color] = [:]
    private var cacheOrder: [String] = []

    /// The artwork's dominant colour, lifted or dimmed so it always reads as a glow on the dark canvas. nil when the
    /// picture has no colour of its own; the listener's accent then lights the page.
    func color(for request: ArtworkLookupRequest) async -> Color? {
        let key = request.canonicalKey
        guard !key.isEmpty else { return nil }
        if let hit = cache[key] { return hit }
        // Reuse any already-decoded image (large or thumbnail) before starting a separate download.
        let image: UIImage?
        if let cached = OfficialArtworkService.shared.cachedImage(for: request, tier: .thumbnail) {
            image = cached
        } else {
            image = await RadioArtworkLoader.shared.image(
                artist: request.artist, title: request.title, videoID: request.videoID,
                url: request.fallbackThumbnailURL, tier: .thumbnail, priority: .high
            )
        }
        guard let image else { return nil }
        let color = await Task.detached(priority: .utility) { Self.dominant(of: image) }.value
        if let color {
            cache[key] = color
            cacheOrder.removeAll { $0 == key }
            cacheOrder.append(key)
            if cacheOrder.count > Self.maximumEntries {
                cache.removeValue(forKey: cacheOrder.removeFirst())
            }
        }
        return color
    }

    /// The glow for what the station actually shows: the listener's own cover if it has one, else the most colourful
    /// artwork among the songs it is drawn from.
    func color(for station: RadioStation) async -> Color? {
        if let id = station.artworkID { return await color(ofPlaylistCover: id) }
        for seed in station.seeds.prefix(4) {
            let request = ArtworkLookupRequest(artist: seed.artist, title: seed.title, videoID: seed.videoID, fallbackThumbnailURL: seed.artworkURL)
            if let color = await color(for: request) { return color }
        }
        return nil
    }

    /// The light for a playlist: its own cover, else the song whose cover it shows.
    func color(for playlist: Playlist) async -> Color? {
        if let id = playlist.artworkID { return await color(ofPlaylistCover: id) }
        guard let track = playlist.leadTrackInPlaybackOrder else { return nil }
        return await color(for: track)
    }

    func color(for track: Track) async -> Color? {
        guard let id = track.customCoverID else { return await color(for: ArtworkLookupRequest(track: track)) }
        switch await ArtworkStorage.loadTrackCover(for: id) {
        case .image(let image): return await color(of: image)
        case .animatedGIF(let image): return await color(of: image.images?.first ?? image)
        case nil: return nil
        }
    }

    func color(for banner: BannerMedia?) async -> Color? {
        guard let image = banner?.image else { return nil }
        return await color(of: image.images?.first ?? image)
    }

    private func color(ofPlaylistCover id: UUID) async -> Color? {
        guard let image = await ArtworkStorage.loadPlaylistCover(for: id)?.image else { return nil }
        return await color(of: image.images?.first ?? image)
    }

    private func color(of image: UIImage) async -> Color? {
        await Task.detached(priority: .utility) { Self.dominant(of: image) }.value
    }

    nonisolated static func dominant(of image: UIImage) -> Color? {
        guard let cgImage = image.cgImage else { return nil }
        let side = 12
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(
            data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        // The centre square: letterbox bars and logos live at the edges.
        let w = CGFloat(cgImage.width), h = CGFloat(cgImage.height)
        let crop = CGRect(x: w * 0.2, y: h * 0.2, width: w * 0.6, height: h * 0.6)
        guard let centre = cgImage.cropping(to: crop) else { return nil }
        context.interpolationQuality = .medium
        context.draw(centre, in: CGRect(x: 0, y: 0, width: side, height: side))
        var r = 0.0, g = 0.0, b = 0.0, total = 0.0
        for i in 0..<side * side {
            let pr = Double(pixels[i * 4]) / 255, pg = Double(pixels[i * 4 + 1]) / 255, pb = Double(pixels[i * 4 + 2]) / 255
            let high = max(pr, pg, pb), low = min(pr, pg, pb)
            // Saturated, mid-bright pixels define a picture's colour; greys and blacks only dilute it.
            let weight = 0.05 + (high - low) * (1 - abs(high - 0.55))
            r += pr * weight; g += pg * weight; b += pb * weight; total += weight
        }
        guard total > 0 else { return nil }
        var ui = UIColor(red: r / total, green: g / total, blue: b / total, alpha: 1)
        var hue: CGFloat = 0, sat: CGFloat = 0, bri: CGFloat = 0, alpha: CGFloat = 0
        ui.getHue(&hue, saturation: &sat, brightness: &bri, alpha: &alpha)
        // Black, white and grey pictures have no hue worth showing; lifting one out of them would be invented.
        guard sat > 0.12, bri > 0.12 else { return nil }
        ui = UIColor(hue: hue, saturation: min(max(sat, 0.35), 0.85), brightness: min(max(bri, 0.45), 0.85), alpha: 1)
        return Color(uiColor: ui)
    }
}

@MainActor
final class RadioArtworkLoader {
    static let shared = RadioArtworkLoader()
    private let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 16 * 1_024 * 1_024
        return cache
    }()

    func clearMemoryCache() {
        cache.removeAllObjects()
    }

    /// Official release artwork when matched with confidence, else YouTube artwork with letterbox bars cut away.
    func image(
        artist: String? = nil,
        title: String? = nil,
        videoID: String,
        url: URL?,
        tier: ArtworkResolutionTier = .large,
        priority: ArtworkPriority = .normal
    ) async -> UIImage? {
        let request = ArtworkLookupRequest(artist: artist, title: title, videoID: videoID, fallbackThumbnailURL: url)
        if let resolved = await OfficialArtworkService.shared.resolveImage(
            for: request,
            tier: tier,
            priority: priority,
            trimFallbackLetterbox: true
        ) {
            return resolved.image
        }
        let key = (videoID.isEmpty ? url?.absoluteString : videoID) ?? ""
        guard !key.isEmpty else { return nil }
        if let hit = cache.object(forKey: key as NSString) { return hit }
        guard let source = await YouTubeArtwork.shared.image(videoID: videoID, fallback: url) else { return nil }
        let trimmed = await Task.detached(priority: .utility) { Self.trimLetterbox(source) }.value
        let byteCost = trimmed.cgImage.map { $0.bytesPerRow * $0.height }
            ?? Int(trimmed.size.width * trimmed.scale * trimmed.size.height * trimmed.scale) * 4
        cache.setObject(trimmed, forKey: key as NSString, cost: max(1, byteCost))
        return trimmed
    }

    nonisolated static func trimLetterbox(_ image: UIImage) -> UIImage {
        guard let cgImage = image.cgImage, cgImage.height > 40 else { return image }
        let width = 48
        let height = max(24, Int(Double(width) * Double(cgImage.height) / Double(cgImage.width)))
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return image }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        func isBar(_ row: Int) -> Bool {
            for x in 0..<width {
                let i = (row * width + x) * 4
                if max(pixels[i], pixels[i + 1], pixels[i + 2]) > 22 { return false }
            }
            return true
        }
        var top = 0, bottom = 0
        while top < height / 3, isBar(top) { top += 1 }
        while bottom < height / 3, isBar(height - 1 - bottom) { bottom += 1 }
        // Real bars are at least a twelfth of the frame; a dark photo is left alone.
        guard Double(top + bottom) / Double(height) > 0.08 else { return image }
        let scale = Double(cgImage.height) / Double(height)
        let cropTop = Int(Double(top) * scale) + 1, cropBottom = Int(Double(bottom) * scale) + 1
        let rect = CGRect(x: 0, y: cropTop, width: cgImage.width, height: cgImage.height - cropTop - cropBottom)
        guard rect.height > Double(cgImage.height) * 0.4, let cropped = cgImage.cropping(to: rect) else { return image }
        return UIImage(cgImage: cropped, scale: image.scale, orientation: image.imageOrientation)
    }
}

/// Square artwork: official single/album cover when matched, else letterbox-trimmed YouTube frame, with placeholder.
struct RadioArtwork: View {
    var artist: String? = nil
    var title: String? = nil
    let videoID: String
    let url: URL?
    var cornerRadius: CGFloat = 22
    /// False inside a collage, where the cell's own shape decides.
    var isSquare = true
    var tier: ArtworkResolutionTier = .large
    var priority: ArtworkPriority = .normal

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var image: UIImage?
    @State private var loadedKey = ""

    private var request: ArtworkLookupRequest {
        ArtworkLookupRequest(artist: artist, title: title, videoID: videoID, fallbackThumbnailURL: url)
    }

    private var displayedImage: UIImage? {
        if loadedKey == request.stableViewKey, let image { return image }
        return OfficialArtworkService.shared.cachedImage(for: request, tier: tier)
    }

    var body: some View {
        // The square is decided first; the picture fills it and is cropped, never the other way round.
        // Only a lone artwork asks for a square; in a collage the cell decides (a nil ratio would still keep it 1:1).
        Color.clear
            .modifier(SquareIfNeeded(isSquare: isSquare))
            .overlay {
                ZStack {
                    ShaudiTheme.dashboardPlaceholder
                    if let displayedImage {
                        Image(uiImage: displayedImage).resizable().scaledToFill().transition(.opacity)
                    } else {
                        Image(systemName: "music.note")
                            .font(.system(size: 26, weight: .light))
                            .foregroundStyle(ShaudiTheme.accentText.opacity(0.7))
                    }
                }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: displayedImage != nil)
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(.white.opacity(0.08), lineWidth: 1)
            }
            .accessibilityHidden(true)
            .task(id: "\(request.stableViewKey)|\(tier.rawValue)") {
                let targetKey = request.stableViewKey
                if let syncHit = OfficialArtworkService.shared.cachedImage(for: request, tier: tier) {
                    image = syncHit
                    loadedKey = targetKey
                    return
                }
                if loadedKey != targetKey { image = nil }
                let resolved = await RadioArtworkLoader.shared.image(
                    artist: artist, title: title, videoID: videoID, url: url, tier: tier, priority: priority
                )
                guard !Task.isCancelled else { return }
                loadedKey = targetKey
                image = resolved
            }
    }
}

private struct SquareIfNeeded: ViewModifier {
    let isSquare: Bool
    func body(content: Content) -> some View {
        if isSquare { content.aspectRatio(1, contentMode: .fit) } else { content }
    }
}

/// Three arcs radiating from a point: the mark for "this is a station".
struct RadioSignalShape: Shape {
    var arcs = 3

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let origin = CGPoint(x: rect.minX + rect.width * 0.14, y: rect.midY)
        let step = (rect.width * 0.86) / (CGFloat(arcs) + 0.4)
        path.addEllipse(in: CGRect(x: origin.x - 1.6, y: origin.y - 1.6, width: 3.2, height: 3.2))
        for index in 1...arcs {
            let radius = step * (CGFloat(index) + 0.2)
            let start = Angle.degrees(-38).radians
            path.move(to: CGPoint(x: origin.x + radius * CGFloat(cos(start)), y: origin.y + radius * CGFloat(sin(start))))
            path.addArc(center: origin, radius: radius, startAngle: .degrees(-38), endAngle: .degrees(38), clockwise: false)
        }
        return path
    }
}

struct RadioSignalMark: View {
    var size: CGFloat = 22
    var tint: Color = ShaudiTheme.accent
    var body: some View {
        RadioSignalShape()
            .stroke(tint, style: StrokeStyle(lineWidth: max(1.4, size / 12), lineCap: .round))
            .frame(width: size, height: size * 0.8)
            .accessibilityHidden(true)
    }
}

/// Four bars that dance while a station is on the air and rest, level, when it is not.
struct RadioOnAirBars: View {
    var isPlaying: Bool
    var tint: Color = ShaudiTheme.accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isTabVisible) private var isTabVisible

    private var shouldAnimate: Bool {
        isPlaying && !reduceMotion && scenePhase == .active && isTabVisible
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: !shouldAnimate)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            HStack(alignment: .center, spacing: 2.5) {
                ForEach(0..<4, id: \.self) { index in
                    let phase = t * (2.2 + Double(index) * 0.55) + Double(index) * 1.3
                    let level = shouldAnimate ? 0.35 + 0.65 * abs(sin(phase)) : 0.4
                    Capsule().fill(tint).frame(width: 3, height: 4 + 12 * level)
                }
            }
            .frame(height: 16)
        }
        .accessibilityHidden(true)
    }
}

/// A tuning dial that shows a station's character: the needle sits further right the more adventurous the
/// station is. It moves as the sliders move.
struct RadioDial: View {
    /// 0 (familiar) ... 1 (adventurous)
    var position: Double
    var tint: Color = ShaudiTheme.accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 6) {
            GeometryReader { proxy in
                let width = proxy.size.width
                ZStack(alignment: .topLeading) {
                    HStack(spacing: 0) {
                        ForEach(0..<41, id: \.self) { index in
                            Capsule()
                                .fill(.white.opacity(index % 5 == 0 ? 0.42 : 0.2))
                                .frame(width: 1.5, height: index % 5 == 0 ? 14 : 8)
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .frame(height: 18, alignment: .top)

                    Capsule()
                        .fill(tint)
                        .frame(width: 3, height: 28)
                        .shadow(color: tint.opacity(0.8), radius: 6)
                        .offset(x: width * min(max(position, 0), 1) - 1.5, y: -4)
                }
            }
            .frame(height: 26)
            .animation(reduceMotion ? nil : .spring(response: 0.45, dampingFraction: 0.78), value: position)

            HStack {
                Text("Familiar")
                Spacer()
                Text("Adventurous")
            }
            .font(ShaudiTheme.bodyFont(size: 12, relativeTo: .caption))
            .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Station character")
        .accessibilityValue(position < 0.35 ? "Familiar" : position > 0.65 ? "Adventurous" : "In between")
    }
}

extension RadioTuning {
    /// Where the dial's needle sits: mostly discovery, a little how far the station may wander.
    var dialPosition: Double { min(1, max(0, 0.6 * discovery + 0.4 * (1 - closeness))) }
}

// MARK: - Station artwork

/// A station's picture: the one the listener chose (a photo or an animated GIF, kept by the shared artwork storage),
/// otherwise a collage of its songs' artwork, or the song's own artwork for a single-song station.
struct RadioStationArtwork: View {
    let station: RadioStation
    var cornerRadius: CGFloat = 22

    @State private var loadedCover: PlaylistCoverMedia?
    @State private var loadedArtworkID: UUID?

    private var activeCustomCover: PlaylistCoverMedia? {
        guard let artworkID = station.artworkID else { return nil }
        if let cached = ArtworkStorage.cachedPlaylistCover(for: artworkID) {
            return cached
        }
        if loadedArtworkID == artworkID, let loadedCover {
            return loadedCover
        }
        return nil
    }

    private var isAwaitingCustomCover: Bool {
        guard let artworkID = station.artworkID else { return false }
        return activeCustomCover == nil && loadedArtworkID != artworkID
    }

    var body: some View {
        Group {
            if let cover = activeCustomCover {
                RadioCustomCover(media: cover, cornerRadius: cornerRadius)
            } else if isAwaitingCustomCover {
                Color.clear
                    .aspectRatio(1, contentMode: .fit)
                    .background(ShaudiTheme.dashboardPlaceholder)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            } else if station.seeds.count > 1 {
                RadioCollage(seeds: Array(station.seeds.prefix(4)), cornerRadius: cornerRadius)
            } else {
                RadioArtwork(
                    artist: station.seedArtist,
                    title: station.seedTitle,
                    videoID: station.seedVideoID,
                    url: station.artworkURL,
                    cornerRadius: cornerRadius,
                    priority: .high
                )
            }
        }
        .task(id: station.artworkID) {
            guard let artworkID = station.artworkID else {
                loadedCover = nil
                loadedArtworkID = nil
                return
            }
            if let cached = ArtworkStorage.cachedPlaylistCover(for: artworkID) {
                loadedCover = cached
                loadedArtworkID = artworkID
                return
            }
            if loadedArtworkID != artworkID {
                loadedCover = nil
            }
            let decoded = await ArtworkStorage.loadPlaylistCover(for: artworkID)
            guard !Task.isCancelled else { return }
            loadedCover = decoded
            loadedArtworkID = artworkID
        }
    }
}

/// The listener's own photo or GIF, cropped the way they framed it, in the same square as every other artwork.
struct RadioCustomCover: View {
    let media: PlaylistCoverMedia
    var cornerRadius: CGFloat = 22
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                GeometryReader { proxy in
                    ZStack {
                        ShaudiTheme.dashboardPlaceholder
                        switch media {
                        case .image(let image):
                            Image(uiImage: image).resizable().scaledToFill()
                        case .animatedGIF(let image, let crop):
                            let base = ArtworkCrop.baseImageSize(for: image.size, in: proxy.size)
                            let scale = max(1, crop.scale)
                            let offset = crop.clampedOffset(scaledSize: CGSize(width: base.width * scale, height: base.height * scale), viewportSize: proxy.size)
                            AnimatedPlaylistCoverImage(image: image, showsFirstFrameOnly: reduceMotion)
                                .frame(width: base.width, height: base.height)
                                .scaleEffect(scale)
                                .offset(offset)
                        }
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .clipped()
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).strokeBorder(.white.opacity(0.08), lineWidth: 1) }
            .accessibilityHidden(true)
    }
}

/// Up to four songs' artwork as one square: halves for two, a half and two quarters for three, quarters for four.
struct RadioCollage: View {
    let seeds: [RadioSeed]
    var cornerRadius: CGFloat = 22

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                GeometryReader { proxy in
                    let w = proxy.size.width, h = proxy.size.height, gap: CGFloat = 1.5
                    ZStack(alignment: .topLeading) {
                        ShaudiTheme.dashboardPlaceholder
                        ForEach(Array(frames(w: w, h: h, gap: gap).enumerated()), id: \.offset) { index, frame in
                            RadioArtwork(
                                artist: seeds[index].artist,
                                title: seeds[index].title,
                                videoID: seeds[index].videoID,
                                url: seeds[index].artworkURL,
                                cornerRadius: 0,
                                isSquare: false,
                                tier: .thumbnail
                            )
                                .frame(width: frame.width, height: frame.height)
                                .clipped()
                                .offset(x: frame.minX, y: frame.minY)
                        }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).strokeBorder(.white.opacity(0.08), lineWidth: 1) }
            .accessibilityHidden(true)
    }

    private func frames(w: CGFloat, h: CGFloat, gap: CGFloat) -> [CGRect] {
        let halfW = (w - gap) / 2, halfH = (h - gap) / 2
        switch seeds.count {
        case 0, 1: return [CGRect(x: 0, y: 0, width: w, height: h)]
        case 2: return [CGRect(x: 0, y: 0, width: halfW, height: h), CGRect(x: halfW + gap, y: 0, width: halfW, height: h)]
        case 3: return [CGRect(x: 0, y: 0, width: halfW, height: h),
                        CGRect(x: halfW + gap, y: 0, width: halfW, height: halfH),
                        CGRect(x: halfW + gap, y: halfH + gap, width: halfW, height: halfH)]
        default: return [CGRect(x: 0, y: 0, width: halfW, height: halfH), CGRect(x: halfW + gap, y: 0, width: halfW, height: halfH),
                         CGRect(x: 0, y: halfH + gap, width: halfW, height: halfH), CGRect(x: halfW + gap, y: halfH + gap, width: halfW, height: halfH)]
        }
    }
}
