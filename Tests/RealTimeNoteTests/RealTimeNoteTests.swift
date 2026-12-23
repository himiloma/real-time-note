import XCTest
import AVFoundation
@testable import RealTimeNote

final class MediaExtractionTests: XCTestCase {
    private var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("rtn-media-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
    }

    /// Writes a 2 s 440 Hz stereo 44.1 kHz tone as AAC .m4a.
    private func makeToneM4A(seconds: Double = 2.0) throws -> URL {
        let url = tmp.appendingPathComponent("tone.m4a")
        let sr = 44100.0
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sr,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 96000
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sr, channels: 2, interleaved: false)!
        let frames = AVAudioFrameCount(sr * seconds)
        let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buf.frameLength = frames
        for ch in 0..<2 {
            let p = buf.floatChannelData![ch]
            for i in 0..<Int(frames) { p[i] = 0.5 * sinf(2 * .pi * 440 * Float(i) / Float(sr)) }
        }
        try file.write(from: buf)
        return url
    }

    func testSupportedExtensions() {
        for ext in ["m4a", "mp3", "wav", "flac", "mp4", "mov"] {
            XCTAssertTrue(MediaAudioExtractor.supportedExtensions.contains(ext), ext)
        }
        XCTAssertTrue(MediaAudioExtractor.isSupported(URL(fileURLWithPath: "/tmp/a.MOV")))
        XCTAssertFalse(MediaAudioExtractor.isSupported(URL(fileURLWithPath: "/tmp/a.txt")))
    }

    func testExtractFloatArray16k() async throws {
        let url = try makeToneM4A()
        let (samples, duration) = try await MediaAudioExtractor.extractToFloatArray16k(from: url, onProgress: { _ in })
        XCTAssertEqual(duration, 2.0, accuracy: 0.2)
        XCTAssertEqual(Double(samples.count), 16000 * 2.0, accuracy: 16000 * 0.2)
        let peak = samples.map { abs($0) }.max() ?? 0
        XCTAssertGreaterThan(peak, 0.1)
    }

    func testExtractToWAV() async throws {
        let url = try makeToneM4A()
        let (wav, duration) = try await MediaAudioExtractor.extractToMono16kWAV(from: url, onProgress: { _ in })
        defer { try? FileManager.default.removeItem(at: wav) }
        XCTAssertEqual(duration, 2.0, accuracy: 0.2)
        let f = try AVAudioFile(forReading: wav)
        XCTAssertEqual(f.processingFormat.sampleRate, 16000)
        XCTAssertEqual(f.processingFormat.channelCount, 1)
        XCTAssertGreaterThan(f.length, 16000)
    }

    func testMissingFileThrows() async {
        let url = tmp.appendingPathComponent("nope.m4a")
        do {
            _ = try await MediaAudioExtractor.extractToFloatArray16k(from: url, onProgress: { _ in })
            XCTFail("should throw")
        } catch {
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
    }
}
