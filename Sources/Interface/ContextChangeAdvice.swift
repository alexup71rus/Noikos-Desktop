import SwiftUI

struct ContextChangeConfirmation {
    let message: String
    let apply: () -> Void
    var title = "Изменить настройку?"

    @MainActor
    static func request(_ message: String, when needsConfirmation: Bool,
                        in pending: Binding<Self?>, apply: @escaping () -> Void) {
        if needsConfirmation {
            pending.wrappedValue = Self(message: message, apply: apply)
        } else {
            apply()
        }
    }
}

extension View {
    func confirmContextChange(_ pending: Binding<ContextChangeConfirmation?>) -> some View {
        alert(pending.wrappedValue?.title ?? "", isPresented: Binding(
            get: { pending.wrappedValue != nil },
            set: { if !$0 { pending.wrappedValue = nil } }
        ), presenting: pending.wrappedValue) { change in
            Button("Отмена", role: .cancel) {}
            Button("Изменить", action: change.apply)
        } message: { change in
            Text(change.message)
        }
    }
}

/// Explicit model choices share the same confirmation in chat and in Settings.
/// A selection alone never grants another provider access to earlier messages.
@MainActor
struct ChatModelSelection {
    let chat: ChatSession
    let pending: Binding<ContextChangeConfirmation?>
    let reportError: (String) -> Void

    func local(_ model: ModelFile) {
        guard chat.catalog.selection != model.id else { return }
        change(to: model.displayName, profile: nil) {
            guard chat.catalog.canUse(model) else { return }
            chat.catalog.selectLocal(model)
        }
    }

    func remote(_ profile: RemoteProfile, provider: UUID) {
        var target = profile
        target.providerID = provider
        if let selected = chat.selectedRemote, selected.providerID == provider, selected.model == profile.model { return }
        change(to: profile.displayName, profile: target) {
            do { try chat.catalog.selectRemote(profile, providerID: provider) }
            catch { reportError(error.localizedDescription) }
        }
    }

    private func change(to name: String, profile: RemoteProfile?, apply: @escaping () -> Void) {
        guard !chat.localGenerationActive else { return }
        let selection = chat.catalog.selectionID
        let newScope = ChatSession.historyScope(for: profile)
        guard chat.hasHistoryToProcess, newScope != chat.currentScope || chat.hasLocalContext else { apply(); return }
        let message = newScope == chat.currentScope
            ? "Новая модель заново прочитает историю этого чата."
            : "Прежние сообщения останутся в чате. Новая модель их не получит и начнёт разговор без предыдущего контекста."
        pending.wrappedValue = ContextChangeConfirmation(message: message, apply: {
            guard !chat.localGenerationActive, chat.catalog.selectionID == selection else { return }
            apply()
        }, title: "Перейти на «\(name)»?")
    }
}

extension ChatSession {
    fileprivate var hasHistoryToProcess: Bool {
        historyAvailable &&
            (!memory.summary.isEmpty || items.dropFirst(memory.start).contains {
                $0.removed != true && (!$0.text.isEmpty || !$0.attachments.isEmpty)
            })
    }

    var hasRetainedContext: Bool {
        currentScope == Self.historyScope(for: selectedRemote) && hasHistoryToProcess
    }

    var hasLocalContext: Bool { selectedRemote == nil && catalog.current != nil && hasRetainedContext }

    var showAdapterChangeAdvice: Bool {
        hasLocalContext && adapters.available.contains { adapters.strength($0.id) > 0 }
    }

    func selectRole(_ id: String, confirmIn pending: Binding<ContextChangeConfirmation?>) {
        guard let role = roles.entries.first(where: { $0.id == id }) else { return }
        ContextChangeConfirmation.request(
            "Из-за смены инструкций модель заново прочитает историю этого чата.",
            when: hasLocalContext && role.instructions != roles.current.instructions, in: pending
        ) { self.roles.select(id) }
    }

    func changeContextLimit(_ requested: Int, confirmIn pending: Binding<ContextChangeConfirmation?>) {
        let next = ContextWindow.limit(requested, maximum: capabilities.maxContext)
        guard next != contextLimit else { return }
        let selection = catalog.selectionID
        let compaction = next < contextLimit && settings.autoCompact &&
            ContextUsage(tokens: usage, limit: next).reachedCompactionThreshold
        let message = hasLocalContext
            ? "После изменения окна модель заново прочитает историю этого чата."
            : "При следующем ответе часть истории может не поместиться в выбранное окно."
        ContextChangeConfirmation.request(
            message + (compaction ? " SuperGem может запросить сводку. Сообщения в чате сохранятся." : ""),
            when: hasLocalContext || (hasRetainedContext && compaction), in: pending
        ) {
            guard self.catalog.selectionID == selection else { return }
            self.settings.contextLimit = requested
        }
    }

    func changeComputeMode(_ mode: DesktopCompute.Mode, for model: ModelFile,
                           confirmIn pending: Binding<ContextChangeConfirmation?>) {
        guard !localGenerationActive, catalog.current?.id == model.id,
              computeModes(for: model).contains(mode), mode != computeMode(for: model) else { return }
        ContextChangeConfirmation.request(
            "Модель загрузится в другом режиме и заново прочитает историю этого чата.",
            when: hasLocalContext, in: pending
        ) { self.setComputeMode(mode, for: model) }
    }

    var remoteRoleChangeAdvice: String? {
        guard hasRetainedContext, selectedRemote != nil else { return nil }
        return "Изменение инструкций текущей роли может сократить повторное использование контекста на сервере."
    }

    var toolChangeAdvice: String? {
        guard hasRetainedContext, modelSupportsTools, selectedRemote?.tools != false else { return nil }
        if selectedRemote != nil {
            return "Новый набор инструментов может сократить повторное использование контекста на сервере."
        }
        return "При изменении набора инструментов модель может заново прочитать историю."
    }

    var modelChangeAdvice: String? {
        guard hasRetainedContext else { return nil }
        if selectedRemote != nil {
            return "После отправки через другую облачную или локальную модель контекст начнётся с нового сообщения. Предыдущие сообщения останутся в чате."
        }
        return "Другая модель на Mac заново прочитает историю. При переходе в облако контекст начнётся с нового сообщения."
    }
}
