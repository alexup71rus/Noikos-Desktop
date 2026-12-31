import AppKit
import Combine

struct ScreenViewingSettings: Codable, Equatable {
    var enabled = ScreenRequestDefaults.current.settings.enabled
    var highDetailOnMac: Bool?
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
    }

    private static let key = "companion.screenComments"
    private let defaults: UserDefaults
    private let environment: Environment
    private weak var workspace: DesktopWorkspace?
    private weak var dialogue: VoiceDialogue?
    private var observations = Set<AnyCancellable>()
    private var inspection: Task<Void, Never>?
    private var generation = UUID()
    private struct Target: Equatable {
        let selection: String
        let provider: UUID?
        let projector: String?

        @MainActor init(_ chat: ChatSession) {
            selection = chat.conversationSelectionID
            provider = chat.conversationRemote?.providerID
            projector = chat.conversationModel?.projector?.sha256
        }
    }
    private var target: Target?
    private var pinnedCapture: ScreenSnapshot.Capture?

    var canInspect = true {
        didSet {
            if !canInspect {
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
        guard settings.enabled else { return config.off }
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
        guard settings.enabled, canInspect, workspace.chat.conversationCapabilities.vision,
              workspace.chat.screenTransportAllowed, authorized else { return }
        pinnedCapture = environment.prepare(settings.requestScope)
    }

    // Preparing voice history must not pin a capture.
    var hasLocalVoice: Bool { dialogue?.enabled == true && dialogue?.usesGPTLive == false }

    func offersInspection(in chat: ChatSession) -> Bool {
        hasLocalVoice && settings.enabled && canInspect && chat.conversationCapabilities.vision && chat.screenTransportAllowed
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
           !fields.keys.allSatisfy({ ["enabled", "onDemand", "highDetailOnMac"].contains($0) }) {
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
        workspace?.chat.forgetScreenFrame()
        settings = next
        defaults.set(try? JSONEncoder().encode(next), forKey: Self.key)
        stop()
        if changedEnabled { refreshAccess() }
    }

    var authorized: Bool { environment.authorized() }

    private var requestEligible: Bool {
        guard settings.enabled, canInspect, let dialogue, dialogue.enabled, !dialogue.usesGPTLive,
              let workspace, Target(workspace.chat) == target, workspace.chat.hasConversationModel,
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
                guard let self, let workspace, Target(workspace.chat) != self.target else { return }
                self.stop()
            }.store(in: &observations)
        workspace.$switching.merge(with: workspace.$changingMessage, workspace.$reading)
            .filter { $0 }.sink { [weak self] _ in self?.stop() }.store(in: &observations)
    }

    func prepareTurn(in workspace: DesktopWorkspace, dialogue: VoiceDialogue) -> ScreenRequestControl? {
        let pin = pinnedCapture
        stop()
        guard settings.enabled, canInspect, !dialogue.usesGPTLive else { return nil }
        refreshAccess()
        self.workspace = workspace
        self.dialogue = dialogue
        target = Target(workspace.chat)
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
        target = nil
        pinnedCapture = nil
        inspection?.cancel()
        inspection = nil
        observations.removeAll()
    }
}
