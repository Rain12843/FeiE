import Foundation
import XCTest
@testable import ReaderMac

/// 不访问 Azure；验证音色/语速隔离、跨缓存实例命中和本地清理。
final class MacAzureAudioCacheTests: XCTestCase {
    private func testWav() -> Data {
        var audio = Data("RIFF".utf8)
        audio.append(Data(repeating: 0, count: 4))
        audio.append(Data("WAVE".utf8))
        audio.append(Data(repeating: 0, count: 80))
        return audio
    }

    @MainActor
    func testVoicePreviewReusesAudioAfterRestartWithoutSynthesis() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = MacAzureAudioCache(directory: folder)
        var calls = 0
        let wav = testWav()
        let first = try await cache.preview(region: "eastasia", voice: "voiceA", rate: 1, text: "你好") {
            calls += 1; return wav
        }
        await cache.flush()
        let reopened = MacAzureAudioCache(directory: folder)
        let second = try await reopened.preview(region: "eastasia", voice: "voiceA", rate: 1, text: "你好") {
            XCTFail("缓存命中不可再次合成或读取凭据"); return Data()
        }
        XCTAssertEqual(first, wav); XCTAssertEqual(second, wav); XCTAssertEqual(calls, 1)
        _ = try await reopened.preview(region: "eastasia", voice: "voiceB", rate: 1, text: "你好") {
            calls += 1; return wav
        }
        XCTAssertEqual(calls, 2)
        await reopened.flush()
    }

    func testClearAllRemovesNarrationAndVoicePreviewFiles() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let narration = MacAzureAudioCache(directory: folder.appendingPathComponent("narration"))
        let previews = MacAzureAudioCache(directory: folder.appendingPathComponent("previews"))
        let output = MacAzureSynthesisOutput(wav: testWav(), timings: [])
        await narration.store(output, for: "narration")
        await previews.store(output, for: "preview")
        try await MacAzureAudioCache.clearAll(narration: narration, previews: previews)
        let a = await narration.load("narration")
        let b = await previews.load("preview")
        XCTAssertNil(a); XCTAssertNil(b)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("previews").path))
    }

    @MainActor
    func testCancelledPreviewDoesNotRepopulateClearedCache() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = MacAzureAudioCache(directory: folder)
        let started = expectation(description: "synthesis started")
        var finish: CheckedContinuation<Data, Never>?
        let task = Task { @MainActor in
            try await cache.preview(region: "eastasia", voice: "voice", rate: 1, text: "test") {
                await withCheckedContinuation { continuation in finish = continuation; started.fulfill() }
            }
        }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        try await cache.clear()
        finish?.resume(returning: testWav())
        do { _ = try await task.value; XCTFail("Cancelled preview must not finish") }
        catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        await cache.flush()
        let hit = await cache.load(MacAzureAudioCache.identifier(region: "eastasia", voice: "voice", rate: 1, text: "test"))
        XCTAssertNil(hit)
    }

    func testPersistentCacheAndClear() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReaderMac-CacheTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache1 = MacAzureAudioCache(directory: directory)
        let key = MacAzureAudioCache.identifier(region: "northcentralus", voice: "zh-CN-XiaoxiaoNeural",
                                              rate: 1.1, text: "测试音频缓存")
        let output = MacAzureSynthesisOutput(wav: testWav(),
            timings: [MacAzureWordTiming(range: NSRange(location: 0, length: 2), startTime: 0.12)])
        await cache1.store(output, for: key)
        // 新实例模拟重启 App 后重新创建的缓存实例。
        let cache2 = MacAzureAudioCache(directory: directory)
        let decoded = await cache2.load(key)
        XCTAssertEqual(decoded?.wav, output.wav)
        XCTAssertEqual(decoded?.timings.first?.range.location, 0)
        XCTAssertEqual(decoded?.timings.first?.startTime ?? -1, 0.12, accuracy: 0.0001)
        try await cache2.clear()
        let cleared = await cache1.load(key)
        XCTAssertNil(cleared)
    }

    func testKeysAreSeparatedByVoiceAndRate() {
        let baseline = MacAzureAudioCache.identifier(region: "northcentralus", voice: "voiceA", rate: 1.0, text: "你好")
        let otherVoice = MacAzureAudioCache.identifier(region: "northcentralus", voice: "voiceB", rate: 1.0, text: "你好")
        let otherRate = MacAzureAudioCache.identifier(region: "northcentralus", voice: "voiceA", rate: 1.25, text: "你好")
        XCTAssertNotEqual(baseline, otherVoice)
        XCTAssertNotEqual(baseline, otherRate)
        XCTAssertFalse(baseline.contains("你好"))
    }
    func testEveryWriteRespectsDiskBudget() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = MacAzureAudioCache(directory: folder, maximumBytes: 1500)
        for i in 0..<20 {
            var wav = testWav(); wav.append(Data(repeating: UInt8(i), count: 600))
            await cache.store(.init(wav: wav, timings: []), for: "item-\(i)")
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
            let bytes = try files.reduce(0) { try $0 + $1.resourceValues(forKeys: [.fileSizeKey]).fileSize! }
            XCTAssertLessThanOrEqual(bytes, 1500)
        }
    }
    func testStalledWriterDoesNotBlockMemoryHitAndQueueIsBounded() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let gate = DispatchSemaphore(value: 0)
        let started = expectation(description: "writer blocked")
        let cache = MacAzureAudioCache(directory: folder, maximumPendingBytes: 1024, beforeWrite: {
            started.fulfill(); _ = gate.wait(timeout: .now() + 3)
        })
        defer { gate.signal() }
        var wav = testWav(); wav.append(Data(repeating: 0, count: 600))
        cache.enqueue(.init(wav: wav, timings: []), for: "first")
        await fulfillment(of: [started], timeout: 1)
        for i in 0..<20 { cache.enqueue(.init(wav: wav, timings: []), for: "later-\(i)") }
        XCTAssertLessThanOrEqual(cache.queuedBytes, 1024)
        let start = Date()
        let hit = await cache.load("first")
        XCTAssertNotNil(hit)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
        gate.signal(); await cache.flush()
        try await cache.clear()
        let removed = await cache.load("first")
        XCTAssertNil(removed)
    }

}
