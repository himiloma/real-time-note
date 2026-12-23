import XCTest
import AVFoundation
@testable import RealTimeNote

final class AudioPlaybackTests: XCTestCase {

    private func makeTempDir() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("RealTimeNoteAudioTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func tone(seconds: Double, freq: Double = 440) -> [Float] {
        (0..<Int(seconds * 16000)).map { Float(0.4 * sin(2 * Double.pi * freq * Double($0) / 16000)) }
    }

    private func wavInfo(_ url: URL) throws -> (seconds: Double, rate: Double, channels: UInt32) {
        let f = try AVAudioFile(forReading: url)
        return (Double(f.length) / f.fileFormat.sampleRate, f.fileFormat.sampleRate, f.fileFormat.channelCount)
    }

    // MARK: WAVRecorder

    func testRecorderWritesOneSecond() throws {
        let url = makeTempDir().appendingPathComponent("rec.wav")
        let rec = try WAVRecorder(url: url)
        rec.append(samples: tone(seconds: 1))
        let d = rec.finish()
        XCTAssertEqual(d, 1.0, accuracy: 0.01)
        let info = try wavInfo(url)
        XCTAssertEqual(info.seconds, 1.0, accuracy: 0.01)
        XCTAssertEqual(info.rate, 16000)
        XCTAssertEqual(info.channels, 1)
    }

    func testRecorderAppendsToExistingFile() throws {
        let dir = makeTempDir()
        let url = dir.appendingPathComponent("nested/dir/rec.wav")
        let first = try WAVRecorder(url: url)
        first.append(samples: tone(seconds: 1))
        first.finish()

        let second = try WAVRecorder(url: url)
        XCTAssertEqual(second.duration, 1.0, accuracy: 0.01)
        second.append(samples: tone(seconds: 1, freq: 880))
        let total = second.finish()
        XCTAssertEqual(total, 2.0, accuracy: 0.01)

        let info = try wavInfo(url)
        XCTAssertEqual(info.seconds, 2.0, accuracy: 0.01)
        XCTAssertEqual(info.rate, 16000)
        XCTAssertEqual(info.channels, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.deletingPathExtension().appendingPathExtension("prev.wav").path))
    }

    func testRecorderNonAppendingTruncates() throws {
        let url = makeTempDir().appendingPathComponent("rec.wav")
        let a = try WAVRecorder(url: url)
        a.append(samples: tone(seconds: 1)); a.finish()
        let b = try WAVRecorder(url: url, appending: false)
        b.append(samples: tone(seconds: 0.5))
        XCTAssertEqual(b.finish(), 0.5, accuracy: 0.01)
    }

    func testMixerAlignsAndClips() throws {
        let url = makeTempDir().appendingPathComponent("mix.wav")
        let rec = try WAVRecorder(url: url)
        let mixer = RecordingMixer(recorder: rec, channels: [.microphone, .systemAudio])
        mixer.push(.microphone, samples: [Float](repeating: 0.9, count: 16000))
        mixer.push(.systemAudio, samples: [Float](repeating: 0.9, count: 8000))
        mixer.push(.systemAudio, samples: [Float](repeating: 0.9, count: 8000))
        let d = mixer.finish()
        XCTAssertEqual(d, 1.0, accuracy: 0.01)
        let f = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: 16000)!
        try f.read(into: buf)
        let peak = (0..<Int(buf.frameLength)).map { abs(buf.floatChannelData![0][$0]) }.max() ?? 0
        XCTAssertGreaterThan(peak, 0.99)   // 0.9 + 0.9 clipped to ~1.0
        XCTAssertLessThanOrEqual(peak, 1.0001)
    }

    // MARK: AudioPlaybackManager

    @MainActor
    func testPlaybackLoadsURLAndDuration() async throws {
        let url = makeTempDir().appendingPathComponent("play.wav")
        let rec = try WAVRecorder(url: url)
        rec.append(samples: tone(seconds: 2))
        rec.finish()

        let mgr = AudioPlaybackManager()
        mgr.play(url: url, at: 0.5)
        XCTAssertEqual(mgr.loadedURL, url)
        for _ in 0..<50 where mgr.duration == 0 { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertEqual(mgr.duration, 2.0, accuracy: 0.05)
        XCTAssertNil(mgr.errorMessage)
        mgr.pause()
        XCTAssertFalse(mgr.isPlaying)
        mgr.stop()
        XCTAssertNil(mgr.loadedURL)
    }

    @MainActor
    func testPlaybackMissingFileSetsError() {
        let mgr = AudioPlaybackManager()
        mgr.play(url: URL(fileURLWithPath: "/tmp/definitely-missing-\(UUID().uuidString).wav"), at: 0)
        XCTAssertNotNil(mgr.errorMessage)
    }
}
