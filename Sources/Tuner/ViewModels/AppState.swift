import AppKit
import Foundation
import Observation
import TunerCore

enum NavigationSection: Hashable, Identifiable {
    case liveTV
    case tvGuide
    case movies
    case series
    case favorites
    case recents
    case accounts
    case settings

    var id: Self { self }

    var title: String {
        switch self {
        case .liveTV: return "Live TV"
        case .tvGuide: return "TV Guide"
        case .movies: return "Movies"
        case .series: return "Series"
        case .favorites: return "Favorites"
        case .recents: return "Recently Watched"
        case .accounts: return "Accounts"
        case .settings: return "Settings"
        }
    }

    var systemImage: String {
        switch self {
        case .liveTV: return "tv"
        case .tvGuide: return "calendar.day.timeline.left"
        case .movies: return "film"
        case .series: return "rectangle.stack.badge.play"
        case .favorites: return "star.fill"
        case .recents: return "clock.fill"
        case .accounts: return "server.rack"
        case .settings: return "gearshape"
        }
    }
}

enum VODSortOrder: String, CaseIterable, Identifiable {
    case recentlyAdded = "Recent"
    case rating = "Rating"
    case name = "A–Z"

    var id: String { rawValue }
}

@Observable
@MainActor
final class AppState {
    // Navigation & UI
    var selectedSection: NavigationSection = .liveTV
    var selectedLiveCategoryID: String? = nil
    var selectedMovieCategoryID: String? = nil
    var selectedSeriesCategoryID: String? = nil
    var searchQuery: String = ""
    var vodSortOrder: VODSortOrder = .recentlyAdded
    var isAddAccountSheetPresented = false
    var isMiniPlayerPresented = false
    var isSearchFocused = false
    var bannerMessage: String?
    var errorMessage: String?

    // Data
    var accounts: [XtreamAccount] = []
    var activeAccountID: UUID?
    var liveCategories: [CategoryItem] = []
    var liveChannels: [LiveChannel] = []
    var movieCategories: [CategoryItem] = []
    var movies: [VODMovie] = []
    var seriesCategories: [CategoryItem] = []
    var series: [VODSeries] = []
    var epgDatabase: EPGDatabase = .empty
    var shortEPGByChannelID: [String: [EPGProgram]] = [:]
    var favoriteIDs: Set<String> = []
    var history: [WatchHistoryEntry] = []
    var selectedLiveChannelID: String?
    var settings: AppSettings

    // Sync state
    var isSyncing = false
    var isSyncingEPG = false
    var syncStatusText: String = ""

    // Subsystems
    let playerEngine = PlayerEngine()
    let miniPlayerController = MiniPlayerWindowController()
    private let store = PersistenceStore()
    private let xtreamClient = XtreamClient()
    private var epgSyncTask: Task<Void, Never>?

    init() {
        self.settings = store.loadSettings()
        self.accounts = store.loadAccounts()
        self.favoriteIDs = store.loadFavoriteIDs()
        self.history = store.loadHistory()
        self.activeAccountID = accounts.first(where: { $0.isEnabled })?.id ?? accounts.first?.id

        playerEngine.preferredBackend = settings.playbackBackend
        playerEngine.onProgressUpdate = { [weak self] item, position, duration in
            self?.recordProgress(for: item, position: position, duration: duration)
        }

        miniPlayerController.onClose = { [weak self] in
            self?.isMiniPlayerPresented = false
        }

        if let activeID = activeAccountID {
            loadCachedCatalog(for: activeID)
        }
    }

    // MARK: - Computed Properties

    var activeAccount: XtreamAccount? {
        guard let activeAccountID else { return accounts.first }
        return accounts.first(where: { $0.id == activeAccountID })
    }

    var filteredLiveChannels: [LiveChannel] {
        var list = liveChannels
        if let catID = selectedLiveCategoryID {
            list = list.filter { $0.categoryID == catID }
        }
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !query.isEmpty {
            list = list.filter { ch in
                if ch.name.lowercased().contains(query) { return true }
                if ch.categoryName.lowercased().contains(query) { return true }
                if let nowTitle = nowNext(for: ch).now?.title.lowercased(), nowTitle.contains(query) {
                    return true
                }
                return false
            }
        }
        return list
    }

    var favoriteLiveChannels: [LiveChannel] {
        liveChannels.filter { favoriteIDs.contains($0.id) }
    }

    var favoriteMovies: [VODMovie] {
        movies.filter { favoriteIDs.contains($0.id) }
    }

    var filteredMovies: [VODMovie] {
        var list = movies
        if let catID = selectedMovieCategoryID {
            list = list.filter { $0.categoryID == catID }
        }
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !query.isEmpty {
            list = list.filter {
                $0.name.lowercased().contains(query) || $0.categoryName.lowercased().contains(query)
            }
        }
        switch vodSortOrder {
        case .recentlyAdded:
            list.sort { ($0.addedAt ?? .distantPast) > ($1.addedAt ?? .distantPast) }
        case .rating:
            list.sort { ($0.rating ?? 0) > ($1.rating ?? 0) }
        case .name:
            list.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
        return list
    }

    var filteredSeries: [VODSeries] {
        var list = series
        if let catID = selectedSeriesCategoryID {
            list = list.filter { $0.categoryID == catID }
        }
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !query.isEmpty {
            list = list.filter {
                $0.name.lowercased().contains(query) || $0.categoryName.lowercased().contains(query)
            }
        }
        switch vodSortOrder {
        case .recentlyAdded:
            list.sort { ($0.lastModified ?? .distantPast) > ($1.lastModified ?? .distantPast) }
        case .rating:
            list.sort { ($0.rating ?? 0) > ($1.rating ?? 0) }
        case .name:
            list.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
        return list
    }

    var selectedLiveChannel: LiveChannel? {
        guard let selectedLiveChannelID else { return nil }
        return liveChannels.first(where: { $0.id == selectedLiveChannelID })
    }

    // MARK: - Accounts

    func testConnection(
        serverURL: String,
        username: String,
        password: String,
        userAgent: String?
    ) async throws -> XtreamAccountInfo {
        let normalized = XtreamAccount.normalizeServerURLString(serverURL)
        guard let url = URL(string: normalized), url.scheme != nil, url.host != nil else {
            throw XtreamError.invalidBaseURL
        }
        return try await xtreamClient.authenticate(
            baseURL: url,
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            password: password,
            userAgent: userAgent ?? settings.defaultUserAgent
        )
    }

    func addAccount(
        name: String,
        serverURL: String,
        username: String,
        password: String,
        streamFormat: XtreamStreamFormat?,
        userAgent: String?
    ) async throws {
        let info = try await testConnection(
            serverURL: serverURL,
            username: username,
            password: password,
            userAgent: userAgent
        )

        let account = XtreamAccount(
            name: name.nilIfBlank ?? info.username,
            serverURL: serverURL,
            username: username,
            streamFormat: streamFormat,
            userAgent: userAgent,
            accountInfo: info
        )

        try KeychainStore.savePassword(password, accountID: account.id)
        accounts.append(account)
        store.saveAccounts(accounts)

        selectAccount(account.id, autoSync: true)
        selectedSection = .liveTV
    }

    func updateAccount(_ updated: XtreamAccount, newPassword: String?) throws {
        guard let idx = accounts.firstIndex(where: { $0.id == updated.id }) else { return }
        if let newPassword, !newPassword.isEmpty {
            try KeychainStore.savePassword(newPassword, accountID: updated.id)
        }
        accounts[idx] = updated
        store.saveAccounts(accounts)
        if activeAccountID == updated.id {
            Task { await syncActiveAccount(includeEPG: true) }
        }
    }

    func deleteAccount(_ account: XtreamAccount) {
        KeychainStore.deletePassword(accountID: account.id)
        store.deleteCatalog(for: account.id)
        accounts.removeAll { $0.id == account.id }
        store.saveAccounts(accounts)

        if activeAccountID == account.id {
            activeAccountID = accounts.first?.id
            clearActiveCatalog()
            if let nextID = activeAccountID {
                loadCachedCatalog(for: nextID)
            }
        }
    }

    func selectAccount(_ id: UUID, autoSync: Bool = false) {
        guard accounts.contains(where: { $0.id == id }) else { return }
        activeAccountID = id
        selectedLiveCategoryID = nil
        selectedMovieCategoryID = nil
        selectedSeriesCategoryID = nil
        epgDatabase = .empty
        shortEPGByChannelID = [:]
        loadCachedCatalog(for: id)
        if autoSync || liveChannels.isEmpty {
            Task { await syncActiveAccount(includeEPG: true) }
        }
    }

    // MARK: - Sync

    func syncActiveAccount(includeEPG: Bool = true) async {
        guard let account = activeAccount else { return }
        guard let password = KeychainStore.loadPassword(accountID: account.id) else {
            errorMessage = "Missing password in Keychain for \(account.name). Edit the account to re-enter it."
            return
        }

        isSyncing = true
        syncStatusText = "Syncing \(account.name)…"
        errorMessage = nil

        do {
            let snapshot = try await xtreamClient.fetchFullCatalog(
                account: account,
                password: password,
                defaultFormat: settings.defaultStreamFormat,
                defaultUserAgent: settings.defaultUserAgent
            )

            liveCategories = snapshot.liveCategories
            liveChannels = snapshot.liveChannels
            movieCategories = snapshot.movieCategories
            movies = snapshot.movies
            seriesCategories = snapshot.seriesCategories
            series = snapshot.series

            let cached = CachedCatalog(
                liveCategories: snapshot.liveCategories,
                liveChannels: snapshot.liveChannels,
                movieCategories: snapshot.movieCategories,
                movies: snapshot.movies,
                seriesCategories: snapshot.seriesCategories,
                series: snapshot.series,
                savedAt: Date()
            )
            store.saveCatalog(cached, for: account.id)

            if let idx = accounts.firstIndex(where: { $0.id == account.id }) {
                accounts[idx].accountInfo = snapshot.accountInfo
                accounts[idx].lastSyncedAt = Date()
                accounts[idx].liveCount = snapshot.liveChannels.count
                accounts[idx].movieCount = snapshot.movies.count
                accounts[idx].seriesCount = snapshot.series.count
                store.saveAccounts(accounts)
            }

            bannerMessage = "Synced \(snapshot.liveChannels.count) channels, \(snapshot.movies.count) movies, \(snapshot.series.count) series."
            if includeEPG {
                startEPGSync(account: account, password: password)
            }
        } catch {
            errorMessage = error.localizedDescription
        }

        isSyncing = false
        syncStatusText = ""
    }

    func startEPGSync(account: XtreamAccount? = nil, password: String? = nil) {
        guard let acct = account ?? activeAccount,
              let baseURL = acct.baseURL,
              let pwd = password ?? KeychainStore.loadPassword(accountID: acct.id) else {
            return
        }

        epgSyncTask?.cancel()
        isSyncingEPG = true
        let ua = acct.userAgent ?? settings.defaultUserAgent
        epgSyncTask = Task { [weak self] in
            guard let self else { return }
            do {
                let db = try await self.xtreamClient.fetchXMLTV(
                    baseURL: baseURL,
                    username: acct.username,
                    password: pwd,
                    userAgent: ua
                )
                guard !Task.isCancelled else { return }
                self.epgDatabase = db
                self.bannerMessage = "EPG updated (\(db.totalProgramCount) programmes)."
            } catch {
                // XMLTV is optional on some panels; short EPG still works per channel.
            }
            self.isSyncingEPG = false
        }
    }

    func loadShortEPG(for channel: LiveChannel) async -> [EPGProgram] {
        guard let account = accounts.first(where: { $0.id == channel.accountID }),
              let baseURL = account.baseURL,
              let password = KeychainStore.loadPassword(accountID: account.id) else {
            return epgDatabase.programs(for: channel)
        }
        do {
            let programs = try await xtreamClient.fetchShortEPG(
                channel: channel,
                baseURL: baseURL,
                username: account.username,
                password: password,
                limit: 16,
                userAgent: account.userAgent ?? settings.defaultUserAgent
            )
            if !programs.isEmpty {
                shortEPGByChannelID[channel.id] = programs
                return programs
            }
        } catch {
            // Fall back to cached XMLTV
        }
        return epgDatabase.programs(for: channel)
    }

    func loadFullChannelSchedule(for channel: LiveChannel) async -> [EPGProgram] {
        guard let account = accounts.first(where: { $0.id == channel.accountID }),
              let baseURL = account.baseURL,
              let password = KeychainStore.loadPassword(accountID: account.id) else {
            return epgDatabase.programs(for: channel)
        }
        if let programs = try? await xtreamClient.fetchChannelSchedule(
            channel: channel,
            baseURL: baseURL,
            username: account.username,
            password: password,
            userAgent: account.userAgent ?? settings.defaultUserAgent
        ), !programs.isEmpty {
            return programs
        }
        return shortEPGByChannelID[channel.id] ?? epgDatabase.programs(for: channel)
    }

    func nowNext(for channel: LiveChannel, at date: Date = Date()) -> NowNext {
        if let short = shortEPGByChannelID[channel.id], !short.isEmpty {
            var now: EPGProgram?
            var next: EPGProgram?
            for prog in short {
                if prog.isLive(at: date) {
                    now = prog
                } else if prog.start > date {
                    next = prog
                    break
                }
            }
            if now != nil || next != nil {
                return NowNext(now: now, next: next)
            }
        }
        return epgDatabase.nowNext(for: channel, at: date)
    }

    // MARK: - VOD Details

    func fetchMovieDetails(for movie: VODMovie) async throws -> VODMovieDetails {
        guard let account = accounts.first(where: { $0.id == movie.accountID }),
              let baseURL = account.baseURL,
              let password = KeychainStore.loadPassword(accountID: account.id) else {
            return VODMovieDetails(movie: movie)
        }
        return try await xtreamClient.fetchVODDetails(
            movie: movie,
            baseURL: baseURL,
            username: account.username,
            password: password,
            userAgent: account.userAgent ?? settings.defaultUserAgent
        )
    }

    func fetchSeriesDetails(for series: VODSeries) async throws -> VODSeriesDetails {
        guard let account = accounts.first(where: { $0.id == series.accountID }),
              let baseURL = account.baseURL,
              let password = KeychainStore.loadPassword(accountID: account.id) else {
            throw XtreamError.authenticationFailed("Missing credentials for \(series.name).")
        }
        return try await xtreamClient.fetchSeriesDetails(
            series: series,
            baseURL: baseURL,
            username: account.username,
            password: password,
            userAgent: account.userAgent ?? settings.defaultUserAgent
        )
    }

    // MARK: - Playback

    func playLiveChannel(_ channel: LiveChannel) {
        selectedLiveChannelID = channel.id
        let item = channel.asPlayableItem()
        if settings.autoFallbackToExternalPlayer && item.isLikelyUnsupportedByAVPlayer {
            openInExternalPlayer(item)
            return
        }
        playerEngine.play(item: item, backend: settings.playbackBackend)
        recordHistory(for: item)
        Task { _ = await loadShortEPG(for: channel) }
    }

    func playCatchup(channel: LiveChannel, program: EPGProgram) {
        guard let account = accounts.first(where: { $0.id == channel.accountID }),
              let baseURL = account.baseURL,
              let password = KeychainStore.loadPassword(accountID: account.id) else {
            errorMessage = "Cannot build catch-up URL without valid credentials."
            return
        }
        let format = account.effectiveFormat(defaultFormat: settings.defaultStreamFormat)
        guard let url = XtreamClient.timeshiftURL(
            baseURL: baseURL,
            username: account.username,
            password: password,
            streamID: channel.streamID,
            start: program.start,
            durationMinutes: program.durationMinutes,
            format: format,
            serverTimezoneIdentifier: account.accountInfo?.serverTimezone
        ) else {
            errorMessage = "Failed to build timeshift URL."
            return
        }
        let item = PlayableItem(
            id: "catchup-\(channel.id)-\(Int64(program.start.timeIntervalSince1970))",
            accountID: channel.accountID,
            title: "\(channel.name) · \(program.title)",
            subtitle: "Catch-up Archive",
            streamURL: url,
            artworkURL: channel.logoURL,
            kind: .catchup,
            userAgent: channel.userAgent,
            liveStreamID: channel.streamID,
            liveChannel: channel
        )
        selectedSection = .liveTV
        playerEngine.play(item: item, backend: settings.playbackBackend)
        recordHistory(for: item)
    }

    func playItem(_ item: PlayableItem, resume: Bool = true) {
        if settings.autoFallbackToExternalPlayer && item.isLikelyUnsupportedByAVPlayer {
            openInExternalPlayer(item)
            return
        }
        let resumePos = resume ? historyEntry(for: item.id).flatMap { $0.canResume ? $0.playbackPosition : nil } : nil
        playerEngine.play(item: item, backend: settings.playbackBackend, resumeAt: resumePos)
        recordHistory(for: item)
    }

    func stepLiveChannel(by delta: Int) {
        let list = filteredLiveChannels
        guard !list.isEmpty else { return }
        if let currentID = selectedLiveChannelID ?? playerEngine.currentItem?.id,
           let idx = list.firstIndex(where: { $0.id == currentID }) {
            let nextIdx = (idx + delta + list.count) % list.count
            playLiveChannel(list[nextIdx])
        } else if let first = list.first {
            playLiveChannel(first)
        }
    }

    func openInExternalPlayer(_ item: PlayableItem) {
        let cleanURL = Self.strippingDefaultPort(item.streamURL)
        let cleanUA = item.userAgent == "Tuner/1.0 (macOS)" ? nil : item.userAgent
        let sanitized = PlayableItem(
            id: item.id,
            accountID: item.accountID,
            title: item.title,
            subtitle: item.subtitle,
            streamURL: cleanURL,
            artworkURL: item.artworkURL,
            kind: item.kind,
            userAgent: cleanUA,
            containerExtension: item.containerExtension,
            liveStreamID: item.liveStreamID,
            liveChannel: item.liveChannel
        )
        switch ExternalPlayerLauncher.open(item: sanitized, preferred: settings.preferredExternalPlayer) {
        case .success(let player):
            bannerMessage = "Opened in \(player.displayName)."
        case .failure(let error):
            errorMessage = error.localizedDescription
        }
    }

    private static func strippingDefaultPort(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        let scheme = components.scheme?.lowercased()
        if (scheme == "http" && components.port == 80) || (scheme == "https" && components.port == 443) {
            components.port = nil
            return components.url ?? url
        }
        return url
    }

    func openAsMPEGTSInExternalPlayer(_ item: PlayableItem) {
        let raw = item.streamURL.absoluteString
        let tsString: String
        if raw.lowercased().hasSuffix(".m3u8") {
            tsString = String(raw.dropLast(5)) + ".ts"
        } else {
            tsString = raw.replacingOccurrences(of: ".m3u8?", with: ".ts?")
        }
        guard let tsURL = URL(string: tsString) else {
            openInExternalPlayer(item)
            return
        }
        let tsItem = PlayableItem(
            id: item.id,
            accountID: item.accountID,
            title: item.title,
            subtitle: item.subtitle,
            streamURL: tsURL,
            artworkURL: item.artworkURL,
            kind: item.kind,
            userAgent: "VLC/3.0.21 LibVLC/3.0.21",
            containerExtension: "ts",
            liveStreamID: item.liveStreamID,
            liveChannel: item.liveChannel
        )
        openInExternalPlayer(tsItem)
    }

    func toggleMiniPlayer() {
        if isMiniPlayerPresented {
            miniPlayerController.close()
            isMiniPlayerPresented = false
        } else {
            miniPlayerController.show(appState: self)
            isMiniPlayerPresented = true
        }
    }

    // MARK: - Favorites & History

    func isFavorite(_ id: String) -> Bool {
        favoriteIDs.contains(id)
    }

    func toggleFavorite(_ id: String) {
        if favoriteIDs.contains(id) {
            favoriteIDs.remove(id)
        } else {
            favoriteIDs.insert(id)
        }
        store.saveFavoriteIDs(favoriteIDs)
    }

    func historyEntry(for itemID: String) -> WatchHistoryEntry? {
        history.first(where: { $0.id == itemID })
    }

    func clearHistory() {
        history = []
        store.saveHistory(history)
    }

    func updateSettings(_ mutate: (inout AppSettings) -> Void) {
        mutate(&settings)
        playerEngine.preferredBackend = settings.playbackBackend
        store.saveSettings(settings)
    }

    func clearCaches() async {
        store.clearAllCaches()
        await LogoCache.shared.clear()
        bannerMessage = "Image and catalog caches cleared."
    }

    // MARK: - Private

    private func recordHistory(for item: PlayableItem) {
        if let idx = history.firstIndex(where: { $0.id == item.id }) {
            var entry = history.remove(at: idx)
            entry.watchedAt = Date()
            history.insert(entry, at: 0)
        } else {
            history.insert(WatchHistoryEntry(item: item), at: 0)
        }
        if history.count > 120 {
            history = Array(history.prefix(120))
        }
        store.saveHistory(history)
    }

    private func recordProgress(for item: PlayableItem, position: TimeInterval, duration: TimeInterval) {
        guard !item.isLive else { return }
        if let idx = history.firstIndex(where: { $0.id == item.id }) {
            history[idx].playbackPosition = position
            history[idx].duration = duration
            history[idx].watchedAt = Date()
        } else {
            history.insert(
                WatchHistoryEntry(item: item, watchedAt: Date(), playbackPosition: position, duration: duration),
                at: 0
            )
        }
        store.saveHistory(history)
    }

    private func loadCachedCatalog(for accountID: UUID) {
        guard let cached = store.loadCatalog(for: accountID) else {
            clearActiveCatalog()
            return
        }
        liveCategories = cached.liveCategories
        liveChannels = cached.liveChannels
        movieCategories = cached.movieCategories
        movies = cached.movies
        seriesCategories = cached.seriesCategories
        series = cached.series
    }

    private func clearActiveCatalog() {
        liveCategories = []
        liveChannels = []
        movieCategories = []
        movies = []
        seriesCategories = []
        series = []
    }
}
