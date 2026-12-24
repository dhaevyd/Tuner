import AppKit
import SwiftUI

struct CachedImageView: View {
    let url: URL?
    let fallbackText: String
    var contentMode: ContentMode = .fit
    var cornerRadius: CGFloat = 8
    /// The size the image will be displayed at, in points. When omitted the
    /// view measures its layout size; callers with a known frame can pass it
    /// so a cached image is found synchronously before the first frame.
    var targetSize: CGSize? = nil

    @State private var image: NSImage?
    @State private var loadedURL: URL?
    @State private var loadedKey: String?
    @State private var measuredSize: CGSize = .zero
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var effectiveTargetSize: CGSize {
        if let targetSize, targetSize.width > 0, targetSize.height > 0 {
            return targetSize
        }
        if measuredSize.width > 0, measuredSize.height > 0 {
            return measuredSize
        }
        return CGSize(width: 190, height: 285)
    }

    private var cacheKey: ImageCacheKey? {
        guard let url else { return nil }
        return ImageCacheKey(url: url, targetSize: effectiveTargetSize, scale: displayScale)
    }

    private var requestKey: RequestKey {
        RequestKey(url: url, storageKey: cacheKey?.storageKey, targetWidth: targetSize?.width, targetHeight: targetSize?.height)
    }

    private var displayedImage: NSImage? {
        guard let url else { return nil }
        if let key = cacheKey?.storageKey,
           let cached = ImageMemoryCache.shared.image(forKey: key) {
            return cached
        }
        if loadedURL == url, let image {
            return image
        }
        return nil
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Color.white.opacity(0.06))

            if let displayedImage {
                Image(nsImage: displayedImage)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .transition(.opacity)
            } else {
                Text(fallbackText)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .padding(4)
            }
        }
        .background(
            Group {
                if targetSize == nil {
                    GeometryReader { proxy in
                        Color.clear
                            .onAppear { measuredSize = proxy.size }
                            .onChange(of: proxy.size) { _, newSize in measuredSize = newSize }
                    }
                }
            }
        )
        .task(id: requestKey) {
            await loadImage()
        }
    }

    private func loadImage() async {
        guard let url else {
            image = nil
            loadedURL = nil
            loadedKey = nil
            return
        }

        let key = cacheKey ?? ImageCacheKey(url: url, targetSize: effectiveTargetSize, scale: displayScale)
        // Only clear when the URL actually changes so reused cells do not flash.
        if loadedURL != url {
            image = nil
            loadedURL = url
            loadedKey = nil
        }

        if let cached = ImageMemoryCache.shared.image(forKey: key.storageKey) {
            if loadedKey != key.storageKey || loadedURL != url {
                image = cached
                loadedURL = url
                loadedKey = key.storageKey
            }
            return
        }

        let result = await LogoCache.shared.image(
            for: url,
            maxPixelSize: key.maxPixelSize,
            cacheKey: key.storageKey
        )
        guard !Task.isCancelled, let result else { return }

        if result.fromMemory || reduceMotion {
            image = result.image
            loadedURL = url
            loadedKey = key.storageKey
        } else {
            withAnimation(.easeOut(duration: 0.15)) {
                image = result.image
                loadedURL = url
                loadedKey = key.storageKey
            }
        }
    }

    private struct RequestKey: Hashable {
        let url: URL?
        let storageKey: String?
        let targetWidth: CGFloat?
        let targetHeight: CGFloat?
    }
}
