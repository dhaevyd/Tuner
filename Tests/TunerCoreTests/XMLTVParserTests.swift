import Foundation
import XCTest
@testable import TunerCore

final class XMLTVParserTests: XCTestCase {
    func testParseDateWithTimezoneOffset() {
        let date = XMLTVParser.parseDate("20260514200000 +0200")
        XCTAssertNotNil(date)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        XCTAssertEqual(cal.component(.hour, from: date!), 18)
        XCTAssertEqual(cal.component(.minute, from: date!), 0)
    }

    func testParseXMLTVAndNowNextLookup() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <tv>
          <channel id="bbc1.uk">
            <display-name>BBC One HD</display-name>
          </channel>
          <programme start="20260514180000 +0000" stop="20260514190000 +0000" channel="bbc1.uk">
            <title>Six O'Clock News</title>
            <desc>Daily news coverage.</desc>
          </programme>
          <programme start="20260514190000 +0000" stop="20260514200000 +0000" channel="bbc1.uk">
            <title>The One Show</title>
          </programme>
        </tv>
        """
        let db = try XMLTVParser.parse(data: Data(xml.utf8))
        XCTAssertEqual(db.channels.count, 1)
        XCTAssertEqual(db.totalProgramCount, 2)

        let channel = LiveChannel(
            id: "ch1",
            accountID: UUID(),
            streamID: 101,
            name: "BBC One HD",
            categoryID: "1",
            categoryName: "UK",
            streamURL: URL(string: "http://example.com/live/u/p/101.m3u8")!,
            epgChannelID: "bbc1.uk"
        )

        let at = XMLTVParser.parseDate("20260514183000 +0000")!
        let nn = db.nowNext(for: channel, at: at)
        XCTAssertEqual(nn.now?.title, "Six O'Clock News")
        XCTAssertEqual(nn.next?.title, "The One Show")
        XCTAssertEqual(nn.now?.progress(at: at) ?? 0, 0.5, accuracy: 0.01)
    }
}
