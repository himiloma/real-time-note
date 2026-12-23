import Foundation

final class EngineRegistry: @unchecked Sendable {
    static let shared = EngineRegistry()

    private let lock = NSLock()
    private var sharedEngines: [ASREngineKind: any TranscriptionEngine] = [:]

    init() {}

    /// A NEW independent engine instance (e.g. one per channel in mixed mode).
    /// WhisperKit instances share one loaded model via `WhisperModelStore`.
    func makeEngine(for kind: ASREngineKind) -> any TranscriptionEngine {
        switch kind {
        case .speechAnalyzer:
            if #available(macOS 26.0, *) {
                return SpeechAnalyzerEngine()
            }
            return WhisperKitEngine()
        case .whisperKit:
            return WhisperKitEngine()
        }
    }

    /// Shared long-lived instance for readiness checks / prepare / file transcription.
    func engine(for kind: ASREngineKind) -> any TranscriptionEngine {
        lock.lock()
        defer { lock.unlock() }
        if let existing = sharedEngines[kind] { return existing }
        let created = makeEngine(for: kind)
        sharedEngines[kind] = created
        return created
    }
}
