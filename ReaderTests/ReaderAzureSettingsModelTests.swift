import XCTest
@testable import Reader

@MainActor final class ReaderAzureSettingsModelTests: XCTestCase {
    func testChangingRegionRejectsOldDiagnosticAndAllowsNewRequest() {
        var callbacks: [@MainActor (String) -> Void] = []
        var regions: [String] = []
        let settings = ReaderAzureSettingsModel { _, region, callback in
            regions.append(region); callbacks.append(callback)
        }
        settings.keyDraft = "offline-test"
        settings.regionDraft = "eastasia"
        settings.testConnection()
        settings.regionDraft = "westus"
        settings.testConnection()
        callbacks[0]("old success")
        XCTAssertTrue(settings.testing)
        XCTAssertEqual(settings.result, "")
        callbacks[1]("new success")
        XCTAssertFalse(settings.testing)
        XCTAssertEqual(settings.result, "new success")
        XCTAssertEqual(regions, ["eastasia", "westus"])
    }
    func testDismissClearsCredentialDraftAndIgnoresCompletion() {
        var completion: (@MainActor (String) -> Void)?
        let settings = ReaderAzureSettingsModel { _, _, callback in completion = callback }
        settings.keyDraft = "offline-test"
        settings.testConnection()
        settings.close()
        completion?("late success")
        XCTAssertEqual(settings.keyDraft, "")
        XCTAssertEqual(settings.result, "")
        XCTAssertFalse(settings.testing)
    }
    func testInvalidInputDoesNotIssueNetworkDiagnostic() {
        let settings = ReaderAzureSettingsModel { _,_,_ in XCTFail("must not issue request") }
        settings.keyDraft = "offline-test"
        settings.regionDraft = "https://invalid.example"
        settings.testConnection()
        XCTAssertFalse(settings.result.isEmpty)
        XCTAssertFalse(settings.testing)
    }
}
