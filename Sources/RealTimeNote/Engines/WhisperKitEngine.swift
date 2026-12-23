import Foundation
import WhisperKit

// MARK: - Errors

enum WhisperEngineError: LocalizedError {
    case modelNotLoaded
    case loadFailed(String)

    var errorDescription: String? {
        switch self {
        case .modelNotLoaded: return "Whisper 模型尚未加载。"
        case .loadFailed(let s): return "Whisper 模型加载失败：\(s)"
        }
    }
}

// MARK: - Shared model holder

/// Sendable wrapper around a loaded WhisperKit instance.
final class WhisperKitBox: @unchecked Sendable {
    let kit: WhisperKit
    let variant: String
    init(kit: WhisperKit, variant: String) {
        self.kit = kit
        self.variant = variant
    }
}

/// Process-wide holder so that every `WhisperKitEngine` instance shares one loaded model.
actor WhisperModelStore {
    static let shared = WhisperModelStore()

    private var box: WhisperKitBox?
    private var loading: Task<WhisperKitBox, Error>?
    private var loadingVariant: String?

    func loadedVariant() -> String? { box?.variant }

    func ensureLoaded(variant: String,
                      onProgress: @escaping @Sendable (Double, String) -> Void) async throws -> WhisperKitBox {
        if let box, box.variant == variant {
            onProgress(1.0, "Whisper 模型已加载")
            return box
        }
        if let loading, loadingVariant == variant {
            return try await loading.value
        }
        if let loading {
            // A different variant is loading; wait for it, then replace.
            _ = try? await loading.value
            if let box, box.variant == variant { return box }
        }
        let old = box
        let task = Task<WhisperKitBox, Error> {
            try await WhisperModelStore.load(variant: variant, onProgress: onProgress)
        }
        loading = task
        loadingVariant = variant
        do {
            let newBox = try await task.value
            box = newBox
            loading = nil
            loadingVariant = nil
            if let old, old !== newBox { await old.kit.unloadModels() }
            return newBox
        } catch {
            loading = nil
            loadingVariant = nil
            throw error
        }
    }

    private static func load(variant: String,
                             onProgress: @escaping @Sendable (Double, String) -> Void) async throws -> WhisperKitBox {
        let folder: URL
        if let existing = WhisperKitEngine.modelFolderIfComplete(variant) {
            folder = existing
            onProgress(0.8, "模型文件已就绪")
        } else {
            onProgress(0, "正在下载 Whisper 模型…")
            do {
                folder = try await WhisperKit.download(variant: variant) { progress in
                    let f = progress.fractionCompleted
                    onProgress(min(max(f, 0), 1) * 0.8, "正在下载 Whisper 模型… \(Int(f * 100))%")
                }
            } catch {
                throw WhisperEngineError.loadFailed("下载失败：\(error.localizedDescription)")
            }
        }
        onProgress(0.82, "正在加载并优化模型（首次可能需要数分钟）…")
        do {
            let config = WhisperKitConfig(model: variant,
                                          modelFolder: folder.path,
                                          verbose: false,
                                          logLevel: .none,
                                          prewarm: true,
                                          load: true,
                                          download: false)
            let kit = try await WhisperKit(config)
            onProgress(1.0, "Whisper 模型已加载")
            return WhisperKitBox(kit: kit, variant: variant)
        } catch {
            throw WhisperEngineError.loadFailed(error.localizedDescription)
        }
    }
}

/// Serialises all Whisper inferences process-wide (one shared model instance is not re-entrant).
actor WhisperInferenceGate {
    static let shared = WhisperInferenceGate()
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !locked { locked = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func tryAcquire() -> Bool {
        if locked { return false }
        locked = true
        return true
    }

    func release() {
        if waiters.isEmpty {
            locked = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

// MARK: - Streaming helpers

private final class WKSession: @unchecked Sendable {
    private let lock = NSLock()
    private var stopRequested = false
    private var pump: Task<Void, Never>?

    func attach(_ t: Task<Void, Never>) {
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

    private func currentPump() -> Task<Void, Never>? {
        lock.lock(); defer { lock.unlock() }
        return pump
    }

    func waitForPump() async {
        await currentPump()?.value
    }
}

/// Tracks which utterance is currently "live" so that late interim results never overwrite a final.
private final class UtteranceTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var activeID: UUID?
    private var lastInterimText: String?
    private var interimInFlight = false

    func begin(_ id: UUID) {
        lock.lock(); activeID = id; lastInterimText = nil; lock.unlock()
    }

    /// Ends the live utterance and returns the last interim text that was emitted for it.
    func end() -> String? {
        lock.lock(); defer { lock.unlock() }
        activeID = nil
        let t = lastInterimText
        lastInterimText = nil
        return t
    }

    func emitInterim(id: UUID, text: String, emit: () -> Void) {
        lock.lock(); defer { lock.unlock() }
        guard activeID == id else { return }
        lastInterimText = text
        emit()
    }

    func setInFlight(_ v: Bool) { lock.lock(); interimInFlight = v; lock.unlock() }
    var inFlight: Bool { lock.lock(); defer { lock.unlock() }; return interimInFlight }
}

private struct FinalJob: Sendable {
    var id: UUID
    var samples: [Float]
    var start: Double
    var lastInterim: String?
}

struct WhisperInference: Sendable {
    struct Seg: Sendable {
        var start: Double
        var end: Double
        var text: String
        var noSpeechProb: Float
        var avgLogprob: Float
    }
    var text: String
    var language: String
    var segments: [Seg]
}

// MARK: - Engine

final class WhisperKitEngine: TranscriptionEngine, @unchecked Sendable {
    let kind: ASREngineKind = .whisperKit

    /// Set to true by the app when the user chose “自动 / 中英混说”: Whisper then detects language itself.
    nonisolated(unsafe) static var autoDetectLanguage: Bool = false

    /// Recommended default model (full-precision large-v3 turbo, ~1.6 GB).
    static let defaultModel: String = "openai_whisper-large-v3-v20240930_turbo"

    /// Model that `checkReadiness` and auto-loading use when none is passed to `prepare`.
    nonisolated(unsafe) static var preferredModel: String = WhisperKitEngine.defaultModel

    static let catalog: [WhisperModelInfo] = [
        WhisperModelInfo(id: "openai_whisper-large-v3-v20240930_turbo",
                         displayName: "Large V3 Turbo（推荐）", sizeHint: "约 1.6 GB", isDownloaded: false),
        WhisperModelInfo(id: "openai_whisper-small",
                         displayName: "Small（均衡）", sizeHint: "约 480 MB", isDownloaded: false),
        WhisperModelInfo(id: "openai_whisper-base",
                         displayName: "Base（轻量）", sizeHint: "约 140 MB", isDownloaded: false)
    ]

    init() {}

    // MARK: Model paths

    /// Accepts legacy / friendly ids and maps them to real folder names in the argmaxinc/whisperkit-coreml repo.
    static func resolveVariant(_ id: String) -> String {
        switch id {
        case "openai_whisper-large-v3-turbo", "large-v3-turbo", "large-v3_turbo":
            return "openai_whisper-large-v3-v20240930_turbo"
        default:
            return id
        }
    }

    private static func modelFolderURL(_ id: String) -> URL? {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        return docs.appendingPathComponent("huggingface/models/argmaxinc/whisperkit-coreml/\(resolveVariant(id))",
                                           isDirectory: true)
    }

    static func modelFolderIfComplete(_ id: String) -> URL? {
        guard let folder = modelFolderURL(id) else { return nil }
        let fm = FileManager.default
        for name in ["MelSpectrogram", "AudioEncoder", "TextDecoder"] {
            let compiled = folder.appendingPathComponent("\(name).mlmodelc").path
            let package = folder.appendingPathComponent("\(name).mlpackage").path
            if !fm.fileExists(atPath: compiled) && !fm.fileExists(atPath: package) { return nil }
        }
        return folder
    }

    /// Best-effort check of the on-disk HF hub download location.
    static func isModelDownloaded(_ id: String) -> Bool {
        modelFolderIfComplete(id) != nil
    }

    // MARK: Readiness / prepare

    func checkReadiness(locale: Locale) async -> (ready: Bool, detail: String) {
        let variant = Self.resolveVariant(Self.preferredModel)
        if await WhisperModelStore.shared.loadedVariant() == variant {
            return (true, "Whisper 模型已加载（\(variant)）。")
        }
        if Self.isModelDownloaded(variant) {
            return (true, "Whisper 模型已下载，首次使用时将自动加载（\(variant)）。")
        }
        return (false, "尚未下载 Whisper 模型（\(variant)），请先点击“准备引擎”下载。")
    }

    func prepare(locale: Locale, modelVariant: String?,
                 onProgress: @escaping @Sendable (Double, String) -> Void) async throws {
        let variant = Self.resolveVariant(modelVariant ?? Self.preferredModel)
        Self.preferredModel = variant
        _ = try await WhisperModelStore.shared.ensureLoaded(variant: variant, onProgress: onProgress)
    }

    private func loadedBox() async throws -> WhisperKitBox {
        let variant = Self.resolveVariant(Self.preferredModel)
        return try await WhisperModelStore.shared.ensureLoaded(variant: variant) { _, _ in }
    }

    // MARK: Decoding helpers

    private static func languageSetting(locale: Locale) -> (language: String?, detect: Bool) {
        if autoDetectLanguage { return (nil, true) }
        let code = locale.language.languageCode?.identifier
        switch code {
        case "zh": return ("zh", false)
        case "en": return ("en", false)
        case .some(let c): return (c, false)
        case .none: return (nil, true)
        }
    }

    private static func makeOptions(locale: Locale, interim: Bool, timestamps: Bool) -> DecodingOptions {
        let (lang, detect) = languageSetting(locale: locale)
        return DecodingOptions(
            verbose: false,
            task: .transcribe,
            language: lang,
            temperature: 0.0,
            temperatureIncrementOnFallback: 0.2,
            temperatureFallbackCount: interim ? 1 : 3,
            sampleLength: 224,
            topK: 5,
            usePrefillPrompt: true,
            usePrefillCache: true,
            detectLanguage: detect,
            skipSpecialTokens: true,
            withoutTimestamps: !timestamps,
            wordTimestamps: false,
            suppressBlank: true,
            concurrentWorkerCount: 1,
            chunkingStrategy: nil
        )
    }

    private static func infer(box: WhisperKitBox, samples: [Float], options: DecodingOptions) async throws -> WhisperInference {
        let results: [TranscriptionResult] = try await box.kit.transcribe(audioArray: samples, decodeOptions: options)
        var segs: [WhisperInference.Seg] = []
        var lang = ""
        var texts: [String] = []
        for r in results {
            if lang.isEmpty { lang = r.language }
            texts.append(r.text)
            for s in r.segments {
                segs.append(.init(start: Double(s.start), end: Double(s.end), text: s.text,
                                  noSpeechProb: s.noSpeechProb, avgLogprob: s.avgLogprob))
            }
        }
        return WhisperInference(text: texts.joined(separator: " "), language: lang, segments: segs)
    }

    private static let specialTokenRegex = try! NSRegularExpression(pattern: "<\\|[^|>]*\\|>")
    private static let bracketRegex = try! NSRegularExpression(pattern: "[\\(\\[（【\\{][^\\)\\]）】\\}]*[\\)\\]）】\\}]")

    private static let hallucinationMarkers: [String] = [
        "字幕由", "字幕志愿者", "字幕組", "字幕组", "amara.org", "请不吝点赞", "請不吝點讚", "点赞订阅", "點贊訂閱",
        "感谢观看", "感謝觀看", "谢谢观看", "謝謝觀看", "thanks for watching", "thank you for watching",
        "subtitles by", "subscribe to my channel", "中文字幕", "明镜与点点栏目", "明鏡與點點欄目"
    ]
    private static let weakHallucinations: Set<String> = [
        "thank you", "thanks", "you", "bye", "okay", "ok", "thankyou", "谢谢", "謝謝", "谢谢大家", "謝謝大家", "再见", "再見"
    ]

    /// Cleans Whisper output; returns nil when it looks like a hallucination or is empty.
    /// - Parameter meanRMS: mean RMS of the audio the text came from (nil if unknown).
    static func cleanedText(_ raw: String, language: String, meanRMS: Float?) -> String? {
        var text = raw
        let full = NSRange(text.startIndex..., in: text)
        text = specialTokenRegex.stringByReplacingMatches(in: text, range: full, withTemplate: "")
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }

        // Bracket-only annotations such as "(音乐)" / "[BLANK_AUDIO]" / "♪".
        let bracketFull = NSRange(text.startIndex..., in: text)
        let withoutBrackets = bracketRegex.stringByReplacingMatches(in: text, range: bracketFull, withTemplate: "")
        let letters = withoutBrackets.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        if letters.isEmpty { return nil }

        let lower = text.lowercased()
        for m in hallucinationMarkers where lower.contains(m) { return nil }

        let normalized = lower.unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map { String($0) }.joined()
        if weakHallucinations.contains(normalized), (meanRMS ?? 0) < 0.02 { return nil }

        if language == "zh" || language.hasPrefix("zh") {
            if let s = text.applyingTransform(StringTransform("Hant-Hans"), reverse: false) { text = s }
        }
        return text
    }

    private static func rms(_ s: ArraySlice<Float>) -> Float {
        guard !s.isEmpty else { return 0 }
        var sum: Float = 0
        for v in s { sum += v * v }
        return (sum / Float(s.count)).squareRoot()
    }

    private static func rms(_ s: [Float]) -> Float { rms(s[...]) }

    // MARK: Streaming

    private let stateLock = NSLock()
    private var activeSessions: [WKSession] = []

    private func register(_ s: WKSession) { stateLock.lock(); activeSessions.append(s); stateLock.unlock() }
    private func unregister(_ s: WKSession) {
        stateLock.lock(); activeSessions.removeAll { $0 === s }; stateLock.unlock()
    }
    private func snapshotSessions() -> [WKSession] {
        stateLock.lock(); defer { stateLock.unlock() }
        return activeSessions
    }

    func startStreaming(locale: Locale, channel: AudioChannelTag,
                        audioStream: AsyncStream<AudioChunk>,
                        onSegment: @escaping @Sendable (TranscriptSegment) -> Void,
                        onLatencyMs: @escaping @Sendable (Double) -> Void) async throws {
        let box = try await loadedBox()
        let session = WKSession()
        register(session)
        defer { unregister(session) }

        let pump = Task<Void, Never> {
            await Self.runStreaming(box: box, locale: locale, channel: channel, audioStream: audioStream,
                                    onSegment: onSegment, onLatencyMs: onLatencyMs)
        }
        session.attach(pump)
        await withTaskCancellationHandler {
            await pump.value
        } onCancel: {
            session.requestStop()
        }
    }

    func stopStreaming() async {
        let sessions = snapshotSessions()
        for s in sessions { s.requestStop() }
        for s in sessions { await s.waitForPump() }
    }

    private static func runStreaming(box: WhisperKitBox, locale: Locale, channel: AudioChannelTag,
                                     audioStream: AsyncStream<AudioChunk>,
                                     onSegment: @escaping @Sendable (TranscriptSegment) -> Void,
                                     onLatencyMs: @escaping @Sendable (Double) -> Void) async {
        let sr = 16000.0
        let frameLen = 800                       // 50 ms
        let frameDur = Double(frameLen) / sr
        let prerollSamples = 4800                // 0.3 s
        let maxUtteranceSamples = Int(15 * sr)
        let tracker = UtteranceTracker()
        let gate = WhisperInferenceGate.shared

        // Sequential worker for final transcriptions.
        let (jobStream, jobCont) = AsyncStream<FinalJob>.makeStream(bufferingPolicy: .unbounded)
        let worker = Task<Void, Never> {
            for await job in jobStream {
                guard job.samples.count >= 2400 else { continue }
                let meanRMS = rms(job.samples)
                await gate.acquire()
                let t0 = CFAbsoluteTimeGetCurrent()
                let out = try? await infer(box: box, samples: job.samples,
                                           options: makeOptions(locale: locale, interim: false, timestamps: false))
                await gate.release()
                onLatencyMs((CFAbsoluteTimeGetCurrent() - t0) * 1000)
                var text: String?
                if let out {
                    text = cleanedText(out.text, language: out.language, meanRMS: meanRMS)
                }
                if text == nil, let last = job.lastInterim { text = last }
                guard let finalText = text else { continue }
                onSegment(TranscriptSegment(
                    id: job.id, startTime: job.start,
                    endTime: job.start + Double(job.samples.count) / sr,
                    text: finalText, isFinal: true, channel: channel, isSentToWriter: false))
            }
        }

        // Utterance state (touched only from this loop).
        var baseTime: Double?
        var processed = 0
        var pending: [Float] = []
        var preroll: [Float] = []
        var buf: [Float] = []
        var active = false
        var uttID = UUID()
        var uttStart = 0.0
        var speechSec = 0.0
        var silenceSec = 0.0
        var noiseFloor: Float = 0.004
        var lastInterimAt: CFAbsoluteTime = 0

        func timeNow(_ extra: Int) -> Double { (baseTime ?? 0) + Double(processed + extra) / sr }

        func enqueueFinal(samples: [Float], id: UUID, start: Double) {
            let last = tracker.end()
            jobCont.yield(FinalJob(id: id, samples: samples, start: start, lastInterim: last))
        }

        func launchInterim() {
            let snapshot = buf
            let id = uttID
            let start = uttStart
            tracker.setInFlight(true)
            lastInterimAt = CFAbsoluteTimeGetCurrent()
            Task.detached {
                defer { tracker.setInFlight(false) }
                guard await gate.tryAcquire() else { return }
                let t0 = CFAbsoluteTimeGetCurrent()
                let out = try? await infer(box: box, samples: snapshot,
                                           options: makeOptions(locale: locale, interim: true, timestamps: false))
                await gate.release()
                onLatencyMs((CFAbsoluteTimeGetCurrent() - t0) * 1000)
                guard let out,
                      let text = cleanedText(out.text, language: out.language, meanRMS: rms(snapshot)) else { return }
                tracker.emitInterim(id: id, text: text) {
                    onSegment(TranscriptSegment(
                        id: id, startTime: start,
                        endTime: start + Double(snapshot.count) / sr,
                        text: text, isFinal: false, channel: channel, isSentToWriter: false))
                }
            }
        }

        func handleFrame(_ frame: [Float]) {
            let level = rms(frame)
            let threshold = min(max(noiseFloor * 3, 0.008), 0.05)
            let voiced = level > threshold
            if !voiced { noiseFloor = min(max(noiseFloor * 0.98 + level * 0.02, 0.0005), 0.02) }
            processed += frame.count
            let nowT = timeNow(0)

            if !active {
                if voiced {
                    buf = preroll + frame
                    preroll.removeAll(keepingCapacity: true)
                    uttStart = nowT - Double(buf.count) / sr
                    speechSec = frameDur
                    silenceSec = 0
                    uttID = UUID()
                    tracker.begin(uttID)
                    active = true
                    lastInterimAt = CFAbsoluteTimeGetCurrent() - 1.0   // first interim after ~0.8 s
                } else {
                    preroll.append(contentsOf: frame)
                    if preroll.count > prerollSamples { preroll.removeFirst(preroll.count - prerollSamples) }
                }
                return
            }

            buf.append(contentsOf: frame)
            if voiced { speechSec += frameDur; silenceSec = 0 } else { silenceSec += frameDur }

            if silenceSec >= 0.6 {
                if speechSec >= 0.5 {
                    let trim = max(0, Int(silenceSec * sr) - prerollSamples)
                    let samples = trim > 0 && trim < buf.count ? Array(buf.dropLast(trim)) : buf
                    enqueueFinal(samples: samples, id: uttID, start: uttStart)
                } else {
                    _ = tracker.end()
                }
                active = false
                buf.removeAll(keepingCapacity: true)
                preroll.removeAll(keepingCapacity: true)
                speechSec = 0; silenceSec = 0
                return
            }

            if buf.count >= maxUtteranceSamples {
                enqueueFinal(samples: buf, id: uttID, start: uttStart)
                let tail = Array(buf.suffix(prerollSamples))
                buf = tail
                uttStart = nowT - Double(tail.count) / sr
                uttID = UUID()
                tracker.begin(uttID)
                speechSec = voiced ? 0.3 : 0
                silenceSec = voiced ? 0 : silenceSec
                lastInterimAt = CFAbsoluteTimeGetCurrent()
                return
            }

            if speechSec >= 0.6, !tracker.inFlight,
               CFAbsoluteTimeGetCurrent() - lastInterimAt >= 1.8 {
                launchInterim()
            }
        }

        for await chunk in audioStream {
            if Task.isCancelled { break }
            if baseTime == nil { baseTime = chunk.timestamp.isFinite ? chunk.timestamp : 0 }
            if chunk.samples.isEmpty { continue }
            pending.append(contentsOf: chunk.samples)
            var offset = 0
            while pending.count - offset >= frameLen {
                handleFrame(Array(pending[offset..<(offset + frameLen)]))
                offset += frameLen
            }
            if offset > 0 { pending.removeFirst(offset) }
        }

        // Flush whatever is left as a final segment.
        if active, speechSec >= 0.3 {
            if !pending.isEmpty { buf.append(contentsOf: pending) }
            enqueueFinal(samples: buf, id: uttID, start: uttStart)
        } else if active {
            _ = tracker.end()
        }
        jobCont.finish()
        await worker.value
    }

    // MARK: File transcription

    func transcribeFile(url: URL, locale: Locale,
                        onSegment: @escaping @Sendable (TranscriptSegment) -> Void,
                        onProgress: @escaping @Sendable (MediaTranscriptionProgress) -> Void) async throws {
        onProgress(MediaTranscriptionProgress(fractionCompleted: 0, statusMessage: "正在加载 Whisper 模型…"))
        let variant = Self.resolveVariant(Self.preferredModel)
        let box = try await WhisperModelStore.shared.ensureLoaded(variant: variant) { f, msg in
            onProgress(MediaTranscriptionProgress(fractionCompleted: 0, statusMessage: msg))
        }

        onProgress(MediaTranscriptionProgress(fractionCompleted: 0, statusMessage: "正在提取音频…"))
        let extracted = try await MediaAudioExtractor.extractToFloatArray16k(from: url) { p in
            onProgress(MediaTranscriptionProgress(fractionCompleted: p * 0.05, statusMessage: "正在提取音频…"))
        }
        let samples = extracted.samples
        let sr = 16000.0
        let total = extracted.duration > 0 ? extracted.duration : Double(samples.count) / sr
        let windowSamples = 30 * 16000
        let gate = WhisperInferenceGate.shared

        var index = 0
        while index < samples.count {
            try Task.checkCancellation()
            let end = min(index + windowSamples, samples.count)
            let window = Array(samples[index..<end])
            let offset = Double(index) / sr
            index = end

            if window.count >= 3200, Self.rms(window) > 0.0015 {
                await gate.acquire()
                let out: WhisperInference?
                do {
                    out = try await Self.infer(box: box, samples: window,
                                               options: Self.makeOptions(locale: locale, interim: false, timestamps: true))
                } catch {
                    await gate.release()
                    throw error
                }
                await gate.release()
                if let out {
                    let language = out.language
                    for seg in out.segments {
                        if seg.noSpeechProb > 0.6 && seg.avgLogprob < -1.0 { continue }
                        guard let text = Self.cleanedText(seg.text, language: language, meanRMS: nil) else { continue }
                        onSegment(TranscriptSegment(
                            startTime: offset + seg.start,
                            endTime: offset + max(seg.end, seg.start),
                            text: text, isFinal: true, channel: .file, isSentToWriter: false))
                    }
                }
            }
            let processedSec = min(Double(index) / sr, total)
            onProgress(MediaTranscriptionProgress(
                fractionCompleted: 0.05 + 0.95 * min(1, Double(index) / Double(max(samples.count, 1))),
                processedSeconds: processedSec, totalSeconds: total, statusMessage: "正在转写…"))
        }
        onProgress(MediaTranscriptionProgress(fractionCompleted: 1, processedSeconds: total,
                                              totalSeconds: total, statusMessage: "转写完成"))
    }
}
