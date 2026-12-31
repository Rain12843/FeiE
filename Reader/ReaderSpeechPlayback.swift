import SwiftUI
import Combine
import AVFoundation
import MicrosoftCognitiveServicesSpeech
import UniformTypeIdentifiers
import PDFKit
import CoreText
import CryptoKit
import Security

// MARK: - 文本分块（防止16万字排版卡死）
enum TextChunker {
    static func make(_ input: String) -> [String] {
        var result: [String] = []
        var buffer = ""
        var length = 0

        for character in input {
            buffer.append(character)
            length += 1

            let naturalEnd = character == "\n" || character == "。" ||
                             character == "！" || character == "？" ||
                             character == "." || character == "!" || character == "?"

            if (length >= 450 && naturalEnd) || length >= 600 {
                if !buffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    result.append(buffer)
                }
                buffer = ""
                length = 0
            }
        }

        if !buffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            result.append(buffer)
        }
        return result
    }
}

// Exact UTF-16 source coordinates, without searching/re-trimming text after splitting.
// A source location must never depend on repeated strings found elsewhere in a book.
enum ReaderSpeechIndexer {
    static func split(_ source: String) -> (pieces: [String], positions: [Int?]) {
        var pieces: [String] = []
        var positions: [Int?] = []
        var buffer = ""
        var startUTF16 = 0
        var cursorUTF16 = 0
        var characters = 0
        func appendIfContent() {
            guard !buffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            pieces.append(buffer)
            positions.append(startUTF16)
        }
        for character in source {
            let value = String(character)
            buffer.append(value)
            cursorUTF16 += value.utf16.count
            characters += 1
            let punctuation = "。！？.!?\n".contains(character)
            if (characters >= 450 && punctuation) || characters >= 600 {
                appendIfContent()
                buffer = ""
                startUTF16 = cursorUTF16
                characters = 0
            }
        }
        appendIfContent()
        return (pieces, positions)
    }
}

// Keep Azure requests short without breaking source UTF-16 coordinates.
// A 700-character request can produce more than a minute of audio; a future
// passage that is still synthesizing when playback reaches it can block the
// foreground and cause repeated silences. Natural punctuation is preferred.
enum ReaderSpeechPassageSplitter {
    static let preferredUTF16 = 170
    static let hardUTF16 = 245
    /// A short first request enables streaming without preparing a full passage.
    static func switchSlices(_ text: String, offset: Int?) -> [(text: String, offset: Int?)] {
        var end = text.startIndex
        var units = 0
        while end < text.endIndex {
            let next = text.index(after: end)
            let length = text[end..<next].utf16.count
            if units > 0 && units + length > 60 { break }
            units += length
            let punctuation = "。！？.!?，,；;：:\n".contains(text[end])
            end = next
            if units >= 20 && punctuation { break }
        }
        guard end > text.startIndex else { return [] }
        return [(String(text[..<end]), offset)] + split(String(text[end...]), offset: offset.map { $0 + units })
    }
    static func split(_ text: String, offset: Int?) -> [(text: String, offset: Int?)] {
        guard !text.isEmpty else { return [] }
        var pieces: [(text: String, offset: Int?)] = []
        var part = ""
        var partLength = 0
        var utf16Cursor = 0
        var partStart = 0
        func appendPart() {
            guard !part.isEmpty else { return }
            if !part.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                pieces.append((part, offset.map { $0 + partStart }))
            }
            part = ""
            partLength = 0
            partStart = utf16Cursor
        }
        for char in text {
            let value = String(char)
            let length = value.utf16.count
            part += value
            partLength += length
            utf16Cursor += length
            let endsSentence = "。！？.!?\n".contains(char)
            let endsClause = "，,；;：:".contains(char)
            if (partLength >= 95 && endsSentence)
                || (partLength >= preferredUTF16 && endsClause)
                || partLength >= hardUTF16 {
                appendPart()
            }
        }
        appendPart()
        return pieces
    }
}

// Non-sensitive timing markers for the Xcode debug console.
// Logs numbers only: never spoken text, Keychain values or subscription IDs.
final class ReaderSpeechTimingProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let start = ProcessInfo.processInfo.systemUptime
    private var firstPacket: TimeInterval?
    private var bytes = 0
    func received(_ count: Int) {
        lock.lock()
        if firstPacket == nil { firstPacket = ProcessInfo.processInfo.systemUptime - start }
        bytes += count
        lock.unlock()
    }
    func snapshot() -> (elapsed: Double, firstPCM: Double?, bytes: Int) {
        lock.lock(); defer { lock.unlock() }
        return (ProcessInfo.processInfo.systemUptime - start, firstPacket, bytes)
    }
}

// MARK: - Microsoft Azure Speech: 仅保留已验证可用的 11 个中文音色
struct MicrosoftVoice: Identifiable {
    let name: String
    let id: String
    let group: String
}

enum MicrosoftVoices {
    static let all: [MicrosoftVoice] = [
        .init(name: "云泽", id: "zh-CN-YunzeNeural", group: "男声"),
        .init(name: "云希", id: "zh-CN-YunxiNeural", group: "男声"),
        .init(name: "云扬", id: "zh-CN-YunyangNeural", group: "男声"),
        .init(name: "云健", id: "zh-CN-YunjianNeural", group: "男声"),
        .init(name: "云枫", id: "zh-CN-YunfengNeural", group: "男声"),
        .init(name: "云野", id: "zh-CN-YunyeNeural", group: "男声"),
        .init(name: "晓秋", id: "zh-CN-XiaoqiuNeural", group: "女声"),
        .init(name: "晓辰", id: "zh-CN-XiaochenNeural", group: "女声"),
        .init(name: "晓涵", id: "zh-CN-XiaohanNeural", group: "女声"),
        .init(name: "晓梦", id: "zh-CN-XiaomengNeural", group: "女声"),
        .init(name: "晓晓", id: "zh-CN-XiaoxiaoNeural", group: "女声")
    ]
    static let defaultID = "zh-CN-XiaoxiaoNeural"
    static func name(for id: String) -> String {
        all.first(where: { $0.id == id })?.name ?? "晓晓"
    }
    static func isSupported(_ id: String) -> Bool { all.contains { $0.id == id } }
}

// 密钥只保存在本机 Keychain，不放在源代码或 UserDefaults 中。
enum AzureSpeechKeychain {
    private static let service = "Reader.AzureSpeech"
    // Preserve the legacy default-region credential without copying secrets.
    private static func account(for region: String) -> String {
        region == ReaderAzureConfiguration.defaultRegion ? "northcentralus.F0" : "region." + region
    }
    static func load(region: String = ReaderAzureConfiguration.region) -> String? {
        guard let region = ReaderAzureConfiguration.normalized(region) else { return nil }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account(for: region),
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8), !value.isEmpty else { return nil }
        return value
    }
    @discardableResult
    static func save(_ raw: String, region: String = ReaderAzureConfiguration.region) -> Bool {
        guard let region = ReaderAzureConfiguration.normalized(region) else { return false }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, let data = value.data(using: .utf8) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account(for: region)
        ]
        let updates: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, updates as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var newItem = query
        newItem[kSecValueData as String] = data
        newItem[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(newItem as CFDictionary, nil) == errSecSuccess
    }
    static func delete(region: String = ReaderAzureConfiguration.region) {
        guard let region = ReaderAzureConfiguration.normalized(region) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account(for: region)
        ]
        SecItemDelete(query as CFDictionary)
    }
}

enum AzureSpeechAPI {
    private static let format = "audio-16khz-128kbitrate-mono-mp3"
    // 使用独立会话，避免旧 keep-alive 连接以及 URLCache 干扰语音下载。
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 100
        config.httpMaximumConnectionsPerHost = 2
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    private static func isMP3(_ data: Data) -> Bool {
        guard data.count > 1024 else { return false }
        if data.starts(with: Data("ID3".utf8)) { return true }
        return data[0] == 0xFF && (data[1] & 0xE0) == 0xE0
    }

    private static func makeError(_ message: String, code: Int) -> NSError {
        NSError(domain: "Reader.AzureSpeech", code: code,
                userInfo: [NSLocalizedDescriptionKey: message])
    }

    private static func explain(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorTimedOut:
                return "Azure 语音合成请求超时（-1001）。短句试听已可用；正文已自动分段并支持重试。如持续发生，请检查 Azure 接口响应时间。"
            case NSURLErrorNotConnectedToInternet:
                return "模拟器当前没有可用网络（-1009）。请检查 Wi-Fi、网络代理和 VPN。"
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
                return "无法解析微软语音服务器（\(ns.code)）。请检查 DNS 或代理设置。"
            case NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost:
                return "与 Azure 语音服务器连接中断（\(ns.code)）。请检查模拟器网络、代理或 VPN。"
            case NSURLErrorSecureConnectionFailed:
                return "Azure TLS 安全连接失败（-1200）。请检查代理证书与系统时间。"
            default: break
            }
        }
        return error.localizedDescription
    }

    // 保留 REST GET/POST 的独立网络诊断；正文和试听使用 Speech SDK。
    // 这样 GET 可达但 POST 超时会被明确区分，避免错怪 API Key。
    static func testConnection(apiKey raw: String, region: String = ReaderAzureConfiguration.region,
                               completion: @escaping (String) -> Void) {
        guard let region = ReaderAzureConfiguration.normalized(region),
              let url = ReaderAzureConfiguration.endpoint(region: region),
              let voicesURL = ReaderAzureConfiguration.endpoint(region: region, voices: true) else {
            completion("请填写有效的 Azure Speech 资源区域。"); return
        }
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { completion("请先填写 Azure Speech 密钥。"); return }
        var request = URLRequest(url: voicesURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue(key, forHTTPHeaderField: "Ocp-Apim-Subscription-Key")
        request.setValue("Reader-iOS", forHTTPHeaderField: "User-Agent")
        session.dataTask(with: request) { data, response, error in
            if let error {
                DispatchQueue.main.async { completion("Azure 列表接口连接失败：" + explain(error)) }
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                let detail = data.flatMap { String(data: $0.prefix(130), encoding: .utf8) } ?? ""
                let message = status == 401 || status == 403
                    ? "已连接服务器，鉴权 HTTP \(status)。请核对密钥与 \(region) 区域。"
                    : "Azure 列表接口 HTTP \(status)：\(detail)"
                DispatchQueue.main.async { completion(message) }
                return
            }

            // 检查与试听相同的 POST 端点和 MP3 格式（不依赖磁盘缓存）。
            let sample = """
            <speak version="1.0" xml:lang="zh-CN"><voice name="zh-CN-XiaoxiaoNeural">你好，这是 Reader 的网络连接测试。</voice></speak>
            """
            var probe = URLRequest(url: url)
            probe.httpMethod = "POST"
            probe.timeoutInterval = 25
            probe.httpBody = Data(sample.utf8)
            probe.setValue(key, forHTTPHeaderField: "Ocp-Apim-Subscription-Key")
            probe.setValue("application/ssml+xml", forHTTPHeaderField: "Content-Type")
            probe.setValue(format, forHTTPHeaderField: "X-Microsoft-OutputFormat")
            probe.setValue("Reader-iOS", forHTTPHeaderField: "User-Agent")
            session.dataTask(with: probe) { audio, response, error in
                let message: String
                if let error {
                    message = "密钥与服务器连接正常（GET 200），但语音合成 POST 失败：" + explain(error)
                } else {
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    if status == 200, let audio, isMP3(audio) {
                        message = "Azure 连接与实际语音合成均成功（GET/POST 200；音频 \(audio.count) 字节）。可以尝试试听。"
                    } else {
                        let detail = audio.flatMap { String(data: $0.prefix(120), encoding: .utf8) } ?? ""
                        message = "Azure 列表接口成功，但语音合成返回 HTTP \(status)：\(detail)"
                    }
                }
                DispatchQueue.main.async { completion(message) }
            }.resume()
        }.resume()
    }


}

// MARK: - Azure PCM playback, owned by Reader (not SDK's speaker).
// The actual audio playhead can pause immediately without stopping synthesis.
// Mutable render state is protected by stateLock/inputLock and audioQueue.
// Install callbacks before submitting PCM.
final class ReaderPCMPlayer: @unchecked Sendable {
    // The captured 48-kHz arrival trace exhausts both 2.0s and 3.2s
    // reserves despite a high link-speed test. Reserve audio duration, not a
    // fixed wall-clock delay: a fast connection fills this almost immediately.
    static func streamingStartupSeconds(sampleRate: Int) -> Double {
        sampleRate == 48_000 ? 7.2 : 2.0
    }
    private static let maximumReserveSeconds = 7.2 // Must fit the 8s scheduling window.
    private let engine: AVAudioEngine
    private let node = AVAudioPlayerNode()
    private let pitch = AVAudioUnitTimePitch()
    private let format: AVAudioFormat
    private var startupFrames: Int
    private var recoveryFrames: Int
    private var underrunCount = 0
    // Audio callbacks must never block waiting for playback callbacks. An
    // in-memory backlog is drained into AVAudioPlayerNode in an 8-second window.
    // The ~245-UTF16 passage cap bounds this backlog without semaphore waits.
    private var pendingBlocks: [Data] = [] // audioQueue only
    private var pendingBlockCursor = 0      // audioQueue only
    private var pendingFrames = 0           // audioQueue only
    private let maxAheadSeconds = 8.0
    private let audioQueue = DispatchQueue(label: "ReaderPCMPlayer.schedule", qos: .userInitiated)
    private let inputLock = NSLock()
    private var assembler: ReaderPCMChunkAssembler
    private let stateLock = NSLock()
    private var valid = true
    private var started = false
    private var paused = false
    private var closed = false
    private var scheduled = 0
    private var played = 0
    private var bufferedFrames = 0
    private var playedFrames: Int64 = 0
    private var playbackGeneration: UInt64 = 0
    // Unlike playbackGeneration, this changes only between passages. A pause
    // must not invalidate the completion of audio already queued to the node.
    private var passageGeneration: UInt64 = 0
    private var firstBuffer = true
    private var hasUnderrun = false
    private var rebuffering = false
    private var previousInput: Float = 0
    private var previousOutput: Float = 0
    private var configurationObserver: NSObjectProtocol?
    var onFirstAudio: (() -> Void)?
    var onDrained: (() -> Void)?
    var onPlaybackFailure: ((Error) -> Void)?
    var onBufferingChange: ((Bool) -> Void)?

    private var isValid: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return valid
    }

    init(startupSeconds: Double = 0.22, engine: AVAudioEngine = AVAudioEngine(),
         sampleRate: Int = ReaderSpeechAudioFormat.sampleRate) throws {
        guard ReaderSpeechAudioFormat.isSupported(sampleRate) else {
            throw NSError(domain: "ReaderPCMPlayer", code: 3,
                userInfo: [NSLocalizedDescriptionKey: "无效的 PCM 采样率"])
        }
        self.engine = engine
        format = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 1)!
        startupFrames = Int(Double(sampleRate) * min(Self.maximumReserveSeconds, max(0.10, startupSeconds)))
        recoveryFrames = max(startupFrames, Int(Double(sampleRate) * 1.2))
        assembler = ReaderPCMChunkAssembler(sampleRate: sampleRate, milliseconds: 120)
        engine.attach(node)
        engine.attach(pitch)
        engine.connect(node, to: pitch, format: format)
        engine.connect(pitch, to: engine.mainMixerNode, format: format)
        engine.prepare()
        try engine.start()
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.stateLock.lock()
            let needsRecovery = self.valid && self.started && !self.paused
            self.stateLock.unlock()
            guard needsRecovery && !self.engine.isRunning else { return }
            self.onPlaybackFailure?(NSError(domain: "ReaderAudioRoute", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "音频输出设备已改变"]))
        }
    }

    deinit {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
    }

    // Reuse the AVAudioEngine and its graph across *normal* passage boundaries.
    // Previously every 200-700 characters destroyed the graph and created a
    // new engine, producing repeated output-route reconfiguration and gaps.
    // Explicit stop/seek/voice-switch still tears down the old player.
    func prepareNextPassage(startupSeconds: Double) async -> Bool {
        await withCheckedContinuation { continuation in
            audioQueue.async { [self] in
                stateLock.lock()
                guard valid, closed, scheduled == played,
                      pendingBlockCursor == pendingBlocks.count else {
                    stateLock.unlock()
                    continuation.resume(returning: false)
                    return
                }
                stateLock.unlock()
                // Keep the node's render clock running across passages. Input
                // is held off-node until the next reserve is ready, so a network
                // miss cannot start playing an underfilled fragment.
                inputLock.lock()
                assembler = ReaderPCMChunkAssembler(sampleRate: Int(format.sampleRate), milliseconds: 120)
                inputLock.unlock()
                stateLock.lock()
                guard valid else {
                    stateLock.unlock()
                    continuation.resume(returning: false)
                    return
                }
                let sampleRate = format.sampleRate
                startupFrames = Int(sampleRate * min(Self.maximumReserveSeconds, max(0.10, startupSeconds)))
                recoveryFrames = max(startupFrames, Int(sampleRate * 1.2))
                underrunCount = 0
                started = false
                paused = false
                closed = false
                scheduled = 0
                played = 0
                bufferedFrames = 0
                playedFrames = 0
                firstBuffer = true
                hasUnderrun = false
                rebuffering = false
                previousInput = 0
                previousOutput = 0
                playbackGeneration &+= 1
                passageGeneration &+= 1
                stateLock.unlock()
                pendingBlocks.removeAll(keepingCapacity: false)
                pendingBlockCursor = 0
                pendingFrames = 0
                pitch.rate = 1.0 // New passage uses its own SSML rate.
                continuation.resume(returning: true)
            }
        }
    }

    var playedSeconds: TimeInterval {
        stateLock.lock()
        let frames = playedFrames
        stateLock.unlock()
        return Double(frames) / format.sampleRate
    }

    // Assemble on the feeding queue, then hand immutable blocks to the audio
    // scheduling queue. Neither the SDK callback nor cache replay waits on a
    // semaphore, even when the entire cached passage is already in memory.
    func write(_ bytes: Data) {
        guard isValid, !bytes.isEmpty else { return }
        inputLock.lock()
        let segments = assembler.append(bytes)
        inputLock.unlock()
        guard !segments.isEmpty else { return }
        audioQueue.async { [weak self] in
            guard let self, self.isValid else { return }
            self.pendingBlocks.append(contentsOf: segments)
            self.pendingFrames += segments.reduce(0) { $0 + $1.count / 2 }
            self.pumpPendingBlocks()
        }
    }

    /// audioQueue only: schedule at most eight seconds ahead, without blocking
    /// the producer. Completed buffers cause the next blocks to be scheduled.
    private func pumpPendingBlocks() {
        guard isValid else { return }
        stateLock.lock()
        let canSchedule = started || pendingFrames >= startupFrames || closed
        stateLock.unlock()
        guard canSchedule else { return }
        let limit = Int(format.sampleRate * maxAheadSeconds)
        while pendingBlockCursor < pendingBlocks.count {
            stateLock.lock()
            let ahead = bufferedFrames
            stateLock.unlock()
            guard ahead < limit else { break }
            let data = pendingBlocks[pendingBlockCursor]
            pendingBlockCursor += 1
            pendingFrames -= data.count / 2
            scheduleBlock(data)
        }
        if pendingBlockCursor == pendingBlocks.count || pendingBlockCursor >= 64 {
            pendingBlocks.removeFirst(pendingBlockCursor)
            pendingBlockCursor = 0
        }
        startWhenReady()
        resumeAfterRefillIfReady()
    }

    /// audioQueue only. All decoding/AVAudioPlayerNode scheduling is serialized.
    private func scheduleBlock(_ segment: Data) {
        guard !segment.isEmpty, isValid else { return }
        let count = segment.count / 2
        guard count > 0, let pcm = AVAudioPCMBuffer(
            pcmFormat: format, frameCapacity: AVAudioFrameCount(count)
        ) else { return }
        pcm.frameLength = AVAudioFrameCount(count)

        stateLock.lock()
        let rampIn = firstBuffer || hasUnderrun
        firstBuffer = false
        hasUnderrun = false
        let currentPassage = passageGeneration
        stateLock.unlock()
        let rampLength = max(1, Int(format.sampleRate * 0.004))
        segment.withUnsafeBytes { raw in
            guard let samples = pcm.floatChannelData?[0] else { return }
            for i in 0..<count {
                let bits = UInt16(raw[i * 2]) | (UInt16(raw[i * 2 + 1]) << 8)
                let value = Float(Int16(bitPattern: bits)) / 32768.0
                let filtered = value - previousInput + 0.995 * previousOutput
                previousInput = value
                previousOutput = filtered
                let envelope: Float = rampIn && i < rampLength
                    ? Float(i + 1) / Float(rampLength) : 1
                samples[i] = min(0.97, max(-0.97, filtered * 0.92 * envelope))
            }
        }
        stateLock.lock()
        guard valid && passageGeneration == currentPassage else {
            stateLock.unlock()
            return
        }
        scheduled += 1
        bufferedFrames += count
        stateLock.unlock()
        node.scheduleBuffer(pcm, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            guard let self else { return }
            self.stateLock.lock()
            let belongsToCurrentPassage = self.valid && self.passageGeneration == currentPassage
            if belongsToCurrentPassage {
                self.played += 1
                self.playedFrames += Int64(count)
                self.bufferedFrames = max(0, self.bufferedFrames - count)
            }
            self.stateLock.unlock()
            guard belongsToCurrentPassage else { return }
            self.audioQueue.async { [weak self] in
                guard let self, self.isValid else { return }
                self.pumpPendingBlocks()
                self.stateLock.lock()
                let empty = self.scheduled == self.played &&
                    self.pendingBlockCursor == self.pendingBlocks.count
                let underrun = self.valid && empty && !self.closed && !self.paused
                if underrun {
                    self.hasUnderrun = true
                    self.rebuffering = true
                    self.underrunCount += 1
                    // Do not repeatedly restart on a tiny 1.2s refill when the
                    // route is delivering bursts. Escalate only on repeated
                    // starvation; EOF still releases a short tail immediately.
                    if self.underrunCount > 1 {
                        self.recoveryFrames = min(Int(self.format.sampleRate * Self.maximumReserveSeconds),
                            Int(Double(self.recoveryFrames) * 1.5))
                    }
                }
                self.stateLock.unlock()
                if underrun {
                    self.node.pause()
                    self.publishBuffering(true)
                }
                self.finishIfDrained()
            }
        }
    }

    private func startWhenReady() {
        stateLock.lock()
        // Do not begin playing the first 120-ms chunk immediately: an uncached
        // network stream must accumulate the requested startup reserve first.
        // A completed short clip is allowed to start with less than that.
        guard valid, !started, scheduled > 0,
              (bufferedFrames >= startupFrames || closed) else {
            stateLock.unlock()
            return
        }
        started = true
        let shouldPlay = !paused
        let generation = playbackGeneration
        stateLock.unlock()
        if shouldPlay {
            audioQueue.async { [weak self] in
                guard let self else { return }
                self.stateLock.lock()
                let allowed = self.valid && !self.paused && self.playbackGeneration == generation
                self.stateLock.unlock()
                if allowed {
                    do {
                        if !self.engine.isRunning { try self.engine.start() }
                        if !self.node.isPlaying { self.node.play() }
                        self.publishFirstAudio()
                    } catch {
                        DispatchQueue.main.async { [weak self] in self?.onPlaybackFailure?(error) }
                    }
                }
            }
        }
    }

    private func publishFirstAudio() {
        stateLock.lock()
        let callback = valid ? onFirstAudio : nil
        onFirstAudio = nil
        stateLock.unlock()
        if let callback { DispatchQueue.main.async(execute: callback) }
    }

    private func publishBuffering(_ buffering: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isValid else { return }
            self.onBufferingChange?(buffering)
        }
    }

    /// audioQueue only. User pause and network buffering are independent states.
    private func resumeAfterRefillIfReady() {
        stateLock.lock()
        let ready = valid && started && rebuffering && !paused
            && (bufferedFrames >= recoveryFrames || (closed && bufferedFrames > 0))
        if ready { rebuffering = false }
        stateLock.unlock()
        guard ready else { return }
        do {
            if !engine.isRunning { try engine.start() }
            node.play()
            publishFirstAudio()
            publishBuffering(false)
        } catch {
            DispatchQueue.main.async { [weak self] in self?.onPlaybackFailure?(error) }
        }
    }

    func pause() {
        stateLock.lock()
        guard valid else { stateLock.unlock(); return }
        paused = true
        playbackGeneration &+= 1
        stateLock.unlock()
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let shouldPause = self.valid && self.paused
            self.stateLock.unlock()
            if shouldPause {
                self.node.pause()
                // iOS derives transport state from audio rendering. Pausing only
                // the node leaves the output engine running silence, so the system
                // player can still show Pause. Engine.pause preserves queued PCM.
                self.engine.pause()
            }
        }
    }

    func resume() {
        stateLock.lock()
        guard valid else { stateLock.unlock(); return }
        paused = false
        playbackGeneration &+= 1
        let generation = playbackGeneration
        let shouldPlay = started
        stateLock.unlock()
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let allowed = self.valid && !self.paused && self.playbackGeneration == generation
            let waitingForAudio = self.rebuffering
            self.stateLock.unlock()
            if shouldPlay && allowed && !waitingForAudio {
                do {
                    if !self.engine.isRunning { try self.engine.start() }
                    self.node.play()
                    self.publishFirstAudio()
                } catch {
                    DispatchQueue.main.async { [weak self] in self?.onPlaybackFailure?(error) }
                }
            }
            if allowed && waitingForAudio {
                self.publishBuffering(true)
                self.resumeAfterRefillIfReady()
            }
            self.finishIfDrained()
        }
    }

    func setPlaybackRate(_ multiplier: Float) {
        let clamped = max(0.65, min(1.8, multiplier))
        audioQueue.async { [weak self] in
            guard let self, self.isValid else { return }
            self.pitch.rate = clamped
        }
    }

    func closeInput() {
        guard isValid else { return }
        inputLock.lock()
        let final = assembler.finish()
        inputLock.unlock()
        audioQueue.async { [weak self] in
            guard let self, self.isValid else { return }
            // All write() submissions from the serial feed queue precede this
            // close, so the tail cannot overtake any earlier cached/live PCM.
            if let final {
                self.pendingBlocks.append(final)
                self.pendingFrames += final.count / 2
            }
            self.stateLock.lock()
            self.closed = true
            self.stateLock.unlock()
            self.pumpPendingBlocks()
            self.finishIfDrained()
        }
    }

    private func finishIfDrained() {
        stateLock.lock()
        let shouldFinish = valid && closed && scheduled == played && !paused
            && pendingBlockCursor == pendingBlocks.count
        let finish = shouldFinish ? onDrained : nil
        if shouldFinish { onDrained = nil }
        stateLock.unlock()
        if let finish { DispatchQueue.main.async { finish() } }
    }

    func stop() {
        stateLock.lock()
        guard valid else { stateLock.unlock(); return }
        valid = false
        playbackGeneration &+= 1
        onDrained = nil
        onFirstAudio = nil
        stateLock.unlock()
        // Stop on the scheduling queue; avoid blocking SwiftUI's main thread.
        node.volume = 0
        audioQueue.async { [self] in
            node.stop()
            engine.stop()
        }
    }
}

// MARK: - Reader Speech SDK streaming engine (Microsoft neural voices only)
// Azure synthesizes; AVAudioEngine owns playback, pause and the audible timebase.
// No URLSession MP3 segment queue and no AVSpeechSynthesizer fallback.
final class SpeechManager: NSObject, ObservableObject {
    @Published private(set) var isActive = false {
        didSet { schedulePlaybackStateUpdate(); publishTransportStateChange() }
    }
    @Published private(set) var isPaused = false {
        didSet { schedulePlaybackStateUpdate(); publishTransportStateChange() }
    }
    @Published private(set) var isBuffering = false { didSet { schedulePlaybackStateUpdate() } }
    @Published private(set) var lastError: String?

    // @Published replays its current value to each new SwiftUI subscription.
    // A consumed failure must not reopen the same alert on every view rebuild.
    func clearLastError(ifMatches message: String) {
        if lastError == message { lastError = nil }
    }

    private(set) var readingUTF16Position: Int?
    private(set) var readingPDFPage: Int?
    let readingPositionEvents = PassthroughSubject<Int?, Never>()
    let readingPDFPageEvents = PassthroughSubject<Int?, Never>()

    // Independent of SwiftUI rendering, which is suspended on the Lock Screen.
    var onPlaybackStateChange: (() -> Void)?
    // BookStore owns this independent observer for the lifetime of the shared
    // speech engine, including after ReaderView disappears on navigation.
    var onTransportStateChange: (() -> Void)?

    private func publishTransportStateChange() {
        // The properties have already changed when didSet runs. Never depend
        // on SwiftUI's onReceive, which may stop running on the Lock Screen.
        onTransportStateChange?()
    }
    // Audio callbacks continue independently of the SwiftUI view update cycle.
    // Keeps chapter progress moving while the app is locked but audio is playing.
    var onAudiblePositionChange: (() -> Void)?
    private var playbackStateUpdateScheduled = false

    private var audioObservers: [NSObjectProtocol] = []
    private var resumeAfterInterruption = false

    override convenience init() {
        self.init(cache: .shared, credentialProvider: { AzureSpeechKeychain.load() })
    }

    init(cache: ReaderSpeechDiskCache, credentialProvider: @escaping () -> String?,
         engineFactory: @escaping () -> AVAudioEngine = { AVAudioEngine() }) {
        self.engineFactory = engineFactory
        self.speechCache = cache
        self.credentialProvider = credentialProvider
        super.init()
        audioObservers.append(NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let self,
                  let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            if type == .began {
                self.resumeAfterInterruption = self.isActive && !self.isPaused
                if self.resumeAfterInterruption { self.toggle(chunks: [], rate: self.speechRate, voiceID: self.voiceID) }
            } else {
                let options = AVAudioSession.InterruptionOptions(rawValue:
                    notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
                let shouldResume = self.resumeAfterInterruption && options.contains(.shouldResume)
                self.resumeAfterInterruption = false
                if shouldResume && self.isActive && self.isPaused {
                    self.toggle(chunks: [], rate: self.speechRate, voiceID: self.voiceID)
                }
            }
        })
        audioObservers.append(NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let self,
                  let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable,
                  self.isActive && !self.isPaused else { return }
            self.toggle(chunks: [], rate: self.speechRate, voiceID: self.voiceID)
        })
    }

    deinit { audioObservers.forEach(NotificationCenter.default.removeObserver) }

    private func schedulePlaybackStateUpdate() {
        guard !playbackStateUpdateScheduled else { return }
        playbackStateUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.playbackStateUpdateScheduled = false
            self.onPlaybackStateChange?()
        }
    }

    private struct Passage {
        let text: String
        let offset: Int?
        let pdfPage: Int?
    }
    private var passages: [Passage] = []
    private var nextIndex = 0
    private var playheadInCurrent = 0
    private var runningIndex: Int?
    private var streamTask: Task<Void, Never>?
    private var localPCM: ReaderPCMPlayer?

    private struct TimedBoundary {
        let seconds: TimeInterval
        let utf16InRemaining: Int
    }
    private var pendingBoundaries: [TimedBoundary] = []
    private var playedBoundaryCount = 0
    private var lastMappedInRemaining = -1
    private var playbackAnchor: TimeInterval?
    private var boundaryTimer: Timer?
    private var streamBaseUTF16: Int?
    private var streamChunkStart = 0
    private var streamRemaining = "" as NSString
    private var streamRevision: UUID?
    // SSML 与纯文本偏移可能不同：只接受可验证的紧邻位置，禁止跨段搜索。
    private var ssmlPrefixUTF16 = 0
    private var liveMarkMapper: ReaderSpeechMarkMapper?

    // A new revision invalidates *all* callbacks from a previous stream.
    private var revision = UUID()
    private var voiceID = MicrosoftVoices.defaultID
    private var speechRate: Float = 1.0
    private var previewToken: UUID?
    private var shouldResumeAfterPreview = false
    private var waitingForPreview = false
    // One automatic retry per passage absorbs transient Azure/network cancellations
    // without creating an unbounded retry loop.
    private var streamRetryCount = 0
    private let engineFactory: () -> AVAudioEngine
    private let speechCache: ReaderSpeechDiskCache
    private let credentialProvider: () -> String?
    private let prefetcher = ReaderSpeechPrefetchQueue(timeoutSeconds: 120)
    private var renderedRate: Float = 1.0

    func toggle(chunks: [String], rate: Float, voiceID: String,
                sourceOffsets: [Int?] = [], pdfPages: [Int?] = [],
                startAtUTF16Position: Int? = nil, startPaused: Bool = false) {
        if isActive {
            if isPaused {
                do {
                    try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, policy: .longFormAudio)
                    try AVAudioSession.sharedInstance().setActive(true)
                } catch {
                    lastError = "无法恢复音频会话：\(error.localizedDescription)"
                    return
                }
                isPaused = false
                waitingForPreview = false
                previewToken = nil
                if runningIndex == nil {
                    // The previous passage may have drained while paused.
                    // Never resume an already-empty node instead of starting
                    // the next passage.
                    beginStream()
                } else if let localPCM {
                    localPCM.resume()
                } else {
                    beginStream()
                }
            } else {
                // Immediate local pause. Azure may continue generating into the
                // bounded stream, but no more samples are sent to the speaker.
                isPaused = true
                isBuffering = false
                localPCM?.pause()
            }
            return
        }
        let loaded: [Passage] = chunks.enumerated().compactMap { i, text in
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let base = i < sourceOffsets.count ? sourceOffsets[i] : nil
            let pdf = i < pdfPages.count ? pdfPages[i] : nil
            return Passage(text: text, offset: base, pdfPage: pdf)
        }
        guard !loaded.isEmpty else { return }
        // Split every original UTF-16 range into short, ordered passages.
        // The previous 700-unit aggregation made prefetch latency and SDK
        // preemption dominate at boundaries. Do not merge pieces back together.
        var joined: [Passage] = []
        for part in loaded {
            for slice in ReaderSpeechPassageSplitter.split(part.text, offset: part.offset) {
                joined.append(Passage(text: slice.text, offset: slice.offset, pdfPage: part.pdfPage))
            }
        }
        passages = joined
        self.voiceID = voiceID
        speechRate = rate
        lastError = nil
        isActive = true
        isPaused = startPaused
        nextIndex = 0
        playheadInCurrent = 0
        runningIndex = nil
        streamRetryCount = 0
        if let startAtUTF16Position { locate(startAtUTF16Position) }
        if !startPaused { beginStream() }
    }

    func restart(chunks: [String], rate: Float, voiceID: String,
                 sourceOffsets: [Int?] = [], pdfPages: [Int?] = [],
                 startAtUTF16Position: Int? = nil, startPaused: Bool = false) {
        stop()
        toggle(chunks: chunks, rate: rate, voiceID: voiceID,
               sourceOffsets: sourceOffsets, pdfPages: pdfPages,
               startAtUTF16Position: startAtUTF16Position,
               startPaused: startPaused)
    }

    private func locate(_ position: Int) {
        guard !passages.isEmpty else { return }
        let selected = passages.indices.first { i in
            guard let base = passages[i].offset else { return false }
            return base <= position && position < base + (passages[i].text as NSString).length
        } ?? passages.indices.first(where: { (passages[$0].offset ?? Int.max) > position })
          ?? (passages.count - 1)
        nextIndex = selected
        runningIndex = nil
        let passage = passages[selected]
        let base = passage.offset ?? position
        let length = (passage.text as NSString).length
        playheadInCurrent = max(0, min(max(0, length - 1), position - base))
        readingUTF16Position = max(base, min(base + max(0, length - 1), position))
        readingPDFPage = passage.pdfPage
    }

    @discardableResult
    func seek(toUTF16Position position: Int, rate: Float, voiceID: String,
              startPaused: Bool = false) -> Bool {
        guard !passages.isEmpty, passages.contains(where: { $0.offset != nil }) else { return false }
        prefetcher.cancel()
        cancelStream()
        speechRate = rate
        self.voiceID = voiceID
        locate(position)
        isActive = true
        isPaused = startPaused
        waitingForPreview = false
        previewToken = nil
        readingPositionEvents.send(position)
        if !startPaused { beginStream() }
        return true
    }

    func updatePreferences(rate: Float, voiceID: String) {
        speechRate = rate
        self.voiceID = voiceID
    }

    func changeRateLive(rate: Float, voiceID: String) {
        guard isActive else { updatePreferences(rate: rate, voiceID: voiceID); return }
        // AVAudioUnitTimePitch changes tempo immediately without waiting for Azure.
        // The next passage is synthesized naturally at the new SSML rate.
        let wasVoice = self.voiceID
        if wasVoice != voiceID {
            switchVoiceWhileSpeaking(rate: rate, voiceID: voiceID)
            return
        }
        updatePreferences(rate: rate, voiceID: voiceID)
        prefetcher.cancel()
        if let localPCM {
            // Queued PCM is retimed even during a pause; resuming uses the new speed.
            localPCM.setPlaybackRate(rate / max(0.1, renderedRate))
            if !isPaused { prepareUpcomingPassages() }
        } else if !isPaused {
            cancelStream()
            beginStream()
        }
    }

    func switchVoiceWhileSpeaking(rate: Float, voiceID: String) {
        guard isActive else { updatePreferences(rate: rate, voiceID: voiceID); return }
        guard self.voiceID != voiceID || speechRate != rate else { return }
        // Capture the last audible word before invalidating the old renderer.
        publishDueBoundaries(for: revision)
        prefetcher.cancel()
        let stayPaused = isPaused
        cancelStream()
        updatePreferences(rate: rate, voiceID: voiceID)
        // Split only the unread tail. Keep its original source coordinates and
        // all following passages, including PDF pages, intact.
        if passages.indices.contains(nextIndex) {
            let passage = passages[nextIndex]
            let source = passage.text as NSString
            let requested = min(max(0, playheadInCurrent), max(0, source.length - 1))
            let start = source.rangeOfComposedCharacterSequence(at: requested).location
            var replacement: [Passage] = []
            if start > 0 {
                replacement.append(Passage(text: source.substring(to: start),
                    offset: passage.offset, pdfPage: passage.pdfPage))
            }
            let tail = source.substring(from: start)
            let slices = ReaderSpeechPassageSplitter.switchSlices(tail,
                offset: passage.offset.map { $0 + start })
            replacement += slices.map { Passage(text: $0.text, offset: $0.offset, pdfPage: passage.pdfPage) }
            passages.replaceSubrange(nextIndex...nextIndex, with: replacement)
            if start > 0 { nextIndex += 1 }
            playheadInCurrent = 0
        }
        isPaused = stayPaused
        isBuffering = !stayPaused
        if !stayPaused { beginStream() }
    }

    func suspendForVoicePreview() -> UUID? {
        guard isActive else { return nil }
        let token = UUID()
        previewToken = token
        shouldResumeAfterPreview = !isPaused
        waitingForPreview = true
        isPaused = true
        cancelStream()
        return token
    }

    func finishVoicePreview(token: UUID?) {
        guard let token, previewToken == token, waitingForPreview else { return }
        previewToken = nil
        waitingForPreview = false
        isPaused = !shouldResumeAfterPreview
        shouldResumeAfterPreview = false
        if !isPaused { beginStream() }
    }

    func stop() {
        prefetcher.cancel()
        cancelStream()
        passages = []
        nextIndex = 0
        playheadInCurrent = 0
        runningIndex = nil
        readingUTF16Position = nil
        readingPDFPage = nil
        readingPositionEvents.send(nil)
        readingPDFPageEvents.send(nil)
        previewToken = nil
        waitingForPreview = false
        shouldResumeAfterPreview = false
        isActive = false
        isPaused = false
        isBuffering = false
    }

    private func stopBoundaryTimeline() {
        boundaryTimer?.invalidate()
        boundaryTimer = nil
        pendingBoundaries = []
        playedBoundaryCount = 0
        lastMappedInRemaining = -1
        playbackAnchor = nil
        streamRevision = nil
        liveMarkMapper = nil
    }

    // WordBoundary is synthesis metadata, not an audible position notification.
    // The AVAudioPlayerNode now supplies its own sample time for highlighting.
    private func noteFirstAudio(for token: UUID) {
        guard revision == token, streamRevision == token else { return }
        if playbackAnchor == nil {
            playbackAnchor = ProcessInfo.processInfo.systemUptime
            isBuffering = false
            // The initial reserve is safe now. Start look-ahead while this
            // passage streams; waiting for full reception starts it too late.
            prepareUpcomingPassages()
            // Begin following only when real audio arrives, not when a queued
            // network synthesis request has merely started.
            readingPositionEvents.send(streamBaseUTF16)
            readingPDFPageEvents.send(readingPDFPage)
            onAudiblePositionChange?()
            let timer = Timer(timeInterval: 0.10, repeats: true) { [weak self] _ in
                self?.publishDueBoundaries(for: token)
            }
            boundaryTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    /// Use the same validated UTF-16/audio mapping for live streams and cached PCM.
    /// The SDK may report offsets relative to SSML or to its plain text.
    private func recordBoundary(offset: UInt, audioTicks: UInt, text: String, token: UUID) {
        guard revision == token, streamRevision == token,
              let mark = liveMarkMapper?.accept(raw: Int(clamping: offset),
                                               ticks: audioTicks, spoken: text) else { return }
        lastMappedInRemaining = mark.position
        pendingBoundaries.append(TimedBoundary(seconds: mark.time,
                                                utf16InRemaining: mark.position))
    }

    private func publishDueBoundaries(for token: UUID) {
        guard revision == token, streamRevision == token, !isPaused,
              playbackAnchor != nil else { return }
        let audibleSeconds = localPCM?.playedSeconds ?? 0
        var latest: Int?
        while playedBoundaryCount < pendingBoundaries.count,
              pendingBoundaries[playedBoundaryCount].seconds <= audibleSeconds {
            latest = pendingBoundaries[playedBoundaryCount].utf16InRemaining
            playedBoundaryCount += 1
        }
        guard let latest else { return }
        let positionInPassage = streamChunkStart + latest
        // Never regress due to duplicate/late word-boundary metadata.
        guard positionInPassage >= playheadInCurrent else { return }
        playheadInCurrent = positionInPassage
        if let streamBaseUTF16 {
            let absolute = streamBaseUTF16 + latest
            guard readingUTF16Position == nil || absolute >= readingUTF16Position! else { return }
            readingUTF16Position = absolute
            readingPositionEvents.send(absolute)
            onAudiblePositionChange?()
        }
    }

    private func cancelStream() {
        revision = UUID()
        streamRetryCount = 0
        stopBoundaryTimeline()
        if let index = runningIndex { nextIndex = index }
        runningIndex = nil
        // Mute on the main thread immediately; a slow SDK stop must never
        // hold the player's pause/seek/voice-switch UI hostage.
        localPCM?.stop()
        localPCM = nil
        streamTask?.cancel()
        streamTask = nil
    }

    // Handle an unexpected Azure cancellation/SDK error without immediately
    // interrupting the reader. Preserve the last boundary known to have played,
    // discard the failed stream, and retry once from that point.
    private func handleStreamFailure(token: UUID, index: Int, message: String) {
        guard revision == token else { return }

        publishDueBoundaries(for: token)
        stopBoundaryTimeline()
        localPCM?.stop()
        localPCM = nil
        streamTask?.cancel()
        streamTask = nil
        runningIndex = nil
        nextIndex = index
        isBuffering = false
        // Invalidate late word-boundary/result callbacks from the failed request.
        revision = UUID()

        // A paused, back-pressured SDK stream may time out. Keep the narration queue
        // and audible position so the next remote Play can create a fresh stream.
        if isActive && isPaused {
            streamRetryCount = 0
            return
        }

        if streamRetryCount < 1, isActive {
            streamRetryCount += 1
            // If paused, the normal resume action will restart this passage.
            guard !isPaused else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                guard let self, self.isActive, !self.isPaused,
                      self.runningIndex == nil, self.nextIndex == index else { return }
                self.beginStream()
            }
            return
        }

        lastError = "Azure 语音合成中断，自动重试一次后仍未成功。\(message) 请检查网络连接、Speech 资源区域及服务配额。"
        stop()
    }

    private func finishRenderedStream(token: UUID, index: Int) {
        guard revision == token else { return }
        publishDueBoundaries(for: token)
        stopBoundaryTimeline()
        // Keep the existing engine graph alive. The next passage re-arms its
        // sample clock and callbacks after the current one has fully drained.
        streamTask?.cancel()
        streamTask = nil
        isBuffering = false
        streamRetryCount = 0
        nextIndex = index + 1
        playheadInCurrent = 0
        runningIndex = nil
        // Even if the user paused immediately before the final buffer
        // callback, advance the bookkeeping; the next Play starts nextIndex.
        if !isPaused { beginStream() }
    }

    /// Keep up to five short upcoming passages warming in the independent
    /// background Azure lane. The foreground lane is never held behind them.
    /// Requests are deduplicated across repeated page/word progress updates.
    private func prepareUpcomingPassages() {
        guard isActive, !isPaused, let credential = credentialProvider() else { return }
        let begin = (runningIndex ?? nextIndex) + 1
        guard begin < passages.count else { return }
        for index in begin..<min(passages.count, begin + 5) {
            prefetcher.prepare(text: passages[index].text, voice: voiceID,
                               rate: speechRate, credential: credential)
        }
    }

    /// When seeking into a cached full passage, jump only to a verified word mark,
    /// then trim both PCM frames and the audio-time/UTF-16 timeline together.
    private static func clipCachedPassage(_ full: ReaderCachedSpeech,
                                   at requestedUTF16: Int) -> (ReaderCachedSpeech, Int)? {
        guard requestedUTF16 > 0,
              let markIndex = full.markIndex(atOrBefore: requestedUTF16) else { return nil }
        let mark = full.marks[markIndex]
        guard mark.time < full.duration else { return nil }
        let cutFrame = Int((mark.time * Double(full.sampleRate)).rounded(.down))
        let cutByte = cutFrame * 2
        guard cutByte >= 0, cutByte < full.pcm.count - 1_920 else { return nil }
        let marks = full.marks[markIndex...]
            .map { ReaderCachedSpeech.Mark(time: $0.time - mark.time,
                                           position: $0.position - mark.position) }
        let trimmed = ReaderCachedSpeech(version: ReaderSpeechAudioFormat.cacheVersion, createdAt: full.createdAt,
                                         marks: marks, pcm: Data(full.pcm[cutByte...]),
                                         sampleRate: full.sampleRate)
        return (trimmed, mark.position)
    }

    private func beginStream() {
        guard isActive, !isPaused, !waitingForPreview else { return }
        guard runningIndex == nil else { return }
        guard nextIndex < passages.count else { stop(); return }
        guard let credential = credentialProvider() else {
            lastError = "请先在 Azure 设置中保存语音资源密钥。"
            stop()
            return
        }
        let index = nextIndex
        let token = UUID()
        revision = token
        runningIndex = index
        isBuffering = true
        streamTask = Task { @MainActor [weak self] in
            await self?.loadAndBeginStream(index: index, token: token, credential: credential)
        }
        // Give cold foreground streaming its initial reserve before look-ahead
        // competes for the connection. noteFirstAudio starts the prefetch window.
    }

    @MainActor
    private func loadAndBeginStream(index: Int, token: UUID, credential: String) async {
        guard revision == token, isActive, passages.indices.contains(index), !Task.isCancelled else { return }
        let passage = passages[index]
        let original = passage.text as NSString
        var start = min(max(0, playheadInCurrent), max(0, original.length - 1))
        let chosenVoice = voiceID
        let selectedRate = speechRate
        let selectedRegion = ReaderAzureConfiguration.region
        let selectedPCMRate = ReaderSpeechAudioFormat.sampleRate
        #if DEBUG
        NSLog("[ReaderAudio] format %d kHz, passage %d, UTF16 units %d",
              selectedPCMRate / 1000, index, original.length)
        #endif
        let cache = speechCache
        let fullKey = cache.key(text: passage.text, voiceID: chosenVoice,
                                rate: selectedRate, accountKey: credential,
                                sampleRate: selectedPCMRate, region: selectedRegion)
        var remaining = original.substring(from: start)
        let remainingKey = cache.key(text: remaining, voiceID: chosenVoice,
                                     rate: selectedRate, accountKey: credential,
                                     sampleRate: selectedPCMRate, region: selectedRegion)
        var audio = cache.memoryValue(for: remainingKey)
        if audio == nil { audio = await cache.load(remainingKey) }
        if audio == nil, start > 0, let full = await cache.load(fullKey) {
            let requested = start
            if let (clipped, actualStart) = await Task.detached(priority: .userInitiated, operation: {
                Self.clipCachedPassage(full, at: requested)
            }).value {
                audio = clipped
                start = actualStart
                remaining = original.substring(from: actualStart)
            }
        }
        guard !Task.isCancelled, revision == token, isActive else { return }
        // A pause during disk lookup must not create a new render engine.
        guard !isPaused else { runningIndex = nil; isBuffering = false; return }
        playheadInCurrent = start
        stopBoundaryTimeline()
        streamRevision = token
        streamBaseUTF16 = passage.offset.map { $0 + start }
        streamChunkStart = start
        streamRemaining = remaining as NSString
        let spec = ReaderSpeechOfflineSynthesizer.ssml(remaining, voice: chosenVoice, rate: selectedRate)
        ssmlPrefixUTF16 = spec.prefix
        liveMarkMapper = ReaderSpeechMarkMapper(text: remaining, prefixLength: spec.prefix)
        runningIndex = index
        renderedRate = selectedRate
        isBuffering = true
        readingUTF16Position = streamBaseUTF16
        readingPDFPage = passage.pdfPage

        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            // The first-audio watchdog must not mistake a *later* network
            // rebuffer for a request that never produced its first sound.
            guard let self, self.revision == token, self.isActive,
                  !self.isPaused, self.playbackAnchor == nil else { return }
            self.handleStreamFailure(token: token, index: index,
                message: "等待首段可播放音频超过 30 秒（可能是 Azure 响应、合成排队或本地预缓冲）。")
        }
        // Preserve AVAudioSession between adjacent passages. Repeated category /
        // activation calls can rebuild the output route and interrupt speech.
        if localPCM == nil {
            do {
                try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, policy: .longFormAudio)
                try AVAudioSession.sharedInstance().setActive(true)
            } catch {
                lastError = "音频会话启动失败：\(error.localizedDescription)"
                stop()
                return
            }
        }
        let timing = ReaderSpeechTimingProbe()
        let pcm: ReaderPCMPlayer
        do {
            let startup = audio == nil ? ReaderPCMPlayer.streamingStartupSeconds(sampleRate: selectedPCMRate) : 0.06
            if let existing = localPCM {
                // Reuse engine only on a normal completed passage. A cancelled
                // or failed stream always uses the explicit stop path instead.
                guard await existing.prepareNextPassage(startupSeconds: startup) else {
                    throw NSError(domain: "ReaderPCMPlayer", code: 2,
                                  userInfo: [NSLocalizedDescriptionKey: "无法复用已结束的音频队列"])
                }
                pcm = existing
            } else {
                pcm = try ReaderPCMPlayer(startupSeconds: startup, engine: engineFactory(),
                    sampleRate: audio?.sampleRate ?? selectedPCMRate)
            }
            guard !Task.isCancelled, revision == token, !isPaused, isActive else {
                if localPCM == nil { pcm.stop() }
                return
            }
            pcm.onFirstAudio = { [weak self] in
                #if DEBUG
                let timingState = timing.snapshot()
                NSLog("[ReaderAudio] %d kHz playback started %.2fs, first live PCM %.2fs, live bytes %d, initial local cache %@",
                      selectedPCMRate / 1000, timingState.elapsed, timingState.firstPCM ?? -1,
                      timingState.bytes, audio == nil ? "miss" : "hit")
                #endif
                self?.noteFirstAudio(for: token)
            }
            pcm.onBufferingChange = { [weak self] buffering in
                #if DEBUG
                if buffering { NSLog("[ReaderAudio] playback buffer underrun; waiting for PCM refill") }
                #endif
                guard let self, self.revision == token, self.isActive, !self.isPaused else { return }
                self.isBuffering = buffering
            }
            pcm.onDrained = { [weak self] in self?.finishRenderedStream(token: token, index: index) }
            pcm.onPlaybackFailure = { [weak self] error in
                self?.handleStreamFailure(token: token, index: index,
                    message: "本地音频恢复失败：\(error.localizedDescription)")
            }
            localPCM = pcm
            if isPaused { pcm.pause() }
        } catch {
            lastError = "无法启动本地 PCM 播放器：\(error.localizedDescription)"
            stop()
            return
        }
        if let cached = audio {
            prepareUpcomingPassages()
            #if DEBUG
            NSLog("[ReaderAudio] local cache HIT, passage %d, PCM %d bytes (%.1fs)",
                  index, cached.pcm.count, cached.duration)
            #endif
            // Defer speculative Azure work until this PCM is audible. Cache
            // replay must not contend with 48-kHz decoding during startup.
            // Audio and word marks are read from the same persisted PCM snapshot.
            pendingBoundaries = cached.marks.map {
                TimedBoundary(seconds: $0.time, utf16InRemaining: $0.position)
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak pcm] in
                pcm?.write(cached.pcm)
                pcm?.closeInput()
            }
            return
        }

        // Feeding PCM may block on the player's bounded queue. Never block the
        // SDK or scheduler on a paused speaker; serialize delivery independently.
        let feed = DispatchQueue(label: "ReaderSpeech.livePCM", qos: .userInitiated)
        do {
            let delivery = try await ReaderSpeechSynthesis.request(
                text: remaining, voice: chosenVoice, rate: selectedRate,
                credential: credential, sampleRate: selectedPCMRate, region: selectedRegion, priority: .playback,
                onAudio: { [weak pcm] data in
                    timing.received(data.count)
                    feed.async { pcm?.write(data) }
                },
                onBoundary: { [weak self] offset, ticks, word in
                    DispatchQueue.main.async {
                        self?.recordBoundary(offset: offset, audioTicks: ticks, text: word, token: token)
                    }
                },
                onCompleted: { [weak pcm] in
                    // Flush the final <120-ms PCM tail immediately when Azure
                    // finishes sending data. Waiting for cache encoding here
                    // used to create a false underrun at passage boundaries.
                    feed.async { pcm?.closeInput() }
                })
            guard !Task.isCancelled, revision == token, isActive else { return }
            prepareUpcomingPassages()
            if !delivery.isProducer {
                #if DEBUG
                NSLog("[ReaderAudio] completed prefetch/disk cache, passage %d, PCM %d bytes (%.1fs)",
                      index, delivery.audio.pcm.count, delivery.audio.duration)
                #endif
                pendingBoundaries = delivery.audio.marks.map {
                    TimedBoundary(seconds: $0.time, utf16InRemaining: $0.position)
                }
                feed.async { [weak pcm] in pcm?.write(delivery.audio.pcm) }
            }
            feed.async { [weak pcm] in pcm?.closeInput() }
        } catch is CancellationError {
            // User cancellation invalidates the revision; never retry old work.
        } catch {
            guard revision == token else { return }
            handleStreamFailure(token: token, index: index,
                                message: "Azure Speech SDK：\(error.localizedDescription)")
        }

    }

}

// MARK: - Voice previews: immediately replay a local PCM clip when it exists.
// Cold first-use previews stream through AVAudioEngine and are saved afterwards.
final class VoicePreviewer: NSObject, ObservableObject {
    @Published private(set) var lastError: String?
    @Published private(set) var isDownloadingPreviews = false
    @Published private(set) var cachedPreviewCount = 0
    @Published private(set) var cachedAudioBytes = 0
    @Published private(set) var previewDownloadsCompleted = 0
    private var player: ReaderPCMPlayer?
    private var generation = UUID()
    private var downloadGeneration = UUID()
    private var finished: (() -> Void)?
    private var playTask: Task<Void, Never>?
    private var downloadTask: Task<Void, Never>?
    private var statusTask: Task<Void, Never>?
    private let cache = ReaderSpeechDiskCache.shared

    func clearLastError(ifMatches message: String) {
        if lastError == message { lastError = nil }
    }
    func refreshCacheStatus() {
        statusTask?.cancel()
        guard let key = AzureSpeechKeychain.load() else { cachedPreviewCount = 0; return }
        statusTask = Task { @MainActor [weak self, cache] in
            let count = await cache.countPreviews(voiceIDs: MicrosoftVoices.all.map(\.id), key: key)
            guard !Task.isCancelled else { return }
            self?.cachedPreviewCount = count
            self?.cachedAudioBytes = await cache.diskBytes()
        }
    }

    func play(voiceID: String, onFinished: @escaping () -> Void) {
        stop()
        let selectedRegion = ReaderAzureConfiguration.region
        guard let credential = AzureSpeechKeychain.load(region: selectedRegion) else {
            lastError = "请先保存 Azure Speech 密钥。"
            onFinished()
            return
        }
        let token = UUID()
        generation = token
        finished = onFinished
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self, self.generation == token, self.finished != nil else { return }
            self.lastError = "音色试听超时，请重试。"
            self.complete()
        }
        playTask = Task { @MainActor [weak self] in
            guard let self, self.generation == token else { return }
            do {
                try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, policy: .longFormAudio)
                try AVAudioSession.sharedInstance().setActive(true)
                let selectedPCMRate = ReaderSpeechAudioFormat.sampleRate
                let sampleKey = self.cache.key(text: ReaderVoicePreviewText.forVoice(voiceID),
                    voiceID: voiceID, rate: 1, accountKey: credential,
                    kind: "preview", sampleRate: selectedPCMRate, region: selectedRegion)
                // Disk hits count too: the old code tested only NSCache, then
                // unnecessarily applied the full online startup buffer after
                // every relaunch even when the sample existed on disk.
                let locallyCached = await self.cache.load(sampleKey)
                guard !Task.isCancelled, self.generation == token else { return }
                let startup = locallyCached == nil
                    ? ReaderPCMPlayer.streamingStartupSeconds(sampleRate: selectedPCMRate) : 0.06
                let pcm = try ReaderPCMPlayer(startupSeconds: startup,
                    sampleRate: locallyCached?.sampleRate ?? selectedPCMRate)
                pcm.onDrained = { [weak self] in
                    guard let self, self.generation == token else { return }
                    self.complete()
                }
                pcm.onPlaybackFailure = { [weak self] error in
                    guard let self, self.generation == token else { return }
                    self.lastError = "试听播放中断：\(error.localizedDescription)"
                    self.complete()
                }
                self.player = pcm
                let feed = DispatchQueue(label: "ReaderSpeech.previewPCM", qos: .userInitiated)
                if let locallyCached {
                    #if DEBUG
                    NSLog("[ReaderAudio] voice preview local cache HIT, PCM %d bytes", locallyCached.pcm.count)
                    #endif
                    feed.async { [weak pcm] in
                        pcm?.write(locallyCached.pcm)
                        pcm?.closeInput()
                    }
                    return
                }
                let delivery = try await ReaderSpeechSynthesis.request(
                    text: ReaderVoicePreviewText.forVoice(voiceID), voice: voiceID, rate: 1,
                    credential: credential, sampleRate: selectedPCMRate, region: selectedRegion,
                    kind: "preview", priority: .interactive,
                    onAudio: { [weak pcm] data in feed.async { pcm?.write(data) } })
                guard !Task.isCancelled, self.generation == token else { return }
                if !delivery.isProducer { feed.async { [weak pcm] in pcm?.write(delivery.audio.pcm) } }
                feed.async { [weak pcm] in pcm?.closeInput() }
                self.refreshCacheStatus()
            } catch is CancellationError {
            } catch {
                guard self.generation == token else { return }
                self.lastError = "音色试听失败：\(error.localizedDescription)"
                self.complete()
            }
        }
    }

    func downloadAllPreviews() {
        guard !isDownloadingPreviews else { return }
        guard let credential = AzureSpeechKeychain.load() else {
            lastError = "请先保存 Azure Speech 密钥。"
            return
        }
        isDownloadingPreviews = true
        previewDownloadsCompleted = 0
        let token = UUID()
        downloadGeneration = token
        let downloadRate = ReaderSpeechAudioFormat.sampleRate
        let downloadRegion = ReaderAzureConfiguration.region
        downloadTask = Task { @MainActor [weak self] in
            for (index, voice) in MicrosoftVoices.all.enumerated() {
                guard !Task.isCancelled, self?.downloadGeneration == token else { return }
                do {
                    _ = try await ReaderSpeechSynthesis.request(
                        text: ReaderVoicePreviewText.forVoice(voice.id), voice: voice.id, rate: 1,
                        credential: credential, sampleRate: downloadRate, region: downloadRegion,
                        kind: "preview", priority: .download)
                } catch is CancellationError { return }
                catch { /* Skip failed samples; cache count reflects actual successes. */ }
                guard !Task.isCancelled, let self, self.downloadGeneration == token else { return }
                self.previewDownloadsCompleted = index + 1
                self.refreshCacheStatus()
            }
            guard let self, self.downloadGeneration == token else { return }
            self.isDownloadingPreviews = false
        }
    }

    func cancelPreviewDownloads() {
        downloadGeneration = UUID()
        downloadTask?.cancel()
        downloadTask = nil
        isDownloadingPreviews = false
    }
    func clearAudioCache() {
        stop()
        cancelPreviewDownloads()
        statusTask?.cancel()
        Task { @MainActor [weak self, cache] in
            await cache.clear()
            self?.refreshCacheStatus()
        }
    }
    private func complete() {
        generation = UUID()
        player?.stop()
        player = nil
        playTask?.cancel()
        playTask = nil
        let callback = finished
        finished = nil
        callback?()
    }
    func stop() {
        generation = UUID()
        player?.stop()
        player = nil
        playTask?.cancel()
        playTask = nil
        finished = nil
    }
}
