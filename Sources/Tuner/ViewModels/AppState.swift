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
    case playlists
    case downloads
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
        case .playlists: return "Playlists"
        case .downloads: return "Downloads"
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
        case .playlists: return "list.bullet.rectangle"
        case .downloads: return "arrow.down.circle.fill"
        case .recents: return "clock.fill"
        case .accounts: return "server.rack"
        case .settings: return "gearshape"
        }
    }
}

enum PlayerSurface: Int, Comparable, Sendable {
    case inline = 0
    case fullscreen = 1
    case miniPlayer = 2

    static func < (lhs: PlayerSurface, rhs: PlayerSurface) -> Bool {
        lhs.rawValue < rhs.rawValue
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
    var selectedSection: NavigationSection = .liveTV {
        didSet {
            guard selectedSection != oldValue else { return }
            handleSectionChanged(from: oldValue, to: selectedSection)
        }
    }
    var selectedLiveCategoryID: String? = nil
    var selectedMovieCategoryID: String? = nil
    var selectedSeriesCategoryID: String? = nil
    /// Single source of truth for where the loaded item is drawn.
    private(set) var playerPresentation: PlayerPresentation = .none
    /// Series context used for playback (next/previous episode, auto-play, drawer).
    /// Only changed when an episode actually starts.
    var playingSeries: VODSeries?
    var playingSeriesDetails: VODSeriesDetails?
    var lastActiveEpisodeID: String?
    var dismissedUpNextEpisodeID: String?
    var isRecordingStopConfirmationPresented = false
    var searchQuery: String = ""
    var vodSortOrder: VODSortOrder = .recentlyAdded
    var isAddAccountSheetPresented = false
    var isNewPlaylistSheetPresented = false
    var pendingPlaylistItem: PlayableItem?
    var selectedPlaylistID: UUID?
    /// True while any text view (search field, text field editor) is first responder.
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
    var playlists: [UserPlaylist] = []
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
    let fullscreenController = FullscreenPlayerWindowController()
    let downloadManager = DownloadManager()
    private let store = PersistenceStore()
    private let xtreamClient = XtreamClient()
    private var epgSyncTask: Task<Void, Never>?
    @ObservationIgnored private var isStartingPlayback = false
    @ObservationIgnored private var pendingRecordingAction: (() -> Void)?
    @ObservationIgnored private var pendingChannelStepTask: Task<Void, Never>?
    @ObservationIgnored private var settingsSaveTask: Task<Void, Never>?
    @ObservationIgnored private var windowUpdateObserver: NSObjectProtocol?
    @ObservationIgnored private var textEditingObservers: [NSObjectProtocol] = []

    init() {
        self.settings = store.loadSettings()
        self.accounts = store.loadAccounts()
        self.favoriteIDs = store.loadFavoriteIDs()
        self.playlists = store.loadPlaylists()
        self.selectedPlaylistID = playlists.first?.id
        self.history = store.loadHistory()
        self.activeAccountID = accounts.first(where: { $0.isEnabled })?.id ?? accounts.first?.id

        playerEngine.preferredBackend = settings.playbackBackend
        playerEngine.bufferProfile = settings.bufferProfile
        playerEngine.preferredLanguage = settings.preferredLanguage
        playerEngine.volume = settings.volume
        playerEngine.isMuted = settings.isMuted
        playerEngine.aspectRatio = settings.aspectRatio
        playerEngine.onPreferencesChanged = { [weak self] in
            self?.handlePlayerPreferencesChanged()
        }
        playerEngine.onProgressUpdate = { [weak self] item, position, duration in
            self?.recordProgress(for: item, position: position, duration: duration)
        }
        playerEngine.onPlaybackEnded = { [weak self] item in
            self?.handlePlaybackEnded(for: item)
        }
        playerEngine.onRecordingSaved = { [weak self] url, title, channelName, duration in
            guard let self else { return }
            self.downloadManager.registerRecording(
                fileURL: url,
                title: title,
                channelName: channelName,
                durationSeconds: duration
            )
            self.bannerMessage = "Saved recording \"\(title)\" to Downloads & Recordings."
        }

        playerEngine.mediaSession.onPlay = { [weak self] in
            self?.resumePlayback()
        }
        playerEngine.mediaSession.onPause = { [weak self] in
            self?.pausePlayback()
        }
        playerEngine.mediaSession.onTogglePlayPause = { [weak self] in
            self?.togglePlayback()
        }
        playerEngine.mediaSession.onNext = { [weak self] in
            guard let self else { return }
            if self.playerEngine.currentItem?.isLive == true {
                self.stepLiveChannel(by: 1)
            } else if let next = self.nextEpisodeForCurrentPlayback() {
                self.playNextEpisode(next)
            }
        }
        playerEngine.mediaSession.onPrevious = { [weak self] in
            guard let self else { return }
            if self.playerEngine.currentItem?.isLive == true {
                self.stepLiveChannel(by: -1)
            } else if let prev = self.previousEpisodeForCurrentPlayback() {
                self.playNextEpisode(prev)
            }
        }
        playerEngine.mediaSession.onSeek = { [weak self] seconds in
            self?.playerEngine.seek(to: seconds)
        }

        miniPlayerController.onUserCloseRequest = { [weak self] in
            self?.handleMiniPlayerUserCloseRequest() ?? true
        }
        miniPlayerController.onUserClose = { [weak self] in
            self?.handleMiniPlayerClosedByUser()
        }
        fullscreenController.onClose = { [weak self] in
            self?.handleFullscreenWindowClosed()
        }

        windowUpdateObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didUpdateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshTextInputFocus()
            }
        }
        for name in [
            NSControl.textDidBeginEditingNotification,
            NSControl.textDidEndEditingNotification,
            NSWindow.didBecomeKeyNotification
        ] {
            let observer = NotificationCenter.default.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshTextInputFocus()
                }
            }
            textEditingObservers.append(observer)
        }

        if let activeID = activeAccountID {
            loadCachedCatalog(for: activeID)
        }
    }

    deinit {
        if let windowUpdateObserver {
            NotificationCenter.default.removeObserver(windowUpdateObserver)
        }
        for observer in textEditingObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func refreshTextInputFocus() {
        let focused = NSApp.keyWindow?.firstResponder is NSTextView
        if isSearchFocused != focused {
            isSearchFocused = focused
        }
    }

    private func handlePlayerPreferencesChanged() {
        if settings.volume != playerEngine.volume {
            settings.volume = playerEngine.volume
        }
        if settings.isMuted != playerEngine.isMuted {
            settings.isMuted = playerEngine.isMuted
        }
        if settings.aspectRatio != playerEngine.aspectRatio {
            settings.aspectRatio = playerEngine.aspectRatio
        }
        scheduleSettingsSave()
    }

    private func scheduleSettingsSave() {
        settingsSaveTask?.cancel()
        settingsSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard let self, !Task.isCancelled else { return }
            self.store.saveSettings(self.settings)
        }
    }

    func flushPendingSettingsSave() {
        settingsSaveTask?.cancel()
        settingsSaveTask = nil
        store.saveSettings(settings)
    }

    // MARK: - Computed Properties

    var activeAccount: XtreamAccount? {
        guard let activeAccountID else { return accounts.first }
        return accounts.first(where: { $0.id == activeAccountID })
    }

    var sortedLiveCategories: [CategoryItem] {
        prioritizingPreferredLanguage(liveCategories) { lang, cat in
            lang.matches(text: cat.name)
        }
    }

    var sortedMovieCategories: [CategoryItem] {
        prioritizingPreferredLanguage(movieCategories) { lang, cat in
            lang.matches(text: cat.name)
        }
    }

    var sortedSeriesCategories: [CategoryItem] {
        prioritizingPreferredLanguage(seriesCategories) { lang, cat in
            lang.matches(text: cat.name)
        }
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
        return prioritizingPreferredLanguage(list) { lang, ch in
            lang.matches(name: ch.name, categoryName: ch.categoryName)
        }
    }

    var favoriteLiveChannels: [LiveChannel] {
        let favs = liveChannels.filter { favoriteIDs.contains($0.id) }
        return prioritizingPreferredLanguage(favs) { lang, ch in
            lang.matches(name: ch.name, categoryName: ch.categoryName)
        }
    }

    var favoriteMovies: [VODMovie] {
        let favs = movies.filter { favoriteIDs.contains($0.id) }
        return prioritizingPreferredLanguage(favs) { lang, movie in
            lang.matches(name: movie.name, categoryName: movie.categoryName)
        }
    }

    var favoriteSeries: [VODSeries] {
        let favs = series.filter { favoriteIDs.contains($0.id) }
        return prioritizingPreferredLanguage(favs) { lang, show in
            lang.matches(name: show.name, categoryName: show.categoryName)
        }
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
        return prioritizingPreferredLanguage(list) { lang, movie in
            lang.matches(name: movie.name, categoryName: movie.categoryName)
        }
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
        return prioritizingPreferredLanguage(list) { lang, show in
            lang.matches(name: show.name, categoryName: show.categoryName)
        }
    }

    private func prioritizingPreferredLanguage<T>(
        _ items: [T],
        matches: (PreferredLanguage, T) -> Bool
    ) -> [T] {
        let lang = settings.preferredLanguage
        guard lang != .none, items.count > 1 else { return items }
        var preferred: [T] = []
        var others: [T] = []
        preferred.reserveCapacity(items.count / 4)
        others.reserveCapacity(items.count)
        for item in items {
            if matches(lang, item) {
                preferred.append(item)
            } else {
                others.append(item)
            }
        }
        return preferred + others
    }

    var activeItemHomeSection: NavigationSection? {
        guard let item = playerEngine.currentItem else { return nil }
        switch item.kind {
        case .live, .catchup: return .liveTV
        case .movie: return .movies
        case .series: return .series
        }
    }

    var isShowingMoviePlayer: Bool {
        guard playerPresentation == .inline,
              playerEngine.currentItem?.kind == .movie else { return false }
        return selectedSection == .movies
    }

    var isShowingSeriesPlayer: Bool {
        guard playerPresentation == .inline,
              playerEngine.currentItem?.kind == .series else { return false }
        return selectedSection == .series
    }

    var isMiniPlayerPresented: Bool {
        playerPresentation == .miniPlayer
    }

    var isPlayerFullscreen: Bool {
        playerPresentation == .fullscreen
    }

    var isPlaybackActive: Bool {
        playerEngine.currentItem != nil && playerEngine.status.isActivePlayback
    }

    var activePlayerSurface: PlayerSurface? {
        guard playerEngine.currentItem != nil else { return nil }
        switch playerPresentation {
        case .none: return nil
        case .inline: return .inline
        case .miniPlayer: return .miniPlayer
        case .fullscreen: return .fullscreen
        }
    }

    private func homeSection(for item: PlayableItem) -> NavigationSection {
        switch item.kind {
        case .live, .catchup: return .liveTV
        case .movie: return .movies
        case .series: return .series
        }
    }

    private func handleSectionChanged(from oldSection: NavigationSection, to newSection: NavigationSection) {
        guard !isStartingPlayback else { return }
        guard playerEngine.currentItem != nil, let homeSection = activeItemHomeSection else { return }

        if newSection == homeSection {
            // Returning home: close the mini-player and show the item inline again.
            if playerPresentation == .miniPlayer || miniPlayerController.isVisible {
                miniPlayerController.close()
            }
            if playerPresentation != .fullscreen {
                playerPresentation = .inline
            }
        } else if newSection != oldSection, playerPresentation == .inline {
            // Leaving the home section: only active playback moves to the mini-player.
            if isPlaybackActive {
                presentMiniPlayer()
            } else {
                playerPresentation = .none
            }
        }
    }

    func returnToPlayingSection() {
        guard playerEngine.currentItem != nil, let home = activeItemHomeSection else { return }
        if fullscreenController.isVisible {
            fullscreenController.close()
        }
        if playerPresentation == .miniPlayer || miniPlayerController.isVisible {
            miniPlayerController.close()
        }
        playerPresentation = .inline
        isStartingPlayback = true
        if selectedSection != home {
            selectedSection = home
        }
        isStartingPlayback = false
    }

    /// Hides the inline VOD player so the catalog grid can be browsed while playback continues.
    func showCatalogGrid() {
        guard playerPresentation == .inline else { return }
        guard let item = playerEngine.currentItem else {
            playerPresentation = .none
            return
        }
        switch item.kind {
        case .movie, .series:
            if isPlaybackActive {
                presentMiniPlayer()
            } else {
                playerPresentation = .none
            }
        case .live, .catchup:
            break
        }
    }

    func bestResumableEpisode(for seriesID: String) -> WatchHistoryEntry? {
        history.first { $0.item.kind == .series && $0.item.parentID == seriesID && $0.canResume }
    }

    var continueWatchingMovies: [(movie: VODMovie, entry: WatchHistoryEntry)] {
        let movieByID = Dictionary(uniqueKeysWithValues: movies.map { ($0.id, $0) })
        return history.compactMap { entry in
            guard entry.item.kind == .movie, entry.canResume, let movie = movieByID[entry.item.id] else {
                return nil
            }
            return (movie, entry)
        }
    }

    var continueWatchingEpisodes: [(series: VODSeries?, entry: WatchHistoryEntry)] {
        let seriesByID = Dictionary(uniqueKeysWithValues: series.map { ($0.id, $0) })
        var seenSeries = Set<String>()
        return history.compactMap { entry in
            guard entry.item.kind == .series, entry.canResume else { return nil }
            let key = entry.item.parentID ?? entry.item.id
            guard seenSeries.insert(key).inserted else { return nil }
            let show = entry.item.parentID.flatMap { seriesByID[$0] }
            return (show, entry)
        }
    }

    func nextEpisodeForCurrentPlayback() -> VODEpisode? {
        guard let current = playerEngine.currentItem,
              current.kind == .series,
              let details = playingSeriesDetails,
              let ep = details.allEpisodes.first(where: { $0.id == current.id }) else {
            return nil
        }
        return details.nextEpisode(after: ep)
    }

    func previousEpisodeForCurrentPlayback() -> VODEpisode? {
        guard let current = playerEngine.currentItem,
              current.kind == .series,
              let details = playingSeriesDetails,
              let ep = details.allEpisodes.first(where: { $0.id == current.id }) else {
            return nil
        }
        return details.previousEpisode(before: ep)
    }

    func playNextEpisode(_ episode: VODEpisode) {
        guard let series = playingSeries else { return }
        let item = episode.asPlayableItem(
            seriesName: series.name,
            fallbackPoster: series.coverURL,
            seriesID: series.id
        )
        startPlayback(
            item: item,
            resume: false,
            series: series,
            details: playingSeriesDetails,
            keepFullscreen: isPlayerFullscreen,
            keepCurrentSurface: true
        )
    }

    func playEpisode(
        _ episode: VODEpisode,
        in series: VODSeries,
        details: VODSeriesDetails? = nil,
        resume: Bool = true
    ) {
        let item = episode.asPlayableItem(
            seriesName: series.name,
            fallbackPoster: series.coverURL,
            seriesID: series.id
        )
        startPlayback(item: item, resume: resume, series: series, details: details)
    }

    /// Fills in details for the currently playing series without changing playback context.
    func loadPlayingSeriesDetails(_ details: VODSeriesDetails) {
        guard let playing = playingSeries, playing.id == details.series.id else { return }
        playingSeriesDetails = details
    }

    func dismissUpNext(forEpisodeID id: String) {
        dismissedUpNextEpisodeID = id
    }

    private func handlePlaybackEnded(for item: PlayableItem) {
        guard settings.autoPlayNextEpisode,
              item.kind == .series,
              dismissedUpNextEpisodeID != item.id,
              let next = nextEpisodeForCurrentPlayback() else {
            return
        }
        playNextEpisode(next)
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
        pendingChannelStepTask?.cancel()
        pendingChannelStepTask = nil
        selectedLiveChannelID = channel.id
        let item = channel.asPlayableItem()
        startPlayback(item: item, resume: false)
    }

    /// Whether opening a movie detail sheet may probe the stream for its download size.
    /// Many Xtream accounts allow a single connection; probing would knock out playback.
    func shouldProbeExpectedSize(for accountID: UUID) -> Bool {
        if let account = accounts.first(where: { $0.id == accountID }),
           let info = account.accountInfo,
           info.maxConnections <= 1,
           playerEngine.currentItem != nil,
           playerEngine.status.isActivePlayback {
            return false
        }
        return true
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
        startPlayback(item: item, resume: false)
    }

    func playItem(
        _ item: PlayableItem,
        resume: Bool = true,
        series: VODSeries? = nil,
        details: VODSeriesDetails? = nil
    ) {
        startPlayback(item: item, resume: resume, series: series, details: details)
    }

    /// Internal start path shared by every entry point that starts a new item.
    private func startPlayback(
        item: PlayableItem,
        resume: Bool,
        series: VODSeries? = nil,
        details: VODSeriesDetails? = nil,
        keepFullscreen: Bool = false,
        keepCurrentSurface: Bool = false
    ) {
        if settings.autoFallbackToExternalPlayer && item.isLikelyUnsupportedByAVPlayer {
            openInExternalPlayer(item)
            return
        }
        if playerEngine.isRecording {
            pendingRecordingAction = { [weak self] in
                self?.performStartPlayback(
                    item: item,
                    resume: resume,
                    series: series,
                    details: details,
                    keepFullscreen: keepFullscreen,
                    keepCurrentSurface: keepCurrentSurface
                )
            }
            isRecordingStopConfirmationPresented = true
            return
        }
        performStartPlayback(
            item: item,
            resume: resume,
            series: series,
            details: details,
            keepFullscreen: keepFullscreen,
            keepCurrentSurface: keepCurrentSurface
        )
    }

    private func performStartPlayback(
        item: PlayableItem,
        resume: Bool,
        series: VODSeries? = nil,
        details: VODSeriesDetails? = nil,
        keepFullscreen: Bool = false,
        keepCurrentSurface: Bool = false
    ) {
        let home = homeSection(for: item)
        let stayFullscreen = keepFullscreen && (playerPresentation == .fullscreen || fullscreenController.isVisible)
        // Next/previous/auto-play started from the mini-player stays there instead of pulling
        // the user back to the Series section.
        let stayMiniPlayer = keepCurrentSurface && !stayFullscreen
            && playerPresentation == .miniPlayer && selectedSection != home

        // Close floating surfaces programmatically; playback continues into the new item.
        if !stayMiniPlayer, playerPresentation == .miniPlayer || miniPlayerController.isVisible {
            miniPlayerController.close()
        }
        if playerPresentation == .fullscreen && !stayFullscreen {
            fullscreenController.close()
        }

        if item.kind == .series {
            lastActiveEpisodeID = item.id
            if let series {
                if playingSeries?.id != series.id {
                    playingSeries = series
                    playingSeriesDetails = (details?.series.id == series.id) ? details : nil
                } else if let details, details.series.id == series.id {
                    playingSeriesDetails = details
                }
            } else if let seriesID = item.parentID {
                if playingSeries?.id != seriesID {
                    playingSeries = self.series.first(where: { $0.id == seriesID })
                    playingSeriesDetails = nil
                }
            } else {
                playingSeries = nil
                playingSeriesDetails = nil
            }
        }

        if dismissedUpNextEpisodeID != item.id {
            dismissedUpNextEpisodeID = nil
        }

        // Switch to the new item's home section without reacting to the outgoing item.
        isStartingPlayback = true
        if selectedSection != home && !stayMiniPlayer {
            selectedSection = home
        }
        isStartingPlayback = false

        if item.kind == .live, let channel = item.liveChannel {
            selectedLiveChannelID = channel.id
        }

        let resumePos = resume ? historyEntry(for: item.id).flatMap { $0.canResume ? $0.playbackPosition : nil } : nil
        // Prefer local offline copy if this movie/episode was downloaded.
        let effectiveItem: PlayableItem
        if !item.isLive, let localURL = downloadManager.completedLocalURL(for: item.id) {
            effectiveItem = PlayableItem(
                id: item.id,
                accountID: item.accountID,
                title: item.title,
                subtitle: item.subtitle,
                streamURL: localURL,
                artworkURL: item.artworkURL,
                kind: item.kind,
                userAgent: nil,
                containerExtension: item.containerExtension,
                parentID: item.parentID
            )
        } else {
            effectiveItem = item
        }

        // The user confirmed ending any active recording before reaching here.
        if playerEngine.isRecording {
            playerEngine.stopRecording()
        }

        playerEngine.play(item: effectiveItem, backend: settings.playbackBackend, resumeAt: resumePos)
        miniPlayerController.updateTitle(item.title)
        recordHistory(for: item)

        if stayFullscreen {
            playerPresentation = .fullscreen
            if !fullscreenController.isVisible {
                fullscreenController.show(appState: self, onScreen: mainAppWindow()?.screen)
            }
        } else if stayMiniPlayer {
            presentMiniPlayer()
        } else {
            playerPresentation = .inline
        }

        if item.kind == .live, let channel = item.liveChannel {
            Task { _ = await loadShortEPG(for: channel) }
        }
    }

    func startLiveRecording(limit: RecordingLimit) {
        guard let item = playerEngine.currentItem, item.isLive else { return }
        if playerEngine.activeBackend != .vlc {
            errorMessage = "Live TV recording requires the VLCKit playback engine (Settings → Playback Engine)."
            return
        }
        let channelName = item.liveChannel?.name ?? item.title
        let title: String
        if let ch = item.liveChannel, let now = nowNext(for: ch).now {
            title = "\(channelName) · \(now.title)"
        } else {
            title = channelName
        }
        playerEngine.startRecording(
            toDirectory: downloadManager.recordingsDirectory,
            title: title,
            channelName: channelName,
            limitSeconds: limit.seconds
        )
        bannerMessage = "Recording \(channelName) (\(limit.label))."
    }

    func playLocalRecording(_ recording: RecordingEntry) {
        guard let url = recording.localFileURL else {
            errorMessage = "Recording file not found on disk."
            return
        }
        let item = PlayableItem(
            id: "rec-\(recording.id.uuidString)",
            accountID: activeAccountID ?? UUID(),
            title: recording.title,
            subtitle: "Recorded · \(recording.channelName)",
            streamURL: url,
            artworkURL: nil,
            kind: .movie,
            containerExtension: url.pathExtension
        )
        startPlayback(item: item, resume: true)
    }

    func closeInlineVODPlayer() {
        stopPlayback()
    }

    func stepLiveChannel(by delta: Int) {
        let list = filteredLiveChannels
        guard !list.isEmpty else { return }
        let nextChannel: LiveChannel
        if let currentID = selectedLiveChannelID ?? playerEngine.currentItem?.id,
           let idx = list.firstIndex(where: { $0.id == currentID }) {
            let nextIdx = (idx + delta + list.count) % list.count
            nextChannel = list[nextIdx]
        } else if let first = list.first {
            nextChannel = first
        } else {
            return
        }
        // Update the list highlight immediately; coalesce rapid Up/Down steps.
        selectedLiveChannelID = nextChannel.id
        pendingChannelStepTask?.cancel()
        pendingChannelStepTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard let self, !Task.isCancelled else { return }
            self.pendingChannelStepTask = nil
            guard let channel = self.liveChannels.first(where: { $0.id == nextChannel.id }) ?? self.selectedLiveChannel else { return }
            self.playLiveChannel(channel)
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
        guard playerEngine.currentItem != nil else { return }
        switch playerPresentation {
        case .miniPlayer:
            // Closing the mini-player from elsewhere returns home instead of orphaning audio.
            returnToPlayingSection()
        case .fullscreen:
            exitPlayerFullscreen()
            presentMiniPlayer()
        case .inline, .none:
            presentMiniPlayer()
        }
    }

    func togglePlayerFullscreen() {
        if isPlayerFullscreen {
            exitPlayerFullscreen()
        } else {
            enterPlayerFullscreen()
        }
    }

    func enterPlayerFullscreen() {
        guard playerEngine.currentItem != nil else { return }
        if playerPresentation == .miniPlayer || miniPlayerController.isVisible {
            miniPlayerController.close()
        }
        playerPresentation = .fullscreen
        fullscreenController.show(appState: self, onScreen: mainAppWindow()?.screen)
    }

    func exitPlayerFullscreen() {
        guard playerPresentation == .fullscreen || fullscreenController.isVisible else { return }
        fullscreenController.close()
        restorePresentationAfterFullscreen()
    }

    func handleWindowWillExitFullScreen() {
        if isPlayerFullscreen {
            exitPlayerFullscreen()
        }
    }

    func stopPlayback() {
        if playerEngine.isRecording {
            pendingRecordingAction = { [weak self] in
                self?.stopPlaybackImmediately()
            }
            isRecordingStopConfirmationPresented = true
            return
        }
        stopPlaybackImmediately()
    }

    private func stopPlaybackImmediately() {
        pendingChannelStepTask?.cancel()
        pendingChannelStepTask = nil
        if fullscreenController.isVisible || playerPresentation == .fullscreen {
            fullscreenController.close()
        }
        if miniPlayerController.isVisible || playerPresentation == .miniPlayer {
            miniPlayerController.close()
        }
        playerPresentation = .none
        playerEngine.stop()
    }

    // MARK: - Recording Confirmation

    func confirmRecordingStopAndContinue() {
        let action = pendingRecordingAction
        pendingRecordingAction = nil
        isRecordingStopConfirmationPresented = false
        action?()
    }

    func cancelRecordingStopConfirmation() {
        pendingRecordingAction = nil
        isRecordingStopConfirmationPresented = false
    }

    // MARK: - AppState-routed playback controls

    func resumePlayback() {
        guard playerEngine.currentItem != nil else { return }
        presentSurfaceIfNeededBeforeResume()
        playerEngine.play()
    }

    func pausePlayback() {
        playerEngine.pause()
    }

    func togglePlayback() {
        guard playerEngine.currentItem != nil else { return }
        if !playerEngine.isPlaying {
            presentSurfaceIfNeededBeforeResume()
        }
        playerEngine.togglePlayPause()
    }

    private func presentSurfaceIfNeededBeforeResume() {
        guard playerEngine.currentItem != nil, playerPresentation == .none else { return }
        guard let home = activeItemHomeSection else { return }
        if selectedSection == home {
            playerPresentation = .inline
        } else {
            presentMiniPlayer()
        }
    }

    private func presentMiniPlayer() {
        guard let item = playerEngine.currentItem else { return }
        playerPresentation = .miniPlayer
        miniPlayerController.show(appState: self)
        miniPlayerController.updateTitle(item.title)
    }

    private func restorePresentationAfterFullscreen() {
        guard playerEngine.currentItem != nil, let home = activeItemHomeSection else {
            playerPresentation = .none
            return
        }
        if selectedSection == home {
            playerPresentation = .inline
        } else if isPlaybackActive {
            presentMiniPlayer()
        } else {
            playerPresentation = .none
        }
    }

    private func handleMiniPlayerUserCloseRequest() -> Bool {
        guard playerPresentation == .miniPlayer else { return true }
        if playerEngine.isRecording {
            pendingRecordingAction = { [weak self] in
                self?.finishMiniPlayerUserClose()
            }
            isRecordingStopConfirmationPresented = true
            return false
        }
        return true
    }

    private func handleMiniPlayerClosedByUser() {
        guard playerPresentation == .miniPlayer else { return }
        playerPresentation = .none
        playerEngine.stop()
    }

    private func finishMiniPlayerUserClose() {
        if miniPlayerController.isVisible || playerPresentation == .miniPlayer {
            miniPlayerController.close()
        }
        playerPresentation = .none
        playerEngine.stop()
    }

    private func handleFullscreenWindowClosed() {
        guard playerPresentation == .fullscreen else { return }
        restorePresentationAfterFullscreen()
    }

    private func mainAppWindow() -> NSWindow? {
        NSApp.windows.first { !($0 is NSPanel) && $0.canBecomeMain }
    }

    // MARK: - Favorites, Playlists & History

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

    @discardableResult
    func createPlaylist(name: String, initialItem: PlayableItem? = nil) -> UserPlaylist {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var playlist = UserPlaylist(name: trimmed.isEmpty ? "New Playlist" : trimmed)
        if let initialItem {
            playlist.items = [initialItem]
        }
        playlists.append(playlist)
        selectedPlaylistID = playlist.id
        store.savePlaylists(playlists)
        bannerMessage = initialItem != nil
            ? "Created \"\(playlist.name)\" and added \(initialItem!.title)."
            : "Created playlist \"\(playlist.name)\"."
        return playlist
    }

    func renamePlaylist(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[idx].name = trimmed
        playlists[idx].updatedAt = Date()
        store.savePlaylists(playlists)
    }

    func deletePlaylist(_ id: UUID) {
        playlists.removeAll { $0.id == id }
        if selectedPlaylistID == id {
            selectedPlaylistID = playlists.first?.id
        }
        store.savePlaylists(playlists)
    }

    func isItem(_ itemID: String, inPlaylist playlistID: UUID) -> Bool {
        playlists.first(where: { $0.id == playlistID })?.items.contains(where: { $0.id == itemID }) ?? false
    }

    func toggleItem(_ item: PlayableItem, inPlaylist playlistID: UUID) {
        guard let idx = playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        if let existingIdx = playlists[idx].items.firstIndex(where: { $0.id == item.id }) {
            playlists[idx].items.remove(at: existingIdx)
            bannerMessage = "Removed \(item.title) from \"\(playlists[idx].name)\"."
        } else {
            playlists[idx].items.append(item)
            bannerMessage = "Added \(item.title) to \"\(playlists[idx].name)\"."
        }
        playlists[idx].updatedAt = Date()
        store.savePlaylists(playlists)
    }

    func removeItem(id itemID: String, fromPlaylist playlistID: UUID) {
        guard let idx = playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        playlists[idx].items.removeAll { $0.id == itemID }
        playlists[idx].updatedAt = Date()
        store.savePlaylists(playlists)
    }

    func promptNewPlaylist(with item: PlayableItem? = nil) {
        pendingPlaylistItem = item
        isNewPlaylistSheetPresented = true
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
        playerEngine.bufferProfile = settings.bufferProfile
        playerEngine.preferredLanguage = settings.preferredLanguage
        playerEngine.applyPreferredAudioTrackIfNeeded()
        settingsSaveTask?.cancel()
        settingsSaveTask = nil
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
