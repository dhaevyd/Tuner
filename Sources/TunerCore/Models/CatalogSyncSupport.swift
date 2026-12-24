import Foundation

/// Stages reported while loading an Xtream account's catalog and EPG.
public enum CatalogStage: String, CaseIterable, Identifiable, Sendable {
    case account
    case channels
    case movies
    case series
    case guide

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .account: return "Account"
        case .channels: return "Channels"
        case .movies: return "Movies"
        case .series: return "Series"
        case .guide: return "Guide"
        }
    }
}

/// Per-stage progress shown in the launch/sync loading view.
public enum CatalogStageState: Equatable, Sendable {
    case pending
    case loading
    case done(Int)
    case failed(String)
}

/// Freshness policy for the cached catalog so launch can refresh stale data automatically.
public enum CatalogFreshness {
    public static let defaultMaxAge: TimeInterval = 12 * 60 * 60

    public static func needsAutomaticSync(
        savedAt: Date?,
        now: Date = Date(),
        maxAge: TimeInterval = defaultMaxAge
    ) -> Bool {
        guard let savedAt else { return true }
        return now.timeIntervalSince(savedAt) >= maxAge
    }
}

/// Quantizes requested image pixel sizes into cache buckets so small icons do not
/// allocate poster-sized bitmaps and identical display sizes share decoded images.
public enum ImageCacheBucket {
    public static let step = 64
    public static let minimumPixels = 64
    public static let maximumPixels = 2048
    public static let fallbackPixels = 256

    public static func quantize(maxPixelSize: Double) -> Int {
        guard maxPixelSize.isFinite, maxPixelSize > 0 else { return fallbackPixels }
        let clamped = min(Double(maximumPixels), max(Double(minimumPixels), maxPixelSize))
        let steps = (clamped / Double(step)).rounded(.up)
        return Int(steps) * step
    }
}
