import Foundation

protocol TranscriptionEngine: AnyObject, Sendable {
    var kind: ASREngineKind { get }
    func checkReadiness(locale: Locale) async -> (ready: Bool, detail: String)
    func prepare(locale: Locale, modelVariant: String?,
                 onProgress: @escaping @Sendable (Double, String) -> Void) async throws
    func startStreaming(locale: Locale, channel: AudioChannelTag,
                        audioStream: AsyncStream<AudioChunk>,
                        onSegment: @escaping @Sendable (TranscriptSegment) -> Void,
                        onLatencyMs: @escaping @Sendable (Double) -> Void) async throws
    func stopStreaming() async
    func transcribeFile(url: URL, locale: Locale,
                        onSegment: @escaping @Sendable (TranscriptSegment) -> Void,
                        onProgress: @escaping @Sendable (MediaTranscriptionProgress) -> Void) async throws
}

/// Unified text-generation backend for writing/summarizing (agy CLI, local server, OpenAI-compatible API).
protocol DraftingProvider: Sendable {
    /// true => provider remembers prior turns via `conversationId` (agy). false => caller must resend context.
    var supportsNativeConversationMemory: Bool { get }
    func stream(_ request: DraftingRequest) -> AsyncThrowingStream<AgyStreamEvent, Error>
    func cancelCurrent()
}

protocol AntigravityServicing: Sendable {
    func checkStatus() async -> AgyStatus
    func streamPrompt(_ prompt: String, model: String?, conversationId: String?) -> AsyncThrowingStream<AgyStreamEvent, Error>
    func cancelCurrent()
}
