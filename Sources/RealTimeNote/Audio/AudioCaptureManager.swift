import Foundation
import AVFoundation
import ScreenCaptureKit
import CoreMedia
import CoreGraphics
import Accelerate

// MARK: - Errors

enum AudioCaptureError: LocalizedError {
    case microphoneDenied
    case noInputDevice
    case screenRecordingDenied
    case noDisplay
    case engineFailed(String)
    case systemAudioFailed(String)
    case recordingFailed(String)

    var errorDescription: String? {
        switch self {
        case .microphoneDenied:
            return "未获得麦克风权限。请前往 系统设置 > 隐私与安全性 > 麦克风，允许本应用访问麦克风后重试。"
        case .noInputDevice:
            return "未检测到可用的麦克风输入设备。"
        case .screenRecordingDenied:
            return "未获得「屏幕与系统音频录制」权限，无法捕获系统音频。请前往 系统设置 > 隐私与安全性 > 屏幕与系统音频录制，勾选本应用后重新启动应用再试。"
        case .noDisplay:
            return "未找到可用的显示器，无法启动系统音频捕获。"
        case .engineFailed(let s):
            return "麦克风音频引擎启动失败：\(s)"
        case .recordingFailed(let s):
            return "无法创建录音文件：\(s)"
        case .systemAudioFailed(let s):
            return "系统音频捕获启动失败：\(s)。请确认已在 系统设置 > 隐私与安全性 > 屏幕与系统音频录制 中允许本应用。"
        }
    }
}

// MARK: - PCM normalizer (any PCM -> 16 kHz mono Float32)

/// Converts arbitrary PCM buffers into 16 kHz mono Float32 sample arrays. Not thread-safe;
/// use one instance per audio source/thread.
final class PCMNormalizer16k {
    static let targetFormat: AVAudioFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!

    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?

    func convert(_ buffer: AVAudioPCMBuffer) -> [Float] {
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return [] }
        let fmt = buffer.format
        let target = Self.targetFormat

        // Fast path: already 16k mono float32.
        if fmt.commonFormat == .pcmFormatFloat32, fmt.sampleRate == 16000, fmt.channelCount == 1,
           let ch = buffer.floatChannelData {
            return Array(UnsafeBufferPointer(start: ch[0], count: frames))
        }

        if converter == nil || inputFormat == nil || !(inputFormat!.isEqual(fmt)) {
            converter = AVAudioConverter(from: fmt, to: target)
            inputFormat = fmt
        }
        guard let converter else { return [] }

        let ratio = target.sampleRate / max(fmt.sampleRate, 1)
        let capacity = AVAudioFrameCount((Double(frames) * ratio).rounded(.up)) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return [] }

        var supplied = false
        var convError: NSError?
        let status = converter.convert(to: out, error: &convError) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return buffer
        }
        if status == .error || convError != nil { return [] }
        let n = Int(out.frameLength)
        guard n > 0, let ch = out.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: ch[0], count: n))
    }
}

// MARK: - Per-channel pipeline

/// Normalizes buffers of one channel, stamps timestamps, yields chunks and throttled levels.
private final class ChannelPipe: @unchecked Sendable {
    let tag: AudioChannelTag
    private let continuation: AsyncStream<AudioChunk>.Continuation
    private let startUptime: TimeInterval
    private let levelHandler: @Sendable () -> (@Sendable (AudioChannelTag, Float) -> Void)?
    private let recorder: RecordingMixer?
    private let normalizer = PCMNormalizer16k()
    private let lock = NSLock()
    private var emitted: Int = 0
    private var baseOffset: Double?
    private var lastLevelUptime: TimeInterval = 0

    init(tag: AudioChannelTag,
         continuation: AsyncStream<AudioChunk>.Continuation,
         startUptime: TimeInterval,
         recorder: RecordingMixer? = nil,
         levelHandler: @escaping @Sendable () -> (@Sendable (AudioChannelTag, Float) -> Void)?) {
        self.recorder = recorder
        self.tag = tag
        self.continuation = continuation
        self.startUptime = startUptime
        self.levelHandler = levelHandler
    }

    func process(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        let samples = normalizer.convert(buffer)
        guard !samples.isEmpty else { return }

        if baseOffset == nil {
            let dur = Double(samples.count) / 16000
            baseOffset = max(0, now - startUptime - dur)
        }
        let ts = (baseOffset ?? 0) + Double(emitted) / 16000
        emitted += samples.count
        continuation.yield(AudioChunk(samples: samples, sampleRate: 16000, channel: tag, timestamp: ts))
        recorder?.push(tag, samples: samples)

        if now - lastLevelUptime >= 1.0 / 15.0 {
            lastLevelUptime = now
            var rms: Float = 0
            samples.withUnsafeBufferPointer { p in
                vDSP_rmsqv(p.baseAddress!, 1, &rms, vDSP_Length(p.count))
            }
            let level = min(max(rms * 8, 0), 1)
            levelHandler()?(tag, level)
        }
    }
}

private final class CaptureSession: @unchecked Sendable {
    let continuation: AsyncStream<AudioChunk>.Continuation
    let startUptime: TimeInterval
    var micPipe: ChannelPipe?
    var systemPipe: ChannelPipe?
    var recorder: RecordingMixer?
    init(continuation: AsyncStream<AudioChunk>.Continuation, startUptime: TimeInterval) {
        self.continuation = continuation
        self.startUptime = startUptime
    }
}

// MARK: - AudioCaptureManager

final class AudioCaptureManager: NSObject, @unchecked Sendable {

    /// Called from any thread with normalized RMS level 0...1 per channel (throttled to ~15 Hz).
    var onLevel: (@Sendable (AudioChannelTag, Float) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onLevel }
        set { stateLock.lock(); _onLevel = newValue; stateLock.unlock() }
    }

    private let stateLock = NSLock()
    private var _onLevel: (@Sendable (AudioChannelTag, Float) -> Void)?
    private var session: CaptureSession?
    private var engine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?
    private var stream: SCStream?
    private var lastRecordedDuration: TimeInterval = 0
    private let sampleQueue = DispatchQueue(label: "realTimeNote.systemAudio.samples", qos: .userInitiated)

    override init() {
        super.init()
    }

    deinit {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
    }

    /// Total duration (seconds) of the recording file written by the current/last `start(recordingFileURL:)`,
    /// including any pre-existing audio that was appended to. 0 if no recording was requested.
    var recordedDuration: TimeInterval {
        stateLock.lock(); defer { stateLock.unlock() }
        return session?.recorder?.recorder.duration ?? lastRecordedDuration
    }

    // MARK: Permissions

    static func microphonePermissionGranted() -> Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    static func requestMicrophonePermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .denied, .restricted: return false
        default:
            return await withCheckedContinuation { cont in
                AVCaptureDevice.requestAccess(for: .audio) { granted in cont.resume(returning: granted) }
            }
        }
    }

    static func hasScreenRecordingPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    static func requestScreenRecordingPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    // MARK: Start / stop

    func start(mode: AudioSourceMode, recordingFileURL: URL? = nil) async throws -> AsyncStream<AudioChunk> {
        await stop()
        stateLock.withLock { lastRecordedDuration = 0 }

        // Pre-flight permission checks before creating anything.
        let needsMic = (mode == .microphone || mode == .mixed)
        let needsSystem = (mode == .systemAudio || mode == .mixed)
        if needsMic {
            let granted = await Self.requestMicrophonePermission()
            if !granted { throw AudioCaptureError.microphoneDenied }
        }
        if needsSystem && !Self.hasScreenRecordingPermission() {
            throw AudioCaptureError.screenRecordingDenied
        }

        var mixer: RecordingMixer?
        if let recordingFileURL {
            var channels = Set<AudioChannelTag>()
            if needsMic { channels.insert(.microphone) }
            if needsSystem { channels.insert(.systemAudio) }
            do {
                let rec = try await Task.detached(priority: .userInitiated) {
                    try WAVRecorder(url: recordingFileURL, appending: true)
                }.value
                mixer = RecordingMixer(recorder: rec, channels: channels)
            } catch {
                throw AudioCaptureError.recordingFailed(error.localizedDescription)
            }
        }

        var cont: AsyncStream<AudioChunk>.Continuation!
        let audioStream = AsyncStream<AudioChunk>(bufferingPolicy: .unbounded) { cont = $0 }
        let newSession = CaptureSession(continuation: cont, startUptime: ProcessInfo.processInfo.systemUptime)
        newSession.recorder = mixer
        let levelHandler: @Sendable () -> (@Sendable (AudioChannelTag, Float) -> Void)? = { [weak self] in
            self?.onLevel
        }
        if needsMic {
            newSession.micPipe = ChannelPipe(tag: .microphone, continuation: cont,
                                             startUptime: newSession.startUptime,
                                             recorder: mixer, levelHandler: levelHandler)
        }
        if needsSystem {
            newSession.systemPipe = ChannelPipe(tag: .systemAudio, continuation: cont,
                                                startUptime: newSession.startUptime,
                                                recorder: mixer, levelHandler: levelHandler)
        }
        stateLock.withLock { session = newSession }

        do {
            if needsMic { try startMicrophone(session: newSession) }
            if needsSystem { try await startSystemAudio(session: newSession) }
        } catch {
            await stop()
            throw error
        }
        return audioStream
    }

    func stop() async {
        let (oldSession, oldEngine, oldStream, observer) = stateLock.withLock {
            () -> (CaptureSession?, AVAudioEngine?, SCStream?, NSObjectProtocol?) in
            let r = (session, engine, stream, configObserver)
            session = nil
            engine = nil
            stream = nil
            configObserver = nil
            return r
        }

        if let observer { NotificationCenter.default.removeObserver(observer) }
        if let oldEngine {
            oldEngine.inputNode.removeTap(onBus: 0)
            oldEngine.stop()
        }
        if let oldStream {
            try? await oldStream.stopCapture()
        }
        oldSession?.continuation.finish()
        if let mixer = oldSession?.recorder {
            let total = await Task.detached { mixer.finish() }.value
            stateLock.withLock { lastRecordedDuration = total }
        }
    }

    // MARK: Microphone

    private func startMicrophone(session: CaptureSession) throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw AudioCaptureError.noInputDevice
        }
        installMicTap(engine: engine, session: session)
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw AudioCaptureError.engineFailed(error.localizedDescription)
        }

        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            self?.handleEngineConfigurationChange()
        }
        stateLock.lock()
        self.engine = engine
        self.configObserver = observer
        stateLock.unlock()
    }

    private func installMicTap(engine: AVAudioEngine, session: CaptureSession) {
        guard let pipe = session.micPipe else { return }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
            pipe.process(buffer)
        }
    }

    /// Input device changed (e.g. AirPods connected): reinstall tap with the new native format and restart.
    private func handleEngineConfigurationChange() {
        stateLock.lock()
        let engine = self.engine
        let session = self.session
        stateLock.unlock()
        guard let engine, let session else { return }
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { return }
        installMicTap(engine: engine, session: session)
        if !engine.isRunning {
            engine.prepare()
            try? engine.start()
        }
    }

    // MARK: System audio (ScreenCaptureKit)

    private func startSystemAudio(session: CaptureSession) async throws {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            throw AudioCaptureError.systemAudioFailed(error.localizedDescription)
        }
        guard let display = content.displays.first else { throw AudioCaptureError.noDisplay }

        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 16000
        config.channelCount = 1
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.showsCursor = false

        let scStream = SCStream(filter: filter, configuration: config, delegate: self)
        do {
            try scStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: sampleQueue)
            try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
            try await scStream.startCapture()
        } catch {
            throw AudioCaptureError.systemAudioFailed(error.localizedDescription)
        }
        stateLock.withLock { self.stream = scStream }
    }

    fileprivate func currentSystemPipe() -> ChannelPipe? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return session?.systemPipe
    }

    private static func pcmBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard sampleBuffer.isValid,
              CMSampleBufferGetNumSamples(sampleBuffer) > 0,
              let desc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(desc) else { return nil }
        var asbd = asbdPtr.pointee
        guard let format = AVAudioFormat(streamDescription: &asbd) else { return nil }
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        pcm.frameLength = frames
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer, at: 0, frameCount: Int32(frames), into: pcm.mutableAudioBufferList)
        guard status == noErr else { return nil }
        return pcm
    }
}

// MARK: - SCStreamOutput / SCStreamDelegate

extension AudioCaptureManager: SCStreamOutput, SCStreamDelegate {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return } // ignore screen frames
        guard let pipe = currentSystemPipe(),
              let pcm = Self.pcmBuffer(from: sampleBuffer) else { return }
        pipe.process(pcm)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        // The stream died on its own (permission revoked, display removed...). If no microphone
        // is running, end the audio stream so consumers can finish gracefully.
        stateLock.lock()
        let micRunning = engine != nil
        let sess = session
        if self.stream === stream { self.stream = nil }
        stateLock.unlock()
        if !micRunning { sess?.continuation.finish() }
    }
}
