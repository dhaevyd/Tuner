import Foundation
import XCTest
@testable import TunerCore

final class XtreamClientTests: XCTestCase {
    func testNormalizeServerURL() {
        XCTAssertEqual(
            XtreamAccount.normalizeServerURLString("  https://iptv.example.com:8080/player_api.php?username=a&password=b  "),
            "https://iptv.example.com:8080"
        )
        XCTAssertEqual(
            XtreamAccount.normalizeServerURLString("myserver.tv:2052/"),
            "http://myserver.tv:2052"
        )
        XCTAssertEqual(
            XtreamAccount.normalizeServerURLString("http://host.local/get.php?type=m3u_plus"),
            "http://host.local"
        )
    }

    func testStreamURLBuilders() {
        let base = URL(string: "http://panel.example:8080")!

        let liveHLS = XtreamClient.liveStreamURL(
            baseURL: base, username: "alice", password: "p@ss/word", streamID: 1234, format: .m3u8
        )
        XCTAssertEqual(liveHLS?.absoluteString, "http://panel.example:8080/live/alice/p@ss%2Fword/1234.m3u8")

        let movie = XtreamClient.movieStreamURL(
            baseURL: base, username: "alice", password: "secret", streamID: 55, containerExtension: ".MKV"
        )
        XCTAssertEqual(movie?.absoluteString, "http://panel.example:8080/movie/alice/secret/55.mkv")

        let episode = XtreamClient.seriesEpisodeURL(
            baseURL: base, username: "alice", password: "secret", episodeID: "9001", containerExtension: "mp4"
        )
        XCTAssertEqual(episode?.absoluteString, "http://panel.example:8080/series/alice/secret/9001.mp4")

        let xmltv = XtreamClient.xmltvURL(baseURL: base, username: "alice", password: "secret")
        XCTAssertEqual(xmltv?.absoluteString, "http://panel.example:8080/xmltv.php?username=alice&password=secret")
    }

    func testTimeshiftURLBuilder() {
        let base = URL(string: "http://panel.example:8080")!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let start = cal.date(from: DateComponents(year: 2026, month: 5, day: 14, hour: 19, minute: 30))!

        let url = XtreamClient.timeshiftURL(
            baseURL: base,
            username: "bob",
            password: "pw",
            streamID: 777,
            start: start,
            durationMinutes: 60,
            format: .m3u8
        )
        XCTAssertEqual(url?.absoluteString, "http://panel.example:8080/timeshift/bob/pw/60/2026-05-14:19-30/777.m3u8")
    }

    func testBase64EPGDecoding() {
        let title = "Evening News"
        let encoded = Data(title.utf8).base64EncodedString()
        XCTAssertEqual(encoded.decodedBase64IfPossible, title)
        XCTAssertEqual("Plain Title".decodedBase64IfPossible, "Plain Title")
    }

    func testAccountInfoExpiryHelpers() {
        let future = Date().addingTimeInterval(10 * 86_400 + 3600)
        let info = XtreamAccountInfo(
            username: "demo",
            status: "Active",
            expirationDate: future,
            isTrial: false,
            activeConnections: 1,
            maxConnections: 2,
            allowedFormats: ["m3u8", "ts"],
            serverTimezone: "UTC"
        )
        XCTAssertTrue(info.isActive)
        XCTAssertFalse(info.isExpired)
        XCTAssertTrue(info.supportsHLS)
        XCTAssertEqual(info.daysUntilExpiration, 10)
    }
}
