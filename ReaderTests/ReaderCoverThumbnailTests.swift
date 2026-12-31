import XCTest
import UIKit
import ImageIO
@testable import Reader

final class ReaderCoverThumbnailTests: XCTestCase {
    func testOversizedEncodedImageIsRejectedBeforeThumbnailDecode() throws {
        let bundle = Bundle(for: Self.self)
        let url = try XCTUnwrap(bundle.url(forResource: "oversized-cover", withExtension: "png")
            ?? bundle.url(forResource: "oversized-cover", withExtension: "png", subdirectory: "Fixtures"))
        let data = try Data(contentsOf: url)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual((properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue, 10_000)
        XCTAssertEqual((properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, 5_000)
        XCTAssertLessThan(data.count, 100_000)
        XCTAssertNil(ReaderCoverThumbnail.jpeg(from: data))
    }
    @MainActor func testNormalCoverIsDownsampledAndMalformedImageRejected() throws {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 1600), format: format).image { context in
            UIColor.blue.setFill(); context.fill(CGRect(x: 0, y: 0, width: 1200, height: 1600))
        }
        let data = try XCTUnwrap(image.pngData())
        let jpeg = try XCTUnwrap(ReaderCoverThumbnail.jpeg(from: data))
        let thumbnail = try XCTUnwrap(UIImage(data: jpeg)?.cgImage)
        XCTAssertLessThanOrEqual(max(thumbnail.width, thumbnail.height), 960)
        XCTAssertNil(ReaderCoverThumbnail.jpeg(from: Data("not an image".utf8)))
    }
}
