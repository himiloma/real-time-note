import Foundation
import AVFoundation

/// Thread-safe writer of 16 kHz mono 16-bit PCM WAV. All disk work happens on a private serial queue.
///
/// `AVAudioFile(forWriting:)` truncates an existing file, so when `url` already exists the
/// old content is moved aside to `<name>.prev.wav`, streamed into the new file, and then
/// deleted; recording continues after it ("append" semantics). If a crash left a `.prev.wav`
/// behind, it is treated as the authoritative earlier content.
final class WAVRecorder: @unchecked Sendable {
    static let sampleRate: Double = 16000

    let url: URL
    private let queue = DispatchQueue(label: "realTimeNote.wavRecorder", qos: .utility)
    private var file: AVAudioFile?
    private var format: AVAudioFormat?
    private var frames: Int64 = 0
    private var failure: Error?
    private let durationLock = NSLock()
    private var _duration: TimeInterval = 0

    /// Total duration of the file (including any pre-existing content), in seconds.
    var duration: TimeInterval {
        durationLock.lock(); defer { durationLock.unlock() }
        return _duration
    }

    /// First error that occurred while writing asynchronously, if any.
    var writeError: Error? { queue.sync { failure } }

    private static var fileSettings: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
    }

    init(url: URL, appending: Bool = true) throws {
        self.url = url
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            throw MediaAudioError.writeFailed(error.localizedDescription)
        }

        let prev = url.deletingPathExtension().appendingPathExtension("prev.wav")
        var previousSource: URL?
        if appending {
            if fm.fileExists(atPath: prev.path) {
                try? fm.removeItem(at: url)
                previousSource = prev
            } else if fm.fileExists(atPath: url.path) {
                do { try fm.moveItem(at: url, to: prev) } catch {
                    throw MediaAudioError.writeFailed(error.localizedDescription)
                }
                previousSource = prev
            }
        } else {
            try? fm.removeItem(at: url)
            try? fm.removeItem(at: prev)
        }

        let out: AVAudioFile
        do {
            out = try AVAudioFile(forWriting: url, settings: Self.fileSettings,
                                  commonFormat: .pcmFormatInt16, interleaved: true)
        } catch {
            if let previousSource, !fm.fileExists(atPath: url.path) { try? fm.moveItem(at: previousSource, to: url) }
            throw MediaAudioError.writeFailed(error.localizedDescription)
        }
        file = out
        format = out.processingFormat

        if let previousSource {
            if let old = try? AVAudioFile(forReading: previousSource, commonFormat: .pcmFormatInt16, interleaved: true),
               old.processingFormat.sampleRate == 16000, old.processingFormat.channelCount == 1 {
                let chunk: AVAudioFrameCount = 65536
                if let buf = AVAudioPCMBuffer(pcmFormat: old.processingFormat, frameCapacity: chunk) {
                    while old.framePosition < old.length {
                        do {
                            buf.frameLength = 0
                            try old.read(into: buf, frameCount: chunk)
                            if buf.frameLength == 0 { break }
                            try out.write(from: buf)
                            frames += Int64(buf.frameLength)
                        } catch {
                            break
                        }
                    }
                }
            }
            try? fm.removeItem(at: previousSource)
        }
        setDuration()
    }

    private func setDuration() {
        let d = Double(frames) / Self.sampleRate
        durationLock.lock(); _duration = d; durationLock.unlock()
    }

    /// Queues samples (16 kHz mono Float32, nominal -1...1) for writing.
    func append(samples: [Float]) {
        guard !samples.isEmpty else { return }
        queue.async { [self] in
            guard let file, let format,
                  let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
                  let dst = buf.int16ChannelData?[0] else { return }
            for i in 0..<samples.count {
                let v = max(-1, min(1, samples[i]))
                dst[i] = Int16((v * 32767).rounded())
            }
            buf.frameLength = AVAudioFrameCount(samples.count)
            do {
                try file.write(from: buf)
                frames += Int64(samples.count)
                setDuration()
            } catch {
                if failure == nil { failure = error }
            }
        }
    }

    /// Flushes pending writes and closes the file. Returns the total duration. Idempotent.
    @discardableResult
    func finish() -> TimeInterval {
        queue.sync {
            file = nil   // releasing AVAudioFile finalizes the WAV header
            format = nil
        }
        return duration
    }
}

/// Mixes up to two live channels (aligned by sample counts) into one WAV recorder.
/// With a single active channel samples pass straight through.
final class RecordingMixer: @unchecked Sendable {
    let recorder: WAVRecorder
    private let channels: Set<AudioChannelTag>
    private let queue = DispatchQueue(label: "realTimeNote.recordingMixer", qos: .utility)
    private var buffers: [AudioChannelTag: [Float]] = [:]
    /// If one channel gets this far ahead of the other (e.g. a source stalled), pad the lagging one with silence.
    private let maxSkew = 48000   // 3 s

    init(recorder: WAVRecorder, channels: Set<AudioChannelTag>) {
        self.recorder = recorder
        self.channels = channels
    }

    func push(_ channel: AudioChannelTag, samples: [Float]) {
        guard !samples.isEmpty else { return }
        if channels.count <= 1 {
            recorder.append(samples: samples)
            return
        }
        queue.async { [self] in
            buffers[channel, default: []].append(contentsOf: samples)
            mixAvailable(flushAll: false)
        }
    }

    /// Flushes remaining audio and closes the recorder. Returns the total duration.
    @discardableResult
    func finish() -> TimeInterval {
        queue.sync { mixAvailable(flushAll: true) }
        return recorder.finish()
    }

    private func mixAvailable(flushAll: Bool) {
        let a = buffers[.microphone] ?? []
        let b = buffers[.systemAudio] ?? []
        var n = min(a.count, b.count)
        let longest = max(a.count, b.count)
        if flushAll || longest - n > maxSkew { n = longest }
        guard n > 0 else { return }
        var mixed = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let s = (i < a.count ? a[i] : 0) + (i < b.count ? b[i] : 0)
            mixed[i] = max(-1, min(1, s))
        }
        buffers[.microphone] = a.count > n ? Array(a[n...]) : []
        buffers[.systemAudio] = b.count > n ? Array(b[n...]) : []
        recorder.append(samples: mixed)
    }
}
