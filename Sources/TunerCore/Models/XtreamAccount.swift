import Foundation

public enum ChannelKind: String, Codable, Sendable, CaseIterable {
    case live
    case movie
    case series
    case catchup
}

public enum XtreamStreamFormat: String, Codable, Sendable, CaseIterable, Identifiable {
    case m3u8
    case ts

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .m3u8: return "HLS (.m3u8) — Native AVPlayer"
        case .ts: return "MPEG-TS (.ts) — Best with IINA / VLC / mpv"
        }
    }

    public var shortName: String {
        rawValue.uppercased()
    }
}

public enum ExternalPlayer: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto
    case iina
    case vlc
    case mpv

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "Auto (IINA → VLC → mpv)"
        case .iina: return "IINA"
        case .vlc: return "VLC"
        case .mpv: return "mpv"
        }
    }
}

public struct XtreamAccountInfo: Codable, Hashable, Sendable {
    public let username: String
    public let status: String
    public let expirationDate: Date?
    public let isTrial: Bool
    public let activeConnections: Int
    public let maxConnections: Int
    public let allowedFormats: [String]
    public let serverTimezone: String?
    public let serverURL: String?

    public init(
        username: String,
        status: String,
        expirationDate: Date?,
        isTrial: Bool,
        activeConnections: Int,
        maxConnections: Int,
        allowedFormats: [String],
        serverTimezone: String?,
        serverURL: String? = nil
    ) {
        self.username = username
        self.status = status
        self.expirationDate = expirationDate
        self.isTrial = isTrial
        self.activeConnections = activeConnections
        self.maxConnections = maxConnections
        self.allowedFormats = allowedFormats
        self.serverTimezone = serverTimezone
        self.serverURL = serverURL
    }

    public var isActive: Bool {
        status.lowercased() == "active"
    }

    public var isExpired: Bool {
        if let exp = expirationDate {
            return exp < Date()
        }
        return status.lowercased() == "expired"
    }

    public var daysUntilExpiration: Int? {
        guard let exp = expirationDate else { return nil }
        let seconds = exp.timeIntervalSince(Date())
        return Int(floor(seconds / 86_400))
    }

    public var supportsHLS: Bool {
        allowedFormats.isEmpty || allowedFormats.contains { $0.lowercased() == "m3u8" }
    }
}

public struct XtreamAccount: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var name: String
    public var serverURL: String
    public var username: String
    public var streamFormat: XtreamStreamFormat?
    public var userAgent: String?
    public var isEnabled: Bool
    public var lastSyncedAt: Date?
    public var liveCount: Int
    public var movieCount: Int
    public var seriesCount: Int
    public var accountInfo: XtreamAccountInfo?

    public init(
        id: UUID = UUID(),
        name: String,
        serverURL: String,
        username: String,
        streamFormat: XtreamStreamFormat? = nil,
        userAgent: String? = nil,
        isEnabled: Bool = true,
        lastSyncedAt: Date? = nil,
        liveCount: Int = 0,
        movieCount: Int = 0,
        seriesCount: Int = 0,
        accountInfo: XtreamAccountInfo? = nil
    ) {
        self.id = id
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.serverURL = Self.normalizeServerURLString(serverURL)
        self.username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        self.streamFormat = streamFormat
        self.userAgent = userAgent?.nilIfBlank
        self.isEnabled = isEnabled
        self.lastSyncedAt = lastSyncedAt
        self.liveCount = liveCount
        self.movieCount = movieCount
        self.seriesCount = seriesCount
        self.accountInfo = accountInfo
    }

    public var baseURL: URL? {
        let normalized = Self.normalizeServerURLString(serverURL)
        return URL(string: normalized)
    }

    public func effectiveFormat(defaultFormat: XtreamStreamFormat) -> XtreamStreamFormat {
        streamFormat ?? defaultFormat
    }

    /// Accepts pasted URLs like `https://host:8080/`, `https://host:8080/player_api.php?...`, or bare `host:8080`.
    public static func normalizeServerURLString(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return "" }

        if !value.lowercased().hasPrefix("http://") && !value.lowercased().hasPrefix("https://") {
            value = "http://\(value)"
        }

        if var components = URLComponents(string: value),
           let scheme = components.scheme,
           let host = components.host {
            components.query = nil
            components.fragment = nil
            var path = components.path
            for suffix in ["/player_api.php", "/get.php", "/xmltv.php"] {
                if path.lowercased().hasSuffix(suffix) {
                    path = String(path.dropLast(suffix.count))
                }
            }
            while path.hasSuffix("/") {
                path.removeLast()
            }
            let portPart = components.port.map { ":\($0)" } ?? ""
            return "\(scheme)://\(host)\(portPart)\(path)"
        }

        while value.hasSuffix("/") {
            value.removeLast()
        }
        return value
    }
}

public extension String {
    var nilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var normalizedChannelKey: String {
        let lower = trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let scalars = lower.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        return String(String.UnicodeScalarView(scalars))
    }

    /// Xtream short EPG endpoints frequently return UTF-8 strings encoded in Base64.
    var decodedBase64IfPossible: String {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(" "),
              trimmed.count % 4 == 0,
              let data = Data(base64Encoded: trimmed, options: []),
              !data.isEmpty,
              let decoded = String(data: data, encoding: .utf8),
              !decoded.contains("\u{FFFD}"),
              decoded.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) || $0 == "\n" || $0 == "\r" || $0 == "\t" }) else {
            return trimmed
        }
        return decoded
    }
}
