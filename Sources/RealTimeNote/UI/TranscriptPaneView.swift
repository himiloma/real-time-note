import AppKit
import SwiftUI

func formatTimestamp(_ t: TimeInterval) -> String {
    let total = max(0, Int(t.rounded(.down)))
    let h = total / 3600
    let m = (total % 3600) / 60
    let s = total % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
}

/// Center pane: Apple Notes / Craft-grade editorial reading canvas + full-height raw transcript view + floating glass mini-bar.
struct TranscriptPaneView: View {
    @Environment(AppState.self) private var state
    @State private var isDropTargeted = false

    private var showsFloatingPill: Bool {
        state.isRecording || state.playback.loadedURL != nil
    }

    var body: some View {
        VStack(spacing: 0) {
            if let progress = state.importProgress {
                importProgressBar(progress)
                Divider()
            }

            ZStack {
                VStack(spacing: 0) {
                    // Shared editorial document header (maxWidth: 720, centered)
                    DocumentHeaderView()
                        .frame(maxWidth: 720, alignment: .leading)
                        .padding(.horizontal, 36)
                        .padding(.top, 22)
                        .padding(.bottom, 12)
                        .frame(maxWidth: .infinity)

                    Divider()
                        .opacity(0.42)
                        .frame(maxWidth: 720)
                        .padding(.horizontal, 36)

                    // Full-height switched reading view (Readable Notes vs Raw Transcript)
                    switch state.readingViewMode {
                    case .readable:
                        EditorialReadingCanvas(bottomInset: showsFloatingPill ? 96 : 44)
                    case .raw:
                        RawTranscriptFullView(bottomInset: showsFloatingPill ? 96 : 44)
                    }
                }
                .background(Color(nsColor: .textBackgroundColor))

                if isDropTargeted {
                    dropOverlay
                }
            }
            .overlay(alignment: .bottom) {
                if showsFloatingPill {
                    FloatingGlassActivityPill()
                        .padding(.horizontal, 24)
                        .padding(.bottom, 16)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.22), value: showsFloatingPill)
        }
        .dropDestination(for: URL.self) { urls, _ in
            let fileURLs = urls.filter(\.isFileURL)
            let supported = fileURLs.filter { MediaAudioExtractor.isSupported($0) }
            guard !supported.isEmpty else {
                if let first = fileURLs.first {
                    state.errorBanner = "不支持的文件格式：.\(first.pathExtension)"
                }
                return false
            }
            if state.isRecording || state.sessionHasContent || supported.count > 1 {
                state.enqueueBackfillFiles(urls: supported)
            } else if let first = supported.first {
                state.importMediaFile(url: first)
            }
            return true
        } isTargeted: { isDropTargeted = $0 }
    }

    private var dropOverlay: some View {
        let isCatchUp = state.isRecording || state.sessionHasContent
        return RoundedRectangle(cornerRadius: 14)
            .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [8, 5]))
            .background(RoundedRectangle(cornerRadius: 14).fill(Color.accentColor.opacity(0.07)))
            .overlay {
                VStack(spacing: 8) {
                    Image(systemName: isCatchUp ? "clock.arrow.circlepath" : "waveform.badge.plus")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(Color.accentColor)
                    Text(isCatchUp ? "松开以接续补录前置录音到本场" : "松开以导入音视频并转写")
                        .font(.headline)
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(18)
            .allowsHitTesting(false)
    }

    private func importProgressBar(_ p: MediaTranscriptionProgress) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.mini)
                Text(p.statusMessage.isEmpty ? "正在转写文件…" : p.statusMessage)
                    .font(.caption)
                    .lineLimit(1)
                Spacer()
                if p.totalSeconds > 0 {
                    Text("\(formatTimestamp(p.processedSeconds)) / \(formatTimestamp(p.totalSeconds))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Button("取消") { state.cancelImport() }
                    .controlSize(.small)
                    .buttonStyle(.borderless)
            }
            ProgressView(value: min(1, max(0, p.fractionCompleted)))
                .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.accentColor.opacity(0.06))
    }
}

// MARK: - Editorial Document Header

private struct DocumentHeaderView: View {
    @Environment(AppState.self) private var state
    @State private var showGlossary = false
    @State private var glossaryText = ""
    @State private var showAudioTracks = false
    @State private var copiedFeedback = false

    private var hasFailedBackfill: Bool { !state.failedBackfillTracks.isEmpty }
    private var showsTracksPill: Bool { state.session.audioTracks.count > 1 || hasFailedBackfill }

    var body: some View {
        @Bindable var state = state
        VStack(alignment: .leading, spacing: 12) {
            TextField(AppState.defaultSessionTitle, text: $state.session.title)
                .textFieldStyle(.plain)
                .font(.system(size: 28, weight: .bold))

            // Single calm, well-spaced metadata & local-action row
            HStack(spacing: 10) {
                // Left metadata
                HStack(spacing: 8) {
                    Text(state.session.createdAt, format: .dateTime.month().day().hour().minute())
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)

                    if showsTracksPill {
                        Button {
                            showAudioTracks.toggle()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: hasFailedBackfill ? "exclamationmark.circle.fill" : "clock.arrow.circlepath")
                                    .font(.system(size: 11.5))
                                Text(hasFailedBackfill ? "前置补录失败 · 重试" : multiTrackPillLabel)
                                    .font(.system(size: 12.5, weight: hasFailedBackfill ? .medium : .regular))
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                Capsule().fill(hasFailedBackfill
                                               ? Color.orange.opacity(0.14)
                                               : Color.accentColor.opacity(0.10))
                            )
                            .foregroundStyle(hasFailedBackfill ? Color.orange : Color.accentColor)
                        }
                        .buttonStyle(.plain)
                        .popover(isPresented: $showAudioTracks, arrowEdge: .bottom) {
                            AudioTracksPopoverView()
                        }
                        .help(hasFailedBackfill ? "查看失败音轨并一键重试" : "查看多轨时间线与前情摘要")
                    } else if state.totalSessionDuration > 0 {
                        Text("· \(formatTimestamp(state.totalSessionDuration))")
                            .font(.system(size: 12.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    // Tiny unobtrusive status chips ONLY when active
                    if state.chunkingConfig.enableLiveHighlight {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(state.chunkingConfig.highlightColorScheme == .red ? Color.red : Color.yellow)
                                .frame(width: 6, height: 6)
                            Text("高亮")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .help("实时重点高亮已开启（可在右侧「…」菜单调整）")
                    }

                    if !state.session.sessionGlossaryTerms.isEmpty {
                        Button {
                            glossaryText = state.session.sessionGlossaryTerms.joined(separator: "\n")
                            showGlossary = true
                        } label: {
                            Text("热词 \(state.session.sessionGlossaryTerms.count)")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("编辑本场专有名词热词")
                    }
                }
                .lineLimit(1)

                Spacer(minLength: 8)

                // Right local actions (Locality of Action)
                HStack(spacing: 8) {
                    if state.hasUnwashedSegments {
                        Button {
                            state.washPendingTranscript()
                        } label: {
                            Label(state.session.cleanedBlocks.isEmpty ? "整理全文" : "整理剩余", systemImage: "sparkles")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(state.isGeneratingDraft)
                        .help("将尚未整理的 \(state.unwashedFinalSegments.count) 句原稿分批整理成笔记")
                    }

                    Picker("阅读视图", selection: $state.readingViewMode) {
                        Text("整理笔记").tag(ReadingViewMode.readable)
                        Text(state.session.segments.isEmpty
                             ? "逐字原稿"
                             : "逐字原稿 (\(state.session.segments.count))")
                            .tag(ReadingViewMode.raw)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 194)

                    // Local Export / Share Menu
                    Menu {
                        Button {
                            state.copyReadableNotesToClipboard(includeTimestamps: false)
                            copiedFeedback = true
                            Task {
                                try? await Task.sleep(for: .seconds(1.4))
                                copiedFeedback = false
                            }
                        } label: {
                            Label("复制整理笔记（无时间戳）", systemImage: "doc.on.doc")
                        }
                        .disabled(state.session.cleanedBlocks.isEmpty)

                        Button {
                            state.exportReadableNotesMarkdown(includeTimestamps: false)
                        } label: {
                            Label("导出整理笔记（无时间戳纯净版）…", systemImage: "doc.plaintext")
                        }
                        .disabled(state.session.cleanedBlocks.isEmpty)

                        Button {
                            state.exportReadableNotesMarkdown(includeTimestamps: true)
                        } label: {
                            Label("导出整理笔记（含时间戳）…", systemImage: "clock")
                        }
                        .disabled(state.session.cleanedBlocks.isEmpty)

                        Divider()

                        Button {
                            state.exportRawTranscriptMarkdown()
                        } label: {
                            Label("导出逐字原稿…", systemImage: "text.alignleft")
                        }
                        .disabled(!state.hasTranscript)
                    } label: {
                        Image(systemName: copiedFeedback ? "checkmark" : "square.and.arrow.up")
                            .font(.callout)
                            .foregroundStyle(copiedFeedback ? Color.green : Color.secondary)
                            .frame(width: 24, height: 22)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(state.session.cleanedBlocks.isEmpty && !state.hasTranscript)
                    .help("复制或导出整理笔记与逐字原稿")

                    // Consolidated Options Menu (`…`)
                    Menu {
                        Section("整理风格") {
                            Picker("整理风格", selection: Binding(
                                get: { state.session.cleaningStyle },
                                set: { state.setCleaningStyle($0) }
                            )) {
                                ForEach(CleaningStyle.allCases) { style in
                                    Text(style.displayName).tag(style)
                                }
                            }
                            .pickerStyle(.inline)
                        }

                        Section("重点高亮") {
                            Toggle("开启实时重点高亮", isOn: $state.chunkingConfig.enableLiveHighlight)
                            Picker("高亮配色", selection: $state.chunkingConfig.highlightColorScheme) {
                                ForEach(HighlightColorScheme.allCases) { scheme in
                                    Text(scheme.displayName).tag(scheme)
                                }
                            }
                            .pickerStyle(.inline)
                            if state.chunkingConfig.enableLiveHighlight,
                               state.chunkingConfig.highlightColorScheme == .twoTier,
                               !state.chunkSlotIsStrong {
                                Text("当前实时整理模型为轻量模型，将自动降级为单色或本地规则标注")
                            }
                        }

                        Divider()

                        Button {
                            glossaryText = state.session.sessionGlossaryTerms.joined(separator: "\n")
                            showGlossary = true
                        } label: {
                            Label(
                                state.session.sessionGlossaryTerms.isEmpty
                                    ? "本场专有名词热词…"
                                    : "本场专有名词热词（\(state.session.sessionGlossaryTerms.count)）…",
                                systemImage: "text.book.closed"
                            )
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 22)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .popover(isPresented: $showGlossary, arrowEdge: .bottom) {
                        glossaryPopover
                    }
                    .help("整理风格、重点高亮与本场热词")
                }
            }
        }
    }

    private var multiTrackPillLabel: String {
        let backfillCount = state.session.audioTracks.filter { $0.kind == .backfillFile }.count
        let hasLive = state.session.audioTracks.contains { $0.kind == .liveRecording }
        if backfillCount > 0 && hasLive {
            return backfillCount == 1 ? "前置 1 → 实时" : "\(backfillCount) 段前置 → 实时"
        }
        return "\(state.session.audioTracks.count) 段音轨"
    }

    private var glossaryPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("本场专有名词热词").font(.headline)
            Text("每行一个，用于纠正人名、机构名与专业术语，会与设置中的全局词表合并使用。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 280, alignment: .leading)
            TextEditor(text: $glossaryText)
                .font(.callout)
                .frame(width: 280, height: 136)
                .padding(4)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
                .onChange(of: glossaryText) { _, newValue in
                    state.setSessionGlossary(text: newValue)
                }
        }
        .padding(14)
    }
}

// MARK: - Audio Tracks & Prior Summary Popover (with direct Retry)

private struct AudioTracksPopoverView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("音轨时间线与前情摘要")
                .font(.headline)

            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(state.session.audioTracks.enumerated()), id: \.element.id) { idx, track in
                    HStack(alignment: .center, spacing: 8) {
                        Image(systemName: track.kind == .liveRecording ? "mic.fill" : "doc.waveform")
                            .font(.caption)
                            .foregroundStyle(trackIconColor(track))
                            .frame(width: 16)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(track.displayName.isEmpty ? "音轨 \(idx + 1)" : track.displayName)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text("起点 \(formatTimestamp(track.timelineOffset)) · 时长 \(formatTimestamp(track.duration))")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            if track.status == .failed, let err = track.errorMessage, !err.isEmpty {
                                Text(err)
                                    .font(.caption2)
                                    .foregroundStyle(.red)
                                    .lineLimit(2)
                            }
                        }

                        Spacer(minLength: 6)

                        if track.kind == .backfillFile && track.status == .failed {
                            Button("重试") {
                                state.retryBackfillTrack(id: track.id)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                            .controlSize(.small)
                        } else {
                            Text(trackStatusLabel(track))
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(statusBadgeTint(track).opacity(0.14)))
                                .foregroundStyle(statusBadgeTint(track))
                        }
                    }
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                Text("前情摘要")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if state.session.priorContextSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("前置录音补录整理完成后，将自动在此生成前情提要并注入实时整理上下文。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        Text(state.session.priorContextSummary)
                            .font(.callout)
                            .lineSpacing(4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 150)
                }
            }
        }
        .padding(14)
        .frame(width: 368)
    }

    private func trackIconColor(_ track: AudioSourceTrack) -> Color {
        if track.kind == .liveRecording { return .red }
        return track.status == .failed ? .orange : .accentColor
    }

    private func statusBadgeTint(_ track: AudioSourceTrack) -> Color {
        if track.kind == .liveRecording { return state.isRecording ? .red : .secondary }
        switch track.status {
        case .completed: return .green
        case .failed: return .red
        case .queued: return .secondary
        case .transcribing, .washing, .summarizing: return .accentColor
        }
    }

    private func trackStatusLabel(_ track: AudioSourceTrack) -> String {
        if track.kind == .liveRecording {
            return state.isRecording ? "记录中" : "实时段"
        }
        switch track.status {
        case .queued: return "排队中"
        case .transcribing: return "转写中"
        case .washing: return "整理中"
        case .summarizing: return "提炼前情"
        case .completed: return "已合流"
        case .failed: return "失败"
        }
    }
}

// MARK: - Editorial Reading Canvas (Readable Notes)

private struct EditorialReadingCanvas: View {
    @Environment(AppState.self) private var state
    let bottomInset: CGFloat

    var body: some View {
        let blocks = state.session.cleanedBlocks
        let preview = state.streamingBlockPreview

        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if blocks.isEmpty && preview == nil {
                        canvasEmptyState
                    } else {
                        LazyVStack(alignment: .leading, spacing: 24) {
                            ForEach(blocks) { block in
                                EditorialBlockView(block: block)
                                    .id(block.id)
                            }
                            if let preview {
                                StreamingEditorialBlockView(text: preview, status: state.writerStatusMessage)
                                    .id("streaming")
                            }
                            Color.clear.frame(height: 8).id("bottom")
                        }
                    }
                }
                .frame(maxWidth: 720, alignment: .leading)
                .padding(.horizontal, 36)
                .padding(.top, 22)
                .padding(.bottom, bottomInset)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: blocks.last?.id) { oldTail, newTail in
                // Auto-scroll to bottom ONLY when a new live block appends at the tail;
                // prepending backfilled blocks never moves the user's reading position.
                guard newTail != nil, newTail != oldTail else { return }
                scrollToBottomIfLive(proxy)
            }
            .onChange(of: preview) { _, newPreview in
                if newPreview != nil { scrollToBottomIfLive(proxy) }
            }
        }
    }

    private func scrollToBottomIfLive(_ proxy: ScrollViewProxy) {
        guard state.isRecording || state.isGeneratingDraft else { return }
        withAnimation(.easeOut(duration: 0.22)) {
            proxy.scrollTo("bottom", anchor: .bottom)
        }
    }

    @ViewBuilder
    private var canvasEmptyState: some View {
        if state.hasTranscript {
            VStack(alignment: .leading, spacing: 14) {
                Text("已有 \(state.session.segments.count) 句逐字原稿")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                Text("点击「整理全文」将自动去除口头禅、重复与停顿，按话题分段呈现为清晰易读的笔记；也可以切换到「逐字原稿」直接查阅。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineSpacing(5)
                HStack(spacing: 10) {
                    Button {
                        state.washPendingTranscript()
                    } label: {
                        Label("整理全文", systemImage: "sparkles")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!state.hasUnwashedSegments || state.isGeneratingDraft)

                    Button("查看逐字原稿") {
                        state.readingViewMode = .raw
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(.top, 28)
        } else {
            VStack(spacing: 14) {
                Image(systemName: "waveform")
                    .font(.system(size: 32, weight: .ultraLight))
                    .foregroundStyle(.tertiary)
                Text("点击上方「开始记录」，或将音频 / 视频文件拖放到这里")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                HStack(spacing: 16) {
                    Button {
                        state.presentImportNewSessionPanel()
                    } label: {
                        Label("导入音视频", systemImage: "doc.badge.plus")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .disabled(state.isRecording || state.isImportingFile)

                    Button {
                        state.presentBackfillPanel()
                    } label: {
                        Label("接续补录前置录音", systemImage: "clock.arrow.circlepath")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .disabled(state.isImportingFile)
                }
                .padding(.top, 2)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 76)
        }
    }
}

// MARK: - Publication-Grade Cleaned Block (Parses all inline 【话题】 headings)

private struct EditorialBlockView: View {
    @Environment(AppState.self) private var state
    let block: CleanedBlock

    @State private var isHovered = false
    @State private var isEditing = false
    @State private var editText = ""
    @State private var showHighlightPopover = false

    private var isFromBackfill: Bool {
        guard let tid = block.sourceTrackID else { return false }
        return state.session.audioTracks.first(where: { $0.id == tid })?.kind == .backfillFile
    }

    private var sections: [CleanedTopicSection] {
        HighlightMarkup.splitTopicSections(initialTopic: block.topic, text: block.text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Subtle timestamp row + hover-only micro-toolbar
            HStack(alignment: .center, spacing: 8) {
                Button {
                    state.playAudio(at: block.startTime)
                } label: {
                    HStack(spacing: 5) {
                        Text(formatTimestamp(block.startTime))
                            .font(.system(size: 12.5).monospacedDigit())
                        if isFromBackfill {
                            Text("前置")
                                .font(.system(size: 11.5))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(Color.secondary.opacity(0.12)))
                        }
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(isHovered && state.hasPlayableAudio ? Color.accentColor : Color.secondary.opacity(0.55))
                .help(state.hasPlayableAudio ? "从 \(formatTimestamp(block.startTime)) 回放音频" : "无对应音频可回放")

                Spacer(minLength: 8)

                if !isEditing {
                    hoverMicroToolbar
                }
            }

            if isEditing {
                VStack(alignment: .trailing, spacing: 8) {
                    TextEditor(text: $editText)
                        .font(.system(size: 16))
                        .lineSpacing(8)
                        .frame(minHeight: 110)
                        .scrollContentBackground(.hidden)
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.03)))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor.opacity(0.35)))
                    HStack(spacing: 8) {
                        Button("取消") { isEditing = false }
                            .controlSize(.small)
                        Button("完成") {
                            let t = editText.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !t.isEmpty { state.updateCleanedBlock(id: block.id, text: t) }
                            isEditing = false
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .keyboardShortcut(.defaultAction)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(Array(sections.enumerated()), id: \.offset) { idx, section in
                        VStack(alignment: .leading, spacing: 8) {
                            if let heading = section.heading, !heading.isEmpty {
                                HStack(alignment: .center, spacing: 9) {
                                    RoundedRectangle(cornerRadius: 1.5)
                                        .fill(Color.accentColor.opacity(0.65))
                                        .frame(width: 3, height: 18)
                                    Text(heading)
                                        .font(.system(size: 16.5, weight: .semibold))
                                        .foregroundStyle(.primary)
                                }
                                .padding(.top, idx == 0 ? 0 : 10)
                            }
                            if !section.body.isEmpty {
                                Text(HighlightedText.attributed(section.body, scheme: state.chunkingConfig.highlightColorScheme, fontSize: 16))
                                    .font(.system(size: 16))
                                    .lineSpacing(8.5)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                                    .onTapGesture(count: 2) { beginEdit() }
                            }
                        }
                    }
                }
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.14)) {
                isHovered = hovering
            }
        }
        .contextMenu {
            Button("标注重点语句…") { showHighlightPopover = true }
            Button("编辑段落") { beginEdit() }
            Button("复制纯文本") { copyPlainText() }
            if let firstSegID = block.sourceSegmentIDs.first {
                Button("查看对应原话") { state.jumpToRawSegment(id: firstSegID) }
            }
            Divider()
            Button("删除段落", role: .destructive) { state.deleteCleanedBlock(id: block.id) }
        }
    }

    private var hoverMicroToolbar: some View {
        HStack(spacing: 2) {
            Button {
                showHighlightPopover.toggle()
            } label: {
                Image(systemName: "highlighter")
                    .font(.caption)
                    .frame(width: 24, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(HighlightMarkup.hasHighlights(block.text) ? Color.accentColor : Color.secondary)
            .popover(isPresented: $showHighlightPopover, arrowEdge: .bottom) {
                SentenceHighlightPopoverView(block: block)
            }
            .help("标注重点语句")

            Button {
                beginEdit()
            } label: {
                Image(systemName: "pencil")
                    .font(.caption)
                    .frame(width: 24, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("编辑段落")

            Button {
                copyPlainText()
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.caption)
                    .frame(width: 24, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("复制纯文本")

            Menu {
                if let firstSegID = block.sourceSegmentIDs.first {
                    Button {
                        state.jumpToRawSegment(id: firstSegID)
                    } label: {
                        Label("查看对应原话", systemImage: "text.alignleft")
                    }
                }
                Button("复制含标记原文") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(block.text, forType: .string)
                }
                Divider()
                Button("删除段落", role: .destructive) {
                    state.deleteCleanedBlock(id: block.id)
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.caption)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
        .opacity(isHovered || showHighlightPopover ? 1 : 0)
        .allowsHitTesting(isHovered || showHighlightPopover)
    }

    private func beginEdit() {
        editText = block.text
        isEditing = true
    }

    private func copyPlainText() {
        let plain = sections.map { s -> String in
            let body = HighlightMarkup.stripMarkers(s.body).trimmingCharacters(in: .whitespacesAndNewlines)
            if let h = s.heading, !h.isEmpty {
                return body.isEmpty ? h : "\(h)\n\(body)"
            }
            return body
        }
        .filter { !$0.isEmpty }
        .joined(separator: "\n\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(plain, forType: .string)
    }
}

// MARK: - Sentence-Level Manual Highlight Popover

private struct SentenceHighlightPopoverView: View {
    @Environment(AppState.self) private var state
    let block: CleanedBlock

    var body: some View {
        let currentBlock = state.session.cleanedBlocks.first(where: { $0.id == block.id }) ?? block
        let sentences = HighlightMarkup.splitSentences(currentBlock.text)
        let levels = HighlightMarkup.sentenceLevels(currentBlock.text, boldLevel: state.highlightBoldLevel)

        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("标注重点语句")
                    .font(.headline)
                Spacer()
                Text("同步回溯至逐字原稿")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if sentences.isEmpty {
                Text("该段落暂无可标注的句子。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(sentences.enumerated()), id: \.offset) { idx, sentence in
                            let currentLevel: HighlightLevel? = levels.indices.contains(idx) ? levels[idx] : nil
                            sentenceRow(index: idx, sentence: sentence, currentLevel: currentLevel)
                        }
                    }
                }
                .frame(maxHeight: 280)
            }
        }
        .padding(14)
        .frame(width: 380)
    }

    private func sentenceRow(index: Int, sentence: String, currentLevel: HighlightLevel?) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(sentence.trimmingCharacters(in: .whitespacesAndNewlines))
                .font(.callout)
                .lineSpacing(3)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(currentLevel == .yellow
                              ? Color.yellow.opacity(0.28)
                              : (currentLevel == .red ? Color.red.opacity(0.12) : Color.clear))
                )
                .foregroundStyle(currentLevel == .red ? Color(nsColor: .systemRed) : Color.primary)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 4) {
                highlightPill("黄", active: currentLevel == .yellow, color: .yellow) {
                    state.toggleBlockSentenceHighlight(
                        blockId: block.id,
                        sentenceIndex: index,
                        level: currentLevel == .yellow ? nil : .yellow
                    )
                }
                highlightPill("红", active: currentLevel == .red, color: .red) {
                    state.toggleBlockSentenceHighlight(
                        blockId: block.id,
                        sentenceIndex: index,
                        level: currentLevel == .red ? nil : .red
                    )
                }
                if currentLevel != nil {
                    Button {
                        state.toggleBlockSentenceHighlight(blockId: block.id, sentenceIndex: index, level: nil)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 22)
                    }
                    .buttonStyle(.plain)
                    .help("清除高亮")
                }
            }
        }
        .padding(.vertical, 3)
    }

    private func highlightPill(_ title: String, active: Bool, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption2.weight(active ? .semibold : .regular))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(active ? color.opacity(color == .yellow ? 0.45 : 0.22) : Color.secondary.opacity(0.10))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(active ? color.opacity(0.75) : Color.clear, lineWidth: 1)
                )
                .foregroundStyle(active && color == .red ? Color(nsColor: .systemRed) : Color.primary)
        }
        .buttonStyle(.plain)
    }
}

private struct StreamingEditorialBlockView: View {
    let text: String
    let status: String

    private var sections: [CleanedTopicSection] {
        HighlightMarkup.splitTopicSections(initialTopic: nil, text: text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(status.isEmpty ? "正在整理笔记…" : status)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(sections.enumerated()), id: \.offset) { _, section in
                if let heading = section.heading, !heading.isEmpty {
                    Text(heading)
                        .font(.system(size: 16.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                if !section.body.isEmpty {
                    Text(HighlightMarkup.stripMarkers(section.body))
                        .font(.system(size: 16))
                        .lineSpacing(8.5)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(.leading, 12)
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(Color.accentColor.opacity(0.45))
                .frame(width: 2.5)
        }
    }
}

// MARK: - Full-Height Raw Transcript View

private struct RawTranscriptFullView: View {
    @Environment(AppState.self) private var state
    let bottomInset: CGFloat

    @State private var filterText = ""
    @State private var editingID: UUID?
    @State private var editText = ""
    @FocusState private var editFocused: Bool

    private var backfillTrackIDs: Set<UUID> {
        Set(state.session.audioTracks.filter { $0.kind == .backfillFile }.map(\.id))
    }

    private var filteredSegments: [TranscriptSegment] {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return state.session.segments }
        return state.session.segments.filter { $0.text.lowercased().contains(q) }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !state.session.segments.isEmpty {
                        inlineFilterBar
                    }

                    if state.session.segments.isEmpty {
                        VStack(spacing: 12) {
                            Image(systemName: "text.alignleft")
                                .font(.system(size: 28, weight: .ultraLight))
                                .foregroundStyle(.tertiary)
                            Text("尚无逐字原稿")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            Text("开始记录或导入音视频后，所有实时语音转写内容会完整保留在这里。")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 76)
                    } else if filteredSegments.isEmpty {
                        ContentUnavailableView.search(text: filterText)
                            .padding(.top, 48)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(filteredSegments) { seg in
                                segmentRow(seg)
                                    .id(seg.id)
                            }
                            Color.clear.frame(height: 8).id("rawBottom")
                        }
                    }
                }
                .frame(maxWidth: 740, alignment: .leading)
                .padding(.horizontal, 36)
                .padding(.top, 16)
                .padding(.bottom, bottomInset)
                .frame(maxWidth: .infinity)
            }
            .onAppear {
                if let targetID = state.highlightedRawSegmentID {
                    filterText = ""
                    scrollToSegment(targetID, proxy: proxy)
                }
            }
            .onChange(of: state.highlightedRawSegmentID) { _, newID in
                if let newID {
                    filterText = ""
                    scrollToSegment(newID, proxy: proxy)
                }
            }
            .onChange(of: state.session.segments.last?.id) { _, _ in
                guard editingID == nil,
                      filterText.isEmpty,
                      state.highlightedRawSegmentID == nil,
                      state.isRecording || state.isImportingFile else { return }
                proxy.scrollTo("rawBottom", anchor: .bottom)
            }
        }
    }

    private func scrollToSegment(_ id: UUID, proxy: ScrollViewProxy) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            withAnimation(.easeInOut(duration: 0.28)) {
                proxy.scrollTo(id, anchor: .center)
            }
        }
    }

    private var inlineFilterBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("筛选逐字原稿…", text: $filterText)
                .textFieldStyle(.plain)
                .font(.callout)
            if !filterText.isEmpty {
                Text("匹配 \(filteredSegments.count) / \(state.session.segments.count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button {
                    filterText = ""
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
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
    }

    @ViewBuilder
    private func segmentRow(_ seg: TranscriptSegment) -> some View {
        let isJumped = state.highlightedRawSegmentID == seg.id
        let isBackfill = seg.sourceTrackID.map { backfillTrackIDs.contains($0) } ?? false

        HStack(alignment: .firstTextBaseline, spacing: 10) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(highlightAccentColor(seg.highlightLevel))
                .frame(width: 3, height: 15)

            Button {
                state.playAudio(at: seg.startTime)
            } label: {
                Text(formatTimestamp(seg.startTime))
                    .font(.system(size: 12.5).monospacedDigit())
            }
            .buttonStyle(.plain)
            .foregroundStyle(state.hasPlayableAudio ? Color.accentColor : Color.secondary)
            .frame(width: 54, alignment: .leading)
            .help("从 \(formatTimestamp(seg.startTime)) 回放音频")

            Text(channelShortLabel(seg.channel, isBackfill: isBackfill))
                .font(.system(size: 11.5))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(channelColor(seg.channel, isBackfill: isBackfill).opacity(0.12)))
                .foregroundStyle(channelColor(seg.channel, isBackfill: isBackfill))

            if editingID == seg.id {
                TextField("", text: $editText, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 15))
                    .focused($editFocused)
                    .onSubmit { commitEdit() }
                    .onExitCommand { editingID = nil }
                    .onChange(of: editFocused) { _, focused in
                        if !focused { commitEdit() }
                    }
            } else {
                Text(seg.text)
                    .font(.system(size: 15))
                    .lineSpacing(6)
                    .italic(!seg.isFinal)
                    .foregroundStyle(seg.isFinal ? Color.primary : Color.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { beginEdit(seg) }
            }

            if let lvl = seg.highlightLevel {
                Text("约匹配重点")
                    .font(.system(size: 11.5, weight: .medium))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(lvl == .red ? Color.red.opacity(0.14) : Color.yellow.opacity(0.28)))
                    .foregroundStyle(lvl == .red ? Color(nsColor: .systemRed) : Color.primary)
            }

            if seg.isSentToWriter {
                Image(systemName: "checkmark")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .help("已整理进笔记")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(isJumped ? Color.accentColor.opacity(0.14) : rowTint(seg.highlightLevel))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(isJumped ? Color.accentColor.opacity(0.5) : Color.clear, lineWidth: 1)
        )
        .animation(.easeInOut(duration: 0.25), value: isJumped)
        .contextMenu {
            Button("编辑") { beginEdit(seg) }
            Button("复制") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(seg.text, forType: .string)
            }
            Divider()
            Button("删除", role: .destructive) { state.deleteSegment(id: seg.id) }
        }
    }

    private func beginEdit(_ seg: TranscriptSegment) {
        guard seg.isFinal else { return }
        editText = seg.text
        editingID = seg.id
        editFocused = true
    }

    private func commitEdit() {
        guard let id = editingID else { return }
        editingID = nil
        let trimmed = editText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { state.updateSegmentText(id: id, text: trimmed) }
    }

    private func highlightAccentColor(_ level: HighlightLevel?) -> Color {
        switch level {
        case .yellow: return .yellow
        case .red: return Color(nsColor: .systemRed)
        case .none: return .clear
        }
    }

    private func rowTint(_ level: HighlightLevel?) -> Color {
        switch level {
        case .yellow: return Color.yellow.opacity(0.08)
        case .red: return Color.red.opacity(0.06)
        case .none: return .clear
        }
    }

    private func channelShortLabel(_ ch: AudioChannelTag, isBackfill: Bool) -> String {
        if isBackfill { return "前置" }
        switch ch {
        case .microphone: return "麦克风"
        case .systemAudio: return "系统"
        case .file: return "文件"
        }
    }

    private func channelColor(_ ch: AudioChannelTag, isBackfill: Bool) -> Color {
        if isBackfill { return .orange }
        switch ch {
        case .microphone: return .blue
        case .systemAudio: return .purple
        case .file: return .orange
        }
    }
}

// MARK: - Floating Glass Bottom Pill (ONLY when recording OR playing audio)

private struct FloatingGlassActivityPill: View {
    @Environment(AppState.self) private var state
    @State private var scrubbing = false
    @State private var scrubTime: Double = 0
    @State private var pulse = false

    private var hasPlayback: Bool { state.playback.loadedURL != nil }
    private var hasBoth: Bool { hasPlayback && state.isRecording }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: hasBoth ? 18 : 999, style: .continuous)
        VStack(spacing: 0) {
            if hasPlayback {
                playbackRow
            }
            if hasBoth {
                Divider().opacity(0.45).padding(.horizontal, 14)
            }
            if state.isRecording {
                liveRecordingRow
            }
        }
        .background(.regularMaterial, in: shape)
        .overlay(shape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.10), radius: 14, y: 4)
        .frame(maxWidth: 640)
    }

    private var playbackRow: some View {
        let pb = state.playback
        let duration = max(pb.duration, 1)
        return HStack(spacing: 10) {
            Button {
                pb.togglePlayPause()
            } label: {
                Image(systemName: pb.isPlaying ? "pause.fill" : "play.fill")
                    .font(.callout)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.borderless)

            Text("\(formatTimestamp(scrubbing ? scrubTime : pb.currentTime)) / \(formatTimestamp(pb.duration))")
                .font(.system(size: 12.5).monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize()

            Slider(
                value: Binding(
                    get: { scrubbing ? scrubTime : min(pb.currentTime, duration) },
                    set: { scrubTime = $0 }),
                in: 0...duration,
                onEditingChanged: { editing in
                    if editing {
                        scrubTime = pb.currentTime
                        scrubbing = true
                    } else {
                        scrubbing = false
                        pb.seek(to: scrubTime)
                    }
                })
            .controlSize(.mini)

            if let err = pb.errorMessage {
                Text(err).font(.caption2).foregroundStyle(.red).lineLimit(1)
            }

            Button {
                pb.stop()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("关闭回放")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }

    private var liveRecordingRow: some View {
        let segs = state.session.segments
        let current = segs.last(where: { !$0.isFinal }) ?? segs.last
        let threshold = max(1, state.chunkingConfig.minCharsToSend)
        let pending = state.pendingChars

        return HStack(spacing: 10) {
            Circle()
                .fill(Color.red)
                .frame(width: 7, height: 7)
                .opacity(pulse ? 0.35 : 1.0)
                .onAppear {
                    withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                        pulse = true
                    }
                }

            Text(current?.text ?? "正在聆听…")
                .font(.system(size: 13.5))
                .italic(current?.isFinal == false)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)

            if pending > 0 {
                HStack(spacing: 8) {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.secondary.opacity(0.20))
                            Capsule()
                                .fill(Color.accentColor.opacity(0.80))
                                .frame(width: geo.size.width * CGFloat(min(1, Double(pending) / Double(threshold))))
                        }
                    }
                    .frame(width: 48, height: 3.5)
                    .help("待整理 \(pending) 字（达到 \(threshold) 字自动整理）")

                    Button("立即整理 ⌘↩") {
                        state.flushPendingChunkManually()
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .disabled(state.isGeneratingDraft)
                    .fixedSize()
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }
}
