import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        @Bindable var state = state
        TabView(selection: $state.settingsTab) {
            GeneralAndSpeechSettingsTab()
                .tabItem { Label("通用与语音", systemImage: "waveform") }
                .tag("general")

            AIModelsSettingsTab()
                .tabItem { Label("AI 模型", systemImage: "sparkles") }
                .tag("models")

            ReadingAndGlossarySettingsTab()
                .tabItem { Label("阅读与词表", systemImage: "highlighter") }
                .tag("reading")

            WritingTemplatesSettingsTab()
                .tabItem { Label("写作模板", systemImage: "doc.text") }
                .tag("templates")

            AboutSettingsTab()
                .tabItem { Label("关于", systemImage: "info.circle") }
                .tag("about")
        }
        .frame(width: 780, height: 640)
    }
}

// MARK: - Tab 1: 通用与语音

private struct GeneralAndSpeechSettingsTab: View {
    @Environment(AppState.self) private var state
    @State private var speechReady: (ready: Bool, detail: String)?
    @State private var micGranted = AudioCaptureManager.microphonePermissionGranted()
    @State private var screenGranted = AudioCaptureManager.hasScreenRecordingPermission()
    @State private var showDiagnostics = false

    private var allPermissionsReady: Bool {
        micGranted && screenGranted && (speechReady?.ready ?? true)
    }

    var body: some View {
        @Bindable var state = state
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // Voice engine cards
                VStack(alignment: .leading, spacing: 10) {
                    Text("语音识别引擎")
                        .font(.headline)

                    HStack(alignment: .top, spacing: 12) {
                        engineCard(
                            kind: .speechAnalyzer,
                            title: "系统原生 SpeechAnalyzer",
                            badge: "极速 · 零下载",
                            detail: ASREngineKind.speechAnalyzer.detail
                        ) {
                            HStack(spacing: 6) {
                                Image(systemName: (speechReady?.ready ?? false) ? "checkmark.circle.fill" : "exclamationmark.circle")
                                    .foregroundStyle((speechReady?.ready ?? false) ? .green : .orange)
                                    .font(.caption)
                                Text(speechReady?.detail ?? "正在检查…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                if speechReady?.ready == false {
                                    Button("准备资产") {
                                        state.prepareEngine(kind: .speechAnalyzer)
                                    }
                                    .controlSize(.small)
                                    .disabled(state.isPreparingEngine)
                                }
                            }
                        }

                        engineCard(
                            kind: .whisperKit,
                            title: "WhisperKit 高精度",
                            badge: "中英混说",
                            detail: ASREngineKind.whisperKit.detail
                        ) {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 8) {
                                    Picker("模型", selection: $state.selectedWhisperModel) {
                                        ForEach(WhisperKitEngine.catalog) { info in
                                            let downloaded = WhisperKitEngine.isModelDownloaded(info.id)
                                            Text("\(info.displayName) (\(info.sizeHint))\(downloaded ? " · 已下载" : "")")
                                                .tag(info.id)
                                        }
                                    }
                                    .labelsHidden()
                                    .controlSize(.small)
                                    .id("whisper-picker-\(state.modelRevision)")

                                    let downloaded = WhisperKitEngine.isModelDownloaded(state.selectedWhisperModel)
                                    Button(downloaded ? "加载" : "下载") {
                                        state.selectedEngineKind = .whisperKit
                                        state.prepareEngine(kind: .whisperKit)
                                    }
                                    .controlSize(.small)
                                    .disabled(state.isPreparingEngine)
                                }
                            }
                        }
                    }

                    if state.isPreparingEngine {
                        VStack(alignment: .leading, spacing: 4) {
                            ProgressView(value: state.engineProgress)
                                .controlSize(.small)
                            Text(state.engineProgressText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 2)
                    }
                }

                // Import automation
                GroupBox {
                    Toggle("导入音视频文件后自动整理并生成文稿", isOn: $state.autoGenerateAfterImport)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(4)
                }

                // System permissions self-check
                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        if allPermissionsReady {
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                Text("麦克风、语音识别与系统音频权限已就绪")
                                    .font(.callout)
                                Spacer()
                                Button("重新检测") { refreshPermissions() }
                                    .controlSize(.small)
                                    .buttonStyle(.borderless)
                            }
                        } else {
                            HStack {
                                Label("系统权限自检", systemImage: "lock.shield")
                                    .font(.callout.weight(.semibold))
                                Spacer()
                                Button("重新检测") { refreshPermissions() }
                                    .controlSize(.small)
                            }
                            Divider()
                            permissionRow(
                                title: "麦克风",
                                granted: micGranted,
                                requestTitle: "请求权限",
                                request: {
                                    Task { micGranted = await AudioCaptureManager.requestMicrophonePermission() }
                                },
                                openSettings: { openPrivacyPane("Privacy_Microphone") }
                            )
                            permissionRow(
                                title: "系统音频（屏幕录制）",
                                granted: screenGranted,
                                requestTitle: "请求权限",
                                request: { screenGranted = AudioCaptureManager.requestScreenRecordingPermission() },
                                openSettings: { openPrivacyPane("Privacy_ScreenCapture") }
                            )
                            if speechReady?.ready == false {
                                HStack {
                                    Text("系统语音识别资产")
                                    Spacer()
                                    Label("未就绪", systemImage: "exclamationmark.circle.fill")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                    Button("下载语音资产") {
                                        state.prepareEngine(kind: .speechAnalyzer)
                                    }
                                    .controlSize(.small)
                                    .disabled(state.isPreparingEngine)
                                }
                            }
                            Text("授予系统音频（屏幕录制）权限后通常需要重新启动应用才能生效。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(4)
                }

                // Diagnostics DisclosureGroup
                GroupBox {
                    DisclosureGroup("诊断信息", isExpanded: $showDiagnostics) {
                        VStack(alignment: .leading, spacing: 8) {
                            Divider().padding(.vertical, 2)
                            LabeledContent("当前识别引擎", value: state.selectedEngineKind.displayName)
                            LabeledContent("引擎状态", value: state.engineReadyStatus.detail)
                            LabeledContent("最近识别延迟") {
                                if let ms = state.lastLatencyMs {
                                    Text("\(Int(ms.rounded())) ms").monospacedDigit()
                                } else {
                                    Text("暂无记录").foregroundStyle(.secondary)
                                }
                            }
                            LabeledContent("实时整理触发模式") {
                                Picker("触发模式", selection: $state.selectedTriggerMode) {
                                    ForEach(WritingTriggerMode.allCases) { Text($0.displayName).tag($0) }
                                }
                                .labelsHidden()
                                .frame(width: 190)
                            }
                        }
                        .font(.callout)
                        .padding(.top, 4)
                    }
                    .padding(4)
                }
            }
            .padding(20)
        }
        .task(id: state.modelRevision) {
            await refreshSpeechReadiness()
        }
        .onAppear {
            refreshPermissions()
        }
    }

    private func engineCard<Footer: View>(
        kind: ASREngineKind,
        title: String,
        badge: String,
        detail: String,
        @ViewBuilder footer: () -> Footer
    ) -> some View {
        let selected = state.selectedEngineKind == kind
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                Text(title)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(badge)
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.secondary.opacity(0.12)))
                    .foregroundStyle(.secondary)
            }
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Divider()
            footer()
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 132, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(selected ? Color.accentColor.opacity(0.06) : Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.10), lineWidth: selected ? 1.5 : 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .onTapGesture {
            if !state.isRecording { state.selectedEngineKind = kind }
        }
    }

    private func permissionRow(
        title: String,
        granted: Bool,
        requestTitle: String,
        request: @escaping () -> Void,
        openSettings: @escaping () -> Void
    ) -> some View {
        HStack {
            Text(title)
            Spacer()
            Label(granted ? "已授权" : "未授权", systemImage: granted ? "checkmark.circle.fill" : "xmark.circle.fill")
                .font(.caption)
                .foregroundStyle(granted ? .green : .red)
            if !granted {
                Button(requestTitle, action: request).controlSize(.small)
                Button("系统设置", action: openSettings).controlSize(.small)
            }
        }
    }

    private func refreshPermissions() {
        micGranted = AudioCaptureManager.microphonePermissionGranted()
        screenGranted = AudioCaptureManager.hasScreenRecordingPermission()
        Task { await refreshSpeechReadiness() }
    }

    private func refreshSpeechReadiness() async {
        speechReady = await EngineRegistry.shared.engine(for: .speechAnalyzer)
            .checkReadiness(locale: state.selectedLanguage.locale)
    }

    private func openPrivacyPane(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - Tab 2: AI 模型

private struct AIModelsSettingsTab: View {
    @Environment(AppState.self) private var state
    @State private var showAgyModels = false

    var body: some View {
        @Bindable var state = state
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                antigravityStatusRow

                DraftingSlotEditorView(
                    title: "实时整理模型",
                    subtitle: "负责实时分段整理、重点标注与前置补录提炼（单批异常可自动跳过并支持后续一键重试）",
                    slot: $state.chunkSummarySlot
                )

                DraftingSlotEditorView(
                    title: "深度撰稿模型",
                    subtitle: "负责会议纪要归并、新闻稿撰写与终稿审校；任一模型异常时可随时在此切换后直接重试",
                    slot: $state.finalDraftSlot
                )
            }
            .padding(20)
        }
    }

    @ViewBuilder
    private var antigravityStatusRow: some View {
        let s = state.agyStatus
        if s.isInstalled && s.isAuthenticated {
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text("Antigravity (agy\(s.version.map { " \($0)" } ?? "")) 已连接")
                            .font(.callout.weight(.medium))
                        Spacer()
                        if !s.availableModels.isEmpty {
                            Button(showAgyModels ? "收起模型列表" : "查看可用模型 (\(s.availableModels.count))") {
                                withAnimation(.easeInOut(duration: 0.16)) { showAgyModels.toggle() }
                            }
                            .buttonStyle(.borderless)
                            .font(.caption)
                        }
                        Button {
                            state.refreshAgyStatus()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                        .help("刷新连接状态")
                    }

                    if showAgyModels && !s.availableModels.isEmpty {
                        Divider()
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(s.availableModels, id: \.self) { m in
                                Text(m)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
                .padding(4)
            }
        } else {
            GroupBox {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(!state.agyChecked
                             ? "正在检测 Antigravity 连接状态…"
                             : (s.isInstalled ? "Antigravity 尚未登录" : "未检测到 Antigravity CLI (agy)"))
                            .font(.callout.weight(.medium))
                        if let err = s.errorMessage, !err.isEmpty {
                            Text(err).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        } else if !s.isInstalled && state.agyChecked {
                            Text("你也可以在下方直接切换为「自定义本地路径」或「OpenAI 兼容服务」。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if s.isInstalled && !s.isAuthenticated {
                        Button("登录 Antigravity") {
                            AntigravityBridge.openLoginInTerminal()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    Button("重新检测") { state.refreshAgyStatus() }
                        .controlSize(.small)
                }
                .padding(4)
            }
        }
    }
}

struct DraftingSlotEditorView: View {
    let title: String
    let subtitle: String
    @Binding var slot: DraftingSlotConfig

    @Environment(AppState.self) private var state

    private enum TestState: Equatable {
        case idle, testing, success(Int), failure(String)
    }
    @State private var testState: TestState = .idle
    @State private var fetchedModels: [String] = []
    @State private var showAdvanced = false

    private static let presets: [(String, String)] = [
        ("Ollama", "http://127.0.0.1:11434/v1"),
        ("LM Studio", "http://127.0.0.1:1234/v1"),
        ("llama-server", "http://127.0.0.1:8080/v1"),
        ("mlx_lm.server", "http://127.0.0.1:8080/v1"),
    ]

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.headline)
                        Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(tierShortBadge)
                        .font(.caption2)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(slot.isStrongModel ? Color.green.opacity(0.14) : Color.orange.opacity(0.14)))
                        .foregroundStyle(slot.isStrongModel ? Color.green : Color.orange)
                }

                Picker("后端", selection: $slot.backend) {
                    ForEach(DraftingBackendKind.allCases) { Text($0.displayName).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                switch slot.backend {
                case .antigravity: antigravityEditor
                case .localModelPath: localEditor
                case .openAICompatible: openAIEditor
                }

                DisclosureGroup("高级选项", isExpanded: $showAdvanced) {
                    VStack(alignment: .leading, spacing: 10) {
                        Divider()
                        Picker("模型能力分级", selection: $slot.capabilityTier) {
                            ForEach(ModelCapabilityTier.allCases) { tier in
                                Text(tier.displayName).tag(tier)
                            }
                        }
                        Text("当前生效分级：\(slot.effectiveTier.displayName)")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        if slot.backend == .localModelPath {
                            Divider()
                            TextField("自定义运行时路径（可选，留空自动检测）", text: $slot.customRuntimeBinaryPath)
                                .textFieldStyle(.roundedBorder)

                            HStack {
                                Text("本地运行时检测").font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Button {
                                    state.refreshLocalRuntimeStatus()
                                } label: {
                                    Label("重新检测", systemImage: "arrow.clockwise")
                                }
                                .controlSize(.small)
                                .buttonStyle(.borderless)
                            }
                            runtimeRow(name: "llama-server（GGUF）", found: state.localRuntimeStatus.llamaServerPath,
                                       hint: "brew install llama.cpp")
                            runtimeRow(name: "mlx_lm.server（MLX）", found: state.localRuntimeStatus.mlxServerCommand,
                                       hint: "pip3 install mlx-lm")
                        }
                    }
                    .padding(.top, 6)
                }
                .font(.callout)
            }
            .padding(8)
        }
    }

    private var tierShortBadge: String {
        switch slot.effectiveTier {
        case .strong, .auto: return "强模型"
        case .small: return "轻量模型"
        case .tiny: return "极小模型"
        }
    }

    // MARK: Antigravity

    private var agyModelOptions: [String] {
        var models = state.agyStatus.availableModels
        if !slot.agyModel.isEmpty, !models.contains(slot.agyModel) { models.insert(slot.agyModel, at: 0) }
        return models
    }

    private var antigravityEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !agyModelOptions.isEmpty {
                Picker("模型", selection: $slot.agyModel) {
                    ForEach(agyModelOptions, id: \.self) { Text($0).tag($0) }
                }
            }
            TextField("模型名称（可手动输入）", text: $slot.agyModel)
                .textFieldStyle(.roundedBorder)
        }
    }

    // MARK: Local model path

    private var localEditor: some View {
        let format = LocalModelPathProvider.detectModelFormat(at: slot.localModelPath)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("模型路径（.gguf 文件或 MLX 模型目录）", text: $slot.localModelPath)
                    .textFieldStyle(.roundedBorder)
                if !slot.localModelPath.isEmpty {
                    Text(format.displayName)
                        .font(.caption)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Capsule().fill((format == .unknown ? Color.red : Color.green).opacity(0.16)))
                        .foregroundStyle(format == .unknown ? .red : .green)
                }
            }
            HStack {
                Button("选择 .gguf 文件") { chooseModel(directory: false) }
                    .controlSize(.small)
                Button("选择 MLX 模型目录") { chooseModel(directory: true) }
                    .controlSize(.small)
                Spacer()
                Text("首次使用时自动启动本地服务")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func runtimeRow(name: String, found: String?, hint: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: found != nil ? "checkmark.circle.fill" : "xmark.circle")
                .foregroundStyle(found != nil ? .green : .orange)
                .font(.caption)
            Text(name).font(.caption)
            Spacer()
            if let found {
                Text(found)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else {
                Text("安装：\(hint)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    private func chooseModel(directory: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = !directory
        panel.canChooseDirectories = directory
        panel.allowsMultipleSelection = false
        panel.title = directory ? "选择 MLX 模型目录" : "选择 .gguf 模型文件"
        if !directory, let t = UTType(filenameExtension: "gguf") { panel.allowedContentTypes = [t] }
        if panel.runModal() == .OK, let url = panel.url { slot.localModelPath = url.path }
    }

    // MARK: OpenAI compatible

    private var openAIEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("快速预设").font(.caption).foregroundStyle(.secondary)
                ForEach(Self.presets, id: \.0) { preset in
                    Button(preset.0) { slot.baseURL = preset.1 }
                        .controlSize(.small)
                        .help(preset.1)
                }
            }
            TextField("服务地址 Base URL，例如 http://127.0.0.1:11434/v1", text: $slot.baseURL)
                .textFieldStyle(.roundedBorder)
            HStack {
                TextField("模型名称", text: $slot.openAIModel)
                    .textFieldStyle(.roundedBorder)
                if !fetchedModels.isEmpty {
                    Menu("选择已拉取模型") {
                        ForEach(fetchedModels, id: \.self) { m in
                            Button(m) { slot.openAIModel = m }
                        }
                    }
                    .fixedSize()
                }
            }
            SecureField("API Key（本地服务可留空）", text: $slot.apiKey)
                .textFieldStyle(.roundedBorder)
            HStack(spacing: 10) {
                Button("测试连接并拉取模型") { runTest() }
                    .controlSize(.small)
                    .disabled(testState == .testing || slot.baseURL.trimmingCharacters(in: .whitespaces).isEmpty)
                switch testState {
                case .idle: EmptyView()
                case .testing: ProgressView().controlSize(.small)
                case .success(let n):
                    Label("连接成功，共 \(n) 个模型", systemImage: "checkmark.circle.fill")
                        .font(.caption).foregroundStyle(.green)
                case .failure(let msg):
                    Label(msg, systemImage: "xmark.circle.fill")
                        .font(.caption).foregroundStyle(.red)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private func runTest() {
        testState = .testing
        let snapshot = slot
        Task {
            let result = await state.testOpenAIConnection(for: snapshot)
            switch result {
            case .success(let models):
                fetchedModels = models
                testState = .success(models.count)
                if slot.openAIModel.isEmpty, let first = models.first { slot.openAIModel = first }
            case .failure(let error):
                testState = .failure("连接失败：\(error.localizedDescription)")
            }
        }
    }
}

// MARK: - Tab 3: 阅读与词表

private struct ReadingAndGlossarySettingsTab: View {
    @Environment(AppState.self) private var state
    @State private var glossaryText = ""
    @State private var showAdvanced = false

    var body: some View {
        @Bindable var state = state
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // Live Highlighting + Visual Preview Cards
                GroupBox {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle("开启实时重点语句高亮", isOn: $state.chunkingConfig.enableLiveHighlight)
                            .font(.callout.weight(.semibold))

                        Text("整理笔记时自动标出关键数据、结论与待办；也可在阅读画布中悬停任意段落点击高亮图标手动标注，标注结果自动回溯至逐字原稿。")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        HStack(alignment: .top, spacing: 10) {
                            highlightPreviewCard(
                                scheme: .yellow,
                                title: "标黄",
                                subtitle: "荧光黄底纹",
                                sample: "本季度营收==同比增长 32%==，核心产品留存率创新高。",
                                boldLevel: .yellow
                            )
                            highlightPreviewCard(
                                scheme: .red,
                                title: "标红",
                                subtitle: "醒目红字与淡红底纹",
                                sample: "会议最终!!决定下周五前上线 2.0 版本!!，由研发跟进。",
                                boldLevel: .red
                            )
                            highlightPreviewCard(
                                scheme: .twoTier,
                                title: "双色分级",
                                subtitle: "黄=数据/观点 · 红=结论/待办",
                                sample: "转化率==提升 18%==；!!最终拍板下周由市场部落地!!。",
                                boldLevel: .yellow
                            )
                        }
                    }
                    .padding(6)
                }

                // Global Glossary
                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("全局专有名词热词词表（每行一个）")
                            .font(.callout.weight(.semibold))
                        Text("用于纠正人名、机构名、产品名与行业术语。单场笔记的临时热词可在阅读画布右上角「…」菜单中添加，两者自动合并生效。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextEditor(text: $glossaryText)
                            .font(.callout)
                            .frame(height: 110)
                            .padding(4)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.22)))
                            .onChange(of: glossaryText) { _, newValue in
                                state.chunkingConfig.glossaryTerms = newValue
                                    .split(whereSeparator: \.isNewline)
                                    .map { $0.trimmingCharacters(in: .whitespaces) }
                                    .filter { !$0.isEmpty }
                            }
                    }
                    .padding(6)
                }

                // Advanced Chunking & Tiered Minutes Options
                GroupBox {
                    DisclosureGroup("高级选项", isExpanded: $showAdvanced) {
                        VStack(alignment: .leading, spacing: 12) {
                            Divider()
                            Text("分段整理阈值").font(.caption.weight(.semibold)).foregroundStyle(.secondary)

                            Stepper(value: $state.chunkingConfig.minCharsToSend, in: 20...2000, step: 10) {
                                LabeledContent("累计达到字数即自动整理", value: "\(state.chunkingConfig.minCharsToSend) 字")
                            }
                            HStack {
                                Text("说话停顿判定")
                                Spacer()
                                Slider(value: $state.chunkingConfig.silencePauseSeconds, in: 1...20, step: 0.5)
                                    .frame(width: 180)
                                Text(String(format: "%.1f 秒", state.chunkingConfig.silencePauseSeconds))
                                    .monospacedDigit()
                                    .frame(width: 48, alignment: .trailing)
                            }
                            Stepper(value: $state.chunkingConfig.minCharsOnPause, in: 5...500, step: 5) {
                                LabeledContent("停顿触发最少字数", value: "\(state.chunkingConfig.minCharsOnPause) 字")
                            }
                            Stepper(value: $state.chunkingConfig.longTextSegmentChars, in: 1000...20000, step: 500) {
                                LabeledContent("长文分段大小", value: "\(state.chunkingConfig.longTextSegmentChars) 字")
                            }

                            Divider()
                            Text("轻量模型分级协作").font(.caption.weight(.semibold)).foregroundStyle(.secondary)

                            Stepper(value: $state.chunkingConfig.minutesConsolidateEveryNBlocks, in: 0...20, step: 1) {
                                let n = state.chunkingConfig.minutesConsolidateEveryNBlocks
                                LabeledContent("小模型自动请深度模型归并纪要",
                                               value: n == 0 ? "仅手动触发" : "每 \(n) 段触发一次")
                            }
                            Toggle("小模型将整理与重点高亮拆步处理（本地规则兜底）",
                                   isOn: $state.chunkingConfig.decoupleHighlightForSmallModels)
                            Text("当「实时整理模型」选择 3B–9B 本地轻量模型时，系统会自动采用轻量要点追加、定期请深度撰稿模型全局归并会议纪要，并在双色高亮下优雅降级为单色或本地规则标注，避免小模型遗漏信息或输出混乱。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineSpacing(3)
                        }
                        .font(.callout)
                        .padding(.top, 6)
                    }
                    .padding(6)
                }
            }
            .padding(20)
        }
        .onAppear {
            glossaryText = state.chunkingConfig.glossaryTerms.joined(separator: "\n")
        }
    }

    private func highlightPreviewCard(
        scheme: HighlightColorScheme,
        title: String,
        subtitle: String,
        sample: String,
        boldLevel: HighlightLevel
    ) -> some View {
        let selected = state.chunkingConfig.highlightColorScheme == scheme
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.caption)
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                Text(title)
                    .font(.callout.weight(.semibold))
            }
            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(HighlightedText.attributed(sample, scheme: scheme, fontSize: 12.5))
                .font(.system(size: 12.5))
                .lineSpacing(4)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 9)
                .fill(selected ? Color.accentColor.opacity(0.07) : Color(nsColor: .controlBackgroundColor).opacity(0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.10), lineWidth: selected ? 1.5 : 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 9))
        .onTapGesture {
            state.chunkingConfig.highlightColorScheme = scheme
        }
    }
}

// MARK: - Tab 4: 写作模板 (Left/Right Split)

private enum TemplateEditorSelection: Hashable {
    case cleaningStyle(CleaningStyle)
    case writingMode(WritingMode)
}

private struct WritingTemplatesSettingsTab: View {
    @Environment(AppState.self) private var state
    @State private var selection: TemplateEditorSelection = .cleaningStyle(.conciseReadable)

    var body: some View {
        HStack(spacing: 0) {
            // Left list: Layer 2 cleaning styles + Layer 3 writing templates
            List(selection: $selection) {
                Section("整理笔记风格") {
                    ForEach(CleaningStyle.allCases) { style in
                        Label(style.displayName, systemImage: "text.alignleft")
                            .tag(TemplateEditorSelection.cleaningStyle(style))
                    }
                }
                Section("智能文稿模板") {
                    ForEach(WritingMode.allCases) { mode in
                        Label(mode.displayName, systemImage: "doc.text")
                            .tag(TemplateEditorSelection.writingMode(mode))
                    }
                }
            }
            .listStyle(.sidebar)
            .frame(width: 204)

            Divider()

            // Right spacious prompt editor
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch selection {
                    case .cleaningStyle(let style):
                        cleaningStyleEditor(style)
                    case .writingMode(let mode):
                        writingTemplateEditor(mode)
                    }
                }
                .padding(20)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    @ViewBuilder
    private func cleaningStyleEditor(_ style: CleaningStyle) -> some View {
        @Bindable var state = state
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(style.displayName)
                    .font(.headline)
                Text(style == .conciseReadable
                     ? "去除寒暄与冗余，压缩为直奔主题的书面段落"
                     : "保留原发言的观点顺序、语气与细节，仅顺畅语句")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("恢复默认") {
                if style == .conciseReadable {
                    state.chunkingConfig.cleaningSystemPromptConcise = ChunkingConfig.defaultCleaningPromptConcise
                } else {
                    state.chunkingConfig.cleaningSystemPromptFaithful = ChunkingConfig.defaultCleaningPromptFaithful
                }
            }
            .controlSize(.small)
        }

        promptBox(
            title: "整理提示词",
            text: style == .conciseReadable
                ? $state.chunkingConfig.cleaningSystemPromptConcise
                : $state.chunkingConfig.cleaningSystemPromptFaithful,
            height: 360
        )
    }

    @ViewBuilder
    private func writingTemplateEditor(_ mode: WritingMode) -> some View {
        @Bindable var state = state
        if let idx = state.templates.firstIndex(where: { $0.mode == mode }) {
            HStack(spacing: 10) {
                TextField("模板名称", text: $state.templates[idx].name)
                    .textFieldStyle(.roundedBorder)
                    .font(.headline)
                Button("恢复默认") {
                    state.resetTemplateToDefault(id: state.templates[idx].id)
                }
                .controlSize(.small)
            }

            promptBox(title: "系统提示词（写作角色与规范）", text: $state.templates[idx].systemPrompt, height: 150)
            promptBox(title: "增量更新提示词", text: $state.templates[idx].incrementalPrompt, height: 110)
            promptBox(title: "终稿审校提示词", text: $state.templates[idx].finalPassPrompt, height: 110)
        } else {
            Text("未找到「\(mode.displayName)」模板。")
                .foregroundStyle(.secondary)
        }
    }

    private func promptBox(title: String, text: Binding<String>, height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            TextEditor(text: text)
                .font(.system(size: 12.5, design: .monospaced))
                .lineSpacing(4)
                .frame(height: height)
                .padding(4)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.25)))
        }
    }
}

// MARK: - Tab 5: 关于

private struct AboutSettingsTab: View {
    @State private var copiedEnv = false
    @State private var showAcknowledgements = false

    private var shortVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
    }

    private var buildVersion: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
    }

    private var environmentSummary: String {
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        var chip = "Apple Silicon"
        if size > 0 {
            var buf = [CChar](repeating: 0, count: size)
            if sysctlbyname("machdep.cpu.brand_string", &buf, &size, nil, 0) == 0 {
                let decoded = String(cString: buf).trimmingCharacters(in: .whitespacesAndNewlines)
                if !decoded.isEmpty { chip = decoded }
            }
        }
        return "RealTimeNote \(shortVersion) (\(buildVersion)) · macOS \(os) · \(chip)"
    }

    private var dataDirectoryURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("RealTimeNote", isDirectory: true)
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 28)

            VStack(spacing: 12) {
                appIconView

                Text("RealTimeNote")
                    .font(.system(size: 24, weight: .bold))
                    .padding(.top, 4)

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(environmentSummary, forType: .string)
                    copiedEnv = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.6))
                        copiedEnv = false
                    }
                } label: {
                    Text(copiedEnv ? "已复制系统环境信息" : "版本 \(shortVersion) (\(buildVersion))")
                        .font(.system(size: 13).monospacedDigit())
                        .foregroundStyle(copiedEnv ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
                .help("点击复制版本与系统环境信息")

                Text("本地听写，即时成稿。")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
            }

            HStack(spacing: 12) {
                Button {
                    if let url = URL(string: "https://github.com/himiloma/real-time-note") {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    Label("GitHub 仓库", systemImage: "link")
                }
                .controlSize(.large)

                Button {
                    try? FileManager.default.createDirectory(at: dataDirectoryURL, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(dataDirectoryURL)
                } label: {
                    Label("打开本地数据", systemImage: "folder")
                }
                .controlSize(.large)
            }
            .padding(.top, 28)

            Spacer(minLength: 36)

            VStack(spacing: 6) {
                Text("所有录音与笔记均仅保存在本机")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)

                HStack(spacing: 6) {
                    Text("© 2026 himiloma")
                    Text("·")
                    Button("开源致谢") {
                        showAcknowledgements = true
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .underline()
                }
                .font(.system(size: 12))
                .foregroundStyle(.tertiary)
            }
            .padding(.bottom, 26)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $showAcknowledgements) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("开源致谢")
                        .font(.headline)
                    Spacer()
                    Button("完成") { showAcknowledgements = false }
                        .keyboardShortcut(.defaultAction)
                }
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        acknowledgementItem("WhisperKit", author: "Argmax, Inc. (MIT)", detail: "本地 CoreML / Apple Neural Engine 语音识别框架")
                        acknowledgementItem("swift-transformers", author: "Hugging Face (Apache 2.0)", detail: "本地模型分词与 Hub 下载支持")
                        acknowledgementItem("swift-crypto / swift-collections", author: "Apple Inc. (Apache 2.0)", detail: "Swift 官方基础库")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(20)
            .frame(width: 440, height: 280)
        }
    }

    private func acknowledgementItem(_ name: String, author: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(name).font(.system(size: 13.5, weight: .semibold))
                Text(author).font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Text(detail).font(.system(size: 12.5)).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var appIconView: some View {
        if let icon = NSApp.applicationIconImage,
           Bundle.main.url(forResource: "AppIcon", withExtension: "icns") != nil {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .frame(width: 100, height: 100)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.accentColor.opacity(0.9), Color.indigo.opacity(0.85)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                Image(systemName: "waveform.and.mic")
                    .font(.system(size: 40, weight: .medium))
                    .foregroundStyle(.white)
            }
            .frame(width: 96, height: 96)
            .shadow(color: Color.accentColor.opacity(0.25), radius: 8, y: 3)
        }
    }
}
