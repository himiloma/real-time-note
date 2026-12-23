import XCTest
@testable import RealTimeNote

final class WriterTests: XCTestCase {

    // MARK: - Helpers

    private func seg(_ text: String, start: TimeInterval = 0, final: Bool = true, sent: Bool = false,
                     channel: AudioChannelTag = .microphone) -> TranscriptSegment {
        TranscriptSegment(startTime: start, endTime: start + 1, text: text, isFinal: final,
                          channel: channel, isSentToWriter: sent)
    }

    private func makeTempDir() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("RealTimeNoteTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    // MARK: - evaluateAutoFlush

    func testAutoFlushBelowThresholdReturnsNil() {
        var cfg = ChunkingConfig()
        cfg.minCharsToSend = 20
        let segs = [seg("短句")]
        XCTAssertNil(WritingPipeline.evaluateAutoFlush(segments: segs, lastSegmentDate: Date(), now: Date(), config: cfg))
    }

    func testAutoFlushAtThresholdReturnsUnsentFinals() {
        var cfg = ChunkingConfig()
        cfg.minCharsToSend = 10
        let a = seg("1234567890")        // 10 chars, final, unsent
        let b = seg("已发送的内容内容内容内容", sent: true)
        let c = seg("临时结果临时结果", final: false)
        let d = seg("   ")
        let r = WritingPipeline.evaluateAutoFlush(segments: [a, b, c, d], lastSegmentDate: Date(), now: Date(), config: cfg)
        XCTAssertEqual(r?.map(\.id), [a.id])
    }

    func testAutoFlushSilenceRule() {
        var cfg = ChunkingConfig()
        cfg.minCharsToSend = 100
        cfg.minCharsOnPause = 5
        cfg.silencePauseSeconds = 4
        let now = Date()
        let segs = [seg("六个字符哦哦")]  // 6 chars
        XCTAssertNil(WritingPipeline.evaluateAutoFlush(segments: segs, lastSegmentDate: now.addingTimeInterval(-3), now: now, config: cfg))
        XCTAssertNotNil(WritingPipeline.evaluateAutoFlush(segments: segs, lastSegmentDate: now.addingTimeInterval(-4), now: now, config: cfg))
        // nil last date never triggers the silence rule
        XCTAssertNil(WritingPipeline.evaluateAutoFlush(segments: segs, lastSegmentDate: nil, now: now, config: cfg))
        // pause but too few chars
        cfg.minCharsOnPause = 7
        XCTAssertNil(WritingPipeline.evaluateAutoFlush(segments: segs, lastSegmentDate: now.addingTimeInterval(-10), now: now, config: cfg))
    }

    func testAutoFlushEmpty() {
        XCTAssertNil(WritingPipeline.evaluateAutoFlush(segments: [], lastSegmentDate: nil, now: Date(), config: ChunkingConfig()))
    }

    // MARK: - splitLongTranscript

    func testSplitEmptyAndShort() {
        XCTAssertEqual(WritingPipeline.splitLongTranscript("", maxChars: 100, overlapChars: 10), [])
        XCTAssertEqual(WritingPipeline.splitLongTranscript("  \n ", maxChars: 100, overlapChars: 10), [])
        XCTAssertEqual(WritingPipeline.splitLongTranscript("你好世界。", maxChars: 100, overlapChars: 10), ["你好世界。"])
    }

    func testSplitRespectsMaxCharsAndCoversAllSentences() {
        let sentences = (1...60).map { "这是第\($0)句话的内容。" }
        let text = sentences.joined()
        let pieces = WritingPipeline.splitLongTranscript(text, maxChars: 80, overlapChars: 20)
        XCTAssertGreaterThan(pieces.count, 1)
        for p in pieces { XCTAssertLessThanOrEqual(p.count, 80) }
        // Every sentence must appear in at least one piece, whole.
        for s in sentences {
            XCTAssertTrue(pieces.contains(where: { $0.contains(s) }), "missing \(s)")
        }
        // Pieces start at sentence boundaries.
        for p in pieces { XCTAssertTrue(p.hasPrefix("这是第"), "piece starts mid-sentence: \(p.prefix(10))") }
        // Sentence order preserved by first appearance.
        var lastIndex = -1
        for s in sentences {
            let idx = pieces.firstIndex(where: { $0.contains(s) })!
            XCTAssertGreaterThanOrEqual(idx, lastIndex)
            lastIndex = idx
        }
    }

    func testSplitOverlapCarriesTrailingContext() {
        let sentences = (1...40).map { "第\(String(format: "%02d", $0))句话。" } // 6 chars each
        let text = sentences.joined()
        let pieces = WritingPipeline.splitLongTranscript(text, maxChars: 30, overlapChars: 12)
        XCTAssertGreaterThan(pieces.count, 2)
        for i in 1..<pieces.count {
            let prev = pieces[i - 1]
            // the last sentence of the previous piece must start the next piece
            let lastSentence = sentences.last(where: { prev.hasSuffix($0) })
            XCTAssertNotNil(lastSentence)
            XCTAssertTrue(pieces[i].hasPrefix(lastSentence!) || pieces[i].contains(lastSentence!))
            XCTAssertLessThanOrEqual(pieces[i].count, 30)
        }
    }

    func testSplitWithoutOverlapHasNoDuplicates() {
        let sentences = (1...30).map { "第\(String(format: "%02d", $0))句话。" }
        let pieces = WritingPipeline.splitLongTranscript(sentences.joined(), maxChars: 30, overlapChars: 0)
        XCTAssertEqual(pieces.joined(), sentences.joined())
    }

    func testSplitHardSplitsOversizedSentence() {
        let text = String(repeating: "字", count: 250)
        let pieces = WritingPipeline.splitLongTranscript(text, maxChars: 100, overlapChars: 0)
        XCTAssertEqual(pieces.count, 3)
        for p in pieces { XCTAssertLessThanOrEqual(p.count, 100) }
        XCTAssertEqual(pieces.joined().count, 250)
    }

    func testSplitHardSplitWithOverlapStillTerminatesAndBounded() {
        let text = String(repeating: "字", count: 500)
        let pieces = WritingPipeline.splitLongTranscript(text, maxChars: 100, overlapChars: 30)
        XCTAssertGreaterThan(pieces.count, 4)
        for p in pieces { XCTAssertLessThanOrEqual(p.count, 100) }
    }

    func testSplitPrefersParagraphBoundaries() {
        let lines = (1...10).map { "[00:\(String(format: "%02d", $0))] 第\($0)段发言内容。" }
        let pieces = WritingPipeline.splitLongTranscript(lines.joined(separator: "\n"), maxChars: 45, overlapChars: 0)
        for p in pieces {
            XCTAssertLessThanOrEqual(p.count, 45)
            for line in p.components(separatedBy: "\n") {
                XCTAssertTrue(lines.contains(line), "line was cut: \(line)")
            }
        }
    }

    func testSplitEnglishSentencesOnPeriodSpace() {
        let text = "First sentence here. Second sentence here. Third sentence here. Fourth sentence here."
        let pieces = WritingPipeline.splitLongTranscript(text, maxChars: 45, overlapChars: 0)
        XCTAssertGreaterThan(pieces.count, 1)
        for p in pieces { XCTAssertTrue(p.hasSuffix("."), p) }
    }

    // MARK: - parseStreamLine

    func testParseInitLine() {
        let line = #"{"event":"init","conversation_id":"11111111-2222-3333-4444-555555555555","init":{"model":"gemini-4-neon-high","cwd":"/tmp","tools":["a","b"],"permission_mode":"default"}}"#
        XCTAssertEqual(AntigravityBridge.parseStreamLine(line),
                       .initEvent(conversationId: "11111111-2222-3333-4444-555555555555"))
    }

    func testParseVeryLongInitLine() {
        let tools = (0..<4000).map { "\"tool_number_\($0)\"" }.joined(separator: ",")
        let line = #"{"event":"init","conversation_id":"abc-123","init":{"model":"m","cwd":"/x","tools":["# + tools + #"],"permission_mode":"p"}}"# + "\r\r\n"
        XCTAssertGreaterThan(line.count, 50_000)
        XCTAssertEqual(AntigravityBridge.parseStreamLine(line), .initEvent(conversationId: "abc-123"))
    }

    func testParseTextDeltaAgentResponse() {
        let line = #"{"event":"step_update","step_update":{"conversation_id":"c","step_index":1,"state":"ACTIVE","step_type":"agent_response","text_delta":"OK"}}"#
        XCTAssertEqual(AntigravityBridge.parseStreamLine(line), .textDelta("OK"))
    }

    func testParseTextDeltaNewlineOnlyDoneStepIsKept() {
        let line = #"{"event":"step_update","step_update":{"conversation_id":"c","step_index":1,"state":"DONE","step_type":"agent_response","text_delta":"\n"}}"# + "\r\n"
        XCTAssertEqual(AntigravityBridge.parseStreamLine(line), .textDelta("\n"))
    }

    func testParseIgnoresOtherStepTypesAndGarbage() {
        let user = #"{"event":"step_update","step_update":{"conversation_id":"c","step_index":0,"state":"DONE","step_type":"user_input","text_delta":"hi"}}"#
        XCTAssertEqual(AntigravityBridge.parseStreamLine(user), .ignored)
        let tool = #"{"event":"step_update","step_update":{"step_type":"run_command","state":"ACTIVE"}}"#
        XCTAssertEqual(AntigravityBridge.parseStreamLine(tool), .ignored)
        XCTAssertEqual(AntigravityBridge.parseStreamLine(""), .ignored)
        XCTAssertEqual(AntigravityBridge.parseStreamLine("  \r\n"), .ignored)
        XCTAssertEqual(AntigravityBridge.parseStreamLine("not json"), .ignored)
        XCTAssertEqual(AntigravityBridge.parseStreamLine(#"{"event":"unknown"}"#), .ignored)
        XCTAssertEqual(AntigravityBridge.parseStreamLine("{broken"), .ignored)
    }

    func testParseResultSuccess() {
        let line = #"{"event":"result","result":{"conversation_id":"cid-1","status":"SUCCESS","response":"完整 回复\n第二行","duration_seconds":4.06,"num_turns":1,"usage":{"input":1}}}"# + "\r\n"
        XCTAssertEqual(AntigravityBridge.parseStreamLine(line),
                       .result(response: "完整 回复\n第二行", conversationId: "cid-1", success: true, errorMessage: nil))
    }

    func testParseResultFailure() {
        let line = #"{"event":"result","result":{"conversation_id":"cid-2","status":"ERROR","response":"","error":"quota exceeded"}}"#
        XCTAssertEqual(AntigravityBridge.parseStreamLine(line),
                       .result(response: "", conversationId: "cid-2", success: false, errorMessage: "quota exceeded"))
        let noMsg = #"{"event":"result","result":{"status":"FAILED"}}"#
        if case let .result(_, _, success, message) = AntigravityBridge.parseStreamLine(noMsg) {
            XCTAssertFalse(success)
            XCTAssertNotNil(message)
        } else {
            XCTFail("expected result")
        }
    }

    // MARK: - agy output helpers

    func testParseModelSlugsIgnoresSpinnerGarbage() {
        let out = "\u{1B}[?25l⠋ Fetching models...\r⠙ Fetching models...\r\u{1B}[2K\u{1B}[?25h\n"
            + "gemini-4-neon-high            Gemini Neon (High)\n"
            + "gemini-4-carbon-high          Gemini Carbon (High)\n"
            + "claude-sonnet-5-5-high        Claude Sonnet 5.5 (High)\n"
            + "Available models:\n"
        XCTAssertEqual(AntigravityBridge.parseModelSlugs(out),
                       ["gemini-4-neon-high", "gemini-4-carbon-high", "claude-sonnet-5-5-high"])
        XCTAssertEqual(AntigravityBridge.parseModelSlugs("Please login first"), [])
        // Non-TTY output is tab separated with CRLF line endings.
        let tabbed = "Fetching available models...\r\ngemini-4-neon-high\tGemini Neon (High)\r\nclaude-sonnet-5-5-low\tClaude Sonnet 5.5 (Low)\r\n"
        XCTAssertEqual(AntigravityBridge.parseModelSlugs(tabbed), ["gemini-4-neon-high", "claude-sonnet-5-5-low"])
    }

    func testParseVersionAndStderrFilter() {
        XCTAssertEqual(AntigravityBridge.parseVersion("1.6.2\n"), "1.6.2")
        let noisy = "I1223 10:00:00.123 foo.go:1] starting\nW1223 10:00:00.456 foo.go:2] slow\nError: not logged in\n"
        XCTAssertEqual(AntigravityBridge.usefulStderr(noisy), "Error: not logged in")
        XCTAssertTrue(AntigravityBridge.looksLikeAuthProblem("Please sign in"))
    }

    // MARK: - Templates

    func testBuiltInTemplates() {
        let t = WritingPipeline.builtInTemplates
        XCTAssertEqual(t.count, 6)
        XCTAssertEqual(t.map(\.mode), [.meetingMinutes, .newsArticle, .deepSummary, .polishTranscript, .interviewTranscript, .custom])
        XCTAssertEqual(t.map(\.name), ["会议纪要", "新闻通稿", "深度总结", "完整润色稿", "采访实录", "自定义"])
        XCTAssertEqual(t.map(\.mode), WritingMode.allCases)
        for h in ["## 议题进展", "## 核心要点", "## 已达成决议", "## 待办 Action Items", "## 未决问题"] {
            XCTAssertTrue(t[0].systemPrompt.contains(h), h)
        }
        for h in ["核心结论", "论点拆解", "关键数据与洞见", "延伸思考"] {
            XCTAssertTrue(t[2].systemPrompt.contains(h), h)
        }
        XCTAssertTrue(t[1].systemPrompt.contains("倒金字塔"))
        XCTAssertTrue(t.allSatisfy { $0.isBuiltIn })
        XCTAssertTrue(t.allSatisfy { !$0.systemPrompt.isEmpty && !$0.incrementalPrompt.isEmpty && !$0.finalPassPrompt.isEmpty })
        XCTAssertEqual(Set(t.map(\.id)).count, 6)
    }

    func testTemplateLookupFallsBackToBuiltIn() {
        var custom = WritingPipeline.template(for: .newsArticle, in: [])
        custom.name = "我的通稿"
        custom.isBuiltIn = false
        XCTAssertEqual(WritingPipeline.template(for: .newsArticle, in: [custom]).name, "我的通稿")
        XCTAssertEqual(WritingPipeline.template(for: .deepSummary, in: [custom]).mode, .deepSummary)
        XCTAssertEqual(WritingPipeline.template(for: .custom, in: []).name, "自定义")
    }

    // MARK: - Layer 2/3 helpers

    func testExtractTailSentences() {
        XCTAssertEqual(WritingPipeline.extractTailSentences(from: ""), "")
        XCTAssertEqual(WritingPipeline.extractTailSentences(from: "   \n "), "")
        XCTAssertEqual(WritingPipeline.extractTailSentences(from: "第一句。第二句！第三句？"), "第二句！第三句？")
        XCTAssertEqual(WritingPipeline.extractTailSentences(from: "第一句。第二句！第三句？", maxSentences: 1), "第三句？")
        XCTAssertEqual(WritingPipeline.extractTailSentences(from: "只有一句。"), "只有一句。")
        XCTAssertEqual(WritingPipeline.extractTailSentences(from: "前面完整。后面没说完"), "前面完整。后面没说完")
        XCTAssertEqual(WritingPipeline.extractTailSentences(from: "他说“好的。”然后走了。"), "他说“好的。”然后走了。")
        XCTAssertEqual(WritingPipeline.extractTailSentences(from: "段一。\n\n段二没有标点\n段三。"), "段二没有标点段三。")
        XCTAssertEqual(WritingPipeline.extractTailSentences(from: "Hello world. How are you? Fine."), "How are you? Fine.")
        XCTAssertEqual(WritingPipeline.extractTailSentences(from: "等等……好吧。"), "等等……好吧。")
        let long = String(repeating: "字", count: 300)
        let capped = WritingPipeline.extractTailSentences(from: "开头。" + long)
        XCTAssertLessThanOrEqual(capped.count, 125)
        XCTAssertTrue(capped.hasSuffix(String(repeating: "字", count: 100)))
    }

    func testMergedGlossary() {
        XCTAssertEqual(WritingPipeline.mergedGlossary(global: [" 通义千问 ", "", "Antigravity"],
                                                      session: ["Antigravity", "  ", "张三", "通义千问"]),
                       ["通义千问", "Antigravity", "张三"])
        XCTAssertEqual(WritingPipeline.mergedGlossary(global: [], session: []), [])
    }

    func testParseTopic() {
        XCTAssertEqual(WritingPipeline.parseTopic(from: "【话题】预算讨论\n正文第一行\n第二行").topic, "预算讨论")
        XCTAssertEqual(WritingPipeline.parseTopic(from: "【话题】预算讨论\n正文第一行\n第二行").text, "正文第一行\n第二行")
        XCTAssertEqual(WritingPipeline.parseTopic(from: "【话题】：A\n正文").topic, "A")
        let none = WritingPipeline.parseTopic(from: "  只有正文  ")
        XCTAssertNil(none.topic)
        XCTAssertEqual(none.text, "只有正文")
        // a topic marker that is not on the first line stays part of the body
        XCTAssertNil(WritingPipeline.parseTopic(from: "正文\n【话题】X\n后文").topic)
    }

    func testDefaultCleaningPromptsAreAntiFiller() {
        let cfg = ChunkingConfig()
        XCTAssertTrue(cfg.cleaningSystemPromptConcise.contains("口水填充词"))
        XCTAssertTrue(cfg.cleaningSystemPromptFaithful.contains("口水填充词"))
    }

    /// Replies with scripted text (cycling) and records requests.
    private final class ScriptedProvider: DraftingProvider, @unchecked Sendable {
        let supportsNativeConversationMemory: Bool
        private let replies: [String]
        private let replyCid: String?
        private let lock = NSLock()
        private var _requests: [DraftingRequest] = []
        var requests: [DraftingRequest] { lock.lock(); defer { lock.unlock() }; return _requests }
        init(replies: [String], stateful: Bool = false, replyCid: String? = nil) {
            self.replies = replies
            self.supportsNativeConversationMemory = stateful
            self.replyCid = stateful ? (replyCid ?? "scripted-conv") : nil
        }
        func cancelCurrent() {}
        func stream(_ request: DraftingRequest) -> AsyncThrowingStream<AgyStreamEvent, Error> {
            lock.lock(); _requests.append(request); let n = _requests.count; lock.unlock()
            let text = replies[(n - 1) % replies.count]
            let cid = replyCid
            return AsyncThrowingStream { c in
                c.yield(.textDelta(text))
                c.yield(.completed(fullText: text, conversationId: cid))
                c.finish()
            }
        }
    }

    func testWashChunkPromptContentForBothStylesAndSlot1Only() async throws {
        var cfg = ChunkingConfig()
        cfg.glossaryTerms = ["通义千问"]
        for style in CleaningStyle.allCases {
            let a = ScriptedProvider(replies: ["【话题】预算讨论\n洗好的正文。"], stateful: true)
            let b = ScriptedProvider(replies: ["不应被调用"])
            let pipeline = WritingPipeline(providerResolver: { s in s.agyModel == "A" ? a : b })
            let r = try await pipeline.washChunk(
                segments: [seg("嗯那个我们预算", start: 65), seg("就是说三百万", start: 70)],
                style: style, previousContext: "上一段的结尾。", config: cfg, sessionGlossary: ["张三", "通义千问"],
                slot: slot("A"), onPartial: { _ in })
            XCTAssertEqual(r.topic, "预算讨论")
            XCTAssertEqual(r.text, "洗好的正文。")
            XCTAssertEqual(b.requests.count, 0)
            let req = try XCTUnwrap(a.requests.first)
            let expectedSystem = style == .conciseReadable ? cfg.cleaningSystemPromptConcise : cfg.cleaningSystemPromptFaithful
            XCTAssertTrue(req.systemPrompt.contains(expectedSystem))
            XCTAssertTrue(req.systemPrompt.contains("术语参考表"))
            XCTAssertTrue(req.systemPrompt.contains("张三"))
            XCTAssertEqual(req.systemPrompt.components(separatedBy: "通义千问").count - 1, 1) // de-duplicated
            XCTAssertTrue(req.userPrompt.contains("上一段的结尾。"))
            XCTAssertTrue(req.userPrompt.contains("请勿重复输出前文内容"))
            XCTAssertTrue(req.userPrompt.contains("[01:05] 嗯那个我们预算"))
            XCTAssertTrue(req.userPrompt.contains("[01:10] 就是说三百万"))
            XCTAssertTrue(req.userPrompt.contains("不要调用任何工具"))
            XCTAssertNil(req.conversationId)
        }
    }

    func testWashChunkOmitsContextBlockWhenEmptyAndStripsThinking() async throws {
        let a = ScriptedProvider(replies: ["<think>想</think>\n只有正文"])
        let pipeline = WritingPipeline(providerResolver: { _ in a })
        let r = try await pipeline.washChunk(segments: [seg("你好", start: 1)], style: .conciseReadable,
                                             previousContext: "", config: ChunkingConfig(), sessionGlossary: [],
                                             slot: slot("A"), onPartial: { _ in })
        XCTAssertNil(r.topic)
        XCTAssertEqual(r.text, "只有正文")
        XCTAssertFalse(a.requests[0].userPrompt.contains("【前文衔接】"))
    }

    func testWashChunkErrors() async {
        let empty = ScriptedProvider(replies: ["  "])
        let pipeline = WritingPipeline(providerResolver: { _ in empty })
        do {
            _ = try await pipeline.washChunk(segments: [seg("你好", start: 1)], style: .conciseReadable,
                                             previousContext: "", config: ChunkingConfig(), sessionGlossary: [],
                                             slot: slot("A"), onPartial: { _ in })
            XCTFail("expected error")
        } catch {
            guard case WritingPipelineError.emptyResponse = error else { return XCTFail("\(error)") }
        }
        do {
            _ = try await pipeline.washChunk(segments: [seg("x", final: false)], style: .conciseReadable,
                                             previousContext: "", config: ChunkingConfig(), sessionGlossary: [],
                                             slot: slot("A"), onPartial: { _ in })
            XCTFail("expected error")
        } catch {
            guard case WritingPipelineError.noContent = error else { return XCTFail("\(error)") }
        }
    }

    func testBatchSegmentsForWashing() {
        let segs = (0..<30).map { seg(String(repeating: "字", count: 120), start: TimeInterval($0 * 10)) }
        let batches = WritingPipeline.batchSegmentsForWashing(segs.shuffled())
        XCTAssertGreaterThan(batches.count, 3)
        XCTAssertEqual(batches.flatMap { $0 }.map(\.id), segs.map(\.id))      // sorted, nothing lost
        for b in batches.dropLast() {
            let chars = b.reduce(0) { $0 + $1.text.count }
            XCTAssertGreaterThanOrEqual(chars, 400)
            XCTAssertLessThanOrEqual(chars, 600)
        }
        // one giant segment stays whole
        let giant = WritingPipeline.batchSegmentsForWashing([seg(String(repeating: "长", count: 1500))])
        XCTAssertEqual(giant.count, 1)
        // non-final / blank segments are dropped
        XCTAssertEqual(WritingPipeline.batchSegmentsForWashing([seg("x", final: false), seg("  ")]).count, 0)
    }

    func testWashSegmentsInBatchesHandsOffTailAndBuildsBlocks() async throws {
        let a = ScriptedProvider(replies: ["【话题】主题一\n第一块开头。第一块中间。第一块结尾。",
                                           "第二块正文。",
                                           "【话题】主题三\n第三块。"])
        let pipeline = WritingPipeline(providerResolver: { _ in a })
        let segs = (0..<9).map { seg(String(repeating: "字", count: 150), start: TimeInterval($0 * 10)) }
        final class Collector: @unchecked Sendable {
            let l = NSLock(); var blocks: [CleanedBlock] = []; var progress: [String] = []
            func add(_ b: CleanedBlock) { l.lock(); blocks.append(b); l.unlock() }
            func note(_ s: String) { l.lock(); progress.append(s); l.unlock() }
        }
        let col = Collector()
        try await pipeline.washSegmentsInBatches(
            segments: segs, style: .faithfulPolished, config: ChunkingConfig(), sessionGlossary: [],
            slot: slot("A"), previousContext: "种子上下文。",
            onProgress: { col.note($0) }, onBlock: { col.add($0) })
        let n = a.requests.count
        XCTAssertGreaterThanOrEqual(n, 3)
        XCTAssertEqual(col.blocks.count, n)
        XCTAssertEqual(col.progress, (1...n).map { "正在洗稿 (\($0)/\(n))..." })
        // context hand-off
        XCTAssertTrue(a.requests[0].userPrompt.contains("种子上下文。"))
        XCTAssertTrue(a.requests[1].userPrompt.contains("第一块中间。第一块结尾。"))
        XCTAssertFalse(a.requests[1].userPrompt.contains("第一块开头。"))
        XCTAssertTrue(a.requests[2].userPrompt.contains("第二块正文。"))
        // block fields
        let first = col.blocks[0]
        XCTAssertEqual(first.topic, "主题一")
        XCTAssertEqual(first.text, "第一块开头。第一块中间。第一块结尾。")
        XCTAssertEqual(first.style, .faithfulPolished)
        XCTAssertEqual(first.startTime, 0)
        XCTAssertEqual(first.sourceSegmentIDs.first, segs[0].id)
        XCTAssertEqual(col.blocks.flatMap(\.sourceSegmentIDs), segs.map(\.id))
        XCTAssertNil(col.blocks[1].topic)
        XCTAssertEqual(col.blocks.last?.endTime, segs.last?.endTime)
        XCTAssertTrue(a.requests.allSatisfy { $0.conversationId == nil })
    }

    func testMeetingMinutesMergePrompts() async throws {
        let minutes = "## 议题进展\n- x\n## 核心要点\n## 已达成决议\n## 待办 Action Items\n## 未决问题"
        let block = CleanedBlock(startTime: 125, endTime: 160, topic: "预算", text: "预算定为三百万。",
                                 sourceSegmentIDs: [], style: .conciseReadable)
        // stateless provider: existing minutes inlined, conversation not used
        let stateless = ScriptedProvider(replies: ["新纪要"])
        var pipeline = WritingPipeline(providerResolver: { _ in stateless })
        var r = try await pipeline.mergeMeetingMinutesIncrement(
            newBlock: block, existingMinutes: minutes, config: ChunkingConfig(), sessionGlossary: ["张三"],
            slot: slot("A"), conversationId: "agy-cid", onPartial: { _ in })
        var req = stateless.requests[0]
        for h in ["## 议题进展", "## 核心要点", "## 已达成决议", "## 待办 Action Items", "## 未决问题"] {
            XCTAssertTrue(req.systemPrompt.contains(h), h)
        }
        XCTAssertTrue(req.userPrompt.contains("- x"))
        XCTAssertTrue(req.userPrompt.contains("[02:05]【预算】"))
        XCTAssertTrue(req.userPrompt.contains("预算定为三百万。"))
        XCTAssertTrue(req.userPrompt.contains("张三"))
        XCTAssertTrue(req.userPrompt.contains("- [ ] 负责人 / 事项 / 期限"))
        XCTAssertNil(req.conversationId)
        XCTAssertEqual(r.minutes, "新纪要")
        XCTAssertEqual(r.conversationId, "agy-cid")

        // stateful + conversation: existing minutes are NOT resent
        let stateful = ScriptedProvider(replies: ["新纪要2"], stateful: true, replyCid: "next-cid")
        pipeline = WritingPipeline(providerResolver: { _ in stateful })
        r = try await pipeline.mergeMeetingMinutesIncrement(
            newBlock: block, existingMinutes: minutes, config: ChunkingConfig(), sessionGlossary: [],
            slot: slot("A"), conversationId: "agy-cid", onPartial: { _ in })
        req = stateful.requests[0]
        XCTAssertFalse(req.userPrompt.contains("- x"))
        XCTAssertEqual(req.conversationId, "agy-cid")
        XCTAssertTrue(req.userPrompt.contains("预算定为三百万。"))
        XCTAssertEqual(r.conversationId, "next-cid")

        // stateful but no conversation yet: inline existing minutes
        r = try await pipeline.mergeMeetingMinutesIncrement(
            newBlock: block, existingMinutes: minutes, config: ChunkingConfig(), sessionGlossary: [],
            slot: slot("A"), conversationId: nil, onPartial: { _ in })
        XCTAssertTrue(stateful.requests[1].userPrompt.contains("- x"))
        XCTAssertNil(stateful.requests[1].conversationId)

        // no existing minutes: create a first version
        _ = try await pipeline.mergeMeetingMinutesIncrement(
            newBlock: block, existingMinutes: "", config: ChunkingConfig(), sessionGlossary: [],
            slot: slot("A"), conversationId: nil, onPartial: { _ in })
        XCTAssertTrue(stateful.requests[2].userPrompt.contains("创建首版纪要"))
    }

    func testGenerateFullPrefersCleanedBlocks() async throws {
        let b = ScriptedProvider(replies: ["成稿"])
        let pipeline = WritingPipeline(providerResolver: { _ in b })
        let blocks = [
            CleanedBlock(startTime: 70, endTime: 80, topic: "第二话题", text: "洗稿第二块。", sourceSegmentIDs: [], style: .conciseReadable),
            CleanedBlock(startTime: 5, endTime: 9, topic: nil, text: "洗稿第一块。", sourceSegmentIDs: [], style: .conciseReadable)
        ]
        let r = try await pipeline.generateFull(
            segments: [seg("原始速记内容", start: 1)], cleanedBlocks: blocks, sessionGlossary: ["张三"],
            template: WritingPipeline.builtInTemplates[0], config: ChunkingConfig(),
            chunkSummarySlot: slot("A"), finalDraftSlot: slot("A"), conversationId: nil, isFinalPolish: false,
            currentDraft: "", onProgress: { _ in }, onPartial: { _ in })
        XCTAssertEqual(r.draft, "成稿")
        let prompt = b.requests[0].userPrompt
        XCTAssertTrue(prompt.contains("[00:05]\n洗稿第一块。\n\n[01:10]【第二话题】\n洗稿第二块。"))
        XCTAssertFalse(prompt.contains("原始速记内容"))
        XCTAssertTrue(prompt.contains("张三"))

        // empty cleaned blocks => raw segments, exactly as before
        let b2 = ScriptedProvider(replies: ["成稿"])
        let p2 = WritingPipeline(providerResolver: { _ in b2 })
        _ = try await p2.generateFull(
            segments: [seg("原始速记内容", start: 1)], cleanedBlocks: [], sessionGlossary: [],
            template: WritingPipeline.builtInTemplates[0], config: ChunkingConfig(),
            chunkSummarySlot: slot("A"), finalDraftSlot: slot("A"), conversationId: nil, isFinalPolish: false,
            currentDraft: "", onProgress: { _ in }, onPartial: { _ in })
        XCTAssertTrue(b2.requests[0].userPrompt.contains("[00:01] 原始速记内容"))
    }

    func testGenerateFullWithOnlyCleanedBlocksNoSegments() async throws {
        let b = ScriptedProvider(replies: ["成稿"])
        let pipeline = WritingPipeline(providerResolver: { _ in b })
        let block = CleanedBlock(startTime: 0, endTime: 5, text: "仅洗稿内容。", sourceSegmentIDs: [], style: .faithfulPolished)
        let r = try await pipeline.generateFull(
            segments: [], cleanedBlocks: [block], sessionGlossary: [], template: WritingPipeline.builtInTemplates[0],
            config: ChunkingConfig(), chunkSummarySlot: slot("A"), finalDraftSlot: slot("A"),
            conversationId: nil, isFinalPolish: false, currentDraft: "", onProgress: { _ in }, onPartial: { _ in })
        XCTAssertEqual(r.draft, "成稿")
    }

    // MARK: - Codable compatibility

    func testLegacyKeyPointsModeDecodesToDeepSummary() throws {
        let modes = try JSONDecoder().decode([WritingMode].self, from: Data(#"["keyPoints","meetingMinutes","newsArticle"]"#.utf8))
        XCTAssertEqual(modes, [.deepSummary, .meetingMinutes, .newsArticle])
        XCTAssertEqual(WritingMode.allCases.count, 6)
    }

    func testOldSessionJSONDecodesWithNewDefaults() throws {
        let id = UUID()
        let json = """
        {"id":"\(id.uuidString)","title":"旧会话","createdAt":"2025-01-02T03:04:05Z","updatedAt":"2025-01-02T03:04:06Z",
         "sourceDescription":"麦克风","segments":[],"draftMarkdown":"# 旧稿","agyConversationId":"old-cid",
         "writingMode":"keyPoints","engineKind":"whisperKit"}
        """
        let dir = makeTempDir()
        try Data(json.utf8).write(to: dir.appendingPathComponent("\(id.uuidString).json"))
        let loaded = try XCTUnwrap(SessionStore(directory: dir).load(id: id))
        XCTAssertEqual(loaded.title, "旧会话")
        XCTAssertEqual(loaded.writingMode, .deepSummary)
        XCTAssertEqual(loaded.draftMarkdown, "# 旧稿")
        XCTAssertEqual(loaded.cleanedBlocks, [])
        XCTAssertEqual(loaded.outputsByMode, [:])
        XCTAssertEqual(loaded.cleaningStyle, .conciseReadable)
        XCTAssertNil(loaded.audioFilePath)
        XCTAssertEqual(loaded.sessionGlossaryTerms, [])
        XCTAssertNil(loaded.minutesConversationId)
        XCTAssertEqual(SessionStore(directory: dir).listSessions().count, 1)
    }

    func testSessionNewFieldsRoundTrip() throws {
        let store = SessionStore(directory: makeTempDir())
        let whole = Date(timeIntervalSince1970: 1_800_000_000)
        var s = NoteSession(title: "新", createdAt: whole, updatedAt: whole, writingMode: .meetingMinutes)
        s.cleanedBlocks = [CleanedBlock(startTime: 1, endTime: 2, topic: "话题", text: "洗稿", sourceSegmentIDs: [UUID()],
                                        style: .faithfulPolished, createdAt: whole)]
        s.outputsByMode = ["meetingMinutes": "## 议题进展"]
        s.cleaningStyle = .faithfulPolished
        s.audioFilePath = "/tmp/a.wav"
        s.sessionGlossaryTerms = ["张三"]
        s.minutesConversationId = "min-cid"
        try store.save(s)
        XCTAssertEqual(store.load(id: s.id), s)
    }

    func testOldChunkingConfigJSONDecodes() throws {
        let cfg = try JSONDecoder().decode(ChunkingConfig.self, from: Data(#"{"minCharsToSend":100,"glossaryTerms":["甲"]}"#.utf8))
        XCTAssertEqual(cfg.minCharsToSend, 100)
        XCTAssertEqual(cfg.glossaryTerms, ["甲"])
        XCTAssertEqual(cfg.silencePauseSeconds, ChunkingConfig().silencePauseSeconds)
        XCTAssertEqual(cfg.cleaningSystemPromptConcise, ChunkingConfig.defaultCleaningPromptConcise)
        XCTAssertEqual(cfg.cleaningSystemPromptFaithful, ChunkingConfig.defaultCleaningPromptFaithful)
        XCTAssertTrue(cfg.liveMergeMeetingMinutes)
    }

    func testExportMarkdownLayersAndReadable() {
        var s = NoteSession(title: "会", sourceDescription: "麦克风", draftMarkdown: "镜像草稿", writingMode: .meetingMinutes)
        s.outputsByMode = ["meetingMinutes": "## 议题进展\n纪要正文", "newsArticle": "别的模式"]
        s.cleanedBlocks = [
            CleanedBlock(startTime: 70, endTime: 80, topic: "第二", text: "洗稿B", sourceSegmentIDs: [], style: .conciseReadable),
            CleanedBlock(startTime: 5, endTime: 9, topic: nil, text: "洗稿A", sourceSegmentIDs: [], style: .conciseReadable)
        ]
        s.segments = [TranscriptSegment(startTime: 3, endTime: 4, text: "原始句", isFinal: true, channel: .microphone)]

        let plain = SessionStore.exportMarkdown(session: s, includeTranscript: false)
        XCTAssertTrue(plain.contains("纪要正文"))
        XCTAssertFalse(plain.contains("镜像草稿"))
        XCTAssertFalse(plain.contains("别的模式"))
        XCTAssertFalse(plain.contains("可读内容"))
        XCTAssertFalse(plain.contains("洗稿A"))

        let full = SessionStore.exportMarkdown(session: s, includeTranscript: true, includeReadable: true)
        XCTAssertTrue(full.contains("## 可读内容"))
        XCTAssertTrue(full.contains("### [00:05]\n\n洗稿A"))
        XCTAssertTrue(full.contains("### [01:10] 第二\n\n洗稿B"))
        let output = full.range(of: "纪要正文")!.lowerBound
        let readable = full.range(of: "## 可读内容")!.lowerBound
        let raw = full.range(of: "<details>")!.lowerBound
        XCTAssertLessThan(output, readable)
        XCTAssertLessThan(readable, raw)
        XCTAssertLessThan(full.range(of: "洗稿A")!.lowerBound, full.range(of: "洗稿B")!.lowerBound)

        // falls back to draftMarkdown when the mode has no cached output
        s.outputsByMode = [:]
        XCTAssertTrue(SessionStore.exportMarkdown(session: s, includeTranscript: false).contains("镜像草稿"))
        // readable flag with no blocks adds nothing
        s.cleanedBlocks = []
        XCTAssertFalse(SessionStore.exportMarkdown(session: s, includeTranscript: false, includeReadable: true).contains("可读内容"))
    }

    // MARK: - Prompts

    func testIncrementalRequestWithAndWithoutConversation() {
        var cfg = ChunkingConfig()
        cfg.glossaryTerms = ["Antigravity", "通义千问"]
        let tmpl = WritingPipeline.builtInTemplates[0]
        let fresh = WritingPipeline.buildIncrementalRequest(chunkText: "[00:01] 你好", template: tmpl, config: cfg,
                                                            conversationId: nil, currentDraft: "旧稿正文")
        XCTAssertTrue(fresh.systemPrompt.contains(tmpl.systemPrompt))
        XCTAssertTrue(fresh.userPrompt.contains("旧稿正文"))
        XCTAssertTrue(fresh.userPrompt.contains("通义千问"))
        XCTAssertTrue(fresh.userPrompt.contains("[00:01] 你好"))
        XCTAssertTrue(fresh.userPrompt.contains("不要调用任何工具"))
        XCTAssertNil(fresh.conversationId)

        let resumed = WritingPipeline.buildIncrementalRequest(chunkText: "[00:01] 你好", template: tmpl, config: cfg,
                                                              conversationId: "cid", currentDraft: "旧稿正文")
        XCTAssertFalse(resumed.userPrompt.contains("旧稿正文"))
        XCTAssertTrue(resumed.userPrompt.contains("[00:01] 你好"))
        XCTAssertEqual(resumed.conversationId, "cid")
    }

    func testFormatTranscript() {
        let segs = [seg("第二句", start: 75), seg("第一句", start: 5), seg("临时", start: 6, final: false)]
        XCTAssertEqual(WritingPipeline.formatTranscript(segs), "[00:05] 第一句\n[01:15] 第二句")
    }

    func testCleanOutputStripsThinkingAndFences() {
        XCTAssertEqual(WritingPipeline.cleanOutput("<think>推理过程\n更多</think>\n\n# 标题\n正文"), "# 标题\n正文")
        XCTAssertEqual(WritingPipeline.cleanOutput("<think>还在思考"), "")
        XCTAssertEqual(WritingPipeline.cleanOutput("推理结束</think>正文"), "正文")
        XCTAssertEqual(WritingPipeline.cleanOutput("```markdown\n# 标题\n正文\n```"), "# 标题\n正文")
        XCTAssertEqual(WritingPipeline.cleanOutput("  普通  "), "普通")
    }

    // MARK: - SSE / OpenAI-compatible helpers

    func testParseSSELine() {
        typealias P = OpenAICompatibleProvider
        XCTAssertEqual(P.parseSSELine(#"data: {"choices":[{"index":0,"delta":{"content":"你好"}}]}"#), .delta("你好"))
        XCTAssertEqual(P.parseSSELine(#"data:{"choices":[{"delta":{"content":"x"}}]}"# + "\r"), .delta("x"))
        XCTAssertEqual(P.parseSSELine("data: [DONE]"), .done)
        XCTAssertEqual(P.parseSSELine("data:[DONE]\r\n"), .done)
        XCTAssertEqual(P.parseSSELine(""), .ignored)
        XCTAssertEqual(P.parseSSELine("   "), .ignored)
        XCTAssertEqual(P.parseSSELine(": keep-alive"), .ignored)
        XCTAssertEqual(P.parseSSELine("event: message"), .ignored)
        XCTAssertEqual(P.parseSSELine("data: {not json"), .ignored)
        XCTAssertEqual(P.parseSSELine("data: "), .ignored)
        // role-only / finish chunks
        XCTAssertEqual(P.parseSSELine(#"data: {"choices":[{"delta":{"role":"assistant"}}]}"#), .ignored)
        XCTAssertEqual(P.parseSSELine(#"data: {"choices":[{"delta":{},"finish_reason":"stop"}]}"#), .ignored)
        XCTAssertEqual(P.parseSSELine(#"data: {"choices":[]}"#), .ignored)
        // reasoning-only deltas are ignored
        XCTAssertEqual(P.parseSSELine(#"data: {"choices":[{"delta":{"reasoning_content":"思考中"}}]}"#), .ignored)
        XCTAssertEqual(P.parseSSELine(#"data: {"choices":[{"delta":{"reasoning_content":"思考","content":"答"}}]}"#), .delta("答"))
        XCTAssertEqual(P.parseSSELine(#"data: {"choices":[{"delta":{"content":null}}]}"#), .ignored)
    }

    func testNormalizeBaseURLAndModelList() {
        XCTAssertEqual(OpenAICompatibleProvider.normalizeBaseURL("  http://127.0.0.1:11434/v1/  "), "http://127.0.0.1:11434/v1")
        XCTAssertEqual(OpenAICompatibleProvider.normalizeBaseURL("http://x/v1///"), "http://x/v1")
        let json = #"{"object":"list","data":[{"id":"zeta"},{"id":"alpha"},{"id":"alpha"},{"object":"model"}]}"#
        XCTAssertEqual(OpenAICompatibleProvider.parseModelList(Data(json.utf8)), ["alpha", "zeta"])
        XCTAssertEqual(OpenAICompatibleProvider.parseModelList(Data("garbage".utf8)), [])
    }

    final class StubURLProtocol: URLProtocol {
        nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, Data))?
        nonisolated(unsafe) static var lastRequest: URLRequest?
        nonisolated(unsafe) static var lastBody: Data?
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Self.lastRequest = request
            if let stream = request.httpBodyStream {
                stream.open()
                var data = Data()
                var buf = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let n = stream.read(&buf, maxLength: buf.count)
                    if n <= 0 { break }
                    data.append(buf, count: n)
                }
                stream.close()
                Self.lastBody = data
            } else {
                Self.lastBody = request.httpBody
            }
            let (status, body) = Self.handler?(request) ?? (500, Data())
            let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "text/event-stream"])!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    private func stubSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: cfg)
    }

    func testOpenAIProviderStreamsSSEAndSendsRequest() async throws {
        let sse = """
        : comment
        data: {"choices":[{"delta":{"role":"assistant"}}]}

        data: {"choices":[{"delta":{"reasoning_content":"想一想"}}]}

        data: {"choices":[{"delta":{"content":"你"}}]}

        data: {"choices":[{"delta":{"content":"好"}}]}

        data: [DONE]

        """
        StubURLProtocol.handler = { _ in (200, Data(sse.utf8)) }
        let provider = OpenAICompatibleProvider(baseURL: "http://stub.local/v1/", model: "m1", apiKey: "sk-test",
                                                session: stubSession())
        XCTAssertFalse(provider.supportsNativeConversationMemory)
        var deltas: [String] = []
        var completed: String?
        for try await ev in provider.stream(DraftingRequest(systemPrompt: "SYS", userPrompt: "USER")) {
            switch ev {
            case .textDelta(let d): deltas.append(d)
            case .completed(let t, let cid): completed = t; XCTAssertNil(cid)
            default: break
            }
        }
        XCTAssertEqual(deltas, ["你", "好"])
        XCTAssertEqual(completed, "你好")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.absoluteString, "http://stub.local/v1/chat/completions")
        XCTAssertEqual(StubURLProtocol.lastRequest?.value(forHTTPHeaderField: "Authorization"), "Bearer sk-test")
        let body = try XCTUnwrap(StubURLProtocol.lastBody)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(obj["model"] as? String, "m1")
        XCTAssertEqual(obj["stream"] as? Bool, true)
        let messages = try XCTUnwrap(obj["messages"] as? [[String: String]])
        XCTAssertEqual(messages.map { $0["role"] }, ["system", "user"])
        XCTAssertEqual(messages.last?["content"], "USER")
    }

    func testOpenAIProviderHTTPErrorIsReadable() async {
        StubURLProtocol.handler = { _ in (401, Data(#"{"error":{"message":"Invalid API key"}}"#.utf8)) }
        let provider = OpenAICompatibleProvider(baseURL: "http://stub.local/v1", model: "m", apiKey: "",
                                                session: stubSession())
        do {
            for try await _ in provider.stream(DraftingRequest(systemPrompt: "", userPrompt: "hi")) {}
            XCTFail("expected error")
        } catch {
            let msg = error.localizedDescription
            XCTAssertTrue(msg.contains("401"), msg)
            XCTAssertTrue(msg.contains("Invalid API key"), msg)
        }
        XCTAssertNil(StubURLProtocol.lastRequest?.value(forHTTPHeaderField: "Authorization"))
    }

    func testNetworkErrorMapping() {
        let refused = OpenAICompatibleProvider.mapNetworkError(URLError(.cannotConnectToHost), baseURL: "http://127.0.0.1:1/v1")
        XCTAssertEqual(refused.localizedDescription, "无法连接到 http://127.0.0.1:1/v1，请确认服务已启动")
        XCTAssertTrue(OpenAICompatibleProvider.mapNetworkError(URLError(.cancelled), baseURL: "x") is CancellationError)
        XCTAssertTrue(OpenAICompatibleProvider.mapNetworkError(URLError(.timedOut), baseURL: "x").localizedDescription.contains("超时"))
    }

    func testFetchModelsViaStub() async throws {
        StubURLProtocol.handler = { _ in (200, Data(#"{"data":[{"id":"b"},{"id":"a"}]}"#.utf8)) }
        let models = try await OpenAICompatibleProvider.fetchModels(baseURL: "http://stub.local/v1/", apiKey: "k",
                                                                    session: stubSession())
        XCTAssertEqual(models, ["a", "b"])
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.absoluteString, "http://stub.local/v1/models")
        XCTAssertEqual(StubURLProtocol.lastRequest?.value(forHTTPHeaderField: "Authorization"), "Bearer k")
    }

    // MARK: - Local model path detection

    func testDetectModelFormat() throws {
        let dir = makeTempDir()
        let gguf = dir.appendingPathComponent("Model.Q4.GGUF")
        try Data("x".utf8).write(to: gguf)
        let txt = dir.appendingPathComponent("notes.txt")
        try Data("x".utf8).write(to: txt)
        let mlxConfig = dir.appendingPathComponent("mlx-a", isDirectory: true)
        try FileManager.default.createDirectory(at: mlxConfig, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: mlxConfig.appendingPathComponent("config.json"))
        let mlxSafe = dir.appendingPathComponent("mlx-b", isDirectory: true)
        try FileManager.default.createDirectory(at: mlxSafe, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: mlxSafe.appendingPathComponent("model-00001.safetensors"))
        let empty = dir.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)

        XCTAssertEqual(LocalModelPathProvider.detectModelFormat(at: gguf.path), .gguf)
        XCTAssertEqual(LocalModelPathProvider.detectModelFormat(at: txt.path), .unknown)
        XCTAssertEqual(LocalModelPathProvider.detectModelFormat(at: mlxConfig.path), .mlxDirectory)
        XCTAssertEqual(LocalModelPathProvider.detectModelFormat(at: mlxSafe.path), .mlxDirectory)
        XCTAssertEqual(LocalModelPathProvider.detectModelFormat(at: empty.path), .unknown)
        XCTAssertEqual(LocalModelPathProvider.detectModelFormat(at: dir.appendingPathComponent("missing").path), .unknown)
        XCTAssertEqual(LocalModelPathProvider.detectModelFormat(at: ""), .unknown)
    }

    func testLocalModelErrorsMentionInstallCommands() {
        XCTAssertTrue(LocalModelError.runtimeMissing(format: .gguf).localizedDescription.contains("brew install llama.cpp"))
        XCTAssertTrue(LocalModelError.runtimeMissing(format: .mlxDirectory).localizedDescription.contains("pip3 install mlx-lm"))
        XCTAssertFalse(LocalModelError.unknownFormat("/x").localizedDescription.isEmpty)
    }

    func testLocalProviderUnknownFormatThrowsClearError() async {
        let dir = makeTempDir()
        let txt = dir.appendingPathComponent("a.txt")
        try? Data("x".utf8).write(to: txt)
        let provider = LocalModelPathProvider(modelPath: txt.path, customRuntimeBinaryPath: "")
        do {
            for try await _ in provider.stream(DraftingRequest(systemPrompt: "", userPrompt: "hi")) {}
            XCTFail("expected error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("无法识别本地模型格式"), error.localizedDescription)
        }
    }

    func testFindFreePort() {
        let port = LocalServerProcessManager.findFreePort()
        XCTAssertNotNil(port)
        XCTAssertGreaterThan(port ?? 0, 1023)
    }

    func testAntigravityDraftingProviderPromptComposition() {
        let fresh = DraftingRequest(systemPrompt: "SYS", userPrompt: "USER")
        XCTAssertEqual(AntigravityDraftingProvider.composePrompt(for: fresh), "SYS\n\nUSER")
        let resumed = DraftingRequest(systemPrompt: "SYS", userPrompt: "USER", conversationId: "cid")
        XCTAssertEqual(AntigravityDraftingProvider.composePrompt(for: resumed), "USER")
    }

    // MARK: - Two-slot routing with mock providers

    private final class MockProvider: DraftingProvider, @unchecked Sendable {
        let supportsNativeConversationMemory: Bool
        let name: String
        let replyConversationId: String?
        private let lock = NSLock()
        private var _requests: [DraftingRequest] = []
        var requests: [DraftingRequest] { lock.lock(); defer { lock.unlock() }; return _requests }

        init(name: String, stateful: Bool, replyConversationId: String? = nil) {
            self.name = name
            self.supportsNativeConversationMemory = stateful
            self.replyConversationId = stateful ? (replyConversationId ?? "\(name)-conv") : nil
        }
        func cancelCurrent() {}
        func stream(_ request: DraftingRequest) -> AsyncThrowingStream<AgyStreamEvent, Error> {
            lock.lock(); _requests.append(request); let n = _requests.count; lock.unlock()
            let cid = replyConversationId
            let text = "\(name)\(n)"
            return AsyncThrowingStream { c in
                c.yield(.started(conversationId: cid))
                c.yield(.textDelta(text))
                c.yield(.completed(fullText: text, conversationId: cid))
                c.finish()
            }
        }
    }

    private func slot(_ id: String) -> DraftingSlotConfig {
        var s = DraftingSlotConfig()
        s.agyModel = id
        return s
    }

    private func makePipeline(_ a: MockProvider, _ b: MockProvider) -> WritingPipeline {
        WritingPipeline(providerResolver: { s in s.agyModel == "A" ? a : b })
    }

    private func longSegments() -> [TranscriptSegment] {
        (0..<40).map { seg("这是一段用来测试长文本的速记内容第\($0)条。", start: TimeInterval($0 * 3)) }
    }

    func testIncrementalUsesSlot1ProviderOnly() async throws {
        let a = MockProvider(name: "A", stateful: false), b = MockProvider(name: "B", stateful: false)
        let pipeline = makePipeline(a, b)
        let r = try await pipeline.sendIncremental(
            chunk: [seg("你好世界", start: 1)], template: WritingPipeline.builtInTemplates[0],
            config: ChunkingConfig(), slot: slot("A"), conversationId: "agy-old", currentDraft: "旧稿",
            onPartial: { _ in })
        XCTAssertEqual(a.requests.count, 1)
        XCTAssertEqual(b.requests.count, 0)
        XCTAssertEqual(r.draft, "A1")
        XCTAssertEqual(r.conversationId, "agy-old")   // stateless provider: input unchanged
    }

    func testStatelessIncrementalIncludesCurrentDraftAndNoConversation() async throws {
        let a = MockProvider(name: "A", stateful: false), b = MockProvider(name: "B", stateful: false)
        let pipeline = makePipeline(a, b)
        _ = try await pipeline.sendIncremental(
            chunk: [seg("你好世界", start: 1)], template: WritingPipeline.builtInTemplates[0],
            config: ChunkingConfig(), slot: slot("A"), conversationId: "agy-old", currentDraft: "已有稿件正文",
            onPartial: { _ in })
        let req = try XCTUnwrap(a.requests.first)
        XCTAssertTrue(req.userPrompt.contains("已有稿件正文"))
        XCTAssertNil(req.conversationId)
        XCTAssertFalse(req.systemPrompt.isEmpty)
    }

    func testStatefulIncrementalDoesNotResendDraft() async throws {
        let a = MockProvider(name: "A", stateful: true, replyConversationId: "new-cid")
        let b = MockProvider(name: "B", stateful: false)
        let pipeline = makePipeline(a, b)
        let r = try await pipeline.sendIncremental(
            chunk: [seg("你好世界", start: 1)], template: WritingPipeline.builtInTemplates[0],
            config: ChunkingConfig(), slot: slot("A"), conversationId: "cid-1", currentDraft: "已有稿件正文",
            onPartial: { _ in })
        let req = try XCTUnwrap(a.requests.first)
        XCTAssertEqual(req.conversationId, "cid-1")
        XCTAssertFalse(req.userPrompt.contains("已有稿件正文"))
        XCTAssertTrue(req.userPrompt.contains("你好世界"))
        XCTAssertEqual(r.conversationId, "new-cid")
    }

    func testShortGenerateFullUsesSlot2Only() async throws {
        let a = MockProvider(name: "A", stateful: false), b = MockProvider(name: "B", stateful: false)
        let pipeline = makePipeline(a, b)
        let r = try await pipeline.generateFull(
            segments: [seg("你好世界", start: 1)], template: WritingPipeline.builtInTemplates[0],
            config: ChunkingConfig(), chunkSummarySlot: slot("A"), finalDraftSlot: slot("B"),
            conversationId: "keep-me", isFinalPolish: false, currentDraft: "",
            onProgress: { _ in }, onPartial: { _ in })
        XCTAssertEqual(a.requests.count, 0)
        XCTAssertEqual(b.requests.count, 1)
        XCTAssertEqual(r.draft, "B1")
        XCTAssertEqual(r.conversationId, "keep-me")
        XCTAssertTrue(b.requests[0].userPrompt.contains("你好世界"))
    }

    func testLongTranscriptMapOnSlot1ReduceOnSlot2WithInlineNotes() async throws {
        let a = MockProvider(name: "A", stateful: false), b = MockProvider(name: "B", stateful: false)
        let pipeline = makePipeline(a, b)
        var cfg = ChunkingConfig()
        cfg.longTextSegmentChars = 200
        cfg.longTextOverlapChars = 20
        final class Box: @unchecked Sendable { var msgs: [String] = []; let l = NSLock()
            func add(_ s: String) { l.lock(); msgs.append(s); l.unlock() } }
        let box = Box()
        let r = try await pipeline.generateFull(
            segments: longSegments(), template: WritingPipeline.builtInTemplates[0], config: cfg,
            chunkSummarySlot: slot("A"), finalDraftSlot: slot("B"), conversationId: nil,
            isFinalPolish: false, currentDraft: "", onProgress: { box.add($0) }, onPartial: { _ in })
        let mapCalls = a.requests.count
        XCTAssertGreaterThan(mapCalls, 2)
        XCTAssertEqual(b.requests.count, 1)
        XCTAssertEqual(r.draft, "B1")
        let reduce = b.requests[0]
        XCTAssertNil(reduce.conversationId)
        for i in 1...mapCalls { XCTAssertTrue(reduce.userPrompt.contains("A\(i)"), "notes A\(i) missing") }
        XCTAssertTrue(box.msgs.contains(where: { $0.contains("分段提炼要点") }))
        XCTAssertEqual(box.msgs.last, "正在整合成稿...")
    }

    func testLongTranscriptSameStatefulSlotReusesConversationWithoutInlineNotes() async throws {
        let a = MockProvider(name: "A", stateful: true, replyConversationId: "chain-1")
        let pipeline = WritingPipeline(providerResolver: { _ in a })
        var cfg = ChunkingConfig()
        cfg.longTextSegmentChars = 200
        let r = try await pipeline.generateFull(
            segments: longSegments(), template: WritingPipeline.builtInTemplates[0], config: cfg,
            chunkSummarySlot: slot("A"), finalDraftSlot: slot("A"), conversationId: "live-conv",
            isFinalPolish: false, currentDraft: "", onProgress: { _ in }, onPartial: { _ in })
        let reqs = a.requests
        XCTAssertNil(reqs[0].conversationId)                       // map chain starts fresh
        XCTAssertEqual(reqs[1].conversationId, "chain-1")
        let reduce = try XCTUnwrap(reqs.last)
        XCTAssertEqual(reduce.conversationId, "chain-1")
        XCTAssertFalse(reduce.userPrompt.contains("分段要点笔记"))
        XCTAssertEqual(r.conversationId, "chain-1")
    }

    func testLongTranscriptDifferentStatefulSlotsDoNotShareConversation() async throws {
        let a = MockProvider(name: "A", stateful: true, replyConversationId: "conv-a")
        let b = MockProvider(name: "B", stateful: true, replyConversationId: "conv-b")
        let pipeline = makePipeline(a, b)
        var cfg = ChunkingConfig()
        cfg.longTextSegmentChars = 200
        let r = try await pipeline.generateFull(
            segments: longSegments(), template: WritingPipeline.builtInTemplates[0], config: cfg,
            chunkSummarySlot: slot("A"), finalDraftSlot: slot("B"), conversationId: "conv-a",
            isFinalPolish: false, currentDraft: "", onProgress: { _ in }, onPartial: { _ in })
        let reduce = try XCTUnwrap(b.requests.first)
        XCTAssertNil(reduce.conversationId)
        XCTAssertTrue(reduce.userPrompt.contains("分段要点笔记"))
        XCTAssertEqual(r.conversationId, "conv-b")
    }

    func testFinalPolishStatelessIncludesDraft() async throws {
        let a = MockProvider(name: "A", stateful: false), b = MockProvider(name: "B", stateful: false)
        let pipeline = makePipeline(a, b)
        let r = try await pipeline.generateFull(
            segments: [seg("你好世界", start: 1)], template: WritingPipeline.builtInTemplates[0],
            config: ChunkingConfig(), chunkSummarySlot: slot("A"), finalDraftSlot: slot("B"),
            conversationId: "x", isFinalPolish: true, currentDraft: "待审校的稿件",
            onProgress: { _ in }, onPartial: { _ in })
        XCTAssertEqual(r.draft, "B1")
        XCTAssertEqual(a.requests.count, 0)
        let req = b.requests[0]
        XCTAssertTrue(req.userPrompt.contains("待审校的稿件"))
        XCTAssertTrue(req.userPrompt.contains(WritingPipeline.builtInTemplates[0].finalPassPrompt))
        XCTAssertNil(req.conversationId)
    }

    func testPolishLongTranscriptStatelessUsesPreviousTailAndConcatenates() async throws {
        let a = MockProvider(name: "A", stateful: false), b = MockProvider(name: "B", stateful: false)
        let pipeline = makePipeline(a, b)
        var cfg = ChunkingConfig()
        cfg.longTextSegmentChars = 200
        let r = try await pipeline.generateFull(
            segments: longSegments(), template: WritingPipeline.template(for: .polishTranscript, in: []), config: cfg,
            chunkSummarySlot: slot("A"), finalDraftSlot: slot("B"), conversationId: nil,
            isFinalPolish: false, currentDraft: "", onProgress: { _ in }, onPartial: { _ in })
        let n = b.requests.count
        XCTAssertGreaterThan(n, 2)
        XCTAssertEqual(a.requests.count, 0)
        XCTAssertEqual(r.draft.components(separatedBy: "\n\n").count, n)
        XCTAssertFalse(b.requests[0].userPrompt.contains("前文结尾"))
        XCTAssertTrue(b.requests[1].userPrompt.contains("前文结尾"))
        XCTAssertTrue(b.requests[1].userPrompt.contains("B1"))
        XCTAssertTrue(b.requests.allSatisfy { $0.conversationId == nil })
    }

    func testThinkingBlocksAreStrippedFromDraft() async throws {
        let think = ThinkingProvider()
        let pipeline = WritingPipeline(providerResolver: { _ in think })
        let r = try await pipeline.sendIncremental(
            chunk: [seg("你好", start: 1)], template: WritingPipeline.builtInTemplates[0], config: ChunkingConfig(),
            slot: slot("A"), conversationId: nil, currentDraft: "", onPartial: { _ in })
        XCTAssertEqual(r.draft, "# 标题")
    }

    private final class ThinkingProvider: DraftingProvider, @unchecked Sendable {
        let supportsNativeConversationMemory = false
        func cancelCurrent() {}
        func stream(_ request: DraftingRequest) -> AsyncThrowingStream<AgyStreamEvent, Error> {
            AsyncThrowingStream { c in
                c.yield(.textDelta("<think>想"))
                c.yield(.completed(fullText: "<think>想想</think>\n# 标题", conversationId: nil))
                c.finish()
            }
        }
    }

    func testEmptyProviderResponseThrowsEmptyResponse() async {
        let empty = EmptyProvider()
        let pipeline = WritingPipeline(providerResolver: { _ in empty })
        do {
            _ = try await pipeline.sendIncremental(
                chunk: [seg("你好", start: 1)], template: WritingPipeline.builtInTemplates[0],
                config: ChunkingConfig(), slot: slot("A"), conversationId: nil, currentDraft: "",
                onPartial: { _ in })
            XCTFail("expected error")
        } catch {
            guard case WritingPipelineError.emptyResponse = error else { return XCTFail("\(error)") }
        }
    }

    private final class EmptyProvider: DraftingProvider, @unchecked Sendable {
        let supportsNativeConversationMemory = false
        func cancelCurrent() {}
        func stream(_ request: DraftingRequest) -> AsyncThrowingStream<AgyStreamEvent, Error> {
            AsyncThrowingStream { c in
                c.yield(.completed(fullText: "  ", conversationId: nil))
                c.finish()
            }
        }
    }

    func testGenerateFullWithNoFinalSegmentsThrows() async {
        let a = MockProvider(name: "A", stateful: false)
        let pipeline = WritingPipeline(providerResolver: { _ in a })
        do {
            _ = try await pipeline.generateFull(
                segments: [seg("x", final: false)], template: WritingPipeline.builtInTemplates[0],
                config: ChunkingConfig(), chunkSummarySlot: slot("A"), finalDraftSlot: slot("A"),
                conversationId: nil, isFinalPolish: false, currentDraft: "",
                onProgress: { _ in }, onPartial: { _ in })
            XCTFail("expected error")
        } catch {
            XCTAssertTrue(error is WritingPipelineError)
        }
    }

    // MARK: - SessionStore

    func testSessionStoreRoundTrip() throws {
        let store = SessionStore(directory: makeTempDir())
        let segment = TranscriptSegment(startTime: 1.5, endTime: 3, text: "你好", isFinal: true, channel: .systemAudio, createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        let whole = Date(timeIntervalSince1970: 1_800_000_000)
        let s = NoteSession(title: "测试", createdAt: whole, updatedAt: whole, sourceDescription: "麦克风", segments: [segment],
                            draftMarkdown: "# 稿件", agyConversationId: "cid", writingMode: .deepSummary,
                            engineKind: .whisperKit)
        try store.save(s)
        let loaded = store.load(id: s.id)
        XCTAssertEqual(loaded, s)

        // sub-second precision survives (to the millisecond)
        var fractional = s
        fractional.updatedAt = Date(timeIntervalSince1970: 1_800_000_000.25)
        try store.save(fractional)
        XCTAssertEqual(store.load(id: s.id)?.updatedAt.timeIntervalSince1970 ?? 0, 1_800_000_000.25, accuracy: 0.001)
    }

    func testSessionStoreSortingDeleteAndSkipsCorrupt() throws {
        let dir = makeTempDir()
        let store = SessionStore(directory: dir)
        let now = Date()
        let old = NoteSession(title: "旧", createdAt: now.addingTimeInterval(-300), updatedAt: now.addingTimeInterval(-200))
        let mid = NoteSession(title: "中", createdAt: now.addingTimeInterval(-200), updatedAt: now.addingTimeInterval(-100))
        let new = NoteSession(title: "新", createdAt: now.addingTimeInterval(-100), updatedAt: now)
        for s in [mid, new, old] { try store.save(s) }
        try Data("not json".utf8).write(to: dir.appendingPathComponent("broken.json"))

        XCTAssertEqual(store.listSessions().map(\.title), ["新", "中", "旧"])

        try store.delete(id: mid.id)
        XCTAssertNil(store.load(id: mid.id))
        XCTAssertEqual(store.listSessions().map(\.title), ["新", "旧"])
        XCTAssertNoThrow(try store.delete(id: mid.id)) // deleting twice is harmless

        // overwrite keeps a single file
        var updated = new
        updated.title = "新-改"
        try store.save(updated)
        XCTAssertEqual(store.listSessions().count, 2)
        XCTAssertEqual(store.load(id: new.id)?.title, "新-改")
    }

    func testSessionStoreMissingDirectoryListsEmpty() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nonexistent-\(UUID().uuidString)")
        XCTAssertEqual(SessionStore(directory: dir).listSessions(), [])
    }

    func testExportMarkdown() {
        let segs = [
            TranscriptSegment(startTime: 65, endTime: 70, text: "第二句", isFinal: true, channel: .systemAudio),
            TranscriptSegment(startTime: 3, endTime: 5, text: "第一句", isFinal: true, channel: .microphone),
            TranscriptSegment(startTime: 8, endTime: 9, text: "未完成", isFinal: false, channel: .microphone)
        ]
        let s = NoteSession(title: "发布会", sourceDescription: "系统音频", segments: segs,
                            draftMarkdown: "# 标题\n\n正文", engineKind: .speechAnalyzer)
        let withTranscript = SessionStore.exportMarkdown(session: s, includeTranscript: true)
        XCTAssertTrue(withTranscript.hasPrefix("# 发布会"))
        XCTAssertTrue(withTranscript.contains("系统音频"))
        XCTAssertTrue(withTranscript.contains(ASREngineKind.speechAnalyzer.displayName))
        XCTAssertTrue(withTranscript.contains("# 标题\n\n正文"))
        XCTAssertTrue(withTranscript.contains("<details>"))
        XCTAssertTrue(withTranscript.contains("</details>"))
        XCTAssertTrue(withTranscript.contains("[00:03] [麦克风] 第一句"))
        XCTAssertTrue(withTranscript.contains("[01:05] [系统音频] 第二句"))
        XCTAssertFalse(withTranscript.contains("未完成"))
        XCTAssertLessThan(withTranscript.range(of: "第一句")!.lowerBound, withTranscript.range(of: "第二句")!.lowerBound)

        let without = SessionStore.exportMarkdown(session: s, includeTranscript: false)
        XCTAssertFalse(without.contains("<details>"))
        XCTAssertFalse(without.contains("第一句"))
        XCTAssertTrue(without.contains("正文"))
    }

    // MARK: - HighlightMarkup (#9)

    func testHighlightMarkupParseStripAndExtract() {
        let text = "普通文本**加粗要点**中间==黄色数据==尾部!!红色决议!!结束"
        let piecesYellow = HighlightMarkup.parse(text, boldLevel: .yellow)
        XCTAssertEqual(piecesYellow, [
            ParsedHighlightPiece(text: "普通文本", level: nil),
            ParsedHighlightPiece(text: "加粗要点", level: .yellow),
            ParsedHighlightPiece(text: "中间", level: nil),
            ParsedHighlightPiece(text: "黄色数据", level: .yellow),
            ParsedHighlightPiece(text: "尾部", level: nil),
            ParsedHighlightPiece(text: "红色决议", level: .red),
            ParsedHighlightPiece(text: "结束", level: nil)
        ])

        let piecesRed = HighlightMarkup.parse(text, boldLevel: .red)
        XCTAssertEqual(piecesRed[1], ParsedHighlightPiece(text: "加粗要点", level: .red))

        XCTAssertEqual(HighlightMarkup.stripMarkers(text), "普通文本加粗要点中间黄色数据尾部红色决议结束")
        XCTAssertTrue(HighlightMarkup.hasHighlights(text))
        XCTAssertFalse(HighlightMarkup.hasHighlights("纯文本没有任何标记"))

        let spans = HighlightMarkup.extractHighlights(text, boldLevel: .yellow)
        XCTAssertEqual(spans, [
            HighlightSpan(text: "加粗要点", level: .yellow),
            HighlightSpan(text: "黄色数据", level: .yellow),
            HighlightSpan(text: "红色决议", level: .red)
        ])
    }

    func testHighlightMarkupUnclosedMarkersDegradeGracefully() {
        let broken = "前半句**未闭合的重点以及==也没闭合还有!!末尾"
        let pieces = HighlightMarkup.parse(broken)
        XCTAssertEqual(pieces.count, 1)
        XCTAssertNil(pieces[0].level)
        XCTAssertEqual(pieces[0].text, "前半句未闭合的重点以及也没闭合还有末尾")
        XCTAssertEqual(HighlightMarkup.stripMarkers(broken), "前半句未闭合的重点以及也没闭合还有末尾")
        XCTAssertFalse(HighlightMarkup.hasHighlights(broken))
    }

    func testHighlightMarkupToggleSentenceHighlight() {
        let original = "第一句讨论方案。第二句预算三百万。第三句下周截止。"
        // Two-tier rendering (preferBold: false)
        let y = HighlightMarkup.toggleSentenceHighlight(in: original, sentenceIndex: 1, level: .yellow, preferBold: false)
        XCTAssertEqual(y, "第一句讨论方案。==第二句预算三百万。==第三句下周截止。")
        // Add red to third sentence while preserving yellow on second
        let yr = HighlightMarkup.toggleSentenceHighlight(in: y, sentenceIndex: 2, level: .red, preferBold: false)
        XCTAssertEqual(yr, "第一句讨论方案。==第二句预算三百万。==!!第三句下周截止。!!")
        // Replace yellow with nil removes only sentence 1
        let rOnly = HighlightMarkup.toggleSentenceHighlight(in: yr, sentenceIndex: 1, level: nil, preferBold: false)
        XCTAssertEqual(rOnly, "第一句讨论方案。第二句预算三百万。!!第三句下周截止。!!")

        // Single-color bold rendering (preferBold: true)
        let boldYellow = HighlightMarkup.toggleSentenceHighlight(in: original, sentenceIndex: 0, level: .yellow,
                                                                 boldLevel: .yellow, preferBold: true)
        XCTAssertEqual(boldYellow, "**第一句讨论方案。**第二句预算三百万。第三句下周截止。")
        let boldRed = HighlightMarkup.toggleSentenceHighlight(in: original, sentenceIndex: 0, level: .red,
                                                              boldLevel: .red, preferBold: true)
        XCTAssertEqual(boldRed, "**第一句讨论方案。**第二句预算三百万。第三句下周截止。")
        // Out-of-bounds index leaves text unchanged
        XCTAssertEqual(HighlightMarkup.toggleSentenceHighlight(in: original, sentenceIndex: 99, level: .red), original)
    }

    func testHighlightMarkupBackMapHighlights() {
        let s1 = seg("我们今年第一季度营收增长了百分之三十五非常不错", start: 0)
        let s2 = seg("大家聊了一下中午吃什么以及天气情况", start: 10)
        let s3 = seg("最终拍板决定由张三负责在本周五前完成方案交付", start: 20)
        let spans = [
            HighlightSpan(text: "第一季度营收增长百分之三十五", level: .yellow),
            HighlightSpan(text: "拍板决定张三负责本周五前完成方案交付", level: .red),
            // Also a yellow span matching s3: red must win over yellow
            HighlightSpan(text: "张三负责本周五前完成方案", level: .yellow)
        ]
        let mapped = HighlightMarkup.backMapHighlights(spans: spans, rawSegments: [s1, s2, s3],
                                                       candidateIDs: [s1.id, s2.id, s3.id])
        XCTAssertEqual(mapped[s1.id], .yellow)
        XCTAssertNil(mapped[s2.id])
        XCTAssertEqual(mapped[s3.id], .red)
    }

    func testHighlightMarkupRuleBasedHighlights() {
        let text = "今天开会主要同步进展。我们Q3营收达到3500万元，同比增长28%。随后团队继续讨论了排期。最终决定由李四负责在5月10日前落实上线。其他同事也分享了日常工作情况。另外2026年预算增加120万元。务必在下周前提交审批。"
        // Two-tier: critical cues -> !!, data/numbers/dates -> ==, capped at maxHighlights
        let twoTier = HighlightMarkup.applyRuleBasedHighlights(in: text, colorScheme: .twoTier, maxHighlights: 3)
        let spans = HighlightMarkup.extractHighlights(twoTier)
        XCTAssertLessThanOrEqual(spans.count, 3)
        XCTAssertGreaterThanOrEqual(spans.count, 2)
        XCTAssertTrue(twoTier.contains("!!"))
        XCTAssertTrue(twoTier.contains("=="))
        XCTAssertEqual(HighlightMarkup.stripMarkers(twoTier), text)

        // Single-color yellow uses **...**
        let boldYellow = HighlightMarkup.applyRuleBasedHighlights(in: text, colorScheme: .yellow, maxHighlights: 2)
        XCTAssertTrue(boldYellow.contains("**"))
        XCTAssertFalse(boldYellow.contains("=="))
        XCTAssertFalse(boldYellow.contains("!!"))
        XCTAssertEqual(HighlightMarkup.extractHighlights(boldYellow, boldLevel: .yellow).count, 2)

        // Skips text that already has highlights
        let already = "已有**手动重点**，另外营收增长25%，决定立即执行。"
        XCTAssertEqual(HighlightMarkup.applyRuleBasedHighlights(in: already, colorScheme: .twoTier, maxHighlights: 3), already)
    }

    // MARK: - DraftingSlotConfig.effectiveTier (#10)

    func testDraftingSlotEffectiveTier() {
        var s = DraftingSlotConfig()
        s.backend = .antigravity
        XCTAssertEqual(s.effectiveTier, .strong)
        XCTAssertTrue(s.isStrongModel)

        // Local path parameter-count inference
        s.backend = .localModelPath
        s.localModelPath = "/models/Qwen2.5-3B-Instruct-Q4.gguf"
        XCTAssertEqual(s.effectiveTier, .tiny)
        XCTAssertFalse(s.isStrongModel)

        s.localModelPath = "/models/Qwen2.5-7B-Instruct-Q4.gguf"
        XCTAssertEqual(s.effectiveTier, .small)
        XCTAssertFalse(s.isStrongModel)

        s.localModelPath = "/models/Qwen2.5-14B-Instruct-Q4.gguf"
        XCTAssertEqual(s.effectiveTier, .strong)
        XCTAssertTrue(s.isStrongModel)

        s.localModelPath = "/models/Qwen3-30B-A3B-Q4.gguf"
        XCTAssertEqual(s.effectiveTier, .strong)
        XCTAssertTrue(s.isStrongModel)

        // OpenAI-compatible model name inference
        s.backend = .openAICompatible
        s.openAIModel = "qwen2.5:3b"
        XCTAssertEqual(s.effectiveTier, .tiny)
        s.openAIModel = "llama3.1:8b"
        XCTAssertEqual(s.effectiveTier, .small)
        s.openAIModel = "deepseek-v3"
        XCTAssertEqual(s.effectiveTier, .strong)

        // Manual override takes precedence over auto-inference
        s.backend = .antigravity
        s.capabilityTier = .tiny
        XCTAssertEqual(s.effectiveTier, .tiny)
        XCTAssertFalse(s.isStrongModel)

        s.backend = .localModelPath
        s.localModelPath = "/models/qwen-3b.gguf"
        s.capabilityTier = .strong
        XCTAssertEqual(s.effectiveTier, .strong)
        XCTAssertTrue(s.isStrongModel)
    }

    // MARK: - Tiered washChunk highlighting & priorContextSummary (#9, #10, #11)

    private func makeTierSlot(_ tier: ModelCapabilityTier) -> DraftingSlotConfig {
        var s = DraftingSlotConfig()
        s.backend = .openAICompatible
        switch tier {
        case .tiny: s.openAIModel = "qwen2.5:3b"
        case .small: s.openAIModel = "qwen2.5:7b"
        case .strong: s.backend = .antigravity; s.agyModel = "gemini-4-neon-high"
        case .auto: s.openAIModel = "unknown-model"
        }
        return s
    }

    func testWashChunkHighlightingPerTierAndPriorContext() async throws {
        var cfg = ChunkingConfig()
        cfg.enableLiveHighlight = true
        cfg.highlightColorScheme = .twoTier

        // 1. Tiny tier: prompt has NO highlight instructions; local rules add highlights after cleaning
        let tinyProvider = ScriptedProvider(replies: ["【话题】季度复盘\n今天同步整体进展。我们Q3营收达到500万元，最终决定下周前上线新版本。"])
        let tinyPipeline = WritingPipeline(providerResolver: { _ in tinyProvider })
        let tinyRes = try await tinyPipeline.washChunk(
            segments: [seg("嗯那个营收五百万决定下周前上线", start: 10)],
            style: .conciseReadable,
            previousContext: "上一段==带标记的衔接==。",
            priorContextSummary: "- 前半场讨论了年度预算\n- 张三负责研发线",
            config: cfg,
            sessionGlossary: [],
            slot: makeTierSlot(.tiny),
            onPartial: { _ in }
        )
        XCTAssertEqual(tinyRes.topic, "季度复盘")
        XCTAssertFalse(tinyProvider.requests[0].userPrompt.contains("重点标注"))
        XCTAssertTrue(tinyProvider.requests[0].userPrompt.contains("【会议前情摘要（仅供理解背景与人名指代，切勿重复输出）】"))
        XCTAssertTrue(tinyProvider.requests[0].userPrompt.contains("张三负责研发线"))
        XCTAssertFalse(tinyProvider.requests[0].userPrompt.contains("=="))
        XCTAssertTrue(HighlightMarkup.hasHighlights(tinyRes.text))
        XCTAssertTrue(tinyRes.text.contains("!!"))

        // 2. Small tier: prompt requests ONLY **...** even in .twoTier; rule fallback triggers when model emits 0 markers
        let smallFallbackProvider = ScriptedProvider(replies: ["本次会议确定预算为300万元，由王五负责在5月1日前落实。"])
        let smallPipeline = WritingPipeline(providerResolver: { _ in smallFallbackProvider })
        let smallRes = try await smallPipeline.washChunk(
            segments: [seg("预算三百万王五负责", start: 20)],
            style: .conciseReadable,
            previousContext: "",
            config: cfg,
            sessionGlossary: [],
            slot: makeTierSlot(.small),
            onPartial: { _ in }
        )
        let smallPrompt = smallFallbackProvider.requests[0].userPrompt
        XCTAssertTrue(smallPrompt.contains("**重点内容**"))
        XCTAssertFalse(smallPrompt.contains("=="))
        XCTAssertFalse(smallPrompt.contains("!!"))
        XCTAssertTrue(HighlightMarkup.hasHighlights(smallRes.text))

        // Small tier when model DID emit **...**: keep model's highlights as-is
        let smallWithBold = ScriptedProvider(replies: ["会议讨论了**核心预算方案**并继续评估。"])
        let smallKeepPipeline = WritingPipeline(providerResolver: { _ in smallWithBold })
        let smallKeepRes = try await smallKeepPipeline.washChunk(
            segments: [seg("讨论核心预算方案", start: 25)],
            style: .conciseReadable,
            previousContext: "",
            config: cfg,
            sessionGlossary: [],
            slot: makeTierSlot(.small),
            onPartial: { _ in }
        )
        XCTAssertEqual(smallKeepRes.text, "会议讨论了**核心预算方案**并继续评估。")

        // 3. Strong tier in .twoTier asks for == and !!
        let strongProvider = ScriptedProvider(replies: ["营收达到==500万元==，!!决定立即扩招!!。"])
        let strongPipeline = WritingPipeline(providerResolver: { _ in strongProvider })
        let strongRes = try await strongPipeline.washChunk(
            segments: [seg("营收五百万扩招", start: 30)],
            style: .conciseReadable,
            previousContext: "",
            config: cfg,
            sessionGlossary: [],
            slot: makeTierSlot(.strong),
            onPartial: { _ in }
        )
        let strongPrompt = strongProvider.requests[0].userPrompt
        XCTAssertTrue(strongPrompt.contains("==关键数据/重要观点=="))
        XCTAssertTrue(strongPrompt.contains("!!拍板结论/重磅金句/待办事项!!"))
        XCTAssertEqual(strongRes.text, "营收达到==500万元==，!!决定立即扩招!!。")

        // 4. Disabled live highlight: no instruction and no rule pass even on tiny
        cfg.enableLiveHighlight = false
        let offProvider = ScriptedProvider(replies: ["最终决定投入500万元并下周前完成。"])
        let offPipeline = WritingPipeline(providerResolver: { _ in offProvider })
        let offRes = try await offPipeline.washChunk(
            segments: [seg("决定投入五百万", start: 35)],
            style: .conciseReadable,
            previousContext: "",
            config: cfg,
            sessionGlossary: [],
            slot: makeTierSlot(.tiny),
            onPartial: { _ in }
        )
        XCTAssertFalse(offProvider.requests[0].userPrompt.contains("重点标注"))
        XCTAssertFalse(HighlightMarkup.hasHighlights(offRes.text))
    }

    func testExtractTailSentencesStripsHighlightMarkersFirst() {
        let marked = "第一句无关紧要。第二句==预算300万元==。第三句!!拍板立即执行!!。"
        let tail = WritingPipeline.extractTailSentences(from: marked, maxSentences: 2)
        XCTAssertEqual(tail, "第二句预算300万元。第三句拍板立即执行。")
        XCTAssertFalse(tail.contains("=="))
        XCTAssertFalse(tail.contains("!!"))
        XCTAssertFalse(tail.contains("**"))
    }

    // MARK: - Tiered Dynamic Meeting Minutes (#10)

    func testSmallSlotMinutesIncrementAppendsStagingBulletsPreservingExistingSections() async throws {
        let existing = """
        ## 议题进展
        - 产品路线图评审中

        ## 核心要点
        - Q3 目标增长 30%

        ## 已达成决议
        - 保留双端架构

        ## 待办 Action Items
        - [ ] 张三 / 输出原型 / 周五

        ## 未决问题
        - 预算上限待确认
        """
        let provider = ScriptedProvider(replies: [
            "1. 财务确认预算上限为 300 万元\n• 李四负责本周内提交采购单\n* 采购审批预计三天完成\n- 超出上限的第四条应被截断"
        ])
        let pipeline = WritingPipeline(providerResolver: { _ in provider })
        let block = CleanedBlock(startTime: 180, endTime: 210, topic: "预算", text: "财务拍板预算上限==300万元==，!!李四本周提交采购单!!。",
                                 sourceSegmentIDs: [], style: .conciseReadable)
        final class PartialBox: @unchecked Sendable {
            let l = NSLock(); var latest = ""
            func set(_ s: String) { l.lock(); latest = s; l.unlock() }
        }
        let partialBox = PartialBox()
        let res = try await pipeline.mergeMeetingMinutesIncrement(
            newBlock: block,
            existingMinutes: existing,
            config: ChunkingConfig(),
            sessionGlossary: ["采购单"],
            slot: makeTierSlot(.small),
            conversationId: "keep-cid",
            priorContextSummary: "- 此前已初步评审路线图",
            onPartial: { partialBox.set($0) }
        )

        // Small model prompt must NOT ask to rewrite the whole 5-section document
        let req = try XCTUnwrap(provider.requests.first)
        XCTAssertTrue(req.userPrompt.contains("不要重写会议纪要"))
        XCTAssertTrue(req.userPrompt.contains("不要输出 JSON"))
        XCTAssertTrue(req.userPrompt.contains("【会议前情摘要"))
        XCTAssertFalse(req.userPrompt.contains("产品路线图评审中"))
        XCTAssertFalse(req.userPrompt.contains("=="))
        XCTAssertFalse(req.userPrompt.contains("!!"))

        // Existing sections remain completely untouched
        XCTAssertTrue(res.minutes.contains("## 议题进展\n- 产品路线图评审中"))
        XCTAssertTrue(res.minutes.contains("## 未决问题\n- 预算上限待确认"))
        // Staging section appended with normalized, capped (<= 3) bullets
        XCTAssertTrue(res.minutes.contains("## 增量要点（待整理）"))
        XCTAssertTrue(res.minutes.contains("- 财务确认预算上限为 300 万元"))
        XCTAssertTrue(res.minutes.contains("- 李四负责本周内提交采购单"))
        XCTAssertTrue(res.minutes.contains("- 采购审批预计三天完成"))
        XCTAssertFalse(res.minutes.contains("第四条"))
        XCTAssertEqual(partialBox.latest, res.minutes)
        XCTAssertEqual(res.conversationId, "keep-cid")

        // Second small-slot increment appends under existing staging section without duplicating
        let provider2 = ScriptedProvider(replies: ["- 李四负责本周内提交采购单\n- 新增测试计划由王五跟进"])
        let pipeline2 = WritingPipeline(providerResolver: { _ in provider2 })
        let res2 = try await pipeline2.mergeMeetingMinutesIncrement(
            newBlock: block,
            existingMinutes: res.minutes,
            config: ChunkingConfig(),
            sessionGlossary: [],
            slot: makeTierSlot(.tiny),
            conversationId: nil,
            onPartial: { _ in }
        )
        XCTAssertEqual(res2.minutes.components(separatedBy: "## 增量要点（待整理）").count - 1, 1)
        XCTAssertEqual(res2.minutes.components(separatedBy: "- 李四负责本周内提交采购单").count - 1, 1)
        XCTAssertTrue(res2.minutes.contains("- 新增测试计划由王五跟进"))

        // Empty existingMinutes creates all 5 base headings first
        let provider3 = ScriptedProvider(replies: ["纯文本无项目符号但可兜底。"])
        let pipeline3 = WritingPipeline(providerResolver: { _ in provider3 })
        let res3 = try await pipeline3.mergeMeetingMinutesIncrement(
            newBlock: block,
            existingMinutes: "",
            config: ChunkingConfig(),
            sessionGlossary: [],
            slot: makeTierSlot(.small),
            conversationId: nil,
            onPartial: { _ in }
        )
        for h in WritingPipeline.minutesSectionTitles {
            XCTAssertTrue(res3.minutes.contains(h), h)
        }
        XCTAssertTrue(res3.minutes.contains("## 增量要点（待整理）\n- 纯文本无项目符号但可兜底。"))
    }

    func testConsolidateMeetingMinutesCallsSlot2AndAbsorbsStagingSection() async throws {
        let slot1 = ScriptedProvider(replies: ["不应调用槽位1"])
        let slot2 = ScriptedProvider(replies: ["""
        ## 议题进展
        - 预算与路线图已明确

        ## 核心要点
        - 预算上限 300 万元

        ## 已达成决议
        - 预算上限确认为 300 万元

        ## 待办 Action Items
        - [ ] 李四 / 提交采购单 / 本周内

        ## 未决问题
        （暂无）

        ## 增量要点（待整理）
        - 模型万一残留的小节也应被清理
        """])
        let pipeline = WritingPipeline(providerResolver: { s in s.agyModel == "S2" ? slot2 : slot1 })
        let stagedMinutes = """
        ## 议题进展
        - 路线图评审中

        ## 核心要点
        （暂无）

        ## 已达成决议
        （暂无）

        ## 待办 Action Items
        （暂无）

        ## 未决问题
        - 预算上限待确认

        ## 增量要点（待整理）
        - 预算上限为 300 万元
        - 李四本周提交采购单
        """
        let blocks = [
            CleanedBlock(startTime: 60, endTime: 90, topic: "预算", text: "预算上限定为==300万元==，!!李四本周提交采购单!!。",
                         sourceSegmentIDs: [], style: .conciseReadable)
        ]
        let res = try await pipeline.consolidateMeetingMinutes(
            existingMinutes: stagedMinutes,
            cleanedBlocks: blocks,
            config: ChunkingConfig(),
            sessionGlossary: ["采购单"],
            slot: slot("S2"),
            conversationId: "old-cid",
            onPartial: { _ in }
        )
        XCTAssertEqual(slot1.requests.count, 0)
        XCTAssertEqual(slot2.requests.count, 1)
        let req = slot2.requests[0]
        XCTAssertTrue(req.userPrompt.contains("## 增量要点（待整理）"))
        XCTAssertTrue(req.userPrompt.contains("预算上限为 300 万元"))
        XCTAssertTrue(req.userPrompt.contains("预算上限定为300万元，李四本周提交采购单。"))
        XCTAssertFalse(req.userPrompt.contains("==300万元=="))
        XCTAssertFalse(req.userPrompt.contains("!!李四"))
        XCTAssertTrue(req.userPrompt.contains("采购单"))
        XCTAssertFalse(res.minutes.contains("## 增量要点（待整理）"))
        XCTAssertTrue(res.minutes.contains("## 已达成决议"))
    }

    // MARK: - Layer-3 Highlight Priority Linkage (#9)

    func testGenerateFullStripsMarkersAndAppendsPrioritizedHighlights() async throws {
        let provider = ScriptedProvider(replies: ["# 成稿标题\n\n成稿正文"])
        let pipeline = WritingPipeline(providerResolver: { _ in provider })
        var cfg = ChunkingConfig()
        cfg.highlightColorScheme = .twoTier
        let blocks = [
            CleanedBlock(startTime: 10, endTime: 20, topic: "数据", text: "本季营收达到==3500万元==，增长==28%==。",
                         sourceSegmentIDs: [], style: .conciseReadable),
            CleanedBlock(startTime: 30, endTime: 40, topic: "拍板", text: "会议一致!!批准二期扩产方案!!，营收==3500万元==不变，并!!由张三周五前落地!!。",
                         sourceSegmentIDs: [], style: .conciseReadable)
        ]
        let r = try await pipeline.generateFull(
            segments: [],
            cleanedBlocks: blocks,
            sessionGlossary: [],
            template: WritingPipeline.builtInTemplates[1],
            config: cfg,
            chunkSummarySlot: slot("A"),
            finalDraftSlot: slot("A"),
            conversationId: nil,
            isFinalPolish: false,
            currentDraft: "",
            onProgress: { _ in },
            onPartial: { _ in }
        )
        XCTAssertEqual(r.draft, "# 成稿标题\n\n成稿正文")
        let prompt = provider.requests[0].userPrompt
        // Body has markers stripped
        XCTAssertTrue(prompt.contains("本季营收达到3500万元，增长28%。"))
        XCTAssertFalse(prompt.contains("==3500万元=="))
        XCTAssertFalse(prompt.contains("!!批准二期扩产方案!!"))
        // Highlight priority block appended with red items before yellow items, deduplicated
        XCTAssertTrue(prompt.contains("【已标注重点语句（生成成稿时请优先保留这些核心事实、结论与原话金句）】"))
        let redIdx = try XCTUnwrap(prompt.range(of: "- 批准二期扩产方案")?.lowerBound)
        let yellowIdx = try XCTUnwrap(prompt.range(of: "- 3500万元")?.lowerBound)
        XCTAssertLessThan(redIdx, yellowIdx)
        // Deduplicated: "- 3500万元" appears only once
        XCTAssertEqual(prompt.components(separatedBy: "- 3500万元").count - 1, 1)
    }

    // MARK: - TimelineMerger (#11)

    func testTimelineMergerRecomputeShiftPlaybackAndJoinDedupe() {
        let liveTrack = AudioSourceTrack(kind: .liveRecording, displayName: "实时段", filePath: "/tmp/live.wav",
                                         duration: 120, timelineOffset: 0, status: .completed)
        let back1 = AudioSourceTrack(kind: .backfillFile, displayName: "前段1", filePath: "/tmp/back1.m4a",
                                     duration: 300, timelineOffset: 0, status: .completed)
        let back2 = AudioSourceTrack(kind: .backfillFile, displayName: "前段2", filePath: "/tmp/back2.m4a",
                                     duration: 200, timelineOffset: 0, status: .completed)

        // Backfill tracks come first (relative order preserved), live track follows
        let (recomputed, deltas) = TimelineMerger.recomputeTrackOffsets([liveTrack, back1, back2])
        XCTAssertEqual(recomputed.map(\.id), [back1.id, back2.id, liveTrack.id])
        XCTAssertEqual(recomputed.map(\.timelineOffset), [0, 300, 500])
        XCTAssertEqual(deltas[back1.id], 0)
        XCTAssertEqual(deltas[back2.id], 300)
        XCTAssertEqual(deltas[liveTrack.id], 500)

        // shiftTimeline shifts segments & blocks (nil sourceTrackID uses legacyLiveTrackID) and sorts by startTime
        var segs = [
            TranscriptSegment(startTime: 10, endTime: 15, text: "实时句", isFinal: true, channel: .microphone, sourceTrackID: nil),
            TranscriptSegment(startTime: 20, endTime: 25, text: "前段2句", isFinal: true, channel: .file, sourceTrackID: back2.id),
            TranscriptSegment(startTime: 5, endTime: 10, text: "前段1句", isFinal: true, channel: .file, sourceTrackID: back1.id)
        ]
        var blocks = [
            CleanedBlock(startTime: 10, endTime: 15, text: "实时块", sourceSegmentIDs: [], style: .conciseReadable, sourceTrackID: nil),
            CleanedBlock(startTime: 20, endTime: 25, text: "前段2块", sourceSegmentIDs: [], style: .conciseReadable, sourceTrackID: back2.id)
        ]
        TimelineMerger.shiftTimeline(segments: &segs, blocks: &blocks, deltasByTrackID: deltas, legacyLiveTrackID: liveTrack.id)
        XCTAssertEqual(segs.map(\.text), ["前段1句", "前段2句", "实时句"])
        XCTAssertEqual(segs.map(\.startTime), [5, 320, 510])
        XCTAssertEqual(blocks.map(\.text), ["前段2块", "实时块"])
        XCTAssertEqual(blocks.map(\.startTime), [320, 510])

        // resolvePlaybackTarget maps session time to the right track & local time
        let t1 = TimelineMerger.resolvePlaybackTarget(sessionTime: 50, tracks: recomputed, fallbackPath: nil)
        XCTAssertEqual(t1?.url.path, "/tmp/back1.m4a")
        XCTAssertEqual(t1?.localTime, 50)

        let t2 = TimelineMerger.resolvePlaybackTarget(sessionTime: 350, tracks: recomputed, fallbackPath: nil)
        XCTAssertEqual(t2?.url.path, "/tmp/back2.m4a")
        XCTAssertEqual(t2?.localTime, 50)

        let t3 = TimelineMerger.resolvePlaybackTarget(sessionTime: 540, tracks: recomputed, fallbackPath: nil)
        XCTAssertEqual(t3?.url.path, "/tmp/live.wav")
        XCTAssertEqual(t3?.localTime, 40)

        // Fallback when no tracks have file paths
        let fb = TimelineMerger.resolvePlaybackTarget(sessionTime: 12, tracks: [], fallbackPath: "/tmp/legacy.wav")
        XCTAssertEqual(fb?.url.path, "/tmp/legacy.wav")
        XCTAssertEqual(fb?.localTime, 12)

        // findDuplicateJoinSegmentIDs detects overlapping join segments
        let backSegs = [
            TranscriptSegment(startTime: 200, endTime: 210, text: "很早之前的发言不会被当成重叠", isFinal: true, channel: .file),
            TranscriptSegment(startTime: 280, endTime: 298, text: "接下来我们进入第三季度预算讨论请财务总监先介绍一下数据", isFinal: true, channel: .file)
        ]
        let dupLive = TranscriptSegment(startTime: 300, endTime: 312, text: "进入第三季度预算讨论请财务总监先介绍一下数据情况", isFinal: true, channel: .microphone)
        let freshLive = TranscriptSegment(startTime: 315, endTime: 325, text: "好的各位领导今天我来汇报营销渠道的投放效果", isFinal: true, channel: .microphone)
        let lateLive = TranscriptSegment(startTime: 400, endTime: 410, text: "进入第三季度预算讨论请财务总监先介绍一下数据情况", isFinal: true, channel: .microphone)
        let dups = TimelineMerger.findDuplicateJoinSegmentIDs(backfillSegments: backSegs, liveSegments: [dupLive, freshLive, lateLive])
        XCTAssertEqual(dups, [dupLive.id])
    }

    // MARK: - Priority Serial Gate & Backfill Summary (#11)

    /// Provider whose first call blocks until explicitly released, and records request execution order.
    private final class GatedOrderProvider: DraftingProvider, @unchecked Sendable {
        let supportsNativeConversationMemory = false
        private let lock = NSLock()
        private var _order: [String] = []
        private var firstStartedCont: CheckedContinuation<Void, Never>?
        private var firstStarted = false
        private var firstReleaseCont: CheckedContinuation<Void, Never>?
        private var firstReleased = false
        private var activeStreamCont: AsyncThrowingStream<AgyStreamEvent, Error>.Continuation?
        private var callCount = 0

        var order: [String] { lock.lock(); defer { lock.unlock() }; return _order }

        func waitUntilFirstCallEntered() async {
            await withCheckedContinuation { cont in
                lock.lock()
                if firstStarted {
                    lock.unlock()
                    cont.resume()
                } else {
                    firstStartedCont = cont
                    lock.unlock()
                }
            }
        }

        func releaseFirstCall() {
            lock.lock()
            firstReleased = true
            let cont = firstReleaseCont
            firstReleaseCont = nil
            lock.unlock()
            cont?.resume()
        }

        func cancelCurrent() {
            lock.lock()
            let s = activeStreamCont
            activeStreamCont = nil
            firstReleased = true
            let r = firstReleaseCont
            firstReleaseCont = nil
            lock.unlock()
            r?.resume()
            s?.finish(throwing: CancellationError())
        }

        private func tag(from prompt: String) -> String {
            for marker in ["BLOCKER", "LOW_TASK", "HIGH_TASK", "BACKFILL_TRACK"] {
                if prompt.contains(marker) { return marker }
            }
            return "OTHER"
        }

        func stream(_ request: DraftingRequest) -> AsyncThrowingStream<AgyStreamEvent, Error> {
            lock.lock()
            callCount += 1
            let isFirst = (callCount == 1)
            let label = tag(from: request.userPrompt)
            _order.append(label)
            lock.unlock()

            return AsyncThrowingStream { c in
                if isFirst {
                    self.lock.lock()
                    self.activeStreamCont = c
                    self.firstStarted = true
                    let startCont = self.firstStartedCont
                    self.firstStartedCont = nil
                    self.lock.unlock()
                    startCont?.resume()

                    Task {
                        await withCheckedContinuation { (rel: CheckedContinuation<Void, Never>) in
                            self.lock.lock()
                            if self.firstReleased {
                                self.lock.unlock()
                                rel.resume()
                            } else {
                                self.firstReleaseCont = rel
                                self.lock.unlock()
                            }
                        }
                        c.yield(.completed(fullText: "- 摘要条目：\(label)", conversationId: nil))
                        c.finish()
                    }
                } else {
                    c.yield(.completed(fullText: "- 摘要条目：\(label)", conversationId: nil))
                    c.finish()
                }
            }
        }
    }

    func testPriorityGateHighPreemptsQueuedLow() async throws {
        let provider = GatedOrderProvider()
        let pipeline = WritingPipeline(providerResolver: { _ in provider })
        let s = slot("A")
        let cfg = ChunkingConfig()

        // 1. Start blocker call that occupies the serial gate
        let blockerTask = Task {
            try await pipeline.washChunk(segments: [seg("BLOCKER", start: 0)], style: .conciseReadable,
                                         previousContext: "", config: cfg, sessionGlossary: [], slot: s,
                                         priority: .high, onPartial: { _ in })
        }
        await provider.waitUntilFirstCallEntered()

        // 2. Enqueue a .low request first, then a .high request while gate is busy
        let lowTask = Task {
            try await pipeline.washChunk(segments: [seg("LOW_TASK", start: 1)], style: .conciseReadable,
                                         previousContext: "", config: cfg, sessionGlossary: [], slot: s,
                                         priority: .low, onPartial: { _ in })
        }
        try await Task.sleep(nanoseconds: 35_000_000)

        let highTask = Task {
            try await pipeline.washChunk(segments: [seg("HIGH_TASK", start: 2)], style: .conciseReadable,
                                         previousContext: "", config: cfg, sessionGlossary: [], slot: s,
                                         priority: .high, onPartial: { _ in })
        }
        try await Task.sleep(nanoseconds: 35_000_000)

        // 3. Release blocker; HIGH_TASK must run before LOW_TASK
        provider.releaseFirstCall()
        _ = try await blockerTask.value
        _ = try await highTask.value
        _ = try await lowTask.value

        XCTAssertEqual(provider.order, ["BLOCKER", "HIGH_TASK", "LOW_TASK"])
    }

    func testPipelineCancelCancelsActiveAndQueuedWaitersCleanly() async throws {
        let provider = GatedOrderProvider()
        let pipeline = WritingPipeline(providerResolver: { _ in provider })
        let s = slot("A")
        let cfg = ChunkingConfig()

        let blockerTask = Task {
            try await pipeline.washChunk(segments: [seg("BLOCKER", start: 0)], style: .conciseReadable,
                                         previousContext: "", config: cfg, sessionGlossary: [], slot: s,
                                         priority: .high, onPartial: { _ in })
        }
        await provider.waitUntilFirstCallEntered()

        let queuedTask = Task {
            try await pipeline.washChunk(segments: [seg("LOW_TASK", start: 1)], style: .conciseReadable,
                                         previousContext: "", config: cfg, sessionGlossary: [], slot: s,
                                         priority: .low, onPartial: { _ in })
        }
        try await Task.sleep(nanoseconds: 35_000_000)

        pipeline.cancel()

        do {
            _ = try await queuedTask.value
            XCTFail("expected CancellationError for queued waiter")
        } catch is CancellationError {
            // expected
        }
        _ = try? await blockerTask.value
        // Queued waiter never entered provider.stream
        XCTAssertEqual(provider.order, ["BLOCKER"])

        // Gate remains usable after cancel
        let after = try await pipeline.washChunk(segments: [seg("HIGH_TASK", start: 2)], style: .conciseReadable,
                                                 previousContext: "", config: cfg, sessionGlossary: [], slot: s,
                                                 priority: .high, onPartial: { _ in })
        XCTAssertFalse(after.text.isEmpty)
    }

    func testSummarizeBackfillTrackUsesLowPriorityAndMergesExistingSummary() async throws {
        // Verify prompt & clamping
        let longReply = (1...20).map { "- 第\($0)条非常长的会议背景要点内容用来测试四百字长度截断保护机制" }.joined(separator: "\n")
        let scripted = ScriptedProvider(replies: [longReply])
        let p = WritingPipeline(providerResolver: { _ in scripted })
        let blocks = [
            CleanedBlock(startTime: 0, endTime: 30, topic: "开场", text: "张三介绍了==年度战略目标==。",
                         sourceSegmentIDs: [], style: .conciseReadable)
        ]
        let summary = try await p.summarizeBackfillTrack(
            blocks: blocks,
            trackName: "前半段录音.m4a",
            existingSummary: "- 上一段确定了项目启动日期",
            config: ChunkingConfig(),
            sessionGlossary: ["年度战略"],
            slot: slot("A")
        )
        XCTAssertLessThanOrEqual(summary.count, 400)
        XCTAssertFalse(summary.isEmpty)
        let req = try XCTUnwrap(scripted.requests.first)
        XCTAssertTrue(req.userPrompt.contains("前半段录音.m4a"))
        XCTAssertTrue(req.userPrompt.contains("上一段确定了项目启动日期"))
        XCTAssertTrue(req.userPrompt.contains("年度战略"))
        XCTAssertFalse(req.userPrompt.contains("=="))
        XCTAssertTrue(req.userPrompt.contains("不要输出 JSON"))

        // Verify .low priority: high washChunk preempts queued summarizeBackfillTrack
        let gated = GatedOrderProvider()
        let p2 = WritingPipeline(providerResolver: { _ in gated })
        let s = slot("A")
        let cfg = ChunkingConfig()
        let blocker = Task {
            try await p2.washChunk(segments: [seg("BLOCKER", start: 0)], style: .conciseReadable,
                                   previousContext: "", config: cfg, sessionGlossary: [], slot: s,
                                   priority: .high, onPartial: { _ in })
        }
        await gated.waitUntilFirstCallEntered()

        let backfillTask = Task {
            try await p2.summarizeBackfillTrack(
                blocks: [CleanedBlock(startTime: 0, endTime: 10, text: "BACKFILL_TRACK 内容", sourceSegmentIDs: [], style: .conciseReadable)],
                trackName: "BACKFILL_TRACK",
                existingSummary: "",
                config: cfg,
                sessionGlossary: [],
                slot: s
            )
        }
        try await Task.sleep(nanoseconds: 35_000_000)

        let liveTask = Task {
            try await p2.washChunk(segments: [seg("HIGH_TASK", start: 5)], style: .conciseReadable,
                                   previousContext: "", config: cfg, sessionGlossary: [], slot: s,
                                   priority: .high, onPartial: { _ in })
        }
        try await Task.sleep(nanoseconds: 35_000_000)

        gated.releaseFirstCall()
        _ = try await blocker.value
        _ = try await liveTask.value
        _ = try await backfillTask.value
        XCTAssertEqual(gated.order, ["BLOCKER", "HIGH_TASK", "BACKFILL_TRACK"])
    }

    func testWashSegmentsInBatchesAttachesSourceTrackIDAndPriorSummary() async throws {
        let provider = ScriptedProvider(replies: ["第一段洗稿。"])
        let pipeline = WritingPipeline(providerResolver: { _ in provider })
        let trackID = UUID()
        final class Box: @unchecked Sendable {
            let l = NSLock(); var blocks: [CleanedBlock] = []
            func add(_ b: CleanedBlock) { l.lock(); blocks.append(b); l.unlock() }
        }
        let box = Box()
        try await pipeline.washSegmentsInBatches(
            segments: [seg("这是一段用于回填的原始转写句子。", start: 5)],
            style: .conciseReadable,
            config: ChunkingConfig(),
            sessionGlossary: [],
            slot: slot("A"),
            previousContext: "",
            priorContextSummary: "- 先前已确定技术架构",
            sourceTrackID: trackID,
            priority: .low,
            onProgress: { _ in },
            onBlock: { box.add($0) }
        )
        XCTAssertEqual(box.blocks.count, 1)
        XCTAssertEqual(box.blocks[0].sourceTrackID, trackID)
        XCTAssertTrue(provider.requests[0].userPrompt.contains("先前已确定技术架构"))
    }

    func testExportMarkdownHighlightFormattingInLayer2() {
        var s = NoteSession(title: "高亮导出", sourceDescription: "麦克风", writingMode: .meetingMinutes)
        s.outputsByMode = ["meetingMinutes": "## 议题进展\n干净的成稿正文"]
        s.cleanedBlocks = [
            CleanedBlock(startTime: 10, endTime: 20, topic: "核心",
                         text: "这是**加粗**、==数据增长20%==、!!拍板立即上线!!以及未闭合!!尾部。",
                         sourceSegmentIDs: [], style: .conciseReadable)
        ]
        let md = SessionStore.exportMarkdown(session: s, includeTranscript: false, includeReadable: true)
        XCTAssertTrue(md.contains("干净的成稿正文"))
        XCTAssertTrue(md.contains("这是**加粗**、==数据增长20%==、**拍板立即上线**以及未闭合尾部。"))
        XCTAssertFalse(md.contains("!!"))
    }

    // MARK: - HighlightMarkup.splitTopicSections

    func testHighlightMarkupSplitTopicSections() {
        // 1. Single leading topic
        let single = HighlightMarkup.splitTopicSections(initialTopic: "开场白", text: "欢迎各位参加本次会议。")
        XCTAssertEqual(single, [CleanedTopicSection(heading: "开场白", body: "欢迎各位参加本次会议。")])

        // 2. Multiple inline 【话题】 headings inside one block + highlight markers preserved
        let multiText = """
        第一段总结核心背景。
        【话题】预算评审
        今年预算==提升至500万元==，需要重点关注。
        【话题】**拍板行动项**
        会议决定!!由张三周五前交付方案!!，并保留**周例会机制**。
        """
        let multi = HighlightMarkup.splitTopicSections(initialTopic: "项目背景", text: multiText)
        XCTAssertEqual(multi.count, 3)
        XCTAssertEqual(multi[0], CleanedTopicSection(heading: "项目背景", body: "第一段总结核心背景。"))
        XCTAssertEqual(multi[1], CleanedTopicSection(heading: "预算评审", body: "今年预算==提升至500万元==，需要重点关注。"))
        XCTAssertEqual(multi[2], CleanedTopicSection(heading: "拍板行动项",
                                                     body: "会议决定!!由张三周五前交付方案!!，并保留**周例会机制**。"))
        XCTAssertFalse(multi.map(\.body).joined().contains("【话题】"))

        // 3. [话题] / 话题： / 话题: variants
        let variantsText = """
        [话题] 渠道拓展
        华东区重点推进。
        话题：组织架构
        研发团队拆分为两组。
        话题: 风险提示
        注意供应链延期。
        """
        let variants = HighlightMarkup.splitTopicSections(initialTopic: nil, text: variantsText)
        XCTAssertEqual(variants, [
            CleanedTopicSection(heading: "渠道拓展", body: "华东区重点推进。"),
            CleanedTopicSection(heading: "组织架构", body: "研发团队拆分为两组。"),
            CleanedTopicSection(heading: "风险提示", body: "注意供应链延期。")
        ])

        // 4. Empty topic fallback
        let fallback = HighlightMarkup.splitTopicSections(initialTopic: "   ", text: "纯正文没有话题标记。")
        XCTAssertEqual(fallback, [CleanedTopicSection(heading: nil, body: "纯正文没有话题标记。")])
    }

    // MARK: - Transient Error Classification & Automatic Retry

    func testIsTransientErrorClassification() {
        let realAgyModelReloadMsg = #"invalid model selection (--model "gemini-4-hydrogen-high" --effort ""): model gemini-4-hydrogen-high is not recognized as a known model or custom model in settings"#
        XCTAssertTrue(WritingPipeline.isTransientError(AgyBridgeError.processFailed(realAgyModelReloadMsg)))
        XCTAssertTrue(WritingPipeline.isTransientError(WritingPipelineError.agent(realAgyModelReloadMsg)))
        XCTAssertTrue(WritingPipeline.isTransientError(WritingPipelineError.emptyResponse))
        XCTAssertTrue(WritingPipeline.isTransientError(AgyBridgeError.noResult))
        XCTAssertTrue(WritingPipeline.isTransientError(AgyBridgeError.processFailed("退出码 1")))
        XCTAssertTrue(WritingPipeline.isTransientError(OpenAICompatibleError.timedOut("http://127.0.0.1:11434/v1")))
        XCTAssertTrue(WritingPipeline.isTransientError(OpenAICompatibleError.network("connection reset by peer")))
        XCTAssertTrue(WritingPipeline.isTransientError(OpenAICompatibleError.http(status: 429, snippet: "rate limit exceeded")))
        XCTAssertTrue(WritingPipeline.isTransientError(OpenAICompatibleError.http(status: 503, snippet: "temporarily unavailable")))
        XCTAssertTrue(WritingPipeline.isTransientError(OpenAICompatibleError.http(status: 502, snippet: "Bad Gateway")))

        // Non-transient errors must return false
        XCTAssertFalse(WritingPipeline.isTransientError(CancellationError()))
        XCTAssertFalse(WritingPipeline.isTransientError(WritingPipelineError.noContent))
        XCTAssertFalse(WritingPipeline.isTransientError(AgyBridgeError.notInstalled))
        XCTAssertFalse(WritingPipeline.isTransientError(LocalModelError.runtimeMissing(format: .gguf)))
        XCTAssertFalse(WritingPipeline.isTransientError(LocalModelError.unknownFormat("/tmp/bad.txt")))
        XCTAssertFalse(WritingPipeline.isTransientError(OpenAICompatibleError.http(status: 401, snippet: "Unauthorized")))
        XCTAssertFalse(WritingPipeline.isTransientError(OpenAICompatibleError.http(status: 403, snippet: "Forbidden")))
        XCTAssertFalse(WritingPipeline.isTransientError(AgyBridgeError.processFailed("认证过期，请在终端运行 agy login")))
        XCTAssertFalse(WritingPipeline.isTransientError(AgyBridgeError.agentFailed("尚未登录 Antigravity")))
        XCTAssertFalse(WritingPipeline.isTransientError(WritingPipelineError.agent("HTTP 401 unauthorized")))
    }

    private final class SequencedOutcomeProvider: DraftingProvider, @unchecked Sendable {
        enum Outcome: Sendable {
            case succeed(String)
            case fail(Error, partialBeforeFail: String? = nil)
        }

        let supportsNativeConversationMemory = false
        private let lock = NSLock()
        private let handler: @Sendable (Int, DraftingRequest) -> Outcome
        private var _callCount = 0

        var callCount: Int { lock.lock(); defer { lock.unlock() }; return _callCount }

        init(handler: @escaping @Sendable (Int, DraftingRequest) -> Outcome) {
            self.handler = handler
        }

        func cancelCurrent() {}

        func stream(_ request: DraftingRequest) -> AsyncThrowingStream<AgyStreamEvent, Error> {
            lock.lock()
            _callCount += 1
            let n = _callCount
            lock.unlock()
            let outcome = handler(n, request)
            return AsyncThrowingStream { c in
                switch outcome {
                case .succeed(let text):
                    c.yield(.textDelta(text))
                    c.yield(.completed(fullText: text, conversationId: nil))
                    c.finish()
                case .fail(let error, let partial):
                    if let partial {
                        c.yield(.textDelta(partial))
                    }
                    c.finish(throwing: error)
                }
            }
        }
    }

    func testAutomaticRetrySucceedsOnThirdAttemptAndDoesNotRetryNonTransient() async throws {
        let savedDelays = WritingPipeline.retryDelaysSeconds
        WritingPipeline.retryDelaysSeconds = [0, 0]
        defer { WritingPipeline.retryDelaysSeconds = savedDelays }

        let transientErr = AgyBridgeError.processFailed(
            #"invalid model selection (--model "gemini-4-hydrogen-high" --effort ""): model gemini-4-hydrogen-high is not recognized as a known model or custom model in settings"#
        )
        let retryingProvider = SequencedOutcomeProvider { attempt, _ in
            if attempt <= 2 {
                return .fail(transientErr, partialBeforeFail: "半截脏数据")
            }
            return .succeed("【话题】重试恢复\n第三次尝试洗稿成功。")
        }
        let pipeline = WritingPipeline(providerResolver: { _ in retryingProvider })
        let res = try await pipeline.washChunk(
            segments: [seg("这是一段测试自动重试的原始语音转写。", start: 10)],
            style: .conciseReadable,
            previousContext: "",
            config: ChunkingConfig(),
            sessionGlossary: [],
            slot: slot("A"),
            onPartial: { _ in }
        )
        XCTAssertEqual(retryingProvider.callCount, 3)
        XCTAssertEqual(res.topic, "重试恢复")
        XCTAssertEqual(res.text, "第三次尝试洗稿成功。")
        XCTAssertFalse(res.text.contains("半截脏数据"))

        // Non-transient error stops immediately without retrying
        let fatalProvider = SequencedOutcomeProvider { _, _ in
            .fail(AgyBridgeError.notInstalled)
        }
        let fatalPipeline = WritingPipeline(providerResolver: { _ in fatalProvider })
        do {
            _ = try await fatalPipeline.washChunk(
                segments: [seg("测试非瞬态错误", start: 20)],
                style: .conciseReadable,
                previousContext: "",
                config: ChunkingConfig(),
                sessionGlossary: [],
                slot: slot("A"),
                onPartial: { _ in }
            )
            XCTFail("expected AgyBridgeError.notInstalled")
        } catch AgyBridgeError.notInstalled {
            XCTAssertEqual(fatalProvider.callCount, 1)
        }
    }

    // MARK: - Batch Washing Resilience

    func testWashSegmentsInBatchesSkipsSingleFailedBatchAndAbortsOnThreeConsecutiveFailures() async throws {
        let savedDelays = WritingPipeline.retryDelaysSeconds
        WritingPipeline.retryDelaysSeconds = [0, 0]
        defer { WritingPipeline.retryDelaysSeconds = savedDelays }

        // Build 9 segments of 170 chars => 3 batches of 3 segments (~510 chars each)
        let threeBatchSegs = (0..<9).map { idx in
            seg("BATCH_SEG_\(idx)_" + String(repeating: "字", count: 160), start: TimeInterval(idx * 10))
        }
        let expectedBatches = WritingPipeline.batchSegmentsForWashing(threeBatchSegs)
        XCTAssertEqual(expectedBatches.count, 3)

        let transientErr = AgyBridgeError.processFailed("503 service temporarily unavailable")
        let partialFailProvider = SequencedOutcomeProvider { _, req in
            // Fail all retry attempts for batch 2 (which contains BATCH_SEG_3_)
            if req.userPrompt.contains("BATCH_SEG_3_") {
                return .fail(transientErr)
            }
            if req.userPrompt.contains("BATCH_SEG_0_") {
                return .succeed("【话题】第一批\n第一批整理完成。")
            }
            return .succeed("【话题】第三批\n第三批整理完成。")
        }

        final class BatchCollector: @unchecked Sendable {
            let lock = NSLock()
            var blocks: [CleanedBlock] = []
            var warnings: [String] = []
            func addBlock(_ b: CleanedBlock) { lock.lock(); blocks.append(b); lock.unlock() }
            func addWarning(_ w: String) { lock.lock(); warnings.append(w); lock.unlock() }
        }

        let col = BatchCollector()
        let pipeline = WritingPipeline(providerResolver: { _ in partialFailProvider })
        try await pipeline.washSegmentsInBatches(
            segments: threeBatchSegs,
            style: .conciseReadable,
            config: ChunkingConfig(),
            sessionGlossary: [],
            slot: slot("A"),
            onProgress: { _ in },
            onBlock: { col.addBlock($0) },
            continueOnBatchError: true,
            onBatchWarning: { col.addWarning($0) }
        )

        XCTAssertEqual(col.blocks.count, 2)
        XCTAssertEqual(col.blocks.map(\.topic), ["第一批", "第三批"])
        XCTAssertEqual(col.warnings.count, 1)
        XCTAssertTrue(col.warnings[0].contains("第 2/3 批整理失败已跳过"))
        XCTAssertTrue(col.warnings[0].contains("整理剩余"))

        let coveredIDs = Set(col.blocks.flatMap(\.sourceSegmentIDs))
        for s in expectedBatches[0] { XCTAssertTrue(coveredIDs.contains(s.id)) }
        for s in expectedBatches[1] { XCTAssertFalse(coveredIDs.contains(s.id), "failed batch segment must stay uncovered") }
        for s in expectedBatches[2] { XCTAssertTrue(coveredIDs.contains(s.id)) }
        // 1 call for batch 1 + 3 attempts for batch 2 + 1 call for batch 3 = 5
        XCTAssertEqual(partialFailProvider.callCount, 5)

        // Part 2: 5 batches where backend is completely down -> aborts early after 3 consecutive failures
        let fiveBatchSegs = (0..<15).map { idx in
            seg("FAIL_SEG_\(idx)_" + String(repeating: "字", count: 160), start: TimeInterval(idx * 10))
        }
        XCTAssertEqual(WritingPipeline.batchSegmentsForWashing(fiveBatchSegs).count, 5)

        let deadProvider = SequencedOutcomeProvider { _, _ in .fail(transientErr) }
        let deadCol = BatchCollector()
        let deadPipeline = WritingPipeline(providerResolver: { _ in deadProvider })
        do {
            try await deadPipeline.washSegmentsInBatches(
                segments: fiveBatchSegs,
                style: .conciseReadable,
                config: ChunkingConfig(),
                sessionGlossary: [],
                slot: slot("A"),
                onProgress: { _ in },
                onBlock: { deadCol.addBlock($0) },
                continueOnBatchError: true,
                onBatchWarning: { deadCol.addWarning($0) }
            )
            XCTFail("expected early abort after 3 consecutive failures")
        } catch {
            XCTAssertEqual(deadCol.blocks.count, 0)
            XCTAssertEqual(deadCol.warnings.count, 3)
            XCTAssertEqual(deadProvider.callCount, 9) // 3 batches x 3 attempts, batches 4 & 5 skipped
        }
    }

    // MARK: - Clean Standalone Exports

    func testStandaloneReadableAndRawTranscriptExports() {
        let fixedDate = Date(timeIntervalSince1970: 1_760_000_000)
        var s = NoteSession(title: "季度产品复盘", createdAt: fixedDate, updatedAt: fixedDate,
                            sourceDescription: "系统音频", draftMarkdown: "右侧草稿不应泄露",
                            writingMode: .meetingMinutes)
        s.outputsByMode = ["meetingMinutes": "## 议题进展\n右侧纪要也不应泄露"]
        s.cleanedBlocks = [
            CleanedBlock(
                startTime: 70, endTime: 120, topic: "业绩回顾",
                text: "本季营收==增长25%==，表现超预期。\n【话题】产品规划\n团队决定!!下周五前上线V2!!，并强化**核心体验**。",
                sourceSegmentIDs: [], style: .conciseReadable
            ),
            CleanedBlock(
                startTime: 5, endTime: 30, topic: nil,
                text: "开场同步会议议程。",
                sourceSegmentIDs: [], style: .conciseReadable
            )
        ]
        s.segments = [
            TranscriptSegment(startTime: 65, endTime: 70, text: "第二条原话内容", isFinal: true, channel: .systemAudio),
            TranscriptSegment(startTime: 3, endTime: 5, text: "第一条原话内容", isFinal: true, channel: .microphone),
            TranscriptSegment(startTime: 8, endTime: 9, text: "临时未完成句", isFinal: false, channel: .microphone)
        ]

        // 1. exportReadableMarkdown(includeTimestamps: false) — default publication-ready mode
        let clean = SessionStore.exportReadableMarkdown(session: s)
        XCTAssertTrue(clean.hasPrefix("# 季度产品复盘\n\n日期："))
        XCTAssertTrue(clean.contains("开场同步会议议程。"))
        XCTAssertTrue(clean.contains("## 业绩回顾\n\n本季营收==增长25%==，表现超预期。"))
        XCTAssertTrue(clean.contains("## 产品规划\n\n团队决定**下周五前上线V2**，并强化**核心体验**。"))
        XCTAssertFalse(clean.contains("【话题】"))
        XCTAssertFalse(clean.contains("!!"))
        XCTAssertFalse(clean.contains("[00:"))
        XCTAssertFalse(clean.contains("[01:"))
        XCTAssertFalse(clean.contains("[02:"))
        XCTAssertFalse(clean.contains("右侧草稿不应泄露"))
        XCTAssertFalse(clean.contains("右侧纪要也不应泄露"))
        XCTAssertFalse(clean.contains("第一条原话内容"))
        XCTAssertLessThan(clean.range(of: "开场同步会议议程。")!.lowerBound,
                          clean.range(of: "## 业绩回顾")!.lowerBound)
        XCTAssertLessThan(clean.range(of: "## 业绩回顾")!.lowerBound,
                          clean.range(of: "## 产品规划")!.lowerBound)

        // 2. exportReadableMarkdown(includeTimestamps: true)
        let timed = SessionStore.exportReadableMarkdown(session: s, includeTimestamps: true)
        XCTAssertTrue(timed.contains("### [00:05 – 00:30]\n\n开场同步会议议程。"))
        XCTAssertTrue(timed.contains("### [01:10 – 02:00] 业绩回顾\n\n本季营收==增长25%==，表现超预期。"))
        XCTAssertTrue(timed.contains("### 产品规划\n\n团队决定**下周五前上线V2**，并强化**核心体验**。"))
        XCTAssertFalse(timed.contains("【话题】"))
        XCTAssertFalse(timed.contains("右侧纪要也不应泄露"))
        XCTAssertFalse(timed.contains("第一条原话内容"))

        // 3. exportRawTranscriptMarkdown
        let raw = SessionStore.exportRawTranscriptMarkdown(session: s)
        XCTAssertTrue(raw.hasPrefix("# 季度产品复盘 — 逐字原稿\n\n"))
        XCTAssertTrue(raw.contains("- **[00:03]** [麦克风] 第一条原话内容"))
        XCTAssertTrue(raw.contains("- **[01:05]** [系统音频] 第二条原话内容"))
        XCTAssertFalse(raw.contains("临时未完成句"))
        XCTAssertLessThan(raw.range(of: "第一条原话内容")!.lowerBound,
                          raw.range(of: "第二条原话内容")!.lowerBound)

        // 4. Existing exportMarkdown Layer-2 also splits inline 【话题】 without leaking raw tag
        let combined = SessionStore.exportMarkdown(session: s, includeTranscript: false, includeReadable: true)
        XCTAssertTrue(combined.contains("### [01:10] 业绩回顾"))
        XCTAssertTrue(combined.contains("### 产品规划"))
        XCTAssertFalse(combined.contains("【话题】"))
    }
}
