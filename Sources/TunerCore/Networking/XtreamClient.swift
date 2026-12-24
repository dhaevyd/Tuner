import Foundation

public enum XtreamError: LocalizedError, Sendable {
    case invalidBaseURL
    case authenticationFailed(String)
    case httpError(Int)
    case decodingFailed(String)
    case emptyResponse

    public var errorDescription: String? {
        switch self {
        case .invalidBaseURL:
            return "Invalid Xtream Codes server URL. Example: http://provider.example:8080"
        case .authenticationFailed(let message):
            return message
        case .httpError(let code):
            return "Server returned HTTP \(code)."
        case .decodingFailed(let detail):
            return "Unexpected server response: \(detail)"
        case .emptyResponse:
            return "Server returned an empty response."
        }
    }
}

public struct XtreamCatalogSnapshot: Sendable {
    public let liveCategories: [CategoryItem]
    public let liveChannels: [LiveChannel]
    public let movieCategories: [CategoryItem]
    public let movies: [VODMovie]
    public let seriesCategories: [CategoryItem]
    public let series: [VODSeries]
    public let accountInfo: XtreamAccountInfo

    public init(
        liveCategories: [CategoryItem],
        liveChannels: [LiveChannel],
        movieCategories: [CategoryItem],
        movies: [VODMovie],
        seriesCategories: [CategoryItem],
        series: [VODSeries],
        accountInfo: XtreamAccountInfo
    ) {
        self.liveCategories = liveCategories
        self.liveChannels = liveChannels
        self.movieCategories = movieCategories
        self.movies = movies
        self.seriesCategories = seriesCategories
        self.series = series
        self.accountInfo = accountInfo
    }
}

public struct XtreamClient: Sendable {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    // MARK: - URL Builders

    public static func playerAPIURL(
        baseURL: URL,
        username: String,
        password: String,
        action: String? = nil,
        extraQuery: [String: String] = [:]
    ) -> URL? {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        var basePath = components.path
        while basePath.hasSuffix("/") { basePath.removeLast() }
        components.path = "\(basePath)/player_api.php"

        var items: [URLQueryItem] = [
            URLQueryItem(name: "username", value: username),
            URLQueryItem(name: "password", value: password)
        ]
        if let action {
            items.append(URLQueryItem(name: "action", value: action))
        }
        for (key, value) in extraQuery.sorted(by: { $0.key < $1.key }) {
            items.append(URLQueryItem(name: key, value: value))
        }
        components.queryItems = items
        return components.url
    }

    public static func xmltvURL(baseURL: URL, username: String, password: String) -> URL? {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        var basePath = components.path
        while basePath.hasSuffix("/") { basePath.removeLast() }
        components.path = "\(basePath)/xmltv.php"
        components.queryItems = [
            URLQueryItem(name: "username", value: username),
            URLQueryItem(name: "password", value: password)
        ]
        return components.url
    }

    public static func liveStreamURL(
        baseURL: URL,
        username: String,
        password: String,
        streamID: Int,
        format: XtreamStreamFormat
    ) -> URL? {
        let base = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let user = encodePathComponent(username)
        let pass = encodePathComponent(password)
        return URL(string: "\(base)/live/\(user)/\(pass)/\(streamID).\(format.rawValue)")
    }

    /// Generates ordered deduplicated URL candidates matching how mature Xtream apps recover from 403/404.
    public static func liveStreamCandidates(
        baseURL: URL,
        alternateBaseURL: URL? = nil,
        username: String,
        password: String,
        streamID: Int,
        preferredFormat: XtreamStreamFormat,
        directSource: String? = nil
    ) -> [URL] {
        var candidates: [URL] = []
        func appendUnique(_ url: URL?) {
            guard let url, !candidates.contains(url) else { return }
            candidates.append(url)
        }

        if let rawDirect = directSource?.nilIfBlank,
           let directURL = URL(string: rawDirect),
           let scheme = directURL.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            appendUnique(directURL)
        }

        let user = encodePathComponent(username)
        let pass = encodePathComponent(password)
        let secondaryFormat: XtreamStreamFormat = preferredFormat == .m3u8 ? .ts : .m3u8
        let bases = [baseURL] + (alternateBaseURL.map { [$0] } ?? [])

        for root in bases {
            let base = root.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            // Standard Xtream /live/ paths + Jellyfin.Xtream no-/live/ paths
            appendUnique(URL(string: "\(base)/\(user)/\(pass)/\(streamID).\(preferredFormat.rawValue)"))
            appendUnique(URL(string: "\(base)/\(user)/\(pass)/\(streamID).\(secondaryFormat.rawValue)"))
            appendUnique(URL(string: "\(base)/\(user)/\(pass)/\(streamID)"))
            appendUnique(URL(string: "\(base)/live/\(user)/\(pass)/\(streamID).\(preferredFormat.rawValue)"))
            appendUnique(URL(string: "\(base)/live/\(user)/\(pass)/\(streamID).\(secondaryFormat.rawValue)"))
        }
        return candidates
    }

    public static func movieStreamURL(
        baseURL: URL,
        username: String,
        password: String,
        streamID: Int,
        containerExtension: String
    ) -> URL? {
        let base = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let user = encodePathComponent(username)
        let pass = encodePathComponent(password)
        let ext = cleanExtension(containerExtension, fallback: "mp4")
        return URL(string: "\(base)/movie/\(user)/\(pass)/\(streamID).\(ext)")
    }

    public static func seriesEpisodeURL(
        baseURL: URL,
        username: String,
        password: String,
        episodeID: String,
        containerExtension: String
    ) -> URL? {
        let base = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let user = encodePathComponent(username)
        let pass = encodePathComponent(password)
        let ext = cleanExtension(containerExtension, fallback: "mp4")
        return URL(string: "\(base)/series/\(user)/\(pass)/\(episodeID).\(ext)")
    }

    /// Xtream Codes catch-up / timeshift format:
    /// `{base}/timeshift/{username}/{password}/{duration_minutes}/{YYYY-MM-DD:HH-mm}/{stream_id}.{ext}`
    public static func timeshiftURL(
        baseURL: URL,
        username: String,
        password: String,
        streamID: Int,
        start: Date,
        durationMinutes: Int,
        format: XtreamStreamFormat,
        serverTimezoneIdentifier: String? = nil
    ) -> URL? {
        let base = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let user = encodePathComponent(username)
        let pass = encodePathComponent(password)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd:HH-mm"
        if let tzID = serverTimezoneIdentifier, let tz = TimeZone(identifier: tzID) {
            formatter.timeZone = tz
        } else {
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
        }

        let startString = formatter.string(from: start)
        let mins = max(1, durationMinutes)
        return URL(string: "\(base)/timeshift/\(user)/\(pass)/\(mins)/\(startString)/\(streamID).\(format.rawValue)")
    }

    private static func encodePathComponent(_ raw: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%")
        return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
    }

    private static func cleanExtension(_ ext: String, fallback: String) -> String {
        ext.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased().nilIfBlank ?? fallback
    }

    // MARK: - API Calls

    public func authenticate(
        baseURL: URL,
        username: String,
        password: String,
        userAgent: String? = nil
    ) async throws -> XtreamAccountInfo {
        guard let url = Self.playerAPIURL(baseURL: baseURL, username: username, password: password) else {
            throw XtreamError.invalidBaseURL
        }
        let data = try await fetchData(url: url, userAgent: userAgent, timeout: 20)
        let response = try decode(XtreamAuthResponse.self, from: data)
        guard let userInfo = response.userInfo, userInfo.auth == 1 else {
            let reason = response.userInfo?.message?.nilIfBlank
                ?? "Authentication failed. Check your server URL, username, and password."
            throw XtreamError.authenticationFailed(reason)
        }
        let expiration = userInfo.expDate
            .flatMap { TimeInterval($0) }
            .flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }

        return XtreamAccountInfo(
            username: userInfo.username ?? username,
            status: userInfo.status ?? "Unknown",
            expirationDate: expiration,
            isTrial: userInfo.isTrial == "1",
            activeConnections: Int(userInfo.activeCons ?? "0") ?? 0,
            maxConnections: max(1, Int(userInfo.maxConnections ?? "1") ?? 1),
            allowedFormats: userInfo.allowedOutputFormats ?? [],
            serverTimezone: response.serverInfo?.timezone,
            serverURL: response.serverInfo?.url,
            serverProtocol: response.serverInfo?.serverProtocol,
            serverPort: response.serverInfo?.port,
            serverHTTPSPort: response.serverInfo?.httpsPort
        )
    }

    public func fetchFullCatalog(
        account: XtreamAccount,
        password: String,
        defaultFormat: XtreamStreamFormat,
        defaultUserAgent: String?
    ) async throws -> XtreamCatalogSnapshot {
        guard let baseURL = account.baseURL else {
            throw XtreamError.invalidBaseURL
        }
        let ua = account.userAgent ?? defaultUserAgent
        let requestedFormat = account.effectiveFormat(defaultFormat: defaultFormat)

        let info = try await authenticate(
            baseURL: baseURL,
            username: account.username,
            password: password,
            userAgent: ua
        )
        let effectiveFormat = info.preferredLiveFormat(requested: requestedFormat)
        let alternateBase = info.alternateStreamBaseURL(comparing: baseURL)

        async let liveTask = fetchLiveCatalog(
            accountID: account.id,
            baseURL: baseURL,
            alternateBaseURL: alternateBase,
            username: account.username,
            password: password,
            format: effectiveFormat,
            userAgent: ua
        )
        async let vodTask = fetchVODCatalog(
            accountID: account.id,
            baseURL: baseURL,
            username: account.username,
            password: password,
            userAgent: ua
        )
        async let seriesTask = fetchSeriesCatalog(
            accountID: account.id,
            baseURL: baseURL,
            username: account.username,
            password: password,
            userAgent: ua
        )

        let (liveCats, liveChannels) = try await liveTask
        let (movieCats, movies) = (try? await vodTask) ?? ([], [])
        let (seriesCats, series) = (try? await seriesTask) ?? ([], [])

        return XtreamCatalogSnapshot(
            liveCategories: liveCats,
            liveChannels: liveChannels,
            movieCategories: movieCats,
            movies: movies,
            seriesCategories: seriesCats,
            series: series,
            accountInfo: info
        )
    }

    public func fetchLiveCatalog(
        accountID: UUID,
        baseURL: URL,
        alternateBaseURL: URL? = nil,
        username: String,
        password: String,
        format: XtreamStreamFormat,
        userAgent: String? = nil
    ) async throws -> ([CategoryItem], [LiveChannel]) {
        async let catData = fetchAction(
            baseURL: baseURL, username: username, password: password,
            action: "get_live_categories", userAgent: userAgent
        )
        async let streamData = fetchAction(
            baseURL: baseURL, username: username, password: password,
            action: "get_live_streams", userAgent: userAgent
        )

        let rawCats = (try? decode([XtreamCategoryDTO].self, from: await catData)) ?? []
        let categories = rawCats
            .map { CategoryItem(id: $0.categoryID, name: $0.categoryName) }
            .deduplicatedByID()
        let categoryMap = Dictionary(
            categories.map { ($0.id, $0.name) },
            uniquingKeysWith: { first, _ in first }
        )

        let rawStreams = try decode([XtreamLiveStreamDTO].self, from: await streamData)
        let channels = rawStreams.compactMap { dto -> LiveChannel? in
            let candidates = Self.liveStreamCandidates(
                baseURL: baseURL,
                alternateBaseURL: alternateBaseURL,
                username: username,
                password: password,
                streamID: dto.streamID,
                preferredFormat: format,
                directSource: dto.directSource
            )
            guard let primaryURL = candidates.first else { return nil }
            let directURL = dto.directSource?.nilIfBlank.flatMap { URL(string: $0) }
            let fallbacks = candidates.count > 1 ? Array(candidates.dropFirst()) : nil

            let catID = dto.categoryID ?? "0"
            let catName = categoryMap[catID] ?? "Live TV"
            return LiveChannel(
                id: "\(accountID.uuidString)-live-\(dto.streamID)",
                accountID: accountID,
                streamID: dto.streamID,
                name: dto.name,
                categoryID: catID,
                categoryName: catName,
                streamURL: primaryURL,
                logoURL: dto.streamIcon?.nilIfBlank.flatMap { URL(string: $0) },
                epgChannelID: dto.epgChannelID,
                channelNumber: dto.num,
                hasArchive: (dto.tvArchive ?? 0) > 0,
                archiveDays: dto.tvArchiveDuration ?? 0,
                userAgent: userAgent,
                addedAt: dto.added.flatMap { TimeInterval($0) }.map { Date(timeIntervalSince1970: $0) },
                directSourceURL: directURL,
                fallbackURLs: fallbacks
            )
        }
        .deduplicatedByID()
        return (categories, channels)
    }

    public func fetchVODCatalog(
        accountID: UUID,
        baseURL: URL,
        username: String,
        password: String,
        userAgent: String? = nil
    ) async throws -> ([CategoryItem], [VODMovie]) {
        async let catData = fetchAction(
            baseURL: baseURL, username: username, password: password,
            action: "get_vod_categories", userAgent: userAgent
        )
        async let streamData = fetchAction(
            baseURL: baseURL, username: username, password: password,
            action: "get_vod_streams", userAgent: userAgent
        )

        let rawCats = (try? decode([XtreamCategoryDTO].self, from: await catData)) ?? []
        let categories = rawCats
            .map { CategoryItem(id: $0.categoryID, name: $0.categoryName) }
            .deduplicatedByID()
        let categoryMap = Dictionary(
            categories.map { ($0.id, $0.name) },
            uniquingKeysWith: { first, _ in first }
        )

        let rawMovies = try decode([XtreamVODStreamDTO].self, from: await streamData)
        let movies = rawMovies.compactMap { dto -> VODMovie? in
            let ext = dto.containerExtension?.nilIfBlank ?? "mp4"
            guard let url = Self.movieStreamURL(
                baseURL: baseURL,
                username: username,
                password: password,
                streamID: dto.streamID,
                containerExtension: ext
            ) else { return nil }

            let catID = dto.categoryID ?? "0"
            return VODMovie(
                id: "\(accountID.uuidString)-vod-\(dto.streamID)",
                accountID: accountID,
                streamID: dto.streamID,
                name: dto.name,
                categoryID: catID,
                categoryName: categoryMap[catID] ?? "Movies",
                streamURL: url,
                posterURL: dto.streamIcon?.nilIfBlank.flatMap { URL(string: $0) },
                rating: normalizedRating(raw5: dto.rating5Based, raw10: dto.ratingValue),
                year: dto.year,
                containerExtension: ext,
                addedAt: dto.added.flatMap { TimeInterval($0) }.map { Date(timeIntervalSince1970: $0) },
                userAgent: userAgent,
                directSourceURL: dto.directSource?.nilIfBlank.flatMap { URL(string: $0) }
            )
        }
        .deduplicatedByID()
        return (categories, movies)
    }

    public func fetchVODDetails(
        movie: VODMovie,
        baseURL: URL,
        username: String,
        password: String,
        userAgent: String? = nil
    ) async throws -> VODMovieDetails {
        let data = try await fetchAction(
            baseURL: baseURL,
            username: username,
            password: password,
            action: "get_vod_info",
            extraQuery: ["vod_id": String(movie.streamID)],
            userAgent: userAgent
        )
        let dto = try decode(XtreamVODInfoResponse.self, from: data)
        let info = dto.info
        let backdrop = info?.backdropPath?.first?.nilIfBlank.flatMap { URL(string: $0) }
        return VODMovieDetails(
            movie: movie,
            plot: info?.plot ?? info?.description,
            cast: info?.cast ?? info?.actors,
            director: info?.director,
            genre: info?.genre,
            releaseDate: info?.releaseDate,
            duration: info?.duration,
            durationSeconds: info?.durationSecs.map { TimeInterval($0) },
            rating: normalizedRating(raw5: info?.rating5Based, raw10: info?.rating),
            backdropURL: backdrop,
            containerExtension: dto.movieData?.containerExtension
        )
    }

    public func fetchSeriesCatalog(
        accountID: UUID,
        baseURL: URL,
        username: String,
        password: String,
        userAgent: String? = nil
    ) async throws -> ([CategoryItem], [VODSeries]) {
        async let catData = fetchAction(
            baseURL: baseURL, username: username, password: password,
            action: "get_series_categories", userAgent: userAgent
        )
        async let seriesData = fetchAction(
            baseURL: baseURL, username: username, password: password,
            action: "get_series", userAgent: userAgent
        )

        let rawCats = (try? decode([XtreamCategoryDTO].self, from: await catData)) ?? []
        let categories = rawCats
            .map { CategoryItem(id: $0.categoryID, name: $0.categoryName) }
            .deduplicatedByID()
        let categoryMap = Dictionary(
            categories.map { ($0.id, $0.name) },
            uniquingKeysWith: { first, _ in first }
        )

        let rawSeries = try decode([XtreamSeriesDTO].self, from: await seriesData)
        let series = rawSeries.map { dto in
            let catID = dto.categoryID ?? "0"
            return VODSeries(
                id: "\(accountID.uuidString)-series-\(dto.seriesID)",
                accountID: accountID,
                seriesID: dto.seriesID,
                name: dto.name,
                categoryID: catID,
                categoryName: categoryMap[catID] ?? "Series",
                coverURL: dto.cover?.nilIfBlank.flatMap { URL(string: $0) },
                backdropURL: dto.backdropPath?.first?.nilIfBlank.flatMap { URL(string: $0) },
                plot: dto.plot,
                cast: dto.cast,
                director: dto.director,
                genre: dto.genre,
                releaseDate: dto.releaseDate,
                rating: normalizedRating(raw5: dto.rating5Based, raw10: dto.ratingValue),
                lastModified: dto.lastModified.flatMap { TimeInterval($0) }.map { Date(timeIntervalSince1970: $0) },
                userAgent: userAgent
            )
        }
        .deduplicatedByID()
        return (categories, series)
    }

    public func fetchSeriesDetails(
        series: VODSeries,
        baseURL: URL,
        username: String,
        password: String,
        userAgent: String? = nil
    ) async throws -> VODSeriesDetails {
        let data = try await fetchAction(
            baseURL: baseURL,
            username: username,
            password: password,
            action: "get_series_info",
            extraQuery: ["series_id": String(series.seriesID)],
            userAgent: userAgent
        )
        let dto = try decode(XtreamSeriesInfoResponse.self, from: data)
        var seasons: [Int: [VODEpisode]] = [:]
        var seenEpisodeIDs = Set<String>()

        for (seasonKey, rawEpisodes) in (dto.episodes ?? [:]).sorted(by: { $0.key < $1.key }) {
            let fallbackSeason = Int(seasonKey) ?? 1
            let mapped = rawEpisodes.compactMap { ep -> VODEpisode? in
                let ext = ep.containerExtension?.nilIfBlank ?? "mp4"
                guard let url = Self.seriesEpisodeURL(
                    baseURL: baseURL,
                    username: username,
                    password: password,
                    episodeID: ep.id,
                    containerExtension: ext
                ) else { return nil }

                return VODEpisode(
                    id: "\(series.accountID.uuidString)-ep-\(ep.id)",
                    accountID: series.accountID,
                    episodeID: ep.id,
                    seasonNumber: ep.season ?? fallbackSeason,
                    episodeNumber: ep.episodeNum ?? 0,
                    title: ep.title?.nilIfBlank ?? "Episode \(ep.episodeNum ?? 0)",
                    plot: ep.info?.plot,
                    duration: ep.info?.duration,
                    durationSeconds: ep.info?.durationSecs.map { TimeInterval($0) },
                    thumbnailURL: ep.info?.movieImage?.nilIfBlank.flatMap { URL(string: $0) },
                    streamURL: url,
                    containerExtension: ext,
                    userAgent: userAgent
                )
            }
            .deduplicatedByID()
            .sorted { $0.episodeNumber < $1.episodeNumber }
            .filter { seenEpisodeIDs.insert($0.id).inserted }

            if !mapped.isEmpty {
                seasons[fallbackSeason] = mapped
            }
        }

        return VODSeriesDetails(series: series, seasons: seasons)
    }

    /// Fast per-channel Now/Next + upcoming schedule (`get_short_epg`).
    public func fetchShortEPG(
        channel: LiveChannel,
        baseURL: URL,
        username: String,
        password: String,
        limit: Int = 12,
        userAgent: String? = nil
    ) async throws -> [EPGProgram] {
        try await fetchChannelEPGAction(
            action: "get_short_epg",
            channel: channel,
            baseURL: baseURL,
            username: username,
            password: password,
            extraQuery: ["limit": String(limit)],
            userAgent: userAgent
        )
    }

    /// Full per-channel schedule including past archive/catch-up programmes (`get_simple_data_table`).
    public func fetchChannelSchedule(
        channel: LiveChannel,
        baseURL: URL,
        username: String,
        password: String,
        userAgent: String? = nil
    ) async throws -> [EPGProgram] {
        try await fetchChannelEPGAction(
            action: "get_simple_data_table",
            channel: channel,
            baseURL: baseURL,
            username: username,
            password: password,
            extraQuery: [:],
            userAgent: userAgent
        )
    }

    public func fetchXMLTV(
        baseURL: URL,
        username: String,
        password: String,
        userAgent: String? = nil
    ) async throws -> EPGDatabase {
        guard let url = Self.xmltvURL(baseURL: baseURL, username: username, password: password) else {
            throw XtreamError.invalidBaseURL
        }
        let data = try await fetchData(url: url, userAgent: userAgent, timeout: 60)
        return try await Task.detached(priority: .utility) {
            try XMLTVParser.parse(data: data)
        }.value
    }

    // MARK: - Helpers

    private func fetchChannelEPGAction(
        action: String,
        channel: LiveChannel,
        baseURL: URL,
        username: String,
        password: String,
        extraQuery: [String: String],
        userAgent: String?
    ) async throws -> [EPGProgram] {
        var query = extraQuery
        query["stream_id"] = String(channel.streamID)
        let data = try await fetchAction(
            baseURL: baseURL,
            username: username,
            password: password,
            action: action,
            extraQuery: query,
            userAgent: userAgent
        )
        let response = try decode(XtreamEPGResponse.self, from: data)
        let listings = response.epgListings ?? []
        let epgChannelKey = channel.epgChannelID ?? String(channel.streamID)

        return listings.compactMap { item in
            guard let start = item.resolvedStart else { return nil }
            let end = item.resolvedEnd ?? start.addingTimeInterval(3600)
            return EPGProgram(
                id: "\(epgChannelKey)|\(Int64(start.timeIntervalSince1970))|\(item.id ?? "")",
                channelID: epgChannelKey,
                title: item.title.decodedBase64IfPossible,
                description: item.description?.decodedBase64IfPossible,
                start: start,
                end: end,
                hasArchive: item.hasArchive == 1
            )
        }
        .sorted { $0.start < $1.start }
    }

    private func fetchAction(
        baseURL: URL,
        username: String,
        password: String,
        action: String,
        extraQuery: [String: String] = [:],
        userAgent: String?
    ) async throws -> Data {
        guard let url = Self.playerAPIURL(
            baseURL: baseURL,
            username: username,
            password: password,
            action: action,
            extraQuery: extraQuery
        ) else {
            throw XtreamError.invalidBaseURL
        }
        return try await fetchData(url: url, userAgent: userAgent, timeout: 40)
    }

    private func fetchData(url: URL, userAgent: String?, timeout: TimeInterval) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        if let ua = userAgent?.nilIfBlank {
            request.setValue(ua, forHTTPHeaderField: "User-Agent")
        }
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw XtreamError.httpError(http.statusCode)
        }
        guard !data.isEmpty else {
            throw XtreamError.emptyResponse
        }
        return data
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw XtreamError.decodingFailed(error.localizedDescription)
        }
    }

    private func normalizedRating(raw5: Double?, raw10: Double?) -> Double? {
        if let r10 = raw10, r10 > 0 { return min(10, r10) }
        if let r5 = raw5, r5 > 0 { return min(10, r5 * 2) }
        return nil
    }
}

// MARK: - Flexible JSON Helpers

private struct FlexibleString: Decodable {
    let value: String

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let s = try? container.decode(String.self) {
            value = s
        } else if let i = try? container.decode(Int.self) {
            value = String(i)
        } else if let d = try? container.decode(Double.self) {
            value = String(d)
        } else {
            value = ""
        }
    }
}

private struct FlexibleInt: Decodable {
    let value: Int

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let i = try? container.decode(Int.self) {
            value = i
        } else if let s = try? container.decode(String.self), let parsed = Int(s) {
            value = parsed
        } else if let d = try? container.decode(Double.self) {
            value = Int(d)
        } else {
            value = 0
        }
    }
}

private struct FlexibleDouble: Decodable {
    let value: Double?

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let d = try? container.decode(Double.self) {
            value = d
        } else if let s = try? container.decode(String.self) {
            value = Double(s)
        } else if let i = try? container.decode(Int.self) {
            value = Double(i)
        } else {
            value = nil
        }
    }
}

// MARK: - DTOs

private struct XtreamAuthResponse: Decodable {
    let userInfo: UserInfo?
    let serverInfo: ServerInfo?

    enum CodingKeys: String, CodingKey {
        case userInfo = "user_info"
        case serverInfo = "server_info"
    }

    struct UserInfo: Decodable {
        let username: String?
        let message: String?
        let auth: Int?
        let status: String?
        let expDate: String?
        let isTrial: String?
        let activeCons: String?
        let maxConnections: String?
        let allowedOutputFormats: [String]?

        enum CodingKeys: String, CodingKey {
            case username, message, auth, status
            case expDate = "exp_date"
            case isTrial = "is_trial"
            case activeCons = "active_cons"
            case maxConnections = "max_connections"
            case allowedOutputFormats = "allowed_output_formats"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            username = try? c.decode(String.self, forKey: .username)
            message = try? c.decode(String.self, forKey: .message)
            auth = (try? c.decode(FlexibleInt.self, forKey: .auth))?.value
            status = try? c.decode(String.self, forKey: .status)
            expDate = (try? c.decode(FlexibleString.self, forKey: .expDate))?.value
            isTrial = (try? c.decode(FlexibleString.self, forKey: .isTrial))?.value
            activeCons = (try? c.decode(FlexibleString.self, forKey: .activeCons))?.value
            maxConnections = (try? c.decode(FlexibleString.self, forKey: .maxConnections))?.value
            allowedOutputFormats = try? c.decode([String].self, forKey: .allowedOutputFormats)
        }
    }

    struct ServerInfo: Decodable {
        let url: String?
        let timezone: String?
        let serverProtocol: String?
        let port: String?
        let httpsPort: String?

        enum CodingKeys: String, CodingKey {
            case url, timezone, port
            case serverProtocol = "server_protocol"
            case httpsPort = "https_port"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            url = try? c.decode(String.self, forKey: .url)
            timezone = try? c.decode(String.self, forKey: .timezone)
            serverProtocol = try? c.decode(String.self, forKey: .serverProtocol)
            port = (try? c.decode(FlexibleString.self, forKey: .port))?.value
            httpsPort = (try? c.decode(FlexibleString.self, forKey: .httpsPort))?.value
        }
    }
}

private struct XtreamCategoryDTO: Decodable {
    let categoryID: String
    let categoryName: String

    enum CodingKeys: String, CodingKey {
        case categoryID = "category_id"
        case categoryName = "category_name"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        categoryID = (try? c.decode(FlexibleString.self, forKey: .categoryID))?.value ?? ""
        categoryName = (try? c.decode(String.self, forKey: .categoryName)) ?? "Uncategorized"
    }
}

private struct XtreamLiveStreamDTO: Decodable {
    let num: Int?
    let name: String
    let streamID: Int
    let streamIcon: String?
    let epgChannelID: String?
    let categoryID: String?
    let tvArchive: Int?
    let tvArchiveDuration: Int?
    let added: String?
    let directSource: String?

    enum CodingKeys: String, CodingKey {
        case num, name, added
        case streamID = "stream_id"
        case streamIcon = "stream_icon"
        case epgChannelID = "epg_channel_id"
        case categoryID = "category_id"
        case tvArchive = "tv_archive"
        case tvArchiveDuration = "tv_archive_duration"
        case directSource = "direct_source"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        num = (try? c.decode(FlexibleInt.self, forKey: .num))?.value
        name = (try? c.decode(String.self, forKey: .name)) ?? "Channel"
        streamID = (try? c.decode(FlexibleInt.self, forKey: .streamID))?.value ?? 0
        streamIcon = try? c.decode(String.self, forKey: .streamIcon)
        epgChannelID = try? c.decode(String.self, forKey: .epgChannelID)
        categoryID = (try? c.decode(FlexibleString.self, forKey: .categoryID))?.value
        tvArchive = (try? c.decode(FlexibleInt.self, forKey: .tvArchive))?.value
        tvArchiveDuration = (try? c.decode(FlexibleInt.self, forKey: .tvArchiveDuration))?.value
        added = (try? c.decode(FlexibleString.self, forKey: .added))?.value
        directSource = try? c.decode(String.self, forKey: .directSource)
    }
}

private struct XtreamVODStreamDTO: Decodable {
    let name: String
    let streamID: Int
    let streamIcon: String?
    let categoryID: String?
    let containerExtension: String?
    let ratingValue: Double?
    let rating5Based: Double?
    let year: String?
    let added: String?
    let directSource: String?

    enum CodingKeys: String, CodingKey {
        case name, year, added
        case streamID = "stream_id"
        case streamIcon = "stream_icon"
        case categoryID = "category_id"
        case containerExtension = "container_extension"
        case ratingValue = "rating"
        case rating5Based = "rating_5based"
        case directSource = "direct_source"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = (try? c.decode(String.self, forKey: .name)) ?? "Movie"
        streamID = (try? c.decode(FlexibleInt.self, forKey: .streamID))?.value ?? 0
        streamIcon = try? c.decode(String.self, forKey: .streamIcon)
        categoryID = (try? c.decode(FlexibleString.self, forKey: .categoryID))?.value
        containerExtension = try? c.decode(String.self, forKey: .containerExtension)
        ratingValue = (try? c.decode(FlexibleDouble.self, forKey: .ratingValue))?.value
        rating5Based = (try? c.decode(FlexibleDouble.self, forKey: .rating5Based))?.value
        year = (try? c.decode(FlexibleString.self, forKey: .year))?.value
        added = (try? c.decode(FlexibleString.self, forKey: .added))?.value
        directSource = try? c.decode(String.self, forKey: .directSource)
    }
}

private struct XtreamVODInfoResponse: Decodable {
    let info: Info?
    let movieData: MovieData?

    enum CodingKeys: String, CodingKey {
        case info
        case movieData = "movie_data"
    }

    struct Info: Decodable {
        let plot: String?
        let description: String?
        let cast: String?
        let actors: String?
        let director: String?
        let genre: String?
        let releaseDate: String?
        let duration: String?
        let durationSecs: Int?
        let rating: Double?
        let rating5Based: Double?
        let backdropPath: [String]?

        enum CodingKeys: String, CodingKey {
            case plot, description, cast, actors, director, genre, duration, rating
            case releaseDate = "releasedate"
            case durationSecs = "duration_secs"
            case rating5Based = "rating_5based"
            case backdropPath = "backdrop_path"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            plot = try? c.decode(String.self, forKey: .plot)
            description = try? c.decode(String.self, forKey: .description)
            cast = try? c.decode(String.self, forKey: .cast)
            actors = try? c.decode(String.self, forKey: .actors)
            director = try? c.decode(String.self, forKey: .director)
            genre = try? c.decode(String.self, forKey: .genre)
            releaseDate = try? c.decode(String.self, forKey: .releaseDate)
            duration = try? c.decode(String.self, forKey: .duration)
            durationSecs = (try? c.decode(FlexibleInt.self, forKey: .durationSecs))?.value
            rating = (try? c.decode(FlexibleDouble.self, forKey: .rating))?.value
            rating5Based = (try? c.decode(FlexibleDouble.self, forKey: .rating5Based))?.value
            backdropPath = try? c.decode([String].self, forKey: .backdropPath)
        }
    }

    struct MovieData: Decodable {
        let containerExtension: String?

        enum CodingKeys: String, CodingKey {
            case containerExtension = "container_extension"
        }
    }
}

private struct XtreamSeriesDTO: Decodable {
    let seriesID: Int
    let name: String
    let cover: String?
    let backdropPath: [String]?
    let plot: String?
    let cast: String?
    let director: String?
    let genre: String?
    let releaseDate: String?
    let categoryID: String?
    let ratingValue: Double?
    let rating5Based: Double?
    let lastModified: String?

    enum CodingKeys: String, CodingKey {
        case name, cover, plot, cast, director, genre
        case seriesID = "series_id"
        case backdropPath = "backdrop_path"
        case releaseDate = "releaseDate"
        case categoryID = "category_id"
        case ratingValue = "rating"
        case rating5Based = "rating_5based"
        case lastModified = "last_modified"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seriesID = (try? c.decode(FlexibleInt.self, forKey: .seriesID))?.value ?? 0
        name = (try? c.decode(String.self, forKey: .name)) ?? "Series"
        cover = try? c.decode(String.self, forKey: .cover)
        backdropPath = try? c.decode([String].self, forKey: .backdropPath)
        plot = try? c.decode(String.self, forKey: .plot)
        cast = try? c.decode(String.self, forKey: .cast)
        director = try? c.decode(String.self, forKey: .director)
        genre = try? c.decode(String.self, forKey: .genre)
        releaseDate = try? c.decode(String.self, forKey: .releaseDate)
        categoryID = (try? c.decode(FlexibleString.self, forKey: .categoryID))?.value
        ratingValue = (try? c.decode(FlexibleDouble.self, forKey: .ratingValue))?.value
        rating5Based = (try? c.decode(FlexibleDouble.self, forKey: .rating5Based))?.value
        lastModified = (try? c.decode(FlexibleString.self, forKey: .lastModified))?.value
    }
}

private struct XtreamSeriesInfoResponse: Decodable {
    let episodes: [String: [EpisodeDTO]]?

    struct EpisodeDTO: Decodable {
        let id: String
        let episodeNum: Int?
        let title: String?
        let containerExtension: String?
        let season: Int?
        let info: EpisodeInfo?

        enum CodingKeys: String, CodingKey {
            case id, title, season, info
            case episodeNum = "episode_num"
            case containerExtension = "container_extension"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = (try? c.decode(FlexibleString.self, forKey: .id))?.value ?? ""
            episodeNum = (try? c.decode(FlexibleInt.self, forKey: .episodeNum))?.value
            title = try? c.decode(String.self, forKey: .title)
            containerExtension = try? c.decode(String.self, forKey: .containerExtension)
            season = (try? c.decode(FlexibleInt.self, forKey: .season))?.value
            info = try? c.decode(EpisodeInfo.self, forKey: .info)
        }
    }

    struct EpisodeInfo: Decodable {
        let plot: String?
        let duration: String?
        let durationSecs: Int?
        let movieImage: String?

        enum CodingKeys: String, CodingKey {
            case plot, duration
            case durationSecs = "duration_secs"
            case movieImage = "movie_image"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            plot = try? c.decode(String.self, forKey: .plot)
            duration = try? c.decode(String.self, forKey: .duration)
            durationSecs = (try? c.decode(FlexibleInt.self, forKey: .durationSecs))?.value
            movieImage = try? c.decode(String.self, forKey: .movieImage)
        }
    }
}

private struct XtreamEPGResponse: Decodable {
    let epgListings: [Listing]?

    enum CodingKeys: String, CodingKey {
        case epgListings = "epg_listings"
    }

    struct Listing: Decodable {
        let id: String?
        let title: String
        let description: String?
        let start: String?
        let end: String?
        let startTimestamp: TimeInterval?
        let stopTimestamp: TimeInterval?
        let hasArchive: Int?

        enum CodingKeys: String, CodingKey {
            case id, title, description, start, end
            case startTimestamp = "start_timestamp"
            case stopTimestamp = "stop_timestamp"
            case hasArchive = "has_archive"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = (try? c.decode(FlexibleString.self, forKey: .id))?.value
            title = (try? c.decode(String.self, forKey: .title)) ?? "Untitled"
            description = try? c.decode(String.self, forKey: .description)
            start = try? c.decode(String.self, forKey: .start)
            end = try? c.decode(String.self, forKey: .end)
            startTimestamp = (try? c.decode(FlexibleDouble.self, forKey: .startTimestamp))?.value
            stopTimestamp = (try? c.decode(FlexibleDouble.self, forKey: .stopTimestamp))?.value
            hasArchive = (try? c.decode(FlexibleInt.self, forKey: .hasArchive))?.value
        }

        var resolvedStart: Date? {
            if let ts = startTimestamp, ts > 0 { return Date(timeIntervalSince1970: ts) }
            guard let start else { return nil }
            return Self.parseDateString(start)
        }

        var resolvedEnd: Date? {
            if let ts = stopTimestamp, ts > 0 { return Date(timeIntervalSince1970: ts) }
            guard let end else { return nil }
            return Self.parseDateString(end)
        }

        private static func parseDateString(_ raw: String) -> Date? {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            return formatter.date(from: raw)
        }
    }
}
