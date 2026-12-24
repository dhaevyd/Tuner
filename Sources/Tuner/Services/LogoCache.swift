import CryptoKit
import Foundation

actor LogoCache {
    static let shared = LogoCache()

    private let memoryCache = NSCache<NSString, NSData>()
    private let diskDirectory: URL
    private let session: URLSession
    private var inFlight: [URL: Task<Data?, Never>] = [:]

    init() {
        memoryCache.countLimit = 400
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.diskDirectory = caches.appendingPathComponent("com.dami.tuner/images", isDirectory: true)
        try? FileManager.default.createDirectory(at: diskDirectory, withIntermediateDirectories: true)

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 12
        config.urlCache = nil
        self.session = URLSession(configuration: config)
    }

    func imageData(for url: URL) async -> Data? {
        let key = url.absoluteString as NSString
        if let cached = memoryCache.object(forKey: key) {
            return cached as Data
        }

        let diskURL = diskPath(for: url)
        if let data = try? Data(contentsOf: diskURL), !data.isEmpty {
            memoryCache.setObject(data as NSData, forKey: key)
            return data
        }

        if let existing = inFlight[url] {
            return await existing.value
        }

        let task = Task<Data?, Never> { [session] in
            var request = URLRequest(url: url)
            request.setValue(
                "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
                forHTTPHeaderField: "User-Agent"
            )
            guard let (data, response) = try? await session.data(for: request),
                  let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  !data.isEmpty else {
                return nil
            }
            try? data.write(to: diskURL, options: .atomic)
            return data
        }

        inFlight[url] = task
        let result = await task.value
        inFlight[url] = nil
        if let result {
            memoryCache.setObject(result as NSData, forKey: key)
        }
        return result
    }

    func clear() {
        memoryCache.removeAllObjects()
        try? FileManager.default.removeItem(at: diskDirectory)
        try? FileManager.default.createDirectory(at: diskDirectory, withIntermediateDirectories: true)
    }

    private func diskPath(for url: URL) -> URL {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return diskDirectory.appendingPathComponent(name)
    }
}
