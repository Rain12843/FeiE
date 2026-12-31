import Foundation
import AVFoundation
import Security
import Combine
import MicrosoftCognitiveServicesSpeech

// MARK: - Azure voices (same IDs as Reader for iOS)

struct MacAzureVoice: Identifiable {
    let name: String
    let id: String
    let group: String
}

enum MacAzureVoices {
    static let all: [MacAzureVoice] = [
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
        all.first { $0.id == id }?.name ?? "晓晓"
    }
}

// MARK: - Keychain (Mac target only; no plaintext key in defaults or sources)

@MainActor
enum MacAzureSpeechKeychain {
    // 成功读取一次后，仅在当前 App 进程内复用；不存入 UserDefaults。
    private static var cachedKey: String?

    private static let service = "ReaderMac.AzureSpeech.v2"
    private static let account = "speech.subscription.key"

    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    static func load() -> String? {
        if let cachedKey { return cachedKey }
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        #if DEBUG
        if status != errSecSuccess && status != errSecItemNotFound {
            // 不记录密钥内容，仅记录 macOS Security 返回的错误码。
            print("[ReaderMac][Keychain] 读取失败 OSStatus=\(status)")
        }
        #endif
        guard status == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty else { return nil }
        cachedKey = value
        return value
    }

    @discardableResult
    static func save(_ rawKey: String) -> Bool {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, let data = key.data(using: .utf8) else { return false }
        let change: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, change as CFDictionary)
        if status == errSecSuccess {
            cachedKey = key
            return true
        }
        guard status == errSecItemNotFound else {
            #if DEBUG
            print("[ReaderMac][Keychain] 更新失败 OSStatus=\(status)")
            #endif
            return false
        }
        var item = query
        item[kSecValueData as String] = data
        let addStatus = SecItemAdd(item as CFDictionary, nil)
        #if DEBUG
        if addStatus != errSecSuccess {
            print("[ReaderMac][Keychain] 新增失败 OSStatus=\(addStatus)")
        }
        #endif
        if addStatus == errSecSuccess { cachedKey = key }
        return addStatus == errSecSuccess
    }

    static func delete() {
        cachedKey = nil
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - Text segments in original full-book UTF-16 coordinates

struct MacAzureTextSegment: Equatable {
    let range: NSRange
    let text: String
    let nextOffset: Int
}

enum MacAzureTextSegmenter {
    static func next(in source: NSString, from offset: Int) -> MacAzureTextSegment? {
        let total = source.length
        var start = max(0, min(offset, total))
        // Ignore leading spaces and line breaks; do not modify the source string.
        while start < total {
            let u = source.character(at: start)
            if u == 32 || u == 9 || u == 10 || u == 13 || u == 0x3000 {
                start += 1
            } else { break }
        }
        guard start < total else { return nil }

        let available = min(230, total - start)
        let minimum = min(55, available)
        var boundary: Int? = nil
        // Favor punctuation or paragraph endings for more natural Azure prosody.
        // Never scan the whole book when seeking a far-away chapter.
        for index in 0..<available {
            let u = source.character(at: start + index)
            if index + 1 >= minimum {
                if u == 10 || u == 13 || u == 0x3002 || u == 0xFF01 ||
                   u == 0xFF1F || u == 0xFF1B || u == 0x2026 {
                    boundary = index + 1
                    break
                }
            }
        }

        let proposedLength = boundary ?? min(185, available)
        let safe = source.rangeOfComposedCharacterSequences(
            for: NSRange(location: start, length: proposedLength)
        )
        let phrase = source.substring(with: safe)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !phrase.isEmpty else {
            let nextOffset = NSMaxRange(safe)
            return nextOffset < total ? next(in: source, from: nextOffset) : nil
        }
        return MacAzureTextSegment(
            range: safe,
            text: phrase,
            nextOffset: NSMaxRange(safe)
        )
    }
}

// MARK: - Azure 返回的词语时间戳和本地 WAV 数据

struct MacAzureWordTiming {
    // 相对于合成片段的 UTF-16 位置
    let range: NSRange
    // 相对于 WAV 的秒数。SDK 原始值为 100ns tick。
    let startTime: TimeInterval
}

struct MacAzureSynthesisOutput {
    let wav: Data
    let timings: [MacAzureWordTiming]
}

// SDK 事件在内部线程回调。使用单独的同步收集器，避免捕获并发可变数组。
private final class MacAzureWordEventCollector: @unchecked Sendable {
    struct Event {
        let text: String
        let time: TimeInterval
        let textOffset: Int
    }

    private let lock = NSLock()
    private var events: [Event] = []

    func append(text: String, time: TimeInterval, offset: Int) {
        lock.lock()
        events.append(Event(text: text, time: time, textOffset: offset))
        lock.unlock()
    }

    func snapshot() -> [Event] {
        lock.lock()
        let result = events.sorted { $0.time < $1.time }
        lock.unlock()
        return result
    }
}

// MARK: - Microsoft Speech SDK for macOS (NOT REST / URLSession)

enum MacAzureSpeechError: LocalizedError {
    case invalidRegion
    case invalidVoice
    case invalidResponse
    case sdkFailure(String)

    var errorDescription: String? {
        switch self {
        case .invalidRegion:
            return "Azure 区域无效，请使用 Speech 资源所在区域（例如 northcentralus）。"
        case .invalidVoice:
            return "所选微软音色 ID 无效。"
        case .invalidResponse:
            return "微软 Speech SDK 未返回有效的 WAV 音频数据。"
        case .sdkFailure(let detail):
            return "微软 Speech SDK 合成失败：\(detail)。请确认密钥、区域和 macOS 网络连接。"
        }
    }
}

/// 合成由 MicrosoftCognitiveServicesSpeech-macOS 完成。
/// audioConfiguration: nil 阻止 SDK 直接向扬声器播放，避免与 AVAudioPlayer 重复发声。
/// speakSsml 是同步且可能耗时的调用，始终在 detached 后台任务上执行。
/// 这里使用 RIFF/WAV 输出格式，以便继续复用 AVAudioPlayer 的即时暂停/继续。
enum MacAzureSpeechAPI {
    static func synthesize(
        text: String,
        key: String,
        region: String,
        voice: String,
        rate: Double
    ) async throws -> Data {
        let result = try await synthesizeWithTiming(
            text: text, key: key, region: region, voice: voice, rate: rate
        )
        return result.wav
    }

    static func synthesizeWithTiming(
        text: String,
        key: String,
        region: String,
        voice: String,
        rate: Double
    ) async throws -> MacAzureSynthesisOutput {
        let normalizedRegion = region.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let regionValid = !normalizedRegion.isEmpty && normalizedRegion.utf8.allSatisfy {
            (48...57).contains($0) || (97...122).contains($0) || $0 == 45
        }
        guard regionValid else { throw MacAzureSpeechError.invalidRegion }
        let spec = ssmlSpec(text: text, voice: voice, rate: rate)
        guard SpeechXMLText.validVoiceID(voice), MacAzureVoices.all.contains(where: { $0.id == voice }) else {
            throw MacAzureSpeechError.invalidVoice
        }
        let ssml = spec.body
        try Task.checkCancellation()

        let started = ProcessInfo.processInfo.systemUptime
        #if DEBUG
        print("[ReaderMac][SpeechSDK] 开始合成 region=\(normalizedRegion) voice=\(voice) utf16=\(text.utf16.count)")
        #endif

        // SDK 同步 API 不能放在 SwiftUI 主线程上。
        let job = Task.detached(priority: .userInitiated) { () throws -> MacAzureSynthesisOutput in
            try Task.checkCancellation()
            let config = try SPXSpeechConfiguration(subscription: key, region: normalizedRegion)
            config.speechSynthesisVoiceName = voice
            config.setSpeechSynthesisOutputFormat(.riff24Khz16BitMonoPcm)

            let synthesizer = try SPXSpeechSynthesizer(
                speechConfiguration: config,
                audioConfiguration: nil
            )
            // SDK 词语边界可能由内部线程回调；先收集后排序。
            let collector = MacAzureWordEventCollector()
            synthesizer.addSynthesisWordBoundaryEventHandler { _, event in
                let word = event.text
                guard !word.isEmpty else { return }
                collector.append(
                    text: word,
                    time: TimeInterval(event.audioOffset) / 10_000_000,
                    offset: Int(clamping: event.textOffset)
                )
            }

            let result = try synthesizer.speakSsml(ssml)
            try Task.checkCancellation()

            guard result.reason == .synthesizingAudioCompleted else {
                throw MacAzureSpeechError.sdkFailure("result reason=\(result.reason)")
            }
            guard let audio = result.audioData else {
                throw MacAzureSpeechError.invalidResponse
            }
            let wav = audio as Data
            guard wav.count > 44,
                  wav.prefix(4) == Data("RIFF".utf8),
                  wav.subdata(in: 8..<12) == Data("WAVE".utf8) else {
                throw MacAzureSpeechError.invalidResponse
            }
            let events = collector.snapshot()

            // 使用 SDK 事件返回的实际词语文本顺序映射，避免 SSML 标签
            // 或 XML 转义导致 textOffset 与原书 UTF-16 坐标出现偏差。
            var mapper = SpeechXMLBoundaryMapper(text: text, prefixLength: spec.prefix)
            var timings: [MacAzureWordTiming] = []
            for event in events {
                guard let range = mapper.accept(raw: event.textOffset, time: event.time, spoken: event.text) else { continue }
                timings.append(MacAzureWordTiming(range: range, startTime: event.time))
            }
            return MacAzureSynthesisOutput(wav: wav, timings: timings)
        }

        // 取消外层任务时，后台结果会被丢弃。SDK 的同步网络调用不保证立刻终止。
        return try await withTaskCancellationHandler {
            let data = try await job.value
            try Task.checkCancellation()
            #if DEBUG
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            print(String(format: "[ReaderMac][SpeechSDK] 合成成功 bytes=%d 耗时=%.2f秒", data.wav.count, elapsed))
            #endif
            return data
        } onCancel: {
            job.cancel()
        }
    }

    static func makeSSML(text: String, voice: String, rate: Double) -> String {
        ssmlSpec(text: text, voice: voice, rate: rate).body
    }

    static func ssmlSpec(text: String, voice: String, rate: Double) -> (body: String, prefix: Int) {
        let percentage = Int(((min(1.50, max(1.0, rate.isFinite ? rate : 1)) - 1.0) * 100).rounded())
        let rateString = percentage >= 0 ? "+\(percentage)%" : "\(percentage)%"
        let escaped = SpeechXMLText(text).escaped
        let voice = SpeechXMLText(voice).escaped
        let start = "<speak version=\"1.0\" xmlns=\"http://www.w3.org/2001/10/synthesis\" xml:lang=\"zh-CN\"><voice name=\"\(voice)\"><prosody rate=\"\(rateString)\">"
        return (start + escaped + "</prosody></voice></speak>", start.utf16.count)
    }
}

// MARK: - Playback, session invalidation and next-segment prefetch

@MainActor
private enum MacSpeechPlaybackOwnership {
    static weak var player: MacAzureSpeechPlayer?
    static func claim(_ next: MacAzureSpeechPlayer) {
        if let previous = player, previous !== next { previous.stop() }
        player = next
    }
    static func release(_ current: MacAzureSpeechPlayer) {
        if player === current { player = nil }
    }
}

@MainActor
final class MacAzureSpeechPlayer: ObservableObject {
    enum Phase: Equatable {
        case idle
        case loading
        case playing
        case paused
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var activeRange: NSRange?
    // 段落级高亮独立于逐词进度，避免 WebKit 每个词都重排或重复定位。
    @Published private(set) var highlightedParagraph: NSRange?
    @Published private(set) var errorMessage: String?

    private var source: NSString?
    private var cursor = 0
    private var key = ""
    private var region = "northcentralus"
    private var voice = MacAzureVoices.defaultID
    private var rate: Double = 1.0
    private var generation = 0
    private var wantsPaused = false
    private var currentSegment: MacAzureTextSegment?
    private var runner: Task<Void, Never>?
    // 最多同时准备未来两段。每次新会话均取消未完成任务。
    private var prefetchTasks: [String: Task<MacAzureSynthesisOutput, Error>] = [:]
    private var synthesisCache: [String: MacAzureSynthesisOutput] = [:]
    private var cacheOrder: [String] = []
    private let cacheCapacity = 8
    private var lastPositionPublish: TimeInterval = 0
    private var highlightTimer: Timer?
    private var currentTimings: [MacAzureWordTiming] = []
    private var displayedWordIndex = -1
    private var player: MacQueuedAudioPlayer?
    private var productionFinished = false
    private let credential: @MainActor () -> String?
    private let synthesize: (String, String, String, String, Double) async throws -> MacAzureSynthesisOutput
    private let audioCache: MacAzureAudioCache

    init(credential: @escaping @MainActor () -> String? = { MacAzureSpeechKeychain.load() },
         cache: MacAzureAudioCache = .shared,
         synthesize: @escaping (String, String, String, String, Double) async throws -> MacAzureSynthesisOutput = {
             try await MacAzureSpeechAPI.synthesizeWithTiming(text: $0, key: $1, region: $2, voice: $3, rate: $4)
         }) {
        self.credential = credential
        self.audioCache = cache
        self.synthesize = synthesize
    }


    var isActive: Bool { phase != .idle }

    func start(
        source: NSString,
        offset: Int,
        region: String,
        voice: String,
        rate: Double
    ) {
        // 仅首次启动朗读时向钥匙串取密钥，之后复用本进程内缓存。
        guard let storedKey = credential() else {
            errorMessage = "请先在朗读设置中保存 Azure Speech 密钥。"
            return
        }
        startSession(
            source: source, offset: offset, region: region,
            voice: voice, rate: rate, storedKey: storedKey
        )
    }

    private func startSession(
        source: NSString,
        offset: Int,
        region: String,
        voice: String,
        rate: Double,
        storedKey: String,
        startPaused: Bool = false
    ) {
        stop()
        MacSpeechPlaybackOwnership.claim(self)
        wantsPaused = startPaused
        self.source = source
        self.cursor = max(0, min(offset, source.length))
        self.key = storedKey
        self.region = region.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.voice = voice
        self.rate = min(1.50, max(1.0, rate))
        self.phase = .loading
        productionFinished = false
        let sessionID = generation
        runner = Task { [weak self] in
            guard let self else { return }
            await self.playNext(sessionID: sessionID)
        }
    }

    func pause() {
        guard phase == .playing || phase == .loading else { return }
        refreshWordHighlight(forcePosition: true)
        wantsPaused = true
        player?.pause()
        phase = .paused
    }

    func resume() {
        guard phase == .paused else { return }
        wantsPaused = false
        if player == nil || player?.queuedCount == 0 { phase = .loading }
        else if player?.play() == true { phase = .playing }
    }

    func stop() {
        MacSpeechPlaybackOwnership.release(self)
        if phase == .playing { refreshWordHighlight(forcePosition: true) }
        generation &+= 1
        wantsPaused = false
        runner?.cancel()
        runner = nil
        for task in prefetchTasks.values { task.cancel() }
        prefetchTasks.removeAll()
        highlightTimer?.invalidate()
        highlightTimer = nil
        currentTimings = []
        displayedWordIndex = -1
        highlightedParagraph = nil
        lastPositionPublish = 0
        player?.stop()
        player = nil
        currentSegment = nil
        source = nil
        key = ""
        activeRange = nil
        phase = .idle
    }

    func restart(voice: String, rate: Double) {
        guard phase != .idle, let source, !key.isEmpty else { return }
        refreshWordHighlight(forcePosition: true)
        let paused = wantsPaused || phase == .paused
        let position = phase == .loading ? cursor : (activeRange?.location ?? currentSegment?.range.location ?? cursor)
        let currentRegion = region
        let currentKey = key
        // 音色和语速变化只重启合成会话；不再访问系统钥匙串。
        startSession(
            source: source, offset: position, region: currentRegion,
            voice: voice, rate: rate, storedKey: currentKey, startPaused: paused
        )
    }

    func clearError() { errorMessage = nil }

    private func cacheKey(for segment: MacAzureTextSegment) -> String {
        MacAzureAudioCache.identifier(region: region, voice: voice, rate: rate, text: segment.text)
    }

    // 所有常规合成和预取共用同一个磁盘缓存；I/O 在 actor 中执行，不阻塞 UI。
    private func loadOrSynthesize(_ segment: MacAzureTextSegment, identifier: String) async throws -> MacAzureSynthesisOutput {
        if let cached = await audioCache.load(identifier) { return cached }
        try Task.checkCancellation()
        let result = try await synthesize(segment.text, key, region, voice, rate)
        try Task.checkCancellation()
        audioCache.enqueue(result, for: identifier)
        return result
    }

    private func prepareAhead(source: NSString, after offset: Int) {
        var next = offset
        // 当前正在播放的 WAV 已就绪，提前生成后面的两段；控制并发上限。
        for _ in 0..<2 {
            guard let segment = MacAzureTextSegmenter.next(in: source, from: next) else { break }
            next = segment.nextOffset
            let identifier = cacheKey(for: segment)
            if synthesisCache[identifier] != nil || prefetchTasks[identifier] != nil { continue }
            let storedKey = key
            let region = self.region
            let voice = self.voice
            let rate = self.rate
            let audioCache = self.audioCache
            let synthesize = self.synthesize
            prefetchTasks[identifier] = Task(priority: .utility) {
                if let cached = await audioCache.load(identifier) { return cached }
                try Task.checkCancellation()
                let result = try await synthesize(segment.text, storedKey, region, voice, rate)
                try Task.checkCancellation()
                audioCache.enqueue(result, for: identifier)
                return result
            }
        }
    }

    private func remember(_ output: MacAzureSynthesisOutput, for segment: MacAzureTextSegment) {
        let cacheKey = cacheKey(for: segment)
        synthesisCache[cacheKey] = output
        cacheOrder.removeAll { $0 == cacheKey }
        cacheOrder.append(cacheKey)
        while cacheOrder.count > cacheCapacity {
            let oldest = cacheOrder.removeFirst()
            synthesisCache.removeValue(forKey: oldest)
        }
    }

    private func refreshWordHighlight(forcePosition: Bool = false) {
        guard phase == .playing, let player, let currentSegment, let source else { return }
        guard !currentTimings.isEmpty else { return }
        let elapsed = player.currentTime
        // 词时间戳负责推进书籍位置；只在自然段改变时更新 UI 高亮。
        while displayedWordIndex + 1 < currentTimings.count,
              currentTimings[displayedWordIndex + 1].startTime <= elapsed + 0.025 {
            displayedWordIndex += 1
        }
        guard displayedWordIndex >= 0 else { return }
        let relative = currentTimings[displayedWordIndex].range
        let absolute = NSRange(location: currentSegment.range.location + relative.location,
                               length: relative.length)
        let paragraph = ReaderParagraphRange.at(absolute.location, in: source)
        let changed = highlightedParagraph != paragraph
        if changed { highlightedParagraph = paragraph }
        // 逐词高亮跟随音频时钟；书籍位置落盘由阅读器独立节流。
        let now = ProcessInfo.processInfo.systemUptime
        if changed || forcePosition || now - lastPositionPublish >= 0.06 {
            if activeRange != absolute { activeRange = absolute }
            lastPositionPublish = now
        }
    }

    private func playNext(sessionID: Int) async {
        guard sessionID == generation, let source else { return }
        var nextOffset = cursor
        do {
            let audio = try MacQueuedAudioPlayer()
            player = audio
            audio.onIdle = { [weak self] in
                guard let self, sessionID == self.generation else { return }
                self.currentSegment = nil
                self.currentTimings = []
                self.highlightedParagraph = nil
                self.activeRange = nil
                if self.productionFinished { self.stop() }
                else { self.phase = self.wantsPaused ? .paused : .loading }
            }
            highlightTimer?.invalidate()
            highlightTimer = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in self?.refreshWordHighlight() }
            }
            while let segment = MacAzureTextSegmenter.next(in: source, from: nextOffset) {
                // PCM buffers and synthesis results stay bounded while the user pauses.
                while audio.queuedCount >= 3 {
                    try await Task.sleep(for: .milliseconds(20))
                    try Task.checkCancellation()
                    guard sessionID == generation else { return }
                }
                let identifier = cacheKey(for: segment)
                let output: MacAzureSynthesisOutput
                if let cached = synthesisCache[identifier] {
                    output = cached
                    prefetchTasks.removeValue(forKey: identifier)?.cancel()
                }
                else if let prepared = prefetchTasks.removeValue(forKey: identifier) {
                    do { output = try await prepared.value }
                    catch { try Task.checkCancellation(); output = try await loadOrSynthesize(segment, identifier: identifier) }
                } else { output = try await loadOrSynthesize(segment, identifier: identifier) }
                try Task.checkCancellation()
                guard sessionID == generation else { return }
                remember(output, for: segment)
                let wasEmpty = audio.queuedCount == 0
                try audio.enqueue(wav: output.wav, onStart: { [weak self] in
                    guard let self, sessionID == self.generation else { return }
                    self.currentSegment = segment
                    self.cursor = segment.range.location
                    self.currentTimings = output.timings
                    self.displayedWordIndex = -1
                    self.activeRange = output.timings.first.map {
                        NSRange(location: segment.range.location + $0.range.location, length: $0.range.length)
                    } ?? segment.range
                    self.highlightedParagraph = ReaderParagraphRange.at(self.activeRange!.location, in: source)
                    self.lastPositionPublish = ProcessInfo.processInfo.systemUptime
                    self.phase = self.wantsPaused ? .paused : .playing
                }, onFinish: { [weak self] in
                    guard let self, sessionID == self.generation else { return }
                    self.cursor = segment.nextOffset
                })
                if wasEmpty && !wantsPaused && !audio.play() { throw MacAzureSpeechError.invalidResponse }
                nextOffset = segment.nextOffset
                prepareAhead(source: source, after: nextOffset)
            }
            productionFinished = true
            if audio.queuedCount == 0 { stop() }
        } catch is CancellationError { return }
        catch {
            guard sessionID == generation else { return }
            let explanation = error.localizedDescription
            stop(); errorMessage = explanation
        }
    }
}
