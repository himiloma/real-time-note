import AppKit
import SwiftUI

func formatTimestamp(_ t: TimeInterval) -> String {
    let total = max(0, Int(t.rounded(.down)))
    let h = total / 3600
    let m = (total % 3600) / 60
    let s = total % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
}

/// Center pane: minimalist editorial reading canvas with on-demand playback bar, live ticker, and collapsible raw drawer.
struct TranscriptPaneView: View {
    @Environment(AppState.self) private var state
    @State private var isDropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            if let progress = state.importProgress {
                importProgressBar(progress)
                Divider()
            }

            ZStack {
                EditorialReadingCanvas()

                if isDropTargeted {
                    dropOverlay
                }
            }
            .background(Color(nsColor: .textBackgroundColor))

            // On-demand bottom area: takes ZERO vertical space when idle!
            if state.playback.loadedURL != nil {
                Divider()
                MinimalPlaybackBar()
            }

            if state.isRecording || !state.session.segments.isEmpty {
                Divider()
                LiveStatusAndRawBar()
            }

            if state.showRawDrawer && (!state.session.segments.isEmpty || state.isRecording) {
                Divider()
                RawTranscriptDrawerView()
                    .frame(height: 224)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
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
        return RoundedRectangle(cornerRadius: 12)
            .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [8, 5]))
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.accentColor.opacity(0.07)))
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
            .padding(16)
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

// MARK: - Editorial Reading Canvas

private struct EditorialReadingCanvas: View {
    @Environment(AppState.self) private var state
    @State private var lastTailBlockID: UUID?

    var body: some View {
        let blocks = state.session.cleanedBlocks
        let preview = state.streamingBlockPreview

        ScrollViewReader { proxy in
            ZStack(alignment: .top) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Color.clear.frame(height: 0).id("top")

                        DocumentHeaderView()

                        Divider()
                            .opacity(0.45)
                            .padding(.top, 14)
                            .padding(.bottom, 22)

                        if blocks.isEmpty && preview == nil {
                            canvasEmptyState
                        } else {
                            LazyVStack(alignment: .leading, spacing: 20) {
                                ForEach(blocks) { block in
                                    EditorialBlockView(block: block)
                                        .id(block.id)
                                }
                                if let preview {
                                    StreamingEditorialBlockView(text: preview, status: state.writerStatusMessage)
                                        .id("streaming")
                                }
                                Color.clear.frame(height: 12).id("bottom")
                            }
                        }
                    }
                    .frame(maxWidth: 740, alignment: .leading)
                    .padding(.horizontal, 36)
                    .padding(.top, 26)
                    .padding(.bottom, 32)
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: blocks.last?.id) { oldTail, newTail in
                    // Only scroll to bottom when a NEW block is appended at the live tail;
                    // prepending backfilled blocks at the top does NOT change blocks.last?.id.
                    guard newTail != nil, newTail != oldTail else { return }
                    lastTailBlockID = newTail
                    scrollToBottomIfLive(proxy)
                }
                .onChange(of: preview) { _, newPreview in
                    if newPreview != nil { scrollToBottomIfLive(proxy) }
                }
                .onAppear {
                    lastTailBlockID = blocks.last?.id
                }

                // Floating subtle top chip when background backfill prepends blocks
                if state.newlyBackfilledBlockCount > 0 {
                    backfillArrivedChip(proxy: proxy)
                        .padding(.top, 12)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: state.newlyBackfilledBlockCount > 0)
        }
    }

    private func scrollToBottomIfLive(_ proxy: ScrollViewProxy) {
        guard state.isRecording || state.isGeneratingDraft else { return }
        withAnimation(.easeOut(duration: 0.22)) {
            proxy.scrollTo("bottom", anchor: .bottom)
        }
    }

    private func backfillArrivedChip(proxy: ScrollViewProxy) -> some View {
        HStack(spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.28)) {
                    proxy.scrollTo("top", anchor: .top)
                }
                state.clearNewBackfillBadge()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.up")
                        .font(.caption2.weight(.semibold))
                    Text("已补录 \(state.newlyBackfilledBlockCount) 段前置内容")
                        .font(.caption.weight(.medium))
                }
            }
            .buttonStyle(.plain)

            Button {
                state.clearNewBackfillBadge()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("关闭提示")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.28), lineWidth: 1))
        .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
    }

    @ViewBuilder
    private var canvasEmptyState: some View {
        if state.hasTranscript {
            VStack(alignment: .leading, spacing: 14) {
                Text("已有 \(state.session.segments.count) 句逐字原稿")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                Text("整理后将自动去除口头禅、重复与停顿，并按话题分段呈现为清晰易读的笔记。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineSpacing(4)
                Button {
                    state.washPendingTranscript()
                } label: {
                    Label("整理全文", systemImage: "sparkles")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!state.hasUnwashedSegments || state.isGeneratingDraft)
            }
            .padding(.top, 24)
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
            .padding(.top, 72)
        }
    }
}

// MARK: - Scrolling Document Header

private struct DocumentHeaderView: View {
    @Environment(AppState.self) private var state
    @State private var showGlossary = false
    @State private var glossaryText = ""
    @State private var showPriorSummary = false

    var body: some View {
        @Bindable var state = state
        VStack(alignment: .leading, spacing: 10) {
            TextField(AppState.defaultSessionTitle, text: $state.session.title)
                .textFieldStyle(.plain)
                .font(.system(size: 22, weight: .bold))

            // Single subtle muted metadata & inline controls row
            HStack(spacing: 10) {
                Text(state.session.createdAt, format: .dateTime.month().day().hour().minute())
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if state.session.audioTracks.count > 1 {
                    Button {
                        showPriorSummary.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.caption2)
                            Text(multiTrackPillLabel)
                                .font(.caption)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.accentColor.opacity(0.11)))
                        .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .popover(isPresented: $showPriorSummary, arrowEdge: .bottom) {
                        PriorContextPopoverView()
                    }
                    .help("查看多轨时间线与前情摘要")
                } else if state.totalSessionDuration > 0 {
                    Text("· \(formatTimestamp(state.totalSessionDuration))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                // Style menu (精简可读 ▾ / 保真圆润 ▾)
                Menu {
                    Picker("整理风格", selection: Binding(
                        get: { state.session.cleaningStyle },
                        set: { state.setCleaningStyle($0) }
                    )) {
                        ForEach(CleaningStyle.allCases) { style in
                            Text(style.displayName).tag(style)
                        }
                    }
                    .pickerStyle(.inline)
                } label: {
                    HStack(spacing: 3) {
                        Text(state.session.cleaningStyle.displayName)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("整理风格：精简可读 / 保真圆润")

                // Highlight menu (重点高亮 ▾)
                Menu {
                    Toggle("开启实时重点高亮", isOn: $state.chunkingConfig.enableLiveHighlight)
                    Divider()
                    Picker("高亮配色", selection: $state.chunkingConfig.highlightColorScheme) {
                        ForEach(HighlightColorScheme.allCases) { scheme in
                            Text(scheme.displayName).tag(scheme)
                        }
                    }
                    .pickerStyle(.inline)
                    if state.chunkingConfig.enableLiveHighlight,
                       state.chunkingConfig.highlightColorScheme == .twoTier,
                       !state.chunkSlotIsStrong {
                        Divider()
                        Text("当前实时整理模型为轻量模型，将自动采用单色或规则高亮")
                    }
                } label: {
                    HStack(spacing: 4) {
                        if state.chunkingConfig.enableLiveHighlight {
                            Circle()
                                .fill(state.chunkingConfig.highlightColorScheme == .red ? Color.red : Color.yellow)
                                .frame(width: 6, height: 6)
                        }
                        Text("重点高亮")
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                    }
                    .font(.caption)
                    .foregroundStyle(state.chunkingConfig.enableLiveHighlight ? Color.primary : Color.secondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("设置实时重点语句高亮")

                // Session glossary button (热词)
                Button {
                    glossaryText = state.session.sessionGlossaryTerms.joined(separator: "\n")
                    showGlossary.toggle()
                } label: {
                    HStack(spacing: 3) {
                        Text("热词")
                        if !state.session.sessionGlossaryTerms.isEmpty {
                            Text("\(state.session.sessionGlossaryTerms.count)")
                                .font(.caption2.monospacedDigit())
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.secondary.opacity(0.18)))
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showGlossary, arrowEdge: .bottom) {
                    glossaryPopover
                }
                .help("维护本场笔记专用术语与人名热词")

                // 整理全文 — ONLY shown when unorganized raw segments exist
                if state.hasUnwashedSegments {
                    Button {
                        state.washPendingTranscript()
                    } label: {
                        Label("整理全文", systemImage: "sparkles")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(state.isGeneratingDraft)
                    .help("将尚未整理的逐字原稿分批整理成笔记")
                }
            }
        }
    }

    private var multiTrackPillLabel: String {
        let backfillCount = state.session.audioTracks.filter { $0.kind == .backfillFile }.count
        let hasLive = state.session.audioTracks.contains { $0.kind == .liveRecording }
        if backfillCount > 0 && hasLive {
            return backfillCount == 1 ? "前置1 → 实时" : "\(backfillCount) 段前置 → 实时"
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

private struct PriorContextPopoverView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("多轨时间线与前情摘要")
                .font(.headline)

            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(state.session.audioTracks.enumerated()), id: \.element.id) { idx, track in
                    HStack(spacing: 8) {
                        Image(systemName: track.kind == .liveRecording ? "mic.fill" : "doc.waveform")
                            .font(.caption)
                            .foregroundStyle(track.kind == .liveRecording ? Color.red : Color.accentColor)
                            .frame(width: 14)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(track.displayName.isEmpty ? "音轨 \(idx + 1)" : track.displayName)
                                .font(.callout)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text("起点 \(formatTimestamp(track.timelineOffset)) · 时长 \(formatTimestamp(track.duration))")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(trackStatusLabel(track))
                            .font(.caption2)
                            .foregroundStyle(track.status == .failed ? Color.red : Color.secondary)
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
                    .frame(maxHeight: 160)
                }
            }
        }
        .padding(14)
        .frame(width: 340)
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
        case .failed: return track.errorMessage ?? "失败"
        }
    }
}

// MARK: - Article-Style Cleaned Block (No heavy cards / drop shadows)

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

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Topic subheading + subtle timestamp + hover micro-toolbar
            HStack(alignment: .center, spacing: 8) {
                if let topic = block.topic, !topic.isEmpty {
                    HStack(spacing: 8) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(Color.accentColor.opacity(0.65))
                            .frame(width: 3, height: 15)
                        Text(topic)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                    }
                }

                // Faded timestamp (brightens on hover, clicks to replay)
                Button {
                    state.playAudio(at: block.startTime)
                } label: {
                    HStack(spacing: 4) {
                        Text(formatTimestamp(block.startTime))
                            .font(.caption.monospacedDigit())
                        if isFromBackfill {
                            Text("前置")
                                .font(.system(size: 10))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.secondary.opacity(0.12)))
                        }
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(isHovered && state.hasPlayableAudio ? Color.accentColor : Color.secondary.opacity(0.6))
                .help(state.hasPlayableAudio ? "从 \(formatTimestamp(block.startTime)) 回放音频" : "无对应音频可回放")

                Spacer(minLength: 8)

                // Hover-only floating micro-toolbar
                if !isEditing {
                    HStack(spacing: 4) {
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
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color(nsColor: .controlBackgroundColor).opacity(0.9))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                    )
                    .opacity(isHovered || showHighlightPopover ? 1 : 0)
                    .allowsHitTesting(isHovered || showHighlightPopover)
                }
            }

            if isEditing {
                VStack(alignment: .trailing, spacing: 8) {
                    TextEditor(text: $editText)
                        .font(.system(size: 15))
                        .lineSpacing(6)
                        .frame(minHeight: 96)
                        .scrollContentBackground(.hidden)
                        .padding(8)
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
                Text(HighlightedText.attributed(block.text, scheme: state.chunkingConfig.highlightColorScheme, fontSize: 15))
                    .font(.system(size: 15))
                    .lineSpacing(7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .onTapGesture(count: 2) { beginEdit() }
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
            Divider()
            Button("删除段落", role: .destructive) { state.deleteCleanedBlock(id: block.id) }
        }
    }

    private func beginEdit() {
        editText = block.text
        isEditing = true
    }

    private func copyPlainText() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(HighlightMarkup.stripMarkers(block.text), forType: .string)
    }
}

// MARK: - Sentence-Level Manual Highlight Popover (#9)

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

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(status.isEmpty ? "正在整理笔记…" : status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !text.isEmpty {
                Text(HighlightMarkup.stripMarkers(text))
                    .font(.system(size: 15))
                    .lineSpacing(7)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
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

// MARK: - On-Demand Minimalist Playback Bar

private struct MinimalPlaybackBar: View {
    @Environment(AppState.self) private var state
    @State private var scrubbing = false
    @State private var scrubTime: Double = 0

    var body: some View {
        let pb = state.playback
        let duration = max(pb.duration, 1)
        HStack(spacing: 10) {
            Button {
                pb.togglePlayPause()
            } label: {
                Image(systemName: pb.isPlaying ? "pause.fill" : "play.fill")
                    .font(.callout)
            }
            .buttonStyle(.borderless)

            Text("\(formatTimestamp(scrubbing ? scrubTime : pb.currentTime)) / \(formatTimestamp(pb.duration))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)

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
            .controlSize(.small)

            if let err = pb.errorMessage {
                Text(err).font(.caption2).foregroundStyle(.red).lineLimit(1)
            }

            Button {
                pb.stop()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("关闭回放条")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(.bar)
    }
}

// MARK: - Ultra-Slim Bottom Live Ticker & Raw Drawer Toggle

private struct LiveStatusAndRawBar: View {
    @Environment(AppState.self) private var state

    var body: some View {
        let segs = state.session.segments
        let current = segs.last(where: { !$0.isFinal }) ?? segs.last
        let threshold = max(1, state.chunkingConfig.minCharsToSend)
        let pending = state.pendingChars

        HStack(spacing: 10) {
            if state.isRecording {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 6, height: 6)
                    Text(current?.text ?? "正在聆听…")
                        .font(.caption)
                        .italic(current?.isFinal == false)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Spacer(minLength: 0)
            }

            if pending > 0 {
                HStack(spacing: 8) {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.secondary.opacity(0.18))
                            Capsule()
                                .fill(Color.accentColor.opacity(0.75))
                                .frame(width: geo.size.width * CGFloat(min(1, Double(pending) / Double(threshold))))
                        }
                    }
                    .frame(width: 52, height: 3)
                    .help("待整理 \(pending) 字（达到 \(threshold) 字自动整理）")

                    Button("立即整理 ⌘↩") {
                        state.flushPendingChunkManually()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                    .disabled(state.isGeneratingDraft)
                }
            }

            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    state.showRawDrawer.toggle()
                }
            } label: {
                HStack(spacing: 4) {
                    Text("逐字原稿 (\(segs.count))")
                    Image(systemName: state.showRawDrawer ? "chevron.down" : "chevron.up")
                        .font(.system(size: 9, weight: .semibold))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help(state.showRawDrawer ? "收起逐字原稿" : "展开逐字原稿")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(.bar)
    }
}

// MARK: - Collapsible Bottom Drawer (Layer 1 Raw Transcript)

private struct RawTranscriptDrawerView: View {
    @Environment(AppState.self) private var state
    @State private var editingID: UUID?
    @State private var editText = ""
    @FocusState private var editFocused: Bool

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(state.session.segments) { seg in
                        row(seg)
                            .id(seg.id)
                    }
                    Color.clear.frame(height: 1).id("rawBottom")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))
            .onChange(of: state.session.segments.last?.id) { _, _ in scrollToEnd(proxy) }
            .onChange(of: state.session.segments.last?.text) { _, _ in scrollToEnd(proxy) }
            .onAppear { proxy.scrollTo("rawBottom", anchor: .bottom) }
        }
    }

    private func scrollToEnd(_ proxy: ScrollViewProxy) {
        guard editingID == nil, state.isRecording || state.isImportingFile else { return }
        proxy.scrollTo("rawBottom", anchor: .bottom)
    }

    @ViewBuilder
    private func row(_ seg: TranscriptSegment) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            // Highlight back-mapping accent indicator
            RoundedRectangle(cornerRadius: 1.5)
                .fill(highlightAccentColor(seg.highlightLevel))
                .frame(width: 3, height: 14)

            Button {
                state.playAudio(at: seg.startTime)
            } label: {
                Text(formatTimestamp(seg.startTime))
                    .font(.caption.monospacedDigit())
            }
            .buttonStyle(.plain)
            .foregroundStyle(state.hasPlayableAudio ? Color.accentColor : Color.secondary)
            .frame(width: 44, alignment: .leading)
            .help("从此处回放音频")

            Text(channelShortLabel(seg.channel))
                .font(.caption2)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().fill(channelColor(seg.channel).opacity(0.14)))
                .foregroundStyle(channelColor(seg.channel))

            if editingID == seg.id {
                TextField("", text: $editText, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .font(.callout)
                    .focused($editFocused)
                    .onSubmit { commitEdit() }
                    .onExitCommand { editingID = nil }
                    .onChange(of: editFocused) { _, focused in
                        if !focused { commitEdit() }
                    }
            } else {
                Text(seg.text)
                    .font(.callout)
                    .italic(!seg.isFinal)
                    .foregroundStyle(seg.isFinal ? Color.primary : Color.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { beginEdit(seg) }
            }

            if let lvl = seg.highlightLevel {
                Text("约匹配重点")
                    .font(.system(size: 10, weight: .medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(lvl == .red ? Color.red.opacity(0.14) : Color.yellow.opacity(0.28)))
                    .foregroundStyle(lvl == .red ? Color(nsColor: .systemRed) : Color.primary)
            }

            if seg.isSentToWriter {
                Image(systemName: "checkmark")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .help("已整理进笔记")
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(rowTint(seg.highlightLevel))
        )
        .contextMenu {
            Button("编辑") { beginEdit(seg) }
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

    private func channelShortLabel(_ ch: AudioChannelTag) -> String {
        switch ch {
        case .microphone: return "麦克风"
        case .systemAudio: return "系统"
        case .file: return "文件"
        }
    }

    private func channelColor(_ ch: AudioChannelTag) -> Color {
        switch ch {
        case .microphone: return .blue
        case .systemAudio: return .purple
        case .file: return .orange
        }
    }
}
