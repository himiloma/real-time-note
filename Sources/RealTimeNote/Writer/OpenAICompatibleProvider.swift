import Foundation

enum OpenAICompatibleError: LocalizedError {
    case invalidURL(String)
    case cannotConnect(String)
    case timedOut(String)
    case http(status: Int, snippet: String)
    case network(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL(let u): return "无效的服务地址：\(u)"
        case .cannotConnect(let u): return "无法连接到 \(u)，请确认服务已启动"
        case .timedOut(let u): return "连接 \(u) 超时，请确认服务已启动且网络正常"
        case .http(let status, let snippet):
            return snippet.isEmpty ? "服务返回 HTTP \(status)" : "服务返回 HTTP \(status)：\(snippet)"
        case .network(let m): return "网络错误：\(m)"
        }
    }
}

/// Streams chat completions from any OpenAI-compatible endpoint (Ollama, LM Studio, llama-server, vLLM, cloud APIs ...).
final class OpenAICompatibleProvider: DraftingProvider, @unchecked Sendable {

    enum SSEParsed: Equatable {
        case delta(String)
        case done
        case ignored
    }

    let supportsNativeConversationMemory = false

    private let baseURL: String
    private let model: String
    private let apiKey: String
    private let session: URLSession
    private let lock = NSLock()
    private var activeTask: Task<Void, Never>?

    init(baseURL: String, model: String, apiKey: String, session: URLSession? = nil) {
        self.baseURL = Self.normalizeBaseURL(baseURL)
        self.model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 600   // local models can take long before the first token
            cfg.timeoutIntervalForResource = 3600
            cfg.waitsForConnectivity = false
            self.session = URLSession(configuration: cfg)
        }
    }

    // MARK: URL helpers

    static func normalizeBaseURL(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    // MARK: SSE parsing

    static func parseSSELine(_ line: String) -> SSEParsed {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix(":"), trimmed.hasPrefix("data:") else { return .ignored }
        let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if payload == "[DONE]" { return .done }
        guard !payload.isEmpty,
              let data = payload.data(using: .utf8),
              let any = try? JSONSerialization.jsonObject(with: data),
              let obj = any as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let first = choices.first else { return .ignored }
        // Only `content` is output; `reasoning_content` / `reasoning` deltas are deliberately dropped.
        if let delta = first["delta"] as? [String: Any],
           let content = delta["content"] as? String, !content.isEmpty {
            return .delta(content)
        }
        if let text = first["text"] as? String, !text.isEmpty {
            return .delta(text)
        }
        if let message = first["message"] as? [String: Any],
           let content = message["content"] as? String, !content.isEmpty {
            return .delta(content)
        }
        return .ignored
    }

    // MARK: Streaming

    func stream(_ request: DraftingRequest) -> AsyncThrowingStream<AgyStreamEvent, Error> {
        AsyncThrowingStream<AgyStreamEvent, Error> { continuation in
            let task = Task { [self] in
                do {
                    let urlRequest = try makeChatRequest(request)
                    continuation.yield(.started(conversationId: nil))
                    let (bytes, response) = try await session.bytes(for: urlRequest)
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        var body = Data()
                        for try await b in bytes {
                            body.append(b)
                            if body.count >= 4096 { break }
                        }
                        throw OpenAICompatibleError.http(status: http.statusCode,
                                                         snippet: Self.errorSnippet(from: body))
                    }
                    var full = ""
                    var gotDone = false
                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        switch Self.parseSSELine(line) {
                        case .delta(let d):
                            full += d
                            continuation.yield(.textDelta(d))
                        case .done:
                            gotDone = true
                        case .ignored:
                            break
                        }
                        if gotDone { break }
                    }
                    continuation.yield(.completed(fullText: full, conversationId: nil))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: self.mapError(error))
                }
            }
            self.setActive(task)
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    func cancelCurrent() {
        lock.lock()
        let t = activeTask
        lock.unlock()
        t?.cancel()
    }

    private func setActive(_ t: Task<Void, Never>) {
        lock.lock(); activeTask = t; lock.unlock()
    }

    private func makeChatRequest(_ request: DraftingRequest) throws -> URLRequest {
        guard !baseURL.isEmpty, let url = URL(string: baseURL + "/chat/completions"),
              let scheme = url.scheme, scheme.hasPrefix("http") else {
            throw OpenAICompatibleError.invalidURL(baseURL)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if !apiKey.isEmpty { req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        var messages: [[String: String]] = []
        if !request.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            messages.append(["role": "system", "content": request.systemPrompt])
        }
        messages.append(["role": "user", "content": request.userPrompt])
        var body: [String: Any] = ["messages": messages, "stream": true]
        if !model.isEmpty { body["model"] = model }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        return req
    }

    private func mapError(_ error: Error) -> Error {
        if error is CancellationError { return error }
        if Task.isCancelled { return CancellationError() }
        return Self.mapNetworkError(error, baseURL: baseURL)
    }

    static func mapNetworkError(_ error: Error, baseURL: String) -> Error {
        if error is OpenAICompatibleError || error is CancellationError { return error }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled: return CancellationError()
            case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .dnsLookupFailed,
                 .notConnectedToInternet, .secureConnectionFailed:
                return OpenAICompatibleError.cannotConnect(baseURL)
            case .timedOut: return OpenAICompatibleError.timedOut(baseURL)
            case .unsupportedURL, .badURL: return OpenAICompatibleError.invalidURL(baseURL)
            default: return OpenAICompatibleError.network(urlError.localizedDescription)
            }
        }
        return error
    }

    static func errorSnippet(from data: Data) -> String {
        guard !data.isEmpty else { return "" }
        if let any = try? JSONSerialization.jsonObject(with: data), let obj = any as? [String: Any] {
            if let err = obj["error"] as? [String: Any], let m = err["message"] as? String, !m.isEmpty {
                return String(m.prefix(300))
            }
            if let m = obj["error"] as? String, !m.isEmpty { return String(m.prefix(300)) }
            if let m = obj["message"] as? String, !m.isEmpty { return String(m.prefix(300)) }
        }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return String(text.prefix(300))
    }

    // MARK: Models

    static func fetchModels(baseURL: String, apiKey: String, session: URLSession? = nil) async throws -> [String] {
        let base = normalizeBaseURL(baseURL)
        guard !base.isEmpty, let url = URL(string: base + "/models"),
              let scheme = url.scheme, scheme.hasPrefix("http") else {
            throw OpenAICompatibleError.invalidURL(base)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 10
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        let s = session ?? URLSession(configuration: .ephemeral)
        do {
            let (data, response) = try await s.data(for: req)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw OpenAICompatibleError.http(status: http.statusCode, snippet: errorSnippet(from: data.prefix(4096)))
            }
            return parseModelList(data)
        } catch {
            throw mapNetworkError(error, baseURL: base)
        }
    }

    static func parseModelList(_ data: Data) -> [String] {
        guard let any = try? JSONSerialization.jsonObject(with: data) else { return [] }
        var items: [[String: Any]] = []
        if let obj = any as? [String: Any], let arr = obj["data"] as? [[String: Any]] {
            items = arr
        } else if let arr = any as? [[String: Any]] {
            items = arr
        }
        let ids = items.compactMap { $0["id"] as? String }.filter { !$0.isEmpty }
        return Array(Set(ids)).sorted()
    }
}
