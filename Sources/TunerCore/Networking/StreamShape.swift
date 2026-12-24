import Foundation

/// The structural shape of a stream URL: whether it uses the `/live/` prefix and which
/// file extension it ends with. Used to remember which candidate actually worked.
public struct StreamShape: Codable, Hashable, Sendable {
    public let hasLivePrefix: Bool
    public let fileExtension: String?

    public init(hasLivePrefix: Bool, fileExtension: String?) {
        self.hasLivePrefix = hasLivePrefix
        self.fileExtension = fileExtension
    }

    public var label: String {
        let prefix = hasLivePrefix ? "/live" : "no-/live"
        return "\(prefix) ext=\(fileExtension ?? "none")"
    }
}

public struct RememberedStreamShape: Codable, Hashable, Sendable {
    public var shape: StreamShape
    public var userAgent: String?
    public var hasRememberedUserAgent: Bool
    public var consecutiveFailures: Int

    public init(
        shape: StreamShape,
        userAgent: String?,
        hasRememberedUserAgent: Bool = true,
        consecutiveFailures: Int = 0
    ) {
        self.shape = shape
        self.userAgent = userAgent
        self.hasRememberedUserAgent = hasRememberedUserAgent
        self.consecutiveFailures = consecutiveFailures
    }

    private enum CodingKeys: String, CodingKey {
        case shape
        case userAgent
        case hasRememberedUserAgent
        case consecutiveFailures
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        shape = try container.decode(StreamShape.self, forKey: .shape)
        userAgent = try container.decodeIfPresent(String.self, forKey: .userAgent)
        hasRememberedUserAgent = try container.decodeIfPresent(Bool.self, forKey: .hasRememberedUserAgent) ?? true
        consecutiveFailures = try container.decodeIfPresent(Int.self, forKey: .consecutiveFailures) ?? 0
    }
}

public struct AccountStreamShapeMemory: Codable, Hashable, Sendable {
    public var live: RememberedStreamShape?
    public var vod: RememberedStreamShape?

    public init(live: RememberedStreamShape? = nil, vod: RememberedStreamShape? = nil) {
        self.live = live
        self.vod = vod
    }
}

public enum StreamShapeClassifier {
    /// Classifies a candidate URL by its path shape. Non-HTTP(S) URLs return nil.
    public static func classify(_ url: URL) -> StreamShape? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }
        let segments = url.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let hasLivePrefix = segments.first?.lowercased() == "live"
        let last = segments.last ?? ""
        let ext = (last as NSString).pathExtension.lowercased()
        return StreamShape(hasLivePrefix: hasLivePrefix, fileExtension: ext.isEmpty ? nil : ext)
    }

    /// Stable reorder: candidates matching the remembered shape come first, the rest stay
    /// in their original order. Never adds, removes, or rewrites candidates.
    public static func orderedCandidates(_ candidates: [URL], preferredShape: StreamShape?) -> [URL] {
        guard let preferredShape else { return candidates }
        var matching: [URL] = []
        var rest: [URL] = []
        for candidate in candidates {
            if classify(candidate) == preferredShape {
                matching.append(candidate)
            } else {
                rest.append(candidate)
            }
        }
        return matching + rest
    }

    /// Stable reorder of User-Agent candidates so the remembered one (including nil/default)
    /// comes first. An explicit custom User-Agent always keeps its priority.
    public static func orderedUserAgents(
        _ candidates: [String?],
        preferred: String?,
        explicitCustomUserAgent: String? = nil
    ) -> [String?] {
        if let custom = explicitCustomUserAgent?.nilIfBlank, custom != "Tuner/1.0 (macOS)" {
            return candidates
        }
        guard let index = candidates.firstIndex(where: { $0 == preferred }) else { return candidates }
        var reordered = candidates
        let chosen = reordered.remove(at: index)
        reordered.insert(chosen, at: 0)
        return reordered
    }
}
