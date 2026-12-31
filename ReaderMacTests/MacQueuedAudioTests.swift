import XCTest
import AVFoundation
@testable import ReaderMac

@MainActor final class MacQueuedAudioTests: XCTestCase {
    private func wav(frames: Int = 8192) -> Data {
        var data = Data("RIFF".utf8)
        func u32(_ x: UInt32) { var v = x.littleEndian; withUnsafeBytes(of: &v) { data.append(contentsOf: $0) } }
        func u16(_ x: UInt16) { var v = x.littleEndian; withUnsafeBytes(of: &v) { data.append(contentsOf: $0) } }
        u32(UInt32(36 + frames * 2)); data.append(Data("WAVEfmt ".utf8)); u32(16)
        u16(1); u16(1); u32(24_000); u32(48_000); u16(2); u16(16)
        data.append(Data("data".utf8)); u32(UInt32(frames * 2))
        for _ in 0..<frames { u16(8192) }
        return data
    }
    func testAdjacentBuffersHaveNoInternalSilentGap() throws {
        let player = try MacQueuedAudioPlayer(manualRendering: true)
        defer { player.stop() }
        try player.enqueue(wav: wav(), onStart: {}, onFinish: {})
        try player.enqueue(wav: wav(), onStart: {}, onFinish: {})
        XCTAssertEqual(player.queuedCount, 2)
        XCTAssertTrue(player.play())
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: player.engine.manualRenderingFormat, frameCapacity: 1024))
        var samples: [Float] = []
        for _ in 0..<20 {
            let status = try player.engine.renderOffline(1024, to: buffer)
            XCTAssertEqual(status, .success)
            samples.append(contentsOf: UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
        }
        let first = try XCTUnwrap(samples.firstIndex { abs($0) > 0.01 })
        let last = try XCTUnwrap(samples.lastIndex { abs($0) > 0.01 })
        var gap = 0, longest = 0
        for sample in samples[first...last] {
            gap = abs(sample) <= 0.01 ? gap + 1 : 0
            longest = max(longest, gap)
        }
        XCTAssertLessThanOrEqual(longest, 1)
        XCTAssertGreaterThanOrEqual(last - first + 1, 16_384)
    }
    func testMalformedAndUnexpectedWAVAreRejected() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        XCTAssertThrowsError(try MacQueuedAudioPlayer.decode(Data("RIFF".utf8), format: format))
        var truncated = wav(); truncated.removeLast()
        XCTAssertThrowsError(try MacQueuedAudioPlayer.decode(truncated, format: format))
        var wrongFormat = wav(); wrongFormat[20] = 3
        XCTAssertThrowsError(try MacQueuedAudioPlayer.decode(wrongFormat, format: format))
    }
}
