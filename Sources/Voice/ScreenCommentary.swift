import AppKit
import Combine

struct ScreenCommentSettings: Codable, Equatable {
    static let standardPrompt = ScreenCommentDefaults.current.settings.prompt
    fileprivate static let previousPrompt = ScreenCommentDefaults.current.settings.previousPrompt
    var enabled = ScreenCommentDefaults.current.settings.enabled
    var requestsOnly: Bool?
    var highDetailOnMac: Bool?
    // Both routes use the same display by default. Keep a narrower area
    // only when the user has explicitly selected it in preferences.
    private var onDemand: ScreenScope?
    private var scheduled: ScreenScope?
    var requestScope: ScreenScope {
        get { onDemand ?? ScreenCommentDefaults.current.settings.scope }
        set { onDemand = newValue }
    }
    var automaticScope: ScreenScope {
        get { scheduled ?? ScreenCommentDefaults.current.settings.scope }
        set { scheduled = newValue }
    }
    var minimum = ScreenCommentDefaults.current.settings.minimumIntervalSeconds
    var maximum = ScreenCommentDefaults.current.settings.maximumIntervalSeconds
    var prompt = standardPrompt

    var effectivePrompt: String {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? Self.standardPrompt : text
    }

    var modeTitle: String {
        requestsOnly == true ? "Только по просьбе" : "По просьбе и автоматически"
    }

    // Background observations always use the compact automatic profile to save
    // vision tokens and prefill time; explicit requests keep higher detail.
    func captureProfile(remote: Bool, automatic: Bool) -> ScreenSnapshot.Purpose {
        if automatic { return .automatic }
        if remote { return .request }
        return highDetailOnMac == true ? .request : .localRequest
    }

    mutating func normalize() {
        let limits = ScreenCommentDefaults.current.settings
        minimum = min(limits.intervalCeiling, max(limits.intervalFloor, minimum))
        maximum = min(limits.intervalCeiling, max(minimum, maximum))
        prompt = String(prompt.prefix(limits.promptLimit))
    }
}

/// Automatic checks follow the saved switch. A voice-requested pause has its own deadline.
@MainActor
final class ScreenCommentary: ObservableObject {
    typealias Frame = ScreenSnapshot.Result

    struct Environment {
        var authorized: @MainActor () -> Bool = { ScreenSnapshot.authorized }
        var prepare: @MainActor (ScreenScope) -> ScreenSnapshot.Capture = { ScreenSnapshot.prepare($0) }
        var now: @MainActor () -> Date = Date.init
        var idleSeconds: @MainActor () -> TimeInterval = { ScreenSnapshot.userIdleSeconds }
        var sleep: @MainActor (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    }

    enum State: Equatable {
        case off, waiting, checking, paused
        var active: Bool { self == .waiting || self == .checking }
        var title: String {
            switch self {
            case .off: "Проверки не идут"
            case .waiting: "Жду следующей проверки"
            case .checking: "Проверяю экран"
            case .paused: "На паузе"
            }
        }
    }

    private static let key = "companion.screenComments"
    private static let pauseKey = "companion.screenComments.pauseUntil"
    private let defaults: UserDefaults
    private let environment: Environment
    private weak var workspace: DesktopWorkspace?
    private weak var dialogue: VoiceDialogue?
    private var connections = Set<AnyCancellable>()
    private var observations = Set<AnyCancellable>()
    private var timer: Task<Void, Never>?
    private var inspection: Task<Void, Never>?
    private var pauseTimer: Task<Void, Never>?
    private var generation = UUID()
    private struct Target: Equatable {
        let selection: String
        let provider: UUID?
        let projector: String?

        @MainActor init(_ models: ModelCatalog) {
            selection = models.selectionID
            provider = models.isRemote ? models.remoteProfile.providerSession : nil
            projector = models.current?.projector?.sha256
        }
    }
    private var target: Target?
    private var pending = false
    private var pinnedCapture: ScreenSnapshot.Capture?
    private var lastObservedFrame: ScreenFrameSignature?

    var companionVisible = false {
        didSet {
            guard companionVisible != oldValue else { return }
            if companionVisible { resumeIfNeeded() } else { stop() }
        }
    }
    var canObserve = true {
        didSet {
            guard canObserve != oldValue else { return }
            if canObserve { resumeIfNeeded() } else { stop() }
        }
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
            resumeIfNeeded()
        }
    }

    var checkStatus: String? {
        if state == .checking { return settings.automaticScope == .display ? "Проверяю экран…" : "Проверяю активное окно…" }
        if let nextCheck {
            return (settings.automaticScope == .display ? "Проверю экран в " : "Проверю окно в ") + nextCheck.formatted(date: .omitted, time: .standard)
        }
        return lastCheck
    }

    private func record(_ detail: String) {
        lastCheck = environment.now().formatted(date: .omitted, time: .standard) + " · " + detail
    }

    // Current capability only. Never put the user's observation prompt or a capture
    // closure in ordinary text chat, a saved role or a conversation summary.
    func context(for chat: ChatSession, spoken: Bool) -> String {
        let config = ScreenCommentDefaults.current.context
        guard let dialogue, dialogue.enabled else { return config.voiceOff }
        if dialogue.usesGPTLive {
            let live = dialogue.liveScreen
            return config.otherProvider + "\n" + (live.enabled ? (live.hasAccess ? config.liveAvailable : config.permission) : config.liveOff)
        }
        guard settings.enabled else { return config.off }
        guard chat.capabilities.vision else { return config.noVision }
        guard chat.screenTransportAllowed else { return config.transport }
        guard authorized else { return config.permission }
        guard canObserve else { return config.unavailable }
        var lines = [DefaultResources.render(config.available, ["scope": config.area(settings.requestScope)])]
        if !spoken { lines.append(config.chat) }
        if settings.requestsOnly != true && companionVisible {
            lines.append(isPaused ? config.paused : DefaultResources.render(config.automatic, ["scope": config.area(settings.automaticScope)]))
        }
        return lines.joined(separator: "\n")
    }

    func pinForRequest(in workspace: DesktopWorkspace) {
        pinnedCapture = nil
        guard settings.enabled, canObserve, workspace.chat.capabilities.vision,
              workspace.chat.screenTransportAllowed, authorized else { return }
        pinnedCapture = environment.prepare(settings.requestScope)
    }

    // Describe the menu without pinning a capture or touching the timer.
    var hasLocalVoice: Bool { dialogue?.enabled == true && dialogue?.usesGPTLive == false }

    func offersInspection(in chat: ChatSession) -> Bool {
        hasLocalVoice && settings.enabled && canObserve && chat.capabilities.vision && chat.screenTransportAllowed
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
        if let until = defaults.object(forKey: Self.pauseKey) as? Date {
            if saved.enabled, saved.requestsOnly != true, until > environment.now() {
                scheduleResume(at: until)
                state = .paused
            } else { defaults.removeObject(forKey: Self.pauseKey) }
        }
    }

    deinit { timer?.cancel(); pauseTimer?.cancel(); inspection?.cancel() }

    func connect(to workspace: DesktopWorkspace, dialogue: VoiceDialogue) {
        self.workspace = workspace
        self.dialogue = dialogue
        workspace.screenComments = self
        connections.removeAll()
        // Observe the end of interruptions even when there is no running timer.
        // @Published sends before the new value is readable, so resume on the next main turn.
        let workspaceReady = workspace.$generating.dropFirst()
            .merge(with: workspace.$switching.dropFirst(), workspace.$reading.dropFirst(),
                   workspace.$changingMessage.dropFirst())
            .filter { !$0 }.map { _ in () }
        let voiceReady = dialogue.$stage.dropFirst().filter { $0 == .off }.map { _ in () }
            .merge(with: dialogue.$previewing.dropFirst().filter { !$0 }.map { _ in () },
                   dialogue.$enabled.dropFirst().filter { $0 }.map { _ in () },
                   dialogue.$usesGPTLive.dropFirst().filter { !$0 }.map { _ in () })
        let modelReady = workspace.models.localModelChanged
            .merge(with: workspace.models.selectionChanged, workspace.models.$scanningFolder.dropFirst().map { _ in () })
        workspaceReady.merge(with: voiceReady, modelReady, workspace.roles.$selection.dropFirst().map { _ in () })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.resumeIfNeeded() }
            .store(in: &connections)
        resumeIfNeeded()
    }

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
        resumeIfNeeded()
    }

    var isPaused: Bool { pauseUntil.map { $0 > environment.now() } == true }
    var authorized: Bool { environment.authorized() }

    private var eligible: Bool { companionVisible && requestEligible }

    private var requestEligible: Bool {
        guard settings.enabled, canObserve, let dialogue, dialogue.enabled, !dialogue.usesGPTLive,
              let workspace, Target(workspace.models) == target, workspace.models.hasSelection,
              !workspace.models.checkingModel, workspace.chat.capabilities.vision,
              workspace.chat.screenTransportAllowed else { return false }
        return authorized
    }

    static func checkingVision(_ models: ModelCatalog) -> Bool {
        // A directory scan alone says nothing about a cleared or external selection.
        guard !models.selection.isEmpty, models.selection != ModelCatalog.remote else { return false }
        return models.checkingModel || (models.scanningFolder && !models.capabilities.vision)
    }

    private func resumeIfNeeded() {
        guard !connections.isEmpty, !state.active, !pending, !isPaused,
              settings.enabled, settings.requestsOnly != true, canObserve, companionVisible,
              let workspace, !workspace.blocked, let dialogue, !dialogue.active, !dialogue.previewing,
              dialogue.enabled, !dialogue.usesGPTLive, !Self.checkingVision(workspace.models),
              workspace.models.hasSelection, workspace.chat.capabilities.vision,
              workspace.chat.screenTransportAllowed, authorized else { return }
        target = Target(workspace.models)
        watchContext(workspace)
        startTimer(in: workspace)
    }

    private func watchContext(_ workspace: DesktopWorkspace) {
        workspace.models.selectionChanged.merge(with: workspace.models.localModelChanged)
            .sink { [weak self, weak workspace] in
                guard let self, let workspace, Target(workspace.models) != self.target else { return }
                self.stop()
            }.store(in: &observations)
        workspace.$switching.merge(with: workspace.$changingMessage, workspace.$reading)
            .filter { $0 }.sink { [weak self] _ in self?.stop() }.store(in: &observations)
    }

    func prepareTurn(in workspace: DesktopWorkspace, dialogue: VoiceDialogue) -> ScreenCommentControl? {
        let pin = pinnedCapture
        stop()
        guard settings.enabled, canObserve, !dialogue.usesGPTLive else { return nil }
        refreshAccess()
        self.workspace = workspace
        self.dialogue = dialogue
        target = Target(workspace.models)
        guard requestEligible else {
            guard workspace.chat.capabilities.vision, workspace.chat.screenTransportAllowed,
                  !authorized else { return nil }
            record(ScreenSnapshot.Skip.unauthorized.status)
            // Only explain a missing permission if the user really asked to look.
            // This turn can never capture, even if access is granted while it runs.
            var denied = ScreenCommentControl(isPaused: isPaused) { _ in false }
            denied.automatic = false
            denied.scope = settings.requestScope
            denied.language = dialogue.choice.language
            denied.inspect = { throw ScreenSnapshot.Skip.unauthorized }
            return denied
        }
        pending = true
        let id = generation
        watchContext(workspace)
        var control = ScreenCommentControl(isPaused: isPaused) { [weak self] minutes in
            guard let self, self.generation == id, self.pending, self.eligible else { return false }
            self.setPause(minutes)
            return true
        }
        control.language = dialogue.choice.language
        control.isCurrent = { [weak self] in self?.generation == id && self?.pending == true && self?.requestEligible == true }
        control.scope = settings.requestScope
        let purpose = settings.captureProfile(remote: workspace.models.isRemote, automatic: false)
        control.imagePurpose = purpose
        control.automatic = settings.requestsOnly != true && companionVisible
        if let pin {
            control.trackInspection = { [weak self] task in
                guard let self, self.generation == id else { return }
                self.inspection = task
            }
            control.inspectionInterrupted = { [weak self] in
                guard let self, self.generation == id else { return }
                self.record(ScreenSnapshot.Skip.interrupted.status)
            }
            control.inspect = { [weak self] in
                guard let self, self.generation == id, self.pending, self.requestEligible else { throw ScreenSnapshot.Skip.interrupted }
                let frame: Frame
                do {
                    frame = try await pin(purpose)
                    try Task.checkCancellation()
                    guard self.generation == id, self.requestEligible, frame.accessValid() else { throw ScreenSnapshot.Skip.interrupted }
                } catch {
                    // A stale one-time request never retargets. A separately enabled
                    // automatic timer can still run after the reply.
                    if self.generation == id {
                        let skip = error as? ScreenSnapshot.Skip
                        if skip != .interrupted && skip != .noWindow { self.pending = false }
                        self.record(skip?.status ?? "Не удалось получить снимок")
                    }
                    throw error
                }
                self.record("Снимок по вашей просьбе")
                return frame
            }
        }
        return control
    }

    func replyFinished() {
        guard pending, settings.requestsOnly != true, eligible, let workspace, let last = workspace.chat.items.last,
              !last.user, last.problem == nil, !last.failedToolResponse, last.interruption == nil,
              last.screenComment != true, workspace.chat.canCommentOnScreen else { stop(); return }
        pending = false
        startTimer(in: workspace)
    }

    private func startTimer(in workspace: DesktopWorkspace) {
        let chat = workspace.chat
        chat.$busy.filter { $0 }.sink { [weak self] _ in self?.stop() }.store(in: &observations)
        let role = workspace.roles.current.id
        workspace.roles.$selection.dropFirst().filter { $0 != role }
            .sink { [weak self] _ in self?.stop() }.store(in: &observations)
        schedule()
    }

    func stop() {
        generation = UUID()
        pending = false
        target = nil
        pinnedCapture = nil
        lastObservedFrame = nil
        nextCheck = nil
        inspection?.cancel()
        inspection = nil
        timer?.cancel()
        timer = nil
        observations.removeAll()
        state = isPaused ? .paused : .off
        dialogue?.stopScreenSpeech()
    }

    private func clearPause() {
        pauseTimer?.cancel()
        pauseTimer = nil
        pauseUntil = nil
        defaults.removeObject(forKey: Self.pauseKey)
    }

    private func scheduleResume(at until: Date) {
        pauseUntil = until
        pauseTimer = Task { [weak self, environment] in
            do { try await environment.sleep(max(0, until.timeIntervalSince(environment.now()))) }
            catch { return }
            guard !Task.isCancelled, self?.pauseUntil == until else { return }
            self?.setPause(0)
        }
    }

    func setPause(_ minutes: Int) {
        guard settings.enabled, settings.requestsOnly != true, (0...1440).contains(minutes) else { return }
        clearPause()
        if minutes > 0 {
            let until = environment.now().addingTimeInterval(Double(minutes * 60))
            defaults.set(until, forKey: Self.pauseKey)
            scheduleResume(at: until)
        }
        if pending {
            // The spoken confirmation still owns this turn.
            state = isPaused ? .paused : .off
        } else if target != nil {
            timer?.cancel()
            timer = nil
            nextCheck = nil
            dialogue?.stopScreenSpeech()
            schedule()
        } else {
            state = isPaused ? .paused : .off
            resumeIfNeeded()
        }
    }

    private func schedule(from previousCheck: Date? = nil) {
        guard settings.requestsOnly != true, eligible else { stop(); return }
        if isPaused { state = .paused; return }
        let now = environment.now()
        let delay = Double(Int.random(in: settings.minimum...settings.maximum))
        let candidate = (previousCheck ?? now).addingTimeInterval(delay)
        // Keep the cadence on a skip, but never replay overdue checks back to back.
        let due = candidate > now ? candidate : now.addingTimeInterval(delay)
        state = .waiting
        nextCheck = due
        generation = UUID()
        let id = generation
        timer = Task(priority: .utility) { [weak self, environment] in
            guard !Task.isCancelled else { return }
            do { try await environment.sleep(max(0, due.timeIntervalSince(environment.now()))) } catch { return }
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
        guard let workspace, let dialogue, eligible else { stop(); return }
        guard available else { schedule(); return }
        let due = nextCheck
        let chat = workspace.chat
        nextCheck = nil
        state = .checking
        await workspace.historyMaintenance.waitBeforeAutomaticCapture()
        guard !Task.isCancelled, generation == id else { return }
        guard available, workspace.chat === chat else { schedule(); return }
        let automatic = ScreenCommentDefaults.current.automatic
        if automatic.idlePauseSeconds > 0, environment.idleSeconds() >= automatic.idlePauseSeconds {
            record("Пользователь неактивен — проверка пропущена")
            if !Task.isCancelled && generation == id { schedule(from: due) }
            return
        }
        let timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(automatic.timeoutSeconds)) } catch { return }
            guard let self, self.generation == id, self.state == .checking else { return }
            self.timer?.cancel()
            self.record(automatic.timeoutStatus)
            self.schedule()
        }
        defer { timeout.cancel() }
        do {
            let profile = settings.captureProfile(remote: workspace.models.isRemote, automatic: true)
            let frame = try await environment.prepare(settings.automaticScope)(profile)
            try Task.checkCancellation()
            guard available, workspace.chat === chat, frame.accessValid() else { throw ScreenSnapshot.Skip.interrupted }
            // Cheap local pixel/hash pre-filter: skip unchanged screens before invoking VLM.
            let signature = ScreenFrameSignature.compute(from: frame.jpeg)
            if let previous = lastObservedFrame, signature.isUnchanged(from: previous) {
                record("Экран не изменился")
                if !Task.isCancelled && generation == id { schedule(from: due) }
                return
            }
            let result = try await chat.describeScreen(frame.jpeg, prompt: settings.effectivePrompt,
                                                       language: dialogue.choice.language, scope: settings.automaticScope,
                                                       imageProfile: profile, windowContext: frame.windowContext)
            try Task.checkCancellation()
            guard available, workspace.chat === chat, frame.accessValid() else { throw ScreenSnapshot.Skip.interrupted }
            // Record the frame signature only after the model actually processed it,
            // so transient inference failures or cancellations still retry.
            lastObservedFrame = signature
            if let comment = result.comment {
                let info = ScreenCaptureInfo(scope: settings.automaticScope, capturedAt: frame.capturedAt)
                guard workspace.appendScreenComment(comment, capture: info, frame: frame.jpeg,
                                                    windowContext: frame.windowContext) else { stop(); return }
                record(result.status)
                timer = nil
                state = .waiting
                dialogue.speakScreenComment(comment, in: workspace)
                return
            }
            record(result.status)
        } catch is CancellationError {
            guard !Task.isCancelled, generation == id else { return }
            record("Проверка прервана")
        } catch let skip as ScreenSnapshot.Skip {
            guard !Task.isCancelled, generation == id else { return }
            record(skip.status)
        } catch {
            guard !Task.isCancelled, generation == id else { return }
            record("Не удалось обработать снимок")
        }
        if !Task.isCancelled && generation == id { schedule(from: due) }
    }

    func speechFinished() {
        if target != nil { schedule() }
    }
}
