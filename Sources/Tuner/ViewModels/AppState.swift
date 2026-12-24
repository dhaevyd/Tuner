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

enum PlayerSurface: Equatable, Sendable {
    case inline
    case fullscreen
    case miniPlayer
}

enum VODSortOrder: String, CaseIterable, Identifiable {
    case recentlyAdded = "Recent"
    case rating = "Rating"
    case name = "A–Z"

    var id: String { rawValue }
}

enum CatalogSectionLoadState: Equatable {
    case ready
    case loading
    case failed(String)
    case empty
}

private final class WeakMainWindow {
    weak var window: NSWindow?

    init(_ window: NSWindow) {
        self.window = window
    }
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
    var selectedMovieCategoryID: String? = nil {
        didSet { if selectedMovieCategoryID != oldValue { moviesScrollAnchorID = nil } }
    }
    var selectedSeriesCategoryID: String? = nil {
        didSet { if selectedSeriesCategoryID != oldValue { seriesScrollAnchorID = nil } }
    }
    var selectedMovie: VODMovie?
    var selectedSeries: VODSeries?
    var showFavoritesOnly = false
    /// Single source of truth for where the loaded item is drawn.
    private(set) var playerPresentation: PlayerPresentation = .none {
        didSet {
            guard playerPresentation != oldValue else { return }
            playerEngine.setOwnerSurface(Self.playerSurface(for: playerPresentation))
            isStreamInfoPopoverPresented = false
            releaseTextInputFocus()
        }
    }
    /// Shared with PlayerStageView so the I shortcut can toggle the stream-info popover on the owner surface.
    var isStreamInfoPopoverPresented = false
    /// Series context used for playback (next/previous episode, auto-play, drawer).
    /// Only changed when an episode actually starts.
    var playingSeries: VODSeries?
    var playingSeriesDetails: VODSeriesDetails?
    var lastActiveEpisodeID: String?
    var dismissedUpNextEpisodeID: String?
    var isRecordingStopConfirmationPresented = false

    // Search text is kept per area so typing in one section never filters another.
    var liveSearchQuery: String = "" {
        didSet { scheduleSearchDebounce(for: .live) }
    }
    var moviesSearchQuery: String = "" {
        didSet {
            if moviesSearchQuery != oldValue { moviesScrollAnchorID = nil }
            scheduleSearchDebounce(for: .movies)
        }
    }
    var seriesSearchQuery: String = "" {
        didSet {
            if seriesSearchQuery != oldValue { seriesScrollAnchorID = nil }
            scheduleSearchDebounce(for: .series)
        }
    }
    var otherSearchQuery: String = ""
    private(set) var liveFilterQuery: String = ""
    private(set) var moviesFilterQuery: String = "" {
        didSet { if moviesFilterQuery != oldValue { moviesScrollAnchorID = nil } }
    }
    private(set) var seriesFilterQuery: String = "" {
        didSet { if seriesFilterQuery != oldValue { seriesScrollAnchorID = nil } }
    }
    var moviesSortOrder: VODSortOrder = .recentlyAdded {
        didSet { if moviesSortOrder != oldValue { moviesScrollAnchorID = nil } }
    }
    var seriesSortOrder: VODSortOrder = .recentlyAdded {
        didSet { if seriesSortOrder != oldValue { seriesScrollAnchorID = nil } }
    }
    @ObservationIgnored var moviesScrollAnchorID: String?
    @ObservationIgnored var seriesScrollAnchorID: String?

    var isAddAccountSheetPresented = false
    var isNewPlaylistSheetPresented = false
    var pendingPlaylistItem: PlayableItem?
    var selectedPlaylistID: UUID?
    var bannerMessage: String?
    var errorMessage: String?

    // Data
    var accounts: [XtreamAccount] = []
    var activeAccountID: UUID?
    var liveCategories: [CategoryItem] = [] {
        didSet {
            liveCategoriesRevision += 1
            rebuildLiveCategoryIndex()
        }
    }
    var liveChannels: [LiveChannel] = [] {
        didSet {
            liveChannelsRevision += 1
            rebuildLiveChannelIndex()
        }
    }
    var movieCategories: [CategoryItem] = [] {
        didSet {
            movieCategoriesRevision += 1
            rebuildMovieCategoryIndex()
        }
    }
    var movies: [VODMovie] = [] {
        didSet {
            moviesRevision += 1
            rebuildMovieIndex()
        }
    }
    var seriesCategories: [CategoryItem] = [] {
        didSet {
            seriesCategoriesRevision += 1
            rebuildSeriesCategoryIndex()
        }
    }
    var series: [VODSeries] = [] {
        didSet {
            seriesRevision += 1
            rebuildSeriesIndex()
        }
    }
    var epgDatabase: EPGDatabase = .empty {
        didSet { epgRevision += 1 }
    }
    var shortEPGByChannelID: [String: [EPGProgram]] = [:] {
        didSet { epgRevision += 1 }
    }
    var favoriteIDs: Set<String> = [] {
        didSet { favoriteRevision += 1 }
    }
    var playlists: [UserPlaylist] = []
    var history: [WatchHistoryEntry] = [] {
        didSet {
            historyRevision += 1
            rebuildHistoryIndex()
        }
    }
    var selectedLiveChannelID: String?
    var settings: AppSettings

    // Derived-list invalidation tokens. These are observed so views reading a
    // cached derived list are invalidated when one of its inputs changes, while
    // the cache storage itself stays @ObservationIgnored.
    private(set) var liveCategoriesRevision = 0
    private(set) var liveChannelsRevision = 0
    private(set) var movieCategoriesRevision = 0
    private(set) var moviesRevision = 0
    private(set) var seriesCategoriesRevision = 0
    private(set) var seriesRevision = 0
    private(set) var favoriteRevision = 0
    private(set) var historyRevision = 0
    private(set) var epgRevision = 0

    // Sync state
    var isSyncing = false
    var isSyncingEPG = false
    var isCatalogLoading = false
    var syncStatusText: String = ""
    var syncStageStates: [CatalogStage: CatalogStageState] = CatalogStage.allCases.reduce(into: [:]) {
        $0[$1] = .pending
    }

    // Subsystems
    let playerEngine = PlayerEngine()
    let miniPlayerController = MiniPlayerWindowController()
    let fullscreenController = FullscreenPlayerWindowController()
    let downloadManager = DownloadManager()
    let recordingExportManager: RecordingExportManager
    private let store = PersistenceStore()
    private let xtreamClient = XtreamClient()
    private var epgSyncTask: Task<Void, Never>?
    @ObservationIgnored private var activeSyncTask: Task<Void, Never>?
    @ObservationIgnored private var catalogLoadTask: Task<Void, Never>?
    @ObservationIgnored private var syncGeneration = 0
    @ObservationIgnored private var catalogLoadGeneration = 0
    @ObservationIgnored private var epgSyncGeneration = 0
    @ObservationIgnored private var isStartingPlayback = false
    @ObservationIgnored private var pendingRecordingAction: (() -> Void)?
    @ObservationIgnored private var pendingChannelStepTask: Task<Void, Never>?
    @ObservationIgnored private var settingsSaveTask: Task<Void, Never>?
    @ObservationIgnored private var playingSeriesDetailsTask: Task<Void, Never>?
    @ObservationIgnored private var keyboardController: PlaybackKeyboardController?
    @ObservationIgnored private weak var mainWindowReference: NSWindow?
    @ObservationIgnored private var mainWindows: [WeakMainWindow] = []
    @ObservationIgnored private var previousLiveChannelID: String?
    @ObservationIgnored private var streamShapeMemory: [UUID: AccountStreamShapeMemory] = [:]
    @ObservationIgnored private var lastConnectionStatusCheck: [UUID: Date] = [:]
    @ObservationIgnored private var catalogCachedSavedAt: [UUID: Date] = [:]
    @ObservationIgnored private var liveSearchDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var moviesSearchDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var seriesSearchDebounceTask: Task<Void, Never>?

    // Indexes rebuilt when catalogs or history change.
    @ObservationIgnored private var liveCategoriesByID: [String: CategoryItem] = [:]
    @ObservationIgnored private var movieCategoriesByID: [String: CategoryItem] = [:]
    @ObservationIgnored private var seriesCategoriesByID: [String: CategoryItem] = [:]
    @ObservationIgnored private var liveChannelsByID: [String: LiveChannel] = [:]
    @ObservationIgnored private var liveChannelCountsByCategoryID: [String: Int] = [:]
    @ObservationIgnored private var liveChannelSearchKeys: [String: String] = [:]
    @ObservationIgnored private var moviesByID: [String: VODMovie] = [:]
    @ObservationIgnored private var movieCountsByCategoryID: [String: Int] = [:]
    @ObservationIgnored private var movieSearchKeys: [String: String] = [:]
    @ObservationIgnored private var seriesByID: [String: VODSeries] = [:]
    @ObservationIgnored private var seriesCountsByCategoryID: [String: Int] = [:]
    @ObservationIgnored private var seriesSearchKeys: [String: String] = [:]
    @ObservationIgnored private var historyBoxes: [String: HistoryEntryBox] = [:]
    @ObservationIgnored private var historyIndexedItemIDs: Set<String> = []
    @ObservationIgnored private var seriesResumeBoxes: [String: HistoryEntryBox] = [:]
    @ObservationIgnored private var resumableSeriesIDs: Set<String> = []

    // Derived-list caches (never observed; invalidated by the keys above).
    @ObservationIgnored private var sortedLiveCategoriesCache: (key: CategoryListKey, value: [CategoryItem])?
    @ObservationIgnored private var sortedMovieCategoriesCache: (key: CategoryListKey, value: [CategoryItem])?
    @ObservationIgnored private var sortedSeriesCategoriesCache: (key: CategoryListKey, value: [CategoryItem])?
    @ObservationIgnored private var filteredLiveChannelsCache: (key: LiveFilterKey, value: [LiveChannel])?
    @ObservationIgnored private var displayedLiveChannelsCache: (key: LiveDisplayedKey, value: [LiveChannel])?
    @ObservationIgnored private var favoriteLiveChannelsCache: (key: FavoriteListKey, value: [LiveChannel])?
    @ObservationIgnored private var favoriteMoviesCache: (key: FavoriteListKey, value: [VODMovie])?
    @ObservationIgnored private var favoriteSeriesCache: (key: FavoriteListKey, value: [VODSeries])?
    @ObservationIgnored private var filteredMoviesCache: (key: VODFilterKey, value: [VODMovie])?
    @ObservationIgnored private var filteredSeriesCache: (key: VODFilterKey, value: [VODSeries])?
    @ObservationIgnored private var continueWatchingMoviesCache: (key: ContinueMoviesKey, value: [(movie: VODMovie, entry: WatchHistoryEntry)])?
    @ObservationIgnored private var continueWatchingEpisodesCache: (key: ContinueEpisodesKey, value: [(series: VODSeries?, entry: WatchHistoryEntry)])?

    private let movieDetailCache = DetailFetchCache<VODMovieDetails>()
    private let seriesDetailCache = DetailFetchCache<VODSeriesDetails>()

    init() {
        self.settings = store.loadSettings()
        self.recordingExportManager = RecordingExportManager(downloadManager: downloadManager)
        self.accounts = store.loadAccounts()
        self.favoriteIDs = store.loadFavoriteIDs()
        self.playlists = store.loadPlaylists()
        self.selectedPlaylistID = playlists.first?.id
        self.history = store.loadHistory()
        self.streamShapeMemory = store.loadStreamShapes()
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
            let recording = self.downloadManager.registerRecording(
                fileURL: url,
                title: title,
                channelName: channelName,
                durationSeconds: duration
            )
            self.bannerMessage = "Saved recording \"\(title)\" to Downloads & Recordings."
            if self.settings.autoConvertRecordingsToMP4 {
                self.recordingExportManager.enqueue(
                    recordingID: recording.id,
                    overwriteExisting: false,
                    deleteOriginalOnSuccess: self.settings.deleteOriginalTSAfterMP4Conversion,
                    isAutomatic: true
                )
            }
        }
        recordingExportManager.onEvent = { [weak self] event in
            guard let self else { return }
            switch event {
            case .started(let title):
                self.bannerMessage = "Exporting \"\(title)\" to MP4…"
            case .finished(let title, let result):
                var message = "MP4 export finished: \"\(title)\" (video: \(result.hasVideo ? "yes" : "no"), audio: \(result.hasAudio ? "yes" : "no"))"
                if let note = result.audioNote {
                    message += " — \(note)"
                }
                self.bannerMessage = message
            case .failed(let title, let reason):
                self.errorMessage = "MP4 export failed for \"\(title)\": \(reason)"
            case .cancelled(let title):
                self.bannerMessage = "MP4 export cancelled: \"\(title)\""
            }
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
        downloadManager.isStreamProbeAllowed = { [weak self] accountID in
            self?.shouldProbeExpectedSize(for: accountID) ?? false
        }

        playerEngine.rememberedShapeProvider = { [weak self] accountID, isLive in
            self?.rememberedStreamShape(for: accountID, isLive: isLive)
        }
        playerEngine.onStreamShapeSucceeded = { [weak self] accountID, isLive, shape, userAgent in
            self?.rememberStreamShape(accountID: accountID, isLive: isLive, shape: shape, userAgent: userAgent)
        }
        playerEngine.onRememberedShapeFailed = { [weak self] accountID, isLive, shape in
            self?.recordRememberedShapeFailure(accountID: accountID, isLive: isLive, shape: shape)
        }
        playerEngine.onStreamShapeCleared = { [weak self] accountID, isLive, shape, reason in
            self?.clearRememberedShapeIfMatches(
                accountID: accountID,
                isLive: isLive,
                shape: shape,
                reason: reason
            )
        }
        playerEngine.connectionStatusProvider = { [weak self] accountID in
            guard let self else { return nil }
            return await self.checkConnectionStatus(accountID: accountID)
        }
        recordingExportManager.deleteOriginalPreference = { [weak self] in
            self?.settings.deleteOriginalTSAfterMP4Conversion ?? false
        }
        updateLogSecrets()

        miniPlayerController.onUserCloseRequest = { [weak self] in
            self?.handleMiniPlayerUserCloseRequest() ?? true
        }
        miniPlayerController.onUserClose = { [weak self] in
            self?.handleMiniPlayerClosedByUser()
        }
        fullscreenController.onClose = { [weak self] in
            self?.handleFullscreenWindowClosed()
        }

        keyboardController = PlaybackKeyboardController(appState: self)
        rebuildHistoryIndex()
        if let activeID = activeAccountID {
            startCatalogLoad(for: activeID, forceSync: false)
        }
    }

    deinit {
        // PlaybackKeyboardController removes its local event monitor in deinit.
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

    /// UI state for a catalog section derived from its data and sync stage.
    func catalogSectionState(for stage: CatalogStage) -> CatalogSectionLoadState {
        let hasData: Bool
        switch stage {
        case .channels:
            _ = liveChannelsRevision
            hasData = !liveChannels.isEmpty
        case .movies:
            _ = moviesRevision
            hasData = !movies.isEmpty
        case .series:
            _ = seriesRevision
            hasData = !series.isEmpty
        default:
            hasData = false
        }
        if hasData { return .ready }
        if isCatalogLoading { return .loading }

        switch syncStageStates[stage] ?? .pending {
        case .done:
            return .empty
        case .failed(let message):
            return .failed(message)
        case .loading:
            return .loading
        case .pending:
            return activeAccountID == nil ? .empty : .loading
        }
    }

    var sortedLiveCategories: [CategoryItem] {
        let language = settings.preferredLanguage
        let key = CategoryListKey(revision: liveCategoriesRevision, language: language)
        if let cache = sortedLiveCategoriesCache, cache.key == key { return cache.value }
        let result = prioritizingPreferredLanguage(liveCategories, language: language) { lang, cat in
            lang.matches(text: cat.name)
        }
        sortedLiveCategoriesCache = (key, result)
        return result
    }

    var sortedMovieCategories: [CategoryItem] {
        let language = settings.preferredLanguage
        let key = CategoryListKey(revision: movieCategoriesRevision, language: language)
        if let cache = sortedMovieCategoriesCache, cache.key == key { return cache.value }
        let result = prioritizingPreferredLanguage(movieCategories, language: language) { lang, cat in
            lang.matches(text: cat.name)
        }
        sortedMovieCategoriesCache = (key, result)
        return result
    }

    var sortedSeriesCategories: [CategoryItem] {
        let language = settings.preferredLanguage
        let key = CategoryListKey(revision: seriesCategoriesRevision, language: language)
        if let cache = sortedSeriesCategoriesCache, cache.key == key { return cache.value }
        let result = prioritizingPreferredLanguage(seriesCategories, language: language) { lang, cat in
            lang.matches(text: cat.name)
        }
        sortedSeriesCategoriesCache = (key, result)
        return result
    }

    var filteredLiveChannels: [LiveChannel] {
        let language = settings.preferredLanguage
        let query = liveFilterQuery
        let categoryID = selectedLiveCategoryID
        let key = LiveFilterKey(
            revision: liveChannelsRevision,
            epgRevision: query.isEmpty ? 0 : epgRevision,
            categoryID: categoryID,
            query: query,
            language: language
        )
        if let cache = filteredLiveChannelsCache, cache.key == key { return cache.value }
        let result = computeFilteredLiveChannels(categoryID: categoryID, query: query, language: language)
        filteredLiveChannelsCache = (key, result)
        return result
    }

    /// The channel list the user actually sees (Live TV search/category/favorites filter).
    var displayedLiveChannels: [LiveChannel] {
        let language = settings.preferredLanguage
        let query = liveFilterQuery
        let liveKey = LiveFilterKey(
            revision: liveChannelsRevision,
            epgRevision: query.isEmpty ? 0 : epgRevision,
            categoryID: selectedLiveCategoryID,
            query: query,
            language: language
        )
        let key = LiveDisplayedKey(
            live: liveKey,
            favoritesOnly: showFavoritesOnly,
            favoriteRevision: favoriteRevision
        )
        if let cache = displayedLiveChannelsCache, cache.key == key { return cache.value }
        var result = filteredLiveChannels
        if showFavoritesOnly {
            let favs = favoriteIDs
            result = result.filter { favs.contains($0.id) }
        }
        displayedLiveChannelsCache = (key, result)
        return result
    }

    private func computeFilteredLiveChannels(
        categoryID: String?,
        query: String,
        language: PreferredLanguage
    ) -> [LiveChannel] {
        var list = liveChannels
        if let categoryID {
            list = list.filter { $0.categoryID == categoryID }
        }
        if !query.isEmpty {
            let keys = liveChannelSearchKeys
            list = list.filter { channel in
                if (keys[channel.id] ?? "").contains(query) { return true }
                if let nowTitle = nowNext(for: channel).now?.title.lowercased(), nowTitle.contains(query) {
                    return true
                }
                return false
            }
        }
        return prioritizingPreferredLanguage(list, language: language) { lang, ch in
            lang.matches(name: ch.name, categoryName: ch.categoryName)
        }
    }

    var favoriteLiveChannels: [LiveChannel] {
        let language = settings.preferredLanguage
        let key = FavoriteListKey(revision: liveChannelsRevision, favoriteRevision: favoriteRevision, language: language)
        if let cache = favoriteLiveChannelsCache, cache.key == key { return cache.value }
        let favs = favoriteIDs
        let filtered = liveChannels.filter { favs.contains($0.id) }
        let result = prioritizingPreferredLanguage(filtered, language: language) { lang, ch in
            lang.matches(name: ch.name, categoryName: ch.categoryName)
        }
        favoriteLiveChannelsCache = (key, result)
        return result
    }

    var favoriteMovies: [VODMovie] {
        let language = settings.preferredLanguage
        let key = FavoriteListKey(revision: moviesRevision, favoriteRevision: favoriteRevision, language: language)
        if let cache = favoriteMoviesCache, cache.key == key { return cache.value }
        let favs = favoriteIDs
        let filtered = movies.filter { favs.contains($0.id) }
        let result = prioritizingPreferredLanguage(filtered, language: language) { lang, movie in
            lang.matches(name: movie.name, categoryName: movie.categoryName)
        }
        favoriteMoviesCache = (key, result)
        return result
    }

    var favoriteSeries: [VODSeries] {
        let language = settings.preferredLanguage
        let key = FavoriteListKey(revision: seriesRevision, favoriteRevision: favoriteRevision, language: language)
        if let cache = favoriteSeriesCache, cache.key == key { return cache.value }
        let favs = favoriteIDs
        let filtered = series.filter { favs.contains($0.id) }
        let result = prioritizingPreferredLanguage(filtered, language: language) { lang, show in
            lang.matches(name: show.name, categoryName: show.categoryName)
        }
        favoriteSeriesCache = (key, result)
        return result
    }

    var filteredMovies: [VODMovie] {
        let language = settings.preferredLanguage
        let query = moviesFilterQuery
        let categoryID = selectedMovieCategoryID
        let sort = moviesSortOrder
        let key = VODFilterKey(
            revision: moviesRevision,
            categoryID: categoryID,
            query: query,
            sort: sort,
            language: language
        )
        if let cache = filteredMoviesCache, cache.key == key { return cache.value }
        let result = computeFilteredMovies(categoryID: categoryID, query: query, sort: sort, language: language)
        filteredMoviesCache = (key, result)
        return result
    }

    private func computeFilteredMovies(
        categoryID: String?,
        query: String,
        sort: VODSortOrder,
        language: PreferredLanguage
    ) -> [VODMovie] {
        var list = movies
        if let categoryID {
            list = list.filter { $0.categoryID == categoryID }
        }
        if !query.isEmpty {
            let keys = movieSearchKeys
            list = list.filter { (keys[$0.id] ?? "").contains(query) }
        }
        switch sort {
        case .recentlyAdded:
            list.sort { ($0.addedAt ?? .distantPast) > ($1.addedAt ?? .distantPast) }
        case .rating:
            list.sort { ($0.rating ?? 0) > ($1.rating ?? 0) }
        case .name:
            list.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
        return prioritizingPreferredLanguage(list, language: language) { lang, movie in
            lang.matches(name: movie.name, categoryName: movie.categoryName)
        }
    }

    var filteredSeries: [VODSeries] {
        let language = settings.preferredLanguage
        let query = seriesFilterQuery
        let categoryID = selectedSeriesCategoryID
        let sort = seriesSortOrder
        let key = VODFilterKey(
            revision: seriesRevision,
            categoryID: categoryID,
            query: query,
            sort: sort,
            language: language
        )
        if let cache = filteredSeriesCache, cache.key == key { return cache.value }
        let result = computeFilteredSeries(categoryID: categoryID, query: query, sort: sort, language: language)
        filteredSeriesCache = (key, result)
        return result
    }

    private func computeFilteredSeries(
        categoryID: String?,
        query: String,
        sort: VODSortOrder,
        language: PreferredLanguage
    ) -> [VODSeries] {
        var list = series
        if let categoryID {
            list = list.filter { $0.categoryID == categoryID }
        }
        if !query.isEmpty {
            let keys = seriesSearchKeys
            list = list.filter { (keys[$0.id] ?? "").contains(query) }
        }
        switch sort {
        case .recentlyAdded:
            list.sort { ($0.lastModified ?? .distantPast) > ($1.lastModified ?? .distantPast) }
        case .rating:
            list.sort { ($0.rating ?? 0) > ($1.rating ?? 0) }
        case .name:
            list.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
        return prioritizingPreferredLanguage(list, language: language) { lang, show in
            lang.matches(name: show.name, categoryName: show.categoryName)
        }
    }

    private func prioritizingPreferredLanguage<T>(
        _ items: [T],
        language: PreferredLanguage,
        matches: (PreferredLanguage, T) -> Bool
    ) -> [T] {
        guard language != .none, items.count > 1 else { return items }
        var preferred: [T] = []
        var others: [T] = []
        preferred.reserveCapacity(items.count / 4)
        others.reserveCapacity(items.count)
        for item in items {
            if matches(language, item) {
                preferred.append(item)
            } else {
                others.append(item)
            }
        }
        return preferred + others
    }

    var activeItemHomeSection: NavigationSection? {
        guard let item = playerEngine.currentItem else { return nil }
        return homeSection(for: item)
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
        return Self.playerSurface(for: playerPresentation)
    }

    private static func playerSurface(for presentation: PlayerPresentation) -> PlayerSurface? {
        switch presentation {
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
        seriesResumeBox(for: seriesID).entry
    }

    var continueWatchingMovies: [(movie: VODMovie, entry: WatchHistoryEntry)] {
        let key = ContinueMoviesKey(moviesRevision: moviesRevision, historyRevision: historyRevision)
        if let cache = continueWatchingMoviesCache, cache.key == key { return cache.value }
        let index = moviesByID
        let result = history.compactMap { entry -> (movie: VODMovie, entry: WatchHistoryEntry)? in
            guard entry.item.kind == .movie, entry.canResume, let movie = index[entry.item.id] else {
                return nil
            }
            return (movie, entry)
        }
        continueWatchingMoviesCache = (key, result)
        return result
    }

    var continueWatchingEpisodes: [(series: VODSeries?, entry: WatchHistoryEntry)] {
        let key = ContinueEpisodesKey(seriesRevision: seriesRevision, historyRevision: historyRevision)
        if let cache = continueWatchingEpisodesCache, cache.key == key { return cache.value }
        let index = seriesByID
        var seenSeries = Set<String>()
        let result = history.compactMap { entry -> (series: VODSeries?, entry: WatchHistoryEntry)? in
            guard entry.item.kind == .series, entry.canResume else { return nil }
            let key = entry.item.parentID ?? entry.item.id
            guard seenSeries.insert(key).inserted else { return nil }
            let show = entry.item.parentID.flatMap { index[$0] }
            return (show, entry)
        }
        continueWatchingEpisodesCache = (key, result)
        return result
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

    /// AppState-owned fallback so next/previous/auto-play keep working even when the series
    /// drawer is not mounted (e.g. episode started from Recents or moved to the mini-player).
    private func schedulePlayingSeriesDetailsLoad(for series: VODSeries) {
        playingSeriesDetailsTask?.cancel()
        let seriesID = series.id
        playingSeriesDetailsTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let loaded = try await self.fetchSeriesDetails(for: series)
                guard !Task.isCancelled, self.playingSeries?.id == seriesID else { return }
                self.playingSeriesDetails = loaded
                self.playingSeriesDetailsTask = nil
            } catch {
                // The drawer/sheet offer retry; keep playback context intact.
            }
        }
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
        _ = liveChannelsRevision
        guard let selectedLiveChannelID else { return nil }
        return liveChannelsByID[selectedLiveChannelID]
    }

    func liveCategoryName(for id: String) -> String? {
        _ = liveCategoriesRevision
        return liveCategoriesByID[id]?.name
    }

    func movieCategoryName(for id: String) -> String? {
        _ = movieCategoriesRevision
        return movieCategoriesByID[id]?.name
    }

    func seriesCategoryName(for id: String) -> String? {
        _ = seriesCategoriesRevision
        return seriesCategoriesByID[id]?.name
    }

    func liveChannelCount(inCategoryID id: String) -> Int {
        _ = liveChannelsRevision
        return liveChannelCountsByCategoryID[id] ?? 0
    }

    func movieCount(inCategoryID id: String) -> Int {
        _ = moviesRevision
        return movieCountsByCategoryID[id] ?? 0
    }

    func seriesCount(inCategoryID id: String) -> Int {
        _ = seriesRevision
        return seriesCountsByCategoryID[id] ?? 0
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
        updateLogSecrets()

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
        clearRememberedShape(for: updated.id, reason: "account edited")
        updateLogSecrets()
        if activeAccountID == updated.id {
            clearDetailCaches()
            Task { await syncActiveAccount(includeEPG: true) }
        }
    }

    func deleteAccount(_ account: XtreamAccount) {
        KeychainStore.deletePassword(accountID: account.id)
        store.deleteCatalog(for: account.id)
        catalogCachedSavedAt.removeValue(forKey: account.id)
        accounts.removeAll { $0.id == account.id }
        store.saveAccounts(accounts)
        clearRememberedShape(for: account.id, reason: "account deleted")
        updateLogSecrets()

        if activeAccountID == account.id {
            invalidateAccountWork()
            activeAccountID = accounts.first?.id
            clearActiveCatalog()
            clearDetailCaches()
            selectedMovie = nil
            selectedSeries = nil
            moviesScrollAnchorID = nil
            seriesScrollAnchorID = nil
            pruneTransientBoxes()
            resetStageStates()
            if let nextID = activeAccountID {
                startCatalogLoad(for: nextID, forceSync: false)
            }
        }
    }

    func selectAccount(_ id: UUID, autoSync: Bool = false) {
        guard accounts.contains(where: { $0.id == id }) else { return }
        invalidateAccountWork()
        activeAccountID = id
        selectedLiveCategoryID = nil
        selectedMovieCategoryID = nil
        selectedSeriesCategoryID = nil
        selectedMovie = nil
        selectedSeries = nil
        moviesScrollAnchorID = nil
        seriesScrollAnchorID = nil
        clearDetailCaches()
        clearActiveCatalog()
        pruneTransientBoxes()
        epgDatabase = .empty
        shortEPGByChannelID = [:]
        resetStageStates()
        updateLogSecrets()
        startCatalogLoad(for: id, forceSync: autoSync)
    }

    // MARK: - Sync

    private func resetStageStates() {
        var updated: [CatalogStage: CatalogStageState] = [:]
        for stage in CatalogStage.allCases { updated[stage] = .pending }
        if syncStageStates != updated {
            syncStageStates = updated
        }
    }

    private func setStage(_ stage: CatalogStage, _ state: CatalogStageState) {
        guard syncStageStates[stage] != state else { return }
        var updated = syncStageStates
        updated[stage] = state
        syncStageStates = updated
    }

    /// True while a later sync/account switch still owns the UI.
    private func isCurrentSync(generation: Int, accountID: UUID) -> Bool {
        generation == syncGeneration && activeAccountID == accountID
    }

    /// Cancels and invalidates every task that belongs to the current account.
    private func invalidateAccountWork() {
        syncGeneration += 1
        activeSyncTask?.cancel()
        activeSyncTask = nil
        catalogLoadGeneration += 1
        catalogLoadTask?.cancel()
        catalogLoadTask = nil
        epgSyncGeneration += 1
        epgSyncTask?.cancel()
        epgSyncTask = nil
        isSyncing = false
        isSyncingEPG = false
        isCatalogLoading = false
        syncStatusText = ""
    }

    /// Starts a sync run and returns its task. Any previous run is cancelled and
    /// invalidated so it cannot publish results.
    @discardableResult
    private func startSync(account: XtreamAccount, password: String, includeEPG: Bool) -> Task<Void, Never> {
        syncGeneration += 1
        let generation = syncGeneration
        activeSyncTask?.cancel()

        // A pending cache load must not publish stale data over this sync.
        catalogLoadGeneration += 1
        catalogLoadTask?.cancel()
        catalogLoadTask = nil
        isCatalogLoading = false

        isSyncing = true
        syncStatusText = "Syncing \(account.name)…"
        errorMessage = nil
        if includeEPG { setStage(.guide, .pending) }
        setStage(.account, .loading)
        setStage(.channels, .pending)
        setStage(.movies, .pending)
        setStage(.series, .pending)

        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await self.performSync(
                account: account,
                password: password,
                includeEPG: includeEPG,
                generation: generation
            )
        }
        activeSyncTask = task
        return task
    }

    func syncActiveAccount(includeEPG: Bool = true) async {
        guard let account = activeAccount else { return }
        guard let password = KeychainStore.loadPassword(accountID: account.id) else {
            let message = "Missing password in Keychain for \(account.name). Edit the account to re-enter it."
            errorMessage = message
            setStage(.account, .failed(message))
            setStage(.channels, .failed(message))
            setStage(.movies, .failed(message))
            setStage(.series, .failed(message))
            if includeEPG { setStage(.guide, .failed("Account sync failed.")) }
            return
        }
        let task = startSync(account: account, password: password, includeEPG: includeEPG)
        await task.value
    }

    private enum CatalogStageOutcome: Sendable {
        case live([CategoryItem], [LiveChannel])
        case movies([CategoryItem], [VODMovie])
        case series([CategoryItem], [VODSeries])
        case failed(CatalogStage, String)
    }

    private struct SyncStageSummary {
        var succeeded: [CatalogStage] = []
        var failures: [(stage: CatalogStage, message: String)] = []
    }

    private struct CatalogFetchRequest: Sendable {
        let accountID: UUID
        let baseURL: URL
        let alternateBaseURL: URL?
        let username: String
        let password: String
        let format: XtreamStreamFormat
        let userAgent: String?
        let client: XtreamClient
    }

    private func performSync(
        account: XtreamAccount,
        password: String,
        includeEPG: Bool,
        generation: Int
    ) async {
        let accountID = account.id
        guard let baseURL = account.baseURL else {
            guard isCurrentSync(generation: generation, accountID: accountID) else { return }
            finishSyncFailure(
                message: XtreamError.invalidBaseURL.localizedDescription,
                includeEPG: includeEPG
            )
            return
        }

        let userAgent = account.userAgent ?? settings.defaultUserAgent
        let requestedFormat = account.effectiveFormat(defaultFormat: settings.defaultStreamFormat)
        let client = xtreamClient

        let info: XtreamAccountInfo
        do {
            info = try await client.authenticate(
                baseURL: baseURL,
                username: account.username,
                password: password,
                userAgent: userAgent
            )
        } catch {
            guard !Task.isCancelled, isCurrentSync(generation: generation, accountID: accountID) else { return }
            finishSyncFailure(message: error.localizedDescription, includeEPG: includeEPG)
            return
        }

        guard !Task.isCancelled, isCurrentSync(generation: generation, accountID: accountID) else { return }
        setStage(.account, .done(1))
        setStage(.channels, .loading)
        setStage(.movies, .loading)
        setStage(.series, .loading)
        clearDetailCaches()

        let request = CatalogFetchRequest(
            accountID: accountID,
            baseURL: baseURL,
            alternateBaseURL: info.alternateStreamBaseURL(comparing: baseURL),
            username: account.username,
            password: password,
            format: info.preferredLiveFormat(requested: requestedFormat),
            userAgent: userAgent,
            client: client
        )
        let summary = await runCatalogStages(request, generation: generation)
        guard !Task.isCancelled, isCurrentSync(generation: generation, accountID: accountID) else { return }

        finishSync(account: account, info: info, summary: summary)
        if includeEPG {
            startEPGSync(account: account, password: password)
        }
    }

    private func finishSyncFailure(message: String, includeEPG: Bool) {
        setStage(.account, .failed(message))
        setStage(.channels, .failed(message))
        setStage(.movies, .failed(message))
        setStage(.series, .failed(message))
        if includeEPG { setStage(.guide, .failed("Account sync failed.")) }
        errorMessage = message
        isSyncing = false
        syncStatusText = ""
    }

    private func runCatalogStages(
        _ request: CatalogFetchRequest,
        generation: Int
    ) async -> SyncStageSummary {
        var summary = SyncStageSummary()
        await withTaskGroup(of: CatalogStageOutcome.self) { group in
            group.addTask {
                do {
                    let result = try await request.client.fetchLiveCatalog(
                        accountID: request.accountID,
                        baseURL: request.baseURL,
                        alternateBaseURL: request.alternateBaseURL,
                        username: request.username,
                        password: request.password,
                        format: request.format,
                        userAgent: request.userAgent
                    )
                    return .live(result.0, result.1)
                } catch {
                    return .failed(.channels, error.localizedDescription)
                }
            }
            group.addTask {
                do {
                    let result = try await request.client.fetchVODCatalog(
                        accountID: request.accountID,
                        baseURL: request.baseURL,
                        username: request.username,
                        password: request.password,
                        userAgent: request.userAgent
                    )
                    return .movies(result.0, result.1)
                } catch {
                    return .failed(.movies, error.localizedDescription)
                }
            }
            group.addTask {
                do {
                    let result = try await request.client.fetchSeriesCatalog(
                        accountID: request.accountID,
                        baseURL: request.baseURL,
                        username: request.username,
                        password: request.password,
                        userAgent: request.userAgent
                    )
                    return .series(result.0, result.1)
                } catch {
                    return .failed(.series, error.localizedDescription)
                }
            }
            for await outcome in group {
                guard !Task.isCancelled, isCurrentSync(generation: generation, accountID: request.accountID) else {
                    group.cancelAll()
                    break
                }
                applyCatalogOutcome(outcome, to: &summary)
            }
        }
        return summary
    }

    private func applyCatalogOutcome(_ outcome: CatalogStageOutcome, to summary: inout SyncStageSummary) {
        switch outcome {
        case .live(let categories, let channelList):
            let uniqueCategories = categories.deduplicatedByID()
            let uniqueChannels = channelList.deduplicatedByID()
            liveCategories = uniqueCategories
            liveChannels = uniqueChannels
            setStage(.channels, .done(uniqueChannels.count))
            summary.succeeded.append(.channels)
        case .movies(let categories, let movieList):
            let uniqueCategories = categories.deduplicatedByID()
            let uniqueMovies = movieList.deduplicatedByID()
            movieCategories = uniqueCategories
            movies = uniqueMovies
            setStage(.movies, .done(uniqueMovies.count))
            summary.succeeded.append(.movies)
        case .series(let categories, let seriesList):
            let uniqueCategories = categories.deduplicatedByID()
            let uniqueSeries = seriesList.deduplicatedByID()
            seriesCategories = uniqueCategories
            series = uniqueSeries
            setStage(.series, .done(uniqueSeries.count))
            summary.succeeded.append(.series)
        case .failed(let stage, let message):
            setStage(stage, .failed(message))
            summary.failures.append((stage, message))
        }
    }

    private func finishSync(account: XtreamAccount, info: XtreamAccountInfo, summary: SyncStageSummary) {
        let accountID = account.id
        if let idx = accounts.firstIndex(where: { $0.id == accountID }) {
            accounts[idx].accountInfo = info
            if summary.failures.isEmpty {
                accounts[idx].lastSyncedAt = Date()
            }
            accounts[idx].liveCount = liveChannels.count
            accounts[idx].movieCount = movies.count
            accounts[idx].seriesCount = series.count
            store.saveAccounts(accounts)
        }

        if !summary.succeeded.isEmpty {
            // A partial failure must not advance `savedAt`, otherwise the next launch treats
            // the missing stages as fresh and skips automatic retry for 12 hours.
            let savedAt: Date
            if summary.failures.isEmpty {
                savedAt = Date()
            } else {
                savedAt = catalogCachedSavedAt[accountID] ?? .distantPast
            }
            // Whatever stage failed keeps its previously cached arrays intact.
            let cached = CachedCatalog(
                liveCategories: liveCategories,
                liveChannels: liveChannels,
                movieCategories: movieCategories,
                movies: movies,
                seriesCategories: seriesCategories,
                series: series,
                savedAt: savedAt
            )
            store.saveCatalog(cached, for: accountID)
            catalogCachedSavedAt[accountID] = savedAt
        }

        reportSyncOutcome(summary)
        isSyncing = false
        syncStatusText = ""
    }

    private func reportSyncOutcome(_ summary: SyncStageSummary) {
        guard !summary.failures.isEmpty else {
            bannerMessage = "Synced \(liveChannels.count) channels, \(movies.count) movies, \(series.count) series."
            return
        }
        let failedNames = summary.failures.map { $0.stage.title }.joined(separator: ", ")
        let firstMessage = summary.failures.first?.message ?? "Unknown error"
        if summary.succeeded.isEmpty {
            errorMessage = "\(failedNames) failed to sync: \(firstMessage)"
        } else {
            let loadedNames = summary.succeeded.map { $0.title }.joined(separator: ", ")
            errorMessage = "Loaded \(loadedNames), but \(failedNames) failed: \(firstMessage)"
        }
    }

    func startEPGSync(account: XtreamAccount? = nil, password: String? = nil) {
        guard let acct = account ?? activeAccount,
              let baseURL = acct.baseURL,
              let pwd = password ?? KeychainStore.loadPassword(accountID: acct.id) else {
            return
        }

        epgSyncTask?.cancel()
        epgSyncGeneration += 1
        let generation = epgSyncGeneration
        let accountID = acct.id
        isSyncingEPG = true
        setStage(.guide, .loading)
        let ua = acct.userAgent ?? settings.defaultUserAgent
        let client = xtreamClient
        epgSyncTask = Task { [weak self] in
            guard let self else { return }
            do {
                let db = try await client.fetchXMLTV(
                    baseURL: baseURL,
                    username: acct.username,
                    password: pwd,
                    userAgent: ua
                )
                guard !Task.isCancelled,
                      self.epgSyncGeneration == generation,
                      self.activeAccountID == accountID else { return }
                self.epgDatabase = db
                self.setStage(.guide, .done(db.totalProgramCount))
                self.bannerMessage = "EPG updated (\(db.totalProgramCount) programmes)."
            } catch {
                guard !Task.isCancelled,
                      self.epgSyncGeneration == generation,
                      self.activeAccountID == accountID else { return }
                // XMLTV is optional on some panels; short EPG still works per channel.
                self.setStage(.guide, .failed(error.localizedDescription))
            }
            guard self.epgSyncGeneration == generation else { return }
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
        try await movieDetailCache.value(for: movie.id) { [weak self] in
            guard let self else { throw CancellationError() }
            guard let account = self.accounts.first(where: { $0.id == movie.accountID }),
                  let baseURL = account.baseURL,
                  let password = KeychainStore.loadPassword(accountID: account.id) else {
                return VODMovieDetails(movie: movie)
            }
            return try await self.xtreamClient.fetchVODDetails(
                movie: movie,
                baseURL: baseURL,
                username: account.username,
                password: password,
                userAgent: account.userAgent ?? self.settings.defaultUserAgent
            )
        }
    }

    func fetchSeriesDetails(for series: VODSeries) async throws -> VODSeriesDetails {
        try await seriesDetailCache.value(for: series.id) { [weak self] in
            guard let self else { throw CancellationError() }
            guard let account = self.accounts.first(where: { $0.id == series.accountID }),
                  let baseURL = account.baseURL,
                  let password = KeychainStore.loadPassword(accountID: account.id) else {
                throw XtreamError.authenticationFailed("Missing credentials for \(series.name).")
            }
            return try await self.xtreamClient.fetchSeriesDetails(
                series: series,
                baseURL: baseURL,
                username: account.username,
                password: password,
                userAgent: account.userAgent ?? self.settings.defaultUserAgent
            )
        }
    }

    func clearDetailCaches() {
        movieDetailCache.clear()
        seriesDetailCache.clear()
    }

    // MARK: - Playback

    func playLiveChannel(
        _ channel: LiveChannel,
        keepFullscreen: Bool = false,
        keepCurrentSurface: Bool = false,
        onStarted: (() -> Void)? = nil
    ) {
        pendingChannelStepTask?.cancel()
        pendingChannelStepTask = nil
        selectedLiveChannelID = channel.id
        let item = channel.asPlayableItem()
        startPlayback(
            item: item,
            resume: false,
            keepFullscreen: keepFullscreen,
            keepCurrentSurface: keepCurrentSurface,
            onStarted: onStarted
        )
    }

    func jumpToPreviousLiveChannel() {
        guard let current = playerEngine.currentItem, current.isLive else { return }
        if let task = pendingChannelStepTask {
            task.cancel()
            pendingChannelStepTask = nil
        }
        guard let previousID = previousLiveChannelID,
              previousID != current.liveChannel?.id,
              let previous = liveChannelsByID[previousID] else {
            playerEngine.postOSDMessage(icon: "clock.arrow.circlepath", text: "No Previous Channel")
            return
        }
        // previousLiveChannelID is swapped inside performStartPlayback once the switch is
        // actually allowed to start (recording confirmation may be cancelled).
        playLiveChannel(
            previous,
            keepFullscreen: isPlayerFullscreen,
            keepCurrentSurface: true,
            onStarted: { [weak self] in
                self?.playerEngine.postOSDMessage(icon: "backward.end.fill", text: "Previous: \(previous.name)")
            }
        )
    }

    /// Whether opening a movie detail sheet may probe the stream for its download size.
    /// Many Xtream accounts allow a single connection; probing would knock out playback.
    func shouldProbeExpectedSize(for accountID: UUID) -> Bool {
        if let account = accounts.first(where: { $0.id == accountID }),
           let info = account.accountInfo,
           info.maxConnections <= 1,
           playerEngine.isPlaybackConnectionBusy {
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
        let resolved = resolveRecordingItemIfNeeded(item)
        startPlayback(item: resolved, resume: resume, series: series, details: details)
    }

    /// Recording history entries keep the canonical "rec-<uuid>" ID across TS/MP4 playback.
    private func resolveRecordingItemIfNeeded(_ item: PlayableItem) -> PlayableItem {
        guard item.id.hasPrefix("rec-") else { return item }
        var uuidPart = String(item.id.dropFirst(4))
        if uuidPart.hasSuffix("-mp4") {
            uuidPart = String(uuidPart.dropLast(4))
        }
        guard let recordingID = UUID(uuidString: uuidPart),
              let recording = downloadManager.recording(withID: recordingID) else {
            return item
        }
        let prefersMP4 = item.streamURL.pathExtension.lowercased() == "mp4"
        let url: URL?
        if prefersMP4 {
            url = recording.exportedMP4URL ?? recording.localFileURL
        } else {
            url = recording.localFileURL ?? recording.exportedMP4URL
        }
        guard let url else { return item }
        let isMP4 = url.pathExtension.lowercased() == "mp4"
        return PlayableItem(
            id: "rec-\(recordingID.uuidString)",
            accountID: item.accountID,
            title: recording.title,
            subtitle: "Recorded\(isMP4 ? " (MP4)" : "") · \(recording.channelName)",
            streamURL: url,
            artworkURL: item.artworkURL,
            kind: .movie,
            containerExtension: url.pathExtension
        )
    }

    /// Internal start path shared by every entry point that starts a new item.
    private func startPlayback(
        item: PlayableItem,
        resume: Bool,
        series: VODSeries? = nil,
        details: VODSeriesDetails? = nil,
        keepFullscreen: Bool = false,
        keepCurrentSurface: Bool = false,
        onStarted: (() -> Void)? = nil
    ) {
        if settings.autoFallbackToExternalPlayer && item.isLikelyUnsupportedByAVPlayer {
            openInExternalPlayer(item)
            return
        }
        if playerEngine.isRecording {
            presentRecordingStopConfirmation { [weak self] in
                self?.performStartPlayback(
                    item: item,
                    resume: resume,
                    series: series,
                    details: details,
                    keepFullscreen: keepFullscreen,
                    keepCurrentSurface: keepCurrentSurface,
                    onStarted: onStarted
                )
            }
            return
        }
        performStartPlayback(
            item: item,
            resume: resume,
            series: series,
            details: details,
            keepFullscreen: keepFullscreen,
            keepCurrentSurface: keepCurrentSurface,
            onStarted: onStarted
        )
    }

    private func performStartPlayback(
        item: PlayableItem,
        resume: Bool,
        series: VODSeries? = nil,
        details: VODSeriesDetails? = nil,
        keepFullscreen: Bool = false,
        keepCurrentSurface: Bool = false,
        onStarted: (() -> Void)? = nil
    ) {
        let home = homeSection(for: item)
        let stayFullscreen = keepFullscreen && (playerPresentation == .fullscreen || fullscreenController.isVisible)
        // Next/previous/auto-play started from the mini-player stays there instead of pulling
        // the user back to the Series section.
        let stayMiniPlayer = keepCurrentSurface && !stayFullscreen
            && playerPresentation == .miniPlayer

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
                    playingSeries = seriesByID[seriesID]
                    playingSeriesDetails = nil
                } else if let details, details.series.id == seriesID {
                    playingSeriesDetails = details
                }
            } else {
                playingSeries = nil
                playingSeriesDetails = nil
            }
            if let target = playingSeries {
                if playingSeriesDetails?.series.id != target.id {
                    schedulePlayingSeriesDetailsLoad(for: target)
                } else {
                    playingSeriesDetailsTask?.cancel()
                    playingSeriesDetailsTask = nil
                }
            } else {
                playingSeriesDetailsTask?.cancel()
                playingSeriesDetailsTask = nil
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

        // Remember the outgoing live channel only once the switch is actually happening.
        if item.kind == .live, let channel = item.liveChannel {
            if let playing = playerEngine.currentItem,
               playing.isLive,
               let oldID = playing.liveChannel?.id,
               oldID != channel.id {
                previousLiveChannelID = oldID
            }
        }

        let maxConnections = accounts.first(where: { $0.id == item.accountID })?.accountInfo?.maxConnections
        if let maxConnections, maxConnections <= 1 {
            downloadManager.cancelActiveProbes()
        }
        playerEngine.play(
            item: effectiveItem,
            backend: settings.playbackBackend,
            resumeAt: resumePos,
            maxConnections: maxConnections
        )
        miniPlayerController.updateTitle(item.title)
        recordHistory(for: item)

        if stayFullscreen {
            playerPresentation = .fullscreen
            if !fullscreenController.isVisible {
                fullscreenController.show(appState: self, onScreen: mainAppWindow()?.screen)
            }
        } else if stayMiniPlayer {
            playerPresentation = .miniPlayer
            if !miniPlayerController.isVisible {
                miniPlayerController.show(appState: self)
            } else {
                miniPlayerController.updateTitle(item.title)
            }
        } else {
            playerPresentation = .inline
        }

        // Clicking a list row starts playback: move first responder to the video slot so the
        // channel list does not keep capturing arrows and letters intended for playback keys.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard let self, !Task.isCancelled else { return }
            self.playerEngine.focusActiveVideoSlot()
        }
        onStarted?()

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

    func toggleLiveRecording() {
        guard let item = playerEngine.currentItem, item.isLive else { return }
        if playerEngine.isRecording {
            playerEngine.stopRecording()
            return
        }
        if playerEngine.activeBackend != .vlc {
            let message = "Recording requires the VLCKit playback engine."
            errorMessage = message
            playerEngine.postOSDMessage(icon: "exclamationmark.triangle", text: message)
            return
        }
        startLiveRecording(limit: .untilStopped)
    }

    func playLocalRecording(_ recording: RecordingEntry) {
        guard let url = recording.localFileURL ?? recording.exportedMP4URL else {
            errorMessage = "Recording file not found on disk."
            return
        }
        playRecordingFile(recording, url: url)
    }

    func playRecordingMP4(_ recording: RecordingEntry) {
        guard let url = recording.exportedMP4URL else {
            errorMessage = "MP4 file not found on disk."
            return
        }
        playRecordingFile(recording, url: url)
    }

    func exportRecording(_ recording: RecordingEntry, again: Bool = false) {
        guard recording.localFileURL != nil else {
            errorMessage = "Recording file not found on disk."
            return
        }
        recordingExportManager.enqueue(
            recordingID: recording.id,
            overwriteExisting: again,
            deleteOriginalOnSuccess: false,
            isAutomatic: false
        )
    }

    func cancelRecordingExport(id: UUID) {
        recordingExportManager.cancel(recordingID: id)
    }

    func deleteRecording(id: UUID) {
        recordingExportManager.cancel(recordingID: id)
        downloadManager.deleteRecording(id: id)
    }

    private func playRecordingFile(_ recording: RecordingEntry, url: URL) {
        let isMP4 = url.pathExtension.lowercased() == "mp4"
        let item = PlayableItem(
            id: "rec-\(recording.id.uuidString)",
            accountID: activeAccountID ?? UUID(),
            title: recording.title,
            subtitle: "Recorded\(isMP4 ? " (MP4)" : "") · \(recording.channelName)",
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
        let list = displayedLiveChannels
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
        playerEngine.postOSDMessage(icon: delta < 0 ? "backward.end.fill" : "forward.end.fill", text: "Channel: \(nextChannel.name)")
        pendingChannelStepTask?.cancel()
        pendingChannelStepTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard let self, !Task.isCancelled else { return }
            self.pendingChannelStepTask = nil
            guard let channel = self.liveChannelsByID[nextChannel.id] ?? self.selectedLiveChannel else { return }
            self.playLiveChannel(
                channel,
                keepFullscreen: self.isPlayerFullscreen,
                keepCurrentSurface: true
            )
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
        let preferredScreen = miniPlayerController.currentScreen ?? mainAppWindow()?.screen
        if playerPresentation == .miniPlayer || miniPlayerController.isVisible {
            miniPlayerController.close()
        }
        playerPresentation = .fullscreen
        fullscreenController.show(appState: self, onScreen: preferredScreen)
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
            presentRecordingStopConfirmation { [weak self] in
                self?.stopPlaybackImmediately()
            }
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

    private func presentRecordingStopConfirmation(_ action: @escaping () -> Void) {
        pendingRecordingAction = action
        // The alert lives on MainView; get it out from behind the fullscreen window and
        // bring the main window forward so the confirmation is actually visible.
        if fullscreenController.isVisible || playerPresentation == .fullscreen {
            exitPlayerFullscreen()
        }
        mainAppWindow()?.makeKeyAndOrderFront(nil)
        isRecordingStopConfirmationPresented = true
    }

    func confirmRecordingStopAndContinue() {
        let action = pendingRecordingAction
        pendingRecordingAction = nil
        isRecordingStopConfirmationPresented = false
        action?()
    }

    func cancelRecordingStopConfirmation() {
        pendingRecordingAction = nil
        isRecordingStopConfirmationPresented = false
        // Cancelling a channel step confirmation must restore the highlight to what is playing.
        if let live = playerEngine.currentItem?.liveChannel {
            if selectedLiveChannelID != live.id { selectedLiveChannelID = live.id }
        } else if let current = playerEngine.currentItem, current.kind == .live {
            if selectedLiveChannelID != current.id { selectedLiveChannelID = current.id }
        }
    }

    // MARK: - AppState-routed playback controls

    func resumePlayback() {
        guard playerEngine.currentItem != nil else { return }
        presentSurfaceIfNeededBeforeResume()
        playerEngine.play()
    }

    /// Reloads the current stream, asking first when a recording is in progress.
    func reloadPlayback(withBackend override: PlaybackBackend? = nil) {
        guard playerEngine.currentItem != nil else { return }
        if playerEngine.isRecording {
            presentRecordingStopConfirmation { [weak self] in
                guard let self else { return }
                self.playerEngine.stopRecording()
                self.playerEngine.reload(withBackend: override)
            }
            return
        }
        playerEngine.reload(withBackend: override)
    }

    func pausePlayback() {
        playerEngine.pause()
    }

    func togglePlayback() {
        guard playerEngine.currentItem != nil else { return }
        switch playerEngine.status {
        case .loading:
            playerEngine.postOSDMessage(icon: "hourglass", text: "Loading…")
            return
        case .buffering where !playerEngine.isMidStreamBuffering:
            playerEngine.postOSDMessage(icon: "hourglass", text: "Loading…")
            return
        case .idle:
            return
        default:
            break
        }
        if !playerEngine.isPlaying {
            presentSurfaceIfNeededBeforeResume()
        }
        let before = playerEngine.status
        playerEngine.togglePlayPause()
        switch before {
        case .failed:
            playerEngine.postOSDMessage(icon: "arrow.clockwise", text: "Retrying…")
        case .ended:
            playerEngine.postOSDMessage(icon: "arrow.counterclockwise", text: "Replaying…")
        case .playing, .buffering:
            playerEngine.postOSDMessage(icon: "pause.fill", text: "Paused")
        case .paused:
            playerEngine.postOSDMessage(icon: "play.fill", text: "Playing")
        default:
            break
        }
    }

    // MARK: - Keyboard Actions & Focus

    func releaseTextInputFocus() {
        // Only clear text focus in the playback window that owns it (never Settings or sheets).
        guard let key = NSApp.keyWindow, isPlaybackWindow(key), !key.isSheet else { return }
        let responder = key.firstResponder
        if responder is NSTextView || responder is NSTextField || responder is NSSearchField {
            key.makeFirstResponder(nil)
        }
    }

    func showKeyboardShortcuts() {
        KeyboardShortcutsWindowController.shared.show()
    }

    /// Returns true when the key event was handled (the monitor swallows it), false to pass it on.
    func performPlaybackKeyAction(_ action: PlaybackAction) -> Bool {
        switch action {
        case .togglePlayPause:
            togglePlayback()
            return true
        case .seekRelative, .seekToFraction, .seekToStart, .liveNotSeekable:
            return handleSeekKeyAction(action)
        case .volumeDelta, .toggleMute:
            return handleVolumeKeyAction(action)
        case .channelStep, .previousChannel, .toggleRecording:
            return handleLiveKeyAction(action)
        case .toggleFullscreen, .exitFullscreen, .toggleMiniPlayer, .toggleStreamInfo:
            return handleSurfaceKeyAction(action)
        case .nextEpisode, .previousEpisode:
            return handleEpisodeKeyAction(action)
        case .stepPlaybackRate, .resetPlaybackRate, .cycleSubtitles, .cycleAudio, .cycleAspectRatio:
            return handleTrackKeyAction(action)
        }
    }

    private func handleSeekKeyAction(_ action: PlaybackAction) -> Bool {
        let isLive = playerEngine.currentItem?.isLive == true
        switch action {
        case .seekRelative(let delta):
            if isLive { return showLiveKeyOSD() }
            playerEngine.skip(by: delta)
        case .seekToFraction(let fraction):
            if isLive { return showLiveKeyOSD() }
            playerEngine.seek(toFraction: fraction)
        case .seekToStart:
            if isLive { return showLiveKeyOSD() }
            playerEngine.seekToStart()
        case .liveNotSeekable:
            return showLiveKeyOSD()
        default:
            break
        }
        return true
    }

    private func showLiveKeyOSD() -> Bool {
        playerEngine.postOSDMessage(icon: "dot.radiowaves.left.and.right", text: "Live")
        return true
    }

    private func handleVolumeKeyAction(_ action: PlaybackAction) -> Bool {
        switch action {
        case .volumeDelta(let delta):
            playerEngine.adjustVolume(by: delta)
        case .toggleMute:
            playerEngine.toggleMute()
        default:
            break
        }
        return true
    }

    private func handleLiveKeyAction(_ action: PlaybackAction) -> Bool {
        switch action {
        case .channelStep(let delta):
            stepLiveChannel(by: delta)
        case .previousChannel:
            jumpToPreviousLiveChannel()
        case .toggleRecording:
            toggleLiveRecording()
        default:
            break
        }
        return true
    }

    private func handleSurfaceKeyAction(_ action: PlaybackAction) -> Bool {
        switch action {
        case .toggleFullscreen:
            guard playerEngine.currentItem != nil else { return true }
            togglePlayerFullscreen()
            playerEngine.postOSDMessage(
                icon: isPlayerFullscreen ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left",
                text: isPlayerFullscreen ? "Fullscreen" : "Exit Fullscreen"
            )
        case .exitFullscreen:
            guard isPlayerFullscreen else { return false }
            exitPlayerFullscreen()
            playerEngine.postOSDMessage(icon: "arrow.down.right.and.arrow.up.left", text: "Exit Fullscreen")
        case .toggleMiniPlayer:
            guard playerEngine.currentItem != nil else { return true }
            toggleMiniPlayer()
            playerEngine.postOSDMessage(
                icon: isMiniPlayerPresented ? "pip.enter" : "pip.exit",
                text: isMiniPlayerPresented ? "Mini-Player" : "Returned to App"
            )
        case .toggleStreamInfo:
            guard playerEngine.currentItem != nil, !isMiniPlayerPresented else { return true }
            isStreamInfoPopoverPresented.toggle()
            playerEngine.postOSDMessage(icon: "info.circle", text: "Stream Info")
        default:
            break
        }
        return true
    }

    private func handleEpisodeKeyAction(_ action: PlaybackAction) -> Bool {
        switch action {
        case .nextEpisode:
            guard let next = nextEpisodeForCurrentPlayback() else {
                playerEngine.postOSDMessage(icon: "forward.end.fill", text: "No Next Episode")
                return true
            }
            playNextEpisode(next)
            playerEngine.postOSDMessage(icon: "forward.end.fill", text: "Next: \(next.codeLabel)")
        case .previousEpisode:
            guard let prev = previousEpisodeForCurrentPlayback() else {
                playerEngine.postOSDMessage(icon: "backward.end.fill", text: "No Previous Episode")
                return true
            }
            playNextEpisode(prev)
            playerEngine.postOSDMessage(icon: "backward.end.fill", text: "Previous: \(prev.codeLabel)")
        default:
            break
        }
        return true
    }

    private func handleTrackKeyAction(_ action: PlaybackAction) -> Bool {
        switch action {
        case .stepPlaybackRate(let direction):
            playerEngine.stepPlaybackRate(direction)
        case .resetPlaybackRate:
            playerEngine.resetPlaybackRate()
        case .cycleSubtitles:
            playerEngine.cycleSubtitleTrack()
        case .cycleAudio:
            playerEngine.cycleAudioTrack()
        case .cycleAspectRatio:
            playerEngine.cycleAspectRatio()
        default:
            break
        }
        return true
    }

    private func presentSurfaceIfNeededBeforeResume() {
        guard playerEngine.currentItem != nil, playerPresentation == .none else { return }
        switch playerEngine.status {
        case .paused, .ended, .failed:
            break
        case .idle, .loading, .buffering, .playing:
            return
        }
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
            presentRecordingStopConfirmation { [weak self] in
                self?.finishMiniPlayerUserClose()
            }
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

    func registerMainWindow(_ window: NSWindow?) {
        pruneMainWindows()
        if let window {
            if !mainWindows.contains(where: { $0.window === window }) {
                mainWindows.append(WeakMainWindow(window))
            }
        } else {
            mainWindows.removeAll { entry in
                guard let candidate = entry.window else { return true }
                return !candidate.isVisible && !candidate.isMiniaturized
            }
        }
        let preferred = preferredMainWindow()
        mainWindowReference = preferred
        playerEngine.mainWindow = preferred
    }

    private func pruneMainWindows() {
        mainWindows.removeAll { $0.window == nil }
    }

    private func preferredMainWindow() -> NSWindow? {
        let windows = mainWindows.compactMap(\.window)
        if let key = NSApp.keyWindow, windows.contains(where: { $0 === key }) {
            return key
        }
        if let main = NSApp.mainWindow, windows.contains(where: { $0 === main }) {
            return main
        }
        if let visible = windows.last(where: { $0.isVisible }) {
            return visible
        }
        return windows.last
    }

    /// The main app window captured from the main WindowGroup content. Never guesses from
    /// "first window that can become main" (which could be Settings or Keyboard Shortcuts).
    func mainAppWindow() -> NSWindow? {
        pruneMainWindows()
        return preferredMainWindow() ?? mainWindowReference
    }

    /// The three windows where playback shortcuts are allowed.
    func isPlaybackWindow(_ window: NSWindow) -> Bool {
        pruneMainWindows()
        if mainWindows.contains(where: { $0.window === window }) { return true }
        if let main = mainWindowReference, window === main { return true }
        if let mini = miniPlayerController.panelForKeyboardEvents, window === mini { return true }
        if let fullscreen = fullscreenController.windowForKeyboardEvents, window === fullscreen { return true }
        return false
    }

    // MARK: - Remembered Stream Shapes

    private func rememberedStreamShape(for accountID: UUID, isLive: Bool) -> RememberedStreamShape? {
        let memory = streamShapeMemory[accountID]
        return isLive ? memory?.live : memory?.vod
    }

    private func rememberStreamShape(
        accountID: UUID,
        isLive: Bool,
        shape: StreamShape,
        userAgent: String?
    ) {
        var memory = streamShapeMemory[accountID] ?? AccountStreamShapeMemory()
        let entry = RememberedStreamShape(shape: shape, userAgent: userAgent, consecutiveFailures: 0)
        if isLive {
            memory.live = entry
        } else {
            memory.vod = entry
        }
        streamShapeMemory[accountID] = memory
        store.saveStreamShapes(streamShapeMemory)
    }

    private func recordRememberedShapeFailure(accountID: UUID, isLive: Bool, shape: StreamShape) {
        guard var memory = streamShapeMemory[accountID] else { return }
        let current = isLive ? memory.live : memory.vod
        guard let current, current.shape == shape else { return }
        let failures = current.consecutiveFailures + 1
        if failures >= 2 {
            if isLive {
                memory.live = nil
            } else {
                memory.vod = nil
            }
            streamShapeMemory[accountID] = memory
            store.saveStreamShapes(streamShapeMemory)
            PlaybackLog.shared.log(
                "remembered stream shape cleared account=\(accountID.uuidString) "
                + "kind=\(isLive ? "live" : "vod") failures=\(failures)"
            )
        } else {
            var updated = current
            updated.consecutiveFailures = failures
            if isLive {
                memory.live = updated
            } else {
                memory.vod = updated
            }
            streamShapeMemory[accountID] = memory
            store.saveStreamShapes(streamShapeMemory)
            PlaybackLog.shared.log(
                "remembered stream shape failure account=\(accountID.uuidString) "
                + "kind=\(isLive ? "live" : "vod") failures=\(failures)"
            )
        }
    }

    private func clearRememberedShape(for accountID: UUID, reason: String) {
        guard streamShapeMemory.removeValue(forKey: accountID) != nil else { return }
        store.saveStreamShapes(streamShapeMemory)
        PlaybackLog.shared.log(
            "remembered stream shape cleared account=\(accountID.uuidString) reason=\(reason)"
        )
    }

    private func clearRememberedShapeIfMatches(
        accountID: UUID,
        isLive: Bool,
        shape: StreamShape,
        reason: String
    ) {
        guard var memory = streamShapeMemory[accountID] else { return }
        let current = isLive ? memory.live : memory.vod
        guard let current, current.shape == shape else { return }
        if isLive {
            memory.live = nil
        } else {
            memory.vod = nil
        }
        streamShapeMemory[accountID] = memory
        store.saveStreamShapes(streamShapeMemory)
        PlaybackLog.shared.log(
            "remembered stream shape cleared account=\(accountID.uuidString) "
            + "kind=\(isLive ? "live" : "vod") reason=\(reason)"
        )
    }

    /// Lightweight metadata-only check (`player_api.php`) used to distinguish a busy
    /// one-connection account from an unstable stream. Throttled per account.
    private func checkConnectionStatus(
        accountID: UUID
    ) async -> (activeConnections: Int, maxConnections: Int)? {
        let now = Date()
        if let last = lastConnectionStatusCheck[accountID],
           now.timeIntervalSince(last) < 15 {
            return nil
        }
        guard let account = accounts.first(where: { $0.id == accountID }),
              let baseURL = account.baseURL,
              let password = KeychainStore.loadPassword(accountID: accountID) else {
            return nil
        }
        do {
            let info = try await xtreamClient.authenticate(
                baseURL: baseURL,
                username: account.username,
                password: password,
                userAgent: account.userAgent ?? settings.defaultUserAgent
            )
            if Task.isCancelled { return nil }
            lastConnectionStatusCheck[accountID] = Date()
            if let idx = accounts.firstIndex(where: { $0.id == accountID }),
               accounts[idx].accountInfo != info {
                accounts[idx].accountInfo = info
            }
            PlaybackLog.shared.log(
                "connection status checked active=\(info.activeConnections) "
                + "max=\(info.maxConnections) account=\(accountID.uuidString)"
            )
            return (info.activeConnections, info.maxConnections)
        } catch {
            if !Task.isCancelled {
                lastConnectionStatusCheck[accountID] = Date()
                PlaybackLog.shared.log("connection status check failed account=\(accountID.uuidString)")
            }
            return nil
        }
    }

    private func clearRememberedUserAgents(reason: String) {
        var didChange = false
        for accountID in Array(streamShapeMemory.keys) {
            guard var memory = streamShapeMemory[accountID] else { continue }
            var accountChanged = false
            if var live = memory.live, live.hasRememberedUserAgent {
                live.userAgent = nil
                live.hasRememberedUserAgent = false
                memory.live = live
                accountChanged = true
            }
            if var vod = memory.vod, vod.hasRememberedUserAgent {
                vod.userAgent = nil
                vod.hasRememberedUserAgent = false
                memory.vod = vod
                accountChanged = true
            }
            if accountChanged {
                streamShapeMemory[accountID] = memory
                didChange = true
            }
        }
        if didChange {
            store.saveStreamShapes(streamShapeMemory)
            PlaybackLog.shared.log("remembered stream shape user agent cleared reason=\(reason)")
        }
    }

    private func updateLogSecrets() {
        var secrets: [String] = []
        for account in accounts {
            if let username = account.username.nilIfBlank {
                secrets.append(username)
            }
            if let password = KeychainStore.loadPassword(accountID: account.id), !password.isEmpty {
                secrets.append(password)
            }
        }
        PlaybackLog.shared.setMaskedSecrets(secrets)
        playerEngine.setSensitiveStrings(secrets)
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
        historyBox(for: itemID).entry
    }

    var historyCount: Int {
        history.count
    }

    var recentHistory: [WatchHistoryEntry] {
        history
    }

    func clearHistory() {
        history = []
        store.saveHistory(history)
        pruneTransientBoxes()
    }

    func updateSettings(_ mutate: (inout AppSettings) -> Void) {
        let previousDefaultUserAgent = settings.defaultUserAgent
        mutate(&settings)
        if settings.defaultUserAgent != previousDefaultUserAgent {
            clearRememberedUserAgents(reason: "default user agent changed")
        }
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
        clearDetailCaches()
        await LogoCache.shared.clear()
        bannerMessage = "Image and catalog caches cleared."
    }

    func flushPendingPersistence() {
        store.flushPendingWrites()
    }

    func prepareForTermination() {
        recordingExportManager.cancelAllForTermination()
        playerEngine.flushProgress()
        flushPendingSettingsSave()
        flushPendingPersistence()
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
        if history.count > 120 {
            history = Array(history.prefix(120))
        }
        store.saveHistory(history)
    }

    private func startCatalogLoad(for accountID: UUID, forceSync: Bool) {
        catalogLoadGeneration += 1
        let generation = catalogLoadGeneration
        catalogLoadTask?.cancel()
        isCatalogLoading = true
        setStage(.account, accounts.contains(where: { $0.id == accountID }) ? .done(1) : .pending)
        setStage(.channels, .loading)
        setStage(.movies, .loading)
        setStage(.series, .loading)
        setStage(.guide, .pending)

        let store = self.store
        let task = Task { @MainActor [weak self] in
            let cached = await store.loadCatalogAsync(for: accountID)
            guard let self,
                  !Task.isCancelled,
                  self.catalogLoadGeneration == generation,
                  self.activeAccountID == accountID else { return }

            if let cached {
                self.catalogCachedSavedAt[accountID] = cached.savedAt
                self.liveCategories = cached.liveCategories.deduplicatedByID()
                self.liveChannels = cached.liveChannels.deduplicatedByID()
                self.movieCategories = cached.movieCategories.deduplicatedByID()
                self.movies = cached.movies.deduplicatedByID()
                self.seriesCategories = cached.seriesCategories.deduplicatedByID()
                self.series = cached.series.deduplicatedByID()
                self.setStage(.channels, .done(self.liveChannels.count))
                self.setStage(.movies, .done(self.movies.count))
                self.setStage(.series, .done(self.series.count))
            } else {
                self.setStage(.channels, .pending)
                self.setStage(.movies, .pending)
                self.setStage(.series, .pending)
            }
            self.isCatalogLoading = false
            self.catalogLoadTask = nil

            let needsSync = forceSync || CatalogFreshness.needsAutomaticSync(savedAt: cached?.savedAt)
            guard needsSync, let account = self.accounts.first(where: { $0.id == accountID }) else { return }
            if let password = KeychainStore.loadPassword(accountID: accountID) {
                _ = self.startSync(account: account, password: password, includeEPG: true)
            } else {
                Task { await self.syncActiveAccount(includeEPG: true) }
            }
        }
        catalogLoadTask = task
    }

    private func clearActiveCatalog() {
        liveCategories = []
        liveChannels = []
        movieCategories = []
        movies = []
        seriesCategories = []
        series = []
    }

    // MARK: - Search

    func searchText(for section: NavigationSection) -> String {
        switch section {
        case .liveTV, .tvGuide: return liveSearchQuery
        case .movies: return moviesSearchQuery
        case .series: return seriesSearchQuery
        default: return otherSearchQuery
        }
    }

    func setSearchText(_ text: String, for section: NavigationSection) {
        switch section {
        case .liveTV, .tvGuide: liveSearchQuery = text
        case .movies: moviesSearchQuery = text
        case .series: seriesSearchQuery = text
        default: otherSearchQuery = text
        }
    }

    func browseSeries(_ show: VODSeries) {
        selectedSeriesCategoryID = nil
        seriesSearchQuery = ""
        selectedSeries = show
        selectedSection = .series
    }

    private enum SearchArea {
        case live
        case movies
        case series
    }

    private static func normalizedSearchQuery(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func scheduleSearchDebounce(for area: SearchArea) {
        switch area {
        case .live:
            liveSearchDebounceTask?.cancel()
            let normalized = Self.normalizedSearchQuery(liveSearchQuery)
            if normalized.isEmpty {
                liveSearchDebounceTask = nil
                if !liveFilterQuery.isEmpty { liveFilterQuery = "" }
                return
            }
            liveSearchDebounceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled, let self else { return }
                if self.liveFilterQuery != normalized { self.liveFilterQuery = normalized }
            }
        case .movies:
            moviesSearchDebounceTask?.cancel()
            let normalized = Self.normalizedSearchQuery(moviesSearchQuery)
            if normalized.isEmpty {
                moviesSearchDebounceTask = nil
                if !moviesFilterQuery.isEmpty { moviesFilterQuery = "" }
                return
            }
            moviesSearchDebounceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled, let self else { return }
                if self.moviesFilterQuery != normalized { self.moviesFilterQuery = normalized }
            }
        case .series:
            seriesSearchDebounceTask?.cancel()
            let normalized = Self.normalizedSearchQuery(seriesSearchQuery)
            if normalized.isEmpty {
                seriesSearchDebounceTask = nil
                if !seriesFilterQuery.isEmpty { seriesFilterQuery = "" }
                return
            }
            seriesSearchDebounceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled, let self else { return }
                if self.seriesFilterQuery != normalized { self.seriesFilterQuery = normalized }
            }
        }
    }

    // MARK: - Indexes

    private func rebuildLiveCategoryIndex() {
        liveCategoriesByID = Dictionary(
            liveCategories.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    private func rebuildMovieCategoryIndex() {
        movieCategoriesByID = Dictionary(
            movieCategories.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    private func rebuildSeriesCategoryIndex() {
        seriesCategoriesByID = Dictionary(
            seriesCategories.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    private func rebuildLiveChannelIndex() {
        var byID: [String: LiveChannel] = [:]
        byID.reserveCapacity(liveChannels.count)
        var counts: [String: Int] = [:]
        var keys: [String: String] = [:]
        keys.reserveCapacity(liveChannels.count)

        for channel in liveChannels {
            if byID[channel.id] == nil { byID[channel.id] = channel }
            counts[channel.categoryID, default: 0] += 1
            if keys[channel.id] == nil {
                keys[channel.id] = (channel.name + "\n" + channel.categoryName).lowercased()
            }
        }
        liveChannelsByID = byID
        liveChannelCountsByCategoryID = counts
        liveChannelSearchKeys = keys
    }

    private func rebuildMovieIndex() {
        var byID: [String: VODMovie] = [:]
        byID.reserveCapacity(movies.count)
        var counts: [String: Int] = [:]
        var keys: [String: String] = [:]
        keys.reserveCapacity(movies.count)

        for movie in movies {
            if byID[movie.id] == nil { byID[movie.id] = movie }
            counts[movie.categoryID, default: 0] += 1
            if keys[movie.id] == nil {
                keys[movie.id] = (movie.name + "\n" + movie.categoryName).lowercased()
            }
        }
        moviesByID = byID
        movieCountsByCategoryID = counts
        movieSearchKeys = keys
    }

    private func rebuildSeriesIndex() {
        var byID: [String: VODSeries] = [:]
        byID.reserveCapacity(series.count)
        var counts: [String: Int] = [:]
        var keys: [String: String] = [:]
        keys.reserveCapacity(series.count)

        for show in series {
            if byID[show.id] == nil { byID[show.id] = show }
            counts[show.categoryID, default: 0] += 1
            if keys[show.id] == nil {
                keys[show.id] = (show.name + "\n" + show.categoryName).lowercased()
            }
        }
        seriesByID = byID
        seriesCountsByCategoryID = counts
        seriesSearchKeys = keys
    }

    private func historyBox(for itemID: String) -> HistoryEntryBox {
        if let box = historyBoxes[itemID] { return box }
        if historyBoxes.count >= 2048 { pruneTransientBoxes() }
        let box = HistoryEntryBox()
        historyBoxes[itemID] = box
        return box
    }

    private func seriesResumeBox(for seriesID: String) -> HistoryEntryBox {
        if let box = seriesResumeBoxes[seriesID] { return box }
        if seriesResumeBoxes.count >= 2048 { pruneTransientBoxes() }
        let box = HistoryEntryBox()
        seriesResumeBoxes[seriesID] = box
        return box
    }

    /// Drops empty observation boxes created for browsed items that have no history entry.
    private func pruneTransientBoxes() {
        if historyBoxes.count > historyIndexedItemIDs.count {
            for id in historyBoxes.keys where !historyIndexedItemIDs.contains(id) {
                if let box = historyBoxes.removeValue(forKey: id), box.entry != nil {
                    box.entry = nil
                }
            }
        }
        if seriesResumeBoxes.count > resumableSeriesIDs.count {
            for id in seriesResumeBoxes.keys where !resumableSeriesIDs.contains(id) {
                if let box = seriesResumeBoxes.removeValue(forKey: id), box.entry != nil {
                    box.entry = nil
                }
            }
        }
    }

    private func rebuildHistoryIndex() {
        var currentIDs = Set<String>()
        currentIDs.reserveCapacity(history.count)
        var bestBySeries: [String: WatchHistoryEntry] = [:]

        for entry in history {
            currentIDs.insert(entry.id)
            let box: HistoryEntryBox
            if let existing = historyBoxes[entry.id] {
                box = existing
            } else {
                box = HistoryEntryBox()
                historyBoxes[entry.id] = box
            }
            if box.entry != entry {
                box.entry = entry
            }
            if entry.item.kind == .series,
               entry.canResume,
               let seriesID = entry.item.parentID,
               bestBySeries[seriesID] == nil {
                bestBySeries[seriesID] = entry
            }
        }

        for id in historyIndexedItemIDs where !currentIDs.contains(id) {
            if let box = historyBoxes.removeValue(forKey: id), box.entry != nil {
                box.entry = nil
            }
        }
        historyIndexedItemIDs = currentIDs

        for seriesID in resumableSeriesIDs where bestBySeries[seriesID] == nil {
            if let box = seriesResumeBoxes.removeValue(forKey: seriesID), box.entry != nil {
                box.entry = nil
            }
        }
        for (seriesID, entry) in bestBySeries {
            let box: HistoryEntryBox
            if let existing = seriesResumeBoxes[seriesID] {
                box = existing
            } else {
                box = HistoryEntryBox()
                seriesResumeBoxes[seriesID] = box
            }
            if box.entry != entry {
                box.entry = entry
            }
        }
        resumableSeriesIDs = Set(bestBySeries.keys)
    }
}

// MARK: - Observation helpers

@Observable
final class HistoryEntryBox {
    var entry: WatchHistoryEntry?

    init(entry: WatchHistoryEntry? = nil) {
        self.entry = entry
    }
}

private struct CategoryListKey: Equatable {
    let revision: Int
    let language: PreferredLanguage
}

private struct VODFilterKey: Equatable {
    let revision: Int
    let categoryID: String?
    let query: String
    let sort: VODSortOrder
    let language: PreferredLanguage
}

private struct LiveFilterKey: Equatable {
    let revision: Int
    let epgRevision: Int
    let categoryID: String?
    let query: String
    let language: PreferredLanguage
}

private struct FavoriteListKey: Equatable {
    let revision: Int
    let favoriteRevision: Int
    let language: PreferredLanguage
}

private struct LiveDisplayedKey: Equatable {
    let live: LiveFilterKey
    let favoritesOnly: Bool
    let favoriteRevision: Int
}

private struct ContinueMoviesKey: Equatable {
    let moviesRevision: Int
    let historyRevision: Int
}

private struct ContinueEpisodesKey: Equatable {
    let seriesRevision: Int
    let historyRevision: Int
}

/// Small in-memory cache for detail requests with a TTL, bounded size, and
/// coalescing of concurrent requests for the same key.
@MainActor
final class DetailFetchCache<Value> {
    private struct Entry {
        let value: Value
        let storedAt: Date
    }

    private struct InFlight {
        let id: UUID
        let task: Task<Value, Error>
    }

    private var entries: [String: Entry] = [:]
    private var inFlight: [String: InFlight] = [:]
    private let ttl: TimeInterval
    private let maxEntries: Int
    private let now: () -> Date

    init(ttl: TimeInterval = 600, maxEntries: Int = 64, now: @escaping () -> Date = Date.init) {
        self.ttl = ttl
        self.maxEntries = maxEntries
        self.now = now
    }

    func value(for key: String, load: @escaping @MainActor () async throws -> Value) async throws -> Value {
        if let entry = entries[key], now().timeIntervalSince(entry.storedAt) < ttl {
            return entry.value
        }
        if let existing = inFlight[key] {
            return try await existing.task.value
        }

        let token = UUID()
        let task = Task { @MainActor in try await load() }
        inFlight[key] = InFlight(id: token, task: task)
        do {
            let value = try await task.value
            guard inFlight[key]?.id == token else {
                throw CancellationError()
            }
            inFlight[key] = nil
            store(value, for: key)
            return value
        } catch {
            if inFlight[key]?.id == token {
                inFlight[key] = nil
            }
            throw error
        }
    }

    func clear() {
        entries.removeAll()
        let tasks = inFlight.values.map(\.task)
        inFlight.removeAll()
        for task in tasks { task.cancel() }
    }

    private func store(_ value: Value, for key: String) {
        entries[key] = Entry(value: value, storedAt: now())
        if entries.count > maxEntries {
            let overflow = entries.count - maxEntries
            let oldest = entries
                .sorted { $0.value.storedAt < $1.value.storedAt }
                .prefix(overflow)
            for (key, _) in oldest {
                entries.removeValue(forKey: key)
            }
        }
    }
}
