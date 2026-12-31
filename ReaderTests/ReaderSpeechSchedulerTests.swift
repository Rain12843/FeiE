import XCTest
@testable import Reader

final class ReaderSpeechSchedulerTests: XCTestCase {
    private static func audio() -> ReaderCachedSpeech {
        .init(version: ReaderSpeechAudioFormat.cacheVersion, createdAt: Date(),
              marks: [.init(time: 0, position: 0)], pcm: Data(repeating: 0, count: 960))
    }
    private final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        private var active = 0
        private var peak = 0
        private var log: [String] = []
        func begin(_ key: String) {
            lock.lock(); active += 1; peak = max(peak, active); log.append(key); lock.unlock()
        }
        func end() { lock.lock(); active -= 1; lock.unlock() }
        var events: [String] { lock.lock(); defer { lock.unlock() }; return log }
        var maximum: Int { lock.lock(); defer { lock.unlock() }; return peak }
    }
    private func waitForSubscribers(_ count: Int, in scheduler: ReaderSpeechSynthesisScheduler) async throws {
        for _ in 0..<200 {
            if await scheduler.pendingRequestCount == count { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Scheduler did not reach \(count) subscribers")
        throw CancellationError()
    }

    func testForegroundPriorityWithinLaneAndMaximumTwoConcurrentRequests() async throws {
        let scheduler = ReaderSpeechSynthesisScheduler(cache: nil)
        let gate = DispatchSemaphore(value: 0)
        let started = expectation(description: "first foreground running")
        let probe = Probe()
        let first = Task {
            try await scheduler.request(key: "playing", priority: .playback) { _ in
                probe.begin("playing"); defer { probe.end() }
                started.fulfill()
                _ = gate.wait(timeout: .now() + 5)
                return Self.audio()
            }
        }
        defer { gate.signal() }
        await fulfillment(of: [started], timeout: 3)
        let low = Task {
            try await scheduler.request(key: "next-playback", priority: .playback) { _ in
                probe.begin("next-playback"); defer { probe.end() }; return Self.audio()
            }
        }
        let high = Task {
            try await scheduler.request(key: "voice", priority: .interactive) { _ in
                probe.begin("voice"); defer { probe.end() }; return Self.audio()
            }
        }
        try await waitForSubscribers(3, in: scheduler)
        gate.signal()
        _ = try await first.value; _ = try await high.value; _ = try await low.value
        XCTAssertEqual(probe.events, ["playing", "voice", "next-playback"])
        XCTAssertEqual(probe.maximum, 1, "Foreground lane remains serial")
    }

    func testDuplicateConsumersShareWorkAndCancelIndependently() async throws {
        let scheduler = ReaderSpeechSynthesisScheduler(cache: nil)
        let gate = DispatchSemaphore(value: 0)
        let started = expectation(description: "producer started")
        let probe = Probe()
        let producer = Task {
            try await scheduler.request(key: "same", priority: .playback) { cancellation in
                probe.begin("same"); defer { probe.end() }
                started.fulfill()
                _ = gate.wait(timeout: .now() + 5)
                try cancellation.check()
                return Self.audio()
            }
        }
        defer { gate.signal() }
        await fulfillment(of: [started], timeout: 3)
        let subscriber = Task {
            try await scheduler.request(key: "same", priority: .playback) { _ in
                XCTFail("Duplicate already-streaming request reached the backend")
                return Self.audio()
            }
        }
        try await waitForSubscribers(2, in: scheduler)
        producer.cancel()
        try await waitForSubscribers(1, in: scheduler)
        gate.signal()
        let result = try await subscriber.value
        XCTAssertFalse(result.isProducer)
        XCTAssertEqual(result.audio.pcm.count, 960)
        XCTAssertEqual(probe.events, ["same"])
        do { _ = try await producer.value; XCTFail("Cancelled consumer succeeded") }
        catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
    }

    func testForegroundJoinsPrefetchAndReplaysPrefixWithoutDuplicateSynthesis() async throws {
        let scheduler = ReaderSpeechSynthesisScheduler(cache: nil)
        let started = expectation(description: "prefetch prefix available")
        let prefix = expectation(description: "foreground received prefix before completion")
        let tail = expectation(description: "foreground received subsequent audio")
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let background = Task {
            try await scheduler.request(key: "same", priority: .prefetch) { token in
                token.stream.audio(Data([1, 2]))
                token.stream.flush()
                started.fulfill()
                _ = gate.wait(timeout: .now() + 4)
                token.stream.audio(Data([3, 4]))
                token.stream.completed()
                return Self.audio()
            }
        }
        await fulfillment(of: [started], timeout: 2)
        let foreground = Task {
            try await scheduler.request(key: "same", priority: .playback, onAudio: { data in
                if data == Data([1, 2]) { prefix.fulfill() }
                else if data == Data([3, 4]) { tail.fulfill() }
                else { XCTFail("Unexpected stream fragment") }
            }) { _ in
                XCTFail("A second SDK request must not duplicate active prefetch")
                return Self.audio()
            }
        }
        await fulfillment(of: [prefix], timeout: 1)
        // Cancelling prefetch leaves its foreground subscriber and SDK intact.
        background.cancel()
        gate.signal()
        let delivery = try await foreground.value
        XCTAssertTrue(delivery.isProducer, "Streamed prefix must not be replayed again from the result")
        await fulfillment(of: [tail], timeout: 1)
        _ = await background.result
    }

    func testForegroundRunsWhileUnrelatedBackgroundRequestIsBusy() async throws {
        let scheduler = ReaderSpeechSynthesisScheduler(cache: nil)
        let gate = DispatchSemaphore(value: 0)
        let active = expectation(description: "background busy")
        let background = Task {
            try await scheduler.request(key: "slow-background", priority: .prefetch) { token in
                active.fulfill()
                _ = gate.wait(timeout: .now() + 5)
                try token.check()
                return Self.audio()
            }
        }
        defer { gate.signal() }
        await fulfillment(of: [active], timeout: 3)
        let foreground = try await scheduler.request(key: "new-page", priority: .playback) { _ in
            Self.audio()
        }
        XCTAssertTrue(foreground.isProducer)
        gate.signal()
        _ = try await background.value
    }

    func testInteractiveRequestDoesNotCancelActiveBackgroundSpeech() async throws {
        let scheduler = ReaderSpeechSynthesisScheduler(cache: nil)
        let started = expectation(description: "background started")
        let gate = DispatchSemaphore(value: 0)
        let probe = Probe()
        let background = Task {
            try await scheduler.request(key: "background", priority: .download) { cancellation in
                probe.begin("background"); defer { probe.end() }
                started.fulfill()
                _ = gate.wait(timeout: .now() + 5)
                try cancellation.check()
                return Self.audio()
            }
        }
        defer { gate.signal() }
        await fulfillment(of: [started], timeout: 3)
        let foreground = try await scheduler.request(key: "foreground", priority: .interactive) { _ in
            probe.begin("foreground"); defer { probe.end() }; return Self.audio()
        }
        XCTAssertTrue(foreground.isProducer)
        gate.signal()
        _ = try await background.value
        XCTAssertEqual(probe.events.filter { $0 == "background" }.count, 1,
                       "Do not cancel and restart an SDK request")
    }

    func testCancelledBackendKeepsSlotUntilItActuallyExits() async throws {
        let scheduler = ReaderSpeechSynthesisScheduler(cache: nil)
        let started = expectation(description: "started")
        let stopping = expectation(description: "SDK cancellation requested")
        let gate = DispatchSemaphore(value: 0)
        let probe = Probe()
        let first = Task {
            try await scheduler.request(key: "same", priority: .playback) { cancellation in
                probe.begin("old"); defer { probe.end() }
                cancellation.register { stopping.fulfill() }
                started.fulfill()
                _ = gate.wait(timeout: .now() + 5)
                try cancellation.check()
                return Self.audio()
            }
        }
        defer { gate.signal() }
        await fulfillment(of: [started], timeout: 3)
        first.cancel()
        await fulfillment(of: [stopping], timeout: 3)
        let next = Task {
            try await scheduler.request(key: "same", priority: .interactive) { _ in
                probe.begin("new"); defer { probe.end() }; return Self.audio()
            }
        }
        try await waitForSubscribers(1, in: scheduler)
        XCTAssertEqual(probe.events, ["old"])
        gate.signal()
        _ = try await next.value
        XCTAssertEqual(probe.maximum, 1)
        _ = await first.result
    }

    @MainActor
    func testDecodedMemoryHitAvoidsDiskAndColdReadLeavesMainThread() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = ReaderSpeechDiskCache(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = ReaderCachedSpeech(version: ReaderSpeechAudioFormat.cacheVersion,
            createdAt: Date(), marks: [], pcm: Data(repeating: 0, count: 8 * 1024 * 1024))
        await cache.store(entry, key: "book_large")
        XCTAssertEqual(cache.memoryValue(for: "book_large")?.pcm.count, entry.pcm.count)
        await cache.setDiskReadObserver { XCTFail("Warm hit read disk") }
        let warm = await cache.load("book_large")
        XCTAssertEqual(warm?.pcm.count, entry.pcm.count)
        await cache.evictMemory()
        let diskRead = expectation(description: "disk read off main")
        await cache.setDiskReadObserver {
            XCTAssertFalse(Thread.isMainThread)
            diskRead.fulfill()
        }
        let cold = await cache.load("book_large")
        XCTAssertEqual(cold?.pcm.count, entry.pcm.count)
        await fulfillment(of: [diskRead], timeout: 2)
    }

    func testClearRejectsLateCacheWrite() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = ReaderSpeechDiskCache(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let generation = await cache.generation
        await cache.clear()
        await cache.store(Self.audio(), key: "book_old", generation: generation)
        let result = await cache.load("book_old")
        XCTAssertNil(result)
    }

    func testQueuedCancellationAndFailureDoNotBlockFollowingWork() async throws {
        enum Failure: Error { case expected }
        let scheduler = ReaderSpeechSynthesisScheduler(cache: nil)
        let started = expectation(description: "started")
        let gate = DispatchSemaphore(value: 0)
        let first = Task {
            try await scheduler.request(key: "first", priority: .playback) { _ in
                started.fulfill()
                _ = gate.wait(timeout: .now() + 5)
                return Self.audio()
            }
        }
        defer { gate.signal() }
        await fulfillment(of: [started], timeout: 3)
        let cancelled = Task {
            try await scheduler.request(key: "cancelled", priority: .playback) { _ in
                XCTFail("Queued cancelled request ran")
                return Self.audio()
            }
        }
        let failure = Task {
            try await scheduler.request(key: "failure", priority: .interactive) { _ in throw Failure.expected }
        }
        let last = Task {
            try await scheduler.request(key: "last", priority: .playback) { _ in Self.audio() }
        }
        try await waitForSubscribers(4, in: scheduler)
        cancelled.cancel()
        try await waitForSubscribers(3, in: scheduler)
        gate.signal()
        _ = try await first.value
        do { _ = try await failure.value; XCTFail("Expected backend failure") }
        catch Failure.expected {} catch { XCTFail("Unexpected error: \(error)") }
        _ = try await last.value
        _ = await cancelled.result
        let pending = await scheduler.pendingRequestCount
        XCTAssertEqual(pending, 0)
    }

    func testSchedulerRechecksCacheBeforeCallingBackend() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = ReaderSpeechDiskCache(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        await cache.store(Self.audio(), key: "book_ready")
        await cache.evictMemory()
        let scheduler = ReaderSpeechSynthesisScheduler(cache: cache)
        let delivery = try await scheduler.request(key: "book_ready", priority: .playback) { _ in
            XCTFail("Cached request reached the network backend")
            return Self.audio()
        }
        XCTAssertFalse(delivery.isProducer)
        XCTAssertEqual(delivery.audio.pcm.count, 960)
    }

    @MainActor
    func testStoppingPlaybackDuringColdLookupDoesNotRestartAudio() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = ReaderSpeechDiskCache(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let text = "验证取消缓存读取后的迟到结果不会恢复朗读。"
        let key = cache.key(text: text, voiceID: "test", rate: 1, accountKey: "test")
        await cache.store(Self.audio(), key: key)
        await cache.evictMemory()
        let reading = expectation(description: "cold read started")
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        await cache.setDiskReadObserver {
            XCTAssertFalse(Thread.isMainThread)
            reading.fulfill()
            _ = gate.wait(timeout: .now() + 3)
        }
        let speech = SpeechManager(cache: cache, credentialProvider: { "test" })
        speech.toggle(chunks: [text], rate: 1, voiceID: "test", sourceOffsets: [0])
        await fulfillment(of: [reading], timeout: 2)
        // This runs while disk IO is blocked: the UI actor remains responsive.
        XCTAssertTrue(speech.isBuffering)
        speech.stop()
        gate.signal()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(speech.isActive)
        XCTAssertFalse(speech.isBuffering)
        XCTAssertNil(speech.readingUTF16Position)
    }

    func testCompletedSynthesisFreesLaneBeforeDiskWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = ReaderSpeechDiskCache(root: root)
        let scheduler = ReaderSpeechSynthesisScheduler(cache: cache)
        defer { try? FileManager.default.removeItem(at: root) }
        let writing = expectation(description: "disk writer blocked")
        let delivered = expectation(description: "audio delivered before persistence")
        let nextStarted = expectation(description: "next synthesis starts while writer blocked")
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        await cache.setDiskWriteObserver {
            writing.fulfill()
            _ = gate.wait(timeout: .now() + 4)
        }
        let first = Task {
            let result = try await scheduler.request(key: "book_first", priority: .playback) { _ in Self.audio() }
            delivered.fulfill()
            return result
        }
        await fulfillment(of: [writing], timeout: 2)
        let next = Task {
            try await scheduler.request(key: "book_next", priority: .playback) { _ in
                nextStarted.fulfill()
                throw CancellationError() // No second write in this probe.
            }
        }
        await fulfillment(of: [delivered, nextStarted], timeout: 0.8)
        gate.signal()
        _ = try await first.value
        _ = await next.result
        await cache.flushPendingWrites()
    }

    func testClearRejectsQueuedAndInFlightPersistence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = ReaderSpeechDiskCache(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = DispatchSemaphore(value: 0)
        let started = expectation(description: "write entered")
        await cache.setDiskWriteObserver { started.fulfill(); _ = gate.wait(timeout: .now() + 3) }
        let epoch = await cache.generation
        await cache.enqueueStore(Self.audio(), key: "book_one", generation: epoch)
        await fulfillment(of: [started], timeout: 2)
        await cache.enqueueStore(Self.audio(), key: "book_two", generation: epoch)
        let clear = Task { await cache.clear() }
        for _ in 0..<100 {
            if await cache.generation != epoch { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        gate.signal()
        await clear.value
        await cache.flushPendingWrites()
        XCTAssertNil(cache.memoryValue(for: "book_one"))
        let bytes = await cache.diskBytes()
        XCTAssertEqual(bytes, 0)
    }

    func testDiskBudgetAppliesEveryWriteAndIncludesPreviews() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = ReaderSpeechDiskCache(root: root, bookLimit: 2048, previewLimit: 1024)
        defer { try? FileManager.default.removeItem(at: root) }
        for i in 0..<20 {
            await cache.store(Self.audio(), key: "book_\(i)")
            await cache.store(Self.audio(), key: "preview_\(i)")
            let bytes = await cache.diskBytes()
            XCTAssertLessThanOrEqual(bytes, 3072)
        }
        await cache.evictMemory()
        let last = await cache.load("book_19")
        XCTAssertNotNil(last)
        let first = await cache.load("book_0")
        XCTAssertNil(first)
    }

    func testMaintenanceRemovesOnlyRetiredAudioFolders() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        for name in ["ReaderSpeechV2", "ReaderSpeechV3_48k", "ReaderVoicePreviewsV2", "ReaderVoicePreviewsV3_48k", "Books"] {
            let folder = root.appendingPathComponent(name)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data([1, 2, 3]).write(to: folder.appendingPathComponent("keep.txt"))
        }
        let cache = ReaderSpeechDiskCache(root: root)
        await cache.maintain()
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("Books/keep.txt").path))
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("ReaderSpeechV3_48k").path))
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("ReaderVoicePreviewsV2").path))
    }

    func testPendingPersistenceHasBoundedMemory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = ReaderSpeechDiskCache(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = DispatchSemaphore(value: 0)
        let started = expectation(description: "writer blocked")
        let once = Probe()
        await cache.setDiskWriteObserver {
            if once.events.isEmpty { once.begin("once"); started.fulfill(); _ = gate.wait(timeout: .now() + 3) }
        }
        let audio = ReaderCachedSpeech(version: 4, createdAt: Date(), marks: [], pcm: Data(repeating: 0, count: 8 * 1024 * 1024))
        await cache.enqueueStore(audio, key: "book_first", generation: nil)
        await fulfillment(of: [started], timeout: 2)
        for i in 0..<10 {
            await cache.enqueueStore(audio, key: "book_\(i)", generation: nil)
            let queued = await cache.queuedPersistenceBytes
            XCTAssertLessThanOrEqual(queued, ReaderSpeechDiskCache.pendingLimit)
        }
        gate.signal()
        await cache.flushPendingWrites()
        XCTAssertNotNil(cache.memoryValue(for: "book_9"))
    }

    func testLookAheadRunsInSourceOrderAndQueuedWorkDoesNotExpire() async throws {
        let probe = Probe()
        let done = expectation(description: "ordered prefetch completes")
        done.expectedFulfillmentCount = 4
        let queue = ReaderSpeechPrefetchQueue(timeoutSeconds: 0.15) { text, _, _, _, _, _, _ in
            probe.begin(text)
            try await Task.sleep(for: .milliseconds(90))
            probe.end()
        }
        for i in 0..<4 {
            queue.prepare(text: String(i), voice: "test", rate: 1, credential: "test") { result in
                if case .failure(let error) = result { XCTFail("Queued work expired: \(error)") }
                done.fulfill()
            }
        }
        await fulfillment(of: [done], timeout: 2)
        XCTAssertEqual(probe.events, ["0", "1", "2", "3"])
        XCTAssertEqual(probe.maximum, 1)
    }
}
