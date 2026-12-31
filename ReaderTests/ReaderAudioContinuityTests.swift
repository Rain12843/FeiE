import XCTest
import AVFoundation
import Network
@testable import Reader

final class ReaderAudioContinuityTests: XCTestCase {
    private struct Arrival: Codable, Sendable {
        let seconds: Double
        let count: Int
    }
    private struct StreamReplay: Codable, Sendable {
        let audio: ReaderCachedSpeech
        let arrivals: [Arrival]
    }
    private final class ArrivalProbe: @unchecked Sendable {
        private let lock = NSLock()
        private let start = ProcessInfo.processInfo.systemUptime
        private var events: [Arrival] = []
        func record(_ count: Int) {
            lock.lock()
            events.append(.init(seconds: ProcessInfo.processInfo.systemUptime - start, count: count))
            lock.unlock()
        }
        var snapshot: [Arrival] { lock.lock(); defer { lock.unlock() }; return events }
    }
    private final class RenderProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var blocks: [(frames: Int, voiced: Bool)] = []
        private var rate: Double = 48_000
        func record(_ buffer: AVAudioPCMBuffer) {
            guard let samples = buffer.floatChannelData?[0] else { return }
            let count = Int(buffer.frameLength)
            var energy: Float = 0
            for i in 0..<count { energy += abs(samples[i]) }
            lock.lock()
            rate = buffer.format.sampleRate
            blocks.append((count, energy / Float(max(1, count)) > 0.001))
            lock.unlock()
        }
        var longestInternalSilence: Double {
            lock.lock(); defer { lock.unlock() }
            guard let first = blocks.firstIndex(where: { $0.voiced }),
                  let last = blocks.lastIndex(where: { $0.voiced }), last > first else { return .infinity }
            var gap = 0, longest = 0
            for block in blocks[first...last] {
                gap = block.voiced ? 0 : gap + block.frames
                longest = max(longest, gap)
            }
            return Double(longest) / rate
        }
        var voicedSpan: Double {
            lock.lock(); defer { lock.unlock() }
            guard let first = blocks.firstIndex(where: { $0.voiced }),
                  let last = blocks.lastIndex(where: { $0.voiced }) else { return 0 }
            return Double(blocks[first...last].reduce(0) { $0 + $1.frames }) / rate
        }
    }
    private static func tone(seconds: Double) -> Data {
        var values = [Int16]()
        let step = 2.0 * Double.pi * 440.0 / 48_000.0
        for index in 0..<Int(seconds * 48_000) {
            let sample = sin(Double(index) * step) * 8_000.0
            values.append(Int16(sample).littleEndian)
        }
        return values.withUnsafeBytes { Data($0) }
    }

    @MainActor
    func testStreamingJitterDoesNotInsertSilenceInsideAudio() async throws {
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try AVAudioSession.sharedInstance().setActive(true)
        let engine = AVAudioEngine()
        let player = try ReaderPCMPlayer(startupSeconds: ReaderPCMPlayer.streamingStartupSeconds(sampleRate: 48_000), engine: engine, sampleRate: 48_000)
        let probe = RenderProbe()
        engine.mainMixerNode.installTap(onBus: 0, bufferSize: 512, format: nil) { buffer, _ in probe.record(buffer) }
        defer { engine.mainMixerNode.removeTap(onBus: 0); player.stop() }
        let drained = expectation(description: "all audio rendered")
        player.onDrained = { drained.fulfill() }
        let audio = Self.tone(seconds: 3.44)
        let writer = Task.detached {
            // A short initial burst followed by network jitter. Thereafter supply
            // is faster than playback. The signal itself has no silent samples.
            player.write(Data(audio.prefix(23_040))) // 240 ms
            try await Task.sleep(for: .milliseconds(650))
            var offset = 23_040
            while offset < audio.count {
                let end = min(offset + 30_720, audio.count) // 320 ms
                player.write(Data(audio[offset..<end]))
                offset = end
                try await Task.sleep(for: .milliseconds(200))
            }
            player.closeInput()
        }
        defer { writer.cancel() }
        await fulfillment(of: [drained], timeout: 8)
        let gap = probe.longestInternalSilence
        print("[AudioContinuity] jitter longest internal silent gap: \(gap) s")
        XCTAssertLessThan(gap, 0.10, "Network burst timing must not become a mid-sentence gap")
    }

    @MainActor
    func testPassageTransitionReusesAudioEngineAndResetsPlaybackClock() async throws {
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try AVAudioSession.sharedInstance().setActive(true)
        let engine = AVAudioEngine()
        let player = try ReaderPCMPlayer(startupSeconds: 0.06, engine: engine, sampleRate: 48_000)
        defer { player.stop() }
        let first = expectation(description: "first passage drained")
        player.onDrained = { first.fulfill() }
        DispatchQueue.global(qos: .userInitiated).async {
            player.write(Self.tone(seconds: 0.24))
            player.closeInput()
        }
        await fulfillment(of: [first], timeout: 4)
        XCTAssertGreaterThan(player.playedSeconds, 0.20)
        XCTAssertTrue(engine.isRunning)
        let reused = await player.prepareNextPassage(startupSeconds: 0.06)
        XCTAssertTrue(reused)
        XCTAssertEqual(player.playedSeconds, 0, accuracy: 0.001)
        let second = expectation(description: "second passage drained")
        player.onDrained = { second.fulfill() }
        DispatchQueue.global(qos: .userInitiated).async {
            player.write(Self.tone(seconds: 0.28))
            player.closeInput()
        }
        await fulfillment(of: [second], timeout: 4)
        XCTAssertGreaterThan(player.playedSeconds, 0.24)
        XCTAssertTrue(engine.isRunning)
    }

    @MainActor
    func testCachedAudioRendersContinuouslyBeyondQueueCapacity() async throws {
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try AVAudioSession.sharedInstance().setActive(true)
        let engine = AVAudioEngine()
        let player = try ReaderPCMPlayer(startupSeconds: 0.06, engine: engine, sampleRate: 48_000)
        let probe = RenderProbe()
        engine.mainMixerNode.installTap(onBus: 0, bufferSize: 512, format: nil) { buffer, _ in probe.record(buffer) }
        defer { engine.mainMixerNode.removeTap(onBus: 0); player.stop() }
        let drained = expectation(description: "cached audio drained")
        player.onDrained = { drained.fulfill() }
        let audio = Self.tone(seconds: 6)
        DispatchQueue.global(qos: .userInitiated).async {
            player.write(audio)
            player.closeInput()
        }
        await fulfillment(of: [drained], timeout: 10)
        print("[AudioContinuity] cached longest internal silent gap: \(probe.longestInternalSilence) s")
        XCTAssertLessThan(probe.longestInternalSilence, 0.10)
    }

    @MainActor
    func testRecordedAzureSampleDoesNotGainRenderGaps() async throws {
        try await renderRecordedSample(delayed: false)
    }

    @MainActor
    func testRecordedAzureSampleWithLongDeliveryStallDoesNotGainRenderGaps() async throws {
        try await renderRecordedSample(delayed: true)
    }

    @MainActor
    private func renderRecordedSample(delayed: Bool) async throws {
        let bundle = Bundle(for: Self.self)
        guard let url = bundle.url(forResource: "AzureContinuitySample", withExtension: "cache") else { throw XCTSkip("缺少本地录音样本") }
        let sample = try PropertyListDecoder().decode(ReaderCachedSpeech.self, from: Data(contentsOf: url))
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try AVAudioSession.sharedInstance().setActive(true)
        let engine = AVAudioEngine()
        let player = try ReaderPCMPlayer(startupSeconds: delayed ? ReaderPCMPlayer.streamingStartupSeconds(sampleRate: 48_000) : 0.06, engine: engine, sampleRate: sample.sampleRate)
        let probe = RenderProbe()
        engine.mainMixerNode.installTap(onBus: 0, bufferSize: 512, format: nil) { buffer, _ in probe.record(buffer) }
        defer { engine.mainMixerNode.removeTap(onBus: 0); player.stop() }
        let drained = expectation(description: "recorded Azure sample drained")
        player.onDrained = { drained.fulfill() }
        let writer = Task.detached {
            if delayed {
                player.write(Data(sample.pcm.prefix(115_200))) // 1.2 seconds
                try await Task.sleep(for: .seconds(3))
                var offset = 115_200
                while offset < sample.pcm.count {
                    let end = min(sample.pcm.count, offset + 92_160)
                    player.write(Data(sample.pcm[offset..<end]))
                    offset = end
                    try await Task.sleep(for: .milliseconds(500))
                }
            } else { player.write(sample.pcm) }
            player.closeInput()
        }
        defer { writer.cancel() }
        await fulfillment(of: [drained], timeout: 22)
        let addedSilence = probe.voicedSpan - Self.voicedSpan(of: sample.pcm, sampleRate: sample.sampleRate)
        print("[AudioContinuity] recorded Azure source: \(Self.voicedSpan(of: sample.pcm, sampleRate: sample.sampleRate)) s, rendered: \(probe.voicedSpan) s, added: \(addedSilence) s")
        XCTAssertGreaterThan(probe.voicedSpan, 0)
        XCTAssertLessThan(addedSilence, 0.30)
    }

    @MainActor
    func testUnderrunWaitsForReservoirInsteadOfPlayingTinyFragments() async throws {
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try AVAudioSession.sharedInstance().setActive(true)
        let player = try ReaderPCMPlayer(startupSeconds: 0.06, sampleRate: 48_000)
        defer { player.stop() }
        let waiting = expectation(description: "underflow enters buffering")
        let resumed = expectation(description: "refill resumes")
        let drained = expectation(description: "final short tail drains")
        player.onBufferingChange = { buffering in
            if buffering { waiting.fulfill() } else { resumed.fulfill() }
        }
        player.onDrained = { drained.fulfill() }
        player.write(Self.tone(seconds: 0.32))
        await fulfillment(of: [waiting], timeout: 3)
        let position = player.playedSeconds
        player.write(Self.tone(seconds: 0.16))
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(player.playedSeconds, position, "A tiny fragment must wait for a stable reservoir")
        // EOF must release a short final tail even below the refill threshold.
        player.closeInput()
        await fulfillment(of: [resumed, drained], timeout: 3)
        XCTAssertGreaterThan(player.playedSeconds, position)
    }

    @MainActor
    func testUserPauseWinsOverNetworkRefill() async throws {
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try AVAudioSession.sharedInstance().setActive(true)
        let engine = AVAudioEngine()
        let player = try ReaderPCMPlayer(startupSeconds: 0.06, engine: engine, sampleRate: 48_000)
        defer { player.stop() }
        let waiting = expectation(description: "network stalled")
        let drained = expectation(description: "resumed audio drained")
        player.onBufferingChange = { if $0 { waiting.fulfill() } }
        player.onDrained = { drained.fulfill() }
        player.write(Self.tone(seconds: 0.32))
        await fulfillment(of: [waiting], timeout: 3)
        // Resume can report the still-buffering state again. This expectation
        // observes only the initial underflow, not subsequent state snapshots.
        player.onBufferingChange = nil
        player.pause()
        let position = player.playedSeconds
        player.write(Self.tone(seconds: 1.44))
        player.closeInput()
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(engine.isRunning)
        XCTAssertEqual(player.playedSeconds, position)
        player.resume()
        await fulfillment(of: [drained], timeout: 4)
        XCTAssertGreaterThan(player.playedSeconds, position)
    }

    @MainActor
    func testRepeatedStarvationRequiresLargerRefill() async throws {
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try AVAudioSession.sharedInstance().setActive(true)
        let player = try ReaderPCMPlayer(startupSeconds: 0.06, sampleRate: 48_000)
        defer { player.stop() }
        let first = expectation(description: "first underrun")
        let second = expectation(description: "second underrun")
        let drained = expectation(description: "drained")
        var underruns = 0
        var resumes = 0
        player.onBufferingChange = { buffering in
            if buffering {
                underruns += 1
                if underruns == 1 { first.fulfill() }
                if underruns == 2 { second.fulfill() }
            } else { resumes += 1 }
        }
        player.onDrained = { drained.fulfill() }
        player.write(Self.tone(seconds: 0.24))
        await fulfillment(of: [first], timeout: 2)
        player.write(Self.tone(seconds: 1.44))
        await fulfillment(of: [second], timeout: 3)
        XCTAssertEqual(resumes, 1)
        let before = player.playedSeconds
        player.write(Self.tone(seconds: 1.44))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(player.playedSeconds, before, "Repeated starvation must not restart on the old small reserve")
        XCTAssertEqual(resumes, 1)
        player.write(Self.tone(seconds: 0.48))
        player.closeInput()
        await fulfillment(of: [drained], timeout: 4)
        XCTAssertEqual(resumes, 2)
    }

    @MainActor
    func testFirstAudioIsNotPublishedWhileUserPaused() async throws {
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try AVAudioSession.sharedInstance().setActive(true)
        let player = try ReaderPCMPlayer(sampleRate: 48_000)
        defer { player.stop() }
        var firstAudioCount = 0
        let drained = expectation(description: "short clip drained")
        player.onFirstAudio = { firstAudioCount += 1 }
        player.onDrained = { drained.fulfill() }
        player.pause()
        player.write(Self.tone(seconds: 0.4))
        player.closeInput()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(firstAudioCount, 0)
        player.resume()
        await fulfillment(of: [drained], timeout: 3)
        XCTAssertEqual(firstAudioCount, 1)
    }

    @MainActor
    func testCapturedWiFi48kArrivalTimelineRendersWithoutAddedGaps() async throws {
        guard let url = Bundle(for: Self.self).url(forResource: "WiFi48kReplay", withExtension: "plist") else { throw XCTSkip("缺少本地录音样本") }
        let replay = try PropertyListDecoder().decode(StreamReplay.self, from: Data(contentsOf: url))
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try AVAudioSession.sharedInstance().setActive(true)
        let engine = AVAudioEngine()
        let player = try ReaderPCMPlayer(startupSeconds: ReaderPCMPlayer.streamingStartupSeconds(sampleRate: 48_000),
            engine: engine, sampleRate: replay.audio.sampleRate)
        let probe = RenderProbe()
        engine.mainMixerNode.installTap(onBus: 0, bufferSize: 512, format: nil) { buffer, _ in probe.record(buffer) }
        defer { engine.mainMixerNode.removeTap(onBus: 0); player.stop() }
        let drained = expectation(description: "captured Wi-Fi replay drained")
        player.onDrained = { drained.fulfill() }
        let writer = Task.detached {
            let start = ProcessInfo.processInfo.systemUptime
            let first = replay.arrivals.first?.seconds ?? 0
            var cursor = 0
            for arrival in replay.arrivals {
                let delay = arrival.seconds - first - (ProcessInfo.processInfo.systemUptime - start)
                if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
                let end = min(replay.audio.pcm.count, cursor + arrival.count)
                player.write(Data(replay.audio.pcm[cursor..<end]))
                cursor = end
            }
            player.closeInput()
        }
        defer { writer.cancel() }
        await fulfillment(of: [drained], timeout: 25)
        let added = probe.voicedSpan - Self.voicedSpan(of: replay.audio.pcm, sampleRate: replay.audio.sampleRate)
        print("[AudioContinuity] captured Wi-Fi 48k added silence: \(added)s")
        XCTAssertGreaterThan(probe.voicedSpan, 0)
        XCTAssertLessThan(added, 0.30)
    }

    @MainActor
    func testLiveAzureAudioDoesNotGainRenderGaps() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["READER_RUN_AZURE_AUDIO_TEST"] == "1",
                          "Explicit live-Azure test run required")
        guard let credential = AzureSpeechKeychain.load() else {
            throw XCTSkip("No saved Azure credential on this test device")
        }
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try AVAudioSession.sharedInstance().setActive(true)
        let engine = AVAudioEngine()
        let requestedRate = Int(ProcessInfo.processInfo.environment["READER_TEST_SAMPLE_RATE"] ?? "") ?? ReaderSpeechAudioFormat.sampleRate
        let voice = ProcessInfo.processInfo.environment["READER_TEST_VOICE"] ?? MicrosoftVoices.defaultID
        let rate = Float(ProcessInfo.processInfo.environment["READER_TEST_RATE"] ?? "") ?? 1
        let reserve = Double(ProcessInfo.processInfo.environment["READER_TEST_RESERVE"] ?? "")
            ?? ReaderPCMPlayer.streamingStartupSeconds(sampleRate: requestedRate)
        let player = try ReaderPCMPlayer(startupSeconds: reserve, engine: engine, sampleRate: requestedRate)
        let probe = RenderProbe()
        engine.mainMixerNode.installTap(onBus: 0, bufferSize: 512, format: nil) { buffer, _ in probe.record(buffer) }
        defer { engine.mainMixerNode.removeTap(onBus: 0); player.stop() }
        let playbackStart = ProcessInfo.processInfo.systemUptime
        var firstSound: Double?
        player.onFirstAudio = { firstSound = ProcessInfo.processInfo.systemUptime - playbackStart }
        let drained = expectation(description: "live speech rendered")
        player.onDrained = { drained.fulfill() }
        let feed = DispatchQueue(label: "ReaderTests.liveAudio", qos: .userInitiated)
        let arrivals = ArrivalProbe()
        let background: Task<Void, Error>? = ProcessInfo.processInfo.environment["READER_TEST_LONG_STREAM"] == "1" ? Task {
            _ = try await ReaderSpeechSynthesis.request(
                text: String(repeating: "这是下一段正文的预取测试，用来确认后台合成不会影响正在播放的声音。", count: 5),
                voice: voice, rate: rate, credential: credential,
                sampleRate: requestedRate, kind: "continuity-prefetch-" + UUID().uuidString, priority: .prefetch)
        } : nil
        defer { background?.cancel() }
        let synthesis = Task {
            try await ReaderSpeechSynthesis.request(
                text: String(repeating: "这是一段用于检查连续朗读的语音，我们正在验证音频能否平稳播放，并确认句子中间不会因为播放缓冲不足而出现额外的停顿。",
                    count: ProcessInfo.processInfo.environment["READER_TEST_LONG_STREAM"] == "1" ? 3 : 1),
                voice: voice, rate: rate, credential: credential,
                sampleRate: requestedRate,
                kind: "continuity-test-" + UUID().uuidString, priority: .playback,
                onAudio: { data in
                    arrivals.record(data.count)
                    feed.async { player.write(data) }
                })
        }
        let timeout = Task { try await Task.sleep(for: .seconds(45)); synthesis.cancel() }
        defer { timeout.cancel(); synthesis.cancel() }
        let delivery = try await synthesis.value
        // Retain only the authorized synthetic sample and arrival timings. This
        // permits exact offline replay without further Azure requests or keys.
        let events = arrivals.snapshot
        let first = events.first?.seconds ?? 0
        let last = events.last?.seconds ?? 0
        let gaps = zip(events.dropFirst(), events).map { $0.seconds - $1.seconds }
        print("[AudioContinuity] sampleRate=\(requestedRate) voice=\(voice) rate=\(rate) reserve=\(reserve)s first=\(first)s last=\(last)s maxArrivalGap=\(gaps.max() ?? 0)s duration=\(delivery.audio.duration)s")
        let replay = StreamReplay(audio: delivery.audio, arrivals: events)
        let replayURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReaderAudioContinuityReplay.plist")
        try await Task.detached {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            try encoder.encode(replay).write(to: replayURL, options: .atomic)
        }.value
        if !delivery.isProducer { feed.async { player.write(delivery.audio.pcm) } }
        feed.async { player.closeInput() }
        await fulfillment(of: [drained], timeout: max(10, delivery.audio.duration + 5))
        // Compare with synthesized PCM itself, retaining its intentional pauses.
        let sourceSpan = Self.voicedSpan(of: delivery.audio.pcm, sampleRate: delivery.audio.sampleRate)
        let addedSilence = probe.voicedSpan - sourceSpan
        print("[AudioContinuity] firstSound=\(firstSound ?? -1)s")
        print("[AudioContinuity] Azure source span: \(sourceSpan) s, rendered span: \(probe.voicedSpan) s, added: \(addedSilence) s")
        XCTAssertGreaterThan(probe.voicedSpan, 0)
        XCTAssertLessThan(addedSilence, 0.30, "Output added silence not present in Azure PCM")
    }

    @MainActor
    func testLive48kEngineAcrossMultiplePassages() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["READER_RUN_AZURE_AUDIO_TEST"] == "1", "Explicit live test required")
        let credential = try XCTUnwrap(AzureSpeechKeychain.load(), "Saved Azure credential required")
        let monitor = NWPathMonitor()
        let pathReady = expectation(description: "network interface")
        let expectedPath = ProcessInfo.processInfo.environment["READER_TEST_NETWORK"] ?? "wifi"
        monitor.pathUpdateHandler = { path in
            print("[EngineAcceptance] wifi=\(path.usesInterfaceType(.wifi)) cellular=\(path.usesInterfaceType(.cellular)) expensive=\(path.isExpensive)")
            XCTAssertTrue(path.usesInterfaceType(expectedPath == "wifi" ? .wifi : .cellular), "Wrong acceptance network")
            pathReady.fulfill()
            monitor.cancel()
        }
        monitor.start(queue: DispatchQueue(label: "ReaderTests.network"))
        defer { monitor.cancel() }
        await fulfillment(of: [pathReady], timeout: 4)
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: ReaderSpeechAudioFormat.preferenceKey)
        defaults.set(48_000, forKey: ReaderSpeechAudioFormat.preferenceKey)
        defer {
            if let previous { defaults.set(previous, forKey: ReaderSpeechAudioFormat.preferenceKey) }
            else { defaults.removeObject(forKey: ReaderSpeechAudioFormat.preferenceKey) }
        }
        let voice = "zh-CN-XiaochenNeural"
        let rate: Float = 1.3
        let nonce = String(UUID().uuidString.prefix(6))
        let paragraphs = (1...4).map { index in
            "第\(index)段，网络验收编号\(nonce)。" + String(repeating: "我们正在检查真实网络下的连续朗读，文字应该按照正确的顺序播放，段落之间保持自然衔接。即使缓存正在保存，下一段的合成也应该及时开始，不能等待磁盘完成写入。", count: 2)
        }
        let text = paragraphs.joined(separator: "\n")
        let slices = ReaderSpeechPassageSplitter.split(text, offset: 0)
        let cache = ReaderSpeechDiskCache.shared
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try AVAudioSession.sharedInstance().setActive(true)
        let probe = RenderProbe()
        let engine = AVAudioEngine()
        engine.mainMixerNode.installTap(onBus: 0, bufferSize: 512, format: nil) { buffer, _ in probe.record(buffer) }
        let manager = SpeechManager(cache: cache, credentialProvider: { credential }, engineFactory: { engine })
        let drained = expectation(description: "all live passages completed")
        var finished = false
        var bufferingEpisodes = 0
        var wasBuffering = false
        var lastPosition = -1
        manager.onPlaybackStateChange = {
            if manager.isBuffering && !wasBuffering { bufferingEpisodes += 1 }
            wasBuffering = manager.isBuffering
            if !manager.isActive && !finished { finished = true; drained.fulfill() }
        }
        manager.onAudiblePositionChange = {
            if let position = manager.readingUTF16Position {
                XCTAssertGreaterThanOrEqual(position, lastPosition)
                lastPosition = position
            }
        }
        defer { manager.stop(); engine.mainMixerNode.removeTap(onBus: 0) }
        let start = ProcessInfo.processInfo.systemUptime
        manager.toggle(chunks: [text], rate: rate, voiceID: voice, sourceOffsets: [0])
        await fulfillment(of: [drained], timeout: 240)
        XCTAssertNil(manager.lastError)
        XCTAssertGreaterThan(lastPosition, (slices.last?.offset ?? 0))
        var source = Data()
        for slice in slices {
            let key = cache.key(text: slice.text, voiceID: voice, rate: rate, accountKey: credential, sampleRate: 48_000)
            let audio = await cache.load(key)
            let verified = try XCTUnwrap(audio, "Missing completed passage audio")
            XCTAssertEqual(verified.sampleRate, 48_000)
            source.append(verified.pcm)
        }
        let expected = Self.voicedSpan(of: source, sampleRate: 48_000)
        let added = probe.voicedSpan - expected
        print("[EngineAcceptance] network=\(expectedPath) voice=\(voice) rate=\(rate) sampleRate=48000 passages=\(slices.count) source=\(expected)s rendered=\(probe.voicedSpan)s added=\(added)s bufferingEpisodes=\(bufferingEpisodes) wall=\(ProcessInfo.processInfo.systemUptime - start)s")
        XCTAssertGreaterThan(expected, 60, "Acceptance must cover sustained real playback")
        XCTAssertGreaterThan(probe.voicedSpan, 0)
        XCTAssertLessThan(added, 0.8, "Excess silence across actual engine passage transitions")
        await cache.flushPendingWrites()
        let bytes = await cache.diskBytes()
        XCTAssertLessThanOrEqual(bytes, ReaderSpeechDiskCache.bookLimit + ReaderSpeechDiskCache.previewLimit)
    }

    private static func voicedSpan(of pcm: Data, sampleRate: Int = 48_000) -> Double {
        var first: Int?, last: Int?
        pcm.withUnsafeBytes { raw in
            let count = raw.count / 2
            for start in stride(from: 0, to: count, by: 512) {
                let end = min(start + 512, count)
                var energy = 0.0
                for i in start..<end {
                    let bits = UInt16(raw[i * 2]) | (UInt16(raw[i * 2 + 1]) << 8)
                    energy += abs(Double(Int16(bitPattern: bits))) / 32768.0
                }
                if energy / Double(end - start) > 0.001 {
                    if first == nil { first = start }
                    last = end
                }
            }
        }
        guard let first, let last else { return 0 }
        return Double(last - first) / Double(sampleRate)
    }
}
