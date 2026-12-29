import Foundation

/// One turn's routing choices. The catalog itself is rebuilt before each call
/// so changes to permissions and available skills take effect immediately.
struct ChatToolPlan {
    let pinnedSkill: String?
    let pinnedGroup: ToolGroup?
    let allowTools: Bool
    let voice: VoiceSources?
    var renderedInstantSkills = Set<String>()
    var webUnavailable = false
    var unavailableMCP: String?
    var loadedCategories: [ChatToolCatalog.Category] = []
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
        var excluded = runtime.directIDs
        if let voice { excluded.formUnion(availableSkills.filter { voice.excludes($0) }.map(\.id)) }
        return excluded
    }

    /// Shared by the actual response and the prefill of an ordinary next turn.
    /// No discovery, skill activation or capture can happen in the prefill path.
    func responseInstructions(plan: ChatToolPlan, tools: [ToolSpec], role: String, screenContext: String?,
                              offersLook: Bool, usesJoyCaption: Bool, runtime: String, hasImages: Bool = false,
                              round: Int = 0, previousRenderer: String? = nil,
                              atLimit: Bool = false) -> (String, ChatGuidance, ChatGeneration) {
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
            // For a pinned source the first pass chooses a tool. Persona and
            // formatting instructions belong to the reply after that lookup.
            let routing = plan.pinnedGroup == .facts && round == 0 && !tools.isEmpty
            instructions = [ChatGuidance.base, runtime] + (routing ? [] : [role]) + scoped.map(\.instructions)
            if routing {
                instructions.append(ChatDefaults.current.guidance.memory)
            }
            if !scoped.isEmpty { generation.systemSkills = skills.bundledIDs(in: scoped.map(\.id)) }
        }
        if plan.voice != nil && active.isEmpty {
            instructions.append(VoiceDefaults.shared.settings.chatInstruction)
        }
        if let screenContext, active.isEmpty, plan.pinnedGroup == nil { instructions.append(screenContext) }
        if plan.unavailableMCP != nil { instructions.append(ChatDefaults.current.guidance.mcpUnavailable) }
        if offersLook {
            if tools.contains(where: { ScreenCommentControl.reserved($0.name) }) {
                instructions.append(ScreenCommentControl.instruction)
            } else {
                instructions.append(ScreenCommentControl.unavailableInstruction)
            }
        }
        let guidance = ChatGuidance(group: plan.pinnedGroup ?? active.values.first(where: \.isAuthored)?.source,
                                    automaticSearch: plan.pinnedSkill == nil, hasSkill: !active.isEmpty, atLimit: atLimit)
        let system = usesJoyCaption ? instructions.joined(separator: "\n")
            : guidance.instruction(tools: tools, prefix: instructions, search: hub.webSearchProvider)
        return (system, guidance, generation)
    }

    func toolCatalog(_ plan: ChatToolPlan) throws -> [ToolSpec] {
        let authored = active.values.first(where: \.isAuthored)
        guard plan.allowTools && toolsEnabled else {
            if let authored, !authored.requestedTools.isEmpty {
                throw SuperGemError("Для выбранных источников навыка нужно включить инструменты.")
            }
            return []
        }
        let exposed = plan.voice?.tools(in: runtime) ?? availableTools(excludingMCP: plan.unavailableMCP)
        var tools = exposed
        if plan.webUnavailable && authored == nil { tools.removeAll(where: ToolGroup.web.includes) }
        if let pinnedGroup = plan.pinnedGroup {
            tools = tools.filter(pinnedGroup.includes)
            if tools.isEmpty {
                throw SuperGemError("Источник «\(pinnedGroup.rawValue)» недоступен. Проверьте настройки.")
            }
        } else if let skill = authored ?? plan.pinnedSkill.flatMap({ active[$0] }) {
            try checkSources(for: skill, tools: exposed, voice: plan.voice)
            let names = skill.requestedTools
            tools = tools.filter { names.contains($0.name) }
        } else if plan.pinnedSkill != nil {
            throw SuperGemError("Выбранный навык больше недоступен.")
        } else if let voice = plan.voice {
            // Voice has a small, read-only menu. Expose document tools directly.
            if voice.skills { tools += skills.specs(excluding: excludedSkillIDs(voice: voice)) }
        } else {
            tools += skills.specs(excluding: runtime.directIDs)
            tools.append(SkillDraft.creationTool)
            let required = Set(active.values.flatMap(\.requestedTools))
            let grouped = ChatToolCatalog(specs: tools, loaded: plan.loadedCategories).specs
            let visible = Set(grouped.map(\.name))
            tools = grouped + tools.filter { required.contains($0.name) && !visible.contains($0.name) }
            if pendingSkillDraft != nil { tools.removeAll { $0.name == SkillDraft.creationTool.name } }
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
        if tools.contains(where: { $0.name == "mcp_call" }) {
            // A skill can become active after the model has already seen its tool menu.
            let skillToolNames = skills.skills.flatMap { [$0.artifactTool].compactMap { $0 } + $0.tools.map(\.name) }
            let reserved = Set(tools.map(\.name)).union(skillToolNames)
            let typed = hub.typedMCPTools.filter { !reserved.contains($0.name) }
            let needsGenericCall = hub.discovered.values.joined().contains { entry in
                entry.typed.map { reserved.contains($0.name) } ?? true
            }
            if !needsGenericCall { tools.removeAll { $0.name == "mcp_call" } }
            tools += typed
        }
        return tools.filter { !ScreenCommentControl.reserved($0.name) }
    }
}
