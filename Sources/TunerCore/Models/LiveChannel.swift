import Foundation

public struct LiveChannel: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let accountID: UUID
    public let streamID: Int
    public let name: String
    public let categoryID: String
    public let categoryName: String
    public let streamURL: URL
    public let logoURL: URL?
    public let epgChannelID: String?
    public let channelNumber: Int?
    public let hasArchive: Bool
    public let archiveDays: Int
    public let userAgent: String?
    public let addedAt: Date?
    public let directSourceURL: URL?
    public let fallbackURLs: [URL]?

    public init(
        id: String,
        accountID: UUID,
        streamID: Int,
        name: String,
        categoryID: String,
        categoryName: String,
        streamURL: URL,
        logoURL: URL? = nil,
        epgChannelID: String? = nil,
        channelNumber: Int? = nil,
        hasArchive: Bool = false,
        archiveDays: Int = 0,
        userAgent: String? = nil,
        addedAt: Date? = nil,
        directSourceURL: URL? = nil,
        fallbackURLs: [URL]? = nil
    ) {
        self.id = id
        self.accountID = accountID
        self.streamID = streamID
        self.name = name
        self.categoryID = categoryID
        self.categoryName = categoryName.nilIfBlank ?? "Live TV"
        self.streamURL = streamURL
        self.logoURL = logoURL
        self.epgChannelID = epgChannelID?.nilIfBlank
        self.channelNumber = channelNumber
        self.hasArchive = hasArchive
        self.archiveDays = max(0, archiveDays)
        self.userAgent = userAgent?.nilIfBlank
        self.addedAt = addedAt
        self.directSourceURL = directSourceURL
        self.fallbackURLs = fallbackURLs
    }

    public var isHLS: Bool {
        let lower = streamURL.absoluteString.lowercased()
        return lower.hasSuffix(".m3u8") || lower.contains(".m3u8?")
    }

    public var initials: String {
        let words = name
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .prefix(2)
        let letters = words.compactMap(\.first).map { String($0).uppercased() }.joined()
        return letters.isEmpty ? "TV" : letters
    }

    public func asPlayableItem() -> PlayableItem {
        PlayableItem(
            id: id,
            accountID: accountID,
            title: name,
            subtitle: categoryName,
            streamURL: directSourceURL ?? streamURL,
            artworkURL: logoURL,
            kind: .live,
            userAgent: userAgent,
            liveStreamID: streamID,
            liveChannel: self,
            fallbackURLs: fallbackURLs
        )
    }
}

/// Unified playable item passed to the playback engine, mini-player, and watch history.
public struct PlayableItem: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let accountID: UUID
    public let title: String
    public let subtitle: String
    public let streamURL: URL
    public let artworkURL: URL?
    public let kind: ChannelKind
    public let userAgent: String?
    public let containerExtension: String?
    public let liveStreamID: Int?
    public let liveChannel: LiveChannel?
    public let fallbackURLs: [URL]?
    /// For episodes: the owning series ID (used for Continue Watching and returning to the series).
    public let parentID: String?

    public init(
        id: String,
        accountID: UUID,
        title: String,
        subtitle: String,
        streamURL: URL,
        artworkURL: URL? = nil,
        kind: ChannelKind,
        userAgent: String? = nil,
        containerExtension: String? = nil,
        liveStreamID: Int? = nil,
        liveChannel: LiveChannel? = nil,
        fallbackURLs: [URL]? = nil,
        parentID: String? = nil
    ) {
        self.id = id
        self.accountID = accountID
        self.title = title
        self.subtitle = subtitle
        self.streamURL = streamURL
        self.artworkURL = artworkURL
        self.kind = kind
        self.userAgent = userAgent?.nilIfBlank
        self.containerExtension = containerExtension?.nilIfBlank
        self.liveStreamID = liveStreamID
        self.liveChannel = liveChannel
        self.fallbackURLs = fallbackURLs
        self.parentID = parentID
    }

    /// Ordered deduplicated list of stream URLs to attempt during playback.
    public var urlCandidates: [URL] {
        var urls: [URL] = [streamURL]
        for candidate in fallbackURLs ?? [] where !urls.contains(candidate) {
            urls.append(candidate)
        }
        return urls
    }

    public var isLive: Bool {
        kind == .live
    }

    /// Live and catch-up content plays in the Live TV section; movies and episodes play in their own section.
    public var playsInLiveSection: Bool {
        kind == .live || kind == .catchup
    }

    public var isLikelyUnsupportedByAVPlayer: Bool {
        let path = streamURL.path.lowercased()
        let unsupported = [".ts", ".mpegts", ".mkv", ".avi", ".wmv", ".flv"]
        return unsupported.contains(where: { path.hasSuffix($0) })
    }

    public var httpHeaders: [String: String] {
        var headers: [String: String] = [:]
        if let ua = userAgent?.nilIfBlank {
            headers["User-Agent"] = ua
        }
        return headers
    }
}
