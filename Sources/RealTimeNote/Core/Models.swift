import Foundation

// MARK: - Audio

enum AudioSourceMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case microphone, systemAudio, mixed
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .microphone: return "麦克风"
        case .systemAudio: return "系统音频"
        case .mixed: return "麦克风 + 系统音频"
        }
    }
}

enum AudioChannelTag: String, Codable, CaseIterable, Sendable {
    case microphone, systemAudio, file
    var displayTag: String {
        switch self {
        case .microphone: return "[麦克风]"
        case .systemAudio: return "[系统音频]"
        case .file: return "[文件]"
        }
    }
}

enum ASREngineKind: String, Codable, CaseIterable, Sendable, Identifiable {
    case speechAnalyzer, whisperKit
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .speechAnalyzer: return "系统原生 SpeechAnalyzer（极速）"
        case .whisperKit: return "WhisperKit（高精度 / 中英混说）"
        }
    }
    var detail: String {
        switch self {
        case .speechAnalyzer: return "macOS 26 原生，零模型下载，ANE 加速，亚秒级延迟"
        case .whisperKit: return "开源 CoreML Whisper，精度高，支持中英混说，需下载模型"
        }
    }
}

enum ASRLanguageOption: String, Codable, CaseIterable, Sendable, Identifiable {
    case chinese, auto, english
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .chinese: return "中文（普通话）"
        case .auto: return "自动 / 中英混说"
        case .english: return "English"
        }
    }
    /// Locale used for SpeechAnalyzer. `.auto` falls back to zh-CN.
    var locale: Locale {
        switch self {
        case .chinese, .auto: return Locale(identifier: "zh-CN")
        case .english: return Locale(identifier: "en-US")
        }
    }
    /// Language code for Whisper; nil lets Whisper auto-detect.
    var whisperLanguageCode: String? {
        switch self {
        case .chinese: return "zh"
        case .auto: return nil
        case .english: return "en"
        }
    }
}

struct AudioChunk: Sendable {
    var samples: [Float]
    var sampleRate: Double
    var channel: AudioChannelTag
    var timestamp: TimeInterval
    init(samples: [Float], sampleRate: Double = 16000, channel: AudioChannelTag, timestamp: TimeInterval) {
        self.samples = samples
        self.sampleRate = sampleRate
        self.channel = channel
        self.timestamp = timestamp
    }
}

// MARK: - Transcript

enum HighlightLevel: String, Codable, Sendable, Equatable {
    case yellow, red
}

enum HighlightColorScheme: String, Codable, CaseIterable, Sendable, Identifiable {
    case yellow, red, twoTier
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .yellow: return "标黄（荧光黄底纹）"
        case .red: return "标红（醒目红字/淡红底纹）"
        case .twoTier: return "双色分级（黄=数据/观点，红=结论/金句/待办）"
        }
    }
}

struct TranscriptSegment: Identifiable, Codable, Sendable, Equatable {
    var id: UUID
    var startTime: TimeInterval
    var endTime: TimeInterval
    var text: String
    var isFinal: Bool
    var channel: AudioChannelTag
    var isSentToWriter: Bool
    var createdAt: Date
    /// Best-effort (approximate) back-mapped highlight from layer-2 cleaned blocks.
    var highlightLevel: HighlightLevel? = nil
    /// Audio source track this segment came from (nil = legacy / live).
    var sourceTrackID: UUID? = nil

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        startTime = try c.decode(TimeInterval.self, forKey: .startTime)
        endTime = try c.decode(TimeInterval.self, forKey: .endTime)
        text = try c.decode(String.self, forKey: .text)
        isFinal = try c.decodeIfPresent(Bool.self, forKey: .isFinal) ?? true
        channel = try c.decodeIfPresent(AudioChannelTag.self, forKey: .channel) ?? .file
        isSentToWriter = try c.decodeIfPresent(Bool.self, forKey: .isSentToWriter) ?? false
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        highlightLevel = try c.decodeIfPresent(HighlightLevel.self, forKey: .highlightLevel)
        sourceTrackID = try c.decodeIfPresent(UUID.self, forKey: .sourceTrackID)
    }

    init(id: UUID = UUID(), startTime: TimeInterval, endTime: TimeInterval, text: String,
         isFinal: Bool, channel: AudioChannelTag, isSentToWriter: Bool = false, createdAt: Date = Date(),
         highlightLevel: HighlightLevel? = nil, sourceTrackID: UUID? = nil) {
        self.id = id
        self.startTime = startTime
        self.endTime = endTime
        self.text = text
        self.isFinal = isFinal
        self.channel = channel
        self.isSentToWriter = isSentToWriter
        self.createdAt = createdAt
        self.highlightLevel = highlightLevel
        self.sourceTrackID = sourceTrackID
    }
}

// MARK: - Writing

/// Layer-3 output styles generated from the cleaned (layer-2) content.
enum WritingMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case meetingMinutes, newsArticle, deepSummary, polishTranscript, interviewTranscript, custom
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .meetingMinutes: return "会议纪要"
        case .newsArticle: return "新闻通稿"
        case .deepSummary: return "深度总结"
        case .polishTranscript: return "完整润色稿"
        case .interviewTranscript: return "采访实录"
        case .custom: return "自定义"
        }
    }

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        if raw == "keyPoints" { self = .deepSummary; return }   // legacy value
        self = WritingMode(rawValue: raw) ?? .custom
    }
}

/// Layer-2 cleaning style.
enum CleaningStyle: String, Codable, CaseIterable, Sendable, Identifiable {
    case conciseReadable   // 精简可读会议内容
    case faithfulPolished  // 保真圆润发言稿
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .conciseReadable: return "精简可读"
        case .faithfulPolished: return "保真圆润"
        }
    }
}

/// Layer-2 unit: one washed (de-filler'd) block produced from one chunk of raw segments.
struct CleanedBlock: Identifiable, Codable, Sendable, Equatable {
    var id: UUID = UUID()
    var startTime: TimeInterval
    var endTime: TimeInterval
    var topic: String?
    var text: String
    var sourceSegmentIDs: [UUID]
    var style: CleaningStyle
    var createdAt: Date = Date()
    /// Audio source track this block came from (nil = legacy / live).
    var sourceTrackID: UUID? = nil
    init(id: UUID = UUID(), startTime: TimeInterval, endTime: TimeInterval, topic: String? = nil,
         text: String, sourceSegmentIDs: [UUID], style: CleaningStyle, createdAt: Date = Date(),
         sourceTrackID: UUID? = nil) {
        self.id = id; self.startTime = startTime; self.endTime = endTime; self.topic = topic
        self.text = text; self.sourceSegmentIDs = sourceSegmentIDs; self.style = style; self.createdAt = createdAt
        self.sourceTrackID = sourceTrackID
    }
}

// MARK: - Multi-source timeline (continuation / catch-up mode)

enum AudioSourceTrackKind: String, Codable, Sendable, Equatable {
    case backfillFile, liveRecording
}

enum BackfillTrackStatus: String, Codable, Sendable, Equatable {
    case queued, transcribing, washing, summarizing, completed, failed
    var displayName: String {
        switch self {
        case .queued: return "排队中"
        case .transcribing: return "转写中"
        case .washing: return "洗稿中"
        case .summarizing: return "提炼前情"
        case .completed: return "已完成"
        case .failed: return "失败"
        }
    }
}

/// One ordered audio source on the session timeline: [前置录音 1] → [前置录音 2] → [实时接续段].
struct AudioSourceTrack: Identifiable, Codable, Sendable, Equatable {
    var id: UUID
    var kind: AudioSourceTrackKind
    var displayName: String
    var filePath: String
    var duration: TimeInterval
    var timelineOffset: TimeInterval
    var status: BackfillTrackStatus
    var progress: Double
    var summaryText: String
    var errorMessage: String?

    init(id: UUID = UUID(), kind: AudioSourceTrackKind, displayName: String, filePath: String,
         duration: TimeInterval = 0, timelineOffset: TimeInterval = 0,
         status: BackfillTrackStatus = .queued, progress: Double = 0,
         summaryText: String = "", errorMessage: String? = nil) {
        self.id = id; self.kind = kind; self.displayName = displayName; self.filePath = filePath
        self.duration = duration; self.timelineOffset = timelineOffset; self.status = status
        self.progress = progress; self.summaryText = summaryText; self.errorMessage = errorMessage
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        kind = try c.decodeIfPresent(AudioSourceTrackKind.self, forKey: .kind) ?? .backfillFile
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? ""
        filePath = try c.decodeIfPresent(String.self, forKey: .filePath) ?? ""
        duration = try c.decodeIfPresent(TimeInterval.self, forKey: .duration) ?? 0
        timelineOffset = try c.decodeIfPresent(TimeInterval.self, forKey: .timelineOffset) ?? 0
        status = try c.decodeIfPresent(BackfillTrackStatus.self, forKey: .status) ?? .completed
        progress = try c.decodeIfPresent(Double.self, forKey: .progress) ?? 0
        summaryText = try c.decodeIfPresent(String.self, forKey: .summaryText) ?? ""
        errorMessage = try c.decodeIfPresent(String.self, forKey: .errorMessage)
    }
}

enum WritingTriggerMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case realtimeIncremental, manualAndFinal, hybrid
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .realtimeIncremental: return "实时滚动增量改写"
        case .manualAndFinal: return "手动 / 完成后一键生成"
        case .hybrid: return "两者结合"
        }
    }
}

struct WritingTemplate: Identifiable, Codable, Sendable, Equatable {
    var id: UUID
    var mode: WritingMode
    var name: String
    var systemPrompt: String
    var incrementalPrompt: String
    var finalPassPrompt: String
    var isBuiltIn: Bool

    init(id: UUID = UUID(), mode: WritingMode, name: String, systemPrompt: String,
         incrementalPrompt: String, finalPassPrompt: String, isBuiltIn: Bool = false) {
        self.id = id
        self.mode = mode
        self.name = name
        self.systemPrompt = systemPrompt
        self.incrementalPrompt = incrementalPrompt
        self.finalPassPrompt = finalPassPrompt
        self.isBuiltIn = isBuiltIn
    }
}

struct ChunkingConfig: Codable, Sendable, Equatable {
    var minCharsToSend: Int = 180
    var silencePauseSeconds: Double = 4.0
    var minCharsOnPause: Int = 60
    var longTextSegmentChars: Int = 4500
    var longTextOverlapChars: Int = 300
    var glossaryTerms: [String] = []
    /// Layer-2 system prompts (user-editable).
    var cleaningSystemPromptConcise: String = ChunkingConfig.defaultCleaningPromptConcise
    var cleaningSystemPromptFaithful: String = ChunkingConfig.defaultCleaningPromptFaithful
    /// When the active layer-3 mode is 会议纪要, merge every new cleaned block into the structured minutes live.
    var liveMergeMeetingMinutes: Bool = true
    /// Live key-sentence highlighting (markers ==..== yellow / !!..!! red embedded in layer-2 text).
    var enableLiveHighlight: Bool = false
    var highlightColorScheme: HighlightColorScheme = .twoTier
    /// Every N newly washed blocks, a non-strong live slot triggers a strong-model minutes consolidation (0 = manual only).
    var minutesConsolidateEveryNBlocks: Int = 6
    /// Decouple wash and highlight for small models (rule-based fallback). `.tiny` always decouples.
    var decoupleHighlightForSmallModels: Bool = true

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ChunkingConfig()
        minCharsToSend = try c.decodeIfPresent(Int.self, forKey: .minCharsToSend) ?? d.minCharsToSend
        silencePauseSeconds = try c.decodeIfPresent(Double.self, forKey: .silencePauseSeconds) ?? d.silencePauseSeconds
        minCharsOnPause = try c.decodeIfPresent(Int.self, forKey: .minCharsOnPause) ?? d.minCharsOnPause
        longTextSegmentChars = try c.decodeIfPresent(Int.self, forKey: .longTextSegmentChars) ?? d.longTextSegmentChars
        longTextOverlapChars = try c.decodeIfPresent(Int.self, forKey: .longTextOverlapChars) ?? d.longTextOverlapChars
        glossaryTerms = try c.decodeIfPresent([String].self, forKey: .glossaryTerms) ?? d.glossaryTerms
        cleaningSystemPromptConcise = try c.decodeIfPresent(String.self, forKey: .cleaningSystemPromptConcise) ?? d.cleaningSystemPromptConcise
        cleaningSystemPromptFaithful = try c.decodeIfPresent(String.self, forKey: .cleaningSystemPromptFaithful) ?? d.cleaningSystemPromptFaithful
        liveMergeMeetingMinutes = try c.decodeIfPresent(Bool.self, forKey: .liveMergeMeetingMinutes) ?? d.liveMergeMeetingMinutes
        enableLiveHighlight = try c.decodeIfPresent(Bool.self, forKey: .enableLiveHighlight) ?? d.enableLiveHighlight
        highlightColorScheme = try c.decodeIfPresent(HighlightColorScheme.self, forKey: .highlightColorScheme) ?? d.highlightColorScheme
        minutesConsolidateEveryNBlocks = try c.decodeIfPresent(Int.self, forKey: .minutesConsolidateEveryNBlocks) ?? d.minutesConsolidateEveryNBlocks
        decoupleHighlightForSmallModels = try c.decodeIfPresent(Bool.self, forKey: .decoupleHighlightForSmallModels) ?? d.decoupleHighlightForSmallModels
    }

    static let defaultCleaningPromptConcise = """
你是一名资深会议速记编辑。下面是语音转写的原始发言，含大量口语冗余。请将其改写为【精简可读的会议内容】：
1. 直接删除寒暄客套、问候感谢、口水填充词（呃、嗯、那个、就是说、然后呢、对吧等）、车轱辘话、重复铺垫与无信息的过渡语。
2. 保留全部实质信息：观点、事实、数据、人名、机构名、时间、结论、分歧；不得编造原文没有的内容，不得改变原意。
3. 压缩冗长表述，改写成干净、直奔主题的书面语；按话题分段，每段只讲一件事。
4. 修正明显的同音错别字与断句错误；专有名词以「术语表」为准。
5. 若本段出现明显的话题切换，第一行以「【话题】简短标题」开头，随后另起一行写正文；否则直接写正文。
"""

    static let defaultCleaningPromptFaithful = """
你是一名资深速记整理编辑。下面是语音转写的原始发言。请将其整理成【保真圆润的发言稿】：
1. 严格保持原发言的观点顺序、语气和细节，不总结、不删减实质内容、不添加原文没有的信息。
2. 只去掉口水填充词（呃、嗯、那个、就是说等）、结巴重复与明显的口误，把口语顺成通顺流畅的书面句子。
3. 合理断句与分段；修正明显的同音错别字，专有名词以「术语表」为准。
4. 若本段出现明显的话题切换，第一行以「【话题】简短标题」开头，随后另起一行写正文；否则直接写正文。
"""
}

struct MediaTranscriptionProgress: Sendable {
    var fractionCompleted: Double
    var processedSeconds: TimeInterval
    var totalSeconds: TimeInterval
    var statusMessage: String
    init(fractionCompleted: Double, processedSeconds: TimeInterval = 0, totalSeconds: TimeInterval = 0, statusMessage: String = "") {
        self.fractionCompleted = fractionCompleted
        self.processedSeconds = processedSeconds
        self.totalSeconds = totalSeconds
        self.statusMessage = statusMessage
    }
}

struct WhisperModelInfo: Identifiable, Sendable, Equatable {
    var id: String
    var displayName: String
    var sizeHint: String
    var isDownloaded: Bool
    init(id: String, displayName: String, sizeHint: String, isDownloaded: Bool = false) {
        self.id = id
        self.displayName = displayName
        self.sizeHint = sizeHint
        self.isDownloaded = isDownloaded
    }
}

// MARK: - Antigravity

struct AgyStatus: Sendable, Equatable {
    var isInstalled: Bool
    var binaryPath: String?
    var version: String?
    var isAuthenticated: Bool
    var availableModels: [String]
    var errorMessage: String?
    init(isInstalled: Bool = false, binaryPath: String? = nil, version: String? = nil,
         isAuthenticated: Bool = false, availableModels: [String] = [], errorMessage: String? = nil) {
        self.isInstalled = isInstalled
        self.binaryPath = binaryPath
        self.version = version
        self.isAuthenticated = isAuthenticated
        self.availableModels = availableModels
        self.errorMessage = errorMessage
    }
}

enum AgyStreamEvent: Sendable {
    case started(conversationId: String?)
    case textDelta(String)
    case completed(fullText: String, conversationId: String?)
    case error(String)
}

// MARK: - Drafting backends & model slots

enum DraftingBackendKind: String, Codable, CaseIterable, Sendable, Identifiable {
    case antigravity, localModelPath, openAICompatible
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .antigravity: return "Antigravity (agy)"
        case .localModelPath: return "自定义本地路径"
        case .openAICompatible: return "OpenAI 兼容服务"
        }
    }
}

enum LocalModelFormat: String, Sendable, Equatable {
    case gguf, mlxDirectory, unknown
    var displayName: String {
        switch self {
        case .gguf: return "GGUF"
        case .mlxDirectory: return "MLX 目录"
        case .unknown: return "未识别"
        }
    }
}

enum ModelCapabilityTier: String, Codable, CaseIterable, Sendable, Identifiable {
    case auto, strong, small, tiny
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .auto: return "自动识别"
        case .strong: return "强模型（Antigravity / 14B+）"
        case .small: return "轻量小模型（7B–9B）"
        case .tiny: return "极小模型（3B–4B，洗稿/高亮解耦）"
        }
    }
}

struct DraftingSlotConfig: Codable, Sendable, Equatable {
    var backend: DraftingBackendKind = .antigravity
    var agyModel: String = "gemini-4-neon-high"
    var localModelPath: String = ""
    var customRuntimeBinaryPath: String = ""
    var baseURL: String = "http://127.0.0.1:11434/v1"
    var openAIModel: String = ""
    var apiKey: String = ""
    /// Manual override of the model capability class; `.auto` infers it (see `effectiveTier`).
    var capabilityTier: ModelCapabilityTier = .auto

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = DraftingSlotConfig()
        backend = try c.decodeIfPresent(DraftingBackendKind.self, forKey: .backend) ?? d.backend
        agyModel = try c.decodeIfPresent(String.self, forKey: .agyModel) ?? d.agyModel
        localModelPath = try c.decodeIfPresent(String.self, forKey: .localModelPath) ?? d.localModelPath
        customRuntimeBinaryPath = try c.decodeIfPresent(String.self, forKey: .customRuntimeBinaryPath) ?? d.customRuntimeBinaryPath
        baseURL = try c.decodeIfPresent(String.self, forKey: .baseURL) ?? d.baseURL
        openAIModel = try c.decodeIfPresent(String.self, forKey: .openAIModel) ?? d.openAIModel
        apiKey = try c.decodeIfPresent(String.self, forKey: .apiKey) ?? d.apiKey
        capabilityTier = try c.decodeIfPresent(ModelCapabilityTier.self, forKey: .capabilityTier) ?? d.capabilityTier
    }

    /// Resolved capability class: manual override, else agy => strong, else inferred from the model name/path
    /// (parameter count like `3b`/`7b`/`14b` first, then keywords; default `.small`).
    var effectiveTier: ModelCapabilityTier {
        if capabilityTier != .auto { return capabilityTier }
        if backend == .antigravity { return .strong }
        let name = (backend == .localModelPath ? localModelPath : openAIModel).lowercased()
        if let re = try? NSRegularExpression(pattern: #"(?<![\d.])(\d+(?:\.\d+)?)b(?![a-z])"#),
           let m = re.firstMatch(in: name, range: NSRange(location: 0, length: (name as NSString).length)),
           m.numberOfRanges > 1,
           let size = Double((name as NSString).substring(with: m.range(at: 1))) {
            if size >= 14 { return .strong }
            if size <= 4.5 { return .tiny }
            return .small
        }
        let strong = ["opus", "sonnet", "neon", "carbon", "gpt-4", "gpt-5", "deepseek-r1", "deepseek-v3", "gemini", "claude"]
        let tiny = ["tiny", "nano", "mini"]
        if tiny.contains(where: { name.contains($0) }) { return .tiny }
        if strong.contains(where: { name.contains($0) }) { return .strong }
        return .small
    }

    var isStrongModel: Bool { effectiveTier == .strong }

    static let defaultChunkSummarySlot: DraftingSlotConfig = {
        var c = DraftingSlotConfig(); c.agyModel = "gemini-4-hydrogen-high"; return c
    }()
    static let defaultFinalDraftSlot: DraftingSlotConfig = {
        var c = DraftingSlotConfig(); c.agyModel = "gemini-4-neon-high"; return c
    }()

    /// Compact label for toolbar / badges.
    var displayLabel: String {
        switch backend {
        case .antigravity: return "agy · \(agyModel)"
        case .localModelPath:
            let name = (localModelPath as NSString).lastPathComponent
            return "本地 · \(name.isEmpty ? "未选择" : name)"
        case .openAICompatible:
            return "API · \(openAIModel.isEmpty ? "未选模型" : openAIModel)"
        }
    }
}

struct DraftingRequest: Sendable {
    var systemPrompt: String
    var userPrompt: String
    var conversationId: String?
    init(systemPrompt: String, userPrompt: String, conversationId: String? = nil) {
        self.systemPrompt = systemPrompt
        self.userPrompt = userPrompt
        self.conversationId = conversationId
    }
}

struct LocalRuntimeStatus: Sendable, Equatable {
    var llamaServerPath: String?
    var mlxServerCommand: String?
    init(llamaServerPath: String? = nil, mlxServerCommand: String? = nil) {
        self.llamaServerPath = llamaServerPath
        self.mlxServerCommand = mlxServerCommand
    }
}

// MARK: - Session

struct NoteSession: Identifiable, Codable, Sendable, Equatable {
    var id: UUID
    var title: String
    var createdAt: Date
    var updatedAt: Date
    var sourceDescription: String
    var segments: [TranscriptSegment]
    var draftMarkdown: String
    var agyConversationId: String?
    var writingMode: WritingMode
    var engineKind: ASREngineKind
    // Layer 2: washed, readable blocks (append-only per chunk).
    var cleanedBlocks: [CleanedBlock] = []
    // Layer 3: cached output per WritingMode.rawValue (draftMarkdown mirrors the active mode's output).
    var outputsByMode: [String: String] = [:]
    var cleaningStyle: CleaningStyle = .conciseReadable
    /// Live recording WAV or imported media file, used for timestamp replay.
    var audioFilePath: String? = nil
    var sessionGlossaryTerms: [String] = []
    var minutesConversationId: String? = nil
    /// Ordered audio sources: backfill files first, live continuation last.
    var audioTracks: [AudioSourceTrack] = []
    /// Running summary of earlier (backfilled) content, fed into live wash / minutes prompts as background.
    var priorContextSummary: String = ""
    var backfillAllCompletedBannerPending: Bool = false

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "新笔记"
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        sourceDescription = try c.decodeIfPresent(String.self, forKey: .sourceDescription) ?? ""
        segments = try c.decodeIfPresent([TranscriptSegment].self, forKey: .segments) ?? []
        draftMarkdown = try c.decodeIfPresent(String.self, forKey: .draftMarkdown) ?? ""
        agyConversationId = try c.decodeIfPresent(String.self, forKey: .agyConversationId)
        writingMode = try c.decodeIfPresent(WritingMode.self, forKey: .writingMode) ?? .newsArticle
        engineKind = try c.decodeIfPresent(ASREngineKind.self, forKey: .engineKind) ?? .speechAnalyzer
        cleanedBlocks = try c.decodeIfPresent([CleanedBlock].self, forKey: .cleanedBlocks) ?? []
        outputsByMode = try c.decodeIfPresent([String: String].self, forKey: .outputsByMode) ?? [:]
        cleaningStyle = try c.decodeIfPresent(CleaningStyle.self, forKey: .cleaningStyle) ?? .conciseReadable
        audioFilePath = try c.decodeIfPresent(String.self, forKey: .audioFilePath)
        sessionGlossaryTerms = try c.decodeIfPresent([String].self, forKey: .sessionGlossaryTerms) ?? []
        minutesConversationId = try c.decodeIfPresent(String.self, forKey: .minutesConversationId)
        audioTracks = try c.decodeIfPresent([AudioSourceTrack].self, forKey: .audioTracks) ?? []
        priorContextSummary = try c.decodeIfPresent(String.self, forKey: .priorContextSummary) ?? ""
        backfillAllCompletedBannerPending = try c.decodeIfPresent(Bool.self, forKey: .backfillAllCompletedBannerPending) ?? false
    }

    init(id: UUID = UUID(), title: String = "新笔记", createdAt: Date = Date(), updatedAt: Date = Date(),
         sourceDescription: String = "", segments: [TranscriptSegment] = [], draftMarkdown: String = "",
         agyConversationId: String? = nil, writingMode: WritingMode = .newsArticle,
         engineKind: ASREngineKind = .speechAnalyzer) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.sourceDescription = sourceDescription
        self.segments = segments
        self.draftMarkdown = draftMarkdown
        self.agyConversationId = agyConversationId
        self.writingMode = writingMode
        self.engineKind = engineKind
    }
}
