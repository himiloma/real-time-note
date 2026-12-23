import Foundation
import AVFoundation
import CoreMedia

enum MediaAudioError: LocalizedError {
    case noAudioTrack
    case unreadable(String)
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .noAudioTrack:
            return "该文件不包含音频轨道（可能是无声视频）。"
        case .unreadable(let s):
            return "无法读取该媒体文件：\(s)"
        case .writeFailed(let s):
            return "写入临时音频文件失败：\(s)"
        }
    }
}

enum MediaAudioExtractor {
    static let supportedExtensions: Set<String> = [
        "m4a", "mp3", "wav", "flac", "aiff", "aac", "caf", "mp4", "mov", "m4v"
    ]

    static func isSupported(_ url: URL) -> Bool {
        supportedExtensions.contains(url.pathExtension.lowercased())
    }

    // MARK: Public API

    /// Decodes the audio of `url` to a temporary 16 kHz mono 16-bit PCM WAV file.
    static func extractToMono16kWAV(
        from url: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> (wavURL: URL, duration: TimeInterval) {
        let wavURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("rtn_\(UUID().uuidString).wav")
        do {
            let duration = try await decode(url: url, onProgress: onProgress) {
                try WAVSink(url: wavURL)
            }
            return (wavURL, duration)
        } catch {
            try? FileManager.default.removeItem(at: wavURL)
            throw error
        }
    }

    /// Decodes the audio of `url` into memory as 16 kHz mono Float32 samples.
    static func extractToFloatArray16k(
        from url: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> (samples: [Float], duration: TimeInterval) {
        let box = SampleBox()
        let duration = try await decode(url: url, onProgress: onProgress) { box }
        return (box.samples, duration)
    }

    // MARK: Core decode loop

    private static let outputSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: 16000,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: true
    ]

    /// Reads all audio as 16k mono float, feeding it to a sink. Returns duration in seconds.
    private static func decode(
        url: URL,
        onProgress: @escaping @Sendable (Double) -> Void,
        makeSink: @escaping @Sendable () throws -> SampleSink
    ) async throws -> TimeInterval {
        if url.isFileURL && !FileManager.default.fileExists(atPath: url.path) {
            throw MediaAudioError.unreadable("文件不存在：\(url.lastPathComponent)")
        }
        let asset = AVURLAsset(url: url)
        let tracks: [AVAssetTrack]
        let assetDuration: TimeInterval
        do {
            tracks = try await asset.loadTracks(withMediaType: .audio)
            let d = try await asset.load(.duration)
            assetDuration = d.isNumeric ? d.seconds : 0
        } catch {
            throw MediaAudioError.unreadable(error.localizedDescription)
        }
        guard !tracks.isEmpty else { throw MediaAudioError.noAudioTrack }

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw MediaAudioError.unreadable(error.localizedDescription)
        }
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw MediaAudioError.unreadable("不支持的音频格式")
        }
        reader.add(output)
        guard reader.startReading() else {
            throw MediaAudioError.unreadable(reader.error?.localizedDescription ?? "无法开始读取")
        }

        let task = Task.detached(priority: .userInitiated) { () throws -> TimeInterval in
            let sink = try makeSink()
            var totalSamples = 0
            var lastReported = -1.0
            onProgress(0)
            do {
                while true {
                    try Task.checkCancellation()
                    guard let sb = output.copyNextSampleBuffer() else { break }
                    guard let block = CMSampleBufferGetDataBuffer(sb) else { continue }
                    let length = CMBlockBufferGetDataLength(block)
                    let count = length / MemoryLayout<Float>.size
                    guard count > 0 else { continue }
                    var failure: OSStatus = noErr
                    let samples = [Float](unsafeUninitializedCapacity: count) { buf, initialized in
                        failure = CMBlockBufferCopyDataBytes(
                            block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size,
                            destination: buf.baseAddress!)
                        initialized = failure == noErr ? count : 0
                    }
                    if failure != noErr {
                        throw MediaAudioError.unreadable("解码数据读取失败（\(failure)）")
                    }
                    try sink.append(samples)
                    totalSamples += count
                    if assetDuration > 0 {
                        let frac = min(Double(totalSamples) / 16000 / assetDuration, 0.999)
                        if frac - lastReported >= 0.005 {
                            lastReported = frac
                            onProgress(frac)
                        }
                    }
                }
            } catch {
                reader.cancelReading()
                sink.abort()
                throw error
            }

            if reader.status == .failed {
                sink.abort()
                throw MediaAudioError.unreadable(reader.error?.localizedDescription ?? "解码失败")
            }
            if reader.status == .cancelled {
                sink.abort()
                throw CancellationError()
            }
            try sink.finish()
            onProgress(1.0)
            let sampleDuration = Double(totalSamples) / 16000
            return assetDuration > 0 ? assetDuration : sampleDuration
        }

        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}

// MARK: - Sinks

private protocol SampleSink: AnyObject {
    func append(_ samples: [Float]) throws
    func finish() throws
    func abort()
}

private final class SampleBox: SampleSink, @unchecked Sendable {
    var samples: [Float] = []
    func append(_ s: [Float]) throws { samples.append(contentsOf: s) }
    func finish() throws {}
    func abort() { samples.removeAll() }
}

private final class WAVSink: SampleSink, @unchecked Sendable {
    private var file: AVAudioFile?
    private let format: AVAudioFormat

    init(url: URL) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        do {
            let f = try AVAudioFile(forWriting: url, settings: settings,
                                    commonFormat: .pcmFormatFloat32, interleaved: false)
            file = f
            format = f.processingFormat
        } catch {
            throw MediaAudioError.writeFailed(error.localizedDescription)
        }
    }

    func append(_ samples: [Float]) throws {
        guard let file, !samples.isEmpty,
              let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let dst = buf.floatChannelData?[0] else { return }
        samples.withUnsafeBufferPointer { src in
            dst.update(from: src.baseAddress!, count: samples.count)
        }
        buf.frameLength = AVAudioFrameCount(samples.count)
        do {
            try file.write(from: buf)
        } catch {
            throw MediaAudioError.writeFailed(error.localizedDescription)
        }
    }

    func finish() throws { file = nil } // releasing AVAudioFile finalizes the WAV header
    func abort() { file = nil }
}
