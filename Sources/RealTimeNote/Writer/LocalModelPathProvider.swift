import Foundation
import Darwin

// MARK: - Errors

enum LocalModelError: LocalizedError {
    case emptyPath
    case pathNotFound(String)
    case unknownFormat(String)
    case runtimeMissing(format: LocalModelFormat)
    case customRuntimeInvalid(String)
    case noFreePort
    case launchFailed(String)
    case exitedEarly(String)
    case startTimeout(String)

    var errorDescription: String? {
        switch self {
        case .emptyPath:
            return "尚未选择本地模型路径，请在设置中选择 .gguf 文件或 MLX 模型目录。"
        case .pathNotFound(let p):
            return "找不到本地模型：\(p)"
        case .unknownFormat(let p):
            return "无法识别本地模型格式：\(p)\n请选择 .gguf 文件，或包含 config.json / *.safetensors 的 MLX 模型目录。"
        case .runtimeMissing(let format):
            switch format {
            case .gguf:
                return "未找到 llama-server 运行时，无法加载 GGUF 模型。请在终端运行：brew install llama.cpp"
            case .mlxDirectory:
                return "未找到 mlx_lm.server 运行时，无法加载 MLX 模型。请在终端运行：pip3 install mlx-lm"
            case .unknown:
                return "未找到可用的本地模型运行时。"
            }
        case .customRuntimeInvalid(let p):
            return "自定义运行时不可执行：\(p)"
        case .noFreePort:
            return "无法为本地模型服务分配空闲端口。"
        case .launchFailed(let m):
            return "无法启动本地模型服务：\(m)"
        case .exitedEarly(let tail):
            return tail.isEmpty ? "本地模型服务启动后立即退出。" : "本地模型服务启动失败：\n\(tail)"
        case .startTimeout(let tail):
            return tail.isEmpty ? "本地模型服务在 90 秒内未就绪（模型可能过大或加载过慢）。"
                                : "本地模型服务在 90 秒内未就绪：\n\(tail)"
        }
    }
}

// MARK: - Small helpers

final class ByteTail: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let limit: Int
    init(limit: Int = 16 * 1024) { self.limit = limit }
    func append(_ d: Data) {
        lock.lock(); defer { lock.unlock() }
        data.append(d)
        if data.count > limit { data = data.suffix(limit / 2) }
    }
    var text: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Registry of spawned server processes, usable from synchronous contexts (app termination).
final class LocalServerRegistry: @unchecked Sendable {
    static let shared = LocalServerRegistry()
    private let lock = NSLock()
    private var processes: [ObjectIdentifier: Process] = [:]

    func add(_ p: Process) { lock.lock(); processes[ObjectIdentifier(p)] = p; lock.unlock() }
    func remove(_ p: Process) { lock.lock(); processes[ObjectIdentifier(p)] = nil; lock.unlock() }
    func terminateAll() {
        lock.lock()
        let all = Array(processes.values)
        processes.removeAll()
        lock.unlock()
        for p in all where p.isRunning { p.terminate() }
    }
}

// MARK: - Server manager

struct LocalServerSpec: Equatable, Sendable {
    var format: LocalModelFormat
    var modelPath: String
    /// Resolved runtime command: an executable path, or "python3 -m mlx_lm.server".
    var runtime: String
}

actor LocalServerProcessManager {
    static let shared = LocalServerProcessManager()

    private var process: Process?
    private var runningSpec: LocalServerSpec?
    private var runningPort: Int?
    private var startingTask: Task<Int, Error>?
    private var startingSpec: LocalServerSpec?

    /// Returns the port of a ready server for `spec`, starting (or restarting) one when needed.
    func ensureServer(_ spec: LocalServerSpec) async throws -> Int {
        if let p = process, p.isRunning, runningSpec == spec, let port = runningPort {
            return port
        }
        if let t = startingTask, startingSpec == spec {
            return try await t.value
        }
        // Spec changed (or the previous server died): tear down.
        startingTask?.cancel()
        startingTask = nil
        stopCurrent()

        let task = Task<Int, Error> { try await self.launchAndWait(spec) }
        startingTask = task
        startingSpec = spec
        do {
            let port = try await task.value
            startingTask = nil
            startingSpec = nil
            return port
        } catch {
            startingTask = nil
            startingSpec = nil
            throw error
        }
    }

    func shutdownAll() {
        startingTask?.cancel()
        startingTask = nil
        startingSpec = nil
        stopCurrent()
        LocalServerRegistry.shared.terminateAll()
    }

    /// Best-effort synchronous shutdown (e.g. from applicationWillTerminate).
    nonisolated static func shutdownAllSync() {
        LocalServerRegistry.shared.terminateAll()
    }

    private func stopCurrent() {
        if let p = process {
            p.terminationHandler = nil
            if p.isRunning { p.terminate() }
            LocalServerRegistry.shared.remove(p)
        }
        process = nil
        runningSpec = nil
        runningPort = nil
    }

    private func launchAndWait(_ spec: LocalServerSpec) async throws -> Int {
        guard let port = Self.findFreePort() else { throw LocalModelError.noFreePort }

        let p = Process()
        var args: [String]
        switch spec.format {
        case .gguf:
            args = ["-m", spec.modelPath, "--host", "127.0.0.1", "--port", String(port), "-ngl", "99", "-c", "8192"]
        case .mlxDirectory:
            args = ["--model", spec.modelPath, "--host", "127.0.0.1", "--port", String(port)]
        case .unknown:
            throw LocalModelError.unknownFormat(spec.modelPath)
        }
        if FileManager.default.isExecutableFile(atPath: spec.runtime) {
            p.executableURL = URL(fileURLWithPath: spec.runtime)
            p.arguments = args
        } else {
            // e.g. "python3 -m mlx_lm.server"
            let parts = spec.runtime.split(separator: " ").map(String.init)
            guard !parts.isEmpty else { throw LocalModelError.runtimeMissing(format: spec.format) }
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = parts + args
        }
        p.environment = AntigravityBridge.agyEnvironment()
        p.currentDirectoryURL = FileManager.default.temporaryDirectory
        let errPipe = Pipe(), outPipe = Pipe()
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = outPipe
        p.standardError = errPipe
        let tail = ByteTail()
        errPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil } else { tail.append(d) }
        }
        outPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil } else { tail.append(d) }
        }
        func cleanup() {
            errPipe.fileHandleForReading.readabilityHandler = nil
            outPipe.fileHandleForReading.readabilityHandler = nil
            p.terminationHandler = nil
            if p.isRunning { p.terminate() }
            LocalServerRegistry.shared.remove(p)
        }

        do {
            try p.run()
        } catch {
            cleanup()
            throw LocalModelError.launchFailed(error.localizedDescription)
        }
        LocalServerRegistry.shared.add(p)

        let healthPath = spec.format == .gguf ? "/health" : "/v1/models"
        let url = URL(string: "http://127.0.0.1:\(port)\(healthPath)")!
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 2
        let session = URLSession(configuration: cfg)
        let deadline = Date().addingTimeInterval(90)

        while Date() < deadline {
            if Task.isCancelled {
                cleanup()
                throw CancellationError()
            }
            if !p.isRunning {
                let text = AntigravityBridge.usefulStderr(tail.text, maxLines: 12, maxChars: 1200)
                cleanup()
                throw LocalModelError.exitedEarly(text)
            }
            if let (_, resp) = try? await session.data(from: url),
               let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                errPipe.fileHandleForReading.readabilityHandler = { h in
                    let d = h.availableData
                    if d.isEmpty { h.readabilityHandler = nil } else { tail.append(d) }
                }
                process = p
                runningSpec = spec
                runningPort = port
                return port
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        let text = AntigravityBridge.usefulStderr(tail.text, maxLines: 8, maxChars: 800)
        cleanup()
        throw LocalModelError.startTimeout(text)
    }

    static func findFreePort() -> Int? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { return nil }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard nameResult == 0 else { return nil }
        return Int(UInt16(bigEndian: bound.sin_port))
    }
}

// MARK: - Provider

final class LocalModelPathProvider: DraftingProvider, @unchecked Sendable {
    let supportsNativeConversationMemory = false

    private let modelPath: String
    private let customRuntimeBinaryPath: String
    private let lock = NSLock()
    private var activeTask: Task<Void, Never>?
    private var inner: OpenAICompatibleProvider?

    init(modelPath: String, customRuntimeBinaryPath: String) {
        self.modelPath = Self.expand(modelPath)
        self.customRuntimeBinaryPath = Self.expand(customRuntimeBinaryPath)
    }

    /// Best-effort synchronous kill of every spawned local server (call on app exit).
    static func shutdownAllSync() {
        LocalServerProcessManager.shutdownAllSync()
    }

    // MARK: Detection

    static func expand(_ path: String) -> String {
        (path.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
    }

    static func detectModelFormat(at path: String) -> LocalModelFormat {
        let p = expand(path)
        guard !p.isEmpty else { return .unknown }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: p, isDirectory: &isDir) else { return .unknown }
        if !isDir.boolValue {
            return (p as NSString).pathExtension.lowercased() == "gguf" ? .gguf : .unknown
        }
        if fm.fileExists(atPath: (p as NSString).appendingPathComponent("config.json")) { return .mlxDirectory }
        if let items = try? fm.contentsOfDirectory(atPath: p),
           items.contains(where: { $0.lowercased().hasSuffix(".safetensors") }) {
            return .mlxDirectory
        }
        return .unknown
    }

    private static func searchDirectories(extra: [String] = []) -> [String] {
        let home = NSHomeDirectory()
        var dirs = ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin"] + extra
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            dirs += path.split(separator: ":").map(String.init)
        }
        var seen = Set<String>()
        return dirs.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private static func findExecutable(_ name: String, in dirs: [String]) -> String? {
        let fm = FileManager.default
        for d in dirs {
            let candidate = (d as NSString).appendingPathComponent(name)
            if fm.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    private static let pythonCheckLock = NSLock()
    private nonisolated(unsafe) static var cachedPythonMLX: Bool?

    static func pythonHasMLXLM() -> Bool {
        pythonCheckLock.lock()
        if let cached = cachedPythonMLX { pythonCheckLock.unlock(); return cached }
        pythonCheckLock.unlock()

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["python3", "-c", "import mlx_lm"]
        p.environment = AntigravityBridge.agyEnvironment()
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        var ok = false
        if (try? p.run()) != nil {
            if done.wait(timeout: .now() + 15) == .timedOut {
                if p.isRunning { p.terminate() }
            } else {
                ok = p.terminationStatus == 0
            }
        }
        pythonCheckLock.lock()
        cachedPythonMLX = ok
        pythonCheckLock.unlock()
        return ok
    }

    static func detectAvailableRuntimes() -> LocalRuntimeStatus {
        let llama = findExecutable("llama-server", in: searchDirectories())

        var pyDirs: [String] = []
        let pyRoot = "\(NSHomeDirectory())/Library/Python"
        if let versions = try? FileManager.default.contentsOfDirectory(atPath: pyRoot) {
            pyDirs = versions.sorted(by: >).map { "\(pyRoot)/\($0)/bin" }
        }
        var mlx = findExecutable("mlx_lm.server", in: searchDirectories(extra: pyDirs))
        if mlx == nil, pythonHasMLXLM() {
            mlx = "python3 -m mlx_lm.server"
        }
        return LocalRuntimeStatus(llamaServerPath: llama, mlxServerCommand: mlx)
    }

    /// Resolve the runtime to launch for a format (honouring a user-specified binary).
    static func resolveRuntime(format: LocalModelFormat, customBinary: String) throws -> String {
        if !customBinary.isEmpty {
            guard FileManager.default.isExecutableFile(atPath: customBinary) else {
                throw LocalModelError.customRuntimeInvalid(customBinary)
            }
            return customBinary
        }
        let status = detectAvailableRuntimes()
        switch format {
        case .gguf:
            if let p = status.llamaServerPath { return p }
        case .mlxDirectory:
            if let c = status.mlxServerCommand { return c }
        case .unknown:
            break
        }
        throw LocalModelError.runtimeMissing(format: format)
    }

    // MARK: DraftingProvider

    func stream(_ request: DraftingRequest) -> AsyncThrowingStream<AgyStreamEvent, Error> {
        AsyncThrowingStream<AgyStreamEvent, Error> { continuation in
            let task = Task { [self] in
                do {
                    guard !modelPath.isEmpty else { throw LocalModelError.emptyPath }
                    guard FileManager.default.fileExists(atPath: modelPath) else {
                        throw LocalModelError.pathNotFound(modelPath)
                    }
                    let format = Self.detectModelFormat(at: modelPath)
                    guard format != .unknown else { throw LocalModelError.unknownFormat(modelPath) }
                    let customBinary = customRuntimeBinaryPath
                    let runtime = try await Task.detached(priority: .userInitiated) {
                        try Self.resolveRuntime(format: format, customBinary: customBinary)
                    }.value
                    let spec = LocalServerSpec(format: format, modelPath: modelPath, runtime: runtime)
                    let port = try await LocalServerProcessManager.shared.ensureServer(spec)
                    try Task.checkCancellation()

                    // mlx_lm.server only treats "default_model" as the preloaded model.
                    let modelName = format == .mlxDirectory ? "default_model"
                                                            : (modelPath as NSString).lastPathComponent
                    let provider = OpenAICompatibleProvider(baseURL: "http://127.0.0.1:\(port)/v1",
                                                            model: modelName, apiKey: "")
                    setInner(provider)
                    for try await event in provider.stream(request) {
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch {
                    if Task.isCancelled || error is CancellationError {
                        continuation.finish(throwing: CancellationError())
                    } else {
                        continuation.finish(throwing: error)
                    }
                }
            }
            self.setActive(task)
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    func cancelCurrent() {
        lock.lock()
        let t = activeTask
        let i = inner
        lock.unlock()
        i?.cancelCurrent()
        t?.cancel()
    }

    private func setActive(_ t: Task<Void, Never>) {
        lock.lock(); activeTask = t; inner = nil; lock.unlock()
    }

    private func setInner(_ p: OpenAICompatibleProvider) {
        lock.lock(); inner = p; lock.unlock()
    }
}
