import Foundation

/// Per-turn routing and data availability within the conversation's starting
/// configuration. Current permissions are checked again at execution.
struct ChatToolPlan {
    let pinnedSkill: String?
    let pinnedGroup: ToolGroup?
    let allowTools: Bool
    let voice: VoiceSources?
    var renderedInstantSkills = Set<String>()
    var webUnavailable = false
    var blockOnlineWeb = false
    var awaitsLink = false
    var savedSearchReadAttempted: Bool?
    var unavailableMCP: String?
}

extension ChatSession {
    // Keep this prefix stable across turns and identical during local prefill.
    // Never use imported filenames, custom server labels, URLs or credentials.
    static func runtimeDescription(profile: RemoteProfile?, localID: String, limit: Int, vision: Bool) -> String {
        let rules = ChatDefaults.current.guidance
        let name: String
        if let profile {
            let known = CloudDiscovery.isOpenAI(profile.base) && !profile.model.hasPrefix("ft:") &&
                CloudDiscovery.inferred(base: profile.base, model: profile.model).tools
            name = known ? profile.displayName : ""
        } else {
            name = ModelFile.knownModels.first { $0.id == localID }?.displayName ?? ""
        }
        let model = DefaultResources.render(profile == nil ? rules.localModel : rules.apiModel, ["name": name])
        let window = DefaultResources.render(rules.contextWindow, ["tokens": String(limit)])
        return [model.trimmingCharacters(in: .whitespaces), window, vision ? rules.imageInput : ""]
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    func excludedSkillIDs(voice: VoiceSources?) -> Set<String> {
        var excluded = withConversationSkills { runtime.directIDs }
        if let voice { excluded.formUnion(conversationSkills.filter { voice.excludes($0) }.map(\.id)) }
        return excluded
    }

    /// Shared by the actual response and the prefill of an ordinary next turn.
    /// No discovery, skill activation or capture can happen in the prefill path.
    func responseInstructions(plan: ChatToolPlan, tools: [ToolSpec], role: String, screenContext: String?,
                              offersLook: Bool, usesJoyCaption: Bool, runtime: String, hasImages: Bool = false,
                              previousRenderer: String? = nil, atLimit: Bool = false) -> (String, ChatGuidance, ChatGeneration) {
        // A user-authored skill defines its own output language and format.
        // Avoid giving it a competing language instruction or an unrelated tool catalog.
        var instructions: [String]
        var generation = ChatGeneration(.model)
        if usesJoyCaption {
            let base = !hasImages ? LocalPrompt.joyCaptionChatSystem : LocalPrompt.joyCaptionSystem
            instructions = [base, role]
        } else if let authored = active.values.first(where: \.isAuthored) {
            instructions = [ChatDefaults.current.guidance.authored,
                            authored.instructions]
        } else {
            // Standalone card instructions belong to that renderer. Activating
            // or refining a card must not rewrite the chat's system message.
            let scoped = active.values.filter {
                !$0.instructions.isEmpty && !$0.scopesInstructionsToRenderer && $0.id != previousRenderer && !plan.renderedInstantSkills.contains($0.id)
            }.sorted { $0.id < $1.id }
            instructions = [ChatGuidance.base, runtime, role] + scoped.map(\.instructions)
            if !scoped.isEmpty { generation.systemSkills = skills.bundledIDs(in: scoped.map(\.id)) }
        }
        if plan.voice != nil && active.isEmpty {
            instructions.append(VoiceDefaults.shared.settings.chatInstruction)
        }
        if let screenContext, !screenContext.isEmpty, plan.voice != nil, active.isEmpty, plan.pinnedGroup == nil {
            instructions.append(screenContext)
        }
        if plan.unavailableMCP != nil { instructions.append(ChatDefaults.current.guidance.mcpUnavailable) }
        if offersLook {
            if tools.contains(where: { ScreenRequestControl.reserved($0.name) }) {
                instructions.append(ScreenRequestControl.instruction)
            } else {
                instructions.append(ScreenRequestControl.unavailableInstruction)
            }
        }
        let guidance = ChatGuidance(group: plan.pinnedGroup ?? active.values.first(where: \.isAuthored)?.source,
                                    automaticSearch: plan.pinnedSkill == nil, hasSkill: !active.isEmpty, atLimit: atLimit,
                                    awaitsLink: plan.awaitsLink ? true : nil,
                                    savedSearchReadAttempted: plan.savedSearchReadAttempted)
        let system = usesJoyCaption ? instructions.joined(separator: "\n")
            : guidance.instruction(tools: tools, prefix: instructions, search: conversationToolPreferences.searchProvider)
        return (system, guidance, generation)
    }

    var recentReminder: ReminderReceipt? {
        guard let receipt = hub.nativeSkills.reminders.recentCreation(
            in: items, since: contextStart, answering: busy, chatID: folderSessionID
        ), skills.isBundled("reminders"),
           let add = withConversationSkills({ runtime.binding("reminder_add") }),
           add.owner == "reminders", add.declaration.native else { return nil }
        return receipt
    }

    func toolCatalog(_ plan: ChatToolPlan) throws -> [ToolSpec] {
        let authored = active.values.first(where: \.isAuthored)
        guard plan.allowTools && conversationToolsEnabled else {
            if let authored, !authored.requestedTools.isEmpty {
                throw NoikosError("Для выбранных источников навыка нужно включить инструменты.")
            }
            return []
        }
        let exposed = conversationToolSpecs(voice: plan.voice, excludingMCP: plan.unavailableMCP)
        var tools = exposed
        if plan.webUnavailable && authored == nil { tools.removeAll(where: ToolGroup.web.includes) }
        if let pinnedGroup = plan.pinnedGroup {
            tools = tools.filter(pinnedGroup.includes)
            if tools.isEmpty {
                throw NoikosError("Источник «\(pinnedGroup.rawValue)» недоступен. Проверьте настройки.")
            }
        } else if let skill = authored ?? plan.pinnedSkill.flatMap({ active[$0] }) {
            try checkSources(for: skill, tools: exposed, voice: plan.voice)
            let names = skill.requestedTools
            tools = tools.filter { names.contains($0.name) }
        } else if plan.pinnedSkill != nil {
            throw NoikosError("Выбранный навык больше недоступен.")
        } else if let voice = plan.voice {
            // Voice exposes reads and the bundled reminder actions.
            if voice.skills { tools += withConversationSkills { skills.specs(excluding: excludedSkillIDs(voice: voice)) } }
        } else {
            tools += withConversationSkills { skills.specs(excluding: runtime.directIDs) }
            tools += creationTools
            if pendingSkillDraft == nil {
                tools.append(SkillDraft.creationTool)
            }
        }
        for entry in active.values.sorted(by: { $0.id < $1.id }) {
            if var tool = entry.renderer, !plan.renderedInstantSkills.contains(entry.id),
               !tools.contains(where: { $0.name == tool.name }) {
                if entry.scopesInstructionsToRenderer {
                    tool = ToolSpec(name: tool.name, summary: tool.summary + "\n" + entry.instructions, schema: tool.schema)
                }
                tool.isTemporary = plan.pinnedSkill == nil
                tools.append(tool)
            }
        }
        if tools.contains(where: { $0.name == "reminder_add" }), recentReminder != nil {
            tools.append(ReminderSkillTools.undoSpec)
        }
        if tools.contains(where: { $0.name == "mcp_call" }) {
            // A skill can become active after the model has already seen its tool menu.
            let skillToolNames = skills.skills.flatMap { [$0.artifactTool].compactMap { $0 } + $0.tools.map(\.name) }
            let reserved = Set(tools.map(\.name)).union(skillToolNames).union(ToolSpec.workspaceActions)
                .union([ReminderSkillTools.undoName])
            let typed = hub.typedMCPTools.filter { !reserved.contains($0.name) }
            let needsGenericCall = hub.discovered.values.joined().contains { entry in
                entry.typed.map { reserved.contains($0.name) } ?? true
            }
            if !needsGenericCall { tools.removeAll { $0.name == "mcp_call" } }
            tools += typed
        }
        var names = Set<String>()
        return tools.filter {
            !ScreenRequestControl.reserved($0.name) && !(plan.blockOnlineWeb && ToolGroup.web.includes($0)) &&
                names.insert($0.name).inserted
        }
    }

    func conversationToolSpecs(voice: VoiceSources? = nil, excludingMCP server: String? = nil) -> [ToolSpec] {
        let preferences = conversationToolPreferences
        let core = hub.specs(excludingMCP: server, preferences: preferences)
        let bindings = withConversationSkills { runtime.bindings }.filter {
            $0.declaration.server.map(conversationMCPApproved) ?? true
        }.filter { preferences.mcpEnabled || $0.destination == nil }
        guard let voice else { return folderTools(core) + bindings.map(\.spec) }
        return core.filter { voice.permitsRead($0.name) && (chatFolder == nil || !ToolGroup.files.includes($0)) } +
            bindings.filter { voice.permits($0, runtime: runtime) }.map(\.spec)
    }
}
