import SwiftUI

/// Placeholder grid shown while a VOD catalog is still loading. Mirrors the
/// real card layout (2:3 poster + title lines) so the grid does not jump.
struct CatalogSkeletonGrid: View {
    let columns: [GridItem]
    var itemCount: Int = 12
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if reduceMotion {
                grid(phase: nil)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                    grid(phase: Self.phase(for: timeline.date))
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func grid(phase: Double?) -> some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 22) {
                ForEach(0..<itemCount, id: \.self) { _ in
                    SkeletonPosterCard(phase: phase)
                }
            }
            .padding(20)
        }
    }

    private static func phase(for date: Date) -> Double {
        let period = 1.6
        let remainder = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period)
        return remainder / period
    }
}

private struct SkeletonPosterCard: View {
    let phase: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            SkeletonShimmerBlock(cornerRadius: 10, phase: phase)
                .aspectRatio(2 / 3, contentMode: .fit)

            SkeletonShimmerBlock(cornerRadius: 3, phase: phase)
                .frame(height: 10)
                .frame(maxWidth: .infinity)

            SkeletonShimmerBlock(cornerRadius: 3, phase: phase)
                .frame(width: 76, height: 8)
        }
    }
}

private struct SkeletonShimmerBlock: View {
    let cornerRadius: CGFloat
    let phase: Double?

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(Color.white.opacity(0.06))
            .overlay {
                if let phase {
                    GeometryReader { geometry in
                        let width = geometry.size.width
                        let height = geometry.size.height
                        let bandWidth = max(60, width * 0.55)
                        let travel = width + bandWidth
                        let offset = -bandWidth + CGFloat(phase) * travel
                        LinearGradient(
                            colors: [
                                Color.white.opacity(0),
                                Color.white.opacity(0.10),
                                Color.white.opacity(0)
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: bandWidth, height: height)
                        .offset(x: offset)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(.white.opacity(0.04))
            )
    }
}

/// Small redacted placeholder used by detail sheets while metadata loads.
struct RedactedTextPlaceholder: View {
    let text: String
    var font: Font = .callout
    var lineLimit: Int = 1

    var body: some View {
        Text(text)
            .font(font)
            .lineLimit(lineLimit)
            .redacted(reason: .placeholder)
            .accessibilityHidden(true)
    }
}
