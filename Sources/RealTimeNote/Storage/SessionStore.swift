import Foundation

/// Persists `NoteSession`s as `<uuid>.json` files.
final class SessionStore: @unchecked Sendable {
    let directory: URL
    private let lock = NSLock()

    init(directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            self.directory = base.appendingPathComponent("RealTimeNote/sessions", isDirectory: true)
        }
    }

    // MARK: Coding

    private static let fractionalStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let plainStyle = Date.ISO8601FormatStyle()

    private static func makeEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(date.formatted(SessionStore.fractionalStyle))
        }
        return e
    }

    private static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            let s = try c.decode(String.self)
            if let date = try? SessionStore.fractionalStyle.parse(s) { return date }
            if let date = try? SessionStore.plainStyle.parse(s) { return date }
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Invalid ISO8601 date: \(s)")
        }
        return d
    }

    private func fileURL(for id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).json", isDirectory: false)
    }

    // MARK: API

    func listSessions() -> [NoteSession] {
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                      options: [.skipsHiddenFiles]) else { return [] }
        let decoder = Self.makeDecoder()
        var sessions: [NoteSession] = []
        for url in files where url.pathExtension.lowercased() == "json" {
            guard let data = try? Data(contentsOf: url),
                  let s = try? decoder.decode(NoteSession.self, from: data) else { continue }
            sessions.append(s)
        }
        sessions.sort { $0.updatedAt > $1.updatedAt }
        return sessions
    }

    func save(_ s: NoteSession) throws {
        lock.lock(); defer { lock.unlock() }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try Self.makeEncoder().encode(s)
        try data.write(to: fileURL(for: s.id), options: .atomic)
    }

    func load(id: UUID) -> NoteSession? {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: fileURL(for: id)) else { return nil }
        return try? Self.makeDecoder().decode(NoteSession.self, from: data)
    }

    func delete(id: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        let url = fileURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    // MARK: Export

    static func exportMarkdown(session: NoteSession, includeTranscript: Bool, includeReadable: Bool = false) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"

        let title = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        var out = "# \(title.isEmpty ? "未命名笔记" : title)\n\n"
        out += "- 日期：\(formatter.string(from: session.createdAt))\n"
        let source = session.sourceDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        out += "- 来源：\(source.isEmpty ? "未知" : source)\n"
        out += "- 识别引擎：\(session.engineKind.displayName)\n"
        out += "- 写作模式：\(session.writingMode.displayName)\n"
        out += "\n---\n\n"

        // Layer 3: the active mode's output, falling back to the mirrored draft.
        let modeOutput = (session.outputsByMode[session.writingMode.rawValue] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let draft = modeOutput.isEmpty
            ? session.draftMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
            : modeOutput
        out += draft.isEmpty ? "_（尚未生成稿件）_\n" : draft + "\n"

        // Layer 2: washed, readable content.
        if includeReadable {
            let blocks = session.cleanedBlocks
                .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .sorted { $0.startTime < $1.startTime }
            if !blocks.isEmpty {
                out += "\n## 可读内容\n\n"
                for b in blocks {
                    let sections = HighlightMarkup.splitTopicSections(initialTopic: b.topic, text: b.text)
                    for (idx, section) in sections.enumerated() {
                        let heading = (section.heading ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        let body = Self.exportReadableText(section.body)
                        if idx == 0 {
                            out += "### [\(TranscriptFormat.timestamp(b.startTime))]" + (heading.isEmpty ? "" : " \(heading)") + "\n\n"
                        } else if !heading.isEmpty {
                            out += "### \(heading)\n\n"
                        }
                        if !body.isEmpty {
                            out += body + "\n\n"
                        }
                    }
                }
            }
        }

        if includeTranscript {
            let finals = session.segments
                .filter { $0.isFinal && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .sorted { $0.startTime < $1.startTime }
            if !finals.isEmpty {
                out += "\n<details>\n<summary>原始速记</summary>\n\n"
                for seg in finals {
                    let text = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    out += "[\(TranscriptFormat.timestamp(seg.startTime))] \(seg.channel.displayTag) \(text)\n\n"
                }
                out += "</details>\n"
            }
        }
        return out
    }

    /// Exports ONLY the Layer-2 cleaned blocks as a clean standalone Markdown document
    /// (no Layer-3 draft, no raw transcript, and no leaked `【话题】` tags).
    static func exportReadableMarkdown(session: NoteSession, includeTimestamps: Bool = false) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"

        let title = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        var out = "# \(title.isEmpty ? "未命名笔记" : title)\n\n"
        out += "日期：\(formatter.string(from: session.createdAt))\n\n"

        let blocks = session.cleanedBlocks
            .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.startTime < $1.startTime }

        guard !blocks.isEmpty else {
            out += "_（尚未整理可读内容）_\n"
            return out
        }

        for b in blocks {
            let sections = HighlightMarkup.splitTopicSections(initialTopic: b.topic, text: b.text)
            let startTS = TranscriptFormat.timestamp(b.startTime)
            let endTS = TranscriptFormat.timestamp(b.endTime)
            let tsRange = b.endTime > b.startTime ? "[\(startTS) – \(endTS)]" : "[\(startTS)]"

            for (idx, section) in sections.enumerated() {
                let heading = (section.heading ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let body = Self.exportReadableText(section.body)
                if heading.isEmpty && body.isEmpty { continue }

                if includeTimestamps {
                    if idx == 0 {
                        out += "### \(tsRange)" + (heading.isEmpty ? "" : " \(heading)") + "\n\n"
                    } else if !heading.isEmpty {
                        out += "### \(heading)\n\n"
                    }
                } else {
                    if !heading.isEmpty {
                        out += "## \(heading)\n\n"
                    }
                }

                if !body.isEmpty {
                    out += body + "\n\n"
                }
            }
        }

        return out.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
    }

    /// Exports ONLY the raw final transcript segments as a standalone Markdown bullet list.
    static func exportRawTranscriptMarkdown(session: NoteSession) -> String {
        let title = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = title.isEmpty ? "未命名笔记" : title
        var out = "# \(displayTitle) — 逐字原稿\n\n"

        let finals = session.segments
            .filter { $0.isFinal && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.startTime < $1.startTime }

        guard !finals.isEmpty else {
            out += "_（暂无逐字原稿）_\n"
            return out
        }

        for seg in finals {
            let text = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            out += "- **[\(TranscriptFormat.timestamp(seg.startTime))]** \(seg.channel.displayTag) \(text)\n"
        }
        return out
    }

    /// Converts `!!text!!` red highlights to Markdown bold `**text**`, preserving `**text**` and `==text==`.
    static func exportReadableText(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let chars = Array(trimmed)
        var out = ""
        var i = 0
        while i < chars.count {
            if i + 1 < chars.count, chars[i] == "!", chars[i + 1] == "!" {
                var j = i + 2
                var close: Int?
                while j + 1 < chars.count {
                    if chars[j] == "!", chars[j + 1] == "!" { close = j; break }
                    j += 1
                }
                if let close {
                    let inner = String(chars[(i + 2)..<close])
                    if !inner.isEmpty {
                        out += "**" + inner + "**"
                    }
                    i = close + 2
                    continue
                } else {
                    i += 2
                    continue
                }
            }
            out.append(chars[i])
            i += 1
        }
        return out
    }
}
