import XCTest
@testable import Reader

final class ReaderAzureRegionTests: XCTestCase {
    func testRegionValidationAndEndpointUseSameNormalizedValue() {
        XCTAssertEqual(ReaderAzureConfiguration.normalized(" EastAsia\n"), "eastasia")
        XCTAssertEqual(ReaderAzureConfiguration.endpoint(region: " EastAsia ")?.host, "eastasia.tts.speech.microsoft.com")
        XCTAssertEqual(ReaderAzureConfiguration.endpoint(region: "eastasia", voices: true)?.path, "/cognitiveservices/voices/list")
        for invalid in ["", "https://example.com", "eastasia/../", "a.b", "-region", "region-"] {
            XCTAssertNil(ReaderAzureConfiguration.normalized(invalid))
            XCTAssertNil(ReaderAzureConfiguration.endpoint(region: invalid))
        }
    }
    func testRegionSeparatesCachesWithoutChangingLegacyDefaultKey() {
        let cache = ReaderSpeechDiskCache.shared
        let east = cache.key(text: "hello", voiceID: "voice", rate: 1, accountKey: "test", region: "eastasia")
        let west = cache.key(text: "hello", voiceID: "voice", rate: 1, accountKey: "test", region: "westus")
        XCTAssertNotEqual(east, west)
        // Frozen legacy cache identity: upgrading must preserve default-region hits.
        XCTAssertEqual(cache.key(text: "hello", voiceID: "voice", rate: 1, accountKey: "test",
                                 sampleRate: 24_000, region: "northcentralus"),
                       "book_0e49e60cf2d7437ec0fa0fd65b95a42dfaee6f1a36875c05a0b20b79ed5ca35f")
        XCTAssertEqual(east, cache.key(text: "hello", voiceID: "voice", rate: 1, accountKey: "test", region: "EASTASIA"))
    }
    func testPrefetchCapturesRegionBeforeQueuedWorkStarts() async {
        let defaults = UserDefaults.standard
        let old = defaults.object(forKey: ReaderAzureConfiguration.preferenceKey)
        defer { if let old { defaults.set(old, forKey: ReaderAzureConfiguration.preferenceKey) }
            else { defaults.removeObject(forKey: ReaderAzureConfiguration.preferenceKey) } }
        defaults.set("eastasia", forKey: ReaderAzureConfiguration.preferenceKey)
        let done = expectation(description: "region snapshot")
        let queue = ReaderSpeechPrefetchQueue { _,_,_,_,_,_,region in
            XCTAssertEqual(region, "eastasia"); done.fulfill()
        }
        queue.prepare(text: "scope", voice: "voice", rate: 1, credential: "test")
        defaults.set("westus", forKey: ReaderAzureConfiguration.preferenceKey)
        await fulfillment(of: [done], timeout: 2)
        queue.cancel()
    }
}
