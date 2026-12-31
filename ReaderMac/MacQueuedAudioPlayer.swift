import AVFoundation
import Foundation

/// A single render clock schedules adjacent PCM buffers before the prior one ends.
/// Only an actual empty queue resets the node clock; normal passage transitions do not.
@MainActor final class MacQueuedAudioPlayer {
    let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
    private struct Entry {
        let id: UUID
        let startFrame: AVAudioFramePosition
        let onStart: () -> Void
        let onFinish: () -> Void
    }
    private var entries: [Entry] = []
    private var scheduledFrames: AVAudioFramePosition = 0
    private var revision = 0
    var onIdle: (() -> Void)?
    var queuedCount: Int { entries.count }
    var currentTime: TimeInterval {
        guard let first = entries.first, let render = node.lastRenderTime,
              let time = node.playerTime(forNodeTime: render) else { return 0 }
        return max(0, Double(time.sampleTime - first.startFrame) / format.sampleRate)
    }
    init(manualRendering: Bool = false) throws {
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        if manualRendering { try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 1024) }
        try engine.start()
    }
    func enqueue(wav: Data, onStart: @escaping () -> Void, onFinish: @escaping () -> Void) throws {
        let buffer = try Self.decode(wav, format: format)
        if entries.isEmpty { node.stop(); scheduledFrames = 0 }
        let entry = Entry(id: UUID(), startFrame: scheduledFrames, onStart: onStart, onFinish: onFinish)
        scheduledFrames += AVAudioFramePosition(buffer.frameLength)
        entries.append(entry)
        let token = revision
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.revision == token else { return }
                self.finished(entry.id)
            }
        }
        if entries.count == 1 { onStart() }
    }
    private func finished(_ id: UUID) {
        guard entries.first?.id == id else { return }
        let completed = entries.removeFirst()
        completed.onFinish()
        if let next = entries.first { next.onStart() }
        else { node.stop(); onIdle?() }
    }
    func play() -> Bool {
        do { if !engine.isRunning { try engine.start() }; node.play(); return true }
        catch { return false }
    }
    func pause() { node.pause() }
    func stop() {
        revision &+= 1; entries.removeAll(); node.stop(); engine.stop(); onIdle = nil
    }
    static func decode(_ wav: Data, format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        func invalid() -> NSError { NSError(domain: "ReaderMac.PCM", code: 1, userInfo: [NSLocalizedDescriptionKey: "Azure WAV 格式不完整或不是 24 kHz 单声道 PCM"] ) }
        guard wav.count >= 44, wav.count <= 12 * 1024 * 1024,
              wav.prefix(4) == Data("RIFF".utf8), wav.subdata(in: 8..<12) == Data("WAVE".utf8) else { throw invalid() }
        func u16(_ i: Int) -> Int { Int(wav[i]) | Int(wav[i + 1]) << 8 }
        func u32(_ i: Int) -> Int { u16(i) | u16(i + 2) << 16 }
        let end = u32(4) + 8
        guard end <= wav.count, end >= 44 else { throw invalid() }
        var offset = 12, pcm: Range<Int>?, validFormat = false
        while offset + 8 <= end {
            let size = u32(offset + 4), begin = offset + 8
            guard size <= end - begin else { throw invalid() }
            let tag = wav.subdata(in: offset..<(offset + 4))
            if tag == Data("fmt ".utf8), size >= 16 {
                validFormat = u16(begin) == 1 && u16(begin + 2) == 1 && u32(begin + 4) == 24_000 && u16(begin + 14) == 16
            }
            if tag == Data("data".utf8) { pcm = begin..<(begin + size) }
            offset = begin + size + (size % 2)
        }
        guard validFormat, let pcm, !pcm.isEmpty, pcm.count.isMultiple(of: 2),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(pcm.count / 2)),
              let channel = buffer.floatChannelData?[0] else { throw invalid() }
        buffer.frameLength = buffer.frameCapacity
        for frame in 0..<Int(buffer.frameLength) {
            channel[frame] = Float(Int16(bitPattern: UInt16(u16(pcm.lowerBound + frame * 2)))) / 32768
        }
        return buffer
    }
}
