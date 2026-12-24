import Foundation
import XCTest
@testable import TunerCore

final class DeduplicationTests: XCTestCase {
    func testCategoriesKeepFirstOccurrenceAndOrder() {
        let categories = [
            CategoryItem(id: "2", name: "Second"),
            CategoryItem(id: "1", name: "First"),
            CategoryItem(id: "2", name: "Duplicate Second"),
            CategoryItem(id: "3", name: "Third"),
            CategoryItem(id: "1", name: "Duplicate First")
        ]

        let deduped = categories.deduplicatedByID()
        XCTAssertEqual(deduped.map(\.id), ["2", "1", "3"])
        XCTAssertEqual(deduped.map(\.name), ["Second", "First", "Third"])
    }

    func testLiveChannelsMoviesSeriesAndEpisodesDeduplicateByID() {
        let accountID = UUID()
        let streamURL = URL(string: "http://example.com/stream.mp4")!

        let channel = LiveChannel(
            id: "ch1",
            accountID: accountID,
            streamID: 1,
            name: "Channel",
            categoryID: "1",
            categoryName: "News",
            streamURL: streamURL
        )
        let duplicateChannel = LiveChannel(
            id: "ch1",
            accountID: accountID,
            streamID: 1,
            name: "Duplicate Channel",
            categoryID: "1",
            categoryName: "News",
            streamURL: streamURL
        )
        XCTAssertEqual([channel, duplicateChannel].deduplicatedByID().map(\.name), ["Channel"])

        let movie = VODMovie(
            id: "m1",
            accountID: accountID,
            streamID: 10,
            name: "Movie",
            categoryID: "1",
            categoryName: "Action",
            streamURL: streamURL
        )
        let duplicateMovie = VODMovie(
            id: "m1",
            accountID: accountID,
            streamID: 10,
            name: "Duplicate Movie",
            categoryID: "1",
            categoryName: "Action",
            streamURL: streamURL
        )
        XCTAssertEqual([movie, duplicateMovie].deduplicatedByID().map(\.name), ["Movie"])

        let series = VODSeries(
            id: "s1",
            accountID: accountID,
            seriesID: 20,
            name: "Series",
            categoryID: "1",
            categoryName: "Drama"
        )
        let duplicateSeries = VODSeries(
            id: "s1",
            accountID: accountID,
            seriesID: 20,
            name: "Duplicate Series",
            categoryID: "1",
            categoryName: "Drama"
        )
        XCTAssertEqual([series, duplicateSeries].deduplicatedByID().map(\.name), ["Series"])

        let episode = VODEpisode(
            id: "e1",
            accountID: accountID,
            episodeID: "100",
            seasonNumber: 1,
            episodeNumber: 1,
            title: "Episode One",
            streamURL: streamURL
        )
        let duplicateEpisode = VODEpisode(
            id: "e1",
            accountID: accountID,
            episodeID: "100",
            seasonNumber: 1,
            episodeNumber: 1,
            title: "Duplicate Episode",
            streamURL: streamURL
        )
        XCTAssertEqual([episode, duplicateEpisode].deduplicatedByID().map(\.title), ["Episode One"])
    }
}
