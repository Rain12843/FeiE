import XCTest
@testable import Reader

final class ReaderImportLimitTests: XCTestCase {
    func testMaximumSizeIsInclusive() throws {
        XCTAssertEqual(ReaderLocalImportLimit.maximumBytes, 100 * 1024 * 1024)
        XCTAssertNoThrow(try ReaderLocalImportLimit.validate(1))
        XCTAssertNoThrow(try ReaderLocalImportLimit.validate(100 * 1024 * 1024))
    }

    func testOversizedAndEmptyFilesAreRejected() {
        XCTAssertThrowsError(try ReaderLocalImportLimit.validate(100 * 1024 * 1024 + 1))
        XCTAssertThrowsError(try ReaderLocalImportLimit.validate(0))
    }
}
