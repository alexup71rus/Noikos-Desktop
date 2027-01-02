import AppKit
import Combine

struct ScreenViewingSettings: Codable, Equatable {
    var enabled = ScreenRequestDefaults.current.settings.enabled
    var highDetailOnMac: Bool?
    var commentPrompt: String?
    // Zero means all remarks since the previous question.
    static let commentContextChoices = [1, 3, 5, 10, 0]
    var contextCount: Int?
    var commentContextLimit: Int {
        guard let contextCount, Self.commentContextChoices.contains(contextCount) else { return 0 }
        return contextCount
    }
    // Keep the original stored names. Missing bounds use the bundled defaults.
    private var minimum: Int?
    private var maximum: Int?
    var commentInterval: ClosedRange<Int> {
        get {
            let config = ScreenRequestDefaults.current.comments
            let steps = config.intervalSteps
            let lower = min(steps.last!, max(steps[0], minimum ?? config.minimumIntervalSeconds))
            let upper = min(steps.last!, max(lower, maximum ?? config.maximumIntervalSeconds))
            return lower...upper
        }
        set {
            minimum = newValue.lowerBound
            maximum = newValue.upperBound
        }
    }
    private var onDemand: ScreenScope?
    var requestScope: ScreenScope {
        get { onDemand ?? ScreenRequestDefaults.current.settings.scope }
        set { onDemand = newValue }
    }

    func captureProfile(remote: Bool) -> ScreenSnapshot.Purpose {
        remote || highDetailOnMac == true ? .request : .localRequest
    }
}

@MainActor
final class ScreenViewing: ObservableObject {
    typealias Frame = ScreenSnapshot.Result

    struct Environment {
        var authorized: @MainActor () -> Bool = { ScreenSnapshot.authorized }
        var prepare: @MainActor (ScreenScope) -> ScreenSnapshot.Capture = { ScreenSnapshot.prepare($0) }
        var idleSeconds: @MainActor () -> TimeInterval = { ScreenSnapshot.userIdleSeconds }
        var waitForCheck: @MainActor (Int) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
        var waitForTimeout: @MainActor (Int) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
        var waitForRetry: @MainActor (Int) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    }

    private static let key = "companion.screenComments"
    static func savedCommentLimit(in defaults: UserDefaults) -> Int {
        guard let data = defaults.data(forKey: key) else { return 0 }
        return (try? JSONDecoder().decode(ScreenViewingSettings.self, from: data))?.commentContextLimit ?? 0
    }
    static func savedEnabled(in defaults: UserDefaults) -> Bool {
        guard let data = defaults.data(forKey: key) else { return ScreenRequestDefaults.current.settings.enabled }
        return (try? JSONDecoder().decode(ScreenViewingSettings.self, from: data))?.enabled == true
    }

    func enabled(in chat: ChatSession) -> Bool {
        enabled && chat.configuration?.voiceSources.screen != false
    }
    private let defaults: UserDefaults
    private let environment: Environment
    private weak var workspace: DesktopWorkspace?
    private weak var dialogue: VoiceDialogue?
    private var observations = Set<AnyCancellable>()
    private var inspection: Task<Void, Never>?
    private var generation = UUID()
    struct Target: Equatable {
        let session: ObjectIdentifier
        let selection: String
        let provider: UUID?
        let projector: String?
        let scope: ScreenScope

        @MainActor init(_ chat: ChatSession, scope: ScreenScope) {
            session = ObjectIdentifier(chat)
            self.scope = scope
            selection = chat.conversationSelectionID
            provider = chat.conversationRemote?.providerID
            projector = chat.conversationModel?.projector?.sha256
        }
    }
    private var turnTarget: Target?
    private var pinnedCapture: ScreenSnapshot.Capture?
    // Permission for this conversation only. Never persist it in portable settings.
    @Published private(set) var alongside: Target?
    @Published private(set) var comments: ScreenCommentary?
    private var sharingObservers = Set<AnyCancellable>()
    var commentPrompt: String { settings.commentPrompt ?? ScreenRequestDefaults.current.comments.prompt }
    var commentContextLimit: Int {
        get { settings.commentContextLimit }
        set {
            guard ScreenViewingSettings.commentContextChoices.contains(newValue), newValue != commentContextLimit else { return }
            settings.contextCount = newValue
            defaults.set(try? JSONEncoder().encode(settings), forKey: Self.key)
        }
    }
    var commentInterval: ClosedRange<Int> {
        get { settings.commentInterval }
        set {
            guard newValue != settings.commentInterval else { return }
            settings.commentInterval = newValue
            defaults.set(try? JSONEncoder().encode(settings), forKey: Self.key)
            comments?.reschedule()
        }
    }

    func setCommentPrompt(_ value: String) {
        let config = ScreenRequestDefaults.current.comments
        let trimmed = String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(config.promptLimit))
        let custom = trimmed.isEmpty || trimmed == config.prompt ? nil : trimmed
        guard custom != settings.commentPrompt else { return }
        settings.commentPrompt = custom
        defaults.set(try? JSONEncoder().encode(settings), forKey: Self.key)
        comments?.promptChanged()
    }

    func target(for chat: ChatSession) -> Target {
        Target(chat, scope: settings.requestScope)
    }

    func permitsSharing(with requested: Target) -> Bool {
        refreshAccess()
        guard let workspace, !workspace.switching, !workspace.chat.loadingHistory else { return false }
        let chat = workspace.chat
        return hasLocalVoice && enabled(in: chat) && hasAccess && canInspect && chat.hasConversationModel &&
            !chat.checkingConversationModel && chat.conversationCapabilities.vision &&
            chat.screenTransportAllowed && requested == target(for: chat)
    }

    private func watchSharing(in workspace: DesktopWorkspace) {
        guard sharingObservers.isEmpty else { return }
        workspace.$switching.filter { $0 }.sink { [weak self] _ in
            self?.comments?.suspendForHistory()
            self?.endAlongside()
        }.store(in: &sharingObservers)
        workspace.models.selectionChanged.merge(with: workspace.models.localModelChanged)
            .merge(with: workspace.models.$providerRevision.dropFirst().map { _ in () })
            .sink { [weak self, weak workspace] in
                guard let self, let workspace else { return }
                let current = self.target(for: workspace.chat)
                if let alongside = self.alongside, alongside != current { self.endAlongside() }
                if let comments = self.comments, comments.pause != .browsingHistory,
                   comments.target != current { self.endComments() }
            }.store(in: &sharingObservers)
    }

    func resumeCommentsIfNeeded() {
        guard let comments, comments.pause == .browsingHistory, let workspace else { return }
        guard workspace.tab.id == comments.chatID else {
            if !workspace.conversations.contains(where: { $0.id == comments.chatID }) { endComments() }
            return
        }
        let chat = workspace.chat
        if !chat.loadingHistory { comments.resumeAfterHistory(); return }
        Task { [weak comments, weak chat] in
            await chat?.waitForHistory()
            comments?.resumeAfterHistory()
        }
    }

    func startAlongside(for requested: Target) {
        guard alongside == nil, let workspace, permitsSharing(with: requested) else { return }
        stop()
        workspace.chat.forgetScreenFrame()
        alongside = requested
        watchSharing(in: workspace)
    }

    func endAlongside() {
        guard alongside != nil else { return }
        alongside = nil
        if comments == nil { sharingObservers.removeAll() }
        workspace?.chat.forgetScreenFrame()
        stop()
    }

    func startComments(for requested: Target) {
        guard comments == nil, let workspace, let dialogue, permitsSharing(with: requested) else { return }
        let session = ScreenCommentary(viewing: self, workspace: workspace, dialogue: dialogue,
                                       target: requested, environment: environment)
        comments = session
        watchSharing(in: workspace)
        session.start()
    }

    func endComments() {
        guard let session = comments else { return }
        comments = nil
        session.stop()
        workspace?.discardEmptyCommentDraft(session.chatID)
        if alongside == nil { sharingObservers.removeAll() }
    }

    func endSharing() {
        endComments()
        endAlongside()
    }

    var canInspect: Bool { sessionAvailable && !dictating }

    var dictating = false {
        didSet {
            if dictating {
                comments?.interrupt()
                workspace?.chat.forgetScreenFrame()
                stop()
            }
        }
    }

    var sessionAvailable = true {
        didSet {
            if !sessionAvailable {
                endSharing()
                workspace?.chat.forgetScreenFrame()
                stop()
            }
        }
    }
    @Published private(set) var settings: ScreenViewingSettings
    @Published private(set) var hasAccess = false

    var enabled: Bool {
        get { settings.enabled }
        set { update { $0.enabled = newValue } }
    }

    func refreshAccess() {
        let current = enabled && authorized
        guard current != hasAccess else { return }
        hasAccess = current
        if !current && enabled {
            endSharing()
            workspace?.chat.forgetScreenFrame()
            stop()
        }
    }

    func context(for chat: ChatSession, spoken: Bool) -> String {
        let config = ScreenRequestDefaults.current.context
        guard let dialogue, dialogue.enabled else { return config.voiceOff }
        if dialogue.usesGPTLive {
            let live = dialogue.liveScreen
            return config.otherProvider + "\n" + (live.enabled ? (live.hasAccess ? config.liveAvailable : config.permission) : config.liveOff)
        }
        guard enabled(in: chat) else { return config.off }
        guard chat.conversationCapabilities.vision else { return config.noVision }
        guard chat.screenTransportAllowed else { return config.transport }
        guard authorized else { return config.permission }
        guard canInspect else { return config.unavailable }
        var lines = [DefaultResources.render(config.available, ["scope": config.area(settings.requestScope)])]
        if !spoken { lines.append(config.chat) }
        return lines.joined(separator: "\n")
    }

    func pinForRequest(in workspace: DesktopWorkspace) {
        pinnedCapture = nil
        if let alongside, alongside != target(for: workspace.chat) {
            endSharing()
            return
        }
        guard enabled(in: workspace.chat), canInspect, workspace.chat.conversationCapabilities.vision,
              workspace.chat.screenTransportAllowed, authorized else { return }
        pinnedCapture = environment.prepare(settings.requestScope)
    }

    // Preparing voice history must not pin a capture.
    var hasLocalVoice: Bool { dialogue?.enabled == true && dialogue?.usesGPTLive == false }

    func offersInspection(in chat: ChatSession) -> Bool {
        alongside == nil && hasLocalVoice && enabled(in: chat) && canInspect && chat.conversationCapabilities.vision && chat.screenTransportAllowed
    }

    init(defaults: UserDefaults, environment: Environment = .init()) {
        self.defaults = defaults
        self.environment = environment
        // Retain the original key and scope so portable and installed settings agree.
        let data = defaults.data(forKey: Self.key)
        let saved = data.flatMap { try? JSONDecoder().decode(ScreenViewingSettings.self, from: $0) }
        settings = saved ?? .init()
        hasAccess = settings.enabled && environment.authorized()
        if let data, let saved, let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           !fields.keys.allSatisfy({ ["enabled", "onDemand", "highDetailOnMac", "commentPrompt", "minimum", "maximum", "contextCount"].contains($0) }) {
            defaults.set(try? JSONEncoder().encode(saved), forKey: Self.key)
        }
        defaults.removeObject(forKey: "companion.screenComments.pauseUntil")
    }

    func connect(to workspace: DesktopWorkspace, dialogue: VoiceDialogue) {
        self.workspace = workspace
        self.dialogue = dialogue
        workspace.screenViewing = self
    }

    func update(_ change: (inout ScreenViewingSettings) -> Void) {
        var next = settings
        change(&next)
        guard next != settings else { return }
        let changedEnabled = next.enabled != settings.enabled
        if changedEnabled || next.requestScope != settings.requestScope { endSharing() }
        workspace?.chat.forgetScreenFrame()
        settings = next
        defaults.set(try? JSONEncoder().encode(next), forKey: Self.key)
        stop()
        if changedEnabled { refreshAccess() }
    }

    var authorized: Bool { environment.authorized() }

    private var requestEligible: Bool {
        guard settings.enabled, canInspect, let dialogue, dialogue.enabled, !dialogue.usesGPTLive,
              let workspace, enabled(in: workspace.chat), target(for: workspace.chat) == turnTarget, workspace.chat.hasConversationModel,
              !workspace.chat.checkingConversationModel, workspace.chat.conversationCapabilities.vision,
              workspace.chat.screenTransportAllowed else { return false }
        return authorized
    }

    static func checkingVision(_ models: ModelCatalog) -> Bool {
        // A directory scan alone says nothing about a cleared or external selection.
        guard !models.selection.isEmpty, models.selection != ModelCatalog.remote else { return false }
        return models.checkingModel || (models.scanningFolder && !models.capabilities.vision)
    }

    private func watchContext(_ workspace: DesktopWorkspace) {
        workspace.models.selectionChanged.merge(with: workspace.models.localModelChanged)
            .sink { [weak self, weak workspace] in
                guard let self, let workspace, self.target(for: workspace.chat) != self.turnTarget else { return }
                self.stop()
            }.store(in: &observations)
        workspace.$switching.merge(with: workspace.$changingMessage, workspace.$reading)
            .filter { $0 }.sink { [weak self] _ in self?.stop() }.store(in: &observations)
    }

    func prepareTurn(in workspace: DesktopWorkspace, dialogue: VoiceDialogue) -> ScreenRequestControl? {
        let pin = pinnedCapture
        stop()
        guard enabled(in: workspace.chat), canInspect, !dialogue.usesGPTLive else { return nil }
        refreshAccess()
        self.workspace = workspace
        self.dialogue = dialogue
        turnTarget = target(for: workspace.chat)
        if let alongside, alongside != turnTarget {
            endSharing()
            return nil
        }
        guard requestEligible else {
            guard workspace.chat.conversationCapabilities.vision, workspace.chat.screenTransportAllowed,
                  !authorized else { return nil }
            // Only explain a missing permission if the user really asked to look.
            // This turn can never capture, even if access is granted while it runs.
            var denied = ScreenRequestControl()
            denied.scope = settings.requestScope
            denied.language = dialogue.choice.language
            denied.inspect = { throw ScreenSnapshot.Skip.unauthorized }
            return denied
        }
        guard let pin else { return nil }
        let id = generation
        watchContext(workspace)
        var control = ScreenRequestControl()
        control.alongside = alongside != nil
        control.language = dialogue.choice.language
        control.isCurrent = { [weak self] in self?.generation == id && self?.requestEligible == true }
        control.scope = settings.requestScope
        let purpose = settings.captureProfile(remote: workspace.chat.conversationRemote != nil)
        control.imagePurpose = purpose
        control.trackInspection = { [weak self] task in
            guard let self, self.generation == id else { return }
            self.inspection = task
        }
        control.inspect = { [weak self] in
            guard let self, self.generation == id, self.requestEligible else { throw ScreenSnapshot.Skip.interrupted }
            let frame = try await pin(purpose)
            try Task.checkCancellation()
            guard self.generation == id, self.requestEligible, frame.accessValid() else { throw ScreenSnapshot.Skip.interrupted }
            return frame
        }
        return control
    }

    func stop() {
        generation = UUID()
        turnTarget = nil
        pinnedCapture = nil
        inspection?.cancel()
        inspection = nil
        observations.removeAll()
    }
}
