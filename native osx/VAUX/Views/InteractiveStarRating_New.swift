import SwiftUI

/// Five-star rating used in table rows.
///
/// Cheap to create and update: the stars are drawn in one `Canvas` pass from a plain `rating`
/// value, and a single hover tracker and a single tap on the container replace five buttons
/// with their own hover handlers. Clicking a star sets the rating in one click.
/// `metadataManager` is deliberately not observed: the table passes the current
/// (optimistic) rating in, so only rows whose rating changed are redrawn.
struct InteractiveStarRating_New: View {
    let trackId: Int
    let rating: Int
    let metadataManager: TrackMetadataManager

    /// Star under the pointer (1...5), or 0 when the pointer is not over the stars.
    @State private var hoveredStar: Int = 0

    private static let starCount = 5
    private static let starSize: CGFloat = 14
    private static let starSpacing: CGFloat = 2
    private static let hoverScale: CGFloat = 1.1
    private static let starsWidth = CGFloat(starCount) * starSize + CGFloat(starCount - 1) * starSpacing
    private static let horizontalPadding: CGFloat = 4
    /// Width the view needs to show all five stars, padding included.
    static let fittingWidth = starsWidth + 2 * horizontalPadding

    var body: some View {
        let rating = self.rating
        let hoveredStar = self.hoveredStar
        Canvas { context, _ in
            let filled = context.resolve(Image(systemName: "star.fill"))
            let empty = context.resolve(Image(systemName: "star"))
            let scale = max(context.environment.displayScale, 1)
            // Like an `Image` view, put each symbol's origin on a device pixel.
            func snapped(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
            for star in 1...Self.starCount {
                let isHovered = hoveredStar >= star
                var image = (isHovered || star <= rating) ? filled : empty
                image.shading = .color(isHovered ? .orange : (star <= rating ? .yellow : .gray))
                let slotX = CGFloat(star - 1) * (Self.starSize + Self.starSpacing)
                let size = image.size
                let origin = CGPoint(
                    x: snapped(slotX + (Self.starSize - size.width) / 2),
                    y: snapped((Self.starSize - size.height) / 2)
                )
                if isHovered {
                    var scaled = context
                    scaled.translateBy(x: origin.x + size.width / 2, y: origin.y + size.height / 2)
                    scaled.scaleBy(x: Self.hoverScale, y: Self.hoverScale)
                    scaled.draw(image, at: .zero, anchor: .center)
                } else {
                    context.draw(image, at: origin, anchor: .topLeading)
                }
            }
        }
        .font(.caption)
        .frame(width: Self.starsWidth, height: Self.starSize)
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active(let location):
                let star = Self.star(at: location.x)
                if self.hoveredStar != star { self.hoveredStar = star }
            case .ended:
                if self.hoveredStar != 0 { self.hoveredStar = 0 }
            }
        }
        .gesture(
            SpatialTapGesture().onEnded { value in
                metadataManager.updateRating(for: trackId, rating: Self.star(at: value.location.x))
            }
        )
        .padding(.horizontal, Self.horizontalPadding)
        .padding(.vertical, 2)
        .accessibilityElement()
        .accessibilityLabel("Rating")
        .accessibilityValue("\(rating) of \(Self.starCount) stars")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                metadataManager.updateRating(for: trackId, rating: min(Self.starCount, rating + 1))
            case .decrement:
                metadataManager.updateRating(for: trackId, rating: max(0, rating - 1))
            @unknown default:
                break
            }
        }
    }

    /// Star (1...5) at horizontal position `x` in the stars' own coordinates.
    private static func star(at x: CGFloat) -> Int {
        let index = Int((x / (starSize + starSpacing)).rounded(.down)) + 1
        return min(max(index, 1), starCount)
    }
}
