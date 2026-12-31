import Foundation

/// Capture this region at request entry, then pass it to both cache and SDK.
enum ReaderAzureConfiguration {
    static let defaultRegion = "northcentralus"
    static let preferenceKey = "Reader.azure.region"
    static var region: String {
        normalized(UserDefaults.standard.string(forKey: preferenceKey) ?? defaultRegion) ?? defaultRegion
    }
    static func normalized(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard (2...64).contains(value.count), value.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
              value.first != "-", value.last != "-" else { return nil }
        return value
    }
    static func endpoint(region: String, voices: Bool = false) -> URL? {
        guard let region = normalized(region) else { return nil }
        return URL(string: "https://\(region).tts.speech.microsoft.com/cognitiveservices/" + (voices ? "voices/list" : "v1"))
    }
}
