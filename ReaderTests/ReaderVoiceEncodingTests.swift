import XCTest
@testable import Reader

final class ReaderVoiceEncodingTests: XCTestCase {
    func testSwitchStartsWithShortSliceAndPreservesCoordinates() {
        let text = String(repeating: "你好👨‍👩‍👧‍👦，这是音色切换测试。", count: 100)
        let slices = ReaderSpeechPassageSplitter.switchSlices(text, offset: 83)
        XCTAssertLessThanOrEqual(slices[0].text.utf16.count, 60)
        XCTAssertEqual(slices.map(\.text).joined(), text)
        var cursor = 83
        for slice in slices {
            XCTAssertEqual(slice.offset, cursor)
            cursor += slice.text.utf16.count
        }
    }

    func testPrefetchFailureNotifiesEverySubscriberOnce() async {
        enum Expected: Error { case failure }
        let done = expectation(description: "both callbacks")
        done.expectedFulfillmentCount = 2
        let queue = ReaderSpeechPrefetchQueue(timeoutSeconds: 1) { _, _, _, _, _, _, _ in
            try await Task.sleep(for: .milliseconds(40))
            throw Expected.failure
        }
        for _ in 0..<2 {
            queue.prepare(text: "test", voice: "test", rate: 1, credential: "test") { result in
                XCTAssertTrue(Thread.isMainThread)
                if case .success = result { XCTFail("Failure swallowed") }
                done.fulfill()
            }
        }
        await fulfillment(of: [done], timeout: 2)
        queue.cancel()
    }

    func testPrefetchTimeoutNotifiesWithoutWaitingForBackend() async {
        let done = expectation(description: "timeout callback")
        let queue = ReaderSpeechPrefetchQueue(timeoutSeconds: 0.03) { _, _, _, _, _, _, _ in
            // Simulate an SDK backend that ignores Task cancellation.
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { continuation.resume() }
            }
        }
        queue.prepare(text: "test", voice: "test", rate: 1, credential: "test") { result in
            guard case .failure(let error) = result,
                  error is ReaderSpeechPrefetchQueue.Failure else { XCTFail("Missing timeout"); return }
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 1)
        try? await Task.sleep(for: .milliseconds(300))
        queue.cancel()
    }

    func testPrefetchCancellationNotifies() async {
        let done = expectation(description: "cancel callback")
        let queue = ReaderSpeechPrefetchQueue { _, _, _, _, _, _, _ in
            try await Task.sleep(for: .seconds(10))
        }
        queue.prepare(text: "test", voice: "test", rate: 1, credential: "test") { result in
            guard case .failure(let error) = result, error is CancellationError else {
                XCTFail("Missing cancellation"); return
            }
            done.fulfill()
        }
        queue.cancel()
        await fulfillment(of: [done], timeout: 1)
    }

    func testLosslessStorageAndLegacyCompatibility() throws {
        for rate in [24_000, 48_000] {
            let pcm = Data((0..<96_000).map { UInt8($0 % 251) })
            let audio = ReaderCachedSpeech(version: ReaderSpeechAudioFormat.cacheVersion, createdAt: Date(),
                marks: [.init(time: 0, position: 0), .init(time: 0.5, position: 5)], pcm: pcm, sampleRate: rate)
            let encoded = try ReaderSpeechStorage.encode(audio)
            XCTAssertLessThan(encoded.count, pcm.count / 2)
            let decoded = try ReaderSpeechStorage.decode(encoded)
            XCTAssertEqual(decoded.pcm, pcm)
            XCTAssertEqual(decoded.sampleRate, rate)
            XCTAssertEqual(decoded.marks.map(\.position), [0, 5])
            let legacy = try PropertyListEncoder().encode(audio)
            XCTAssertEqual(try ReaderSpeechStorage.decode(legacy).pcm, pcm)
        }
    }

    func testTimelineBinarySearchAndInvalidMarks() {
        let audio = ReaderCachedSpeech(version: 4, createdAt: Date(),
            marks: [.init(time: .nan, position: 0), .init(time: 0, position: 3),
                    .init(time: 1, position: 8), .init(time: 0.5, position: 9),
                    .init(time: 2, position: 15)], pcm: Data(repeating: 0, count: 960))
        XCTAssertNil(audio.markIndex(atOrBefore: 2))
        XCTAssertEqual(audio.markIndex(atOrBefore: 3), 0)
        XCTAssertEqual(audio.markIndex(atOrBefore: 14), 1)
        XCTAssertEqual(audio.markIndex(atOrBefore: Int.max), 2)
    }

    @MainActor
    func testVoiceSwitchWithMissingCredentialStopsOldVoice() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = ReaderSpeechDiskCache(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let text = "这是用于验证切换音色失败时立即停止旧音色的正文。"
        let key = cache.key(text: text, voiceID: "old", rate: 1, accountKey: "test")
        await cache.store(.init(version: ReaderSpeechAudioFormat.cacheVersion, createdAt: Date(),
            marks: [.init(time: 0, position: 0)], pcm: Data(repeating: 0, count: 480_000)), key: key)
        var credential: String? = "test"
        let manager = SpeechManager(cache: cache, credentialProvider: { credential })
        let audible = expectation(description: "cached playback starts")
        manager.onAudiblePositionChange = { audible.fulfill() }
        manager.toggle(chunks: [text], rate: 1, voiceID: "old", sourceOffsets: [100])
        await fulfillment(of: [audible], timeout: 3)
        manager.onAudiblePositionChange = nil
        credential = nil
        manager.switchVoiceWhileSpeaking(rate: 1, voiceID: "new")
        XCTAssertFalse(manager.isActive, "Old voice must not continue after failed switch")
        XCTAssertFalse(manager.isBuffering)
        XCTAssertNotNil(manager.lastError)
        manager.stop()
    }

    func testPrefetchSuccessNotifiesOnce() async {
        let done = expectation(description: "success")
        let queue = ReaderSpeechPrefetchQueue(timeoutSeconds: 0.1) { _, _, _, _, _, _, _ in }
        queue.prepare(text: "test", voice: "test", rate: 1, credential: "test") { result in
            if case .failure = result { XCTFail("Unexpected failure") }
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 1)
        try? await Task.sleep(for: .milliseconds(150))
    }

    func testRecordedSpeechStorageIsBitExactAndReportsSize() throws {
        guard let url = Bundle(for: Self.self).url(forResource: "AzureContinuitySample", withExtension: "cache") else { throw XCTSkip("缺少本地录音样本") }
        let old = try Data(contentsOf: url)
        let audio = try PropertyListDecoder().decode(ReaderCachedSpeech.self, from: old)
        let started = Date()
        let encoded = try ReaderSpeechStorage.encode(audio)
        let encodeTime = Date().timeIntervalSince(started)
        let decodeStart = Date()
        let decoded = try ReaderSpeechStorage.decode(encoded)
        print("[SpeechStorage] legacy=\(old.count) compressed=\(encoded.count) encode=\(encodeTime)s decode=\(Date().timeIntervalSince(decodeStart))s")
        XCTAssertEqual(decoded.pcm, audio.pcm)
        XCTAssertEqual(decoded.marks.map(\.time), audio.marks.map(\.time))
        XCTAssertLessThan(encoded.count, old.count)
    }

    func testStorageRejectsCorruptionAndOversizedDecodedPayload() throws {
        let audio = ReaderCachedSpeech(version: 4, createdAt: Date(), marks: [],
            pcm: Data(repeating: 1, count: 9600))
        let encoded = try ReaderSpeechStorage.encode(audio)
        var record = try XCTUnwrap(PropertyListSerialization.propertyList(from: encoded, format: nil) as? [String: Any])
        record["checksum"] = Data(repeating: 0, count: 32)
        let corrupt = try PropertyListSerialization.data(fromPropertyList: record, format: .binary, options: 0)
        XCTAssertThrowsError(try ReaderSpeechStorage.decode(corrupt))
        record["byteCount"] = ReaderSpeechStorage.maximumPCMBytes + 2
        let oversized = try PropertyListSerialization.data(fromPropertyList: record, format: .binary, options: 0)
        XCTAssertThrowsError(try ReaderSpeechStorage.decode(oversized))
    }

    func testIncompressiblePCMUsesRawFallback() throws {
        var seed: UInt64 = 12345
        let bytes: [UInt8] = (0..<4096).map { _ in
            seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
            return UInt8(truncatingIfNeeded: seed)
        }
        let audio = ReaderCachedSpeech(version: 4, createdAt: Date(), marks: [], pcm: Data(bytes))
        let encoded = try ReaderSpeechStorage.encode(audio)
        let record = try XCTUnwrap(PropertyListSerialization.propertyList(from: encoded, format: nil) as? [String: Any])
        XCTAssertEqual(record["compressed"] as? Bool, false)
        XCTAssertEqual(try ReaderSpeechStorage.decode(encoded).pcm, audio.pcm)
    }
}
