import Combine
import Foundation

/// One opt-in session per chat. The timer never owns a chat turn or a microphone.
@MainActor
final class ScreenCommentary: ObservableObject {
    private weak var viewing: ScreenViewing?
    private weak var workspace: DesktopWorkspace?
    private weak var dialogue: VoiceDialogue?
    let chatID: UUID
    private(set) var target: ScreenViewing.Target
    private var pauseBeforeBrowsing: Pause?
    private let environment: ScreenViewing.Environment
    private let config = ScreenRequestDefaults.current.comments
    private var observers = Set<AnyCancellable>()
    private var timer: Task<Void, Never>?
    private var work: Task<Void, Never>?
    private var previous: ScreenFrameSignature?
    enum Pause: Equatable {
        case browsingHistory
        case waitingForReply
        case skipLimit
        case failed(String)

        var title: String {
            switch self {
            case .browsingHistory: "Пауза до возврата в исходный чат"
            case .waitingForReply: "Пауза до вашего сообщения"
            case .skipLimit: "Лимит пропусков · пауза до вашего сообщения"
            case .failed(let reason): reason
            }
        }
    }

    private var unanswered = 0
    private var skipped = 0
    @Published private(set) var pause: Pause?
    var failure: String? {
        if case .failed(let message) = pause { return message }
        return nil
    }
    @Published private(set) var warning: String?
    @Published private(set) var lastCheck: String?

    private func checked(_ result: String) {
        lastCheck = Date.now.formatted(date: .omitted, time: .standard) + " · " + result
    }

    init(viewing: ScreenViewing, workspace: DesktopWorkspace, dialogue: VoiceDialogue,
         target: ScreenViewing.Target, environment: ScreenViewing.Environment) {
        self.viewing = viewing
        self.workspace = workspace
        self.dialogue = dialogue
        self.chatID = workspace.tab.id
        self.target = target
        self.environment = environment
    }

    func suspendForHistory() {
        guard pause != .browsingHistory else { return }
        pauseBeforeBrowsing = pause
        pauseChecks(.browsingHistory)
        observers.removeAll()
        interrupt()
    }

    func resumeAfterHistory() {
        guard pause == .browsingHistory, let workspace, let viewing, viewing.comments === self,
              workspace.tab.id == chatID, !workspace.switching, !workspace.chat.loadingHistory else { return }
        let current = viewing.target(for: workspace.chat)
        // Restoring a chat constructs a new ChatSession. Rebind only to its
        // original model and capture scope, never to the chat just browsed.
        guard current.selection == target.selection, current.provider == target.provider,
              current.projector == target.projector, current.scope == target.scope,
              workspace.chat.historyAvailable, viewing.permitsSharing(with: current) else {
            viewing.endComments()
            return
        }
        target = current
        pause = pauseBeforeBrowsing
        pauseBeforeBrowsing = nil
        start(preload: false)
    }

    func start(preload: Bool = true) {
        guard let workspace, let dialogue else { return }
        let chat = workspace.chat
        // Both voice and keyboard submissions emit this event after validation.
        // A draft, an empty microphone session or an answer from the model does not.
        chat.messageSent.sink { [weak self] _ in
            guard let self else { return }
            self.unanswered = 0
            self.skipped = 0
            if self.pause == .waitingForReply || self.pause == .skipLimit {
                self.pause = nil
                self.reschedule()
            }
        }.store(in: &observers)
        chat.$busy.merge(with: workspace.$reading, workspace.$changingMessage, chat.$compactingHistory)
            .filter { $0 }.sink { [weak self] _ in self?.interrupt() }.store(in: &observers)
        dialogue.$stage.map { $0 != .off }.merge(with: dialogue.$previewing, dialogue.$preparingPreview)
            .filter { $0 }.sink { [weak self] _ in self?.interrupt() }.store(in: &observers)
        if chat.conversationRemote == nil {
            workspace.modelMemory.releasing.sink { [weak self] in self?.viewing?.endComments() }
                .store(in: &observers)
            // Opting in is a foreground request. Warm once, never reload on a timer.
            if preload, !workspace.blocked, !dialogue.active, let engine = workspace.engine as? any ModelWeightManaging,
               let weights = chat.conversationWeightTarget, !resident(weights, workspace) {
                work = Task(priority: .utility) { [weak self] in
                    defer { self?.work = nil }
                    guard !Task.isCancelled else { return }
                    await engine.preload(weights)
                }
            }
        }
        reschedule()
    }

    func reschedule() {
        timer?.cancel()
        guard pause == nil, let interval = viewing?.commentInterval else { return }
        let wait = environment.waitForCheck
        timer = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                do { try await wait(Int.random(in: interval)) } catch { return }
                guard !Task.isCancelled, let self, self.viewing?.comments === self else { return }
                self.check()
            }
        }
    }

    func stop() {
        timer?.cancel()
        timer = nil
        observers.removeAll()
        interrupt()
        previous = nil
    }

    func interrupt() {
        work?.cancel()
        dialogue?.stopScreenComment()
    }

    func promptChanged() {
        interrupt()
        previous = nil
        warning = nil
    }

    func retry() {
        guard failure != nil, viewing?.comments === self else { return }
        pause = nil
        reschedule()
        check()
    }

    private func pauseChecks(_ reason: Pause) {
        // The last spoken comment can finish. Keep the opt-in and its observers.
        timer?.cancel()
        timer = nil
        pause = reason
    }

    private func resident(_ weights: WeightTarget, _ workspace: DesktopWorkspace) -> Bool {
        guard case .ready(let loaded, _) = workspace.modelMemory.state else { return false }
        return loaded == weights
    }

    private var available: Bool {
        guard !Task.isCancelled, let viewing, viewing.comments === self, !viewing.dictating, let workspace, let dialogue,
              !workspace.blocked, !workspace.historyMaintenance.active, !dialogue.active, !dialogue.previewing,
              !dialogue.preparingPreview, !dialogue.speakingScreenComment, workspace.chat.historyAvailable,
              workspace.chat.approval == nil, !workspace.chat.compactingHistory else { return false }
        guard environment.idleSeconds() < Double(config.idleSeconds) else {
            lastCheck = "Пауза до возвращения за Mac"
            return false
        }
        guard viewing.permitsSharing(with: target) else {
            viewing.endComments()
            return false
        }
        if workspace.chat.conversationRemote == nil, workspace.engine is any ModelWeightManaging {
            guard let weights = workspace.chat.conversationWeightTarget, resident(weights, workspace) else {
                warning = "Пауза до загрузки модели"
                return false
            }
        }
        return true
    }

    @discardableResult
    func check() -> Task<Void, Never>? {
        guard work == nil, pause == nil, available else { return nil }
        warning = nil
        work = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            defer { self.work = nil }
            await checkWithRetries()
        }
        return work
    }

    // Keep ownership of the whole cycle, including the delay. A short regular
    // interval cannot start a second request or reset the retry budget.
    private func checkWithRetries() async {
        var sameFocus: @MainActor () -> Bool = { true }
        for number in 1...config.maximumAttempts {
            guard available, sameFocus() else { return }
            let attempt = Task { try await self.observe { sameFocus = $0 } }
            let timeout = Task { [wait = environment.waitForTimeout, seconds = config.timeoutSeconds] in
                do { try await wait(seconds) } catch { return }
                if !Task.isCancelled { attempt.cancel() }
            }
            let result = await withTaskCancellationHandler {
                await attempt.result
            } onCancel: { attempt.cancel() }
            timeout.cancel()
            guard !Task.isCancelled, available, sameFocus() else { return }
            let message: String
            if attempt.isCancelled {
                message = "Модель не успела ответить"
            } else {
                guard case .failure(let error) = result, !(error is CancellationError) else { return }
                if let skip = error as? ScreenSnapshot.Skip {
                    switch skip {
                    case .noWindow: checked("Нет активного окна")
                    case .noDisplay: checked("Дисплей недоступен")
                    case .interrupted, .unauthorized: break
                    }
                    return
                }
                message = Self.failureMessage(error)
            }
            guard number < config.maximumAttempts else {
                pauseChecks(.failed(message))
                return
            }
            do { try await environment.waitForRetry(config.errorRetrySeconds) } catch { return }
        }
    }

    private static func failureMessage(_ error: Error) -> String {
        if let network = error as? URLError {
            switch network.code {
            case .notConnectedToInternet: return "Нет подключения к интернету"
            case .timedOut: return "Сервер не успел ответить"
            default: return "Нет связи с сервером"
            }
        }
        if error is ScreenSnapshot.Failure { return "Не удалось подготовить снимок" }
        // Only use our own short messages in the menu, never raw server responses or URLs.
        if let message = (error as? NoikosError)?.message.split(separator: ".").first,
           !message.isEmpty, message.count <= 55, !message.contains("/"), !message.contains("\n") {
            return String(message)
        }
        return "Не удалось получить комментарий"
    }

    private func observe(onCapture: (@escaping @MainActor () -> Bool) -> Void) async throws {
        guard available, let workspace, let dialogue, let viewing else { return }
        let frame = try await environment.prepare(target.scope)(.comment)
        onCapture(frame.accessValid)
        guard available, frame.accessValid(), let signature = frame.signature else { return }
        guard signature.differs(from: previous) else {
            checked("Кадр без изменений")
            return
        }
        let chat = workspace.chat
        let text = chat.conversationRemote == nil
            ? await ScreenTextHint.read(frame.jpeg, timeout: .seconds(ScreenRequestDefaults.current.look.recognizedTextTimeoutSeconds))
            : []
        guard available, frame.accessValid() else { return }
        let result = try await chat.screenComment(jpeg: frame.jpeg, prompt: viewing.commentPrompt,
            language: dialogue.choice.language, recognizedText: text)
        guard available, frame.accessValid() else { return }
        warning = nil
        guard let result else {
            previous = signature
            // The model answered, even when it chose silence or repeated itself.
            // Idle, unchanged and failed checks never reach this point.
            skipped += 1
            checked("Без комментария · \(skipped)/\(config.skipLimit)")
            if skipped >= config.skipLimit { pauseChecks(.skipLimit) }
            return
        }
        let valid = frame.accessValid
        var spoken = ""
        dialogue.speakScreenComment(result, stillRelevant: { [weak self] in
            guard let self, let viewing = self.viewing, viewing.comments === self,
                  self.workspace?.blocked == false, viewing.permitsSharing(with: self.target) else { return false }
            return valid()
        }, onPlayback: { [weak self, weak chat] page in
            guard let self, let chat, self.viewing?.comments === self, self.workspace?.chat === chat else { return }
            // A comment may span multiple sentences. Record just the captions that started.
            let prefix = spoken
            spoken = prefix.isEmpty ? page : prefix + " " + page
            if prefix.isEmpty {
                self.previous = signature
                self.unanswered += 1
                self.checked("Комментарий озвучен · \(self.unanswered)/\(self.config.unansweredLimit)")
                if self.unanswered >= self.config.unansweredLimit { self.pauseChecks(.waitingForReply) }
            }
            chat.rememberSpokenComment(spoken, replacing: prefix.isEmpty ? nil : prefix)
        }, onFailure: { [weak self] in
            guard let self, self.viewing?.comments === self else { return }
            self.warning = "Не удалось озвучить комментарий"
        })
    }

    deinit {
        timer?.cancel()
        work?.cancel()
    }
}
