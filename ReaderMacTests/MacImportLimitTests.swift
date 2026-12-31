import XCTest
@testable import ReaderMac

final class MacImportLimitTests: XCTestCase {
    func testMaximumSizeIsInclusive() throws {
        XCTAssertEqual(MacLocalImportLimit.maximumBytes, 100 * 1024 * 1024)
        XCTAssertNoThrow(try MacLocalImportLimit.validate(1))
        XCTAssertNoThrow(try MacLocalImportLimit.validate(100 * 1024 * 1024))
    }

    func testOversizedAndEmptyFilesAreRejected() {
        XCTAssertThrowsError(try MacLocalImportLimit.validate(100 * 1024 * 1024 + 1))
        XCTAssertThrowsError(try MacLocalImportLimit.validate(0))
    }
}
