import Foundation
import AVFoundation
import CoreMedia
import Speech

// MARK: - Errors

enum SpeechEngineError: LocalizedError {
    case unavailable
    case localeNotSupported(String)
    case assetsNotInstalled
    case audioFormat(String)
    case alreadyRunning

    var errorDescription: String? {
        switch self {
        case .unavailable: return "此设备不支持系统原生语音转写（SpeechAnalyzer）。"
        case .localeNotSupported(let id): return "系统语音转写不支持语言：\(id)。"
        case .assetsNotInstalled: return "语音模型尚未安装，请先在设置中准备引擎。"
        case .audioFormat(let s): return "音频格式转换失败：\(s)"
        case .alreadyRunning: return "转写已在进行中。"
        }
    }
}

// MARK: - Helpers

/// Converts 16 kHz mono Float32 chunks into the analyzer's preferred format.
private final class ChunkConverter: @unchecked Sendable {
    private let outFormat: AVAudioFormat
    private var inFormat: AVAudioFormat?
    private var converter: AVAudioConverter?

    init(outFormat: AVAudioFormat) { self.outFormat = outFormat }

    func convert(samples: [Float], sampleRate: Double) throws -> AVAudioPCMBuffer? {
        guard !samples.isEmpty else { return nil }
        if inFormat == nil || inFormat?.sampleRate != sampleRate {
            guard let f = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                        channels: 1, interleaved: false) else {
                throw SpeechEngineError.audioFormat("无法创建输入格式")
            }
            inFormat = f
            converter = nil
        }
        guard let inFormat else { return nil }
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(samples.count)) else {
            throw SpeechEngineError.audioFormat("无法分配输入缓冲")
        }
        inBuf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            if let dst = inBuf.floatChannelData?[0], let base = src.baseAddress {
                dst.update(from: base, count: samples.count)
            }
        }
        // Fast path: identical format.
        if inFormat.commonFormat == outFormat.commonFormat,
           inFormat.sampleRate == outFormat.sampleRate,
           inFormat.channelCount == outFormat.channelCount,
           inFormat.isInterleaved == outFormat.isInterleaved {
            return inBuf
        }
        if converter == nil {
            converter = AVAudioConverter(from: inFormat, to: outFormat)
        }
        guard let converter else { throw SpeechEngineError.audioFormat("无法创建转换器") }
        let ratio = outFormat.sampleRate / inFormat.sampleRate
        let cap = AVAudioFrameCount((Double(samples.count) * ratio).rounded(.up)) + 64
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap) else {
            throw SpeechEngineError.audioFormat("无法分配输出缓冲")
        }
        var supplied = false
        var convError: NSError?
        let status = converter.convert(to: outBuf, error: &convError) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return inBuf
        }
        if status == .error {
            throw SpeechEngineError.audioFormat(convError?.localizedDescription ?? "未知错误")
        }
        return outBuf.frameLength > 0 ? outBuf : nil
    }
}

/// Tracks wall-clock time at which audio (identified by its end time on the analyzer timeline) was fed.
private final class LatencyTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(audioEnd: Double, wall: CFAbsoluteTime)] = []

    func recordFed(audioEnd: Double) {
        lock.lock(); defer { lock.unlock() }
        entries.append((audioEnd, CFAbsoluteTimeGetCurrent()))
        if entries.count > 4000 { entries.removeFirst(entries.count - 2000) }
    }

    /// Latency in ms for a result whose audio ended at `end` (analyzer timeline), or nil if unknown.
    func latencyMs(forResultEnd end: Double) -> Double? {
        lock.lock(); defer { lock.unlock() }
        guard let idx = entries.firstIndex(where: { $0.audioEnd >= end - 0.0001 }) else { return nil }
        let ms = (CFAbsoluteTimeGetCurrent() - entries[idx].wall) * 1000
        if idx > 0 { entries.removeFirst(idx) }
        return max(0, ms)
    }
}

/// Holds the state of one streaming session.
private final class StreamSession: @unchecked Sendable {
    private let lock = NSLock()
    private var stopRequested = false
    private var pump: Task<Void, Never>?
    var run: Task<Void, Error>?

    func attachPump(_ t: Task<Void, Never>) {
        lock.lock()
        pump = t
        let stop = stopRequested
        lock.unlock()
        if stop { t.cancel() }
    }

    func requestStop() {
        lock.lock()
        stopRequested = true
        let p = pump
        lock.unlock()
        p?.cancel()
    }

    var isStopRequested: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopRequested
    }
}

/// Assigns stable ids to the current volatile segment and rotates after a final.
private final class SegmentIDAllocator: @unchecked Sendable {
    private let lock = NSLock()
    private var current = UUID()
    func currentID() -> UUID { lock.lock(); defer { lock.unlock() }; return current }
    func rotate() { lock.lock(); current = UUID(); lock.unlock() }
}

// MARK: - Engine

@available(macOS 26.0, *)
final class SpeechAnalyzerEngine: TranscriptionEngine, @unchecked Sendable {
    let kind: ASREngineKind = .speechAnalyzer

    private let stateLock = NSLock()
    private var session: StreamSession?

    init() {}

    // MARK: Readiness / assets

    func checkReadiness(locale: Locale) async -> (ready: Bool, detail: String) {
        guard SpeechTranscriber.isAvailable else {
            return (false, "此设备不支持系统原生语音转写。")
        }
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            return (false, "系统语音转写不支持语言 \(locale.identifier)。")
        }
        let t = Self.makeTranscriber(locale: supported, volatile: false)
        switch await AssetInventory.status(forModules: [t]) {
        case .installed: return (true, "语音模型已就绪（\(supported.identifier)）。")
        case .downloading: return (false, "语音模型正在下载中…")
        case .supported: return (false, "语音模型尚未下载，点击“准备引擎”即可一键安装。")
        case .unsupported: return (false, "系统语音转写不支持语言 \(supported.identifier)。")
        @unknown default: return (false, "语音模型状态未知。")
        }
    }

    func prepare(locale: Locale, modelVariant: String?,
                 onProgress: @escaping @Sendable (Double, String) -> Void) async throws {
        guard SpeechTranscriber.isAvailable else { throw SpeechEngineError.unavailable }
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw SpeechEngineError.localeNotSupported(locale.identifier)
        }
        let t = Self.makeTranscriber(locale: supported, volatile: true)
        try await Self.ensureAssets(for: t, locale: supported, onProgress: onProgress)
        onProgress(1.0, "语音模型已就绪")
    }

    private static func makeTranscriber(locale: Locale, volatile: Bool) -> SpeechTranscriber {
        SpeechTranscriber(locale: locale,
                          transcriptionOptions: [],
                          reportingOptions: volatile ? [.volatileResults, .fastResults] : [],
                          attributeOptions: [.audioTimeRange])
    }

    private static func ensureAssets(for transcriber: SpeechTranscriber, locale: Locale,
                                     onProgress: @escaping @Sendable (Double, String) -> Void) async throws {
        let status = await AssetInventory.status(forModules: [transcriber])
        if status == .unsupported { throw SpeechEngineError.localeNotSupported(locale.identifier) }
        if status != .installed {
            onProgress(0, "正在下载系统语音模型…")
            if let req = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                let progress = req.progress
                let poller = Task {
                    while !Task.isCancelled {
                        let f = progress.fractionCompleted
                        if f.isFinite { onProgress(min(max(f, 0), 0.99), "正在下载系统语音模型… \(Int(f * 100))%") }
                        try? await Task.sleep(nanoseconds: 250_000_000)
                    }
                }
                defer { poller.cancel() }
                try await req.downloadAndInstall()
            }
        }
        // Best-effort reservation so the locale stays allocated for this app.
        _ = try? await AssetInventory.reserve(locale: locale)
    }

    private func swapSession(_ new: StreamSession) -> StreamSession? {
        stateLock.lock(); defer { stateLock.unlock() }
        let old = session
        session = new
        return old
    }
    private func clearSession(_ s: StreamSession) {
        stateLock.lock(); defer { stateLock.unlock() }
        if session === s { session = nil }
    }
    private func currentSession() -> StreamSession? {
        stateLock.lock(); defer { stateLock.unlock() }
        return session
    }

    // MARK: Streaming

    func startStreaming(locale: Locale, channel: AudioChannelTag,
                        audioStream: AsyncStream<AudioChunk>,
                        onSegment: @escaping @Sendable (TranscriptSegment) -> Void,
                        onLatencyMs: @escaping @Sendable (Double) -> Void) async throws {
        guard SpeechTranscriber.isAvailable else { throw SpeechEngineError.unavailable }
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw SpeechEngineError.localeNotSupported(locale.identifier)
        }

        let session = StreamSession()
        let previous = swapSession(session)
        previous?.requestStop()
        if let prevRun = previous?.run { _ = try? await prevRun.value }

        let run = Task<Void, Error> {
            let transcriber = Self.makeTranscriber(locale: supported, volatile: true)
            if await AssetInventory.status(forModules: [transcriber]) != .installed {
                try await Self.ensureAssets(for: transcriber, locale: supported, onProgress: { _, _ in })
            }
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            let bestFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
            let outFormat = bestFormat ?? AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000,
                                                        channels: 1, interleaved: false)!
            try await analyzer.prepareToAnalyze(in: bestFormat)

            let (inputStream, inputCont) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .unbounded)
            let tracker = LatencyTracker()
            let ids = SegmentIDAllocator()
            let baseTime = BaseTime()

            // Results consumer.
            let resultsTask = Task<Void, Error> {
                for try await result in transcriber.results {
                    let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    let start = CMTimeGetSeconds(result.range.start)
                    let end = CMTimeGetSeconds(result.range.end)
                    let isFinal = result.isFinal
                    if text.isEmpty {
                        if isFinal { ids.rotate() }
                        continue
                    }
                    let offset = baseTime.value
                    if end.isFinite, let ms = tracker.latencyMs(forResultEnd: end) { onLatencyMs(ms) }
                    let seg = TranscriptSegment(
                        id: ids.currentID(),
                        startTime: (start.isFinite ? start : 0) + offset,
                        endTime: (end.isFinite ? end : 0) + offset,
                        text: text, isFinal: isFinal, channel: channel, isSentToWriter: false)
                    onSegment(seg)
                    if isFinal { ids.rotate() }
                }
            }

            do {
                try await analyzer.start(inputSequence: inputStream)
            } catch {
                inputCont.finish()
                resultsTask.cancel()
                await analyzer.cancelAndFinishNow()
                throw error
            }

            // Audio pump (cancelled by stopStreaming).
            let converter = ChunkConverter(outFormat: outFormat)
            let pump = Task<Void, Never> {
                var fedSeconds = 0.0
                for await chunk in audioStream {
                    if Task.isCancelled { break }
                    if chunk.samples.isEmpty { continue }
                    baseTime.setIfNeeded(chunk.timestamp)
                    do {
                        if let buf = try converter.convert(samples: chunk.samples, sampleRate: chunk.sampleRate) {
                            fedSeconds += Double(chunk.samples.count) / chunk.sampleRate
                            tracker.recordFed(audioEnd: fedSeconds)
                            inputCont.yield(AnalyzerInput(buffer: buf))
                        }
                    } catch {
                        continue
                    }
                }
            }
            session.attachPump(pump)
            await pump.value
            inputCont.finish()

            do {
                try await analyzer.finalizeAndFinishThroughEndOfInput()
            } catch {
                await analyzer.cancelAndFinishNow()
            }
            _ = try? await resultsTask.value
        }
        session.run = run

        try await withTaskCancellationHandler {
            try await run.value
        } onCancel: {
            session.requestStop()
        }

        clearSession(session)
    }

    func stopStreaming() async {
        guard let s = currentSession() else { return }
        s.requestStop()
        if let run = s.run { _ = try? await run.value }
    }

    // MARK: File transcription

    func transcribeFile(url: URL, locale: Locale,
                        onSegment: @escaping @Sendable (TranscriptSegment) -> Void,
                        onProgress: @escaping @Sendable (MediaTranscriptionProgress) -> Void) async throws {
        guard SpeechTranscriber.isAvailable else { throw SpeechEngineError.unavailable }
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw SpeechEngineError.localeNotSupported(locale.identifier)
        }
        let transcriber = Self.makeTranscriber(locale: supported, volatile: false)
        if await AssetInventory.status(forModules: [transcriber]) != .installed {
            try await Self.ensureAssets(for: transcriber, locale: supported) { f, msg in
                onProgress(MediaTranscriptionProgress(fractionCompleted: 0, statusMessage: msg))
            }
        }

        // Obtain an audio file the analyzer can read.
        var tempWAV: URL?
        defer { if let tempWAV { try? FileManager.default.removeItem(at: tempWAV) } }
        let audioExts: Set<String> = ["wav", "m4a", "mp3", "aac", "caf", "aif", "aiff", "flac"]
        var file: AVAudioFile?
        if audioExts.contains(url.pathExtension.lowercased()) {
            file = try? AVAudioFile(forReading: url)
        }
        if file == nil {
            onProgress(MediaTranscriptionProgress(fractionCompleted: 0, statusMessage: "正在提取音频…"))
            let extracted = try await MediaAudioExtractor.extractToMono16kWAV(from: url) { p in
                onProgress(MediaTranscriptionProgress(fractionCompleted: p * 0.1, statusMessage: "正在提取音频…"))
            }
            tempWAV = extracted.wavURL
            file = try AVAudioFile(forReading: extracted.wavURL)
        }
        guard let audioFile = file else { throw SpeechEngineError.audioFormat("无法读取音频文件") }
        let sr = audioFile.processingFormat.sampleRate
        let total = sr > 0 ? Double(audioFile.length) / sr : 0

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let resultsTask = Task<Void, Error> {
            for try await result in transcriber.results {
                guard result.isFinal else { continue }
                let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                let start = CMTimeGetSeconds(result.range.start)
                let end = CMTimeGetSeconds(result.range.end)
                if !text.isEmpty {
                    onSegment(TranscriptSegment(startTime: start.isFinite ? start : 0,
                                                endTime: end.isFinite ? end : 0,
                                                text: text, isFinal: true, channel: .file,
                                                isSentToWriter: false))
                }
                if end.isFinite, total > 0 {
                    let frac = min(max(end / total, 0), 1)
                    onProgress(MediaTranscriptionProgress(fractionCompleted: frac,
                                                          processedSeconds: min(end, total),
                                                          totalSeconds: total,
                                                          statusMessage: "正在转写…"))
                }
            }
        }

        do {
            try await withTaskCancellationHandler {
                if let last = try await analyzer.analyzeSequence(from: audioFile) {
                    try await analyzer.finalizeAndFinish(through: last)
                } else {
                    await analyzer.cancelAndFinishNow()
                }
            } onCancel: {
                Task { await analyzer.cancelAndFinishNow() }
            }
        } catch {
            resultsTask.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        }
        try await resultsTask.value
        onProgress(MediaTranscriptionProgress(fractionCompleted: 1, processedSeconds: total,
                                              totalSeconds: total, statusMessage: "转写完成"))
    }
}

private final class BaseTime: @unchecked Sendable {
    private let lock = NSLock()
    private var v: Double?
    func setIfNeeded(_ t: Double) {
        lock.lock(); if v == nil { v = t.isFinite ? t : 0 }; lock.unlock()
    }
    var value: Double { lock.lock(); defer { lock.unlock() }; return v ?? 0 }
}
