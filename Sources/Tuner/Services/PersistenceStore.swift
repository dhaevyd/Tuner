import Foundation
import TunerCore

enum PlaybackBackend: String, Codable, CaseIterable, Identifiable, Sendable {
    case vlc
    case avPlayer

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .vlc: return "VLCKit (Recommended — TS, MKV, HLS, AC-3)"
        case .avPlayer: return "AVPlayer (Native Apple — HLS / MP4)"
        }
    }

    var shortName: String {
        switch self {
        case .vlc: return "VLCKit"
        case .avPlayer: return "AVPlayer"
        }
    }
}

struct AppSettings: Codable, Sendable, Equatable {
    var playbackBackend: PlaybackBackend = .vlc
    var defaultStreamFormat: XtreamStreamFormat = .m3u8
    /// Empty string lets the engine use standard player defaults (avoids 403 blocks on strict panels/WAFs).
    var defaultUserAgent: String = ""
    var preferredExternalPlayer: ExternalPlayer = .auto
    var autoRefreshEPGHours: Int = 12
    var autoFallbackToExternalPlayer: Bool = false
    var showChannelNumbers: Bool = true

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        playbackBackend = (try? c.decode(PlaybackBackend.self, forKey: .playbackBackend)) ?? .vlc
        defaultStreamFormat = (try? c.decode(XtreamStreamFormat.self, forKey: .defaultStreamFormat)) ?? .m3u8
        defaultUserAgent = (try? c.decode(String.self, forKey: .defaultUserAgent)) ?? ""
        preferredExternalPlayer = (try? c.decode(ExternalPlayer.self, forKey: .preferredExternalPlayer)) ?? .auto
        autoRefreshEPGHours = (try? c.decode(Int.self, forKey: .autoRefreshEPGHours)) ?? 12
        autoFallbackToExternalPlayer = (try? c.decode(Bool.self, forKey: .autoFallbackToExternalPlayer)) ?? false
        showChannelNumbers = (try? c.decode(Bool.self, forKey: .showChannelNumbers)) ?? true
    }
}

struct CachedCatalog: Codable, Sendable {
    var liveCategories: [CategoryItem]
    var liveChannels: [LiveChannel]
    var movieCategories: [CategoryItem]
    var movies: [VODMovie]
    var seriesCategories: [CategoryItem]
    var series: [VODSeries]
    var savedAt: Date
}

final class PersistenceStore {
    private let fileManager = FileManager.default
    private let baseDirectory: URL
    private let catalogDirectory: URL

    private let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        return enc
    }()

    private let decoder: JSONDecoder = {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }()

    init() {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        self.baseDirectory = appSupport.appendingPathComponent("Tuner", isDirectory: true)
        self.catalogDirectory = baseDirectory.appendingPathComponent("CatalogCache", isDirectory: true)
        try? fileManager.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: catalogDirectory, withIntermediateDirectories: true)
    }

    private var accountsURL: URL { baseDirectory.appendingPathComponent("accounts.json") }
    private var favoritesURL: URL { baseDirectory.appendingPathComponent("favorites.json") }
    private var historyURL: URL { baseDirectory.appendingPathComponent("history.json") }
    private var settingsURL: URL { baseDirectory.appendingPathComponent("settings.json") }

    private func catalogURL(for accountID: UUID) -> URL {
        catalogDirectory.appendingPathComponent("\(accountID.uuidString).json")
    }

    func loadAccounts() -> [XtreamAccount] {
        read([XtreamAccount].self, from: accountsURL) ?? []
    }

    func saveAccounts(_ accounts: [XtreamAccount]) {
        write(accounts, to: accountsURL)
    }

    func loadFavoriteIDs() -> Set<String> {
        Set(read([String].self, from: favoritesURL) ?? [])
    }

    func saveFavoriteIDs(_ ids: Set<String>) {
        write(Array(ids).sorted(), to: favoritesURL)
    }

    func loadHistory() -> [WatchHistoryEntry] {
        read([WatchHistoryEntry].self, from: historyURL) ?? []
    }

    func saveHistory(_ history: [WatchHistoryEntry]) {
        write(history, to: historyURL)
    }

    func loadSettings() -> AppSettings {
        var loaded = read(AppSettings.self, from: settingsURL) ?? AppSettings()
        if loaded.defaultUserAgent == "Tuner/1.0 (macOS)" {
            loaded.defaultUserAgent = ""
            saveSettings(loaded)
        }
        return loaded
    }

    func saveSettings(_ settings: AppSettings) {
        write(settings, to: settingsURL)
    }

    func loadCatalog(for accountID: UUID) -> CachedCatalog? {
        read(CachedCatalog.self, from: catalogURL(for: accountID))
    }

    func saveCatalog(_ catalog: CachedCatalog, for accountID: UUID) {
        write(catalog, to: catalogURL(for: accountID))
    }

    func deleteCatalog(for accountID: UUID) {
        try? fileManager.removeItem(at: catalogURL(for: accountID))
    }

    func clearAllCaches() {
        try? fileManager.removeItem(at: catalogDirectory)
        try? fileManager.createDirectory(at: catalogDirectory, withIntermediateDirectories: true)
    }

    private func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(type, from: data)
    }

    private func write<T: Encodable>(_ value: T, to url: URL) {
        guard let data = try? encoder.encode(value) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
