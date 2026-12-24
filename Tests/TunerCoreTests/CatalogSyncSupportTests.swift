import Foundation
import XCTest
@testable import TunerCore

final class CatalogSyncSupportTests: XCTestCase {
    func testFreshnessNeedsSyncWhenNoCacheOrStale() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(CatalogFreshness.needsAutomaticSync(savedAt: nil, now: now))
        XCTAssertFalse(
            CatalogFreshness.needsAutomaticSync(
                savedAt: now.addingTimeInterval(-11 * 3600),
                now: now
            )
        )
        XCTAssertTrue(
            CatalogFreshness.needsAutomaticSync(
                savedAt: now.addingTimeInterval(-12 * 3600),
                now: now
            )
        )
        XCTAssertTrue(
            CatalogFreshness.needsAutomaticSync(
                savedAt: now.addingTimeInterval(-13 * 3600),
                now: now
            )
        )
        // A clock skew that puts savedAt in the future should not trigger repeated syncs.
        XCTAssertFalse(
            CatalogFreshness.needsAutomaticSync(
                savedAt: now.addingTimeInterval(3600),
                now: now
            )
        )
    }

    func testFreshnessRespectsCustomMaxAge() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(
            CatalogFreshness.needsAutomaticSync(
                savedAt: now.addingTimeInterval(-90),
                now: now,
                maxAge: 60
            )
        )
        XCTAssertFalse(
            CatalogFreshness.needsAutomaticSync(
                savedAt: now.addingTimeInterval(-30),
                now: now,
                maxAge: 120
            )
        )
    }

    func testStagesHaveUniqueIDsAndTitles() {
        XCTAssertEqual(CatalogStage.allCases.map(\.id), CatalogStage.allCases.map(\.rawValue))
        XCTAssertEqual(Set(CatalogStage.allCases.map(\.id)).count, CatalogStage.allCases.count)
        for stage in CatalogStage.allCases {
            XCTAssertFalse(stage.title.isEmpty)
        }
    }

    func testImageCacheBucketQuantizesAndClamps() {
        XCTAssertEqual(ImageCacheBucket.quantize(maxPixelSize: 0), 256)
        XCTAssertEqual(ImageCacheBucket.quantize(maxPixelSize: -10), 256)
        XCTAssertEqual(ImageCacheBucket.quantize(maxPixelSize: .nan), 256)
        XCTAssertEqual(ImageCacheBucket.quantize(maxPixelSize: 10), 64)
        XCTAssertEqual(ImageCacheBucket.quantize(maxPixelSize: 65), 128)
        XCTAssertEqual(ImageCacheBucket.quantize(maxPixelSize: 510), 512)
        XCTAssertEqual(ImageCacheBucket.quantize(maxPixelSize: 512), 512)
        XCTAssertEqual(ImageCacheBucket.quantize(maxPixelSize: 5000), 2048)
    }
}
