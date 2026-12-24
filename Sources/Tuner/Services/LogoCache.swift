import AppKit
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import TunerCore

/// Result of an image lookup. `fromMemory` lets views skip the fade-in for
/// images that were already decoded and cached.
struct ImageFetchResult: @unchecked Sendable {
    let image: NSImage
    let fromMemory: Bool
}

/// Synchronous, thread-safe in-memory cache of decoded images. Views check this
/// directly during body evaluation so an already-cached image never flashes a
/// placeholder frame.
final class ImageMemoryCache: @unchecked Sendable {
    static let shared = ImageMemoryCache()

    private let cache = NSCache<NSString, NSImage>()

    private init() {
        cache.totalCostLimit = 150 * 1024 * 1024
        cache.countLimit = 900
    }

    func image(forKey key: String) -> NSImage? {
        cache.object(forKey: key as NSString)
    }

    func setImage(_ image: NSImage, forKey key: String) {
        let cost = Self.cost(for: image)
        cache.setObject(image, forKey: key as NSString, cost: cost)
    }

    func removeAll() {
        cache.removeAllObjects()
    }

    private static func cost(for image: NSImage) -> Int {
        if let rep = image.representations.first as? NSBitmapImageRep,
           rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            return rep.pixelsWide * rep.pixelsHigh * 4
        }
        let width = max(1, Int(image.size.width))
        let height = max(1, Int(image.size.height))
        return width * height * 4
    }
}

/// Cache key combining the URL with a bucketed target pixel size.
struct ImageCacheKey: Hashable {
    let storageKey: String
    let maxPixelSize: Int

    init(url: URL, targetSize: CGSize, scale: CGFloat) {
        let longestSide = max(targetSize.width, targetSize.height)
        let pixelSize = Double(max(0, longestSide) * max(1, scale))
        let bucket = ImageCacheBucket.quantize(maxPixelSize: pixelSize)
        self.maxPixelSize = bucket
        self.storageKey = "\(url.absoluteString)#\(bucket)"
    }
}

/// Counting async semaphore with cancellation support. A cancelled waiter is
/// removed without consuming a slot, so a download abandoned by scrolling
/// cannot leak concurrency capacity.
actor AsyncSemaphore {
    private let limit: Int
    private var available: Int
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    init(limit: Int) {
        self.limit = max(1, limit)
        self.available = max(1, limit)
    }

    func acquire() async throws {
        if Task.isCancelled { throw CancellationError() }
        if available > 0 {
            available -= 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters.append((id: id, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    func release() {
        if waiters.isEmpty {
            available = min(limit, available + 1)
        } else {
            let waiter = waiters.removeFirst()
            waiter.continuation.resume()
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }
}

private enum ImageFetchOutcome: Sendable {
    case data(Data)
    case failed
    case cancelled
}

actor LogoCache {
    static let shared = LogoCache()

    private static let failureTTL: TimeInterval = 10 * 60
    private static let diskSizeLimit: Int64 = 500 * 1024 * 1024
    private static let diskWriteEvictionThreshold = 200
    private static let maxConcurrentDownloads = 6
    private static let browserUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    private let diskDirectory: URL
    private let session: URLSession
    private let downloadGate: AsyncSemaphore
    private var inFlightDownloads: [URL: InFlightDownload] = [:]
    private var failedURLs: [URL: Date] = [:]
    private var diskWriteCount = 0

    private struct InFlightDownload {
        let id: UUID
        let task: Task<ImageFetchOutcome, Never>
        var waiters: Set<UUID>
    }

    init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.diskDirectory = caches.appendingPathComponent("com.dami.tuner/images", isDirectory: true)
        try? FileManager.default.createDirectory(at: diskDirectory, withIntermediateDirectories: true)

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 20
        config.urlCache = nil
        config.httpMaximumConnectionsPerHost = Self.maxConcurrentDownloads
        self.session = URLSession(configuration: config)
        self.downloadGate = AsyncSemaphore(limit: Self.maxConcurrentDownloads)

        let directory = self.diskDirectory
        let limit = Self.diskSizeLimit
        Task.detached(priority: .utility) {
            LogoCache.evictDiskCache(directory: directory, limitBytes: limit)
        }
    }

    /// Loads, downsamples, and caches the image for `url`.
    func image(for url: URL, maxPixelSize: Int, cacheKey: String) async -> ImageFetchResult? {
        if let cached = ImageMemoryCache.shared.image(forKey: cacheKey) {
            return ImageFetchResult(image: cached, fromMemory: true)
        }

        if let failedAt = failedURLs[url] {
            if Date().timeIntervalSince(failedAt) < Self.failureTTL {
                return nil
            }
            failedURLs.removeValue(forKey: url)
        }

        let diskURL = diskPath(for: url)
        if let image = await Self.readAndDecodeFromDisk(diskURL: diskURL, maxPixelSize: maxPixelSize) {
            guard !Task.isCancelled else { return nil }
            ImageMemoryCache.shared.setImage(image, forKey: cacheKey)
            return ImageFetchResult(image: image, fromMemory: false)
        }

        let outcome = await fetchData(for: url)
        let data: Data
        switch outcome {
        case .data(let fetched):
            data = fetched
        case .failed:
            if !Task.isCancelled { markFailed(url) }
            return nil
        case .cancelled:
            return nil
        }
        guard !Task.isCancelled else { return nil }

        if let cached = ImageMemoryCache.shared.image(forKey: cacheKey) {
            return ImageFetchResult(image: cached, fromMemory: true)
        }
        guard let image = await Self.decodeAsync(data: data, maxPixelSize: maxPixelSize) else {
            if !Task.isCancelled { markFailed(url) }
            return nil
        }
        guard !Task.isCancelled else { return nil }
        ImageMemoryCache.shared.setImage(image, forKey: cacheKey)
        return ImageFetchResult(image: image, fromMemory: false)
    }

    func clear() async {
        for entry in inFlightDownloads.values {
            entry.task.cancel()
        }
        inFlightDownloads.removeAll()
        failedURLs.removeAll()
        diskWriteCount = 0
        ImageMemoryCache.shared.removeAll()
        let directory = diskDirectory
        await Task.detached(priority: .utility) {
            let fm = FileManager.default
            try? fm.removeItem(at: directory)
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }.value
    }

    // MARK: - Network

    private func fetchData(for url: URL) async -> ImageFetchOutcome {
        if Task.isCancelled { return .cancelled }
        let waiterID = UUID()
        let download: InFlightDownload

        if var existing = inFlightDownloads[url] {
            existing.waiters.insert(waiterID)
            inFlightDownloads[url] = existing
            download = existing
        } else {
            let id = UUID()
            let diskURL = diskPath(for: url)
            let gate = downloadGate
            let session = self.session
            let userAgent = Self.browserUserAgent
            let task: Task<ImageFetchOutcome, Never> = Task.detached(priority: .userInitiated) { [weak self] in
                if Task.isCancelled { return .cancelled }
                do {
                    try await gate.acquire()
                } catch {
                    return .cancelled
                }

                var outcome: ImageFetchOutcome = .failed
                if Task.isCancelled {
                    outcome = .cancelled
                } else {
                    var request = URLRequest(url: url)
                    request.timeoutInterval = 12
                    request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
                    do {
                        let (data, response) = try await session.data(for: request)
                        if Task.isCancelled {
                            outcome = .cancelled
                        } else if let http = response as? HTTPURLResponse,
                                  (200...299).contains(http.statusCode),
                                  !data.isEmpty {
                            let fm = FileManager.default
                            try? fm.createDirectory(
                                at: diskURL.deletingLastPathComponent(),
                                withIntermediateDirectories: true
                            )
                            if (try? data.write(to: diskURL, options: .atomic)) != nil {
                                await self?.noteDiskWrite()
                            }
                            outcome = .data(data)
                        } else {
                            outcome = .failed
                        }
                    } catch is CancellationError {
                        outcome = .cancelled
                    } catch {
                        outcome = Task.isCancelled ? .cancelled : .failed
                    }
                }
                await gate.release()
                return outcome
            }

            let entry = InFlightDownload(id: id, task: task, waiters: [waiterID])
            inFlightDownloads[url] = entry
            download = entry
        }

        let downloadID = download.id
        let outcome = await withTaskCancellationHandler {
            await download.task.value
        } onCancel: { [weak self] in
            Task { await self?.cancelWaiter(url: url, downloadID: downloadID, waiterID: waiterID) }
        }
        finishWaiter(url: url, downloadID: downloadID, waiterID: waiterID)
        if Task.isCancelled { return .cancelled }
        return outcome
    }

    private func finishWaiter(url: URL, downloadID: UUID, waiterID: UUID) {
        guard var entry = inFlightDownloads[url], entry.id == downloadID else { return }
        entry.waiters.remove(waiterID)
        if entry.waiters.isEmpty {
            inFlightDownloads[url] = nil
        } else {
            inFlightDownloads[url] = entry
        }
    }

    private func cancelWaiter(url: URL, downloadID: UUID, waiterID: UUID) {
        guard var entry = inFlightDownloads[url], entry.id == downloadID else { return }
        entry.waiters.remove(waiterID)
        if entry.waiters.isEmpty {
            inFlightDownloads[url] = nil
            entry.task.cancel()
        } else {
            inFlightDownloads[url] = entry
        }
    }

    private func noteDiskWrite() {
        diskWriteCount += 1
        guard diskWriteCount >= Self.diskWriteEvictionThreshold else { return }
        diskWriteCount = 0
        let directory = diskDirectory
        let limit = Self.diskSizeLimit
        Task.detached(priority: .utility) {
            LogoCache.evictDiskCache(directory: directory, limitBytes: limit)
        }
    }

    private func markFailed(_ url: URL) {
        failedURLs[url] = Date()
        if failedURLs.count > 500 {
            let cutoff = Date().addingTimeInterval(-Self.failureTTL)
            failedURLs = failedURLs.filter { $0.value > cutoff }
        }
    }

    // MARK: - Decoding & Disk

    private func diskPath(for url: URL) -> URL {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return diskDirectory.appendingPathComponent(name)
    }

    private nonisolated static func readAndDecodeFromDisk(diskURL: URL, maxPixelSize: Int) async -> NSImage? {
        await Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: diskURL), !data.isEmpty else { return nil }
            guard let image = decodeImage(data: data, maxPixelSize: maxPixelSize) else { return nil }
            try? FileManager.default.setAttributes(
                [.modificationDate: Date()],
                ofItemAtPath: diskURL.path
            )
            return image
        }.value
    }

    private nonisolated static func decodeAsync(data: Data, maxPixelSize: Int) async -> NSImage? {
        await Task.detached(priority: .userInitiated) {
            decodeImage(data: data, maxPixelSize: maxPixelSize)
        }.value
    }

    private nonisolated static func decodeImage(data: Data, maxPixelSize: Int) -> NSImage? {
        guard !data.isEmpty else { return nil }
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else { return nil }
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize)
        ]
        if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) {
            return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        }
        guard let fullImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return NSImage(
            cgImage: fullImage,
            size: NSSize(width: fullImage.width, height: fullImage.height)
        )
    }

    private nonisolated static func evictDiskCache(directory: URL, limitBytes: Int64) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var entries: [(url: URL, size: Int64, modified: Date)] = []
        var total: Int64 = 0
        for url in urls {
            guard let values = try? url.resourceValues(
                forKeys: [.fileSizeKey, .contentModificationDateKey]
            ), let size = values.fileSize else { continue }
            let size64 = Int64(size)
            total += size64
            entries.append((url, size64, values.contentModificationDate ?? .distantPast))
        }
        guard total > limitBytes else { return }

        entries.sort { $0.modified < $1.modified }
        let target = Int64(Double(limitBytes) * 0.9)
        var current = total
        for entry in entries {
            if current <= target { break }
            try? fm.removeItem(at: entry.url)
            current -= entry.size
        }
    }
}
