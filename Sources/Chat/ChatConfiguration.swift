import Foundation
import CryptoKit

/// Starting configuration stored once with the conversation index. Provider
/// credentials, URLs with embedded service keys and resolved file paths stay
/// in their owning stores.
struct ChatConfiguration: Codable {
    enum Model: Codable {
        case local(id: String, projector: String?)
        case remote(profile: RemoteProfile, scope: String)
    }

    struct Adapter: Codable {
        let filename: String
        let strength: Float
        let sha256: String
    }

    var model: Model
    var modelName: String
    var requiresProviderKey: Bool?
    // A legacy chat with missing weights still knows its model ID. Complete
    // the model-specific metadata when that exact checkpoint is available.
    var capabilities: ModelCapabilities?
    let generation: GenerationSettings
    let role: AssistantRole
    let adapter: Adapter?
    let computeMode: DesktopCompute.Mode
    let threads: Int
    let toolsEnabled: Bool
    let toolPreferences: ToolHub.ChatPreferences
    var skills: [String: SkillLibrary.ChatSkill]
    let approvedSkillEndpoints: Set<String>
    let pinnedSkill: String?
    let pinnedGroup: ToolGroup?
    var voiceSources: VoiceSources
    let fastVoice: Bool

    var compute: DesktopCompute { DesktopCompute(mode: computeMode, threads: threads) }
}

extension ChatSession {
    var conversationRole: AssistantRole { configuration?.role ?? roles.current }
    var conversationSettings: GenerationSettings { configuration?.generation ?? settings }
    var conversationCapabilities: ModelCapabilities {
        guard let configuration else { return capabilities }
        return configuration.capabilities ?? conversationModel.flatMap(catalog.installedCapabilities) ?? .init()
    }
    var conversationToolsEnabled: Bool { configuration?.toolsEnabled ?? toolsEnabled }
    var conversationSkills: [SkillInfo] { withConversationSkills { skills.enabledSkills } }

    func withConversationSkills<T>(_ use: () throws -> T) rethrows -> T {
        try skills.withConversationSkills(configuration?.skills, use)
    }

    func conversationMCPApproved(_ server: SkillServer) -> Bool {
        guard hub.isApproved(server) else { return false }
        return configuration?.approvedSkillEndpoints.contains(Self.endpointFingerprint(server.url.absoluteString)) ?? true
    }

    private static func endpointFingerprint(_ url: String) -> String {
        SHA256.hash(data: Data(url.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    var conversationToolPreferences: ToolHub.ChatPreferences { configuration?.toolPreferences ?? hub.chatPreferences }
    var conversationVoiceSources: VoiceSources { configuration?.voiceSources ?? VoiceSources.load(from: defaults) }
    var conversationFastVoice: Bool { configuration?.fastVoice ?? DialoguePreferences(defaults).fastReplies }
    var conversationPinnedSkill: String? { configuration?.pinnedSkill }
    var conversationPinnedGroup: ToolGroup? { configuration?.pinnedGroup }
    var conversationSelectionID: String {
        switch configuration?.model {
        case .local(let id, _): id
        case .remote(_, let scope): String(scope.dropFirst("remote.".count))
        case nil: catalog.selectionID
        }
    }

    var hasConversationModel: Bool {
        if configuration == nil, currentScope.hasPrefix("remote.") {
            return Self.historyScope(for: conversationRemote) == currentScope
        }
        return conversationModel != nil || conversationRemote != nil
    }

    var checkingConversationModel: Bool {
        guard let configuration else { return catalog.checkingModel }
        guard configuration.capabilities == nil, let model = conversationModel else { return false }
        return catalog.installedCapabilities(model) == nil
    }

    var conversationWeightTarget: WeightTarget? {
        conversationModel.map {
            WeightTarget(file: $0.localURL.standardizedFileURL, mode: conversationCompute(for: $0).mode)
        }
    }

    var conversationModel: ModelFile? {
        guard let configuration else { return currentScope.hasPrefix("remote.") ? nil : catalog.current }
        guard case .local(let id, let projector) = configuration.model,
              var model = catalog.usableModel(id: id) else { return nil }
        if configuration.capabilities == nil { return model }
        if let projector {
            guard model.projector?.sha256 == projector, model.projectorURL != nil else { return nil }
        } else {
            model.projector = nil
            model.referencedProjector = nil
        }
        return model
    }

    func restoredLocalModelConfiguration() throws -> ChatConfiguration? {
        guard var configuration, configuration.capabilities == nil,
              let model = conversationModel else { return nil }
        guard let features = catalog.installedCapabilities(model) else {
            throw NoikosError("Подождите, проверяю возможности исходной модели чата.")
        }
        configuration.model = .local(id: model.id, projector: features.vision ? model.projector?.sha256 : nil)
        configuration.modelName = model.displayName
        configuration.capabilities = features
        return configuration
    }

    var conversationRemote: RemoteProfile? {
        guard let configuration else {
            // A legacy transcript without a model record must not switch
            // between an on-device conversation and a saved provider.
            if currentScope == "local" { return nil }
            let profile = selectedRemote
            return currentScope.isEmpty || currentScope == Self.historyScope(for: profile) ? profile : nil
        }
        guard case .remote(var profile, let scope) = configuration.model,
              let provider = catalog.providers.first(where: { $0.id == profile.providerID }) else { return nil }
        profile.base = provider.profile.base
        return profile.endpoint != nil && Self.historyScope(for: profile) == scope ? profile : nil
    }

    var conversationSupportsTools: Bool {
        if let remote = conversationRemote { return remote.tools }
        if let model = conversationModel { return conversationCapabilities.supportsTools(for: model.family) }
        return configuration == nil
    }

    func conversationAdapter(for model: ModelFile?) throws -> LocalAdapter? {
        guard let configuration else { return try adapters.activeAdapter(for: model) }
        guard let adapter = configuration.adapter else { return nil }
        return try adapters.conversationAdapter(filename: adapter.filename, scale: adapter.strength, sha256: adapter.sha256)
    }

    func conversationCompute(for model: ModelFile?) -> DesktopCompute {
        configuration?.compute ?? model.map(computeSettings(for:)) ?? DesktopCompute()
    }

    func captureConfiguration(model: ModelFile?, remote: RemoteProfile?, features: ModelCapabilities?,
                              tuning: GenerationSettings, adapter: LocalAdapter?, pinnedSkill: String?,
                              pinnedGroup: ToolGroup?, voiceSources: VoiceSources?, fastVoice: Bool,
                              missingLocalID: String? = nil) -> ChatConfiguration? {
        let target: ChatConfiguration.Model
        let name: String
        if var remote {
            let scope = Self.historyScope(for: remote)
            name = remote.displayName
            remote.base = ""
            remote.providerSession = nil
            target = .remote(profile: remote, scope: scope)
        } else if let id = model?.id ?? missingLocalID {
            target = .local(id: id, projector: features?.vision == true ? model?.projector?.sha256 : nil)
            name = model?.displayName ?? "Локальная модель"
        } else { return nil }
        let compute: DesktopCompute
        switch target {
        case .local(let id, _): compute = DesktopCompute.load(for: id, defaults: defaults)
        case .remote: compute = DesktopCompute()
        }
        var voiceSkills = voiceSources ?? VoiceSources.load(from: defaults)
        voiceSkills.screen = ScreenViewing.savedEnabled(in: defaults)
        return ChatConfiguration(model: target, modelName: name,
            requiresProviderKey: remote?.providerID.map { catalog.hasKey(for: $0) },
            capabilities: features, generation: tuning,
            role: roles.current, adapter: adapter.flatMap { value in
                value.expectedSHA256.map { .init(filename: value.url.lastPathComponent, strength: value.scale, sha256: $0) }
            }, computeMode: compute.mode, threads: Int(compute.threads), toolsEnabled: toolsEnabled,
            toolPreferences: hub.chatPreferences, skills: toolsEnabled || pinnedSkill != nil ? skills.chatSkills() : [:],
            approvedSkillEndpoints: Set(hub.approvedSkillURLs.map(Self.endpointFingerprint)),
            pinnedSkill: pinnedSkill, pinnedGroup: pinnedGroup,
            voiceSources: voiceSkills, fastVoice: fastVoice)
    }

    // Older indexes stored the provider scope and the local reply's weight ID,
    // but no full configuration. Keep the known backend and seed missing values
    // from the preferences at migration.
    func migrateConfiguration(from restored: ChatSnapshot) -> ChatConfiguration? {
        guard !restored.items.isEmpty else { return nil }
        let remote: RemoteProfile?
        let model: ModelFile?
        let localID: String?
        if restored.currentScope.hasPrefix("remote.") {
            let profiles = catalog.providers.flatMap { provider in
                ([provider.profile] + provider.models).map { profile in
                    var profile = profile
                    profile.providerID = provider.id
                    return profile
                }
            }
            remote = profiles.first { Self.historyScope(for: $0) == restored.currentScope }
            model = nil
            localID = nil
        } else {
            localID = restored.items.dropFirst(restored.contextStart).reversed().compactMap(\.modelSHA256).first
            model = localID.flatMap(catalog.usableModel(id:)) ?? (localID == nil ? catalog.current : nil)
            remote = restored.currentScope.isEmpty && model == nil && localID == nil ? selectedRemote : nil
        }
        let key = GenerationSettings.key(fileID: model?.id ?? localID ?? "", remote: remote)
        let features = remote.map(Self.remoteCapabilities) ?? model.map { model in
            catalog.installedCapabilities(model) ??
                (try? ModelMetadata.capabilities(weight: model.localURL, projector: model.projectorURL)) ?? .init()
        }
        var tuning = GenerationSettings.load(key, remote: remote, defaults: defaults)
        let recordedWindow = restored.items.dropFirst(restored.contextStart).reversed().lazy
            .filter { !$0.user && (localID == nil || $0.modelSHA256 == localID) }
            .compactMap { $0.generationByStep?.last(where: { $0.source == .model && $0.contextLimit != nil })?.contextLimit }
            .first
        if let recordedWindow, ContextWindow.canRestore(recordedWindow) || recordedWindow == features?.maxContext {
            tuning.contextLimit = recordedWindow
        }
        return captureConfiguration(model: model, remote: remote, features: features,
            tuning: tuning,
            adapter: (try? adapters.activeAdapter(for: model)) ?? nil, pinnedSkill: nil, pinnedGroup: nil,
            voiceSources: nil, fastVoice: DialoguePreferences(defaults).fastReplies, missingLocalID: localID)
    }

    static func remoteCapabilities(_ profile: RemoteProfile) -> ModelCapabilities {
        ModelCapabilities(thinking: profile.thinkingSupport, vision: profile.vision, details: profile.displayName)
    }

    // A configured chat may keep using a saved provider after another becomes
    // the default. Resolve its current credential at dispatch, for that exact endpoint.
    func generateRemote(profile: RemoteProfile, messages: [Turn], tools: [ToolSpec], options: LocalOptions,
                        onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        try Task.checkCancellation()
        let key = try catalog.chatKey(for: profile, requiresKey: configuration?.requiresProviderKey == true)
        let request = try RemoteEngine.request(profile: profile, key: key, messages: messages, tools: tools, options: options)
        return try await RemoteEngine.send(request, configuration: .ephemeral, options: options, onText: onText)
    }
}
