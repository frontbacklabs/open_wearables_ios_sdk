import XCTest
@testable import OpenWearablesHealthSDK

final class CrawlCursorTests: XCTestCase {
    private let oldest = Date(timeIntervalSince1970: 1_700_000_000)

    func testFullChunkContinuesFromItsOldestSample() {
        let cursor = OpenWearablesHealthSDK.crawlCursor(afterChunkOf: 100, lastEndDate: oldest, chunkLimit: 100)
        XCTAssertEqual(cursor.nextOlderThan, oldest)
        XCTAssertFalse(cursor.isDone)
    }

    func testShortChunkEndsTheCrawlPastEverySample() {
        let cursor = OpenWearablesHealthSDK.crawlCursor(afterChunkOf: 37, lastEndDate: oldest, chunkLimit: 100)
        XCTAssertTrue(cursor.isDone)
        XCTAssertEqual(cursor.nextOlderThan, .distantPast)
    }

    func testFinishedCrawlCursorSurvivesAResume() {
        withIsolatedSDK { sdk, _ in
            let type = "HKQuantityTypeIdentifierHeartRate"
            _ = sdk.startNewSyncState(fullExport: true, types: [])
            let cursor = OpenWearablesHealthSDK.crawlCursor(afterChunkOf: 12, lastEndDate: oldest, chunkLimit: 100)
            sdk.updateTypeProgress(
                typeIdentifier: type, sentInChunk: 12, isComplete: false,
                anchorData: nil, olderThan: cursor.nextOlderThan)
            XCTAssertEqual(sdk.getResumeCursors().olderThanCursors[type], .distantPast)
        }
    }
}
