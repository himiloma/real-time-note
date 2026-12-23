import AppKit
import SwiftUI

struct MainWorkspaceView: View {
    @Environment(AppState.self) private var state
    @State private var columnVisibility: NavigationSplitViewVisibility = .doubleColumn

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SessionSidebarView()
                .navigationSplitViewColumnWidth(min: 200, ideal: 236, max: 320)
        } detail: {
            VStack(spacing: 0) {
                BannerStackView()
                HSplitView {
                    TranscriptPaneView()
                        .frame(minWidth: 420, idealWidth: 680)
                        .layoutPriority(1)
                    if state.showDraftPane {
                        DraftPaneView()
                            .frame(minWidth: 360, idealWidth: 430)
                    }
                }
            }
        }
        .navigationTitle("")
        .toolbar {
            // 1. Left: compact subtle session title next to native sidebar toggle
            ToolbarItem(placement: .navigation) {
                Text(state.session.title.isEmpty ? AppState.defaultSessionTitle : state.session.title)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 180, alignment: .leading)
            }

            // 2. Center: Combined Recording Capsule [音源图标 ▾ | ● 开始记录]
            ToolbarItem(placement: .principal) {
                RecordingCapsuleView()
            }

            // 3. Right 1: Unified `+` Menu
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button {
                        state.presentImportNewSessionPanel()
                    } label: {
                        Label("导入音视频新建笔记…", systemImage: "doc.badge.plus")
                    }
                    .disabled(state.isRecording || state.isImportingFile || state.isBackfilling)

                    Button {
                        state.presentBackfillPanel()
                    } label: {
                        Label("接续补录前置录音到本场…", systemImage: "clock.arrow.circlepath")
                    }
                    .disabled(state.isImportingFile)

                    Divider()

                    Button {
                        state.newSession()
                    } label: {
                        Label("新建空白笔记", systemImage: "square.and.pencil")
                    }
                    .disabled(state.isRecording || state.isImportingFile || state.isBackfilling)
                } label: {
                    Image(systemName: "plus")
                }
                .menuIndicator(.hidden)
                .help("导入音视频、接续补录或新建笔记")
            }

            // 4. Right 2: Toggle Right Draft Pane (◧)
            ToolbarItem(placement: .primaryAction) {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        state.showDraftPane.toggle()
                    }
                } label: {
                    Image(systemName: "sidebar.right")
                        .foregroundStyle(state.showDraftPane ? Color.accentColor : Color.secondary)
                }
                .help(state.showDraftPane ? "收起智能文稿" : "展开智能文稿")
            }

            // 5. Right 3: Settings (⚙)
            ToolbarItem(placement: .primaryAction) {
                SettingsLink {
                    Image(systemName: "gearshape")
                }
                .help("打开设置 (⌘,)")
            }
        }
    }
}

// MARK: - Combined Recording Capsule

private struct RecordingCapsuleView: View {
    @Environment(AppState.self) private var state
    @State private var showAudioPopover = false

    var body: some View {
        HStack(spacing: 0) {
            // Left half: source icon + chevron -> popover for source / language / live levels
            Button {
                showAudioPopover.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: sourceIcon)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(state.isRecording ? Color.red : Color.secondary)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.leading, 11)
                .padding(.trailing, 8)
                .frame(height: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showAudioPopover, arrowEdge: .bottom) {
                AudioInputPopoverView()
            }
            .help("切换音源与识别语言")

            Rectangle()
                .fill(Color.primary.opacity(0.12))
                .frame(width: 1, height: 15)

            // Right half: one-click start/stop recording
            Button {
                state.toggleRecording()
            } label: {
                HStack(spacing: 6) {
                    if state.isRecording {
                        BreathingDot()
                        Text("停止记录")
                            .font(.system(size: 12.5, weight: .medium))
                        if let startDate = state.recordingStartDate {
                            TimelineView(.periodic(from: startDate, by: 1)) { ctx in
                                Text(formatTimestamp(max(0, ctx.date.timeIntervalSince(startDate))))
                                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                                    .opacity(0.88)
                            }
                        }
                    } else {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 7, height: 7)
                        Text("开始记录")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                }
                .padding(.leading, 9)
                .padding(.trailing, 12)
                .frame(height: 28)
                .foregroundStyle(state.isRecording ? Color.white : Color.primary)
                .background(state.isRecording ? Color.red : Color.clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(state.isImportingFile)
        }
        .background(
            Capsule()
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .strokeBorder(state.isRecording ? Color.red.opacity(0.45) : Color.primary.opacity(0.12), lineWidth: 1)
        )
        .help(capsuleTooltip)
    }

    private var sourceIcon: String {
        switch state.selectedSourceMode {
        case .microphone: return "mic.fill"
        case .systemAudio: return "speaker.wave.2.fill"
        case .mixed: return "waveform"
        }
    }

    private var capsuleTooltip: String {
        var parts = [state.isRecording ? "停止记录 (⌘R)" : "开始记录 (⌘R)"]
        parts.append("语音引擎：\(state.selectedEngineKind.displayName)")
        if let ms = state.lastLatencyMs {
            parts.append("识别延迟：\(Int(ms.rounded())) ms")
        }
        return parts.joined(separator: " · ")
    }
}

private struct BreathingDot: View {
    @State private var pulse = false

    var body: some View {
        Circle()
            .fill(Color.white)
            .frame(width: 7, height: 7)
            .opacity(pulse ? 0.35 : 1.0)
            .scaleEffect(pulse ? 0.85 : 1.05)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            }
    }
}

private struct AudioInputPopoverView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        @Bindable var state = state
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text("音源")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Picker("音源", selection: $state.selectedSourceMode) {
                    ForEach(AudioSourceMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                .disabled(state.isRecording)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("识别语言")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Picker("识别语言", selection: $state.selectedLanguage) {
                    ForEach(ASRLanguageOption.allCases) { lang in
                        Text(lang.displayName).tag(lang)
                    }
                }
                .labelsHidden()
                .disabled(state.isRecording)
            }

            if state.isRecording {
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text("输入音量")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    if state.selectedSourceMode != .systemAudio {
                        LevelMeterView(label: "麦克风", level: state.audioLevelMic, active: true)
                    }
                    if state.selectedSourceMode != .microphone {
                        LevelMeterView(label: "系统音频", level: state.audioLevelSystem, active: true)
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 240)
    }
}

struct LevelMeterView: View {
    let label: String
    let level: Float
    let active: Bool

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 50, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.18))
                    Capsule()
                        .fill(levelColor)
                        .frame(width: max(0, geo.size.width * CGFloat(min(1, max(0, active ? level : 0)))))
                        .animation(.linear(duration: 0.08), value: level)
                }
            }
            .frame(height: 5)
        }
        .opacity(active ? 1 : 0.45)
    }

    private var levelColor: Color {
        level > 0.85 ? .red : (level > 0.6 ? .orange : .green)
    }
}

// MARK: - Sidebar

struct SessionSidebarView: View {
    @Environment(AppState.self) private var state
    @State private var searchText = ""
    @State private var pendingDelete: NoteSession?

    private var filteredHistory: [NoteSession] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return state.history }
        return state.history.filter { item in
            item.title.lowercased().contains(q)
                || item.sourceDescription.lowercased().contains(q)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !state.history.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("搜索笔记", text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.callout)
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.05)))
                .padding(.horizontal, 10)
                .padding(.top, 8)
                .padding(.bottom, 4)
            }

            List(selection: Binding<UUID?>(
                get: { state.session.id },
                set: { newID in
                    guard let newID, let target = state.history.first(where: { $0.id == newID }) else { return }
                    state.loadSession(target)
                })
            ) {
                Section("历史笔记") {
                    ForEach(filteredHistory) { item in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 4) {
                                Text(item.title.isEmpty ? AppState.defaultSessionTitle : item.title)
                                    .lineLimit(1)
                                    .font(.callout.weight(.medium))
                                Spacer(minLength: 2)
                                if item.audioTracks.count > 1 {
                                    Image(systemName: "clock.arrow.circlepath")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .help("含前置补录录音")
                                }
                            }
                            HStack(spacing: 5) {
                                Text(item.updatedAt, format: .dateTime.month().day().hour().minute())
                                if !item.cleanedBlocks.isEmpty {
                                    Text("· \(item.cleanedBlocks.count) 段")
                                } else if !item.segments.isEmpty {
                                    Text("· \(item.segments.count) 句")
                                }
                            }
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                        .tag(Optional(item.id))
                        .contextMenu {
                            Button("删除", role: .destructive) { pendingDelete = item }
                        }
                    }
                }
            }
            .overlay {
                if state.history.isEmpty {
                    ContentUnavailableView("暂无历史笔记", systemImage: "note.text",
                                           description: Text("开始记录或导入音视频后会自动保存"))
                } else if filteredHistory.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack {
                Button {
                    state.newSession()
                } label: {
                    Label("新建笔记", systemImage: "square.and.pencil")
                        .font(.callout)
                }
                .buttonStyle(.borderless)
                .disabled(state.isRecording || state.isImportingFile || state.isBackfilling)

                Spacer()

                Button {
                    pendingDelete = state.history.first(where: { $0.id == state.session.id })
                } label: {
                    Image(systemName: "trash")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("删除当前笔记")
                .disabled(!state.history.contains(where: { $0.id == state.session.id })
                          || state.isRecording || state.isImportingFile || state.isBackfilling)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.bar)
            .overlay(alignment: .top) { Divider() }
        }
        .confirmationDialog(
            "删除笔记「\(pendingDelete?.title ?? "")」？",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) {
                if let target = pendingDelete { state.deleteSession(target) }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("此操作无法撤销。")
        }
    }
}

// MARK: - On-Demand Slim Banners

struct BannerStackView: View {
    @Environment(AppState.self) private var state
    @State private var dismissedAgyKey: String?
    @State private var dismissedEngineKey: String?

    var body: some View {
        VStack(spacing: 0) {
            // 1. Ultra-slim 28pt Backfill Progress Strip (only while backfilling)
            if state.isBackfilling {
                backfillProgressStrip
            }

            // 2. Backfill Completed Banner (only when all queued tracks finish)
            if state.session.backfillAllCompletedBannerPending && !state.isBackfilling {
                backfillCompletedBanner
            }

            // 3. Error alert
            if let msg = state.errorBanner {
                BannerView(icon: "exclamationmark.triangle.fill", tint: .red, message: msg,
                           onDismiss: { state.errorBanner = nil }) { EmptyView() }
            }

            // 4. Antigravity auth alert (only if an active model uses Antigravity and needs attention)
            if state.usesAntigravity, state.agyChecked, let issue = agyIssue, dismissedAgyKey != issue.key {
                let key = issue.key
                let msg = issue.message
                let needsLogin = issue.needsLogin
                BannerView(icon: "sparkles", tint: .orange, message: msg,
                           onDismiss: { dismissedAgyKey = key }) {
                    HStack(spacing: 8) {
                        if needsLogin {
                            Button("登录 Antigravity") { AntigravityBridge.openLoginInTerminal() }
                                .controlSize(.small)
                        }
                        Button("重新检测") { state.refreshAgyStatus() }
                            .controlSize(.small)
                    }
                }
            }

            // 5. Speech engine readiness alert (only if selected engine is not ready)
            if !state.engineReadyStatus.ready, dismissedEngineKey != engineKey {
                BannerView(icon: "waveform.badge.exclamationmark", tint: .orange,
                           message: "语音引擎尚未就绪：\(state.engineReadyStatus.detail)",
                           onDismiss: { dismissedEngineKey = engineKey }) {
                    HStack(spacing: 8) {
                        if state.isPreparingEngine {
                            ProgressView(value: state.engineProgress)
                                .frame(width: 110)
                            Text(state.engineProgressText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else {
                            Button("准备语音引擎") { state.prepareEngine() }
                                .controlSize(.small)
                        }
                    }
                }
            }
        }
    }

    private var backfillProgressStrip: some View {
        let active = state.activeBackfillTrack
        let queuedCount = state.session.audioTracks.filter {
            $0.kind == .backfillFile && $0.status != .completed && $0.status != .failed
        }.count
        let stageLabel: String = {
            guard let status = active?.status else { return "准备中" }
            switch status {
            case .queued: return "排队中"
            case .transcribing: return "转写中"
            case .washing: return "整理中"
            case .summarizing: return "提炼前情"
            case .completed: return "已完成"
            case .failed: return "失败"
            }
        }()

        return HStack(spacing: 10) {
            ProgressView()
                .controlSize(.mini)
            Text("后台补录前置录音：\(active?.displayName ?? "处理中")")
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Text("· \(stageLabel)")
                .font(.caption)
                .foregroundStyle(.secondary)
            if queuedCount > 1 {
                Text("（剩余 \(queuedCount) 个文件）")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            ProgressView(value: state.backfillOverallProgress)
                .frame(width: 110)
                .controlSize(.small)
            Text("\(Int((state.backfillOverallProgress * 100).rounded()))%")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 30, alignment: .trailing)
            Button {
                state.cancelBackfill()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("取消后台补录")
        }
        .padding(.horizontal, 14)
        .frame(height: 28)
        .background(Color.accentColor.opacity(0.08))
        .overlay(alignment: .bottom) { Divider() }
    }

    private var backfillCompletedBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
            Text("前置录音已补录完成并合流")
                .font(.callout.weight(.medium))
            Spacer(minLength: 8)
            Button("一键刷新会议纪要") {
                state.mergeBackfillAndRefreshMinutes()
            }
            .controlSize(.small)
            .disabled(state.isGeneratingDraft)

            Button("生成完整新闻稿") {
                state.mergeBackfillAndGenerateNews()
            }
            .controlSize(.small)
            .disabled(state.isGeneratingDraft)

            Button {
                state.session.backfillAllCompletedBannerPending = false
            } label: {
                Image(systemName: "xmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("关闭")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Color.green.opacity(0.10))
        .overlay(alignment: .bottom) { Divider() }
    }

    private var engineKey: String {
        "\(state.selectedEngineKind.rawValue)|\(state.engineReadyStatus.detail)"
    }

    private var agyIssue: (key: String, message: String, needsLogin: Bool)? {
        let s = state.agyStatus
        if !s.isInstalled {
            return ("notInstalled", "未检测到 Antigravity（agy），请在「设置 → AI 模型」查看或切换本地/API 模型。", false)
        }
        if !s.isAuthenticated {
            return ("notAuth", "Antigravity 尚未登录，登录后即可自动整理与撰稿。", true)
        }
        return nil
    }
}

struct BannerView<Actions: View>: View {
    let icon: String
    let tint: Color
    let message: String
    let onDismiss: () -> Void
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(tint)
                .font(.callout)
            Text(message)
                .font(.callout)
                .lineLimit(2)
                .textSelection(.enabled)
            Spacer(minLength: 8)
            actions()
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("关闭")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(tint.opacity(0.10))
        .overlay(alignment: .bottom) { Divider() }
    }
}
