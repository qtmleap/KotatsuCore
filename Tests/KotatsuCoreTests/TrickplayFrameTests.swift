import XCTest

@testable import KotatsuCore

final class TrickplayFrameTests: XCTestCase {
    private func info(
        width: Int = 320, height: Int = 180, tileWidth: Int = 10, tileHeight: Int = 5,
        tileCount: Int = 2, intervalMs: Int = 10_000
    ) -> MediaTrickplayInfo {
        MediaTrickplayInfo(
            mediaSourceId: "m", width: width, height: height, tileWidth: tileWidth,
            tileHeight: tileHeight, tileCount: tileCount, intervalMs: intervalMs)
    }

    func testLocatesTheTileRowAndColumn() {
        XCTAssertEqual(info().frame(atSeconds: 0), .init(tileIndex: 0, row: 0, col: 0))
        XCTAssertEqual(info().frame(atSeconds: 9.999), .init(tileIndex: 0, row: 0, col: 0))
        XCTAssertEqual(info().frame(atSeconds: 10), .init(tileIndex: 0, row: 0, col: 1))
        // Thumbnail 73 = tile 1, slot 23.
        XCTAssertEqual(info().frame(atSeconds: 735), .init(tileIndex: 1, row: 2, col: 3))
    }

    func testStopsAfterTheLastTile() {
        XCTAssertEqual(info().frame(atSeconds: 999), .init(tileIndex: 1, row: 4, col: 9))
        XCTAssertNil(info().frame(atSeconds: 1000))
        XCTAssertNil(info(tileCount: 0).frame(atSeconds: 0))
    }

    func testNonPositiveDimensionsYieldNil() {
        for bad in [0, -1, Int.min] {
            XCTAssertNil(info(width: bad).frame(atSeconds: 1), "width \(bad)")
            XCTAssertNil(info(height: bad).frame(atSeconds: 1), "height \(bad)")
            XCTAssertNil(info(tileWidth: bad).frame(atSeconds: 1), "tileWidth \(bad)")
            XCTAssertNil(info(tileHeight: bad).frame(atSeconds: 1), "tileHeight \(bad)")
            XCTAssertNil(info(intervalMs: bad).frame(atSeconds: 1), "intervalMs \(bad)")
            // Two negatives multiply to a positive count.
            XCTAssertNil(info(tileWidth: bad, tileHeight: bad).frame(atSeconds: 1), "both \(bad)")
        }
    }

    func testOverflowingTileGridYieldsNil() {
        let huge = info(tileWidth: .max, tileHeight: 2)
        XCTAssertEqual(huge.thumbnailsPerTile, 0)
        XCTAssertNil(huge.frame(atSeconds: 1))
    }

    func testInvalidPositionsYieldNil() {
        for seconds in [Double.nan, .signalingNaN, .infinity, -.infinity, -1, -0.001] {
            XCTAssertNil(info().frame(atSeconds: seconds), "\(seconds)")
        }
    }

    func testHugePositionsYieldNilInsteadOfTrapping() {
        // With `tileCount` at its maximum only the conversion can reject these.
        let unbounded = info(tileWidth: 1, tileHeight: 1, tileCount: .max, intervalMs: 1)
        // 2^63 thumbnails, the first count that does not fit in an Int.
        for seconds in [0x1p63 / 1000, 1e300, Double.greatestFiniteMagnitude] {
            XCTAssertNil(unbounded.frame(atSeconds: seconds), "\(seconds)")
        }
        XCTAssertNil(info().frame(atSeconds: 1e15))
    }
}
