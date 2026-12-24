import XCTest
@testable import TunerCore

final class PlaybackLogSanitizerTests: XCTestCase {
    func testRedactsStandardXtreamURLsAndStripsQuery() {
        let live = URL(string: "http://example.com:8080/live/alice/s3cret/12345.ts?token=abc")!
        XCTAssertEqual(PlaybackLogSanitizer.redactedURL(live), "http://example.com:8080/live/***/***/12345.ts")
        let movie = URL(string: "https://example.com/movie/alice/s3cret/987.mkv")!
        XCTAssertEqual(PlaybackLogSanitizer.redactedURL(movie), "https://example.com/movie/***/***/987.mkv")
    }

    func testRedactsPrefixedBasePathAndNonStandardShapes() {
        let prefixed = URL(string: "http://example.com/portal/live/alice/s3cret/123.ts?x=1")!
        XCTAssertEqual(PlaybackLogSanitizer.redactedURL(prefixed), "http://example.com/***/***/***/***/123.ts")
        let direct = URL(string: "http://example.com/play/alice/s3cret/123.ts")!
        XCTAssertEqual(PlaybackLogSanitizer.redactedURL(direct), "http://example.com/***/***/***/123.ts")
        let hls = URL(string: "http://example.com/hls/token123/stream.m3u8")!
        XCTAssertEqual(PlaybackLogSanitizer.redactedURL(hls), "http://example.com/***/***/stream.m3u8")
    }

    func testRedactsFileURL() {
        let file = URL(fileURLWithPath: "/Users/me/Recordings/Channel 1.ts")
        XCTAssertEqual(PlaybackLogSanitizer.redactedURL(file), "file://<redacted>/Channel 1.ts")
    }

    func testSanitizeRedactsEmbeddedURLsAndMasksSecrets() {
        let text = "error loading http://example.com/live/alice/s3cret/1.ts?token=zzz for alice with s3cret"
        let result = PlaybackLogSanitizer.sanitize(text, secrets: ["alice", "s3cret"])
        XCTAssertFalse(result.contains("alice"))
        XCTAssertFalse(result.contains("s3cret"))
        XCTAssertFalse(result.contains("token=zzz"))
        XCTAssertTrue(result.contains("http://example.com/live/***/***/1.ts"))
        XCTAssertTrue(result.contains("***"))
    }

    func testSanitizeMasksPercentEncodedSecrets() {
        let text = "failed on /live/john%20doe/p%40ss/12.ts"
        let result = PlaybackLogSanitizer.sanitize(text, secrets: ["john doe", "p@ss"])
        XCTAssertFalse(result.contains("john%20doe"))
        XCTAssertFalse(result.contains("p%40ss"))
    }

    func testSanitizeHandlesInvalidURLSubstring() {
        let result = PlaybackLogSanitizer.sanitize("bad http://example.com/play/alice/s3cret/9.ts and done", secrets: [])
        XCTAssertEqual(result, "bad http://example.com/***/***/***/9.ts and done")
    }

    func testErrorSummaryUsesDomainAndCodeOnly() {
        let error = NSError(domain: NSURLErrorDomain, code: -1009, userInfo: [NSLocalizedDescriptionKey: "http://example.com/live/alice/s3cret/1.ts"])
        XCTAssertEqual(
            PlaybackLogSanitizer.errorSummary(domain: error.domain, code: error.code),
            "\(NSURLErrorDomain) (-1009)"
        )
    }
}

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
}
