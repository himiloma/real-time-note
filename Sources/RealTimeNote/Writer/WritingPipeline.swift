import Foundation

// MARK: - Shared formatting helpers

enum TranscriptFormat {
    /// `mm:ss` (minutes may exceed 59 for long recordings).
    static func timestamp(_ t: TimeInterval) -> String {
        let total = max(0, Int(t.rounded(.down)))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

enum WritingPipelineError: LocalizedError {
    case noContent
    case emptyResponse
    case agent(String)

    var errorDescription: String? {
        switch self {
        case .noContent: return "没有可发送的速记内容。"
        case .emptyResponse: return "Antigravity 返回了空内容。"
        case .agent(let m): return "Antigravity 出错：\(m)"
        }
    }
}

enum PipelinePriority: Int, Sendable {
    case high = 0
    case low = 1
}

/// Serializes drafting calls (never overlap heavy calls) with priority ordering:
/// `.high` (live) waiters are always woken before `.low` (background backfill) waiters.
private actor SerialGate {
    private struct Waiter {
        let id: UUID
        let priority: PipelinePriority
        let generation: Int
        let continuation: CheckedContinuation<Void, Error>
    }

    private var busy = false
    private var minValidGeneration = 0
    private var waiters: [Waiter] = []

    func acquire(priority: PipelinePriority, generation: Int) async throws {
        try Task.checkCancellation()
        if generation < minValidGeneration { throw CancellationError() }
        if !busy {
            busy = true
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if Task.isCancelled || generation < self.minValidGeneration {
                    cont.resume(throwing: CancellationError())
                    return
                }
                if !self.busy {
                    self.busy = true
                    cont.resume()
                    return
                }
                self.waiters.append(Waiter(id: id, priority: priority, generation: generation, continuation: cont))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    func release() {
        if let idx = waiters.firstIndex(where: { $0.priority == .high }) {
            let next = waiters.remove(at: idx)
            next.continuation.resume()
        } else if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume()
        } else {
            busy = false
        }
    }

    func cancelWaiter(id: UUID) {
        if let idx = waiters.firstIndex(where: { $0.id == id }) {
            let w = waiters.remove(at: idx)
            w.continuation.resume(throwing: CancellationError())
        }
    }

    func cancelWaiters(beforeGeneration gen: Int) {
        if gen > minValidGeneration { minValidGeneration = gen }
        var remaining: [Waiter] = []
        for w in waiters {
            if w.generation < gen {
                w.continuation.resume(throwing: CancellationError())
            } else {
                remaining.append(w)
            }
        }
        waiters = remaining
    }
}

// MARK: - Pipeline

final class WritingPipeline: @unchecked Sendable {
    typealias ProviderResolver = @Sendable (DraftingSlotConfig) -> any DraftingProvider

    private let resolver: ProviderResolver
    private let gate = SerialGate()
    private let stateLock = NSLock()
    private var generation = 0
    private var activeProvider: (any DraftingProvider)?

    static let outputFooter = "只输出结果正文，不要调用任何工具，不要读写文件，不要解释。"

    /// Testability seam: inject any provider resolver.
    init(providerResolver: @escaping @Sendable (DraftingSlotConfig) -> any DraftingProvider) {
        self.resolver = providerResolver
    }

    convenience init(factory: DraftingProviderFactory) {
        self.init(providerResolver: { slot in factory.provider(for: slot) })
    }

    convenience init(service: AntigravityServicing) {
        self.init(factory: DraftingProviderFactory(agyService: service))
    }

    // MARK: Cancellation

    func cancel() {
        stateLock.lock()
        generation += 1
        let gen = generation
        let provider = activeProvider
        stateLock.unlock()
        provider?.cancelCurrent()
        Task { await self.gate.cancelWaiters(beforeGeneration: gen) }
    }

    private func currentGeneration() -> Int {
        stateLock.lock(); defer { stateLock.unlock() }
        return generation
    }

    private func setActive(_ p: (any DraftingProvider)?) {
        stateLock.lock(); activeProvider = p; stateLock.unlock()
    }

    // MARK: Templates

    static let meetingMinutesSystemPrompt = """
    你是一名资深的会议纪要秘书。你收到的是已经去除口水词的「可读会议内容」（带 [mm:ss] 时间锚点，可能有【话题】标题），请据此维护一份结构化的会议纪要。

    纪要必须严格采用以下固定的五个二级标题，按此顺序输出，缺少内容的部分写「（暂无）」：
    ## 议题进展
    ## 核心要点
    ## 已达成决议
    ## 待办 Action Items
    ## 未决问题

    撰写要求：
    1. 「议题进展」按议题归并，同一议题的讨论合并在一起，写清目前进展与各方立场；不要按时间顺序流水账式罗列。
    2. 「核心要点」提炼最重要的观点、事实与数据（数字、日期、人名、机构名必须忠实，不得四舍五入）。
    3. 「已达成决议」只写会上明确达成一致或拍板的事项；尚在讨论的不要写进来。
    4. 「待办 Action Items」逐条使用「- [ ] 负责人 / 事项 / 期限（若提及）」格式；未提及负责人或期限时写「待定」，不得臆造。
    5. 「未决问题」记录尚无结论、需要后续跟进的问题；一旦后文已解决，应把它移入「已达成决议」并从此处删除。
    6. 严禁编造发言中没有的信息；不确定的内容标注「（待核实）」。语言简洁、客观，使用规范书面语。
    7. 使用 Markdown 输出，文档开头不需要额外的总标题以外的内容。
    """

    static let builtInTemplates: [WritingTemplate] = [
        WritingTemplate(
            id: UUID(uuidString: "6B1D0A10-0000-4000-8000-000000000005")!,
            mode: .meetingMinutes,
            name: "会议纪要",
            systemPrompt: meetingMinutesSystemPrompt,
            incrementalPrompt: """
            请把「新增内容」合并进现有纪要：同一议题归并到已有条目下；已解决的未决问题移入「已达成决议」；新的行动项按「- [ ] 负责人 / 事项 / 期限」追加，已有行动项保持不变；不要按时间顺序堆砌，不要删除仍然有效的内容。必须返回完整的更新后纪要，而不是只给出修改部分。
            """,
            finalPassPrompt: """
            请对会议纪要做终稿审校：合并重复的议题与要点；核对人名、数据、日期与原内容一致；确认每一项决议确已达成、每一个行动项格式规范（负责人 / 事项 / 期限）；把已被后文解决的未决问题移入决议；补充一句话的会议概述放在文档标题之后。严格保持五个固定二级标题，不得新增原内容没有的事实。输出完整的最终纪要。
            """,
            isBuiltIn: true),

        WritingTemplate(
            id: UUID(uuidString: "6B1D0A10-0000-4000-8000-000000000001")!,
            mode: .newsArticle,
            name: "新闻通稿",
            systemPrompt: """
            你是一名资深新闻编辑，正在根据现场发言内容（已去除口水词的可读文字，带 [mm:ss] 时间锚点）撰写新闻通稿。

            写作要求：
            1. 采用倒金字塔结构：标题 → 导语（一段话交代何时、何地、何人、何事、为何、如何，即 5W1H）→ 核心事实 → 关键人物原话 → 背景信息。
            2. 语言客观、中立、简洁，不夹带评论和主观形容；把口语表达改写为规范的书面语。
            3. 数据、金额、日期、人名、职务、机构名必须忠实于原内容，严禁编造或推测其中没有的信息；不确定的内容用「（待核实）」标注。
            4. 直接引语必须忠实原话，不得改变原意；能识别发言人时注明发言人。
            5. 内容可能残留同音错字，请结合上下文和术语表修正明显的错误。
            6. 使用 Markdown 输出：「# 标题」，正文分若干自然段，必要时使用「## 小标题」。
            """,
            incrementalPrompt: """
            请把「新增内容」中的新信息整合进稿件：保持已有的结构与文风；新事实放入合适的位置（重要信息可上调进导语），重复内容合并；与已有内容矛盾时以较新的内容为准并保持谨慎；不要删除已有的有效内容。必须返回完整的更新后稿件，而不是只给出修改部分。
            """,
            finalPassPrompt: """
            请对稿件做终稿审校：
            1. 检查并优化标题与导语，确保 5W1H 完整、重点突出；
            2. 核对人名、职务、机构、数据、时间前后一致，并与原内容相符，发现不符以原内容为准修正；
            3. 删除重复、冗余和残留的口语表达，理顺逻辑与段落；
            4. 保证原话引用准确；
            5. 不得新增原内容中没有的事实。
            输出完整的最终稿件。
            """,
            isBuiltIn: true),

        WritingTemplate(
            id: UUID(uuidString: "6B1D0A10-0000-4000-8000-000000000003")!,
            mode: .deepSummary,
            name: "深度总结",
            systemPrompt: """
            你是一名擅长深度分析的研究型编辑，正在根据发言/会议内容（已去除口水词的可读文字）撰写一份深度总结。

            文档结构（使用 Markdown，固定四个二级标题，按此顺序）：
            ## 核心结论
            用 3–5 句话概括最重要的结论与立场，让读者只看这一节就能抓住全貌。
            ## 论点拆解
            把发言按论点归类，每个论点写明：主张是什么、依据/论证是什么、有无分歧或前提条件。可用分点和小标题。
            ## 关键数据与洞见
            逐条列出关键数据（数字、金额、百分比、日期、产品/机构名称，必须逐字忠实），并给出数据背后的洞见或影响，另外摘录最有价值的原话金句（用「> 」引用，注明发言人，能识别时）。
            ## 延伸思考
            基于内容提出值得继续追问的问题、潜在风险与可能的后续方向；必须明确标注哪些是你的推断，不得与原内容的事实混淆。

            要求：严禁编造原内容中没有的事实与数字；内容可能残留同音错字，请结合上下文和术语表修正；文首给出一个简短标题。
            """,
            incrementalPrompt: """
            请把「新增内容」整合进现有的深度总结：新论点归入「论点拆解」，新数据与金句补入「关键数据与洞见」，必要时更新「核心结论」与「延伸思考」；合并重复内容，不要删除仍然有效的内容。必须返回完整的更新后文档，而不是只给出修改部分。
            """,
            finalPassPrompt: """
            请对深度总结做终稿审校：确保「核心结论」准确凝练、论点之间逻辑清晰无重复；核对数据与人名与原内容一致；精选最有价值的金句；「延伸思考」中的推断须明确标注；严格保持四个固定二级标题；不得新增原内容中没有的事实。输出完整的最终文档。
            """,
            isBuiltIn: true),

        WritingTemplate(
            id: UUID(uuidString: "6B1D0A10-0000-4000-8000-000000000002")!,
            mode: .polishTranscript,
            name: "完整润色稿",
            systemPrompt: """
            你是一名专业的文字稿编辑，负责把已初步去除口水词的发言内容进一步润色为一篇完整、可直接阅读的文字稿。

            润色要求：
            1. 忠实原意：不增加、不删减、不改变任何事实、数据、人名与观点，不做总结或评论。
            2. 去除残留的口语赘词、无意义的重复和卡顿、说错后又改口的前半句。
            3. 修正明显的同音错字、错别字和断句错误，结合上下文和术语表校正专有名词。
            4. 保留说话人的观点、语气和个人表达风格，不要改写成官样文章。
            5. 按话题合理分段，并为较长的段落加上简短的小标题（「## 小标题」）。
            6. 如能区分不同发言人，请用「**发言人：**」的形式标注；无法确定时不要臆测。
            7. 使用 Markdown 输出，文首给出一个简短标题。
            """,
            incrementalPrompt: """
            请按照上述润色要求处理「新增内容」，并把润色后的内容接续到现有文字稿末尾（必要时可微调衔接处的分段）；已有部分保持不变。必须返回完整的文字稿，而不是只给出新增部分。
            """,
            finalPassPrompt: """
            请对整篇文字稿做终稿校对：统一术语、人名和标点的写法；检查分段与小标题是否合理；消除残留的口语赘词、重复和错别字；确认没有增删任何事实和观点。输出完整的最终文字稿。
            """,
            isBuiltIn: true),

        WritingTemplate(
            id: UUID(uuidString: "6B1D0A10-0000-4000-8000-000000000006")!,
            mode: .interviewTranscript,
            name: "采访实录",
            systemPrompt: """
            你是一名资深的人物/访谈编辑，负责把采访或对谈的发言内容（已去除部分口水词，带 [mm:ss] 时间锚点）整理成一篇可发布的「采访实录」。

            整理要求：
            1. 采用问答结构：用「**记者：**」「**受访者姓名：**」（或「**主持人：** / **嘉宾：**」）区分发言人；能从内容中识别身份与姓名时写明，无法确定时用「**提问者：** / **受访者：**」，不得臆测姓名。
            2. 去口水化：删除「嗯、啊、那个、就是说」等填充词、重复、卡顿与无信息的客套，但保留说话人的语气、观点与个人表达风格，不得改写观点。
            3. 忠实原意：不增加、不删减实质内容，数据、人名、机构名必须与原内容一致；不得编造。
            4. 保留金句：对特别精彩、有传播价值的原话，用加粗标出，原样保留不要改写。
            5. 按话题分段，并为每个主要话题加上简短的小标题（「## 话题」）；文首给出标题和一段两三句话的导语，概括采访对象与主要话题。
            6. 内容可能残留同音错字，请结合上下文和术语表修正。使用 Markdown 输出。
            """,
            incrementalPrompt: """
            请按照上述要求把「新增内容」整理为问答并接续到现有采访实录末尾（必要时可微调衔接处）；已有部分保持不变。必须返回完整的更新后实录，而不是只给出新增部分。
            """,
            finalPassPrompt: """
            请对采访实录做终稿审校：统一发言人称谓与人名写法；检查问答归属是否正确、话题分段与小标题是否合理；消除残留口水词与重复；确认金句忠实原话并已加粗；完善导语；不得增删事实与观点。输出完整的最终实录。
            """,
            isBuiltIn: true),

        WritingTemplate(
            id: UUID(uuidString: "6B1D0A10-0000-4000-8000-000000000004")!,
            mode: .custom,
            name: "自定义",
            systemPrompt: """
            你是一名专业的写作助手，正在根据发言内容（已去除口水词的可读文字）撰写稿件。

            【在此处描述你想要的稿件类型、读者对象、篇幅、结构和语气】

            通用要求：
            1. 内容必须忠实于原内容，不得编造其中没有的事实、数据和人名。
            2. 把口语改写为通顺的书面表达，修正明显的同音错字，结合术语表校正专有名词。
            3. 使用 Markdown 输出。
            """,
            incrementalPrompt: """
            请把「新增内容」整合进现有稿件，保持已有的结构与风格，合并重复内容。必须返回完整的更新后稿件，而不是只给出修改部分。
            """,
            finalPassPrompt: """
            请对稿件做终稿审校：检查结构与逻辑，消除重复与口语残留，核对人名、数据与原内容一致，不得新增原内容中没有的事实。输出完整的最终稿件。
            """,
            isBuiltIn: true)
    ]


    static func template(for mode: WritingMode, in templates: [WritingTemplate]) -> WritingTemplate {
        if let t = templates.first(where: { $0.mode == mode }) { return t }
        return builtInTemplates.first(where: { $0.mode == mode }) ?? builtInTemplates[0]
    }

    // MARK: Auto flush

    static func evaluateAutoFlush(segments: [TranscriptSegment], lastSegmentDate: Date?, now: Date,
                                  config: ChunkingConfig) -> [TranscriptSegment]? {
        let unsent = segments.filter {
            $0.isFinal && !$0.isSentToWriter && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !unsent.isEmpty else { return nil }
        let chars = unsent.reduce(0) { $0 + $1.text.count }
        if chars >= config.minCharsToSend { return unsent }
        if let last = lastSegmentDate,
           now.timeIntervalSince(last) >= config.silencePauseSeconds,
           chars >= config.minCharsOnPause {
            return unsent
        }
        return nil
    }

    // MARK: Splitting

    static func splitLongTranscript(_ text: String, maxChars: Int, overlapChars: Int) -> [String] {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let maxChars = max(1, maxChars)
        let overlapChars = max(0, overlapChars)
        if text.count <= maxChars { return [text] }

        let units = makeUnits(text, maxChars: maxChars)

        var pieces: [String] = []
        var current: [String] = []   // overlap units followed by new units
        var currentLen = 0
        var overlapUnitCount = 0     // leading units in `current` that are carried-over context

        func flush() {
            let s = current.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            if !s.isEmpty { pieces.append(s) }
            // build overlap from trailing units
            var carried: [String] = []
            var len = 0
            if overlapChars > 0 {
                for u in current.reversed() {
                    if len + u.count > overlapChars { break }
                    carried.insert(u, at: 0)
                    len += u.count
                }
                if carried.isEmpty, let last = current.last {
                    // No whole sentence fits: fall back to raw trailing characters.
                    let tail = String(last.suffix(overlapChars))
                    if !tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        carried = [tail]; len = tail.count
                    }
                }
            }
            current = carried
            currentLen = len
            overlapUnitCount = carried.count
        }

        for unit in units {
            if currentLen + unit.count > maxChars {
                if current.count > overlapUnitCount {
                    flush()
                }
                // Make room by dropping carried-over context if needed.
                while currentLen + unit.count > maxChars, !current.isEmpty {
                    let dropped = current.removeFirst()
                    currentLen -= dropped.count
                    overlapUnitCount = max(0, overlapUnitCount - 1)
                }
            }
            current.append(unit)
            currentLen += unit.count
        }
        if current.count > overlapUnitCount {
            let s = current.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            if !s.isEmpty { pieces.append(s) }
        }
        return pieces
    }

    /// Break text into atomic units (lines, then sentences, then hard splits), each ≤ maxChars.
    private static func makeUnits(_ text: String, maxChars: Int) -> [String] {
        var lines: [String] = []
        var cur = ""
        for ch in text {
            cur.append(ch)
            if ch == "\n" || ch == "\r\n" {
                lines.append(cur)
                cur = ""
            }
        }
        if !cur.isEmpty { lines.append(cur) }

        var units: [String] = []
        for line in lines {
            if line.count <= maxChars {
                units.append(line)
                continue
            }
            for sentence in splitSentences(line) {
                if sentence.count <= maxChars {
                    units.append(sentence)
                } else {
                    var chars = Array(sentence)
                    while !chars.isEmpty {
                        let n = min(maxChars, chars.count)
                        units.append(String(chars[0..<n]))
                        chars.removeFirst(n)
                    }
                }
            }
        }
        return units
    }

    private static func splitSentences(_ line: String) -> [String] {
        let strong: Set<Character> = ["。", "！", "？", "!", "?", "；", ";"]
        let closers: Set<Character> = ["”", "’", "」", "』", "）", ")", "\"", "'", "】"]
        let chars = Array(line)
        var out: [String] = []
        var cur = ""
        var i = 0
        while i < chars.count {
            let c = chars[i]
            cur.append(c)
            var isEnd = strong.contains(c)
            if !isEnd, c == ".", i + 1 >= chars.count || chars[i + 1].isWhitespace {
                isEnd = true
            }
            if isEnd {
                // absorb following terminators / closing quotes
                while i + 1 < chars.count, strong.contains(chars[i + 1]) || closers.contains(chars[i + 1]) {
                    i += 1
                    cur.append(chars[i])
                }
                // absorb trailing whitespace so the next sentence starts cleanly
                while i + 1 < chars.count, chars[i + 1].isWhitespace {
                    i += 1
                    cur.append(chars[i])
                }
                out.append(cur)
                cur = ""
            }
            i += 1
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    // MARK: Text utilities

    /// Trimmed, non-empty, de-duplicated (order-preserving) union of global and per-session glossary terms.
    static func mergedGlossary(global: [String], session: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in global + session {
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty, seen.insert(t).inserted { out.append(t) }
        }
        return out
    }

    /// The last 1–2 sentences of `text` (used as hand-off context between washed blocks).
    /// Sentences end with 。！？!?… or ".", or a newline; an unterminated trailing clause is capped at ~120 chars.
    static func extractTailSentences(from text: String, maxSentences: Int = 2) -> String {
        let trimmed = HighlightMarkup.stripMarkers(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, maxSentences > 0 else { return "" }
        let terminators: Set<Character> = ["。", "！", "？", "!", "?", "…"]
        let closers: Set<Character> = ["”", "’", "」", "』", "）", ")", "\"", "'", "】"]
        let chars = Array(trimmed)
        var sentences: [String] = []
        var cur = ""
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "\n" || c == "\r\n" {
                let s = cur.trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty { sentences.append(s) }
                cur = ""
                i += 1
                continue
            }
            cur.append(c)
            var isEnd = terminators.contains(c)
            if !isEnd, c == ".", i + 1 >= chars.count || chars[i + 1].isWhitespace { isEnd = true }
            if isEnd {
                while i + 1 < chars.count, terminators.contains(chars[i + 1]) || closers.contains(chars[i + 1])
                        || (chars[i + 1] == "." ) {
                    i += 1
                    cur.append(chars[i])
                }
                let s = cur.trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty { sentences.append(s) }
                cur = ""
            }
            i += 1
        }
        let rest = cur.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rest.isEmpty { sentences.append(rest) }
        let cap = 120
        let tail = sentences.suffix(maxSentences).map { $0.count > cap ? "…" + String($0.suffix(cap)) : $0 }
        var joined = ""
        for s in tail {
            if let last = joined.last, last.isASCII, !last.isWhitespace { joined += " " }
            joined += s
        }
        return joined
    }


    // MARK: Prompt building

    static func glossaryBlock(_ config: ChunkingConfig) -> String {
        glossaryBlock(terms: mergedGlossary(global: config.glossaryTerms, session: []))
    }

    static func glossaryBlock(terms rawTerms: [String]) -> String {
        let terms = mergedGlossary(global: rawTerms, session: [])
        guard !terms.isEmpty else { return "" }
        return "【专有名词 / 术语参考表】速记由语音识别生成，遇到同音或近音的错字，请优先按此表修正：\n"
            + terms.joined(separator: "、")
    }

    /// `[mm:ss] text` lines for final, non-blank segments sorted by start time.
    static func formatTranscript(_ segments: [TranscriptSegment], includeChannelTags: Bool = false) -> String {
        let usable = segments
            .filter { $0.isFinal && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.startTime < $1.startTime }
        let showTags = includeChannelTags && Set(usable.map { $0.channel }).count > 1
        return usable.map { seg in
            let text = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let tag = showTags ? "\(seg.channel.displayTag) " : ""
            return "[\(TranscriptFormat.timestamp(seg.startTime))] \(tag)\(text)"
        }.joined(separator: "\n")
    }

    static func systemPrompt(for template: WritingTemplate) -> String {
        template.systemPrompt + "\n\n" + outputFooter
    }

    static let mapSystemPrompt = """
    你是一名严谨的速记要点提炼助手。你会按时间顺序分段收到一份较长的现场速记（语音转写），请对每一段忠实地提炼要点：\
    用条目列出事实、数据、人名/职务/机构、时间地点，以及值得引用的关键原话（保留原话并标注时间戳）。\
    不得遗漏任何数字和专有名词，不得编造，不要成稿。
    """ + "\n\n" + outputFooter

    /// Builds the incremental request. `conversationId` must already be the *effective* id
    /// (nil for providers without native memory, or when the conversation cannot be reused).
    static func buildIncrementalRequest(chunkText: String, template: WritingTemplate, config: ChunkingConfig,
                                        conversationId: String?, currentDraft: String,
                                        sessionGlossary: [String] = []) -> DraftingRequest {
        let draft = currentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let glossary = glossaryBlock(terms: mergedGlossary(global: config.glossaryTerms, session: sessionGlossary))
        var parts: [String] = []
        let hasConversation = !(conversationId ?? "").isEmpty

        if hasConversation {
            parts.append("继续之前的写作任务。以下是新增的速记，请把它整合进你上一次输出的最新稿件。")
            if !glossary.isEmpty { parts.append(glossary) }
            parts.append("【新增速记】\n\(chunkText)")
            parts.append(template.incrementalPrompt)
            parts.append("不要编造速记中不存在的信息；返回完整的更新后稿件。")
        } else {
            if !glossary.isEmpty { parts.append(glossary) }
            if draft.isEmpty {
                parts.append("【速记】（第一批）\n\(chunkText)")
                parts.append("这是第一批速记，请据此按上述要求创建稿件初稿。后续还会陆续补充新的速记，届时需要在初稿基础上继续完善。不要编造速记中不存在的信息。")
            } else {
                parts.append("【当前稿件】\n\(draft)")
                parts.append("【新增速记】\n\(chunkText)")
                parts.append(template.incrementalPrompt)
                parts.append("不要编造速记中不存在的信息；返回完整的更新后稿件。")
            }
        }
        parts.append(outputFooter)
        return DraftingRequest(systemPrompt: systemPrompt(for: template),
                               userPrompt: parts.joined(separator: "\n\n"),
                               conversationId: hasConversation ? conversationId : nil)
    }

    /// Remove reasoning blocks (`<think>…</think>`) and a wrapping ``` fence the model might add.
    static func cleanOutput(_ text: String) -> String {
        var s = text
        if s.contains("<think>") || s.contains("</think>") {
            if let regex = try? NSRegularExpression(pattern: "<think>[\\s\\S]*?</think>") {
                s = regex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
            }
            if let open = s.range(of: "<think>") {
                s = String(s[s.startIndex..<open.lowerBound])      // unclosed block: still thinking
            } else if let close = s.range(of: "</think>") {
                s = String(s[close.upperBound...])                 // template pre-opened the block
            }
        }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("```"), s.hasSuffix("```"), s.count > 6 {
            var lines = s.components(separatedBy: "\n")
            if lines.count >= 3 {
                lines.removeFirst()
                lines.removeLast()
                s = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return s
    }

    // MARK: Transient error classification & retry

    /// Delays (in seconds) between retry attempts on transient provider errors (up to `1 + retryDelaysSeconds.count` attempts).
    /// Tests may override to `[0, 0]` for instant execution.
    nonisolated(unsafe) static var retryDelaysSeconds: [Double] = [1.5, 3.5]

    private static let authStatusRegex = try? NSRegularExpression(pattern: #"(?<!\d)(401|403)(?!\d)"#)
    private static let transientStatusRegex = try? NSRegularExpression(pattern: #"(?<!\d)(429|500|502|503|504)(?!\d)"#)

    /// Returns `true` for transient provider/network/server errors that are safe to retry automatically.
    static func isTransientError(_ error: Error) -> Bool {
        if error is CancellationError || Task.isCancelled { return false }

        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled, .userAuthenticationRequired, .userCancelledAuthentication, .badURL, .unsupportedURL:
                return false
            case .timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotFindHost,
                 .cannotConnectToHost, .dnsLookupFailed, .secureConnectionFailed, .badServerResponse:
                return true
            default:
                break
            }
        }

        if let pipeError = error as? WritingPipelineError {
            switch pipeError {
            case .noContent: return false
            case .emptyResponse: return true
            case .agent: break // inspect message below
            }
        }

        if let localError = error as? LocalModelError {
            switch localError {
            case .emptyPath, .pathNotFound, .unknownFormat, .runtimeMissing,
                 .customRuntimeInvalid, .noFreePort, .launchFailed, .exitedEarly:
                return false
            case .startTimeout:
                return true
            }
        }

        if let openAIError = error as? OpenAICompatibleError {
            switch openAIError {
            case .invalidURL:
                return false
            case .timedOut, .network, .cannotConnect:
                return true
            case .http(let status, let snippet):
                if status == 401 || status == 403 { return false }
                if status == 408 || status == 429 || (500...504).contains(status) { return true }
                if looksLikeAuthErrorText(snippet) { return false }
                return looksLikeTransientErrorText(snippet)
            }
        }

        if let agyError = error as? AgyBridgeError {
            switch agyError {
            case .notInstalled, .launchFailed:
                return false
            case .noResult:
                return true
            case .processFailed(let msg):
                return !looksLikeAuthErrorText(msg)
            case .agentFailed(let msg):
                if looksLikeAuthErrorText(msg) { return false }
                return looksLikeTransientErrorText(msg)
            }
        }

        let combined = error.localizedDescription + "\n" + String(describing: error)
        if looksLikeAuthErrorText(combined) { return false }
        return looksLikeTransientErrorText(combined)
    }

    private static func looksLikeAuthErrorText(_ text: String) -> Bool {
        if AntigravityBridge.looksLikeAuthProblem(text) { return true }
        let lower = text.lowercased()
        let authMarkers = [
            "agy login", "尚未登录", "未登录", "forbidden", "invalid api key", "invalid_api_key", "permission denied"
        ]
        if authMarkers.contains(where: { lower.contains($0) }) { return true }
        if let re = authStatusRegex,
           re.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)) != nil {
            return true
        }
        return false
    }

    private static func looksLikeTransientErrorText(_ text: String) -> Bool {
        let lower = text.lowercased()
        let transientMarkers = [
            "not recognized as a known model",
            "invalid model selection",
            "timed out",
            "timeout",
            "超时",
            "connection reset",
            "temporarily unavailable",
            "rate limit",
            "network",
            "网络错误",
            "emptyresponse"
        ]
        if transientMarkers.contains(where: { lower.contains($0) }) { return true }
        if let re = transientStatusRegex,
           re.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)) != nil {
            return true
        }
        return false
    }

    // MARK: Single provider call (serialized)

    private func runCall(provider: any DraftingProvider, system: String, user: String, conversationId: String?,
                         priority: PipelinePriority = .high,
                         onPartial: (@Sendable (String) -> Void)?) async throws -> (text: String, conversationId: String?) {
        let startGeneration = currentGeneration()
        try await gate.acquire(priority: priority, generation: startGeneration)
        do {
            try Task.checkCancellation()
            if currentGeneration() != startGeneration { throw CancellationError() }
            setActive(provider)
            let result = try await streamWithRetry(
                provider: provider,
                system: system,
                user: user,
                conversationId: conversationId,
                generation: startGeneration,
                onPartial: onPartial
            )
            setActive(nil)
            await gate.release()
            return result
        } catch {
            setActive(nil)
            await gate.release()
            throw error
        }
    }

    private func streamWithRetry(
        provider: any DraftingProvider,
        system: String,
        user: String,
        conversationId: String?,
        generation startGeneration: Int,
        onPartial: (@Sendable (String) -> Void)?
    ) async throws -> (text: String, conversationId: String?) {
        let delays = Self.retryDelaysSeconds
        let maxAttempts = 1 + delays.count
        var lastError: Error?

        for attempt in 0..<maxAttempts {
            try Task.checkCancellation()
            if currentGeneration() != startGeneration { throw CancellationError() }
            do {
                return try await withTaskCancellationHandler {
                    try await self.consume(provider: provider, system: system, user: user,
                                           conversationId: conversationId, onPartial: onPartial)
                } onCancel: {
                    provider.cancelCurrent()
                }
            } catch {
                lastError = error
                if error is CancellationError || Task.isCancelled || currentGeneration() != startGeneration {
                    throw error
                }
                let isLastAttempt = (attempt >= maxAttempts - 1)
                guard !isLastAttempt, Self.isTransientError(error) else {
                    throw error
                }
                let delay = delays[attempt]
                if delay > 0 {
                    try await sleepCooperatively(seconds: delay, generation: startGeneration)
                }
            }
        }
        throw lastError ?? WritingPipelineError.emptyResponse
    }

    private func sleepCooperatively(seconds: Double, generation startGeneration: Int) async throws {
        var remaining = seconds
        while remaining > 0 {
            try Task.checkCancellation()
            if currentGeneration() != startGeneration { throw CancellationError() }
            let step = min(remaining, 0.1)
            try await Task.sleep(nanoseconds: UInt64((step * 1_000_000_000).rounded()))
            remaining -= step
        }
        try Task.checkCancellation()
        if currentGeneration() != startGeneration { throw CancellationError() }
    }

    private func consume(provider: any DraftingProvider, system: String, user: String, conversationId: String?,
                         onPartial: (@Sendable (String) -> Void)?) async throws -> (text: String, conversationId: String?) {
        var accumulated = ""
        var convo = conversationId
        var finalText: String?
        let request = DraftingRequest(systemPrompt: system, userPrompt: user, conversationId: conversationId)
        for try await event in provider.stream(request) {
            switch event {
            case .started(let id):
                if let id, !id.isEmpty { convo = id }
            case .textDelta(let delta):
                accumulated += delta
                let partial = Self.cleanOutput(accumulated)
                if !partial.isEmpty { onPartial?(partial) }
            case .completed(let full, let id):
                finalText = full
                if let id, !id.isEmpty { convo = id }
            case .error(let message):
                throw WritingPipelineError.agent(message)
            }
        }
        let candidate = Self.cleanOutput(finalText ?? "")
        let text = candidate.isEmpty ? Self.cleanOutput(accumulated) : candidate
        guard !text.isEmpty else { throw WritingPipelineError.emptyResponse }
        return (text, convo)
    }

    /// The conversation id to hand back to the caller after a call on `provider`.
    private static func returnedConversationId(provider: any DraftingProvider, result: String?, fallback: String?) -> String? {
        provider.supportsNativeConversationMemory ? (result ?? fallback) : fallback
    }

    // MARK: Incremental (slot 1)

    func sendIncremental(chunk: [TranscriptSegment], template: WritingTemplate, config: ChunkingConfig,
                         slot: DraftingSlotConfig, conversationId: String?, currentDraft: String,
                         sessionGlossary: [String] = [],
                         onPartial: @escaping @Sendable (String) -> Void) async throws -> (draft: String, conversationId: String?) {
        let chunkText = Self.formatTranscript(chunk)
        guard !chunkText.isEmpty else { throw WritingPipelineError.noContent }
        let provider = resolver(slot)
        let reuse = provider.supportsNativeConversationMemory && !(conversationId ?? "").isEmpty
        let request = Self.buildIncrementalRequest(chunkText: chunkText, template: template, config: config,
                                                   conversationId: reuse ? conversationId : nil,
                                                   currentDraft: currentDraft, sessionGlossary: sessionGlossary)
        let r = try await runCall(provider: provider, system: request.systemPrompt, user: request.userPrompt,
                                  conversationId: request.conversationId, onPartial: onPartial)
        return (r.text, Self.returnedConversationId(provider: provider, result: r.conversationId, fallback: conversationId))
    }

    // MARK: Layer 2: washing (slot 1, append-only, always a fresh conversation)

    static let washFooterHint = "输出格式：如本段出现明显的话题切换，第一行写「【话题】简短标题」，随后另起一行写洗稿后的正文；否则直接写正文。不要输出原始速记，不要重复「前文衔接」中的内容。"

    /// Extracts a leading `【话题】title` line. Returns the topic (if any) and the remaining body.
    static func parseTopic(from output: String) -> (topic: String?, text: String) {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let regex = try? NSRegularExpression(pattern: "^[【\\[]话题[】\\]]\\s*[:：]?\\s*([^\\n]*)\\n?") else {
            return (nil, trimmed)
        }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        guard let m = regex.firstMatch(in: trimmed, range: range),
              let whole = Range(m.range, in: trimmed),
              let titleRange = Range(m.range(at: 1), in: trimmed) else { return (nil, trimmed) }
        let title = trimmed[titleRange].trimmingCharacters(in: .whitespacesAndNewlines)
        let body = trimmed[whole.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return (title.isEmpty ? nil : title, body)
    }

    /// Highlight instruction for the wash prompt (plain-text markers only; never JSON/XML). nil => none.
    static func washHighlightInstruction(tier: ModelCapabilityTier, config: ChunkingConfig) -> String? {
        guard config.enableLiveHighlight else { return nil }
        switch tier {
        case .tiny:
            return nil   // decoupled: highlights are added by local rules after cleaning
        case .small, .auto:
            return "重点标注：请仅用 Markdown 加粗 **重点内容** 标出本段最关键的 1–3 处语句或数据，其余内容保持纯文本；不要标注更多，也不要使用其他标记。"
        case .strong:
            switch config.highlightColorScheme {
            case .yellow, .red:
                return "重点标注：请用 Markdown 加粗 **重点内容** 标出本段最关键的 1–3 处语句或数据，其余保持纯文本；克制标注，不要超过 3 处。"
            case .twoTier:
                return "重点标注（克制，全段合计不超过 3 处，其余保持纯文本）：用 ==关键数据/重要观点== 标出关键数据与重要观点；用 !!拍板结论/重磅金句/待办事项!! 标出拍板结论、重磅金句与待办。标记必须成对出现，不要使用其他标记。"
            }
        }
    }

    static func priorContextBlock(_ summary: String) -> String {
        let trimmed = HighlightMarkup.stripMarkers(summary).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return "【会议前情摘要（仅供理解背景与人名指代，切勿重复输出）】\n\(trimmed)"
    }

    static func buildWashRequest(chunkText: String, style: CleaningStyle, previousContext: String,
                                 priorContextSummary: String = "",
                                 config: ChunkingConfig, sessionGlossary: [String],
                                 tier: ModelCapabilityTier = .strong) -> DraftingRequest {
        let base = style == .conciseReadable ? config.cleaningSystemPromptConcise : config.cleaningSystemPromptFaithful
        var system = base
        let glossary = glossaryBlock(terms: mergedGlossary(global: config.glossaryTerms, session: sessionGlossary))
        if !glossary.isEmpty { system += "\n\n" + glossary }
        system += "\n\n" + outputFooter

        var user: [String] = []
        let prior = priorContextBlock(priorContextSummary)
        if !prior.isEmpty { user.append(prior) }
        let context = HighlightMarkup.stripMarkers(previousContext).trimmingCharacters(in: .whitespacesAndNewlines)
        if !context.isEmpty {
            user.append("【前文衔接】（前文末尾衔接参考，仅供理解指代与承接，请勿重复输出前文内容）\n\(context)")
        }
        user.append("【待洗稿的原始速记】\n\(chunkText)")
        user.append(washFooterHint)
        if let h = washHighlightInstruction(tier: tier, config: config) { user.append(h) }
        user.append(outputFooter)
        return DraftingRequest(systemPrompt: system, userPrompt: user.joined(separator: "\n\n"), conversationId: nil)
    }

    func washChunk(
        segments: [TranscriptSegment],
        style: CleaningStyle,
        previousContext: String,
        priorContextSummary: String = "",
        config: ChunkingConfig,
        sessionGlossary: [String],
        slot: DraftingSlotConfig,
        priority: PipelinePriority = .high,
        onPartial: @escaping @Sendable (String) -> Void
    ) async throws -> (topic: String?, text: String) {
        let chunkText = Self.formatTranscript(segments)
        guard !chunkText.isEmpty else { throw WritingPipelineError.noContent }
        let provider = resolver(slot)
        let tier = slot.effectiveTier
        let request = Self.buildWashRequest(chunkText: chunkText, style: style, previousContext: previousContext,
                                            priorContextSummary: priorContextSummary,
                                            config: config, sessionGlossary: sessionGlossary, tier: tier)
        let r = try await runCall(provider: provider, system: request.systemPrompt, user: request.userPrompt,
                                  conversationId: nil, priority: priority) { partial in
            let body = Self.parseTopic(from: partial).text
            if !body.isEmpty { onPartial(body) }
        }
        let parsed = Self.parseTopic(from: r.text)
        guard !parsed.text.isEmpty else { throw WritingPipelineError.emptyResponse }
        return (parsed.topic, Self.finalizeWashHighlights(parsed.text, tier: tier, config: config))
    }

    /// Post-processing of washed text: rule-based highlights for tiny models (decoupled) and as a fallback
    /// for small models that produced no highlight.
    static func finalizeWashHighlights(_ text: String, tier: ModelCapabilityTier, config: ChunkingConfig) -> String {
        guard config.enableLiveHighlight else { return text }
        switch tier {
        case .tiny:
            return HighlightMarkup.applyRuleBasedHighlights(in: text, colorScheme: config.highlightColorScheme, maxHighlights: 3)
        case .small, .auto:
            guard config.decoupleHighlightForSmallModels, !HighlightMarkup.hasHighlights(text) else { return text }
            return HighlightMarkup.applyRuleBasedHighlights(in: text, colorScheme: config.highlightColorScheme, maxHighlights: 3)
        case .strong:
            return text
        }
    }

    /// Groups final segments into ~400–600 character batches (never splitting a segment).
    static func batchSegmentsForWashing(_ segments: [TranscriptSegment], targetChars: Int = 500,
                                        maxChars: Int = 600) -> [[TranscriptSegment]] {
        let usable = segments
            .filter { $0.isFinal && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.startTime < $1.startTime }
        var batches: [[TranscriptSegment]] = []
        var current: [TranscriptSegment] = []
        var chars = 0
        for seg in usable {
            let len = seg.text.trimmingCharacters(in: .whitespacesAndNewlines).count
            if !current.isEmpty, chars + len > maxChars {
                batches.append(current); current = []; chars = 0
            }
            current.append(seg)
            chars += len
            if chars >= targetChars {
                batches.append(current); current = []; chars = 0
            }
        }
        if !current.isEmpty {
            // Avoid a wasteful tiny trailing call: fold it into the previous batch when it fits.
            let prevChars = batches.last?.reduce(0) { $0 + $1.text.count } ?? 0
            if chars < 150, !batches.isEmpty, prevChars + chars <= maxChars + 200 {
                batches[batches.count - 1] += current
            } else {
                batches.append(current)
            }
        }
        return batches
    }

    func washSegmentsInBatches(
        segments: [TranscriptSegment],
        style: CleaningStyle,
        config: ChunkingConfig,
        sessionGlossary: [String],
        slot: DraftingSlotConfig,
        previousContext: String = "",
        priorContextSummary: String = "",
        sourceTrackID: UUID? = nil,
        priority: PipelinePriority = .high,
        onProgress: @escaping @Sendable (String) -> Void,
        onBlock: @escaping @Sendable (CleanedBlock) -> Void,
        continueOnBatchError: Bool = true,
        onBatchWarning: (@Sendable (String) -> Void)? = nil
    ) async throws {
        let batches = Self.batchSegmentsForWashing(segments)
        guard !batches.isEmpty else { throw WritingPipelineError.noContent }
        let total = batches.count
        var tail = previousContext
        var consecutiveFailures = 0
        var failedBatches = 0
        var succeededBatches = 0
        var lastError: Error?

        for (idx, batch) in batches.enumerated() {
            try Task.checkCancellation()
            let batchIndex = idx + 1
            onProgress("正在洗稿 (\(batchIndex)/\(total))...")
            do {
                let washed = try await washChunk(segments: batch, style: style, previousContext: tail,
                                                 priorContextSummary: priorContextSummary,
                                                 config: config, sessionGlossary: sessionGlossary, slot: slot,
                                                 priority: priority, onPartial: { _ in })
                let block = CleanedBlock(startTime: batch.first?.startTime ?? 0,
                                         endTime: batch.last?.endTime ?? 0,
                                         topic: washed.topic, text: washed.text,
                                         sourceSegmentIDs: batch.map(\.id), style: style,
                                         sourceTrackID: sourceTrackID)
                onBlock(block)
                tail = Self.extractTailSentences(from: washed.text)
                succeededBatches += 1
                consecutiveFailures = 0
            } catch {
                if error is CancellationError || Task.isCancelled { throw error }
                guard continueOnBatchError else { throw error }
                consecutiveFailures += 1
                failedBatches += 1
                lastError = error
                onBatchWarning?("第 \(batchIndex)/\(total) 批整理失败已跳过，完成后可点击「整理剩余」补齐：\(error.localizedDescription)")
                if consecutiveFailures >= 3 || (total == 1 && succeededBatches == 0) {
                    throw error
                }
            }
        }
        if succeededBatches == 0, failedBatches > 0, let lastError {
            throw lastError
        }
    }

    // MARK: Layer 3 (live): meeting minutes merge (slot 1)

    static func formatCleanedBlock(_ b: CleanedBlock) -> String {
        let topic = (b.topic ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let head = "[\(TranscriptFormat.timestamp(b.startTime))]" + (topic.isEmpty ? "" : "【\(topic)】")
        return head + "\n" + HighlightMarkup.stripMarkers(b.text).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Cleaned blocks sorted by time, separated by blank lines, with `[mm:ss]` anchors and 【topic】 headings.
    static func formatCleanedBlocks(_ blocks: [CleanedBlock]) -> String {
        blocks
            .filter { !HighlightMarkup.stripMarkers($0.text).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.startTime < $1.startTime }
            .map(formatCleanedBlock)
            .joined(separator: "\n\n")
    }

    static func buildMinutesMergeRequest(newBlock: CleanedBlock, existingMinutes: String, config: ChunkingConfig,
                                         sessionGlossary: [String], reuseConversation: Bool,
                                         conversationId: String?,
                                         priorContextSummary: String = "") -> DraftingRequest {
        let glossary = glossaryBlock(terms: mergedGlossary(global: config.glossaryTerms, session: sessionGlossary))
        let existing = existingMinutes.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts: [String] = []
        if reuseConversation {
            parts.append("继续维护会议纪要。以下是新增的洗稿内容，请把它合并进你上一次输出的最新纪要。")
        }
        if !glossary.isEmpty { parts.append(glossary) }
        let prior = priorContextBlock(priorContextSummary)
        if !prior.isEmpty { parts.append(prior) }
        if !reuseConversation {
            parts.append("【现有纪要】\n" + (existing.isEmpty ? "（暂无，请据下面的新增内容创建首版纪要）" : existing))
        }
        parts.append("【新增内容】\n\(formatCleanedBlock(newBlock))")
        parts.append("""
        请把「新增内容」合并进会议纪要，并严格保持五个固定二级标题（## 议题进展、## 核心要点、## 已达成决议、## 待办 Action Items、## 未决问题）：
        1. 同一议题的内容归并到已有条目下，不要按时间顺序流水账堆砌；
        2. 若新增内容解决了此前的未决问题，把它移入「已达成决议」并从「未决问题」删除；
        3. 行动项一律写成「- [ ] 负责人 / 事项 / 期限（若提及）」，未提及的写「待定」；
        4. 绝不编造新增内容与现有纪要之外的信息；
        5. 输出合并后的【完整】最新纪要，而不是只输出修改部分。
        """)
        parts.append(outputFooter)
        return DraftingRequest(systemPrompt: meetingMinutesSystemPrompt + "\n\n" + outputFooter,
                               userPrompt: parts.joined(separator: "\n\n"),
                               conversationId: reuseConversation ? conversationId : nil)
    }

    func mergeMeetingMinutesIncrement(
        newBlock: CleanedBlock,
        existingMinutes: String,
        config: ChunkingConfig,
        sessionGlossary: [String],
        slot: DraftingSlotConfig,
        conversationId: String?,
        priorContextSummary: String = "",
        priority: PipelinePriority = .high,
        onPartial: @escaping @Sendable (String) -> Void
    ) async throws -> (minutes: String, conversationId: String?) {
        guard !HighlightMarkup.stripMarkers(newBlock.text).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw WritingPipelineError.noContent
        }
        let provider = resolver(slot)
        let reuse = provider.supportsNativeConversationMemory && !(conversationId ?? "").isEmpty

        // Small / tiny models: never ask for a whole-document rewrite. Get 1–3 bullets and stage them in Swift.
        if !slot.isStrongModel {
            let request = Self.buildStagingBulletsRequest(newBlock: newBlock, config: config,
                                                          sessionGlossary: sessionGlossary,
                                                          priorContextSummary: priorContextSummary)
            let r = try await runCall(provider: provider, system: request.systemPrompt, user: request.userPrompt,
                                      conversationId: nil, priority: priority, onPartial: nil)
            var bullets = Self.parseBullets(from: r.text)
            if bullets.isEmpty { bullets = Self.bulletsFromSentences(r.text) }
            guard !bullets.isEmpty else { throw WritingPipelineError.emptyResponse }
            let merged = Self.appendStagingBullets(to: existingMinutes, bullets: bullets)
            onPartial(merged)
            return (merged, conversationId)
        }

        let request = Self.buildMinutesMergeRequest(newBlock: newBlock, existingMinutes: existingMinutes,
                                                    config: config, sessionGlossary: sessionGlossary,
                                                    reuseConversation: reuse, conversationId: conversationId,
                                                    priorContextSummary: priorContextSummary)
        let r = try await runCall(provider: provider, system: request.systemPrompt, user: request.userPrompt,
                                  conversationId: request.conversationId, priority: priority, onPartial: onPartial)
        return (r.text, Self.returnedConversationId(provider: provider, result: r.conversationId, fallback: conversationId))
    }

    // MARK: Tiered minutes helpers

    static let stagingSectionTitle = "## 增量要点（待整理）"
    static let minutesSectionTitles = ["## 议题进展", "## 核心要点", "## 已达成决议", "## 待办 Action Items", "## 未决问题"]

    static func buildStagingBulletsRequest(newBlock: CleanedBlock, config: ChunkingConfig, sessionGlossary: [String],
                                           priorContextSummary: String = "") -> DraftingRequest {
        let glossary = glossaryBlock(terms: mergedGlossary(global: config.glossaryTerms, session: sessionGlossary))
        var parts: [String] = []
        if !glossary.isEmpty { parts.append(glossary) }
        let prior = priorContextBlock(priorContextSummary)
        if !prior.isEmpty { parts.append(prior) }
        parts.append("【新增内容】\n\(formatCleanedBlock(newBlock))")
        parts.append("请只从「新增内容」中提炼 1–3 条最重要的会议要点（事实、数据、结论、决议或待办），每条一行，以「- 」开头，每条不超过 60 字。不要重写会议纪要，不要输出标题，不要输出 JSON，不要解释，不要编造。")
        parts.append(outputFooter)
        let system = "你是会议要点提炼助手，只输出 1–3 条以「- 」开头的简明要点。\n\n" + outputFooter
        return DraftingRequest(systemPrompt: system, userPrompt: parts.joined(separator: "\n\n"),
                               conversationId: nil)
    }

    /// Robustly extracts up to `limit` bullets (lines starting with - • * · or `1.` / `1、` / `1)`), normalised to "- ".
    static func parseBullets(from text: String, limit: Int = 3) -> [String] {
        let cleaned = cleanOutput(text)
        var out: [String] = []
        let numbered = try? NSRegularExpression(pattern: "^\\d+\\s*[\\.、)）]\\s*")
        for line in AntigravityBridge.splitLines(cleaned) {
            var t = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { continue }
            var matched = false
            if t.hasPrefix("**") { continue }       // bold heading / emphasis line, not a bullet
            for prefix in ["- ", "-", "• ", "•", "* ", "·", "– ", "— "] where t.hasPrefix(prefix) {
                t = String(t.dropFirst(prefix.count)); matched = true; break
            }
            if !matched, let numbered {
                let r = NSRange(t.startIndex..., in: t)
                if let m = numbered.firstMatch(in: t, range: r), let range = Range(m.range, in: t) {
                    t = String(t[range.upperBound...]); matched = true
                }
            }
            guard matched else { continue }
            t = HighlightMarkup.stripMarkers(t).trimmingCharacters(in: .whitespacesAndNewlines)
            if t.hasPrefix("[ ]") { t = String(t.dropFirst(3)).trimmingCharacters(in: .whitespaces) }
            if !t.isEmpty { out.append("- " + t) }
            if out.count >= limit { break }
        }
        return out
    }

    /// Fallback when the model ignored the bullet format: the first sentences of the response.
    static func bulletsFromSentences(_ text: String, limit: Int = 3) -> [String] {
        let cleaned = HighlightMarkup.stripMarkers(cleanOutput(text))
        return HighlightMarkup.splitSentences(cleaned)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 2 }
            .prefix(limit)
            .map { "- " + $0 }
    }

    /// Deterministically appends bullets to the `## 增量要点（待整理）` section (created if missing; other sections untouched).
    static func appendStagingBullets(to existingMinutes: String, bullets: [String]) -> String {
        guard !bullets.isEmpty else { return existingMinutes }
        var base = existingMinutes.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty {
            base = minutesSectionTitles.joined(separator: "\n\n")
        }
        var lines = base.components(separatedBy: "\n")
        if let header = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == stagingSectionTitle }) {
            var end = lines.count
            for i in (header + 1)..<max(header + 1, lines.count) where lines[i].hasPrefix("## ") { end = i; break }
            var insertAt = end
            while insertAt > header + 1, lines[insertAt - 1].trimmingCharacters(in: .whitespaces).isEmpty { insertAt -= 1 }
            var seen = Set(lines[(header + 1)..<end].map { $0.trimmingCharacters(in: .whitespaces) })
            var fresh: [String] = []
            for b in bullets {
                let t = b.trimmingCharacters(in: .whitespaces)
                if !t.isEmpty, seen.insert(t).inserted { fresh.append(t) }
            }
            lines.insert(contentsOf: fresh, at: insertAt)
            return lines.joined(separator: "\n")
        }
        var seen = Set<String>()
        let unique = bullets.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !unique.isEmpty else { return existingMinutes }
        return lines.joined(separator: "\n") + "\n\n" + stagingSectionTitle + "\n" + unique.joined(separator: "\n")
    }

    /// Removes a leftover `## 增量要点（待整理）` section (consolidation must absorb it).
    static func removeStagingSection(from minutes: String) -> String {
        var lines = minutes.components(separatedBy: "\n")
        guard let header = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == stagingSectionTitle }) else {
            return minutes
        }
        var end = lines.count
        for i in (header + 1)..<max(header + 1, lines.count) where lines[i].hasPrefix("## ") { end = i; break }
        lines.removeSubrange(header..<end)
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Recent cleaned text (markers stripped), newest-first up to `maxChars`, returned in time order.
    static func recentCleanedText(_ blocks: [CleanedBlock], maxChars: Int = 6000) -> String {
        let sorted = blocks
            .filter { !HighlightMarkup.stripMarkers($0.text).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.startTime < $1.startTime }
        var picked: [String] = []
        var total = 0
        for b in sorted.reversed() {
            let f = formatCleanedBlock(b)
            if total + f.count > maxChars, !picked.isEmpty { break }
            picked.append(f.count > maxChars ? String(f.suffix(maxChars)) : f)
            total += f.count
        }
        return picked.reversed().joined(separator: "\n\n")
    }

    static func buildConsolidationRequest(existingMinutes: String, cleanedBlocks: [CleanedBlock], config: ChunkingConfig,
                                          sessionGlossary: [String]) -> DraftingRequest {
        let glossary = glossaryBlock(terms: mergedGlossary(global: config.glossaryTerms, session: sessionGlossary))
        let existing = existingMinutes.trimmingCharacters(in: .whitespacesAndNewlines)
        let recent = recentCleanedText(cleanedBlocks)
        var parts: [String] = []
        if !glossary.isEmpty { parts.append(glossary) }
        parts.append("【现有会议纪要】\n" + (existing.isEmpty ? "（暂无，请据下面的洗稿内容生成完整纪要）" : existing))
        if !recent.isEmpty {
            parts.append("【近期洗稿内容（仅供核对事实，已去除标记）】\n\(recent)")
        }
        parts.append("""
        请对上面的会议纪要做一次全局整理，并输出整理后的【完整】纪要：
        1. 全局重新归并、去重：同一议题的内容合并在一起，不要按时间顺序流水账式罗列；
        2. 把已被后续讨论解决的「未决问题」移入「已达成决议」，并从「未决问题」中删除；
        3. 把「## 增量要点（待整理）」小节中的每一条要点吸收进合适的章节，然后【删除】该小节（输出中不得再出现它）；
        4. 刷新「待办 Action Items」：合并重复项，统一为「- [ ] 负责人 / 事项 / 期限（若提及）」，未提及的写「待定」；
        5. 严格保持五个固定二级标题（## 议题进展、## 核心要点、## 已达成决议、## 待办 Action Items、## 未决问题），只输出完整的 Markdown 纪要；
        6. 绝不编造现有纪要与洗稿内容之外的信息。
        """)
        parts.append(outputFooter)
        return DraftingRequest(systemPrompt: meetingMinutesSystemPrompt + "\n\n" + outputFooter,
                               userPrompt: parts.joined(separator: "\n\n"), conversationId: nil)
    }

    /// Global regroup / dedupe of the minutes (the app runs this on slot 2). Absorbs the staging section.
    func consolidateMeetingMinutes(
        existingMinutes: String,
        cleanedBlocks: [CleanedBlock],
        config: ChunkingConfig,
        sessionGlossary: [String],
        slot: DraftingSlotConfig,
        conversationId: String?,
        onPartial: @escaping @Sendable (String) -> Void
    ) async throws -> (minutes: String, conversationId: String?) {
        let existing = existingMinutes.trimmingCharacters(in: .whitespacesAndNewlines)
        let recent = Self.recentCleanedText(cleanedBlocks)
        guard !existing.isEmpty || !recent.isEmpty else { throw WritingPipelineError.noContent }
        let provider = resolver(slot)
        let request = Self.buildConsolidationRequest(existingMinutes: existingMinutes, cleanedBlocks: cleanedBlocks,
                                                     config: config, sessionGlossary: sessionGlossary)
        let r = try await runCall(provider: provider, system: request.systemPrompt, user: request.userPrompt,
                                  conversationId: nil, priority: .high) { partial in onPartial(partial) }
        let minutes = Self.removeStagingSection(from: r.text)
        guard !minutes.isEmpty else { throw WritingPipelineError.emptyResponse }
        return (minutes, Self.returnedConversationId(provider: provider, result: r.conversationId, fallback: conversationId))
    }

    // MARK: Backfill track summary (low priority, slot 1)

    static func buildBackfillSummaryRequest(blocks: [CleanedBlock], trackName: String, existingSummary: String,
                                            config: ChunkingConfig, sessionGlossary: [String]) -> DraftingRequest {
        let glossary = glossaryBlock(terms: mergedGlossary(global: config.glossaryTerms, session: sessionGlossary))
        let existing = HighlightMarkup.stripMarkers(existingSummary).trimmingCharacters(in: .whitespacesAndNewlines)
        let fullText = formatCleanedBlocks(blocks)
        let content: String
        if fullText.count <= 8000 {
            content = fullText
        } else {
            let head = String(fullText.prefix(3500))
            let tail = String(fullText.suffix(4200))
            content = head + "\n\n…（中间部分已省略）…\n\n" + tail
        }
        let label = trackName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trackHeader = label.isEmpty ? "【较早录音内容】" : "【较早录音内容：\(label)】"
        var parts: [String] = []
        if !glossary.isEmpty { parts.append(glossary) }
        if !existing.isEmpty {
            parts.append("【已有前情摘要】\n\(existing)")
        }
        parts.append("\(trackHeader)\n\(content)")
        if existing.isEmpty {
            parts.append("请将上述较早录音提炼为 3–5 条精炼要点（涵盖主要议题、关键人物/机构、核心数据与已达成结论），每条以「- 」开头，整体严格控制在 400 字以内。仅供后续实时转写理解背景与人名指代，不要编造，不要输出 JSON。")
        } else {
            parts.append("请将上述较早录音的核心要点与「已有前情摘要」平滑合并，去重并保留主要议题、关键人物/机构、核心数据与已达成结论，整理为 3–5 条精炼要点，每条以「- 」开头，整体严格控制在 400 字以内。不要编造，不要输出 JSON。")
        }
        parts.append(outputFooter)
        let system = "你是一名高效的会议速记摘要助手，只输出 3–5 条以「- 」开头的精炼前情摘要（总字数不超过 400 字，纯文本条目，不要输出 JSON 或额外解释）。\n\n" + outputFooter
        return DraftingRequest(systemPrompt: system, userPrompt: parts.joined(separator: "\n\n"), conversationId: nil)
    }

    static func clampSummary(_ text: String, maxChars: Int = 400) -> String {
        let cleaned = HighlightMarkup.stripMarkers(cleanOutput(text)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count > maxChars, maxChars > 1 else { return cleaned }
        let lines = cleaned.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var kept: [String] = []
        var total = 0
        for line in lines {
            let add = line.count + (kept.isEmpty ? 0 : 1)
            if total + add > maxChars { break }
            kept.append(line)
            total += add
        }
        if !kept.isEmpty { return kept.joined(separator: "\n") }
        return String(cleaned.prefix(maxChars - 1)) + "…"
    }

    /// Distills 3–5 concise bullets from a backfilled track and merges smoothly with `existingSummary` (≤400 chars, `.low` priority).
    func summarizeBackfillTrack(
        blocks: [CleanedBlock],
        trackName: String,
        existingSummary: String,
        config: ChunkingConfig,
        sessionGlossary: [String],
        slot: DraftingSlotConfig
    ) async throws -> String {
        guard !Self.formatCleanedBlocks(blocks).isEmpty else { throw WritingPipelineError.noContent }
        let provider = resolver(slot)
        let request = Self.buildBackfillSummaryRequest(blocks: blocks, trackName: trackName,
                                                       existingSummary: existingSummary,
                                                       config: config, sessionGlossary: sessionGlossary)
        let r = try await runCall(provider: provider, system: request.systemPrompt, user: request.userPrompt,
                                  conversationId: nil, priority: .low, onPartial: nil)
        let summary = Self.clampSummary(r.text, maxChars: 400)
        guard !summary.isEmpty else { throw WritingPipelineError.emptyResponse }
        return summary
    }

    // MARK: Layer-3 highlight linkage

    /// Builds a prioritized, deduplicated list of highlighted spans (red critical items first, then yellow)
    /// to guide Layer-3 full-draft generation.
    static func highlightsPriorityBlock(from cleanedBlocks: [CleanedBlock], config: ChunkingConfig) -> String {
        let boldLevel: HighlightLevel = (config.highlightColorScheme == .red) ? .red : .yellow
        let sorted = cleanedBlocks.sorted { $0.startTime < $1.startTime }
        var reds: [String] = []
        var yellows: [String] = []
        var seenRed = Set<String>()
        var seenYellow = Set<String>()
        for block in sorted {
            for span in HighlightMarkup.extractHighlights(block.text, boldLevel: boldLevel) {
                let t = span.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !t.isEmpty else { continue }
                switch span.level {
                case .red:
                    if seenRed.insert(t).inserted { reds.append(t) }
                case .yellow:
                    if seenYellow.insert(t).inserted { yellows.append(t) }
                }
            }
        }
        yellows.removeAll { seenRed.contains($0) }
        guard !reds.isEmpty || !yellows.isEmpty else { return "" }
        var lines: [String] = ["【已标注重点语句（生成成稿时请优先保留这些核心事实、结论与原话金句）】"]
        if !reds.isEmpty {
            lines.append("（高优先级：拍板结论 / 重磅金句 / 待办）")
            lines.append(contentsOf: reds.map { "- \($0)" })
        }
        if !yellows.isEmpty {
            if !reds.isEmpty { lines.append("（重点数据 / 核心观点）") }
            lines.append(contentsOf: yellows.map { "- \($0)" })
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Full generation (slot 1 = map, slot 2 = reduce / one-shot / polish)

    /// Backwards-compatible overload: raw segments only.
    func generateFull(segments: [TranscriptSegment], template: WritingTemplate, config: ChunkingConfig,
                      chunkSummarySlot: DraftingSlotConfig, finalDraftSlot: DraftingSlotConfig,
                      conversationId: String?, isFinalPolish: Bool, currentDraft: String,
                      onProgress: @escaping @Sendable (String) -> Void,
                      onPartial: @escaping @Sendable (String) -> Void) async throws -> (draft: String, conversationId: String?) {
        try await generateFull(segments: segments, cleanedBlocks: [], sessionGlossary: [], template: template,
                               config: config, chunkSummarySlot: chunkSummarySlot, finalDraftSlot: finalDraftSlot,
                               conversationId: conversationId, isFinalPolish: isFinalPolish, currentDraft: currentDraft,
                               onProgress: onProgress, onPartial: onPartial)
    }

    func generateFull(segments: [TranscriptSegment], cleanedBlocks: [CleanedBlock], sessionGlossary: [String],
                      template: WritingTemplate, config: ChunkingConfig,
                      chunkSummarySlot: DraftingSlotConfig, finalDraftSlot: DraftingSlotConfig,
                      conversationId: String?, isFinalPolish: Bool, currentDraft: String,
                      onProgress: @escaping @Sendable (String) -> Void,
                      onPartial: @escaping @Sendable (String) -> Void) async throws -> (draft: String, conversationId: String?) {
        let cleanedText = Self.formatCleanedBlocks(cleanedBlocks)
        let usingCleaned = !cleanedText.isEmpty
        let transcript = usingCleaned ? cleanedText : Self.formatTranscript(segments, includeChannelTags: true)
        guard !transcript.isEmpty else { throw WritingPipelineError.noContent }
        let noun = usingCleaned ? "洗稿内容" : "速记"
        let fullLabel = usingCleaned ? "【完整洗稿内容】（已去除口水词，带 [mm:ss] 时间锚点与【话题】标题）" : "【完整速记】"
        let checkLabel = usingCleaned ? "【完整洗稿内容（供核对）】" : "【完整速记（供核对）】"

        let draft = currentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasConversation = !(conversationId ?? "").isEmpty
        let glossary = Self.glossaryBlock(terms: Self.mergedGlossary(global: config.glossaryTerms, session: sessionGlossary))
        let highlightsBlock = Self.highlightsPriorityBlock(from: cleanedBlocks, config: config)
        let isLong = transcript.count > config.longTextSegmentChars
        let finalProvider = resolver(finalDraftSlot)
        let finalStateful = finalProvider.supportsNativeConversationMemory
        // The live conversation belongs to slot 1; slot 2 may only continue it when it is the same slot.
        let reuseFinal = finalStateful && hasConversation && finalDraftSlot == chunkSummarySlot
        let canPolishExistingDraft = isFinalPolish && (!draft.isEmpty || reuseFinal)
        let finalSystem = Self.systemPrompt(for: template)

        // ---- One-shot / final polish on slot 2 ----
        if !isLong || canPolishExistingDraft {
            onProgress(isFinalPolish ? "正在终稿审校..." : "正在生成稿件...")
            var parts: [String] = []
            if reuseFinal { parts.append("【写作要求】\n\(template.systemPrompt)") }
            if !glossary.isEmpty { parts.append(glossary) }
            if canPolishExistingDraft {
                parts.append(reuseFinal ? "（以你此前在本对话中维护的最新稿件为准。）" : "【当前稿件】\n\(draft)")
                if !isLong { parts.append("\(checkLabel)\n\(transcript)") }
                if !highlightsBlock.isEmpty { parts.append(highlightsBlock) }
                parts.append(template.finalPassPrompt)
            } else {
                parts.append("\(fullLabel)\n\(transcript)")
                if !highlightsBlock.isEmpty { parts.append(highlightsBlock) }
                parts.append("请忽略此前的任何稿件，仅依据以上完整\(noun)，按上述要求直接撰写完整成稿（不是增量修改）。不要编造\(noun)中不存在的信息。")
            }
            parts.append(Self.outputFooter)
            let r = try await runCall(provider: finalProvider, system: finalSystem,
                                      user: parts.joined(separator: "\n\n"),
                                      conversationId: reuseFinal ? conversationId : nil, onPartial: onPartial)
            return (r.text, Self.returnedConversationId(provider: finalProvider, result: r.conversationId,
                                                        fallback: conversationId))
        }

        // ---- Long text, polish mode: piecewise polishing on slot 2 ----
        if template.mode == .polishTranscript {
            let pieces = Self.splitLongTranscript(transcript, maxChars: config.longTextSegmentChars, overlapChars: 0)
            let n = pieces.count
            var convo: String? = reuseFinal ? conversationId : nil
            var polished: [String] = []
            for (idx, piece) in pieces.enumerated() {
                onProgress("正在润色 (\(idx + 1)/\(n))...")
                var parts: [String] = []
                if idx == 0 || !finalStateful {
                    parts.append("这是一份较长的\(noun)，将按时间顺序分 \(n) 段发送，请逐段润色。各段润色结果会被直接拼接成完整文字稿，因此每次只输出当前段落润色后的正文。")
                }
                if !glossary.isEmpty { parts.append(glossary) }
                if !highlightsBlock.isEmpty, (idx == 0 || !finalStateful) { parts.append(highlightsBlock) }
                if !finalStateful, let previous = polished.last {
                    parts.append("【前文结尾（仅供衔接参考，不要重复输出）】\n…\(String(previous.suffix(300)))")
                }
                parts.append("【第 \(idx + 1)/\(n) 段\(noun)】\n\(piece)")
                var tail = "请只润色本段，输出本段润色后的正文；不要总结，不要重复前面各段的内容，不要增删事实。"
                tail += idx == 0 ? "可以为整篇文字稿添加一个总标题。" : "不要再添加总标题，直接承接上一段继续。"
                parts.append(tail)
                parts.append(Self.outputFooter)
                let prefix = polished.joined(separator: "\n\n")
                let base: @Sendable (String) -> Void = onPartial
                let r = try await runCall(provider: finalProvider, system: finalSystem,
                                          user: parts.joined(separator: "\n\n"),
                                          conversationId: finalStateful ? convo : nil) { partial in
                    base(prefix.isEmpty ? partial : prefix + "\n\n" + partial)
                }
                if finalStateful { convo = r.conversationId ?? convo }
                polished.append(r.text)
            }
            return (polished.joined(separator: "\n\n"),
                    Self.returnedConversationId(provider: finalProvider, result: convo, fallback: conversationId))
        }

        // ---- Long text: MAP on slot 1, REDUCE on slot 2 ----
        let mapProvider = resolver(chunkSummarySlot)
        let mapStateful = mapProvider.supportsNativeConversationMemory
        let pieces = Self.splitLongTranscript(transcript, maxChars: config.longTextSegmentChars,
                                              overlapChars: config.longTextOverlapChars)
        let n = pieces.count
        var mapConvo: String?          // fresh chain: do not pollute the live drafting conversation
        var notes: [String] = []
        for (idx, piece) in pieces.enumerated() {
            onProgress("正在分段提炼要点 (\(idx + 1)/\(n))...")
            var parts: [String] = []
            if idx == 0 || !mapStateful {
                parts.append("这是一份较长的现场\(noun)，将按时间顺序分 \(n) 段发送。请逐段提炼要点；全部发送完毕后，我会要求你综合所有要点撰写成稿。本阶段不要成稿。")
            }
            if !glossary.isEmpty && (idx == 0 || !mapStateful) { parts.append(glossary) }
            parts.append("【第 \(idx + 1)/\(n) 段\(noun)】\n\(piece)")
            parts.append("请对本段做忠实的要点提炼：用条目列出事实、数据、人名/职务/机构、时间地点，以及值得引用的关键原话（保留原话并标注时间戳）。不得遗漏任何数字和专有名词，不得编造。相邻段落之间有少量重叠的上下文，重复出现的内容无需重复提炼。")
            parts.append(Self.outputFooter)
            let r = try await runCall(provider: mapProvider, system: Self.mapSystemPrompt,
                                      user: parts.joined(separator: "\n\n"),
                                      conversationId: mapStateful ? mapConvo : nil, onPartial: nil)
            if mapStateful { mapConvo = r.conversationId ?? mapConvo }
            notes.append(r.text)
        }

        onProgress("正在整合成稿...")
        let sameChain = mapStateful && finalStateful && chunkSummarySlot == finalDraftSlot && mapConvo != nil
        var reduce: [String] = []
        if sameChain {
            reduce.append("【写作要求】\n\(template.systemPrompt)")
        }
        if !glossary.isEmpty { reduce.append(glossary) }
        if sameChain {
            reduce.append("全部 \(n) 段\(noun)已发送完毕。请综合你在各段提炼的全部要点（不要只依据最后几段），按上述写作要求撰写完整的成稿。")
        } else {
            let joined = notes.enumerated().map { "### 第 \($0.offset + 1)/\(n) 段要点\n\($0.element)" }
                .joined(separator: "\n\n")
            reduce.append("【分段要点笔记】（按时间顺序，共 \(n) 段，由完整\(noun)逐段提炼而来）\n\(joined)")
            reduce.append("以上是一份较长现场\(noun)的全部分段要点。请综合全部要点（不要只依据最后几段），按上述要求撰写完整的成稿。")
        }
        if !highlightsBlock.isEmpty { reduce.append(highlightsBlock) }
        if isFinalPolish { reduce.append(template.finalPassPrompt) }
        reduce.append("不要编造要点之外的信息。")
        reduce.append(Self.outputFooter)
        let r = try await runCall(provider: finalProvider, system: finalSystem,
                                  user: reduce.joined(separator: "\n\n"),
                                  conversationId: sameChain ? mapConvo : nil, onPartial: onPartial)
        return (r.text, Self.returnedConversationId(provider: finalProvider, result: r.conversationId,
                                                    fallback: conversationId))
    }
}
