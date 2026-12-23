import Foundation

/// `DraftingProvider` backed by the `agy` CLI (native conversation memory).
final class AntigravityDraftingProvider: DraftingProvider, @unchecked Sendable {
    let supportsNativeConversationMemory = true

    private let service: AntigravityServicing
    private let model: String?

    init(service: AntigravityServicing, model: String?) {
        self.service = service
        let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = (trimmed?.isEmpty ?? true) ? nil : trimmed
    }

    static func composePrompt(for request: DraftingRequest) -> String {
        let hasConversation = !(request.conversationId ?? "").isEmpty
        if hasConversation || request.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return request.userPrompt
        }
        return request.systemPrompt + "\n\n" + request.userPrompt
    }

    func stream(_ request: DraftingRequest) -> AsyncThrowingStream<AgyStreamEvent, Error> {
        let cid = (request.conversationId ?? "").isEmpty ? nil : request.conversationId
        return service.streamPrompt(Self.composePrompt(for: request), model: model, conversationId: cid)
    }

    func cancelCurrent() {
        service.cancelCurrent()
    }
}

/// Builds the right `DraftingProvider` for a slot configuration.
final class DraftingProviderFactory: @unchecked Sendable {
    private let agyService: AntigravityServicing

    init(agyService: AntigravityServicing) {
        self.agyService = agyService
    }

    func provider(for slot: DraftingSlotConfig) -> any DraftingProvider {
        switch slot.backend {
        case .antigravity:
            return AntigravityDraftingProvider(service: agyService, model: slot.agyModel)
        case .localModelPath:
            return LocalModelPathProvider(modelPath: slot.localModelPath,
                                          customRuntimeBinaryPath: slot.customRuntimeBinaryPath)
        case .openAICompatible:
            return OpenAICompatibleProvider(baseURL: slot.baseURL, model: slot.openAIModel, apiKey: slot.apiKey)
        }
    }

    func shutdownLocalServers() async {
        await LocalServerProcessManager.shared.shutdownAll()
    }
}
