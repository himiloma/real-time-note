import Foundation

/// A highlighted span extracted from marked-up text.
struct HighlightSpan: Equatable, Sendable {
    var text: String
    var level: HighlightLevel
}

/// A piece of parsed marked-up text (level == nil => plain text).
struct ParsedHighlightPiece: Equatable, Sendable {
    var text: String
    var level: HighlightLevel?
}

/// One structured section inside a CleanedBlock after parsing `block.topic` and any inline `【话题】...` lines.
struct CleanedTopicSection: Equatable, Sendable {
    var heading: String?
    var body: String
}

/// Pure helpers for inline highlight markup. Three tolerant marker families:
///  - `**text**`  -> `boldLevel` (fault-tolerant default for single-colour / small models; Markdown bold)
///  - `==text==`  -> yellow
///  - `!!text!!`  -> red
/// An unclosed marker never fails: its text is kept as plain text.
enum HighlightMarkup {
    private static let boldMarker = "**"
    private static let yellowMarker = "=="
    private static let redMarker = "!!"

    // MARK: Parse / strip / extract

    static func parse(_ markedText: String, boldLevel: HighlightLevel = .yellow) -> [ParsedHighlightPiece] {
        var pieces: [ParsedHighlightPiece] = []
        var plain = ""
        let chars = Array(markedText)
        var i = 0
        func flushPlain() {
            if !plain.isEmpty { pieces.append(ParsedHighlightPiece(text: plain, level: nil)); plain = "" }
        }
        while i < chars.count {
            if let (marker, level) = markerAt(chars, i, boldLevel: boldLevel) {
                let contentStart = i + 2
                if let close = findClosing(chars, from: contentStart, marker: marker) {
                    let inner = String(chars[contentStart..<close])
                    if !inner.isEmpty {
                        flushPlain()
                        pieces.append(ParsedHighlightPiece(text: inner, level: level))
                    }
                    i = close + 2
                    continue
                } else {
                    i += 2   // unclosed: drop the marker characters, keep the rest as plain text
                    continue
                }
            }
            plain.append(chars[i])
            i += 1
        }
        flushPlain()
        return pieces
    }

    static func stripMarkers(_ markedText: String) -> String {
        parse(markedText).map(\.text).joined()
    }

    static func extractHighlights(_ markedText: String, boldLevel: HighlightLevel = .yellow) -> [HighlightSpan] {
        parse(markedText, boldLevel: boldLevel).compactMap { piece in
            guard let level = piece.level else { return nil }
            let t = piece.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : HighlightSpan(text: t, level: level)
        }
    }

    static func hasHighlights(_ markedText: String) -> Bool {
        parse(markedText).contains { $0.level != nil }
    }

    // MARK: Sentences & manual toggling

    private static let sentenceTerminators: Set<Character> = ["\u{3002}", "\u{FF01}", "\u{FF1F}", "!", "?", ".", "\n", "\u{FF1B}", ";"]
    private static let closingMarks: Set<Character> = ["\u{201D}", "\u{300D}", "\u{FF09}", ")", "\"", "'"]

    private typealias LChar = (ch: Character, level: HighlightLevel?)

    private static func levelChars(_ markedText: String, boldLevel: HighlightLevel) -> [LChar] {
        var out: [LChar] = []
        for piece in parse(markedText, boldLevel: boldLevel) {
            for ch in piece.text { out.append((ch, piece.level)) }
        }
        return out
    }

    private static func sentenceRanges(_ chars: [LChar]) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var start = 0
        var i = 0
        func hasContent(_ r: Range<Int>) -> Bool { chars[r].contains { !$0.ch.isWhitespace && !$0.ch.isNewline } }
        while i < chars.count {
            if sentenceTerminators.contains(chars[i].ch) {
                var j = i + 1
                while j < chars.count, closingMarks.contains(chars[j].ch) { j += 1 }
                if hasContent(start..<j) { ranges.append(start..<j) }
                start = j
                i = j
                continue
            }
            i += 1
        }
        if start < chars.count, hasContent(start..<chars.count) { ranges.append(start..<chars.count) }
        return ranges
    }

    /// Splits text into sentences (marker-free, trailing punctuation kept). The index space is shared with
    /// `toggleSentenceHighlight`, `sentenceLevels` and `applyRuleBasedHighlights`.
    static func splitSentences(_ markedText: String) -> [String] {
        let chars = levelChars(markedText, boldLevel: .yellow)
        return sentenceRanges(chars).map { String(chars[$0].map(\.ch)) }
    }

    /// Highlight level of each sentence (non-nil when every non-space, non-punctuation character carries the same level).
    static func sentenceLevels(_ markedText: String, boldLevel: HighlightLevel = .yellow) -> [HighlightLevel?] {
        let chars = levelChars(markedText, boldLevel: boldLevel)
        return sentenceRanges(chars).map { r in
            let body = chars[r].filter { !$0.ch.isWhitespace && !$0.ch.isNewline && !$0.ch.isPunctuation }
            guard let first = body.first?.level else { return nil }
            return body.allSatisfy { $0.level == first } ? first : nil
        }
    }

    /// Sets / replaces / removes the highlight of one sentence (level == nil removes it); other highlights are preserved.
    /// `preferBold`: render runs whose level == boldLevel as `**…**` (single-colour mode) instead of `==`/`!!`.
    static func toggleSentenceHighlight(in markedText: String, sentenceIndex: Int, level: HighlightLevel?,
                                        boldLevel: HighlightLevel = .yellow, preferBold: Bool = false) -> String {
        var chars = levelChars(markedText, boldLevel: boldLevel)
        let ranges = sentenceRanges(chars)
        guard ranges.indices.contains(sentenceIndex) else { return markedText }
        let r = ranges[sentenceIndex]
        var lo = r.lowerBound, hi = r.upperBound
        while lo < hi, chars[lo].ch.isWhitespace || chars[lo].ch.isNewline { lo += 1 }
        while hi > lo, chars[hi - 1].ch.isWhitespace || chars[hi - 1].ch.isNewline { hi -= 1 }
        for k in r { chars[k].level = nil }
        if let level = level { for k in lo..<hi { chars[k].level = level } }
        return render(chars, boldFor: preferBold ? boldLevel : nil)
    }

    private static func render(_ chars: [LChar], boldFor: HighlightLevel?) -> String {
        var out = ""
        var i = 0
        while i < chars.count {
            let lvl = chars[i].level
            var j = i
            var run = ""
            while j < chars.count, chars[j].level == lvl { run.append(chars[j].ch); j += 1 }
            if let lvl = lvl {
                let m: String = (lvl == boldFor) ? boldMarker : (lvl == .yellow ? yellowMarker : redMarker)
                out += m + run + m
            } else {
                out += run
            }
            i = j
        }
        return out
    }

    // MARK: Rule-based fallback (no model call)

    private static let criticalKeywords: [String] = [
        "决定", "确定", "拍板", "通过", "批准", "达成一致", "达成共识", "结论", "最终方案", "负责", "跟进", "落实",
        "截止", "deadline", "务必", "必须", "下周前", "本周前", "明天前", "月底前", "今天内", "尽快", "待办", "行动项"
    ]

    private static let dataPatterns: [NSRegularExpression] = {
        let patterns = [
            #"\d+(\.\d+)?\s*(%|％|万|亿|千|百|元|美元|倍|个百分点|天|周|月|季度|小时|分钟|人|家|台|套)"#,
            #"Q[1-4]"#,
            #"20\d{2}\s*年"#,
            #"\d{1,2}\s*月\s*\d{1,2}\s*[日号]"#,
            #"[一二三四五六七八九十百千万亿两]+\s*(万|亿|元|个百分点|倍|个月|周)"#
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    private static func dataScore(_ s: String) -> Int {
        let ns = s as NSString
        var score = 0
        for re in dataPatterns {
            score += re.numberOfMatches(in: s, range: NSRange(location: 0, length: ns.length))
        }
        return score
    }

    private static func criticalScore(_ s: String) -> Int {
        let lower = s.lowercased()
        return criticalKeywords.reduce(0) { $0 + (lower.contains($1) ? 1 : 0) }
    }

    /// Local, deterministic highlighting for tiny models or when a model emitted no highlight.
    /// Skips text that already has highlights. Single-colour schemes wrap with `**…**`; two-tier uses `!!` (critical) / `==` (data).
    static func applyRuleBasedHighlights(in text: String, colorScheme: HighlightColorScheme, maxHighlights: Int = 3) -> String {
        guard maxHighlights > 0, !hasHighlights(text) else { return text }
        var chars = levelChars(text, boldLevel: .yellow)
        let ranges = sentenceRanges(chars)

        struct Candidate { var index: Int; var critical: Int; var data: Int; var score: Int }
        var candidates: [Candidate] = []
        for (idx, r) in ranges.enumerated() {
            let s = String(chars[r].map(\.ch))
            let body = s.filter { !$0.isWhitespace && !$0.isPunctuation }
            guard body.count >= 6 else { continue }
            let c = criticalScore(s), d = dataScore(s)
            guard c > 0 || d > 0 else { continue }
            candidates.append(Candidate(index: idx, critical: c, data: d, score: c * 3 + d * 2))
        }
        let top = candidates.sorted { ($0.score, -$0.index) > ($1.score, -$1.index) }.prefix(maxHighlights)
        guard !top.isEmpty else { return text }

        let boldLevel: HighlightLevel = (colorScheme == .red) ? .red : .yellow
        for cand in top {
            let level: HighlightLevel
            switch colorScheme {
            case .yellow: level = .yellow
            case .red: level = .red
            case .twoTier: level = cand.critical > 0 ? .red : .yellow
            }
            var lo = ranges[cand.index].lowerBound, hi = ranges[cand.index].upperBound
            while lo < hi, chars[lo].ch.isWhitespace || chars[lo].ch.isNewline { lo += 1 }
            while hi > lo, chars[hi - 1].ch.isWhitespace || chars[hi - 1].ch.isNewline { hi -= 1 }
            for k in lo..<hi { chars[k].level = level }
        }
        return render(chars, boldFor: colorScheme == .twoTier ? nil : boldLevel)
    }

    // MARK: Back-mapping onto raw segments

    /// Best-effort: match each highlighted span to the most similar candidate raw segment (character-bigram overlap).
    /// Red wins over yellow when a segment is matched by both.
    static func backMapHighlights(spans: [HighlightSpan], rawSegments: [TranscriptSegment], candidateIDs: [UUID],
                                  threshold: Double = 0.22) -> [UUID: HighlightLevel] {
        let idSet = Set(candidateIDs)
        let candidates = rawSegments.filter { idSet.contains($0.id) }
        guard !candidates.isEmpty, !spans.isEmpty else { return [:] }
        let candidateBigrams: [(UUID, Set<String>)] = candidates.map { ($0.id, bigrams($0.text)) }
        var result: [UUID: HighlightLevel] = [:]
        for span in spans {
            let sb = bigrams(span.text)
            guard !sb.isEmpty else { continue }
            var best: (UUID, Double)? = nil
            for (id, cb) in candidateBigrams {
                guard !cb.isEmpty else { continue }
                let score = similarity(sb, cb)
                if best == nil || score > best!.1 { best = (id, score) }
            }
            if let (id, score) = best, score >= threshold {
                if let existing = result[id] {
                    if existing == .yellow && span.level == .red { result[id] = .red }
                } else {
                    result[id] = span.level
                }
            }
        }
        return result
    }

    // MARK: Inline topic-section parsing

    /// Splits a cleaned block (its optional leading `initialTopic` plus any inline `【话题】...` lines inside `text`)
    /// into structured sections so neither UI nor Markdown exports ever leak raw `【话题】` tags.
    static func splitTopicSections(initialTopic: String?, text: String) -> [CleanedTopicSection] {
        var sections: [CleanedTopicSection] = []
        var currentHeading: String? = {
            let t = (initialTopic ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }()
        var currentLines: [String] = []

        func flush() {
            let body = currentLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty || currentHeading != nil {
                sections.append(CleanedTopicSection(heading: currentHeading, body: body))
            }
            currentHeading = nil
            currentLines = []
        }

        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if let extracted = extractTopicHeading(fromLine: trimmed) {
                let hasBody = currentLines.contains { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                if hasBody || currentHeading != nil {
                    flush()
                }
                currentHeading = extracted
            } else {
                currentLines.append(rawLine)
            }
        }
        flush()
        // Drop empty-body orphan headings only if nothing was parsed; otherwise keep meaningful sections
        let nonEmpty = sections.filter { !$0.body.isEmpty || $0.heading != nil }
        return nonEmpty
    }

    private static func extractTopicHeading(fromLine trimmed: String) -> String? {
        let prefixes = ["【话题】", "[话题]", "话题：", "话题:"]
        for prefix in prefixes where trimmed.hasPrefix(prefix) {
            var rest = String(trimmed.dropFirst(prefix.count))
                .trimmingCharacters(in: CharacterSet(charactersIn: " ：:-\t"))
            rest = stripMarkers(rest).trimmingCharacters(in: .whitespacesAndNewlines)
            if !rest.isEmpty && rest.count <= 60 {
                return rest
            }
        }
        return nil
    }

    // MARK: Internals

    private static func markerAt(_ chars: [Character], _ i: Int, boldLevel: HighlightLevel) -> (String, HighlightLevel)? {
        guard i + 1 < chars.count else { return nil }
        let a = chars[i], b = chars[i + 1]
        guard a == b else { return nil }
        switch a {
        case "*": return (boldMarker, boldLevel)
        case "=": return (yellowMarker, .yellow)
        case "!": return (redMarker, .red)
        default: return nil
        }
    }

    private static func findClosing(_ chars: [Character], from start: Int, marker: String) -> Int? {
        let m = Array(marker)
        var j = start
        while j + 1 < chars.count {
            if chars[j] == m[0], chars[j + 1] == m[1] { return j }
            j += 1
        }
        return nil
    }

    private static func normalized(_ s: String) -> [Character] {
        s.filter { !$0.isWhitespace && !$0.isNewline && !$0.isPunctuation && !$0.isSymbol }.map { $0 }
    }

    private static func bigrams(_ s: String) -> Set<String> {
        let chars = normalized(stripMarkers(s))
        guard chars.count >= 2 else { return chars.isEmpty ? [] : [String(chars)] }
        var set = Set<String>()
        for i in 0..<(chars.count - 1) { set.insert(String(chars[i...i + 1])) }
        return set
    }

    private static func similarity(_ a: Set<String>, _ b: Set<String>) -> Double {
        let inter = a.intersection(b).count
        let dice = Double(2 * inter) / Double(a.count + b.count)
        let containment = Double(inter) / Double(min(a.count, b.count))
        return max(dice, containment * 0.6)
    }
}
