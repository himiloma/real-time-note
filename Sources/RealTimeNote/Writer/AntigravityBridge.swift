import Foundation

// MARK: - Errors

enum AgyBridgeError: LocalizedError {
    case notInstalled
    case launchFailed(String)
    case processFailed(String)
    case agentFailed(String)
    case noResult

    var errorDescription: String? {
        switch self {
        case .notInstalled:
            return "未找到 Antigravity CLI（agy），请先安装并在终端运行 agy login。"
        case .launchFailed(let m):
            return "无法启动 agy：\(m)"
        case .processFailed(let m):
            return "agy 异常退出：\(m)"
        case .agentFailed(let m):
            return "Antigravity 返回失败：\(m)"
        case .noResult:
            return "agy 未返回任何结果。"
        }
    }
}

// MARK: - Bridge

/// Wraps the `agy` (Antigravity) command line tool.
final class AntigravityBridge: AntigravityServicing, @unchecked Sendable {

    enum ParsedAgyLine: Equatable {
        case initEvent(conversationId: String?)
        case textDelta(String)
        case result(response: String, conversationId: String?, success: Bool, errorMessage: String?)
        case ignored
    }

    static let fallbackModels = ["gemini-4-neon-high", "gemini-4-carbon-high",
                                 "gemini-4-hydrogen-high", "claude-sonnet-5-5-high"]

    private let lock = NSLock()
    private var currentRun: StreamRun?

    init() {}

    // MARK: Binary discovery

    static func locateBinary() -> String? {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        var candidates = ["\(home)/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            for dir in path.split(separator: ":") where !dir.isEmpty {
                candidates.append("\(dir)/agy")
            }
        }
        for c in candidates where fm.isExecutableFile(atPath: c) {
            return c
        }
        return nil
    }

    static func openLoginInTerminal() {
        let binary = locateBinary() ?? "\(NSHomeDirectory())/.local/bin/agy"
        let shellCommand = "\"\(binary)\" login"
        let escaped = shellCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = [
            "-e", "tell application \"Terminal\" to do script \"\(escaped)\"",
            "-e", "tell application \"Terminal\" to activate"
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }

    // MARK: Environment

    static func agyEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        let extra = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        var parts = extra
        if let existing = env["PATH"] {
            for p in existing.split(separator: ":").map(String.init) where !parts.contains(p) {
                parts.append(p)
            }
        }
        env["PATH"] = parts.joined(separator: ":")
        return env
    }

    static func workingDirectory() -> URL {
        let fm = FileManager.default
        if let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let dir = base.appendingPathComponent("RealTimeNote/agy-workdir", isDirectory: true)
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                return dir
            } catch {}
        }
        return fm.temporaryDirectory
    }

    // MARK: Status

    func checkStatus() async -> AgyStatus {
        guard let binary = Self.locateBinary() else {
            return AgyStatus(isInstalled: false, binaryPath: nil, version: nil, isAuthenticated: false,
                             availableModels: Self.fallbackModels,
                             errorMessage: "未找到 agy，请先安装 Antigravity CLI（~/.local/bin/agy）。")
        }
        async let versionResult = Self.runCapture(binary: binary, arguments: ["--version"], timeout: 10)
        async let modelsResult = Self.runCapture(binary: binary, arguments: ["models"], timeout: 25)
        let (v, m) = await (versionResult, modelsResult)

        let version = Self.parseVersion(v.stdout + "\n" + v.stderr)
        let slugs = Self.parseModelSlugs(m.stdout + "\n" + m.stderr)
        if slugs.isEmpty {
            let message = m.timedOut
                ? "检测 Antigravity 登录状态超时，请检查网络，或在终端运行 agy login"
                : "尚未登录或无法获取模型列表，请在终端运行 agy login"
            return AgyStatus(isInstalled: true, binaryPath: binary, version: version, isAuthenticated: false,
                             availableModels: Self.fallbackModels, errorMessage: message)
        }
        return AgyStatus(isInstalled: true, binaryPath: binary, version: version, isAuthenticated: true,
                         availableModels: slugs, errorMessage: nil)
    }

    // MARK: Streaming

    func streamPrompt(_ prompt: String, model: String?, conversationId: String?) -> AsyncThrowingStream<AgyStreamEvent, Error> {
        AsyncThrowingStream<AgyStreamEvent, Error> { continuation in
            guard let binary = Self.locateBinary() else {
                continuation.finish(throwing: AgyBridgeError.notInstalled)
                return
            }
            var args = ["-p", prompt, "--output-format", "stream-json"]
            if let m = model?.trimmingCharacters(in: .whitespacesAndNewlines), !m.isEmpty {
                args += ["--model", m]
            }
            if let c = conversationId?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty {
                args += ["--conversation", c]
            }
            let run = StreamRun(continuation: continuation)
            self.setCurrent(run)
            run.onFinish = { [weak self, weak run] in
                if let self, let run { self.clearCurrent(run) }
            }
            continuation.onTermination = { @Sendable _ in
                run.streamTerminated()
            }
            do {
                try run.start(binary: binary, arguments: args,
                              environment: Self.agyEnvironment(), cwd: Self.workingDirectory())
            } catch {
                run.fail(AgyBridgeError.launchFailed(error.localizedDescription))
            }
        }
    }

    func cancelCurrent() {
        lock.lock()
        let run = currentRun
        lock.unlock()
        run?.cancel()
    }

    private func setCurrent(_ run: StreamRun) {
        lock.lock()
        currentRun = run
        lock.unlock()
    }

    private func clearCurrent(_ run: StreamRun) {
        lock.lock()
        if currentRun === run { currentRun = nil }
        lock.unlock()
    }

    // MARK: Pure parsing helpers

    /// Parse one stdout NDJSON line from `agy --output-format stream-json`.
    static func parseStreamLine(_ line: String) -> ParsedAgyLine {
        var s = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return .ignored }
        if !s.hasPrefix("{") {
            guard let i = s.firstIndex(of: "{") else { return .ignored }
            s = String(s[i...])
        }
        guard let data = s.data(using: .utf8),
              let any = try? JSONSerialization.jsonObject(with: data),
              let obj = any as? [String: Any],
              let event = obj["event"] as? String else { return .ignored }

        switch event {
        case "init":
            var cid = obj["conversation_id"] as? String
            if cid == nil, let initObj = obj["init"] as? [String: Any] {
                cid = initObj["conversation_id"] as? String
            }
            return .initEvent(conversationId: cid)

        case "step_update":
            guard let step = obj["step_update"] as? [String: Any],
                  (step["step_type"] as? String) == "agent_response",
                  let delta = step["text_delta"] as? String, !delta.isEmpty else { return .ignored }
            return .textDelta(delta)

        case "result":
            let payload = obj["result"] as? [String: Any] ?? [:]
            let status = payload["status"] as? String
            let response = payload["response"] as? String ?? ""
            let cid = payload["conversation_id"] as? String
            var message: String?
            for key in ["error", "error_message", "message"] {
                if let str = payload[key] as? String, !str.isEmpty { message = str; break }
                if let dict = payload[key] as? [String: Any],
                   let str = (dict["message"] as? String) ?? (dict["error"] as? String), !str.isEmpty {
                    message = str; break
                }
            }
            let success: Bool
            if let status {
                success = status.uppercased() == "SUCCESS"
            } else {
                success = message == nil
            }
            if !success && message == nil {
                message = "状态：\(status ?? "未知")"
            }
            return .result(response: response, conversationId: cid, success: success,
                           errorMessage: success ? nil : message)

        default:
            return .ignored
        }
    }

    /// Remove ANSI escape sequences.
    static func stripANSI(_ text: String) -> String {
        guard text.contains("\u{1B}") else { return text }
        let pattern = "\u{1B}(?:\\[[0-?]*[ -/]*[@-~]|\\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\\\)|[@-Z\\\\-_])"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: "")
    }

    /// Split on \n and \r at unicode-scalar level (Swift treats "\r\n" as one Character).
    static func splitLines(_ text: String) -> [String] {
        text.unicodeScalars
            .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .map { String(String.UnicodeScalarView($0)) }
    }

    /// Parse model slugs out of `agy models` output (which may contain spinner garbage).
    static func parseModelSlugs(_ output: String) -> [String] {
        let cleaned = stripANSI(output)
        guard let regex = try? NSRegularExpression(pattern: "^[a-z0-9][a-z0-9.\\-]+(?:\\t|\\s{2,})\\S") else { return [] }
        var slugs: [String] = []
        for var line in splitLines(cleaned) {
            // strip leading whitespace and braille spinner glyphs
            while let f = line.unicodeScalars.first,
                  CharacterSet.whitespaces.contains(f) || (0x2800...0x28FF).contains(f.value) {
                line.unicodeScalars.removeFirst()
            }
            let range = NSRange(line.startIndex..., in: line)
            guard regex.firstMatch(in: line, range: range) != nil else { continue }
            if let token = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).first {
                let slug = String(token)
                if !slugs.contains(slug) { slugs.append(slug) }
            }
        }
        return slugs
    }

    static func parseVersion(_ output: String) -> String? {
        let cleaned = stripANSI(output)
        guard let regex = try? NSRegularExpression(pattern: "\\d+\\.\\d+(?:\\.\\d+)?(?:[-+][0-9A-Za-z.\\-]+)?") else { return nil }
        let range = NSRange(cleaned.startIndex..., in: cleaned)
        guard let m = regex.firstMatch(in: cleaned, range: range), let r = Range(m.range, in: cleaned) else { return nil }
        return String(cleaned[r])
    }

    /// Keep the most useful tail of stderr: drop glog info/warning noise.
    static func usefulStderr(_ text: String, maxLines: Int = 6, maxChars: Int = 800) -> String {
        let cleaned = stripANSI(text)
        let glogNoise = try? NSRegularExpression(pattern: "^[IW]\\d{4}\\s+\\d{2}:\\d{2}:\\d{2}")
        var lines: [String] = []
        for raw in splitLines(cleaned) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            let range = NSRange(line.startIndex..., in: line)
            if let glogNoise, glogNoise.firstMatch(in: line, range: range) != nil { continue }
            lines.append(line)
        }
        var result = lines.suffix(maxLines).joined(separator: "\n")
        if result.count > maxChars { result = String(result.suffix(maxChars)) }
        return result
    }

    static func looksLikeAuthProblem(_ text: String) -> Bool {
        let t = text.lowercased()
        return ["login", "log in", "sign in", "signin", "authenticat", "unauthorized", "credential"]
            .contains(where: { t.contains($0) })
    }

    // MARK: One-shot process capture (status checks)

    struct CaptureResult: Sendable {
        var stdout: String
        var stderr: String
        var status: Int32
        var timedOut: Bool
    }

    static func runCapture(binary: String, arguments: [String], timeout: TimeInterval) async -> CaptureResult {
        await withCheckedContinuation { (cont: CheckedContinuation<CaptureResult, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: runCaptureBlocking(binary: binary, arguments: arguments, timeout: timeout))
            }
        }
    }

    private static func runCaptureBlocking(binary: String, arguments: [String], timeout: TimeInterval) -> CaptureResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments
        process.environment = agyEnvironment()
        process.currentDirectoryURL = workingDirectory()
        let outPipe = Pipe(), errPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outPipe
        process.standardError = errPipe

        let outBuf = LockedData(), errBuf = LockedData()
        let eof = DispatchGroup()
        let exited = DispatchSemaphore(value: 0)

        func attach(_ pipe: Pipe, _ buf: LockedData) {
            eof.enter()
            let done = LockedFlag()
            pipe.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                if d.isEmpty {
                    h.readabilityHandler = nil
                    if done.setOnce() { eof.leave() }
                } else {
                    buf.append(d)
                }
            }
        }
        attach(outPipe, outBuf)
        attach(errPipe, errBuf)
        process.terminationHandler = { _ in exited.signal() }

        do {
            try process.run()
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            return CaptureResult(stdout: "", stderr: error.localizedDescription, status: -1, timedOut: false)
        }

        var timedOut = false
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            if process.isRunning { process.terminate() }
            if exited.wait(timeout: .now() + 2) == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 2)
            }
        }
        // Give pipes a moment to drain; a grandchild holding the pipe must not block us.
        _ = eof.wait(timeout: .now() + 1.0)
        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil
        try? outPipe.fileHandleForReading.close()
        try? errPipe.fileHandleForReading.close()

        let status = process.isRunning ? -1 : process.terminationStatus
        return CaptureResult(stdout: String(decoding: outBuf.snapshot(), as: UTF8.self),
                             stderr: String(decoding: errBuf.snapshot(), as: UTF8.self),
                             status: status, timedOut: timedOut)
    }
}

// MARK: - Small thread-safe helpers

private final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
    func snapshot() -> Data { lock.lock(); defer { lock.unlock() }; return data }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    /// Returns true only for the first caller.
    func setOnce() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if flag { return false }
        flag = true
        return true
    }
}

// MARK: - Streaming run

/// One `agy -p` invocation. Finishes its continuation exactly once; cleans up pipes/handlers.
private final class StreamRun: @unchecked Sendable {
    private let lock = NSLock()
    private let continuation: AsyncThrowingStream<AgyStreamEvent, Error>.Continuation
    private let process = Process()
    private let outPipe = Pipe()
    private let errPipe = Pipe()
    private let eofGroup = DispatchGroup()

    private var stdoutBuffer = Data()
    private var stderrBuffer = Data()
    private var accumulated = ""
    private var conversationId: String?
    private var finished = false
    private var finalized = false
    private var cancelled = false
    private var stdoutEOF = false
    private var stderrEOF = false
    private var exitStatus: Int32 = 0

    var onFinish: (@Sendable () -> Void)?

    init(continuation: AsyncThrowingStream<AgyStreamEvent, Error>.Continuation) {
        self.continuation = continuation
    }

    func start(binary: String, arguments: [String], environment: [String: String], cwd: URL) throws {
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = cwd
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outPipe
        process.standardError = errPipe

        eofGroup.enter() // stdout
        eofGroup.enter() // stderr
        eofGroup.enter() // termination

        outPipe.fileHandleForReading.readabilityHandler = { [self] h in
            let d = h.availableData
            if d.isEmpty {
                h.readabilityHandler = nil
                markEOF(stdout: true)
            } else {
                consumeStdout(d)
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { [self] h in
            let d = h.availableData
            if d.isEmpty {
                h.readabilityHandler = nil
                markEOF(stdout: false)
            } else {
                consumeStderr(d)
            }
        }
        process.terminationHandler = { [self] p in
            processExited(p)
        }
        eofGroup.notify(queue: .global()) { [self] in
            finalize()
        }

        do {
            try process.run()
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            process.terminationHandler = nil
            throw error
        }
    }

    // MARK: Input

    private func markEOF(stdout: Bool) {
        lock.lock()
        let first: Bool
        if stdout {
            first = !stdoutEOF; stdoutEOF = true
        } else {
            first = !stderrEOF; stderrEOF = true
        }
        lock.unlock()
        if first { eofGroup.leave() }
    }

    private func consumeStdout(_ data: Data) {
        var lines: [String] = []
        lock.lock()
        stdoutBuffer.append(data)
        while let nl = stdoutBuffer.firstIndex(of: 0x0A) {
            let lineData = stdoutBuffer.subdata(in: stdoutBuffer.startIndex..<nl)
            stdoutBuffer.removeSubrange(stdoutBuffer.startIndex...nl)
            lines.append(String(decoding: lineData, as: UTF8.self))
        }
        lock.unlock()
        for l in lines { handle(line: l) }
    }

    private func consumeStderr(_ data: Data) {
        lock.lock()
        stderrBuffer.append(data)
        if stderrBuffer.count > 128 * 1024 {
            stderrBuffer = stderrBuffer.suffix(64 * 1024)
        }
        lock.unlock()
    }

    private func handle(line: String) {
        switch AntigravityBridge.parseStreamLine(line) {
        case .ignored:
            break
        case .initEvent(let cid):
            lock.lock()
            if let cid { conversationId = cid }
            let alreadyFinished = finished
            lock.unlock()
            if !alreadyFinished { continuation.yield(.started(conversationId: cid)) }
        case .textDelta(let delta):
            lock.lock()
            accumulated += delta
            let alreadyFinished = finished
            lock.unlock()
            if !alreadyFinished { continuation.yield(.textDelta(delta)) }
        case .result(let response, let cid, let success, let errorMessage):
            lock.lock()
            let acc = accumulated
            let knownCid = conversationId
            lock.unlock()
            if success {
                let trimmed = response.trimmingCharacters(in: .whitespacesAndNewlines)
                let text = trimmed.isEmpty ? acc.trimmingCharacters(in: .whitespacesAndNewlines) : trimmed
                complete(yielding: .completed(fullText: text, conversationId: cid ?? knownCid), error: nil)
            } else {
                var msg = errorMessage ?? "未知错误"
                if AntigravityBridge.looksLikeAuthProblem(msg) { msg += "（请在终端运行 agy login）" }
                complete(yielding: nil, error: AgyBridgeError.agentFailed(msg))
            }
        }
    }

    // MARK: Termination

    private func processExited(_ p: Process) {
        lock.lock()
        exitStatus = p.terminationStatus
        lock.unlock()
        eofGroup.leave()
        // If something keeps the pipes open, do not wait forever.
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { [self] in
            finalize()
        }
    }

    private func finalize() {
        lock.lock()
        if finalized { lock.unlock(); return }
        finalized = true
        let rest = stdoutBuffer
        stdoutBuffer = Data()
        let errData = stderrBuffer
        let status = exitStatus
        let wasCancelled = cancelled
        lock.unlock()

        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil
        process.terminationHandler = nil

        if !rest.isEmpty { handle(line: String(decoding: rest, as: UTF8.self)) }

        try? outPipe.fileHandleForReading.close()
        try? errPipe.fileHandleForReading.close()

        lock.lock()
        let done = finished
        let acc = accumulated.trimmingCharacters(in: .whitespacesAndNewlines)
        let cid = conversationId
        lock.unlock()
        if done { return }

        if wasCancelled {
            complete(yielding: nil, error: CancellationError())
            return
        }
        let stderrText = AntigravityBridge.usefulStderr(String(decoding: errData, as: UTF8.self))
        if status != 0 {
            var msg = stderrText.isEmpty ? "退出码 \(status)" : stderrText
            if AntigravityBridge.looksLikeAuthProblem(stderrText) { msg += "\n请在终端运行 agy login" }
            complete(yielding: nil, error: AgyBridgeError.processFailed(msg))
        } else if !acc.isEmpty {
            complete(yielding: .completed(fullText: acc, conversationId: cid), error: nil)
        } else {
            complete(yielding: nil, error: stderrText.isEmpty ? AgyBridgeError.noResult
                                                               : AgyBridgeError.processFailed(stderrText))
        }
    }

    // MARK: Completion (exactly once)

    private func complete(yielding event: AgyStreamEvent?, error: Error?) {
        lock.lock()
        if finished { lock.unlock(); return }
        finished = true
        lock.unlock()
        if let event { continuation.yield(event) }
        if let error {
            continuation.finish(throwing: error)
        } else {
            continuation.finish()
        }
        onFinish?()
        onFinish = nil
        scheduleKillIfStillRunning()
    }

    func fail(_ error: Error) {
        complete(yielding: nil, error: error)
    }

    private func scheduleKillIfStillRunning() {
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { [process] in
            guard process.isRunning else { return }
            process.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
    }

    // MARK: Cancellation

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
        if process.isRunning { process.terminate() }
        complete(yielding: nil, error: CancellationError())
    }

    /// Called when the consumer stops iterating / the stream ends.
    func streamTerminated() {
        lock.lock()
        let done = finished
        lock.unlock()
        if !done { cancel() }
    }
}
