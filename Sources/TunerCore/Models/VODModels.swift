import Foundation

public struct CategoryItem: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public struct VODMovie: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let accountID: UUID
    public let streamID: Int
    public let name: String
    public let categoryID: String
    public let categoryName: String
    public let streamURL: URL
    public let posterURL: URL?
    public let rating: Double?
    public let year: String?
    public let containerExtension: String
    public let addedAt: Date?
    public let userAgent: String?
    public let directSourceURL: URL?

    public init(
        id: String,
        accountID: UUID,
        streamID: Int,
        name: String,
        categoryID: String,
        categoryName: String,
        streamURL: URL,
        posterURL: URL? = nil,
        rating: Double? = nil,
        year: String? = nil,
        containerExtension: String = "mp4",
        addedAt: Date? = nil,
        userAgent: String? = nil,
        directSourceURL: URL? = nil
    ) {
        self.id = id
        self.accountID = accountID
        self.streamID = streamID
        self.name = name
        self.categoryID = categoryID
        self.categoryName = categoryName.nilIfBlank ?? "Movies"
        self.streamURL = streamURL
        self.posterURL = posterURL
        self.rating = rating
        self.year = year?.nilIfBlank
        self.containerExtension = containerExtension.nilIfBlank ?? "mp4"
        self.addedAt = addedAt
        self.userAgent = userAgent?.nilIfBlank
        self.directSourceURL = directSourceURL
    }

    public func asPlayableItem() -> PlayableItem {
        let primary = directSourceURL ?? streamURL
        let fallbacks = directSourceURL != nil ? [streamURL] : nil
        return PlayableItem(
            id: id,
            accountID: accountID,
            title: name,
            subtitle: [year, categoryName].compactMap { $0 }.joined(separator: " · "),
            streamURL: primary,
            artworkURL: posterURL,
            kind: .movie,
            userAgent: userAgent,
            containerExtension: containerExtension,
            fallbackURLs: fallbacks
        )
    }
}

public struct VODMovieDetails: Sendable, Hashable {
    public let movie: VODMovie
    public let plot: String?
    public let cast: String?
    public let director: String?
    public let genre: String?
    public let releaseDate: String?
    public let duration: String?
    public let durationSeconds: TimeInterval?
    public let rating: Double?
    public let backdropURL: URL?
    public let containerExtension: String

    public init(
        movie: VODMovie,
        plot: String? = nil,
        cast: String? = nil,
        director: String? = nil,
        genre: String? = nil,
        releaseDate: String? = nil,
        duration: String? = nil,
        durationSeconds: TimeInterval? = nil,
        rating: Double? = nil,
        backdropURL: URL? = nil,
        containerExtension: String? = nil
    ) {
        self.movie = movie
        self.plot = plot?.nilIfBlank
        self.cast = cast?.nilIfBlank
        self.director = director?.nilIfBlank
        self.genre = genre?.nilIfBlank
        self.releaseDate = releaseDate?.nilIfBlank
        self.duration = duration?.nilIfBlank
        self.durationSeconds = durationSeconds
        self.rating = rating ?? movie.rating
        self.backdropURL = backdropURL
        self.containerExtension = containerExtension?.nilIfBlank ?? movie.containerExtension
    }
}

public struct VODSeries: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let accountID: UUID
    public let seriesID: Int
    public let name: String
    public let categoryID: String
    public let categoryName: String
    public let coverURL: URL?
    public let backdropURL: URL?
    public let plot: String?
    public let cast: String?
    public let director: String?
    public let genre: String?
    public let releaseDate: String?
    public let rating: Double?
    public let lastModified: Date?
    public let userAgent: String?

    public init(
        id: String,
        accountID: UUID,
        seriesID: Int,
        name: String,
        categoryID: String,
        categoryName: String,
        coverURL: URL? = nil,
        backdropURL: URL? = nil,
        plot: String? = nil,
        cast: String? = nil,
        director: String? = nil,
        genre: String? = nil,
        releaseDate: String? = nil,
        rating: Double? = nil,
        lastModified: Date? = nil,
        userAgent: String? = nil
    ) {
        self.id = id
        self.accountID = accountID
        self.seriesID = seriesID
        self.name = name
        self.categoryID = categoryID
        self.categoryName = categoryName.nilIfBlank ?? "Series"
        self.coverURL = coverURL
        self.backdropURL = backdropURL
        self.plot = plot?.nilIfBlank
        self.cast = cast?.nilIfBlank
        self.director = director?.nilIfBlank
        self.genre = genre?.nilIfBlank
        self.releaseDate = releaseDate?.nilIfBlank
        self.rating = rating
        self.lastModified = lastModified
        self.userAgent = userAgent?.nilIfBlank
    }
}

public struct VODEpisode: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let accountID: UUID
    public let episodeID: String
    public let seasonNumber: Int
    public let episodeNumber: Int
    public let title: String
    public let plot: String?
    public let duration: String?
    public let durationSeconds: TimeInterval?
    public let thumbnailURL: URL?
    public let streamURL: URL
    public let containerExtension: String
    public let userAgent: String?

    public init(
        id: String,
        accountID: UUID,
        episodeID: String,
        seasonNumber: Int,
        episodeNumber: Int,
        title: String,
        plot: String? = nil,
        duration: String? = nil,
        durationSeconds: TimeInterval? = nil,
        thumbnailURL: URL? = nil,
        streamURL: URL,
        containerExtension: String = "mp4",
        userAgent: String? = nil
    ) {
        self.id = id
        self.accountID = accountID
        self.episodeID = episodeID
        self.seasonNumber = seasonNumber
        self.episodeNumber = episodeNumber
        self.title = title
        self.plot = plot?.nilIfBlank
        self.duration = duration?.nilIfBlank
        self.durationSeconds = durationSeconds
        self.thumbnailURL = thumbnailURL
        self.streamURL = streamURL
        self.containerExtension = containerExtension.nilIfBlank ?? "mp4"
        self.userAgent = userAgent?.nilIfBlank
    }

    public var codeLabel: String {
        String(format: "S%02dE%02d", seasonNumber, episodeNumber)
    }

    public func asPlayableItem(seriesName: String, fallbackPoster: URL?, seriesID: String? = nil) -> PlayableItem {
        PlayableItem(
            id: id,
            accountID: accountID,
            title: "\(seriesName) · \(codeLabel)",
            subtitle: title,
            streamURL: streamURL,
            artworkURL: thumbnailURL ?? fallbackPoster,
            kind: .series,
            userAgent: userAgent,
            containerExtension: containerExtension,
            parentID: seriesID
        )
    }
}

public struct VODSeriesDetails: Sendable {
    public let series: VODSeries
    public let seasons: [Int: [VODEpisode]]

    public init(series: VODSeries, seasons: [Int: [VODEpisode]]) {
        self.series = series
        self.seasons = seasons
    }

    public var sortedSeasonNumbers: [Int] {
        seasons.keys.sorted()
    }

    public var allEpisodes: [VODEpisode] {
        sortedSeasonNumbers.flatMap { seasons[$0] ?? [] }
    }

    public func nextEpisode(after episode: VODEpisode) -> VODEpisode? {
        let flat = allEpisodes
        guard let idx = flat.firstIndex(where: { $0.id == episode.id }),
              idx + 1 < flat.count else {
            return nil
        }
        return flat[idx + 1]
    }

    public func previousEpisode(before episode: VODEpisode) -> VODEpisode? {
        let flat = allEpisodes
        guard let idx = flat.firstIndex(where: { $0.id == episode.id }),
              idx > 0 else {
            return nil
        }
        return flat[idx - 1]
    }
}

public extension Sequence where Element: Identifiable {
    /// De-duplicates elements by `id`, keeping the first occurrence and preserving order.
    func deduplicatedByID() -> [Element] {
        var seen = Set<Element.ID>()
        var result: [Element] = []
        for element in self where seen.insert(element.id).inserted {
            result.append(element)
        }
        return result
    }
}

public struct WatchHistoryEntry: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let item: PlayableItem
    public var watchedAt: Date
    public var playbackPosition: TimeInterval
    public var duration: TimeInterval

    public init(
        item: PlayableItem,
        watchedAt: Date = Date(),
        playbackPosition: TimeInterval = 0,
        duration: TimeInterval = 0
    ) {
        self.id = item.id
        self.item = item
        self.watchedAt = watchedAt
        self.playbackPosition = playbackPosition
        self.duration = duration
    }

    public var progress: Double {
        guard duration > 0 else { return 0 }
        return min(1.0, max(0.0, playbackPosition / duration))
    }

    public var canResume: Bool {
        !item.isLive && playbackPosition >= 15 && (duration == 0 || progress < 0.94)
    }

    public var isFinished: Bool {
        !item.isLive && duration > 0 && progress >= 0.94
    }

    public var remainingSeconds: TimeInterval {
        max(0, duration - playbackPosition)
    }
}
