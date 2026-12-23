//
//  ImageCropEditor.swift
//  Shaudi
//

import SwiftUI
import UIKit

/// Moves and enlarges a picture behind its frame. What will be cut away stays in sight, only darker.
struct ImageCropEditor: View {
    @Environment(\.dismiss) private var dismiss

    let image: UIImage
    let title: String
    let cropAspectRatio: CGFloat
    let outputSize: CGSize
    let cornerRadius: CGFloat
    var onSave: ((UIImage) -> Void)? = nil
    var onSaveCrop: ((ArtworkCrop) -> Void)? = nil

    @State private var scale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @GestureState private var gestureScale: CGFloat = 1
    @GestureState private var dragTranslation: CGSize = .zero

    private let maximumScale: CGFloat = 5

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                let viewportSize = cropSize(in: geometry.size)
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    picture(in: viewportSize)
                    Spacer(minLength: 0)
                    BottomAction {
                        VStack(spacing: 16) {
                            Text("Drag and pinch until it sits right.")
                                .foregroundStyle(ShaudiTheme.dashboardSecondaryText)
                            Button("Save") { save(viewportSize) }.buttonStyle(MainButtonStyle())
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .shaudiTitle(title)
            .shaudiSheet()
        }
    }

    private func picture(in viewportSize: CGSize) -> some View {
        let effectiveScale = clampedScale(scale * gestureScale)
        let effectiveOffset = clampedOffset(
            CGSize(width: offset.width + dragTranslation.width, height: offset.height + dragTranslation.height),
            scale: effectiveScale,
            viewportSize: viewportSize
        )
        let imageSize = baseImageSize(for: viewportSize)
        let hole = CGRect(origin: .zero, size: viewportSize)
        return Group {
            if image.images != nil {
                AnimatedPlaylistCoverImage(image: image, showsFirstFrameOnly: false)
            } else {
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.high)
            }
        }
        .frame(width: imageSize.width, height: imageSize.height)
        .scaleEffect(effectiveScale)
        .offset(effectiveOffset)
        .frame(width: viewportSize.width, height: viewportSize.height)
        .overlay {
            Path { path in
                path.addRect(hole.insetBy(dx: -3_000, dy: -3_000))
                path.addRoundedRect(in: hole, cornerSize: CGSize(width: cornerRadius, height: cornerRadius))
            }
            .fill(ShaudiTheme.sheetBackground.opacity(0.8), style: FillStyle(eoFill: true))
        }
        .overlay {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).strokeBorder(.white.opacity(0.5), lineWidth: 1)
        }
        .contentShape(Rectangle())
        .gesture(
            dragGesture(viewportSize: viewportSize)
                .simultaneously(with: magnifyGesture(viewportSize: viewportSize))
        )
        .accessibilityElement()
        .accessibilityLabel("Your picture")
        .accessibilityValue("\(Double(effectiveScale).formatted(.number.precision(.fractionLength(0...1)))) times its size")
        .accessibilityAdjustableAction { direction in
            scale = clampedScale(scale + (direction == .increment ? 0.25 : -0.25))
            offset = clampedOffset(offset, scale: scale, viewportSize: viewportSize)
        }
    }

    private func save(_ viewportSize: CGSize) {
        let finalOffset = clampedOffset(offset, scale: scale, viewportSize: viewportSize)
        if let onSaveCrop {
            onSaveCrop(
                ArtworkCrop(
                    scale: scale,
                    normalizedOffsetX: viewportSize.width > 0 ? finalOffset.width / viewportSize.width : 0,
                    normalizedOffsetY: viewportSize.height > 0 ? finalOffset.height / viewportSize.height : 0
                )
            )
        } else if let onSave {
            onSave(renderCroppedImage(viewportSize: viewportSize, scale: scale, offset: finalOffset))
        }
        dismiss()
    }

    private func cropSize(in availableSize: CGSize) -> CGSize {
        let maximumWidth = max(1, availableSize.width - ShaudiTheme.margin * 2)
        // The hint and the button below need the rest.
        let maximumHeight = max(1, availableSize.height - 170)
        let widthForMaximumHeight = maximumHeight * cropAspectRatio

        if widthForMaximumHeight < maximumWidth {
            return CGSize(width: widthForMaximumHeight, height: maximumHeight)
        }

        return CGSize(width: maximumWidth, height: maximumWidth / cropAspectRatio)
    }

    private func baseImageSize(for viewportSize: CGSize) -> CGSize {
        let imageAspectRatio = image.size.width / max(1, image.size.height)

        if imageAspectRatio > cropAspectRatio {
            return CGSize(
                width: viewportSize.height * imageAspectRatio,
                height: viewportSize.height
            )
        }

        return CGSize(
            width: viewportSize.width,
            height: viewportSize.width / max(imageAspectRatio, 0.001)
        )
    }

    private func clampedScale(_ proposedScale: CGFloat) -> CGFloat {
        min(max(proposedScale, 1), maximumScale)
    }

    private func clampedOffset(
        _ proposedOffset: CGSize,
        scale: CGFloat,
        viewportSize: CGSize
    ) -> CGSize {
        let imageSize = baseImageSize(for: viewportSize)
        let maximumX = max(0, (imageSize.width * scale - viewportSize.width) / 2)
        let maximumY = max(0, (imageSize.height * scale - viewportSize.height) / 2)

        return CGSize(
            width: min(max(proposedOffset.width, -maximumX), maximumX),
            height: min(max(proposedOffset.height, -maximumY), maximumY)
        )
    }

    private func dragGesture(viewportSize: CGSize) -> some Gesture {
        DragGesture()
            .updating($dragTranslation) { value, state, _ in
                state = value.translation
            }
            .onEnded { value in
                offset = clampedOffset(
                    CGSize(
                        width: offset.width + value.translation.width,
                        height: offset.height + value.translation.height
                    ),
                    scale: scale,
                    viewportSize: viewportSize
                )
            }
    }

    private func magnifyGesture(viewportSize: CGSize) -> some Gesture {
        MagnifyGesture()
            .updating($gestureScale) { value, state, _ in
                state = value.magnification
            }
            .onEnded { value in
                scale = clampedScale(scale * value.magnification)
                offset = clampedOffset(
                    offset,
                    scale: scale,
                    viewportSize: viewportSize
                )
            }
    }

    private func renderCroppedImage(
        viewportSize: CGSize,
        scale: CGFloat,
        offset: CGSize
    ) -> UIImage {
        let imageSize = baseImageSize(for: viewportSize)
        let renderedImageSize = CGSize(
            width: imageSize.width * scale,
            height: imageSize.height * scale
        )
        let horizontalOutputScale = outputSize.width / viewportSize.width
        let verticalOutputScale = outputSize.height / viewportSize.height
        let drawRect = CGRect(
            x: ((viewportSize.width - renderedImageSize.width) / 2 + offset.width)
                * horizontalOutputScale,
            y: ((viewportSize.height - renderedImageSize.height) / 2 + offset.height)
                * verticalOutputScale,
            width: renderedImageSize.width * horizontalOutputScale,
            height: renderedImageSize.height * verticalOutputScale
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true

        return UIGraphicsImageRenderer(size: outputSize, format: format).image { context in
            context.cgContext.setFillColor(UIColor.black.cgColor)
            context.cgContext.fill(CGRect(origin: .zero, size: outputSize))
            image.draw(in: drawRect)
        }
    }
}
