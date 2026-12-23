import AppKit
import SwiftUI

/// Right inspector pane: authentic native macOS 26 intelligent document workspace.
struct DraftPaneView: View {
    @Environment(AppState.self) private var state
    @State private var showRaw = false
    @State private var confirmClear = false
    @State private var copiedFeedback = false
    @State private var showConversationSheet = false

    private var mode: WritingMode { state.selectedWritingMode }
    private var draft: String { state.session.draftMarkdown }

    private var activeConversationID: String? {
        let cid = (mode == .meetingMinutes ? state.session.minutesConversationId : state.session.agyConversationId)
        return (cid?.isEmpty == false) ? cid : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            unifiedHeaderBar
            Divider()

            if state.isGeneratingDraft {
                streamingStrip
                Divider()
            }

            bodyContent
            Divider()
            actionBar
        }
        .confirmationDialog("清空「\(mode.displayName)」的内容？", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("清空", role: .destructive) { state.clearDraft() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只会清空当前类型的文稿，其他文稿与整理笔记不受影响。")
        }
        .popover(isPresented: $showConversationSheet, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 8) {
                Text("当前对话标识")
                    .font(.headline)
                if let cid = activeConversationID {
                    Text(cid)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.1)))
                    Button("复制") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(cid, forType: .string)
                        showConversationSheet = false
                    }
                    .controlSize(.small)
                } else {
                    Text("当前文稿尚未建立持续对话上下文。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(14)
            .frame(width: 280)
        }
    }

    // MARK: - Unified Constant-Height Single-Row Header (Zero Layout Jump!)

    private var unifiedHeaderBar: some View {
        @Bindable var state = state
        let generatedCount = WritingMode.allCases.filter { !state.output(for: $0).isEmpty }.count

        return HStack(spacing: 10) {
            // Left: Equal-peer document type menu (all 6 modes in one clear flat hierarchy)
            Menu {
                Section("实时结构化") {
                    modeMenuButton(.meetingMinutes)
                }
                Section("成稿输出") {
                    modeMenuButton(.newsArticle)
                    modeMenuButton(.deepSummary)
                    modeMenuButton(.polishTranscript)
                    modeMenuButton(.interviewTranscript)
                }
                Section("其他") {
                    modeMenuButton(.custom)
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: modeIcon(mode))
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                    Text(mode.displayName)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.primary)
                    if !draft.isEmpty {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 6, height: 6)
                    }
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("切换智能文稿类型（当前已生成 \(generatedCount) 份文稿）")

            Spacer(minLength: 6)

            // Right: Mode-specific lightweight controls on the SAME fixed row (zero vertical jump)
            if mode == .meetingMinutes {
                Toggle("实时更新", isOn: $state.chunkingConfig.liveMergeMeetingMinutes)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(.system(size: 12.5))
                    .help(state.chunkSlotIsStrong
                          ? "录音整理新段落后自动增量更新会议纪要"
                          : "轻量模型增量追加要点，可随时点击右侧「归并」由深度模型统一整理")

                Button {
                    state.consolidateMeetingMinutesNow()
                } label: {
                    Label("归并", systemImage: "arrow.triangle.merge")
                        .font(.system(size: 12.5))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(state.isGeneratingDraft || draft.isEmpty || state.session.cleanedBlocks.isEmpty)
                .help("由深度撰稿模型对会议纪要进行全局去重、议题归并与待办刷新")
            } else if generatedCount > 1 {
                Text("已生成 \(generatedCount) 种文稿")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 46)
    }

    private func modeMenuButton(_ m: WritingMode) -> some View {
        let hasOutput = !state.output(for: m).isEmpty
        return Button {
            state.selectedWritingMode = m
        } label: {
            HStack {
                Label(hasOutput ? "\(m.displayName) · 已有文稿" : m.displayName, systemImage: modeIcon(m))
                if m == mode {
                    Image(systemName: "checkmark")
                }
            }
        }
    }

    private var streamingStrip: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(state.writerStatusMessage.isEmpty ? "正在生成文稿…" : state.writerStatusMessage)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Color.accentColor.opacity(0.06))
    }

    // MARK: - Body

    @ViewBuilder
    private var bodyContent: some View {
        if showRaw {
            TextEditor(text: Binding(
                get: { state.session.draftMarkdown },
                set: { state.setActiveDraft($0) }))
                .font(.system(size: 14.5, design: .monospaced))
                .lineSpacing(6)
                .scrollContentBackground(.hidden)
                .padding(16)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.55))
        } else if draft.isEmpty {
            VStack(spacing: 14) {
                Image(systemName: modeIcon(mode))
                    .font(.system(size: 32, weight: .ultraLight))
                    .foregroundStyle(.tertiary)
                Text("尚未生成「\(mode.displayName)」")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
                if state.session.cleanedBlocks.isEmpty && !state.hasTranscript {
                    Text("开始记录或导入音视频后，即可一键生成结构化文稿。")
                        .font(.system(size: 13))
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                }
                Button {
                    state.generateFullDraft(isFinalPolish: false)
                } label: {
                    Text("生成「\(mode.displayName)」")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(state.isGeneratingDraft || !(state.hasTranscript || !state.session.cleanedBlocks.isEmpty))
                .padding(.top, 2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(28)
        } else {
            ScrollView {
                MarkdownView(source: draft)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        }
    }

    // MARK: - Bottom Action Bar

    private var actionBar: some View {
        @Bindable var state = state
        return HStack(spacing: 8) {
            if state.isGeneratingDraft {
                Button {
                    state.cancelGeneration()
                } label: {
                    Label("停止", systemImage: "stop.fill")
                }
                .controlSize(.regular)
            } else {
                Button {
                    state.generateFullDraft(isFinalPolish: false)
                } label: {
                    Label(draft.isEmpty ? "生成" : "重新生成", systemImage: "sparkles")
                }
                .controlSize(.regular)
                .disabled(!(state.hasTranscript || !state.session.cleanedBlocks.isEmpty))

                Button {
                    state.generateFullDraft(isFinalPolish: true)
                } label: {
                    Label("审校", systemImage: "checkmark.seal")
                }
                .controlSize(.regular)
                .disabled(draft.isEmpty)
            }

            Spacer(minLength: 4)

            Button {
                state.copyDraftToClipboard()
                copiedFeedback = true
                Task {
                    try? await Task.sleep(for: .seconds(1.4))
                    copiedFeedback = false
                }
            } label: {
                Label(copiedFeedback ? "已复制" : "复制", systemImage: copiedFeedback ? "checkmark" : "doc.on.doc")
            }
            .controlSize(.regular)
            .disabled(draft.isEmpty)

            Menu {
                Toggle("附带整理笔记", isOn: $state.exportIncludeReadable)
                Toggle("附带逐字原稿", isOn: $state.exportIncludeTranscript)
                Divider()
                Button("导出 Markdown…") { state.exportMarkdown() }
            } label: {
                Label("导出", systemImage: "square.and.arrow.up")
            } primaryAction: {
                state.exportMarkdown()
            }
            .controlSize(.regular)
            .fixedSize()
            .disabled(draft.isEmpty && state.session.cleanedBlocks.isEmpty && state.session.segments.isEmpty)

            Menu {
                Button {
                    showRaw.toggle()
                } label: {
                    Label(showRaw ? "切换到阅读预览" : "切换到 Markdown 源码",
                          systemImage: showRaw ? "doc.richtext" : "chevron.left.forwardslash.chevron.right")
                }

                Button(role: .destructive) {
                    confirmClear = true
                } label: {
                    Label("清空当前文稿", systemImage: "trash")
                }
                .disabled(state.isGeneratingDraft || draft.isEmpty)

                if activeConversationID != nil {
                    Divider()
                    Button {
                        showConversationSheet = true
                    } label: {
                        Label("查看会话 ID", systemImage: "info.circle")
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("更多文稿选项")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(.bar)
    }

    private func modeIcon(_ m: WritingMode) -> String {
        switch m {
        case .meetingMinutes: return "list.bullet.clipboard"
        case .newsArticle: return "newspaper"
        case .deepSummary: return "lightbulb"
        case .polishTranscript: return "doc.plaintext"
        case .interviewTranscript: return "bubble.left.and.bubble.right"
        case .custom: return "slider.horizontal.3"
        }
    }
}

// MARK: - Native Markdown Renderer

struct MarkdownView: View {
    let source: String

    private enum Block {
        case heading(Int, String)
        case taskItem(Int, Bool, String)
        case bullet(Int, String)
        case numbered(String, String)
        case quote(String)
        case code(String)
        case rule
        case paragraph(String)
        case blank
    }

    private struct IndexedBlock: Identifiable {
        let id: Int
        let block: Block
    }

    private var blocks: [IndexedBlock] {
        var result: [Block] = []
        var inCode = false
        var codeBuffer: [String] = []
        for rawLine in source.components(separatedBy: "\n") {
            let line = rawLine.replacingOccurrences(of: "\r", with: "")
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if inCode {
                    result.append(.code(codeBuffer.joined(separator: "\n")))
                    codeBuffer = []
                }
                inCode.toggle()
                continue
            }
            if inCode { codeBuffer.append(line); continue }
            if trimmed.isEmpty { result.append(.blank); continue }
            if trimmed == "---" || trimmed == "***" || trimmed == "___" { result.append(.rule); continue }
            if let h = Self.headingLevel(trimmed) {
                result.append(.heading(h.0, h.1)); continue
            }
            let indent = line.prefix { $0 == " " || $0 == "\t" }.count / 2
            if trimmed.hasPrefix("- [ ] ") || trimmed.hasPrefix("* [ ] ") {
                result.append(.taskItem(indent, false, String(trimmed.dropFirst(6)))); continue
            }
            if trimmed.hasPrefix("- [x] ") || trimmed.hasPrefix("- [X] ")
                || trimmed.hasPrefix("* [x] ") || trimmed.hasPrefix("* [X] ") {
                result.append(.taskItem(indent, true, String(trimmed.dropFirst(6)))); continue
            }
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
                result.append(.bullet(indent, String(trimmed.dropFirst(2)))); continue
            }
            if let n = Self.numberedItem(trimmed) {
                result.append(.numbered(n.0, n.1)); continue
            }
            if trimmed.hasPrefix(">") {
                result.append(.quote(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces))); continue
            }
            result.append(.paragraph(trimmed))
        }
        if inCode { result.append(.code(codeBuffer.joined(separator: "\n"))) }
        return result.enumerated().map { IndexedBlock(id: $0.offset, block: $0.element) }
    }

    private static func headingLevel(_ s: String) -> (Int, String)? {
        let hashes = s.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes), s.dropFirst(hashes).first == " " else { return nil }
        return (hashes, s.dropFirst(hashes).trimmingCharacters(in: .whitespaces))
    }

    private static func numberedItem(_ s: String) -> (String, String)? {
        let digits = s.prefix { $0.isNumber }
        guard !digits.isEmpty, digits.count < 4 else { return nil }
        let rest = s.dropFirst(digits.count)
        guard rest.hasPrefix(". ") else { return nil }
        return ("\(digits).", String(rest.dropFirst(2)))
    }

    private func inline(_ text: String) -> Text {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace)
        if let attr = try? AttributedString(markdown: text, options: options) {
            return Text(attr)
        }
        return Text(text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(blocks) { item in
                switch item.block {
                case .heading(let level, let text):
                    inline(text)
                        .font(headingFont(level))
                        .fontWeight(.semibold)
                        .padding(.top, level <= 2 ? 12 : 6)
                case .taskItem(let indent, let checked, let text):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: checked ? "checkmark.square.fill" : "square")
                            .font(.system(size: 13.5))
                            .foregroundStyle(checked ? Color.accentColor : Color.secondary)
                        inline(text)
                            .font(.system(size: 15))
                            .lineSpacing(7)
                    }
                    .padding(.leading, CGFloat(indent) * 16 + 4)
                case .bullet(let indent, let text):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•").font(.system(size: 15)).foregroundStyle(.secondary)
                        inline(text)
                            .font(.system(size: 15))
                            .lineSpacing(7)
                    }
                    .padding(.leading, CGFloat(indent) * 16 + 4)
                case .numbered(let num, let text):
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(num).font(.system(size: 15)).monospacedDigit().foregroundStyle(.secondary)
                        inline(text)
                            .font(.system(size: 15))
                            .lineSpacing(7)
                    }
                    .padding(.leading, 4)
                case .quote(let text):
                    HStack(spacing: 10) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(Color.secondary.opacity(0.4))
                            .frame(width: 3)
                        inline(text)
                            .font(.system(size: 15))
                            .lineSpacing(7)
                            .foregroundStyle(.secondary)
                    }
                case .code(let text):
                    Text(text)
                        .font(.system(size: 13.5, design: .monospaced))
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 7).fill(Color.secondary.opacity(0.10)))
                case .rule:
                    Divider().padding(.vertical, 4)
                case .paragraph(let text):
                    inline(text)
                        .font(.system(size: 15))
                        .lineSpacing(7)
                case .blank:
                    Color.clear.frame(height: 4)
                }
            }
        }
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return .system(size: 21)
        case 2: return .system(size: 17.5)
        case 3: return .system(size: 16)
        default: return .system(size: 15)
        }
    }
}
