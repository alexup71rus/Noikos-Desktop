import AppKit
import Combine

struct ScreenCommentSettings: Codable, Equatable {
    static let standardPrompt = "Опирайся на то, что мы обсуждали. Замечай детали, которые происходят на экране и при необходимости комментируй. Если нечего добавить, лучше промолчи."
    fileprivate static let previousPrompt = "Опирайся на то, что мы обсуждали. Замечай детали, которые помогают с моей задачей. Если нечего добавить, лучше промолчи."
    var enabled = false
    var requestsOnly: Bool?
    var duration = 180
    var minimum = 30
    var maximum = 60
    var prompt = standardPrompt

    var effectivePrompt: String {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? Self.standardPrompt : text
    }

    var modeTitle: String {
        requestsOnly == true ? "Только по просьбе" : "По просьбе и автоматически"
    }

    mutating func normalize() {
        duration = min(600, max(15, duration))
        minimum = min(duration, max(15, minimum))
        maximum = min(duration, max(minimum, maximum))
        prompt = String(prompt.prefix(1200))
    }
}

/// A successful push-to-talk reply opens a bounded window. Only preferences survive a restart.
/// The observation timer, pending capture and model request belong to the same cancellable task.
@MainActor
final class ScreenCommentary: ObservableObject {
    struct Frame {
        let jpeg: Data
        var fingerprint: ScreenFingerprint?
        let isCurrent: @MainActor () -> Bool
    }

    struct Environment {
        var authorized: @MainActor () -> Bool = { ScreenSnapshot.authorized }
        var pinWindow: @MainActor () -> @MainActor () throws -> Void = { ScreenSnapshot.pinWindow() }
        var capture: @MainActor () async throws -> Frame = {
            let frame = try await ScreenSnapshot.captureCurrent()
            return Frame(jpeg: frame.jpeg, fingerprint: frame.fingerprint, isCurrent: { frame.isCurrent })
        }
        var now: @MainActor () -> Date = Date.init
        var sleep: @MainActor (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    }

    enum State: Equatable {
        case off, waiting, checking, paused, failed
        var active: Bool { self == .waiting || self == .checking }
        var title: String {
            switch self {
            case .off: "По кнопке"
            case .waiting: "Жду паузы в разговоре"
            case .checking: "Смотрю на окно"
            case .paused: "На паузе"
            case .failed: "Не удалось получить комментарий"
            }
        }
    }

    private static let key = "companion.screenComments"
    private let defaults: UserDefaults
    private let environment: Environment
    private weak var workspace: DesktopWorkspace?
    private weak var dialogue: VoiceDialogue?
    private var observations = Set<AnyCancellable>()
    private var timer: Task<Void, Never>?
    private var inspection: Task<Void, Never>?
    private var pauseTimer: Task<Void, Never>?
    private var generation = UUID()
    private var selection = ""
    private var pending = false
    private var pinnedWindow: (@MainActor () throws -> Void)?
    private var expires: Date?
    private var lastFrame: Int?
    private var lastFingerprint: ScreenFingerprint?
    private var failures = 0

    var companionVisible = false {
        didSet { if !companionVisible { stop() } }
    }
    @Published private(set) var settings: ScreenCommentSettings
    @Published private(set) var state: State = .off
    @Published private(set) var pauseUntil: Date?
    @Published private(set) var lastCheck: String?
    @Published private(set) var nextCheck: Date?
    @Published private(set) var hasAccess = false

    // The preference survives a restart. A running timer and the system
    // permission are independent of it and must never drive the switch.
    var enabled: Bool {
        get { settings.enabled }
        set { update { $0.enabled = newValue } }
    }

    func refreshAccess() {
        let current = enabled && authorized
        guard current != hasAccess else { return }
        hasAccess = current
        if !current && enabled {
            stop()
            record(ScreenSnapshot.Skip.unauthorized.status)
        } else if current {
            lastCheck = nil
        }
    }

    var checkStatus: String? {
        if state == .checking { return "Проверяю активное окно…" }
        if let nextCheck {
            return "Проверю окно в " + nextCheck.formatted(date: .omitted, time: .standard)
        }
        return lastCheck
    }

    private func record(_ detail: String) {
        lastCheck = environment.now().formatted(date: .omitted, time: .standard) + " · " + detail
    }

    func pinForRequest(in workspace: DesktopWorkspace) {
        pinnedWindow = nil
        guard settings.enabled, companionVisible, workspace.chat.capabilities.vision, workspace.chat.screenTransportAllowed,
              workspace.chat.toolsEnabled, workspace.chat.modelSupportsTools, authorized else { return }
        pinnedWindow = environment.pinWindow()
    }

    init(defaults: UserDefaults, environment: Environment = .init()) {
        self.defaults = defaults
        self.environment = environment
        var saved = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(ScreenCommentSettings.self, from: $0) } ?? .init()
        saved.normalize()
        // Earlier versions stored the built-in prompt even if only timings changed.
        if saved.prompt == ScreenCommentSettings.previousPrompt {
            saved.prompt = ScreenCommentSettings.standardPrompt
            defaults.set(try? JSONEncoder().encode(saved), forKey: Self.key)
        }
        settings = saved
        hasAccess = saved.enabled && environment.authorized()
    }

    deinit { timer?.cancel(); pauseTimer?.cancel(); inspection?.cancel() }

    func update(_ change: (inout ScreenCommentSettings) -> Void) {
        var next = settings
        change(&next)
        next.normalize()
        guard next != settings else { return }
        let changedEnabled = next.enabled != settings.enabled
        settings = next
        defaults.set(try? JSONEncoder().encode(next), forKey: Self.key)
        if !next.enabled || next.requestsOnly == true { clearPause() }
        lastCheck = nil
        stop()
        if changedEnabled { refreshAccess() }
    }

    var isPaused: Bool { pauseUntil.map { $0 > environment.now() } == true }
    var authorized: Bool { environment.authorized() }

    private var eligible: Bool {
        guard settings.enabled, companionVisible, let dialogue, dialogue.enabled, !dialogue.usesGPTLive,
              let workspace, workspace.models.selectionID == selection, workspace.models.hasSelection,
              !workspace.models.checkingModel, workspace.chat.capabilities.vision,
              workspace.chat.screenTransportAllowed else { return false }
        return authorized
    }

    func prepareTurn(in workspace: DesktopWorkspace, dialogue: VoiceDialogue) -> ScreenCommentControl? {
        let pin = pinnedWindow
        stop()
        guard settings.enabled, !dialogue.automatic else { return nil }
        refreshAccess()
        self.workspace = workspace
        self.dialogue = dialogue
        selection = workspace.models.selectionID
        guard eligible else {
            guard companionVisible, workspace.chat.capabilities.vision, workspace.chat.screenTransportAllowed,
                  !authorized else { return nil }
            record(ScreenSnapshot.Skip.unauthorized.status)
            // Only explain a missing permission if the user really asked to look.
            // This turn can never capture, even if access is granted while it runs.
            var denied = ScreenCommentControl(isPaused: isPaused) { _ in false }
            denied.automatic = false
            denied.inspect = { throw ScreenSnapshot.Skip.unauthorized }
            return denied
        }
        pending = true
        let id = generation
        workspace.models.selectionChanged.merge(with: workspace.models.localModelChanged)
            .sink { [weak self] in self?.stop() }.store(in: &observations)
        workspace.$switching.merge(with: workspace.$changingMessage, workspace.$reading)
            .filter { $0 }.sink { [weak self] _ in self?.stop() }.store(in: &observations)
        var control = ScreenCommentControl(isPaused: isPaused) { [weak self] minutes in
            guard let self, self.generation == id, self.pending, self.eligible else { return false }
            self.setPause(minutes)
            return true
        }
        control.language = dialogue.choice.language
        control.isCurrent = { [weak self] in self?.generation == id && self?.pending == true && self?.eligible == true }
        control.automatic = settings.requestsOnly != true
        if let pin {
            control.trackInspection = { [weak self] task in
                guard let self, self.generation == id else { return }
                self.inspection = task
            }
            control.windowChanged = { [weak self] in
                guard let self, self.generation == id else { return }
                self.pending = false
                self.record(ScreenSnapshot.Skip.contextChanged.status)
            }
            control.inspect = { [weak self] in
                guard let self, self.generation == id, self.pending, self.eligible else { throw ScreenSnapshot.Skip.contextChanged }
                let frame: Frame
                do {
                    try pin()
                    frame = try await self.environment.capture()
                    try Task.checkCancellation()
                    try pin()
                    guard self.generation == id, self.eligible, frame.isCurrent() else { throw ScreenSnapshot.Skip.contextChanged }
                } catch {
                    // Don't start observing a different window after speaking the error.
                    if self.generation == id {
                        self.pending = false
                        self.record((error as? ScreenSnapshot.Skip)?.status ?? "Не удалось получить снимок")
                    }
                    throw error
                }
                self.lastFrame = frame.jpeg.hashValue
                self.lastFingerprint = frame.fingerprint
                self.record("Снимок по вашей просьбе")
                return Frame(jpeg: frame.jpeg, fingerprint: frame.fingerprint) { [weak self] in
                    self?.generation == id && self?.eligible == true && frame.isCurrent()
                }
            }
        }
        return control
    }

    func replyFinished() {
        guard pending, settings.requestsOnly != true, eligible, let workspace, let last = workspace.chat.items.last,
              !last.user, last.problem == nil, !last.failedToolResponse, last.interruption == nil,
              last.screenComment != true, workspace.chat.canCommentOnScreen else { stop(); return }
        pending = false
        expires = environment.now().addingTimeInterval(Double(settings.duration))
        let chat = workspace.chat
        chat.$busy.filter { $0 }.sink { [weak self] _ in self?.stop() }.store(in: &observations)
        chat.$draft.dropFirst().sink { [weak self] _ in self?.stop() }.store(in: &observations)
        chat.$attachments.dropFirst().sink { [weak self] _ in self?.stop() }.store(in: &observations)
        chat.$items.filter(\.isEmpty).sink { [weak self] _ in self?.stop() }.store(in: &observations)
        workspace.roles.$selection.dropFirst().sink { [weak self] _ in self?.stop() }.store(in: &observations)
        schedule()
    }

    func stop() {
        generation = UUID()
        pending = false
        pinnedWindow = nil
        nextCheck = nil
        expires = nil
        inspection?.cancel()
        inspection = nil
        timer?.cancel()
        timer = nil
        observations.removeAll()
        lastFrame = nil
        lastFingerprint = nil
        failures = 0
        state = isPaused ? .paused : .off
        dialogue?.stopScreenSpeech()
    }

    private func clearPause() {
        pauseTimer?.cancel()
        pauseTimer = nil
        pauseUntil = nil
    }

    func setPause(_ minutes: Int) {
        guard settings.enabled, settings.requestsOnly != true, (0...1440).contains(minutes) else { return }
        clearPause()
        if minutes > 0 {
            let duration = Double(minutes * 60)
            pauseUntil = environment.now().addingTimeInterval(duration)
            pauseTimer = Task { [weak self, environment] in
                do { try await environment.sleep(duration) } catch { return }
                if !Task.isCancelled { self?.setPause(0) }
            }
        }
        timer?.cancel()
        timer = nil
        nextCheck = nil
        dialogue?.stopScreenSpeech()
        if expires != nil { schedule() }
        else { state = minutes > 0 ? .paused : .off }
    }

    private func schedule() {
        guard let expires, eligible else { stop(); return }
        let remaining = expires.timeIntervalSince(environment.now())
        guard remaining >= Double(settings.minimum) - 0.05 else { stop(); return }
        if isPaused { state = .paused; return }
        state = .waiting
        let upper = min(settings.maximum, max(settings.minimum, Int((remaining + 0.05).rounded(.down))))
        let delay = Int.random(in: settings.minimum...upper)
        nextCheck = environment.now().addingTimeInterval(Double(delay))
        generation = UUID()
        let id = generation
        timer = Task(priority: .utility) { [weak self, environment] in
            do { try await environment.sleep(Double(delay)) } catch { return }
            guard !Task.isCancelled, let self, self.generation == id else { return }
            await self.observe(id)
        }
    }

    private var available: Bool {
        guard !Task.isCancelled, eligible, !isPaused, let workspace, let dialogue,
              !dialogue.active, !dialogue.previewing, !workspace.blocked, workspace.chat.canCommentOnScreen else { return false }
        return true
    }

    private func observe(_ id: UUID) async {
        refreshAccess()
        guard generation == id else { return }
        guard let expires, environment.now().timeIntervalSince(expires) < 0.5,
              available, let workspace, let dialogue else { stop(); return }
        let chat = workspace.chat
        nextCheck = nil
        state = .checking
        let timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            guard let self, self.generation == id, self.state == .checking else { return }
            self.stop()
            self.record("Модель не ответила за минуту")
            self.state = .failed
        }
        defer { timeout.cancel() }
        do {
            let frame = try await environment.capture()
            try Task.checkCancellation()
            guard available, workspace.chat === chat, frame.isCurrent() else { throw ScreenSnapshot.Skip.contextChanged }
            let hash = frame.jpeg.hashValue
            let unchanged = lastFingerprint.flatMap { frame.fingerprint?.resembles($0) } ?? (lastFrame == hash)
            if frame.fingerprint?.isUniform == true {
                record("В окне нет видимых деталей")
            } else if !unchanged {
                let result = try await chat.describeWindow(frame.jpeg, prompt: settings.effectivePrompt, language: dialogue.choice.language)
                try Task.checkCancellation()
                guard available, workspace.chat === chat, frame.isCurrent() else { throw ScreenSnapshot.Skip.contextChanged }
                lastFrame = hash
                lastFingerprint = frame.fingerprint
                failures = 0
                record(result.status)
                if let comment = result.comment {
                    chat.appendScreenComment(comment)
                    timer = nil
                    state = .waiting
                    dialogue.speakScreenComment(comment, in: workspace)
                    return
                }
            } else { record("В окне почти ничего не изменилось") }
        } catch is CancellationError {
            if !Task.isCancelled && generation == id { stop() }
            return
        } catch let skip as ScreenSnapshot.Skip {
            guard !Task.isCancelled, generation == id else { return }
            record(skip.status)
        } catch {
            guard !Task.isCancelled, generation == id else { return }
            failures += 1
            record("Не удалось обработать снимок")
            if failures >= 2 { stop(); state = .failed; return }
        }
        if !Task.isCancelled && generation == id { schedule() }
    }

    func speechFinished() {
        if expires != nil { schedule() }
    }
}
