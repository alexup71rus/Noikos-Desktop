import Combine
import Foundation
import OSLog

/// Owns the one background operation on the shared local model. It is not a
/// chat turn: the composer, voice shortcut and chat switcher remain available.
@MainActor
final class HistoryMaintenance {
    private static let log = Logger(subsystem: "SuperGemDesktop", category: "History")
    private weak var workspace: DesktopWorkspace?
    private var subscriptions = Set<AnyCancellable>()
    private var task: Task<Void, Never>?
    private var ticket = 0
    private var running: Trigger?
    private var waitingForVoiceInput = false
    private var suspendedForVoice: Trigger?

    enum Trigger { case opened, answered, observation }

    func observe(_ workspace: DesktopWorkspace) {
        waitingForVoiceInput = false
        interrupt()
        subscriptions.removeAll()
        self.workspace = workspace
        let memory = workspace.modelMemory
        let chat = workspace.chat
        guard workspace.engine is any LocalHistoryPreparing else { return }

        // Cache size notifications aren't a new load. Revisit the active chat
        // once on activation, and when its own weights become available.
        memory.$state.map { state -> WeightTarget? in
            if case .ready(let key, _) = state { return key }
            return nil
        }.removeDuplicates().sink { [weak self] key in
            if key == nil { self?.interrupt() }
            else { self?.schedule(.opened) }
        }.store(in: &subscriptions)
        memory.releasing.sink { [weak self] in self?.interrupt() }.store(in: &subscriptions)
        memory.$target.dropFirst().sink { [weak self] _ in self?.interrupt() }.store(in: &subscriptions)
        memory.$preloadEnabled.combineLatest(memory.$preloadHistoryEnabled).dropFirst()
            .sink { [weak self] load, history in
                guard let self else { return }
                if load && history {
                    if running == nil { schedule(.opened) }
                } else if workspaceIsPriming || (running == .opened && self.workspace?.chat.compactingHistory == false) {
                    // This switch only controls prefill. A pending recap has
                    // its own setting and must still finish.
                    interrupt()
                }
            }.store(in: &subscriptions)
        chat.$busy.removeDuplicates().dropFirst().sink { [weak self] busy in
            if busy {
                self?.waitingForVoiceInput = false
                self?.interrupt(prioritizingInput: true)
            } else { self?.schedule(.answered) }
        }.store(in: &subscriptions)
        chat.$settings.map { [weak chat] value in
            (value.effectiveLimit(chat?.capabilities ?? .init()), value.autoCompact, value.thinking)
        }
            .removeDuplicates(by: ==).dropFirst().sink { [weak self] _ in
                self?.schedule(.opened)
            }.store(in: &subscriptions)
        // A renamed role has the same prompt. Sampling settings and edits to
        // other roles must leave an in-flight prefill or summary undisturbed.
        chat.roles.$entries.combineLatest(chat.roles.$defaultID, chat.roles.$selection)
            .map { entries, fallback, selected in
                entries.first { $0.id == (selected ?? fallback) }?.instructions
                    ?? entries.first { $0.id == fallback }?.instructions ?? AssistantRole.standard.instructions
            }
            .removeDuplicates().dropFirst().sink { [weak self] _ in
                self?.schedule(.opened)
            }.store(in: &subscriptions)
        let sources = chat.hub.$webEnabled.combineLatest(chat.hub.$kiwixEnabled, chat.hub.$factsEnabled, chat.hub.$libraryEnabled)
        chat.$toolsEnabled.combineLatest(sources, chat.hub.$mcpEnabled)
            .map { enabled, sources, mcp in enabled ? [sources.0, sources.1, sources.2, sources.3, mcp] : [] }
            .removeDuplicates().dropFirst().sink { [weak self] _ in
                self?.schedule(.opened)
            }.store(in: &subscriptions)
        chat.adapters.selectionChanged
            .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
            .sink { [weak self] in self?.schedule(.opened) }.store(in: &subscriptions)
        workspace.$switching.dropFirst().filter { $0 }
            .sink { [weak self] _ in self?.interrupt() }.store(in: &subscriptions)
        workspace.$changingMessage.dropFirst().sink { [weak self] changing in
            if changing { self?.interrupt() }
            else { self?.schedule(.opened) }
        }.store(in: &subscriptions)
        chat.interruptHistory.sink { [weak self] in self?.interrupt() }.store(in: &subscriptions)
    }

    func commentAdded() { schedule(.observation) }

    func voiceBegan() {
        let prior = running ?? suspendedForVoice
        interrupt(prioritizingInput: true)
        waitingForVoiceInput = true
        suspendedForVoice = prior
    }

    func voiceEnded() {
        // A submitted turn already superseded the job via $busy. Empty input
        // or a cancelled recording should not abandon it for the rest of the session.
        waitingForVoiceInput = false
        if let prior = suspendedForVoice { schedule(prior) }
    }

    func waitBeforeAutomaticCapture() async {
        // Wait for the shared engine before taking the frame, never with an
        // old screenshot in the queue. An actual request preempts the job.
        await task?.value
    }

    private var workspaceIsPriming: Bool { workspace?.modelMemory.historyPreparationProgress != nil }

    func interrupt(prioritizingInput: Bool = false) {
        suspendedForVoice = nil
        task?.cancel()
        finish(prioritizingInput: prioritizingInput)
    }

    private func finish(prioritizingInput: Bool = false) {
        ticket &+= 1
        task = nil
        running = nil
        workspace?.chat.endHistoryWork(prioritizingInput: prioritizingInput)
        if workspaceIsPriming { workspace?.modelMemory.historyPreparationProgress = nil }
    }

    private func schedule(_ trigger: Trigger) {
        // Settings and model-ready notifications can arrive during capture.
        // Read their latest values once, only if the recording ends without a turn.
        if waitingForVoiceInput {
            suspendedForVoice = trigger
            return
        }
        interrupt()
        let id = ticket
        running = trigger
        // Published properties notify just before assignment. Defer the snapshot
        // to the next main turn, including installation of the voice controller.
        task = Task(priority: .utility) { [weak self] in
            guard let self, id == ticket, let workspace, !Task.isCancelled else { return }
            defer { if id == ticket { finish() } }
            let memory = workspace.modelMemory
            let chat = workspace.chat
            guard memory.isLoaded, !workspace.switching, !workspace.changingMessage else { return }
            if trigger == .opened && !memory.shouldPrepareHistory { return }
            if trigger == .observation && !memory.shouldPrepareHistory && !chat.settings.autoCompact { return }
            if trigger == .answered {
                guard chat.settings.autoCompact, let last = chat.items.last, last.problem == nil,
                      !last.failedToolResponse, last.interruption == nil,
                      ContextUsage(tokens: chat.usage, limit: chat.contextLimit).reachedCompactionThreshold else { return }
            }
            do {
                try await chat.maintainLocalHistory(screen: workspace.screenComments, trigger: trigger, modelMemory: memory) { [weak self] done, total in
                    Task { @MainActor in
                        guard let self, self.ticket == id, total > 0 else { return }
                        self.workspace?.modelMemory.historyPreparationProgress = Double(done) / Double(total)
                    }
                }
            } catch is CancellationError {
                // Foreground work and user-initiated changes always win.
            } catch {
                Self.log.notice("Background history preparation stopped before completion")
            }
        }
    }

    deinit { task?.cancel() }
}
