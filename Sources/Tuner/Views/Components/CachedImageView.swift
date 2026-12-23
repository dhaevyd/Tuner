import AppKit
import SwiftUI

struct CachedImageView: View {
    let url: URL?
    let fallbackText: String
    var contentMode: ContentMode = .fit
    var cornerRadius: CGFloat = 8

    @State private var image: NSImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Color.white.opacity(0.06))

            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            } else {
                Text(fallbackText)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .padding(4)
            }
        }
        .task(id: url) {
            image = nil
            guard let url else { return }
            if let data = await LogoCache.shared.imageData(for: url) {
                image = NSImage(data: data)
            }
        }
    }
}
