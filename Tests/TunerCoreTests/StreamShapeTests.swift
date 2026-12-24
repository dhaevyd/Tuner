import XCTest
@testable import TunerCore

final class StreamShapeTests: XCTestCase {
    func testClassifyLiveShapes() {
        let ts = URL(string: "http://h/live/u/p/1.ts")!
        XCTAssertEqual(StreamShapeClassifier.classify(ts), StreamShape(hasLivePrefix: true, fileExtension: "ts"))
        let m3u8 = URL(string: "http://h/u/p/1.m3u8")!
        XCTAssertEqual(StreamShapeClassifier.classify(m3u8), StreamShape(hasLivePrefix: false, fileExtension: "m3u8"))
        let none = URL(string: "http://h/u/p/1")!
        XCTAssertEqual(StreamShapeClassifier.classify(none), StreamShape(hasLivePrefix: false, fileExtension: nil))
        XCTAssertNil(StreamShapeClassifier.classify(URL(fileURLWithPath: "/tmp/a.ts")))
    }

    func testClassifyVODShape() {
        let movie = URL(string: "http://h/movie/u/p/12.mkv")!
        XCTAssertEqual(StreamShapeClassifier.classify(movie), StreamShape(hasLivePrefix: false, fileExtension: "mkv"))
    }

    func testOrderedCandidatesKeepsAllAndPutsRememberedFirst() {
        let urls = [
            URL(string: "http://h/u/p/1.m3u8")!,
            URL(string: "http://h/u/p/1.ts")!,
            URL(string: "http://h/live/u/p/1.m3u8")!,
            URL(string: "http://h/u/p/1")!
        ]
        let preferred = StreamShape(hasLivePrefix: false, fileExtension: nil)
        let ordered = StreamShapeClassifier.orderedCandidates(urls, preferredShape: preferred)
        XCTAssertEqual(ordered.count, urls.count)
        XCTAssertEqual(Set(ordered), Set(urls))
        XCTAssertEqual(ordered.first, URL(string: "http://h/u/p/1")!)
        XCTAssertEqual(
            StreamShapeClassifier.orderedCandidates(urls, preferredShape: nil),
            urls
        )
    }

    func testOrderedUserAgents() {
        let candidates: [String?] = ["A", "B", nil, "C"]
        XCTAssertEqual(StreamShapeClassifier.orderedUserAgents(candidates, preferred: nil), [nil, "A", "B", "C"])
        XCTAssertEqual(StreamShapeClassifier.orderedUserAgents(candidates, preferred: "C"), ["C", "A", "B", nil])
    }

    func testOrderedUserAgentsKeepsExplicitCustomFirst() {
        let candidates: [String?] = ["CustomUA", "A", "B", nil]
        XCTAssertEqual(
            StreamShapeClassifier.orderedUserAgents(
                candidates,
                preferred: "B",
                explicitCustomUserAgent: "CustomUA"
            ),
            candidates
        )
        XCTAssertEqual(
            StreamShapeClassifier.orderedUserAgents(
                candidates,
                preferred: "B",
                explicitCustomUserAgent: "Tuner/1.0 (macOS)"
            ),
            ["B", "CustomUA", "A", nil]
        )
    }

    func testNextCandidateIndicesAdvancesURLFirst() {
        let next = StreamCandidateRotator.nextCandidateIndices(
            urlIndex: 1, urlCount: 4, uaIndex: 0, uaCount: 3
        )
        XCTAssertEqual(next, StreamCandidatePosition(urlIndex: 2, uaIndex: 0))
    }

    func testNextCandidateIndicesAdvancesUserAgentAndWrapsURL() {
        let next = StreamCandidateRotator.nextCandidateIndices(
            urlIndex: 3, urlCount: 4, uaIndex: 0, uaCount: 3
        )
        XCTAssertEqual(next, StreamCandidatePosition(urlIndex: 0, uaIndex: 1))
    }

    func testNextCandidateIndicesWrapsOnlyAfterAllPairsTried() {
        let next = StreamCandidateRotator.nextCandidateIndices(
            urlIndex: 3, urlCount: 4, uaIndex: 2, uaCount: 3
        )
        XCTAssertEqual(next, StreamCandidatePosition(urlIndex: 0, uaIndex: 0))
    }

    func testNextCandidateIndicesClampsAndHandlesEmptyCounts() {
        XCTAssertEqual(
            StreamCandidateRotator.nextCandidateIndices(
                urlIndex: 9, urlCount: 2, uaIndex: 0, uaCount: 2
            ),
            StreamCandidatePosition(urlIndex: 0, uaIndex: 1)
        )
        XCTAssertEqual(
            StreamCandidateRotator.nextCandidateIndices(
                urlIndex: 0, urlCount: 0, uaIndex: 0, uaCount: 0
            ),
            StreamCandidatePosition(urlIndex: 0, uaIndex: 0)
        )
        XCTAssertEqual(
            StreamCandidateRotator.nextCandidateIndices(
                urlIndex: 0, urlCount: 1, uaIndex: 0, uaCount: 1
            ),
            StreamCandidatePosition(urlIndex: 0, uaIndex: 0)
        )
    }
}
