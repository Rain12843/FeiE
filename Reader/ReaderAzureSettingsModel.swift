import Foundation
import Combine

/// Owns a diagnostic request's input snapshot and rejects stale responses.
@MainActor final class ReaderAzureSettingsModel: ObservableObject {
    typealias ConnectionTest = (String, String, @escaping @MainActor (String) -> Void) -> Void
    @Published var keyDraft = "" { didSet { if oldValue != keyDraft { invalidateDiagnostic() } } }
    @Published var regionDraft = ReaderAzureConfiguration.region { didSet { if oldValue != regionDraft { invalidateDiagnostic() } } }
    @Published var error = ""
    @Published private(set) var testing = false
    @Published private(set) var result = ""
    private var revision = UUID()
    private let connectionTest: ConnectionTest
    init(connectionTest: ConnectionTest? = nil) {
        self.connectionTest = connectionTest ?? { key, region, completion in
            AzureSpeechAPI.testConnection(apiKey: key, region: region) { message in
                Task { @MainActor in completion(message) }
            }
        }
    }
    func testConnection() {
        guard !testing else { return }
        guard !keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              ReaderAzureConfiguration.normalized(regionDraft) != nil else {
            result = "请填写密钥和有效的 Azure Speech 资源区域。"
            return
        }
        let token = UUID(); revision = token
        testing = true; result = ""
        connectionTest(keyDraft, regionDraft) { [weak self] message in
            guard let self, self.revision == token else { return }
            self.testing = false; self.result = message
        }
    }
    func showStatus(_ message: String) { invalidateDiagnostic(); result = message }
    func close() { invalidateDiagnostic(); keyDraft = "" }
    private func invalidateDiagnostic() {
        revision = UUID(); testing = false; result = ""
    }
}
