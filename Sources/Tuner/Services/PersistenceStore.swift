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

enum StreamBufferProfile: String, Codable, CaseIterable, Identifiable, Sendable {
    case lowLatency
    case balanced
    case ultra4K

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .lowLatency: return "Low Latency (1.5s — fast zapping)"
        case .balanced: return "Balanced (3.0s — recommended)"
        case .ultra4K: return "4K / High-Bitrate Stable (5.0s)"
        }
    }

    var vlcLiveCachingMs: Int {
        switch self {
        case .lowLatency: return 1500
        case .balanced: return 3000
        case .ultra4K: return 5000
        }
    }

    var vlcVODCachingMs: Int {
        switch self {
        case .lowLatency: return 2500
        case .balanced: return 4000
        case .ultra4K: return 6000
        }
    }

    var avLiveBufferSeconds: TimeInterval {
        switch self {
        case .lowLatency: return 3
        case .balanced: return 6
        case .ultra4K: return 10
        }
    }
}

enum PreferredLanguage: String, Codable, CaseIterable, Identifiable, Sendable {
    case none
    case english
    case french
    case spanish
    case german
    case italian
    case portuguese
    case arabic
    case turkish
    case dutch
    case polish
    case russian
    case hindi
    case chinese
    case japanese
    case korean
    case greek
    case swedish
    case romanian

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .none: return "None (Default Order)"
        case .english: return "English (EN / UK / US / CA / AU)"
        case .french: return "French (FR / VF / VOSTFR)"
        case .spanish: return "Spanish (ES / LATINO / MX)"
        case .german: return "German (DE / AT / CH)"
        case .italian: return "Italian (IT)"
        case .portuguese: return "Portuguese (PT / BR)"
        case .arabic: return "Arabic (AR)"
        case .turkish: return "Turkish (TR)"
        case .dutch: return "Dutch (NL / BE)"
        case .polish: return "Polish (PL)"
        case .russian: return "Russian (RU)"
        case .hindi: return "Hindi / Indian (HI / IN)"
        case .chinese: return "Chinese (ZH / CN / HK)"
        case .japanese: return "Japanese (JA / JP)"
        case .korean: return "Korean (KO / KR)"
        case .greek: return "Greek (EL / GR)"
        case .swedish: return "Swedish (SV / SE)"
        case .romanian: return "Romanian (RO)"
        }
    }

    /// Unambiguous full words / codes that identify the language anywhere in a title or category.
    private var strongTokens: Set<String> {
        switch self {
        case .none: return []
        case .english: return ["ENG", "ENGLISH", "USA", "GBR", "CAN", "AUS", "IRE", "BRITISH", "AMERICAN"]
        case .french: return ["FRA", "FRE", "FRENCH", "FRANCAIS", "FRANÇAIS", "VOSTFR", "VFF", "QUEBEC", "BELGIQUE", "SUISSE"]
        case .spanish: return ["ESP", "SPA", "SPANISH", "ESPANOL", "ESPAÑOL", "LATINO", "MEX", "MEXICO", "ARG", "COL", "CASTELLANO"]
        case .german: return ["DEU", "GER", "GERMAN", "DEUTSCH"]
        case .italian: return ["ITA", "ITALIAN", "ITALIANO"]
        case .portuguese: return ["POR", "PORTUGUESE", "PORTUGUES", "PORTUGUÊS", "BRA", "BRAZIL", "BRASIL"]
        case .arabic: return ["ARA", "ARABIC", "ARAB", "ARABIA", "EGY", "UAE", "KSA", "MAGHREB"]
        case .turkish: return ["TUR", "TURKISH", "TURK", "TÜRK", "TURKIYE", "TÜRKIYE"]
        case .dutch: return ["NLD", "DUTCH", "NEDERLANDS", "FLEMISH"]
        case .polish: return ["POL", "POLISH", "POLSKA", "POLSKI"]
        case .russian: return ["RUS", "RUSSIAN", "RUSSIA"]
        case .hindi: return ["HIN", "HINDI", "IND", "INDIA", "INDIAN", "BOLLYWOOD", "DESI"]
        case .chinese: return ["CHN", "CHINESE", "MANDARIN", "CANTONESE"]
        case .japanese: return ["JPN", "JAPANESE", "JAPAN"]
        case .korean: return ["KOR", "KOREAN", "KOREA"]
        case .greek: return ["GRE", "GREEK", "GREECE"]
        case .swedish: return ["SWE", "SWEDISH", "SWEDEN"]
        case .romanian: return ["ROU", "ROM", "ROMANIAN", "ROMANIA"]
        }
    }

    /// Short 2-letter IPTV prefix/bracket tags (matched only in tag positions to avoid false positives like "in" or "us").
    private var shortTagTokens: Set<String> {
        switch self {
        case .none: return []
        case .english: return ["EN", "UK", "US", "GB", "CA", "AU", "IE", "NZ"]
        case .french: return ["FR", "VF", "QC"]
        case .spanish: return ["ES", "MX", "CO", "CL", "PE"]
        case .german: return ["DE", "AT", "CH"]
        case .italian: return ["IT"]
        case .portuguese: return ["PT", "BR"]
        case .arabic: return ["AR", "EG", "SA"]
        case .turkish: return ["TR"]
        case .dutch: return ["NL", "BE", "VL"]
        case .polish: return ["PL"]
        case .russian: return ["RU"]
        case .hindi: return ["HI", "IN"]
        case .chinese: return ["ZH", "CN", "HK", "TW"]
        case .japanese: return ["JA", "JP"]
        case .korean: return ["KO", "KR"]
        case .greek: return ["EL", "GR"]
        case .swedish: return ["SV", "SE"]
        case .romanian: return ["RO"]
        }
    }

    private static let leadingQualifiers: Set<String> = [
        "VIP", "4K", "UHD", "FHD", "HD", "SD", "RAW", "HEVC", "H265", "LIVE", "VOD", "PPV", "24", "7", "TOP", "NEW"
    ]

    func matches(text: String) -> Bool {
        guard self != .none else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        // Extract alphanumeric tokens with their index ranges in `trimmed`.
        var tokens: [(raw: Substring, upper: String, start: String.Index, end: String.Index)] = []
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex {
            while idx < trimmed.endIndex && !trimmed[idx].isLetter && !trimmed[idx].isNumber {
                idx = trimmed.index(after: idx)
            }
            guard idx < trimmed.endIndex else { break }
            let start = idx
            while idx < trimmed.endIndex && (trimmed[idx].isLetter || trimmed[idx].isNumber) {
                idx = trimmed.index(after: idx)
            }
            let raw = trimmed[start..<idx]
            tokens.append((raw: raw, upper: raw.uppercased(), start: start, end: idx))
        }
        guard !tokens.isEmpty else { return false }

        // 1. Unambiguous language/country words anywhere as a whole token.
        for token in tokens where strongTokens.contains(token.upper) {
            return true
        }

        // 2. Short 2-letter codes at prefix position (after optional quality/VIP badges like "4K UK | ...").
        var prefixIndex = 0
        while prefixIndex < tokens.count && Self.leadingQualifiers.contains(tokens[prefixIndex].upper) {
            prefixIndex += 1
        }
        if prefixIndex < tokens.count {
            let tok = tokens[prefixIndex]
            if shortTagTokens.contains(tok.upper) && (String(tok.raw) == tok.upper || trimmed.contains("|") || trimmed.contains(":")) {
                return true
            }
        }

        // 3. Short 2-letter codes in explicit tag positions: "[EN]", "(UK)", "| FR |", "ES |", "DE:", "PT - ".
        for tok in tokens where shortTagTokens.contains(tok.upper) {
            let prevChar: Character? = tok.start > trimmed.startIndex ? trimmed[trimmed.index(before: tok.start)] : nil
            let nextChar: Character? = tok.end < trimmed.endIndex ? trimmed[tok.end] : nil

            // Enclosed in brackets or parentheses: [EN], (UK)
            if (prevChar == "[" && nextChar == "]") || (prevChar == "(" && nextChar == ")") {
                return true
            }

            // Look past optional spaces after token for a tag delimiter (|, :, -, /)
            var scan = tok.end
            while scan < trimmed.endIndex && trimmed[scan] == " " {
                scan = trimmed.index(after: scan)
            }
            if scan < trimmed.endIndex {
                let delim = trimmed[scan]
                if delim == "|" || delim == ":" || (delim == "-" && nextChar == " ") {
                    // Require uppercase tag or leading delimiter to avoid false positives in normal sentences.
                    if String(tok.raw) == tok.upper || prevChar == nil || prevChar == "|" || prevChar == "[" || prevChar == "(" {
                        return true
                    }
                }
            }
        }

        return false
    }

    func matches(name: String, categoryName: String? = nil) -> Bool {
        guard self != .none else { return false }
        if let categoryName, matches(text: categoryName) {
            return true
        }
        return matches(text: name)
    }
}

struct AppSettings: Codable, Sendable, Equatable {
    var playbackBackend: PlaybackBackend = .vlc
    var defaultStreamFormat: XtreamStreamFormat = .m3u8
    /// Empty string lets the engine use standard player defaults (avoids 403 blocks on strict panels/WAFs).
    var defaultUserAgent: String = ""
    var preferredExternalPlayer: ExternalPlayer = .auto
    var preferredLanguage: PreferredLanguage = .none
    var bufferProfile: StreamBufferProfile = .balanced
    var autoPlayNextEpisode: Bool = true
    var autoRefreshEPGHours: Int = 12
    var autoFallbackToExternalPlayer: Bool = false
    var showChannelNumbers: Bool = true
    var volume: Float = 1.0
    var isMuted: Bool = false
    var aspectRatio: AspectRatioMode = .fit
    var autoConvertRecordingsToMP4: Bool = false
    var deleteOriginalTSAfterMP4Conversion: Bool = false

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        playbackBackend = (try? c.decode(PlaybackBackend.self, forKey: .playbackBackend)) ?? .vlc
        defaultStreamFormat = (try? c.decode(XtreamStreamFormat.self, forKey: .defaultStreamFormat)) ?? .m3u8
        defaultUserAgent = (try? c.decode(String.self, forKey: .defaultUserAgent)) ?? ""
        preferredExternalPlayer = (try? c.decode(ExternalPlayer.self, forKey: .preferredExternalPlayer)) ?? .auto
        preferredLanguage = (try? c.decode(PreferredLanguage.self, forKey: .preferredLanguage)) ?? .none
        bufferProfile = (try? c.decode(StreamBufferProfile.self, forKey: .bufferProfile)) ?? .balanced
        autoPlayNextEpisode = (try? c.decode(Bool.self, forKey: .autoPlayNextEpisode)) ?? true
        autoRefreshEPGHours = (try? c.decode(Int.self, forKey: .autoRefreshEPGHours)) ?? 12
        autoFallbackToExternalPlayer = (try? c.decode(Bool.self, forKey: .autoFallbackToExternalPlayer)) ?? false
        showChannelNumbers = (try? c.decode(Bool.self, forKey: .showChannelNumbers)) ?? true
        volume = min(1, max(0, (try? c.decode(Float.self, forKey: .volume)) ?? 1.0))
        isMuted = (try? c.decode(Bool.self, forKey: .isMuted)) ?? false
        aspectRatio = (try? c.decode(AspectRatioMode.self, forKey: .aspectRatio)) ?? .fit
        autoConvertRecordingsToMP4 = (try? c.decode(Bool.self, forKey: .autoConvertRecordingsToMP4)) ?? false
        deleteOriginalTSAfterMP4Conversion = (try? c.decode(Bool.self, forKey: .deleteOriginalTSAfterMP4Conversion)) ?? false
    }
}

struct UserPlaylist: Identifiable, Codable, Sendable, Equatable, Hashable {
    var id: UUID = UUID()
    var name: String
    var items: [PlayableItem] = []
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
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
    private let writeQueue = DispatchQueue(label: "com.tuner.persistence.write", qos: .utility)
    private let pendingLock = NSLock()
    private var pendingWrites: [String: () -> Void] = [:]
    private var isWriteWorkerScheduled = false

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
    private var playlistsURL: URL { baseDirectory.appendingPathComponent("playlists.json") }
    private var historyURL: URL { baseDirectory.appendingPathComponent("history.json") }
    private var settingsURL: URL { baseDirectory.appendingPathComponent("settings.json") }
    private var streamShapesURL: URL { baseDirectory.appendingPathComponent("stream_shapes.json") }

    private func catalogURL(for accountID: UUID) -> URL {
        catalogDirectory.appendingPathComponent("\(accountID.uuidString).json")
    }

    func loadAccounts() -> [XtreamAccount] {
        read([XtreamAccount].self, from: accountsURL) ?? []
    }

    func saveAccounts(_ accounts: [XtreamAccount]) {
        enqueueWrite(accounts, to: accountsURL)
    }

    func loadFavoriteIDs() -> Set<String> {
        Set(read([String].self, from: favoritesURL) ?? [])
    }

    func saveFavoriteIDs(_ ids: Set<String>) {
        enqueueWrite(Array(ids).sorted(), to: favoritesURL)
    }

    func loadPlaylists() -> [UserPlaylist] {
        read([UserPlaylist].self, from: playlistsURL) ?? []
    }

    func savePlaylists(_ playlists: [UserPlaylist]) {
        enqueueWrite(playlists, to: playlistsURL)
    }

    func loadHistory() -> [WatchHistoryEntry] {
        read([WatchHistoryEntry].self, from: historyURL) ?? []
    }

    func saveHistory(_ history: [WatchHistoryEntry]) {
        enqueueWrite(history, to: historyURL)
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
        enqueueWrite(settings, to: settingsURL)
    }

    /// Per-account remembered stream shapes (live and VOD separately). Stored in its own file
    /// so older files without this key continue to decode untouched.
    func loadStreamShapes() -> [UUID: AccountStreamShapeMemory] {
        let raw = read([String: AccountStreamShapeMemory].self, from: streamShapesURL) ?? [:]
        var result: [UUID: AccountStreamShapeMemory] = [:]
        for (key, value) in raw {
            if let id = UUID(uuidString: key) { result[id] = value }
        }
        return result
    }

    func saveStreamShapes(_ shapes: [UUID: AccountStreamShapeMemory]) {
        var raw: [String: AccountStreamShapeMemory] = [:]
        for (id, value) in shapes {
            raw[id.uuidString] = value
        }
        enqueueWrite(raw, to: streamShapesURL)
    }

    /// Reads and decodes the catalog off the main thread so launch and account
    /// switches never block the first frame on a multi-megabyte JSON cache.
    func loadCatalogAsync(for accountID: UUID) async -> CachedCatalog? {
        let url = catalogURL(for: accountID)
        return await Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try? decoder.decode(CachedCatalog.self, from: data)
        }.value
    }

    func saveCatalog(_ catalog: CachedCatalog, for accountID: UUID) {
        enqueueWrite(catalog, to: catalogURL(for: accountID))
    }

    func deleteCatalog(for accountID: UUID) {
        let url = catalogURL(for: accountID)
        pendingLock.lock()
        pendingWrites.removeValue(forKey: url.path)
        pendingLock.unlock()
        writeQueue.sync {
            try? self.fileManager.removeItem(at: url)
        }
    }

    func clearAllCaches() {
        let catalogPrefix = catalogDirectory.path
        pendingLock.lock()
        pendingWrites = pendingWrites.filter { !$0.key.hasPrefix(catalogPrefix) }
        pendingLock.unlock()
        writeQueue.sync {
            try? self.fileManager.removeItem(at: self.catalogDirectory)
            try? self.fileManager.createDirectory(at: self.catalogDirectory, withIntermediateDirectories: true)
        }
    }

    /// Blocks until every queued write has been persisted. Use at app termination.
    func flushPendingWrites() {
        writeQueue.sync {
            self.drainPendingWrites()
        }
    }

    private func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(type, from: data)
    }

    private func write<T: Encodable>(_ value: T, to url: URL) {
        guard let data = try? encoder.encode(value) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private func enqueueWrite<T: Encodable>(_ value: T, to url: URL) {
        let key = url.path
        pendingLock.lock()
        pendingWrites[key] = { [weak self] in
            self?.write(value, to: url)
        }
        let shouldSchedule = !isWriteWorkerScheduled
        if shouldSchedule { isWriteWorkerScheduled = true }
        pendingLock.unlock()
        if shouldSchedule {
            writeQueue.async { [weak self] in
                self?.drainPendingWrites()
            }
        }
    }

    private func drainPendingWrites() {
        while true {
            pendingLock.lock()
            if pendingWrites.isEmpty {
                isWriteWorkerScheduled = false
                pendingLock.unlock()
                return
            }
            let batch = pendingWrites
            pendingWrites.removeAll()
            pendingLock.unlock()
            for work in batch.values {
                work()
            }
        }
    }
}
