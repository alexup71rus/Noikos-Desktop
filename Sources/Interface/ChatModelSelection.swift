import Foundation

/// Edit the default model. A conversation that already has messages keeps its own model.
@MainActor
struct ChatModelSelection {
    let chat: ChatSession
    let reportError: (String) -> Void

    func local(_ model: ModelFile) {
        guard !chat.localGenerationActive, chat.catalog.selection != model.id, chat.catalog.canUse(model) else { return }
        chat.catalog.selectLocal(model)
    }

    func remote(_ profile: RemoteProfile, provider: UUID) {
        guard !chat.localGenerationActive else { return }
        if let selected = chat.selectedRemote, selected.providerID == provider, selected.model == profile.model { return }
        do { try chat.catalog.selectRemote(profile, providerID: provider) }
        catch { reportError(error.localizedDescription) }
    }
}

extension ChatSession {
    var hasRetainedContext: Bool {
        historyAvailable && currentScope == Self.historyScope(for: conversationRemote) &&
            (!memory.summary.isEmpty || items.dropFirst(memory.start).contains {
                $0.removed != true && (!$0.text.isEmpty || !$0.attachments.isEmpty)
            })
    }

    var conversationModelName: String {
        if let remote = conversationRemote { return remote.displayName }
        if let model = conversationModel { return model.compactName }
        return configuration.map { $0.modelName + " · недоступна" } ?? "Выбрать модель"
    }
}
