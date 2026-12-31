import XCTest
import AVFoundation
@testable import Reader

/// These tests require no Azure subscription and never make a network request.
final class ReaderAzureSpeechV2Tests: XCTestCase {
    @MainActor
    func testColdCacheReadDoesNotRunOnMainThread() async {
        let cache = ReaderSpeechDiskCache.shared
        await cache.setDiskReadObserver { XCTAssertFalse(Thread.isMainThread) }
        _ = await cache.load("book_missing_" + UUID().uuidString)
        await cache.setDiskReadObserver(nil)
    }

    @MainActor
    func testPauseStopsAudioRenderingAndResumePreservesQueuedPCM() async throws {
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try AVAudioSession.sharedInstance().setActive(true)
        let engine = AVAudioEngine()
        let player = try ReaderPCMPlayer(engine: engine)
        defer { player.stop() }
        // Four seconds leave enough queued audio for three hardware resume cycles.
        player.write(Data(repeating: 0, count: ReaderSpeechAudioFormat.sampleRate * 2 * 4))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(engine.isRunning)
        for _ in 0..<3 {
            player.pause()
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertFalse(engine.isRunning, "Paused narration must stop the output render engine, not just mute its player node")
            let position = player.playedSeconds
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(player.playedSeconds, position)
            player.resume()
            // dataPlayedBack is quantized to 120ms plus hardware output latency.
            // Wait for observed progress with a bound, not exactly 300ms.
            for _ in 0..<20 {
                if player.playedSeconds > position { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertTrue(engine.isRunning)
            XCTAssertGreaterThan(player.playedSeconds, position, "Resume must retain queued audio")
        }
    }

    @MainActor
    func testLongCachedPCMWriteNeverWaitsForSpeakerToConsumeAudio() throws {
        // Old 80-ms chunks and a 48-slot semaphore made write() block for
        // about 8 seconds when receiving 12 seconds of cached PCM at once.
        // Caching only works if admission is asynchronous and not paced by
        // physical playback. The queued PCM uses the selected mono format.
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try AVAudioSession.sharedInstance().setActive(true)
        let engine = AVAudioEngine()
        let player = try ReaderPCMPlayer(engine: engine)
        defer { player.stop() }
        let cachedPCM = Data(repeating: 0, count: ReaderSpeechAudioFormat.sampleRate * 2 * 12)
        let start = ProcessInfo.processInfo.systemUptime
        player.write(cachedPCM)
        let admission = ProcessInfo.processInfo.systemUptime - start
        XCTAssertLessThan(admission, 2.0, "Cache replay must not block on audio completion callbacks")
        player.closeInput()
    }

    @MainActor
    func testPauseWhileBufferingCanResumeWhenFirstAudioArrives() async throws {
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try AVAudioSession.sharedInstance().setActive(true)
        let engine = AVAudioEngine()
        let player = try ReaderPCMPlayer(engine: engine)
        defer { player.stop() }
        player.pause()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(engine.isRunning)
        player.resume()
        player.write(Data(repeating: 0, count: ReaderSpeechAudioFormat.sampleRate * 2))
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(engine.isRunning)
        XCTAssertGreaterThan(player.playedSeconds, 0)
    }

    func testCacheIsPartitionedByVoiceRateAccountAndText() {
        let cache = ReaderSpeechDiskCache.shared
        let baseline = cache.key(text: "今天朗读这一段🙂", voiceID: "zh-CN-YunxiNeural",
                                 rate: 1, accountKey: "unit-test-a")
        XCTAssertEqual(baseline, cache.key(text: "今天朗读这一段🙂", voiceID: "zh-CN-YunxiNeural",
                                               rate: 1, accountKey: "unit-test-a"))
        XCTAssertNotEqual(baseline, cache.key(text: "今天朗读这一段🙂", voiceID: "zh-CN-XiaoxiaoNeural",
                                                  rate: 1, accountKey: "unit-test-a"))
        XCTAssertNotEqual(baseline, cache.key(text: "今天朗读这一段🙂", voiceID: "zh-CN-YunxiNeural",
                                                  rate: 1.2, accountKey: "unit-test-a"))
        XCTAssertNotEqual(baseline, cache.key(text: "今天朗读这一段🙂", voiceID: "zh-CN-YunxiNeural",
                                                  rate: 1, accountKey: "unit-test-b"))
        XCTAssertNotEqual(baseline, cache.key(text: "今天朗读另一段🙂", voiceID: "zh-CN-YunxiNeural",
                                                  rate: 1, accountKey: "unit-test-a"))
    }

    func testCachedPCMAndTimeMarksRoundTrip() async {
        let key = ReaderSpeechDiskCache.shared.key(text: UUID().uuidString,
            voiceID: "test", rate: 1, accountKey: "unit-test")
        let original = ReaderCachedSpeech(version: ReaderSpeechAudioFormat.cacheVersion, createdAt: Date(), marks: [
            .init(time: 0.1, position: 0), .init(time: 0.45, position: 3)
        ], pcm: Data(repeating: 12, count: 2_400))
        await ReaderSpeechDiskCache.shared.store(original, key: key)
        // Force a disk hit instead of merely reading the NSCache in-memory copy.
        await ReaderSpeechDiskCache.shared.evictMemory()
        let loaded = await ReaderSpeechDiskCache.shared.load(key)
        XCTAssertEqual(loaded?.pcm, original.pcm)
        XCTAssertEqual(loaded?.duration ?? 0,
            Double(original.pcm.count) / Double(original.sampleRate * 2), accuracy: 0.00001)
        XCTAssertEqual(loaded?.marks.map(\.position), [0, 3])
        XCTAssertEqual(loaded?.marks.last?.time ?? 0, 0.45, accuracy: 0.0001)
    }

    func testPCMAssemblerPreservesOddByteBoundaries() {
        let sample = Data((0..<20_003).map { UInt8($0 % 251) })
        var framer = ReaderPCMChunkAssembler(sampleRate: 48_000, milliseconds: 80)
        var combined = Data()
        for byte in sample { for block in framer.append(Data([byte])) { combined.append(block) } }
        if let final = framer.finish() { combined.append(final) }
        XCTAssertEqual(combined, sample.prefix(sample.count - 1)) // one incomplete final byte only
    }

    func testLargePCMCallbackIsSplitLinearlyWithoutByteLoss() {
        // A cold 48-kHz stream may deliver a multi-megabyte callback.
        // Exercise the fast path and the fragment reassembly path together.
        let bytes = Data((0..<2_000_001).map { UInt8($0 % 251) })
        var assembler = ReaderPCMChunkAssembler()
        var decoded = Data()
        for block in assembler.append(Data(bytes.prefix(5))) { decoded.append(block) }
        for block in assembler.append(Data(bytes.dropFirst(5))) { decoded.append(block) }
        if let tail = assembler.finish() { decoded.append(tail) }
        XCTAssertEqual(decoded, bytes.prefix(bytes.count - 1))
    }

    func testShortPassagesKeepExactUTF16Offsets() {
        let original = String(repeating: "甲乙🙂。", count: 190) + "最后。"
        let base = 1700
        let parts = ReaderSpeechPassageSplitter.split(original, offset: base)
        XCTAssertGreaterThan(parts.count, 2)
        XCTAssertEqual(parts.map(\.text).joined(), original)
        var cursor = base
        for part in parts {
            XCTAssertEqual(part.offset, cursor)
            XCTAssertLessThanOrEqual((part.text as NSString).length,
                                     ReaderSpeechPassageSplitter.hardUTF16 + 1)
            cursor += (part.text as NSString).length
        }
        XCTAssertEqual(cursor, base + (original as NSString).length)
    }

    func testPCMFormatSelectionAndCacheVersion() {
        XCTAssertTrue(ReaderSpeechAudioFormat.isSupported(24_000))
        XCTAssertTrue(ReaderSpeechAudioFormat.isSupported(48_000))
        XCTAssertFalse(ReaderSpeechAudioFormat.isSupported(44_100))
        XCTAssertEqual(ReaderSpeechAudioFormat.cacheVersion, 4)
    }

    func test24And48kCachesHaveIndependentKeysAndDuration() {
        let cache = ReaderSpeechDiskCache.shared
        let options = (text: "采样率对照🙂", voiceID: "zh-CN-YunxiNeural", rate: Float(1.0), accountKey: "test")
        let key24 = cache.key(text: options.text, voiceID: options.voiceID,
            rate: options.rate, accountKey: options.accountKey, sampleRate: 24_000)
        let key48 = cache.key(text: options.text, voiceID: options.voiceID,
            rate: options.rate, accountKey: options.accountKey, sampleRate: 48_000)
        XCTAssertNotEqual(key24, key48)
        let bytes = Data(repeating: 0, count: 96_000)
        let item24 = ReaderCachedSpeech(version: ReaderSpeechAudioFormat.cacheVersion,
            createdAt: Date(), marks: [], pcm: bytes, sampleRate: 24_000)
        let item48 = ReaderCachedSpeech(version: ReaderSpeechAudioFormat.cacheVersion,
            createdAt: Date(), marks: [], pcm: bytes, sampleRate: 48_000)
        XCTAssertEqual(item24.duration, 2, accuracy: 0.001)
        XCTAssertEqual(item48.duration, 1, accuracy: 0.001)
    }

    func testBoundaryMapperRejectsDistantRepeatedWords() {
        let text = "你好，你好。这是第一段。你好，这是第二段。"
        var map = ReaderSpeechMarkMapper(text: text, prefixLength: 120)
        let first = map.accept(raw: 120, ticks: 0, spoken: "你好")
        XCTAssertEqual(first?.position, 0)
        let second = map.accept(raw: 123, ticks: 2_000_000, spoken: "你好")
        XCTAssertEqual(second?.position, 3)
        XCTAssertNil(map.accept(raw: 500, ticks: 2_100_000, spoken: "第二段"))
    }

    func testSSMLEscapesSpecialCharactersAndTracksOpeningTag() {
        let spec = ReaderSpeechOfflineSynthesizer.ssml("甲&乙<丙>🙂", voice: "zh-CN-XiaoxiaoNeural", rate: 1.2)
        XCTAssertTrue(spec.body.contains("甲&amp;乙&lt;丙&gt;🙂"))
        XCTAssertTrue(spec.body.contains("rate=\"+20%\""))
        XCTAssertEqual(spec.prefix, (spec.body.components(separatedBy: "甲").first! as NSString).length)
    }

    func testElevenVoicePreviewsHaveStableCacheInputs() {
        XCTAssertEqual(MicrosoftVoices.all.count, 11)
        for voice in MicrosoftVoices.all {
            let text = ReaderVoicePreviewText.forVoice(voice.id)
            XCTAssertTrue(text.contains(voice.name))
            XCTAssertTrue(text.hasPrefix("你好"))
        }
    }
}
