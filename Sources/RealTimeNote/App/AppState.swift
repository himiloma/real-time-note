import AppKit
import AVFoundation
import Foundation
import Observation
import UniformTypeIdentifiers

/// Hops to the main actor preserving FIFO order of calls made from arbitrary threads/queues.
/// (Plain `Task { @MainActor in }` hops give no ordering guarantee, which matters for
/// volatile -> final transcript updates.)
func hopToMain(_ block: @escaping @MainActor @Sendable () -> Void) {
    DispatchQueue.main.async {
        MainActor.assumeIsolated { block() }
    }
}

/// Collects segments emitted during background file transcription without hopping to MainActor per token.
private actor BackfillSegmentCollector {
    private var ordered: [TranscriptSegment] = []

    func upsert(_ incoming: TranscriptSegment) {
        let isEmpty = incoming.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if let idx = ordered.firstIndex(where: { $0.id == incoming.id }) {
            if isEmpty && !incoming.isFinal {
                ordered.remove(at: idx)
                return
            }
            var existing = ordered[idx]
            existing.text = incoming.text
            existing.startTime = incoming.startTime
            existing.endTime = incoming.endTime
            existing.isFinal = existing.isFinal || incoming.isFinal
            ordered[idx] = existing
        } else {
            if isEmpty { return }
            var pos = ordered.count
            while pos > 0, ordered[pos - 1].startTime > incoming.startTime { pos -= 1 }
            ordered.insert(incoming, at: pos)
        }
    }

    func finalizedSegments() -> [TranscriptSegment] {
        var segs = ordered
        segs.removeAll { $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        for i in segs.indices { segs[i].isFinal = true }
        return segs
    }
}

/// Collects partial batch warnings safely across concurrency boundaries.
private actor BatchWarningCollector {
    private var warnings: [String] = []
    func append(_ message: String) { warnings.append(message) }
    func all() -> [String] { warnings }
}

private enum BackfillPipelineError: LocalizedError {
    case writerNotReady
    case allBatchesFailed(String)

    var errorDescription: String? {
        switch self {
        case .writerNotReady:
            return "AI 整理模型尚未就绪，请在「设置 → AI 模型」配置后点击重试。"
        case .allBatchesFailed(let detail):
            return detail.isEmpty ? "分段整理全部失败，请检查模型配置后重试。" : detail
        }
    }
}

enum ReadingViewMode: String, CaseIterable, Identifiable, Sendable {
    case readable = "整理笔记"
    case raw = "逐字原稿"
    var id: String { rawValue }
}

/// Central orchestrator: audio capture -> ASR engines -> transcript -> writer pipeline -> draft.
@MainActor
@Observable
final class AppState {
    static let defaultSessionTitle = "未命名笔记"

    // MARK: - Observable state

    var session: NoteSession {
        didSet { if !suppressSessionObserver { scheduleAutosave() } }
    }
    var history: [NoteSession] = []

    var isRecording = false
    var recordingStartDate: Date?
    var isImportingFile = false
    var importProgress: MediaTranscriptionProgress?
    var audioLevelMic: Float = 0
    var audioLevelSystem: Float = 0
    var lastLatencyMs: Double?
    var isGeneratingDraft = false
    var writerStatusMessage = ""
    /// Live text of the block currently being organized (layer 2).
    var streamingBlockPreview: String?

    // MARK: - UI layout preferences (#12)

    var showDraftPane = true { didSet { persistPrefs() } }
    var readingViewMode: ReadingViewMode = .readable
    var highlightedRawSegmentID: UUID? = nil
    /// Selected tab of the Settings window ("general" | "models" | "reading" | "templates").
    var settingsTab = "general"

    var exportIncludeReadable = true { didSet { persistPrefs() } }
    var exportIncludeTranscript = false { didSet { persistPrefs() } }
    let playback = AudioPlaybackManager()

    // MARK: - Backfill / continuation state (#11)

    var isBackfilling = false
    var newlyBackfilledBlockCount = 0

    // MARK: - Engine & writer configuration

    var selectedSourceMode: AudioSourceMode = .microphone { didSet { persistPrefs() } }
    var selectedEngineKind: ASREngineKind = .speechAnalyzer {
        didSet { persistPrefs(); refreshEngineReadiness() }
    }
    var selectedLanguage: ASRLanguageOption = .chinese {
        didSet { persistPrefs(); syncWhisperSettings(); refreshEngineReadiness() }
    }
    var selectedWhisperModel: String = WhisperKitEngine.defaultModel {
        didSet { persistPrefs(); syncWhisperSettings(); refreshEngineReadiness() }
    }
    /// Layer-3 output type. Switching swaps the displayed draft to that mode's cached output.
    var selectedWritingMode: WritingMode = .meetingMinutes {
        didSet {
            persistPrefs()
            guard oldValue != selectedWritingMode, !suppressModeSwap else { return }
            if !session.draftMarkdown.isEmpty || session.outputsByMode[oldValue.rawValue] != nil {
                session.outputsByMode[oldValue.rawValue] = session.draftMarkdown
            }
            session.writingMode = selectedWritingMode
            session.draftMarkdown = session.outputsByMode[selectedWritingMode.rawValue] ?? ""
        }
    }
    var selectedTriggerMode: WritingTriggerMode = .hybrid { didSet { persistPrefs() } }
    /// Real-time organizing & backfill summarization model (slot 1).
    var chunkSummarySlot = DraftingSlotConfig.defaultChunkSummarySlot { didSet { persistSlots() } }
    /// Deep drafting & minutes consolidation model (slot 2).
    var finalDraftSlot = DraftingSlotConfig.defaultFinalDraftSlot { didSet { persistSlots() } }
    var localRuntimeStatus = LocalRuntimeStatus()
    var chunkingConfig = ChunkingConfig() { didSet { persistPrefs() } }
    var templates: [WritingTemplate] { didSet { persistTemplates() } }
    var autoGenerateAfterImport = false { didSet { persistPrefs() } }

    var agyStatus = AgyStatus()
    /// True once the first `agy` status probe finished.
    var agyChecked = false
    var engineReadyStatus: (ready: Bool, detail: String) = (false, "正在检查语音引擎…")
    var isPreparingEngine = false
    var engineProgress: Double = 0
    var engineProgressText = ""
    /// Bumped whenever a model download/prepare finishes so settings views can refresh badges.
    var modelRevision = 0

    var errorBanner: String? {
        didSet {
            if errorBanner == nil { lastFailedRetryAction = nil }
        }
    }
    var lastFailedRetryAction: (@MainActor () -> Void)? = nil

    // MARK: - Private

    @ObservationIgnored private var suppressSessionObserver = false
    @ObservationIgnored private var suppressModeSwap = false
    @ObservationIgnored private let store: SessionStore
    @ObservationIgnored private let bridge: AntigravityBridge
    @ObservationIgnored private let providerFactory: DraftingProviderFactory
    @ObservationIgnored private let pipeline: WritingPipeline
    @ObservationIgnored private var autosaveTask: Task<Void, Never>?

    @ObservationIgnored private var capture: AudioCaptureManager?
    @ObservationIgnored private var routerTask: Task<Void, Never>?
    @ObservationIgnored private var engineTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var activeEngines: [any TranscriptionEngine] = []
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    @ObservationIgnored private var recordingSessionID: UUID?
    @ObservationIgnored private var liveTrackID: UUID?
    @ObservationIgnored private var recordingTimeOffset: TimeInterval = 0
    @ObservationIgnored private var lastSegmentActivity: Date?

    @ObservationIgnored private var writerTask: Task<Void, Never>?
    @ObservationIgnored private var userCancelledWriter = false
    @ObservationIgnored private var pendingManualFlush = false
    @ObservationIgnored private var blocksSinceLastMinutesConsolidation = 0
    @ObservationIgnored private var autoFlushBlockedUntil = Date.distantPast
    @ObservationIgnored private var importTask: Task<Void, Never>?
    @ObservationIgnored private var backfillTask: Task<Void, Never>?
    @ObservationIgnored private var highlightClearTask: Task<Void, Never>?

    private enum Key {
        static let source = "pref.sourceMode"
        static let engine = "pref.engineKind"
        static let language = "pref.language"
        static let whisperModel = "pref.whisperModel"
        static let writingMode = "pref.writingMode"
        static let trigger = "pref.triggerMode"
        static let agyModel = "pref.agyModel"   // legacy, migrated into slot 2
        static let chunkSlot = "pref.chunkSummarySlot"
        static let finalSlot = "pref.finalDraftSlot"
        static let chunking = "pref.chunkingConfig"
        static let templates = "pref.templates"
        static let autoGenerate = "pref.autoGenerateAfterImport"
        static let showDraftPane = "pref.showDraftPane"
        static let exportReadable = "pref.exportIncludeReadable"
        static let exportTranscript = "pref.exportIncludeTranscript"
    }

    // MARK: - Init

    init() {
        let d = UserDefaults.standard
        let source = d.string(forKey: Key.source).flatMap(AudioSourceMode.init(rawValue:)) ?? .microphone
        let engine = d.string(forKey: Key.engine).flatMap(ASREngineKind.init(rawValue:)) ?? .speechAnalyzer
        let language = d.string(forKey: Key.language).flatMap(ASRLanguageOption.init(rawValue:)) ?? .chinese
        let whisper = d.string(forKey: Key.whisperModel) ?? WhisperKitEngine.defaultModel
        let writing = d.string(forKey: Key.writingMode).flatMap(WritingMode.init(rawValue:)) ?? .meetingMinutes
        let trigger = d.string(forKey: Key.trigger).flatMap(WritingTriggerMode.init(rawValue:)) ?? .hybrid
        let agyModel = d.string(forKey: Key.agyModel)
        var chunking = ChunkingConfig()
        if let data = d.data(forKey: Key.chunking),
           let decoded = try? JSONDecoder().decode(ChunkingConfig.self, from: data) {
            chunking = decoded
        }

        // Templates: persisted user edits merged with the built-ins (matched by mode).
        var loaded: [WritingTemplate] = []
        if let data = d.data(forKey: Key.templates),
           let decoded = try? JSONDecoder().decode([WritingTemplate].self, from: data) {
            loaded = decoded
        }
        for builtIn in WritingPipeline.builtInTemplates
        where !loaded.contains(where: { $0.isBuiltIn && $0.mode == builtIn.mode }) {
            loaded.append(builtIn)
        }

        let agyBridge = AntigravityBridge()
        self.store = SessionStore()
        self.bridge = agyBridge
        let factory = DraftingProviderFactory(agyService: agyBridge)
        self.providerFactory = factory
        self.pipeline = WritingPipeline(factory: factory)
        self.templates = loaded
        self.session = NoteSession(title: Self.defaultSessionTitle, writingMode: writing, engineKind: engine)

        self.selectedSourceMode = source
        self.selectedEngineKind = engine
        self.selectedLanguage = language
        self.selectedWhisperModel = whisper
        self.selectedWritingMode = writing
        self.selectedTriggerMode = trigger
        let decoder = JSONDecoder()
        if let data = d.data(forKey: Key.chunkSlot), let slot = try? decoder.decode(DraftingSlotConfig.self, from: data) {
            self.chunkSummarySlot = slot
        }
        if let data = d.data(forKey: Key.finalSlot), let slot = try? decoder.decode(DraftingSlotConfig.self, from: data) {
            self.finalDraftSlot = slot
        } else if let legacy = agyModel, !legacy.isEmpty {
            var slot = DraftingSlotConfig.defaultFinalDraftSlot
            slot.agyModel = legacy
            self.finalDraftSlot = slot
        }
        d.removeObject(forKey: Key.agyModel)
        self.chunkingConfig = chunking
        self.autoGenerateAfterImport = d.bool(forKey: Key.autoGenerate)
        self.showDraftPane = d.object(forKey: Key.showDraftPane) as? Bool ?? true
        self.exportIncludeReadable = d.object(forKey: Key.exportReadable) as? Bool ?? true
        self.exportIncludeTranscript = d.bool(forKey: Key.exportTranscript)

        syncWhisperSettings()
        persistSlots()
        history = store.listSessions()

        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.saveNow()
                self?.shutdownLocalServers()
            }
        }

        refreshAgyStatus()
        refreshEngineReadiness()
        refreshLocalRuntimeStatus()
    }

    // MARK: - Preferences

    private func persistPrefs() {
        let d = UserDefaults.standard
        d.set(selectedSourceMode.rawValue, forKey: Key.source)
        d.set(selectedEngineKind.rawValue, forKey: Key.engine)
        d.set(selectedLanguage.rawValue, forKey: Key.language)
        d.set(selectedWhisperModel, forKey: Key.whisperModel)
        d.set(selectedWritingMode.rawValue, forKey: Key.writingMode)
        d.set(selectedTriggerMode.rawValue, forKey: Key.trigger)
        d.set(autoGenerateAfterImport, forKey: Key.autoGenerate)
        d.set(showDraftPane, forKey: Key.showDraftPane)
        d.set(exportIncludeReadable, forKey: Key.exportReadable)
        d.set(exportIncludeTranscript, forKey: Key.exportTranscript)
        if let data = try? JSONEncoder().encode(chunkingConfig) {
            d.set(data, forKey: Key.chunking)
        }
    }

    private func persistSlots() {
        let d = UserDefaults.standard
        let encoder = JSONEncoder()
        if let data = try? encoder.encode(chunkSummarySlot) { d.set(data, forKey: Key.chunkSlot) }
        if let data = try? encoder.encode(finalDraftSlot) { d.set(data, forKey: Key.finalSlot) }
    }

    private func persistTemplates() {
        if let data = try? JSONEncoder().encode(templates) {
            UserDefaults.standard.set(data, forKey: Key.templates)
        }
    }

    private func syncWhisperSettings() {
        WhisperKitEngine.preferredModel = selectedWhisperModel
        WhisperKitEngine.autoDetectLanguage = (selectedLanguage == .auto)
    }

    /// Restores a built-in template's prompts (keeps the template id).
    func resetTemplateToDefault(id: UUID) {
        guard let idx = templates.firstIndex(where: { $0.id == id }) else { return }
        let mode = templates[idx].mode
        guard let builtIn = WritingPipeline.builtInTemplates.first(where: { $0.mode == mode }) else { return }
        templates[idx].systemPrompt = builtIn.systemPrompt
        templates[idx].incrementalPrompt = builtIn.incrementalPrompt
        templates[idx].finalPassPrompt = builtIn.finalPassPrompt
        templates[idx].name = builtIn.name
    }

    // MARK: - Derived

    var currentTemplate: WritingTemplate {
        WritingPipeline.template(for: selectedWritingMode, in: templates)
    }

    /// Backfill tracks currently queued or being processed by the background worker.
    var activeBackfillTrackIDs: Set<UUID> {
        let activeStatuses: Set<BackfillTrackStatus> = [.queued, .transcribing, .washing, .summarizing]
        return Set(session.audioTracks.filter {
            $0.kind == .backfillFile && activeStatuses.contains($0.status)
        }.map(\.id))
    }

    private var backfillTrackIDs: Set<UUID> {
        Set(session.audioTracks.filter { $0.kind == .backfillFile }.map(\.id))
    }

    var failedBackfillTracks: [AudioSourceTrack] {
        session.audioTracks.filter { $0.kind == .backfillFile && $0.status == .failed }
    }

    /// Final, unsent LIVE segments only (excludes all `.backfillFile` tracks so live auto-flush never collides with backfill).
    var pendingSegments: [TranscriptSegment] {
        let backfillIDs = backfillTrackIDs
        return session.segments.filter { seg in
            seg.isFinal
                && !seg.isSentToWriter
                && !seg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && (seg.sourceTrackID.map { !backfillIDs.contains($0) } ?? true)
        }
    }

    var pendingChars: Int {
        combinedCharCount(pendingSegments)
    }

    private func combinedCharCount(_ segments: [TranscriptSegment]) -> Int {
        segments.reduce(0) { $0 + $1.text.trimmingCharacters(in: .whitespacesAndNewlines).count }
    }

    /// Ids of raw segments already covered by a cleaned block.
    private var washedSegmentIDs: Set<UUID> {
        Set(session.cleanedBlocks.flatMap(\.sourceSegmentIDs))
    }

    /// Final, non-empty raw segments not yet covered by a cleaned block, excluding tracks currently being washed by background backfill.
    var unwashedFinalSegments: [TranscriptSegment] {
        let covered = washedSegmentIDs
        let activeBackfills = activeBackfillTrackIDs
        return session.segments.filter { seg in
            seg.isFinal
                && !covered.contains(seg.id)
                && !seg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && (seg.sourceTrackID.map { !activeBackfills.contains($0) } ?? true)
        }
    }

    var hasUnwashedSegments: Bool { !unwashedFinalSegments.isEmpty }

    func jumpToRawSegment(id: UUID) {
        readingViewMode = .raw
        highlightedRawSegmentID = id
        highlightClearTask?.cancel()
        highlightClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.8))
            guard let self, !Task.isCancelled else { return }
            if self.highlightedRawSegmentID == id {
                self.highlightedRawSegmentID = nil
            }
        }
    }

    func triggerLastFailedRetry() {
        let action = lastFailedRetryAction
        errorBanner = nil
        lastFailedRetryAction = nil
        action?()
    }

    /// True when new blocks are merged live into the meeting minutes.
    var isLiveMinutesActive: Bool {
        selectedWritingMode == .meetingMinutes && chunkingConfig.liveMergeMeetingMinutes
            && selectedTriggerMode != .manualAndFinal
    }

    /// True when the real-time organizing model (slot 1) is a strong model.
    var chunkSlotIsStrong: Bool { chunkSummarySlot.isStrongModel }

    /// Level that `**bold**` markers stand for under the current colour scheme.
    var highlightBoldLevel: HighlightLevel {
        chunkingConfig.highlightColorScheme == .red ? .red : .yellow
    }

    /// Output of the currently selected writing mode.
    func output(for mode: WritingMode) -> String {
        if mode == selectedWritingMode { return session.draftMarkdown }
        return session.outputsByMode[mode.rawValue] ?? ""
    }

    var hasTranscript: Bool {
        session.segments.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    var sessionHasContent: Bool {
        !session.segments.isEmpty || !session.draftMarkdown.isEmpty || !session.cleanedBlocks.isEmpty
            || !session.audioTracks.isEmpty
            || session.outputsByMode.values.contains { !$0.isEmpty }
    }

    var agyReady: Bool { agyStatus.isInstalled && agyStatus.isAuthenticated }

    /// True when at least one model slot is routed to Antigravity.
    var usesAntigravity: Bool {
        chunkSummarySlot.backend == .antigravity || finalDraftSlot.backend == .antigravity
    }

    /// Currently active backfill track (if any).
    var activeBackfillTrack: AudioSourceTrack? {
        let backfillTracks = session.audioTracks.filter { $0.kind == .backfillFile }
        if let running = backfillTracks.first(where: {
            $0.status == .transcribing || $0.status == .washing || $0.status == .summarizing
        }) {
            return running
        }
        return isBackfilling ? backfillTracks.first(where: { $0.status == .queued }) : nil
    }

    /// Aggregate progress (0...1) across all backfill tracks in this session.
    var backfillOverallProgress: Double {
        let backfillTracks = session.audioTracks.filter { $0.kind == .backfillFile }
        guard !backfillTracks.isEmpty else { return 0 }
        let sum = backfillTracks.reduce(0.0) { acc, t in
            acc + (t.status == .completed ? 1.0 : min(1, max(0, t.progress)))
        }
        return min(1, max(0, sum / Double(backfillTracks.count)))
    }

    func clearNewBackfillBadge() {
        newlyBackfilledBlockCount = 0
    }

    /// Total duration of the session timeline (seconds).
    var totalSessionDuration: TimeInterval {
        let trackEnd = session.audioTracks.map { $0.timelineOffset + max(0, $0.duration) }.max() ?? 0
        let segEnd = session.segments.map(\.endTime).max() ?? 0
        let blockEnd = session.cleanedBlocks.map(\.endTime).max() ?? 0
        return max(trackEnd, segEnd, blockEnd)
    }

    // MARK: - Agy / engine status

    func refreshAgyStatus() {
        Task { [weak self] in
            guard let self else { return }
            let status = await self.bridge.checkStatus()
            self.agyStatus = status
            self.agyChecked = true
        }
    }

    func refreshEngineReadiness() {
        syncWhisperSettings()
        let kind = selectedEngineKind
        let locale = selectedLanguage.locale
        let model = selectedWhisperModel
        Task { [weak self] in
            guard let self else { return }
            let engine = EngineRegistry.shared.engine(for: kind)
            var result = await engine.checkReadiness(locale: locale)
            if kind == .whisperKit, result.ready == false, !WhisperKitEngine.isModelDownloaded(model) {
                result = (false, "Whisper 模型 \(model) 尚未下载")
            }
            guard kind == self.selectedEngineKind else { return }
            self.engineReadyStatus = result
        }
    }

    func prepareEngine(kind: ASREngineKind? = nil) {
        guard !isPreparingEngine else { return }
        let target = kind ?? selectedEngineKind
        let locale = selectedLanguage.locale
        let model: String? = target == .whisperKit ? selectedWhisperModel : nil
        syncWhisperSettings()
        isPreparingEngine = true
        engineProgress = 0
        engineProgressText = "正在准备…"
        Task { [weak self] in
            guard let self else { return }
            let engine = EngineRegistry.shared.engine(for: target)
            do {
                try await engine.prepare(locale: locale, modelVariant: model, onProgress: { [weak self] p, text in
                    hopToMain { [weak self] in
                        self?.engineProgress = p
                        self?.engineProgressText = text
                    }
                })
            } catch {
                self.errorBanner = "语音引擎准备失败：\(error.localizedDescription)"
            }
            self.isPreparingEngine = false
            self.modelRevision += 1
            self.refreshEngineReadiness()
        }
    }

    // MARK: - Recording

    func toggleRecording() {
        if isRecording {
            Task { await stopRecording() }
        } else {
            Task { await startRecording() }
        }
    }

    private var startingRecording = false

    private func startRecording() async {
        guard !isRecording, !startingRecording, !isImportingFile else { return }
        startingRecording = true
        defer { startingRecording = false }

        let mode = selectedSourceMode
        let needsMic = (mode == .microphone || mode == .mixed)
        let needsSystem = (mode == .systemAudio || mode == .mixed)

        if needsMic {
            var ok = AudioCaptureManager.microphonePermissionGranted()
            if !ok { ok = await AudioCaptureManager.requestMicrophonePermission() }
            if !ok {
                errorBanner = "没有麦克风权限：请在 系统设置 → 隐私与安全性 → 麦克风 中允许本应用。"
                return
            }
        }
        if needsSystem {
            var ok = AudioCaptureManager.hasScreenRecordingPermission()
            if !ok { ok = AudioCaptureManager.requestScreenRecordingPermission() }
            if !ok {
                errorBanner = "没有屏幕录制权限（捕获系统音频需要）：授权后请重启应用。"
                return
            }
        }

        // Engine readiness gate.
        let kind = selectedEngineKind
        let locale = selectedLanguage.locale
        syncWhisperSettings()
        let probe = EngineRegistry.shared.engine(for: kind)
        var readiness = await probe.checkReadiness(locale: locale)
        if kind == .whisperKit, !WhisperKitEngine.isModelDownloaded(selectedWhisperModel) {
            readiness = (false, "Whisper 模型 \(selectedWhisperModel) 尚未下载")
        }
        engineReadyStatus = readiness
        if !readiness.ready {
            errorBanner = "语音引擎未就绪：\(readiness.detail)。请先点击「准备引擎」。"
            return
        }

        // Capture.
        let capture = AudioCaptureManager()
        capture.onLevel = { [weak self] tag, level in
            hopToMain { [weak self] in
                guard let self else { return }
                switch tag {
                case .microphone: self.audioLevelMic = level
                case .systemAudio: self.audioLevelSystem = level
                case .file: break
                }
            }
        }

        // Record a WAV alongside live capture (appends on resume) so timestamps can be replayed.
        let wavURL = Self.recordingURL(for: session.id)
        var recordURL: URL? = wavURL
        if let existing = session.audioFilePath, existing != wavURL.path,
           !session.audioTracks.contains(where: { $0.kind == .liveRecording }) {
            // Existing session came from a standalone imported file: allow recording WAV as a new live track.
            recordURL = wavURL
        }

        let combined: AsyncStream<AudioChunk>
        do {
            combined = try await capture.start(mode: mode, recordingFileURL: recordURL)
        } catch {
            errorBanner = "无法开始采集音频：\(error.localizedDescription)"
            return
        }
        self.capture = capture

        // Split the combined stream per channel.
        let channels: [AudioChannelTag]
        switch mode {
        case .microphone: channels = [.microphone]
        case .systemAudio: channels = [.systemAudio]
        case .mixed: channels = [.microphone, .systemAudio]
        }
        var streams: [AudioChannelTag: AsyncStream<AudioChunk>] = [:]
        var continuations: [AudioChannelTag: AsyncStream<AudioChunk>.Continuation] = [:]
        for ch in channels {
            let pair = AsyncStream<AudioChunk>.makeStream()
            streams[ch] = pair.stream
            continuations[ch] = pair.continuation
        }
        let routes = continuations
        routerTask = Task.detached {
            for await chunk in combined {
                (routes[chunk.channel] ?? routes.values.first)?.yield(chunk)
            }
            for c in routes.values { c.finish() }
        }

        // Track & timeline bookkeeping (supports live recording + prepended backfill tracks).
        recordingSessionID = session.id
        var existingWavDuration: TimeInterval = 0
        if recordURL != nil, FileManager.default.fileExists(atPath: wavURL.path),
           let f = try? AVAudioFile(forReading: wavURL), f.fileFormat.sampleRate > 0 {
            existingWavDuration = Double(f.length) / f.fileFormat.sampleRate
        }
        let trackID = ensureLiveTrackRegistered(filePath: recordURL?.path ?? "", existingDuration: existingWavDuration)
        liveTrackID = trackID

        let liveTrackOffset = session.audioTracks.first(where: { $0.id == trackID })?.timelineOffset ?? 0
        if existingWavDuration > 0 {
            recordingTimeOffset = liveTrackOffset + existingWavDuration
        } else {
            let maxLiveSegEnd = session.segments
                .filter { $0.sourceTrackID == trackID || $0.sourceTrackID == nil }
                .map(\.endTime).max() ?? 0
            recordingTimeOffset = max(liveTrackOffset, maxLiveSegEnd)
        }

        if recordURL != nil && session.audioFilePath == nil {
            session.audioFilePath = wavURL.path
        }
        lastSegmentActivity = Date()
        recordingStartDate = Date()
        session.engineKind = kind
        session.writingMode = selectedWritingMode
        if session.sourceDescription.isEmpty { session.sourceDescription = mode.displayName }
        lastLatencyMs = nil
        audioLevelMic = 0
        audioLevelSystem = 0
        activeEngines = []
        engineTasks = []

        for ch in channels {
            guard let stream = streams[ch] else { continue }
            let engine = EngineRegistry.shared.makeEngine(for: kind)
            activeEngines.append(engine)
            let sessionID = session.id
            let owner = self
            let task = Task {
                do {
                    try await engine.startStreaming(
                        locale: locale, channel: ch, audioStream: stream,
                        onSegment: { seg in
                            hopToMain {
                                // Read recordingTimeOffset & liveTrackID dynamically so backfill shifts mid-recording
                                // immediately adjust incoming live timestamps!
                                owner.upsertSegment(
                                    seg,
                                    offset: owner.recordingTimeOffset,
                                    forcedChannel: nil,
                                    sourceTrackID: owner.liveTrackID,
                                    sessionID: sessionID
                                )
                            }
                        },
                        onLatencyMs: { ms in
                            hopToMain { owner.lastLatencyMs = ms }
                        })
                } catch {
                    if !Task.isCancelled {
                        await MainActor.run {
                            guard owner.isRecording else { return }
                            owner.errorBanner = "语音识别出错（\(ch.displayTag)）：\(error.localizedDescription)"
                        }
                    }
                }
            }
            engineTasks.append(task)
        }

        isRecording = true
        startAutoFlushTimer()
    }

    /// Ensures a `.liveRecording` track exists in `session.audioTracks` (after any backfill tracks) and returns its ID.
    @discardableResult
    private func ensureLiveTrackRegistered(filePath: String, existingDuration: TimeInterval) -> UUID {
        if let idx = session.audioTracks.firstIndex(where: { $0.kind == .liveRecording }) {
            if !filePath.isEmpty && session.audioTracks[idx].filePath.isEmpty {
                session.audioTracks[idx].filePath = filePath
            }
            if existingDuration > session.audioTracks[idx].duration {
                session.audioTracks[idx].duration = existingDuration
            }
            let (ordered, deltas) = TimelineMerger.recomputeTrackOffsets(session.audioTracks)
            session.audioTracks = ordered
            let id = session.audioTracks.first(where: { $0.kind == .liveRecording })?.id ?? ordered[idx].id
            if deltas.values.contains(where: { $0 != 0 }) {
                var segs = session.segments
                var blocks = session.cleanedBlocks
                TimelineMerger.shiftTimeline(segments: &segs, blocks: &blocks,
                                             deltasByTrackID: deltas, legacyLiveTrackID: id)
                session.segments = segs
                session.cleanedBlocks = blocks
            }
            return id
        }

        let track = AudioSourceTrack(
            id: liveTrackID ?? UUID(),
            kind: .liveRecording,
            displayName: "实时记录",
            filePath: filePath,
            duration: max(0, existingDuration),
            timelineOffset: 0,
            status: .completed,
            progress: 1.0
        )
        session.audioTracks.append(track)
        let (ordered, _) = TimelineMerger.recomputeTrackOffsets(session.audioTracks)
        session.audioTracks = ordered
        return track.id
    }

    static func recordingURL(for id: UUID) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("RealTimeNote/audio", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(id.uuidString).wav")
    }

    func stopRecording() async {
        guard isRecording else { return }
        isRecording = false
        recordingStartDate = nil
        tickTask?.cancel()
        tickTask = nil

        await capture?.stop()
        capture = nil
        routerTask = nil
        for engine in activeEngines { await engine.stopStreaming() }
        activeEngines = []
        engineTasks = []

        audioLevelMic = 0
        audioLevelSystem = 0

        // Finalize leftover volatile segments.
        var segs = session.segments
        segs.removeAll { !$0.isFinal && $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        for i in segs.indices where !segs[i].isFinal { segs[i].isFinal = true }
        if segs != session.segments { session.segments = segs }

        // Update live track duration from WAV or latest segment.
        if let liveID = liveTrackID,
           let idx = session.audioTracks.firstIndex(where: { $0.id == liveID }) {
            let wavPath = session.audioTracks[idx].filePath
            var measured: TimeInterval = 0
            if !wavPath.isEmpty, FileManager.default.fileExists(atPath: wavPath),
               let f = try? AVAudioFile(forReading: URL(fileURLWithPath: wavPath)),
               f.fileFormat.sampleRate > 0 {
                measured = Double(f.length) / f.fileFormat.sampleRate
            }
            let offset = session.audioTracks[idx].timelineOffset
            let segDur = (session.segments.filter { $0.sourceTrackID == liveID || $0.sourceTrackID == nil }
                .map(\.endTime).max() ?? offset) - offset
            session.audioTracks[idx].duration = max(session.audioTracks[idx].duration, measured, max(0, segDur))
        }

        updateAutoTitle()
        saveNow()

        // Final flush of whatever remains for realtime/hybrid modes.
        if selectedTriggerMode != .manualAndFinal, !pendingSegments.isEmpty,
           ensureWriterReady(silent: true, slots: [chunkSummarySlot]) {
            flushPendingChunkManually()
        }
    }

    // MARK: - Segment handling

    private func upsertSegment(_ incoming: TranscriptSegment, offset: TimeInterval,
                               forcedChannel: AudioChannelTag?, sourceTrackID: UUID? = nil,
                               sessionID: UUID) {
        guard session.id == sessionID else { return }
        var seg = incoming
        seg.startTime += offset
        seg.endTime += offset
        if let ch = forcedChannel { seg.channel = ch }
        if let tid = sourceTrackID { seg.sourceTrackID = tid }
        let isEmpty = seg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        lastSegmentActivity = Date()

        if let idx = session.segments.firstIndex(where: { $0.id == seg.id }) {
            if isEmpty && !seg.isFinal {
                session.segments.remove(at: idx)
                return
            }
            var existing = session.segments[idx]
            existing.text = seg.text
            existing.endTime = seg.endTime
            existing.startTime = seg.startTime
            existing.isFinal = existing.isFinal || seg.isFinal
            if existing.sourceTrackID == nil { existing.sourceTrackID = seg.sourceTrackID }
            session.segments[idx] = existing
        } else {
            if isEmpty { return }
            var pos = session.segments.count
            while pos > 0, session.segments[pos - 1].startTime > seg.startTime { pos -= 1 }
            session.segments.insert(seg, at: pos)
        }
        if seg.isFinal { updateAutoTitle() }
    }

    private func insertCleanedBlockSorted(_ block: CleanedBlock) {
        var pos = session.cleanedBlocks.count
        while pos > 0, session.cleanedBlocks[pos - 1].startTime > block.startTime { pos -= 1 }
        session.cleanedBlocks.insert(block, at: pos)
    }

    private func updateAutoTitle() {
        guard session.title == Self.defaultSessionTitle || session.title == "新笔记" || session.title.isEmpty,
              let first = session.segments.first(where: {
                  $0.isFinal && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              }) else { return }
        let trimmed = first.text.trimmingCharacters(in: .whitespacesAndNewlines)
        session.title = String(trimmed.prefix(20))
    }

    func updateSegmentText(id: UUID, text: String) {
        guard let idx = session.segments.firstIndex(where: { $0.id == id }) else { return }
        session.segments[idx].text = text
    }

    func deleteSegment(id: UUID) {
        session.segments.removeAll { $0.id == id }
    }

    // MARK: - Writer (serialized)

    /// Validates that every given slot can run. Antigravity checks only apply to slots using agy.
    private func ensureWriterReady(silent: Bool, slots: [DraftingSlotConfig]) -> Bool {
        for slot in slots {
            switch slot.backend {
            case .antigravity:
                if !agyChecked {
                    if !silent { errorBanner = "正在检测 Antigravity 连接状态，请稍后重试。"; refreshAgyStatus() }
                    return false
                }
                if !agyStatus.isInstalled {
                    if !silent { errorBanner = "未检测到 Antigravity（agy），无法生成文稿。请在「设置 → AI 模型」查看或切换后端。" }
                    return false
                }
                if !agyStatus.isAuthenticated {
                    if !silent { errorBanner = "Antigravity 尚未登录，请先点击「登录 Antigravity」。" }
                    return false
                }
            case .localModelPath:
                if slot.localModelPath.trimmingCharacters(in: .whitespaces).isEmpty {
                    if !silent { errorBanner = "尚未选择本地模型路径，请在「设置 → AI 模型」中配置。" }
                    return false
                }
            case .openAICompatible:
                if slot.openAIModel.trimmingCharacters(in: .whitespaces).isEmpty
                    || slot.baseURL.trimmingCharacters(in: .whitespaces).isEmpty {
                    if !silent { errorBanner = "尚未配置服务地址或模型名称，请在「设置 → AI 模型」中配置。" }
                    return false
                }
            }
        }
        return true
    }

    private func startAutoFlushTimer() {
        tickTask?.cancel()
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { break }
                self?.autoFlushTick()
            }
        }
    }

    private func autoFlushTick() {
        guard isRecording, selectedTriggerMode != .manualAndFinal else { return }
        guard !isGeneratingDraft, !isImportingFile else { return }
        guard Date() >= autoFlushBlockedUntil else { return }
        guard ensureWriterReady(silent: true, slots: [chunkSummarySlot]) else { return }
        // Only inspect LIVE pending segments so background backfill segments are never swept into a giant live wash.
        let liveCandidates = pendingSegments
        guard let chunk = WritingPipeline.evaluateAutoFlush(
            segments: liveCandidates, lastSegmentDate: lastSegmentActivity,
            now: Date(), config: chunkingConfig), !chunk.isEmpty else { return }
        if combinedCharCount(chunk) > 900 {
            runBatchWash(segments: chunk, sourceTrackID: chunk.first?.sourceTrackID ?? liveTrackID,
                         thenGenerateDraft: false, isAuto: true)
        } else {
            runWash(chunk: chunk, isAuto: true)
        }
    }

    /// ⌘↩ — organize every unsent finalized live segment now (layer 2).
    func flushPendingChunkManually() {
        let chunk = pendingSegments
        guard !chunk.isEmpty else {
            errorBanner = "没有待整理的逐字原稿。"
            return
        }
        if isGeneratingDraft {
            pendingManualFlush = true
            writerStatusMessage = "处理中，当前内容将在完成后自动整理…"
            return
        }
        guard ensureWriterReady(silent: false, slots: [chunkSummarySlot]) else { return }
        if combinedCharCount(chunk) > 900 {
            runBatchWash(segments: chunk, sourceTrackID: chunk.first?.sourceTrackID ?? liveTrackID,
                         thenGenerateDraft: false, isAuto: false)
        } else {
            runWash(chunk: chunk, isAuto: false)
        }
    }

    // MARK: Job bookkeeping

    private func beginJob(status: String) {
        precondition(!isGeneratingDraft)
        isGeneratingDraft = true
        userCancelledWriter = false
        writerStatusMessage = status
        errorBanner = nil
        lastFailedRetryAction = nil
    }

    private func endJob(succeeded: Bool, cancelled: Bool) {
        isGeneratingDraft = false
        writerTask = nil
        streamingBlockPreview = nil
        writerStatusMessage = (!succeeded && cancelled) ? "已停止" : ""
        saveNow()
    }

    private func runPendingFlushIfNeeded(afterSuccess: Bool) {
        guard pendingManualFlush else { return }
        pendingManualFlush = false
        if afterSuccess, !pendingSegments.isEmpty { flushPendingChunkManually() }
    }

    /// Stores layer-3 output for a mode; mirrors it into `draftMarkdown` when that mode is shown.
    private func setOutput(_ text: String, for mode: WritingMode) {
        session.outputsByMode[mode.rawValue] = text
        if selectedWritingMode == mode, session.draftMarkdown != text { session.draftMarkdown = text }
    }

    /// Raw edit of the visible draft (source editor).
    func setActiveDraft(_ text: String) {
        setOutput(text, for: selectedWritingMode)
    }

    // MARK: Layer 2 — organize one chunk (+ optional live minutes merge)

    private func runWash(chunk: [TranscriptSegment], isAuto: Bool) {
        beginJob(status: "正在整理笔记（\(chunk.count) 段）…")
        streamingBlockPreview = ""

        let jobSessionID = session.id
        let style = session.cleaningStyle
        let previousContext = WritingPipeline.extractTailSentences(from: session.cleanedBlocks.last?.text ?? "")
        let priorSummary = session.priorContextSummary
        let glossary = session.sessionGlossaryTerms
        let config = chunkingConfig
        let slot = chunkSummarySlot
        let pipeline = self.pipeline
        let mergeMinutes = isLiveMinutesActive
        let trackID = chunk.first?.sourceTrackID ?? liveTrackID

        let chunkIDs = Set(chunk.map(\.id))
        var flipped = Set<UUID>()
        for i in session.segments.indices where chunkIDs.contains(session.segments[i].id) && !session.segments[i].isSentToWriter {
            session.segments[i].isSentToWriter = true
            flipped.insert(session.segments[i].id)
        }
        let flippedIDs = flipped
        let owner = self

        writerTask = Task {
            var failure: Error?
            var block: CleanedBlock?
            do {
                let r = try await pipeline.washChunk(
                    segments: chunk, style: style, previousContext: previousContext,
                    priorContextSummary: priorSummary, config: config,
                    sessionGlossary: glossary, slot: slot, priority: .high,
                    onPartial: { partial in
                        hopToMain {
                            guard owner.session.id == jobSessionID else { return }
                            owner.streamingBlockPreview = partial
                        }
                    })
                let text = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { throw WritingPipelineError.emptyResponse }
                let topic = r.topic?.trimmingCharacters(in: .whitespacesAndNewlines)
                block = CleanedBlock(
                    startTime: chunk.map(\.startTime).min() ?? 0,
                    endTime: chunk.map(\.endTime).max() ?? 0,
                    topic: (topic?.isEmpty == false) ? topic : nil,
                    text: text, sourceSegmentIDs: chunk.map(\.id), style: style,
                    sourceTrackID: trackID)
            } catch {
                failure = error
            }

            let cancelled = owner.userCancelledWriter || failure is CancellationError || Task.isCancelled
            guard owner.session.id == jobSessionID else {
                owner.endJob(succeeded: false, cancelled: cancelled)
                owner.runPendingFlushIfNeeded(afterSuccess: false)
                return
            }
            guard let newBlock = block, failure == nil else {
                for i in owner.session.segments.indices where flippedIDs.contains(owner.session.segments[i].id) {
                    owner.session.segments[i].isSentToWriter = false
                }
                if !cancelled {
                    owner.errorBanner = "整理失败：\(failure?.localizedDescription ?? "返回为空")"
                    owner.lastFailedRetryAction = { [weak owner] in
                        owner?.flushPendingChunkManually()
                    }
                    if isAuto { owner.autoFlushBlockedUntil = Date().addingTimeInterval(30) }
                }
                owner.endJob(succeeded: false, cancelled: cancelled)
                owner.runPendingFlushIfNeeded(afterSuccess: false)
                return
            }
            owner.insertCleanedBlockSorted(newBlock)
            owner.backMapHighlightsForBlock(newBlock)
            owner.streamingBlockPreview = nil

            // Phase 2: live-merge into meeting minutes.
            var phase2Cancelled = false
            if mergeMinutes {
                owner.writerStatusMessage = "正在更新会议纪要…"
                let existing = owner.session.outputsByMode[WritingMode.meetingMinutes.rawValue] ?? ""
                let cid = owner.session.minutesConversationId
                do {
                    let m = try await pipeline.mergeMeetingMinutesIncrement(
                        newBlock: newBlock, existingMinutes: existing, config: config,
                        sessionGlossary: glossary, slot: slot, conversationId: cid,
                        priorContextSummary: owner.session.priorContextSummary,
                        priority: .high,
                        onPartial: { partial in
                            hopToMain {
                                guard owner.session.id == jobSessionID,
                                      !partial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                                owner.setOutput(partial, for: .meetingMinutes)
                            }
                        })
                    if owner.session.id == jobSessionID {
                        if !m.minutes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            owner.setOutput(m.minutes, for: .meetingMinutes)
                        } else {
                            owner.setOutput(existing, for: .meetingMinutes)
                        }
                        if let c = m.conversationId { owner.session.minutesConversationId = c }
                    }
                } catch {
                    phase2Cancelled = owner.userCancelledWriter || error is CancellationError
                    if owner.session.id == jobSessionID {
                        owner.setOutput(existing, for: .meetingMinutes)
                        if !phase2Cancelled {
                            owner.errorBanner = "会议纪要更新失败：\(error.localizedDescription)"
                            owner.lastFailedRetryAction = { [weak owner] in
                                owner?.consolidateMeetingMinutesNow()
                            }
                            if isAuto { owner.autoFlushBlockedUntil = Date().addingTimeInterval(30) }
                        }
                    }
                }
            }

            // Phase 3 (#10): non-strong real-time model => periodically let the deep model consolidate minutes.
            if mergeMinutes, !phase2Cancelled, !slot.isStrongModel, owner.session.id == jobSessionID {
                owner.blocksSinceLastMinutesConsolidation += 1
                let n = config.minutesConsolidateEveryNBlocks
                if n > 0, owner.blocksSinceLastMinutesConsolidation >= n,
                   owner.ensureWriterReady(silent: true, slots: [owner.finalDraftSlot]) {
                    owner.writerStatusMessage = "正在由深度模型归并会议纪要…"
                    let ok = await owner.performConsolidation(sessionID: jobSessionID, isAuto: isAuto)
                    if !ok, isAuto { owner.autoFlushBlockedUntil = Date().addingTimeInterval(30) }
                }
            }
            owner.endJob(succeeded: true, cancelled: phase2Cancelled || owner.userCancelledWriter)
            owner.runPendingFlushIfNeeded(afterSuccess: true)
        }
    }

    // MARK: Layer 2 — batch organize (imports / manual)

    /// 整理全文 / 整理剩余: organizes every final segment not yet covered by a cleaned block.
    func washPendingTranscript() {
        runBatchWash(thenGenerateDraft: false)
    }

    private func runBatchWash(
        segments explicitSegments: [TranscriptSegment]? = nil,
        sourceTrackID: UUID? = nil,
        thenGenerateDraft: Bool,
        isAuto: Bool = false
    ) {
        guard !isGeneratingDraft else {
            errorBanner = "正在整理或撰稿，请等待完成或先停止。"
            return
        }
        let segs = explicitSegments ?? unwashedFinalSegments
        guard !segs.isEmpty else {
            if thenGenerateDraft { generateFullDraft(isFinalPolish: false) }
            else { errorBanner = "没有需要整理的逐字原稿。" }
            return
        }
        guard ensureWriterReady(silent: isAuto, slots: [chunkSummarySlot]) else { return }
        beginJob(status: "正在分批整理（\(segs.count) 句）…")

        let jobSessionID = session.id
        let style = session.cleaningStyle
        let previousContext = WritingPipeline.extractTailSentences(from: session.cleanedBlocks.last?.text ?? "")
        let priorSummary = session.priorContextSummary
        let glossary = session.sessionGlossaryTerms
        let config = chunkingConfig
        let slot = chunkSummarySlot
        let pipeline = self.pipeline
        let warningCollector = BatchWarningCollector()
        let owner = self

        writerTask = Task {
            var failure: Error?
            do {
                try await pipeline.washSegmentsInBatches(
                    segments: segs, style: style, config: config, sessionGlossary: glossary,
                    slot: slot, previousContext: previousContext,
                    priorContextSummary: priorSummary,
                    sourceTrackID: sourceTrackID, priority: .high,
                    onProgress: { msg in hopToMain { owner.writerStatusMessage = msg } },
                    onBlock: { block in
                        hopToMain {
                            guard owner.session.id == jobSessionID else { return }
                            var b = block
                            if b.sourceTrackID == nil {
                                let ids = Set(b.sourceSegmentIDs)
                                b.sourceTrackID = owner.session.segments.first(where: { ids.contains($0.id) })?.sourceTrackID
                            }
                            owner.insertCleanedBlockSorted(b)
                            owner.backMapHighlightsForBlock(b)
                            let ids = Set(b.sourceSegmentIDs)
                            for i in owner.session.segments.indices where ids.contains(owner.session.segments[i].id) {
                                owner.session.segments[i].isSentToWriter = true
                            }
                        }
                    },
                    continueOnBatchError: true,
                    onBatchWarning: { warning in
                        Task { await warningCollector.append(warning) }
                        hopToMain {
                            guard owner.session.id == jobSessionID else { return }
                            owner.writerStatusMessage = warning
                        }
                    })
            } catch {
                failure = error
            }
            let warnings = await warningCollector.all()
            let cancelled = owner.userCancelledWriter || failure is CancellationError || Task.isCancelled
            if let failure, !cancelled, owner.session.id == jobSessionID {
                owner.errorBanner = "整理失败：\(failure.localizedDescription)"
                owner.lastFailedRetryAction = { [weak owner] in
                    owner?.runBatchWash(thenGenerateDraft: thenGenerateDraft)
                }
                if isAuto { owner.autoFlushBlockedUntil = Date().addingTimeInterval(30) }
            } else if !warnings.isEmpty, !cancelled, owner.session.id == jobSessionID {
                owner.errorBanner = "整理完成，但有 \(warnings.count) 个批次遇到问题（其余已保留）：\(warnings.first ?? "")"
                owner.lastFailedRetryAction = { [weak owner] in
                    owner?.washPendingTranscript()
                }
            }
            let ok = failure == nil
            owner.endJob(succeeded: ok, cancelled: cancelled)
            if ok, thenGenerateDraft, owner.session.id == jobSessionID {
                owner.generateFullDraft(isFinalPolish: false)
            } else {
                owner.runPendingFlushIfNeeded(afterSuccess: ok)
            }
        }
    }

    // MARK: Layer 3 — full draft for the selected mode

    func generateFullDraft(isFinalPolish: Bool = false) {
        guard !isGeneratingDraft else {
            errorBanner = "正在整理或撰稿，请等待完成或先停止。"
            return
        }
        guard ensureWriterReady(silent: false, slots: [chunkSummarySlot, finalDraftSlot]) else { return }
        let segs = session.segments.filter {
            $0.isFinal && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let blocks = session.cleanedBlocks
        guard !segs.isEmpty || !blocks.isEmpty else {
            errorBanner = "没有可用内容，请先开始记录或导入音视频。"
            return
        }
        let mode = selectedWritingMode
        let existingOutput = session.outputsByMode[mode.rawValue].flatMap { $0.isEmpty ? nil : $0 }
            ?? (session.draftMarkdown.isEmpty ? nil : session.draftMarkdown)
        if isFinalPolish && existingOutput == nil {
            errorBanner = "当前「\(mode.displayName)」还没有文稿，请先生成。"
            return
        }
        let template = WritingPipeline.template(for: mode, in: templates)
        let config = chunkingConfig
        let summarySlot = chunkSummarySlot
        let finalSlot = finalDraftSlot
        let glossary = session.sessionGlossaryTerms
        let ownConversation = mode == .meetingMinutes ? session.minutesConversationId : session.agyConversationId
        let conversationId = isFinalPolish ? ownConversation : nil
        let currentDraft = isFinalPolish ? (existingOutput ?? "") : ""
        let pipeline = self.pipeline

        beginJob(status: isFinalPolish ? "正在审校「\(mode.displayName)」…" : "正在生成「\(mode.displayName)」…")
        let jobSessionID = session.id
        let backup = session.outputsByMode[mode.rawValue] ?? ""
        let owner = self

        writerTask = Task {
            var failure: Error?
            var result: (draft: String, conversationId: String?)?
            do {
                result = try await pipeline.generateFull(
                    segments: segs, cleanedBlocks: blocks, sessionGlossary: glossary,
                    template: template, config: config,
                    chunkSummarySlot: summarySlot, finalDraftSlot: finalSlot,
                    conversationId: conversationId, isFinalPolish: isFinalPolish, currentDraft: currentDraft,
                    onProgress: { msg in hopToMain { owner.writerStatusMessage = msg } },
                    onPartial: { partial in
                        hopToMain {
                            guard owner.session.id == jobSessionID,
                                  !partial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                            owner.setOutput(partial, for: mode)
                        }
                    })
            } catch {
                failure = error
            }
            let cancelled = owner.userCancelledWriter || failure is CancellationError || Task.isCancelled
            var succeeded = false
            if owner.session.id == jobSessionID {
                if let result, failure == nil,
                   !result.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    owner.setOutput(result.draft, for: mode)
                    if let cid = result.conversationId {
                        if mode == .meetingMinutes { owner.session.minutesConversationId = cid }
                        else { owner.session.agyConversationId = cid }
                    }
                    succeeded = true
                } else {
                    owner.setOutput(backup, for: mode)
                    if !cancelled {
                        owner.errorBanner = "生成失败：\(failure?.localizedDescription ?? "返回了空内容")"
                        owner.lastFailedRetryAction = { [weak owner] in
                            owner?.generateFullDraft(isFinalPolish: isFinalPolish)
                        }
                    }
                }
            }
            owner.endJob(succeeded: succeeded, cancelled: cancelled)
            owner.runPendingFlushIfNeeded(afterSuccess: succeeded)
        }
    }

    // MARK: - Continuation / Catch-Up Mode (#11)

    /// Opens a multi-select file panel to attach earlier recordings to the CURRENT session (works even while live recording!).
    func presentBackfillPanel() {
        let panel = NSOpenPanel()
        panel.title = "接续补录前置录音 / 视频（可多选）"
        panel.message = "所选录音会按顺序排在当前实时记录之前，在后台低优先级转写与整理，不影响实时记录。"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        let types = MediaAudioExtractor.supportedExtensions.sorted().compactMap { UTType(filenameExtension: $0) }
        if !types.isEmpty { panel.allowedContentTypes = types }
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            enqueueBackfillFiles(urls: panel.urls)
        }
    }

    /// Attaches one or more earlier audio/video files to the current session timeline and starts low-priority backfill.
    func enqueueBackfillFiles(urls: [URL]) {
        let supported = urls.filter { $0.isFileURL && MediaAudioExtractor.isSupported($0) }
        guard !supported.isEmpty else {
            if let first = urls.first {
                errorBanner = "不支持的文件格式：.\(first.pathExtension)"
            }
            return
        }

        let targetSessionID = session.id
        Task { [weak self] in
            // Probe durations off the main actor.
            var probed: [(url: URL, duration: TimeInterval)] = []
            for url in supported {
                let asset = AVURLAsset(url: url)
                let dur: TimeInterval
                if let cm = try? await asset.load(.duration), cm.isNumeric, cm.seconds.isFinite {
                    dur = max(0, cm.seconds)
                } else {
                    dur = 0
                }
                probed.append((url, dur))
            }

            guard let self, self.session.id == targetSessionID else { return }

            // Ensure existing live/legacy content has a `.liveRecording` track before prepending backfill tracks.
            if self.session.audioTracks.isEmpty,
               self.isRecording || !self.session.segments.isEmpty || !self.session.cleanedBlocks.isEmpty || self.session.audioFilePath != nil {
                let existingDuration = self.session.segments.map(\.endTime).max()
                    ?? self.session.cleanedBlocks.map(\.endTime).max()
                    ?? 0
                let existingPath = self.session.audioFilePath ?? (self.isRecording ? Self.recordingURL(for: self.session.id).path : "")
                let liveID = self.ensureLiveTrackRegistered(filePath: existingPath, existingDuration: existingDuration)
                self.liveTrackID = liveID
            }

            for item in probed {
                let track = AudioSourceTrack(
                    kind: .backfillFile,
                    displayName: item.url.lastPathComponent,
                    filePath: item.url.path,
                    duration: item.duration,
                    timelineOffset: 0,
                    status: .queued,
                    progress: 0
                )
                self.session.audioTracks.append(track)
            }

            let (ordered, deltas) = TimelineMerger.recomputeTrackOffsets(self.session.audioTracks)
            self.session.audioTracks = ordered

            let liveID = self.liveTrackID ?? ordered.first(where: { $0.kind == .liveRecording })?.id
            if let liveID, let liveDelta = deltas[liveID], liveDelta != 0 {
                self.recordingTimeOffset += liveDelta
            }

            var segs = self.session.segments
            var blocks = self.session.cleanedBlocks
            TimelineMerger.shiftTimeline(
                segments: &segs, blocks: &blocks,
                deltasByTrackID: deltas, legacyLiveTrackID: liveID
            )
            self.session.segments = segs
            self.session.cleanedBlocks = blocks
            self.session.backfillAllCompletedBannerPending = false
            if self.session.sourceDescription.isEmpty {
                self.session.sourceDescription = probed.count == 1
                    ? "前置补录：\(probed[0].url.lastPathComponent)"
                    : "前置补录（\(probed.count) 个文件）"
            }
            self.saveNow()
            self.startBackfillWorkerIfNeeded(sessionID: targetSessionID)
        }
    }

    /// Retries a failed backfill track. If its segments were already transcribed, skips ASR and resumes directly from washing + summarizing.
    func retryBackfillTrack(id: UUID) {
        guard let idx = session.audioTracks.firstIndex(where: { $0.id == id && $0.kind == .backfillFile }) else { return }
        guard session.audioTracks[idx].status == .failed else { return }
        let hasExistingSegments = session.segments.contains {
            $0.sourceTrackID == id && $0.isFinal && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        session.audioTracks[idx].errorMessage = nil
        session.audioTracks[idx].status = .queued
        session.audioTracks[idx].progress = hasExistingSegments ? 0.56 : 0
        errorBanner = nil
        lastFailedRetryAction = nil
        saveNow()
        startBackfillWorkerIfNeeded(sessionID: session.id)
    }

    private func startBackfillWorkerIfNeeded(sessionID: UUID) {
        guard backfillTask == nil else { return }
        isBackfilling = true
        backfillTask = Task(priority: .utility) { [weak self] in
            await self?.runBackfillLoop(sessionID: sessionID)
        }
    }

    private func updateTrack(id: UUID, _ mutate: (inout AudioSourceTrack) -> Void) {
        guard let idx = session.audioTracks.firstIndex(where: { $0.id == id }) else { return }
        mutate(&session.audioTracks[idx])
    }

    private func runBackfillLoop(sessionID: UUID) async {
        var completedAny = false
        defer {
            isBackfilling = false
            backfillTask = nil
            saveNow()
        }

        while !Task.isCancelled {
            guard session.id == sessionID else { return }
            guard let nextTrack = session.audioTracks.first(where: {
                $0.kind == .backfillFile && $0.status == .queued
            }) else {
                break
            }

            let trackID = nextTrack.id
            let trackURL = URL(fileURLWithPath: nextTrack.filePath)
            let trackName = nextTrack.displayName

            do {
                try Task.checkCancellation()

                // Resume optimization: if segments for this track already exist (e.g. failed during wash/summarize),
                // skip re-transcribing and wash only uncovered segments!
                let existingTrackSegments = session.segments
                    .filter { $0.sourceTrackID == trackID && $0.isFinal && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    .sorted { $0.startTime < $1.startTime }

                let segmentsToWash: [TranscriptSegment]
                let currentOffset: TimeInterval

                if !existingTrackSegments.isEmpty {
                    currentOffset = session.audioTracks.first(where: { $0.id == trackID })?.timelineOffset ?? 0
                    let covered = washedSegmentIDs
                    segmentsToWash = existingTrackSegments.filter { !covered.contains($0.id) }
                } else {
                    updateTrack(id: trackID) { t in
                        t.status = .transcribing
                        t.progress = 0.02
                        t.errorMessage = nil
                    }

                    // Zero-contention engine selection: if live recording uses WhisperKit, prefer SpeechAnalyzer if ready
                    // so background backfill never contends for WhisperInferenceGate.
                    let locale = selectedLanguage.locale
                    syncWhisperSettings()
                    let engine: any TranscriptionEngine
                    if isRecording && selectedEngineKind == .whisperKit {
                        let sa = EngineRegistry.shared.makeEngine(for: .speechAnalyzer)
                        if await sa.checkReadiness(locale: locale).ready {
                            engine = sa
                        } else {
                            engine = EngineRegistry.shared.makeEngine(for: selectedEngineKind)
                        }
                    } else {
                        engine = EngineRegistry.shared.makeEngine(for: selectedEngineKind)
                    }

                    // Step 1: Transcribe the backfill file.
                    let collector = BackfillSegmentCollector()
                    let owner = self
                    try await engine.transcribeFile(
                        url: trackURL,
                        locale: locale,
                        onSegment: { seg in
                            Task { await collector.upsert(seg) }
                        },
                        onProgress: { p in
                            let frac = 0.04 + min(1, max(0, p.fractionCompleted)) * 0.50
                            hopToMain {
                                guard owner.session.id == sessionID else { return }
                                owner.updateTrack(id: trackID) { t in
                                    t.progress = max(t.progress, frac)
                                }
                            }
                        }
                    )

                    try Task.checkCancellation()
                    guard session.id == sessionID else { return }

                    let rawCollected = await collector.finalizedSegments()

                    // If asset duration probe returned 0, infer duration from transcribed segments and recompute offsets.
                    let inferredDuration = rawCollected.map(\.endTime).max() ?? 0
                    if let idx = session.audioTracks.firstIndex(where: { $0.id == trackID }),
                       session.audioTracks[idx].duration <= 0, inferredDuration > 0 {
                        session.audioTracks[idx].duration = inferredDuration
                        let (ordered, deltas) = TimelineMerger.recomputeTrackOffsets(session.audioTracks)
                        session.audioTracks = ordered
                        let liveID = liveTrackID ?? ordered.first(where: { $0.kind == .liveRecording })?.id
                        if let liveID, let liveDelta = deltas[liveID], liveDelta != 0 {
                            recordingTimeOffset += liveDelta
                        }
                        var segs = session.segments
                        var blocks = session.cleanedBlocks
                        TimelineMerger.shiftTimeline(
                            segments: &segs, blocks: &blocks,
                            deltasByTrackID: deltas, legacyLiveTrackID: liveID
                        )
                        session.segments = segs
                        session.cleanedBlocks = blocks
                    }

                    currentOffset = session.audioTracks.first(where: { $0.id == trackID })?.timelineOffset ?? 0
                    let shiftedSegments: [TranscriptSegment] = rawCollected.map { s in
                        var copy = s
                        copy.startTime += currentOffset
                        copy.endTime += currentOffset
                        copy.channel = .file
                        copy.sourceTrackID = trackID
                        copy.isFinal = true
                        return copy
                    }

                    // Deduplicate overlap join against live segments.
                    let liveID = liveTrackID ?? session.audioTracks.first(where: { $0.kind == .liveRecording })?.id
                    let liveSegments = session.segments.filter { seg in
                        if let liveID { return seg.sourceTrackID == liveID || seg.sourceTrackID == nil }
                        return seg.sourceTrackID == nil
                    }
                    let duplicateLiveIDs = TimelineMerger.findDuplicateJoinSegmentIDs(
                        backfillSegments: shiftedSegments,
                        liveSegments: liveSegments
                    )
                    if !duplicateLiveIDs.isEmpty {
                        session.segments.removeAll { duplicateLiveIDs.contains($0.id) }
                    }

                    // Insert backfilled segments sorted by startTime and persist immediately so retries never lose ASR work.
                    var mergedSegs = session.segments
                    mergedSegs.append(contentsOf: shiftedSegments)
                    mergedSegs.sort { $0.startTime < $1.startTime }
                    session.segments = mergedSegs
                    updateAutoTitle()
                    saveNow()

                    segmentsToWash = shiftedSegments
                }

                // Step 2: Low-priority batch organize (wash) for uncovered backfilled segments.
                updateTrack(id: trackID) { t in
                    t.status = .washing
                    t.progress = max(t.progress, 0.58)
                    t.errorMessage = nil
                }

                let style = session.cleaningStyle
                let config = chunkingConfig
                let glossary = session.sessionGlossaryTerms
                let slot = chunkSummarySlot
                let warningCollector = BatchWarningCollector()

                if !segmentsToWash.isEmpty {
                    guard ensureWriterReady(silent: true, slots: [slot]) else {
                        throw BackfillPipelineError.writerNotReady
                    }

                    let priorSummary = session.priorContextSummary
                    let priorBlockText = session.cleanedBlocks
                        .filter { $0.startTime < (segmentsToWash.first?.startTime ?? currentOffset) }
                        .sorted { $0.startTime < $1.startTime }
                        .last?.text ?? ""
                    let previousContext = WritingPipeline.extractTailSentences(from: priorBlockText)
                    let owner = self

                    try await pipeline.washSegmentsInBatches(
                        segments: segmentsToWash,
                        style: style,
                        config: config,
                        sessionGlossary: glossary,
                        slot: slot,
                        previousContext: previousContext,
                        priorContextSummary: priorSummary,
                        sourceTrackID: trackID,
                        priority: .low,
                        onProgress: { _ in
                            hopToMain {
                                guard owner.session.id == sessionID else { return }
                                owner.updateTrack(id: trackID) { t in
                                    t.progress = min(0.86, max(t.progress, t.progress + 0.03))
                                }
                            }
                        },
                        onBlock: { block in
                            hopToMain {
                                guard owner.session.id == sessionID else { return }
                                var b = block
                                if b.sourceTrackID == nil { b.sourceTrackID = trackID }
                                owner.insertCleanedBlockSorted(b)
                                owner.newlyBackfilledBlockCount += 1
                                owner.backMapHighlightsForBlock(b)
                                let ids = Set(b.sourceSegmentIDs)
                                for i in owner.session.segments.indices where ids.contains(owner.session.segments[i].id) {
                                    owner.session.segments[i].isSentToWriter = true
                                }
                            }
                        },
                        continueOnBatchError: true,
                        onBatchWarning: { warning in
                            Task { await warningCollector.append(warning) }
                        }
                    )
                }

                try Task.checkCancellation()
                guard session.id == sessionID else { return }

                let batchWarnings = await warningCollector.all()
                let trackBlocks = session.cleanedBlocks
                    .filter { $0.sourceTrackID == trackID }
                    .sorted { $0.startTime < $1.startTime }

                if !segmentsToWash.isEmpty && trackBlocks.isEmpty {
                    throw BackfillPipelineError.allBatchesFailed(batchWarnings.first ?? "")
                }

                // Step 3: Summarize this backfilled track to enrich live `priorContextSummary`.
                if !trackBlocks.isEmpty, ensureWriterReady(silent: true, slots: [slot]) {
                    updateTrack(id: trackID) { t in
                        t.status = .summarizing
                        t.progress = 0.90
                    }

                    let summary = try await pipeline.summarizeBackfillTrack(
                        blocks: trackBlocks,
                        trackName: trackName,
                        existingSummary: session.priorContextSummary,
                        config: config,
                        sessionGlossary: glossary,
                        slot: slot
                    )
                    if session.id == sessionID {
                        let cleanSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleanSummary.isEmpty {
                            updateTrack(id: trackID) { $0.summaryText = cleanSummary }
                            session.priorContextSummary = cleanSummary
                        }
                    }
                }

                updateTrack(id: trackID) { t in
                    t.status = .completed
                    t.progress = 1.0
                    t.errorMessage = nil
                }
                if !batchWarnings.isEmpty {
                    errorBanner = "前置录音「\(trackName)」已整理大部分内容，\(batchWarnings.count) 个批次遇限（可点击重试补齐剩余）。"
                    lastFailedRetryAction = { [weak self] in
                        self?.washPendingTranscript()
                    }
                }
                completedAny = true
                saveNow()
            } catch {
                if Task.isCancelled || error is CancellationError {
                    updateTrack(id: trackID) { t in
                        if t.status != .completed {
                            t.status = .failed
                            t.errorMessage = "已取消"
                        }
                    }
                    return
                }
                updateTrack(id: trackID) { t in
                    t.status = .failed
                    t.errorMessage = error.localizedDescription
                }
                errorBanner = "前置录音「\(trackName)」补录失败：\(error.localizedDescription)"
                lastFailedRetryAction = { [weak self] in
                    self?.retryBackfillTrack(id: trackID)
                }
            }
        }

        if !Task.isCancelled && session.id == sessionID && completedAny {
            session.backfillAllCompletedBannerPending = true
        }
    }

    func cancelBackfill() {
        backfillTask?.cancel()
        backfillTask = nil
        isBackfilling = false

        // Remove unstarted tracks that produced no segments and recompute offsets so no dead gap remains.
        let usedTrackIDs = Set(session.segments.compactMap(\.sourceTrackID))
            .union(session.cleanedBlocks.compactMap(\.sourceTrackID))
        let beforeCount = session.audioTracks.count
        session.audioTracks.removeAll { track in
            track.kind == .backfillFile && track.status != .completed && !usedTrackIDs.contains(track.id)
        }
        for i in session.audioTracks.indices where session.audioTracks[i].kind == .backfillFile && session.audioTracks[i].status != .completed {
            session.audioTracks[i].status = .failed
            session.audioTracks[i].errorMessage = "已取消"
        }
        if session.audioTracks.count != beforeCount {
            let (ordered, deltas) = TimelineMerger.recomputeTrackOffsets(session.audioTracks)
            session.audioTracks = ordered
            let liveID = liveTrackID ?? ordered.first(where: { $0.kind == .liveRecording })?.id
            if let liveID, let liveDelta = deltas[liveID], liveDelta != 0 {
                recordingTimeOffset += liveDelta
            }
            var segs = session.segments
            var blocks = session.cleanedBlocks
            TimelineMerger.shiftTimeline(
                segments: &segs, blocks: &blocks,
                deltasByTrackID: deltas, legacyLiveTrackID: liveID
            )
            session.segments = segs
            session.cleanedBlocks = blocks
        }
        saveNow()
    }

    /// 1-click completion banner action: refresh / consolidate meeting minutes with all backfilled + live content.
    func mergeBackfillAndRefreshMinutes() {
        session.backfillAllCompletedBannerPending = false
        showDraftPane = true
        selectedWritingMode = .meetingMinutes
        let existing = session.outputsByMode[WritingMode.meetingMinutes.rawValue] ?? ""
        if !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !session.cleanedBlocks.isEmpty {
            consolidateMeetingMinutesNow()
        } else {
            generateFullDraft(isFinalPolish: false)
        }
    }

    /// 1-click completion banner action: generate a complete news article spanning all tracks.
    func mergeBackfillAndGenerateNews() {
        session.backfillAllCompletedBannerPending = false
        showDraftPane = true
        selectedWritingMode = .newsArticle
        generateFullDraft(isFinalPolish: false)
    }

    // MARK: - Local runtimes & API connection

    func refreshLocalRuntimeStatus() {
        Task { [weak self] in
            let status = await Task.detached { LocalModelPathProvider.detectAvailableRuntimes() }.value
            self?.localRuntimeStatus = status
        }
    }

    func testOpenAIConnection(for slot: DraftingSlotConfig) async -> Result<[String], Error> {
        do {
            let models = try await OpenAICompatibleProvider.fetchModels(baseURL: slot.baseURL, apiKey: slot.apiKey)
            return .success(models)
        } catch {
            return .failure(error)
        }
    }

    func shutdownLocalServers() {
        LocalModelPathProvider.shutdownAllSync()
        let factory = providerFactory
        Task { await factory.shutdownLocalServers() }
    }

    func cancelGeneration() {
        guard isGeneratingDraft else { return }
        userCancelledWriter = true
        pendingManualFlush = false
        pipeline.cancel()
        writerTask?.cancel()
    }

    // MARK: - Import (new session)

    /// Opens a file panel to import an audio/video file into a NEW note session (⌘O).
    func presentImportNewSessionPanel() {
        guard guardIdleForSessionSwitch() else { return }
        let panel = NSOpenPanel()
        panel.title = "导入音频 / 视频新建笔记"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        let types = MediaAudioExtractor.supportedExtensions.sorted().compactMap { UTType(filenameExtension: $0) }
        if !types.isEmpty { panel.allowedContentTypes = types }
        if panel.runModal() == .OK, let url = panel.url {
            if sessionHasContent { newSession() }
            importMediaFile(url: url)
        }
    }

    func presentImportPanel() {
        presentImportNewSessionPanel()
    }

    func importMediaFile(url: URL) {
        guard !isImportingFile else { errorBanner = "已有文件正在转写。"; return }
        guard !isRecording else { errorBanner = "记录进行中，请使用「接续补录前置录音」添加文件。"; return }
        guard MediaAudioExtractor.isSupported(url) else {
            errorBanner = "不支持的文件格式：.\(url.pathExtension)"
            return
        }
        let kind = selectedEngineKind
        let locale = selectedLanguage.locale
        syncWhisperSettings()
        let engine = EngineRegistry.shared.engine(for: kind)
        let sessionID = session.id

        isImportingFile = true
        importProgress = MediaTranscriptionProgress(fractionCompleted: 0, statusMessage: "准备转写 \(url.lastPathComponent)…")
        session.engineKind = kind
        if session.sourceDescription.isEmpty { session.sourceDescription = "文件：\(url.lastPathComponent)" }
        if (session.title == Self.defaultSessionTitle || session.title == "新笔记" || session.title.isEmpty)
            && session.segments.isEmpty {
            session.title = url.deletingPathExtension().lastPathComponent
        }
        let baseOffset = session.segments.map(\.endTime).max() ?? 0
        if baseOffset == 0 || session.audioFilePath == nil { session.audioFilePath = url.path }

        let owner = self
        importTask = Task {
            var failure: Error?
            do {
                try await engine.transcribeFile(
                    url: url, locale: locale,
                    onSegment: { seg in
                        hopToMain {
                            owner.upsertSegment(seg, offset: baseOffset, forcedChannel: .file, sessionID: sessionID)
                        }
                    },
                    onProgress: { p in
                        hopToMain { owner.importProgress = p }
                    })
            } catch {
                failure = error
            }
            owner.finishImport(sessionID: sessionID, failure: failure)
        }
    }

    private func finishImport(sessionID: UUID, failure: Error?) {
        isImportingFile = false
        importProgress = nil
        importTask = nil
        if session.id == sessionID {
            var segs = session.segments
            segs.removeAll { !$0.isFinal && $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            for i in segs.indices where !segs[i].isFinal { segs[i].isFinal = true }
            if segs != session.segments { session.segments = segs }
        }
        if let failure, !(failure is CancellationError) {
            errorBanner = "文件转写失败：\(failure.localizedDescription)"
        }
        saveNow()
        if failure == nil, autoGenerateAfterImport, session.id == sessionID {
            runBatchWash(thenGenerateDraft: true)
        }
    }

    func cancelImport() {
        importTask?.cancel()
    }

    // MARK: - Sessions

    private func guardIdleForSessionSwitch() -> Bool {
        if isRecording { errorBanner = "请先停止记录再切换笔记。"; return false }
        if isImportingFile { errorBanner = "文件转写中，请稍后再切换笔记。"; return false }
        if isBackfilling { errorBanner = "前置录音补录进行中，请等待完成或取消后再切换笔记。"; return false }
        return true
    }

    func newSession() {
        guard guardIdleForSessionSwitch() else { return }
        if isGeneratingDraft { cancelGeneration() }
        saveNow()
        suppressSessionObserver = true
        session = NoteSession(title: Self.defaultSessionTitle, writingMode: selectedWritingMode, engineKind: selectedEngineKind)
        suppressSessionObserver = false
        lastLatencyMs = nil
        resetTransientStateForSessionSwitch()
    }

    func loadSession(_ s: NoteSession) {
        guard s.id != session.id else { return }
        guard guardIdleForSessionSwitch() else { return }
        if isGeneratingDraft { cancelGeneration() }
        saveNow()
        suppressSessionObserver = true
        var loaded = s
        if loaded.outputsByMode[loaded.writingMode.rawValue] == nil, !loaded.draftMarkdown.isEmpty {
            loaded.outputsByMode[loaded.writingMode.rawValue] = loaded.draftMarkdown
        }
        suppressModeSwap = true
        selectedWritingMode = loaded.writingMode
        suppressModeSwap = false
        loaded.draftMarkdown = loaded.outputsByMode[loaded.writingMode.rawValue] ?? ""
        session = loaded
        suppressSessionObserver = false
        lastLatencyMs = nil
        resetTransientStateForSessionSwitch()
    }

    private func resetTransientStateForSessionSwitch() {
        blocksSinceLastMinutesConsolidation = 0
        newlyBackfilledBlockCount = 0
        readingViewMode = .readable
        highlightedRawSegmentID = nil
        highlightClearTask?.cancel()
        highlightClearTask = nil
        lastFailedRetryAction = nil
        liveTrackID = session.audioTracks.first(where: { $0.kind == .liveRecording })?.id
        recordingTimeOffset = 0
        playback.stop()
        streamingBlockPreview = nil
    }

    func deleteSession(_ s: NoteSession) {
        if s.id == session.id {
            guard guardIdleForSessionSwitch() else { return }
            if isGeneratingDraft { cancelGeneration() }
            autosaveTask?.cancel()
            autosaveTask = nil
            suppressSessionObserver = true
            session = NoteSession(title: Self.defaultSessionTitle, writingMode: selectedWritingMode, engineKind: selectedEngineKind)
            suppressSessionObserver = false
            resetTransientStateForSessionSwitch()
        }
        do { try store.delete(id: s.id) } catch { errorBanner = "删除失败：\(error.localizedDescription)" }
        history.removeAll { $0.id == s.id }
    }

    /// Clears only the currently selected mode's output (other modes are kept).
    func clearDraft() {
        guard !isGeneratingDraft else { return }
        let mode = selectedWritingMode
        setOutput("", for: mode)
        session.outputsByMode[mode.rawValue] = nil
        if mode == .meetingMinutes { session.minutesConversationId = nil } else { session.agyConversationId = nil }
    }

    // MARK: - Layer 2 editing, glossary, style

    func updateCleanedBlock(id: UUID, text: String) {
        guard let idx = session.cleanedBlocks.firstIndex(where: { $0.id == id }) else { return }
        session.cleanedBlocks[idx].text = text
        backMapHighlightsForBlock(session.cleanedBlocks[idx])
    }

    func deleteCleanedBlock(id: UUID) {
        guard let idx = session.cleanedBlocks.firstIndex(where: { $0.id == id }) else { return }
        let block = session.cleanedBlocks.remove(at: idx)
        let ids = Set(block.sourceSegmentIDs)
        for i in session.segments.indices where ids.contains(session.segments[i].id) {
            session.segments[i].isSentToWriter = false
            session.segments[i].highlightLevel = nil
        }
    }

    // MARK: - Highlights (#9)

    /// Maps highlighted sentences of a cleaned block back onto its layer-1 source segments
    /// (best-effort bigram similarity), clearing stale highlights for `block.sourceSegmentIDs` first.
    func backMapHighlightsForBlock(_ block: CleanedBlock) {
        let ids = block.sourceSegmentIDs
        guard !ids.isEmpty else { return }
        let sessionID = session.id
        let idSet = Set(ids)
        let raw = session.segments.filter { idSet.contains($0.id) }
        let text = block.text
        let boldLevel = highlightBoldLevel
        let owner = self
        Task.detached {
            let spans = HighlightMarkup.extractHighlights(text, boldLevel: boldLevel)
            let mapped = HighlightMarkup.backMapHighlights(spans: spans, rawSegments: raw, candidateIDs: ids)
            await MainActor.run {
                guard owner.session.id == sessionID else { return }
                for i in owner.session.segments.indices where idSet.contains(owner.session.segments[i].id) {
                    let nextLevel = mapped[owner.session.segments[i].id]
                    if owner.session.segments[i].highlightLevel != nextLevel {
                        owner.session.segments[i].highlightLevel = nextLevel
                    }
                }
            }
        }
    }

    /// Manually sets / replaces / clears (`level == nil`) the highlight of one sentence of a block.
    func toggleBlockSentenceHighlight(blockId: UUID, sentenceIndex: Int, level: HighlightLevel?) {
        guard let idx = session.cleanedBlocks.firstIndex(where: { $0.id == blockId }) else { return }
        let scheme = chunkingConfig.highlightColorScheme
        let updated = HighlightMarkup.toggleSentenceHighlight(
            in: session.cleanedBlocks[idx].text,
            sentenceIndex: sentenceIndex,
            level: level,
            boldLevel: highlightBoldLevel,
            preferBold: scheme != .twoTier
        )
        guard updated != session.cleanedBlocks[idx].text else { return }
        session.cleanedBlocks[idx].text = updated
        backMapHighlightsForBlock(session.cleanedBlocks[idx])
        saveNow()
    }

    // MARK: - Meeting minutes consolidation (#10, slot 2)

    /// Lets the deep drafting model (slot 2) restructure, deduplicate and consolidate the meeting minutes.
    func consolidateMeetingMinutesNow() {
        guard !isGeneratingDraft else {
            errorBanner = "正在整理或撰稿，请等待完成或先停止。"
            return
        }
        guard ensureWriterReady(silent: false, slots: [finalDraftSlot]) else { return }
        let existing = session.outputsByMode[WritingMode.meetingMinutes.rawValue] ?? ""
        guard !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            errorBanner = "还没有会议纪要可归并，请先生成或开启实时更新。"
            return
        }
        guard !session.cleanedBlocks.isEmpty else {
            errorBanner = "没有已整理的笔记内容可供归并，请先整理全文。"
            return
        }
        beginJob(status: "正在由深度模型归并会议纪要…")
        let sessionID = session.id
        let owner = self
        writerTask = Task {
            let ok = await owner.performConsolidation(sessionID: sessionID, isAuto: false)
            owner.endJob(succeeded: ok, cancelled: owner.userCancelledWriter)
            owner.runPendingFlushIfNeeded(afterSuccess: ok)
        }
    }

    /// Runs the consolidation call inside an already-begun writer job. Restores the old minutes on failure/cancel.
    private func performConsolidation(sessionID: UUID, isAuto: Bool) async -> Bool {
        guard session.id == sessionID else { return false }
        let mode = WritingMode.meetingMinutes
        let existing = session.outputsByMode[mode.rawValue] ?? ""
        guard !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let blocks = session.cleanedBlocks
        let glossary = session.sessionGlossaryTerms
        let config = chunkingConfig
        let slot = finalDraftSlot
        let cid = session.minutesConversationId
        let pipeline = self.pipeline
        let owner = self
        blocksSinceLastMinutesConsolidation = 0
        do {
            let r = try await pipeline.consolidateMeetingMinutes(
                existingMinutes: existing, cleanedBlocks: blocks, config: config, sessionGlossary: glossary,
                slot: slot, conversationId: cid,
                onPartial: { partial in
                    hopToMain {
                        guard owner.session.id == sessionID,
                              !partial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                        owner.setOutput(partial, for: mode)
                    }
                })
            guard session.id == sessionID else { return false }
            if r.minutes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                setOutput(existing, for: mode)
                if !userCancelledWriter {
                    errorBanner = "会议纪要归并失败：返回为空"
                    lastFailedRetryAction = { [weak self] in self?.consolidateMeetingMinutesNow() }
                }
                return false
            }
            setOutput(r.minutes, for: mode)
            if let c = r.conversationId { session.minutesConversationId = c }
            return true
        } catch {
            if session.id == sessionID {
                setOutput(existing, for: mode)
                if !(userCancelledWriter || error is CancellationError) {
                    errorBanner = "会议纪要归并失败：\(error.localizedDescription)"
                    lastFailedRetryAction = { [weak self] in self?.consolidateMeetingMinutesNow() }
                }
            }
            return false
        }
    }

    func setCleaningStyle(_ style: CleaningStyle) {
        session.cleaningStyle = style
    }

    func addSessionGlossaryTerm(_ term: String) {
        let t = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !session.sessionGlossaryTerms.contains(t) else { return }
        session.sessionGlossaryTerms.append(t)
    }

    func removeSessionGlossaryTerm(_ term: String) {
        session.sessionGlossaryTerms.removeAll { $0 == term }
    }

    /// One term per line.
    func setSessionGlossary(text: String) {
        var seen = Set<String>()
        let terms = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        if terms != session.sessionGlossaryTerms { session.sessionGlossaryTerms = terms }
    }

    // MARK: - Audio replay (multi-track aware)

    var hasPlayableAudio: Bool {
        if session.audioTracks.contains(where: { !$0.filePath.isEmpty && FileManager.default.fileExists(atPath: $0.filePath) }) {
            return true
        }
        guard let path = session.audioFilePath else { return false }
        return FileManager.default.fileExists(atPath: path)
    }

    func playAudio(at seconds: TimeInterval) {
        guard let target = TimelineMerger.resolvePlaybackTarget(
            sessionTime: seconds,
            tracks: session.audioTracks,
            fallbackPath: session.audioFilePath
        ) else {
            errorBanner = "这条笔记没有可回放的音频。"
            return
        }
        guard FileManager.default.fileExists(atPath: target.url.path) else {
            errorBanner = "音频文件不存在或已被移动：\(target.url.lastPathComponent)"
            return
        }
        if isRecording, target.url.path == Self.recordingURL(for: session.id).path {
            errorBanner = "实时段正在记录，停止后可回放（前置录音段现在即可点击回放）。"
            return
        }
        playback.play(url: target.url, at: max(0, target.localTime))
    }

    // MARK: - Persistence

    private func scheduleAutosave() {
        guard autosaveTask == nil else { return }
        autosaveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, !Task.isCancelled else { return }
            self.autosaveTask = nil
            self.saveNow()
        }
    }

    func saveNow() {
        autosaveTask?.cancel()
        autosaveTask = nil
        guard sessionHasContent else { return }
        suppressSessionObserver = true
        session.updatedAt = Date()
        suppressSessionObserver = false
        do {
            try store.save(session)
        } catch {
            errorBanner = "保存笔记失败：\(error.localizedDescription)"
            return
        }
        if let idx = history.firstIndex(where: { $0.id == session.id }) {
            history[idx] = session
        } else {
            history.append(session)
        }
        history.sort { $0.updatedAt > $1.updatedAt }
    }

    // MARK: - Output

    func copyDraftToClipboard() {
        let text = session.draftMarkdown
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func copyReadableNotesToClipboard(includeTimestamps: Bool = false) {
        let text = SessionStore.exportReadableMarkdown(session: session, includeTimestamps: includeTimestamps)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func exportReadableNotesMarkdown(includeTimestamps: Bool = false) {
        let text = SessionStore.exportReadableMarkdown(session: session, includeTimestamps: includeTimestamps)
        presentSaveMarkdownPanel(title: "导出整理笔记", suffix: "_整理笔记", content: text)
    }

    func exportRawTranscriptMarkdown() {
        let text = SessionStore.exportRawTranscriptMarkdown(session: session)
        presentSaveMarkdownPanel(title: "导出逐字原稿", suffix: "_逐字原稿", content: text)
    }

    func exportMarkdown() {
        exportMarkdown(includeTranscript: exportIncludeTranscript, includeReadable: exportIncludeReadable)
    }

    func exportMarkdown(includeTranscript: Bool, includeReadable: Bool) {
        let text = SessionStore.exportMarkdown(session: session, includeTranscript: includeTranscript,
                                               includeReadable: includeReadable)
        presentSaveMarkdownPanel(title: "导出文稿", suffix: "", content: text)
    }

    private func presentSaveMarkdownPanel(title: String, suffix: String, content: String) {
        let panel = NSSavePanel()
        panel.title = title
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.canCreateDirectories = true
        let safeTitle = (session.title.isEmpty ? Self.defaultSessionTitle : session.title)
            .replacingOccurrences(of: "/", with: "-")
        panel.nameFieldStringValue = "\(safeTitle)\(suffix).md"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            errorBanner = "导出失败：\(error.localizedDescription)"
        }
    }

    func showMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        for w in NSApp.windows where w.canBecomeMain { w.makeKeyAndOrderFront(nil) }
    }
}
