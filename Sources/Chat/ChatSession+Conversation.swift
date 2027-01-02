import Foundation

extension ChatSession {
    func converse(_ request: GenerationRequest, pinnedSkill: String?, pinnedGroup: ToolGroup?,
                          allowTools: Bool, voice: VoiceSources?, role: String, screenControl: ScreenRequestControl?,
                          screenContext: String?) async throws {
        let index = items.count - 1
        var screenControl = screenControl
        var screenContext = screenContext
        if let control = screenControl {
            switch try await routeScreenRequest(control, index: index, request: request, allowTools: allowTools) {
            case .handled: return
            case .conversation: break
            case .withoutInspection:
                screenControl = nil
                screenContext = [screenContext, ScreenRequestControl.unavailableInstruction]
                    .compactMap { $0 }.joined(separator: "\n")
            case .declined:
                // A failed check is final for this utterance. Do not offer the same
                // tool to the main conversation and ask the verifier a second time.
                screenControl = nil
                screenContext = [screenContext, ScreenRequestDefaults.current.context.unconfirmed]
                    .compactMap { $0 }.joined(separator: "\n")
            }
        }
        var plan = ChatToolPlan(pinnedSkill: pinnedSkill, pinnedGroup: pinnedGroup, allowTools: allowTools, voice: voice)
        var previousRenderer: String?
        if let pinnedSkill {
            try activate(allowTools ? loadSkill(pinnedSkill) : withConversationSkills { try skills.activateTextOnly(pinnedSkill) })
        } else if voice == nil, allowTools, conversationToolsEnabled, pinnedGroup == nil, index - 2 >= contextStart,
                  items[index - 3].unavailable != true,
                  items[index - 2].allowsCardContinuation, let recent = items[index - 2].recentCard,
                  let skill = try? loadSkill(recent.skillID), skill.id == recent.skillID,
                  skill.standaloneCard {
            // Expose the last card alongside the regular catalog for
            // one follow-up. No tool execution, automatic pin or MCP session.
            try activate(skill, continuing: true)
            if recent.rendered { previousRenderer = skill.id }
        }
        let toolPreferences = conversationToolPreferences
        if voice == nil, allowTools, conversationToolsEnabled, toolPreferences.mcpEnabled, pinnedSkill == nil,
           let server = hub.serverForDiscovery(question: items[index - 1].text, pinned: pinnedGroup, allowed: toolPreferences.manualMCPRoutes) {
            self[response: index].status = "Получаю инструменты \(server)…"
            do {
                _ = try await hub.discoverMCP(server: server, query: nil, allowed: toolPreferences.manualMCPRoutes)
            } catch {
                try Task.checkCancellation()
                // A pinned server is a requirement. Opportunistic discovery
                // should not prevent an ordinary reply or disable other servers.
                guard pinnedGroup == nil, !(error is CancellationError) else { throw error }
                plan.unavailableMCP = server
                hub.discovered[server] = nil
                self[response: index].activities.append(.init(name: ToolActivity.label("mcp_list"), detail: server,
                    privateRead: false, result: error.localizedDescription, failed: true))
            }
            try Task.checkCancellation()
        } else if voice == nil, request.remote == nil, allowTools, conversationToolsEnabled, toolPreferences.mcpEnabled,
                  pinnedSkill == nil, pinnedGroup == nil {
            hub.exposeCachedLocalTools(allowed: toolPreferences.manualMCPRoutes)
        }
        let deferTools = request.remote.map(OpenAIResponses.supportsAdditionalTools) ?? (request.model?.family == .lfm3)
        var folderLookup: FolderLookup?
        var messages = [items[index - 1].turn(vision: request.capabilities.vision)]
        if voice == nil, request.model?.family != .joyCaption, chatFolder != nil, pinnedSkill == nil,
           pinnedGroup == nil || pinnedGroup == .files {
            self[response: index].status = "Ищу в папке…"
            let evidence = try await lookupFolder(question: items[index - 1].text, limit: request.limit,
                                                    historyStart: max(contextStart, memory.start))
            self[response: index].status = nil
            self[response: index].fileEvidence = evidence.files
            self[response: index].fileSearchNote = evidence.note
            folderLookup = evidence
        }
        let usesJoyCaption = request.model?.family == .joyCaption
        let runtime = Self.runtimeDescription(profile: request.remote, localID: request.model?.id ?? "",
                                              limit: request.limit, vision: request.capabilities.vision)
        var previousCalls = Set<String>()
        var toolBudget = ToolCallBudget()
        let searchProvider = toolPreferences.searchProvider
        let links = ArticleLinks(items[index - 1].text, offline: searchProvider == .noikos)
        let internetRestricted = links.forbidsInternet
        plan.blockOnlineWeb = internetRestricted && searchProvider != .noikos
        var allowedReadURLs = Set<URL>()
        var didReadPage = false
        var readingFinished = false
        var voiceToolLimitReached = false
        var repairs = 0
        var toolNamesByStep: [[String]] = []
        var guidanceByStep = [ChatGuidance]()
        var generationByStep = [ChatGeneration]()
        // A chain is one user turn. Keep any compaction provisional until
        // the chain finishes, including retries of malformed calls.
        var pendingMemory = memory

        var initialTurns = messages.count
        var firstRound = true
        var undoConfirmation: String?
        while true {
            try Task.checkCancellation()
            var tools = readingFinished || voiceToolLimitReached ? [] : try toolCatalog(plan)
            plan.awaitsLink = !links.forbidsReading && links.urls.isEmpty && allowedReadURLs.isEmpty &&
                tools.contains { $0.name == "web_read" }
            if links.forbidsReading || (links.urls.isEmpty && allowedReadURLs.isEmpty) {
                tools.removeAll { $0.name == "web_read" }
            }
            if didReadPage { tools.removeAll { $0.name != "web_read" } }
            request.prepareCreationTools(&tools, current: messages)
            if searchProvider == .noikos, let readerIndex = tools.firstIndex(where: { $0.name == "web_read" }) {
                let allowFresh = toolPreferences.noikosAllowsFreshRead && hub.noikosAllowsFreshRead && !internetRestricted && voice == nil
                tools[readerIndex] = CoreToolSpecs.savedWebRead(allowFresh: allowFresh)
            }
            if let screenControl, firstRound, allowTools, conversationToolsEnabled {
                tools += screenControl.tools
            }
            plan.savedSearchReadAttempted = searchProvider == .noikos && !allowedReadURLs.isEmpty ? didReadPage : nil
            let (system, guidance, initialGeneration) = responseInstructions(
                plan: plan, tools: tools, role: role, screenContext: screenContext,
                offersLook: screenControl?.inspect != nil, usesJoyCaption: usesJoyCaption,
                runtime: runtime, hasImages: !messages[0].images.isEmpty,
                previousRenderer: previousRenderer, atLimit: voiceToolLimitReached
            )
            var generation = initialGeneration
            if firstRound, let folderLookup {
                messages = folderLookup.turns(for: messages[0], request: request, tools: tools)
                initialTurns = messages.count
            }
            let usedIDs = Set(messages.compactMap(\.callID))
            let answer: Reply
            let generatedWith: [String]?
            if let undoConfirmation {
                self[response: index].text = undoConfirmation
                answer = Reply(text: undoConfirmation)
                generatedWith = nil
            } else {
                (answer, generatedWith) = try await nextReply(
                    request, system: system, messages: &messages, tools: tools,
                    allowEmpty: items[index].hasOutput, completed: previousCalls,
                    usedIDs: usedIDs, repairs: &repairs, pendingMemory: &pendingMemory, generation: &generation,
                    screenControl: screenControl
                )
            }
            try Task.checkCancellation()
            if generatedWith == nil { generation = ChatGeneration(.automatic) }
            let names = generatedWith ?? []
            if let screenControl, firstRound, repairs == 0, allowTools, conversationToolsEnabled,
               answer.calls.count == 1, let call = answer.calls.first, call.name == ScreenRequestControl.look.name,
               names.contains(call.name) {
                try await answerScreenQuestion(screenControl, index: index)
                commitMemory(pendingMemory)
                return
            }
            firstRound = false
            if names.contains(ToolSpec.activationName) {
                let excluded = excludedSkillIDs(voice: voice)
                let ids = conversationSkills.map(\.id).filter { !excluded.contains($0) }
                generation.indexedSkills = skills.bundledIDs(in: ids)
            }
            toolNamesByStep.append(names)
            guidanceByStep.append(guidance)
            generationByStep.append(generation)
            guard !answer.calls.isEmpty else {
                // Commit the exact evidence the model saw. The display keeps the full sources.
                self[response: index].toolTurns = messages.dropFirst(initialTurns).map { turn in
                    var turn = turn
                    turn.reasoning = ""
                    turn.responseItems = nil
                    return turn
                }
                if items[index].toolResponseFailed != true {
                    self[response: index].toolNamesByStep = toolNamesByStep
                    self[response: index].guidanceByStep = guidanceByStep
                    self[response: index].generationByStep = generationByStep
                }
                commitMemory(pendingMemory)
                return
            }
            self[response: index].text = ""

            var toolRound = [Turn(role: "assistant", text: answer.text, calls: answer.calls)]
            let savedStart = items[index].toolTurns.count
            for call in answer.calls {
                try Task.checkCancellation()
                previousCalls.insert(call.name + Self.json(call.arguments))
                let result: String
                var introducedTools: [String]?
                do {
                    let available = try toolCatalog(plan)
                    guard available.contains(where: { $0.name == call.name }) else {
                        throw NoikosError("Инструмент больше недоступен.")
                    }
                    let continuationNotice = toolBudget.record(call.name)
                    if voice != nil, continuationNotice != nil {
                        voiceToolLimitReached = true
                        break
                    }
                    let includeKiwix = searchProvider == .noikos && call.name == "web_search" &&
                        pinnedGroup == nil && pinnedSkill == nil && !active.values.contains(where: \.isAuthored) &&
                        available.contains(where: ToolGroup.kiwix.includes)
                    result = try await execute(call, remote: request.remote != nil, limit: request.limit,
                                               preceding: messages + toolRound, voice: voice,
                                               allowedReadURLs: allowedReadURLs, includeKiwix: includeKiwix,
                                               continuationNotice: continuationNotice, budget: &toolBudget)
                    if call.name == "web_search", let pages = items[index].activities.last?.search?.pages {
                        allowedReadURLs.formUnion(pages.map(\.url))
                        if deferTools, plan.awaitsLink, !allowedReadURLs.isEmpty { introducedTools = ["web_read"] }
                    }
                    if call.name == SkillLibrary.activationName {
                        plan.renderedInstantSkills.formUnion(active.values.filter(\.instant).map(\.id))
                    } else if let skill = active.values.first(where: { $0.instant && $0.tool?.name == call.name }) {
                        plan.renderedInstantSkills.insert(skill.id)
                    }
                    if deferTools,
                       call.name == SkillLibrary.activationName || call.name == "mcp_list",
                       let updated = try? toolCatalog(plan) {
                        let prior = Set(available.map(\.name))
                        let added = updated.map(\.name).filter { !prior.contains($0) }
                        if !added.isEmpty { introducedTools = added }
                    }
                } catch let error where error is ToolApprovalDenied || error is ActionCheckpointFailure ||
                    error is MCPHTTP.UnconfirmedResult {
                    throw error
                } catch let error as ToolHub.WebUnavailable {
                    // A provider failure affects only this answer. Never silently
                    // change the source selected by the user or a pinned skill.
                    plan.webUnavailable = pinnedGroup == nil && pinnedSkill == nil &&
                        tools.contains(where: ToolGroup.kiwix.includes)
                    if plan.webUnavailable {
                        result = Self.json([
                            "error": ChatDefaults.current.repair.webUnavailable,
                            "next_step": ChatDefaults.current.repair.offlineFallback
                        ])
                    } else {
                        result = Self.json(["error": error.localizedDescription])
                    }
                } catch {
                    try Task.checkCancellation()
                    var failure = ["error": error.localizedDescription]
                    if call.name == "reminder_add" || call.name == "reminder_edit" {
                        failure["next_step"] = "Запись не сохранена. Исправь параметры по просьбе пользователя и повтори. Для повтора передай due_at в формате HH:mm. Если данных мало, уточни. Не сообщай об успехе."
                    }
                    if call.name == "web_read" {
                        failure["tool"] = call.name
                        if call.arguments["fresh"] as? Bool == true {
                            failure["next_step"] = "Ответь по уже полученным сохранённым источникам, если их достаточно. Укажи, что подтвердить не удалось."
                        } else if searchProvider == .noikos && toolPreferences.noikosAllowsFreshRead && hub.noikosAllowsFreshRead && !internetRestricted && voice == nil {
                            failure["next_step"] = "Если нужна именно эта страница, можно запросить её оригинал с fresh=true."
                        } else {
                            failure["next_step"] = "Сообщи причину сбоя. Если нужен текст страницы, предложи прислать его или приложить файл."
                        }
                    }
                    result = Self.json(failure)
                }
                if call.name == "web_read" {
                    // Page content can lead only to another saved read within the original allowlist.
                    didReadPage = true
                    readingFinished = searchProvider != .noikos ||
                        call.arguments["fresh"] as? Bool == true
                }
                let outcome = Turn(role: "tool", text: result, callID: call.id, introducedTools: introducedTools)
                toolRound.append(outcome)
                // A later call can be declined or interrupted. Checkpoint only
                // completed pairs, without recording unapproved arguments.
                if toolRound.count == 2 {
                    self[response: index].toolTurns.append(Turn(role: "assistant", text: ""))
                }
                self[response: index].toolTurns[savedStart].calls.append(call)
                self[response: index].toolTurns.append(outcome)
                if let activity = items[index].activities.last,
                   activity.callID == call.id, activity.writeState == .completed {
                    try await checkpointWrite(row: index, completed: true)
                }
            }
            if voiceToolLimitReached {
                let completedCount = toolRound.count - 1
                guard completedCount > 0 else {
                    toolNamesByStep.removeLast()
                    guidanceByStep.removeLast()
                    generationByStep.removeLast()
                    continue
                }
                // Send only paired calls and results. The original response
                // items can still include the calls skipped at the limit.
                toolRound[0].calls = Array(answer.calls.prefix(completedCount))
            } else {
                toolRound[0].reasoning = answer.reasoning
                toolRound[0].responseItems = answer.responseItems
            }
            messages.append(contentsOf: toolRound)
            // Confirm a standalone cancellation from the receipt, without a second inference.
            if answer.calls.count == 1, answer.calls.first?.name == ReminderSkillTools.undoName {
                undoConfirmation = items[index].reminderReceipts?.last?.undoConfirmation
            }
            if request.settings.autoCompact {
                ContextMemory.balanceSearchChain(&messages, limit: request.limit)
            }
        }
    }

    // Validate the full batch before the first action. Completed calls remain paired with their results during repair.
    private func nextReply(_ request: GenerationRequest, system: String, messages: inout [Turn],
                           tools: [ToolSpec], allowEmpty: Bool, completed: Set<String>,
                           usedIDs: Set<String>, repairs: inout Int, pendingMemory: inout ContextMemory,
                           generation: inout ChatGeneration, screenControl: ScreenRequestControl?) async throws -> (Reply, [String]?) {
        let row = items.count - 1
        let turnID = items[row].id
        let previousText = items[row].text
        let repair = ChatDefaults.current.repair
        var feedback = ""
        let initialCount = messages.count
        defer { messages.removeLast(messages.count - initialCount) }
        while true {
            try Task.checkCancellation()
            let issue: String
            var rejected: Reply?
            do {
                var menu = tools
                var instruction = system
                if repairs > 0, menu.contains(where: { ScreenRequestControl.reserved($0.name) }) {
                    menu.removeAll { ScreenRequestControl.reserved($0.name) }
                    instruction += "\n" + ScreenRequestControl.unavailableInstruction
                }
                let answer = try await respond(request, system: instruction + feedback, current: &messages,
                                               tools: menu, streamText: true,
                                               candidate: &pendingMemory, generation: &generation)
                do {
                    try Self.validateCalls(answer.calls, tools: menu, completed: completed, usedIDs: usedIDs)
                } catch let failure as RejectedArguments {
                    rejected = answer
                    throw LocalEngineError.invalidToolArguments(failure.detail)
                }
                if let screenControl, let call = answer.calls.first, ScreenRequestControl.reserved(call.name) {
                    let confirmed = try await confirmsScreenLook(screenControl, row: row, turnID: turnID,
                                                                    scope: Self.historyScope(for: request.remote))
                    guard confirmed else {
                        throw LocalEngineError.invalidToolArguments(ScreenRequestDefaults.current.context.unconfirmed)
                    }
                }
                return (answer, menu.map(\.name))
            } catch LocalEngineError.invalidToolCall {
                issue = LocalEngineError.invalidToolCall.localizedDescription
            } catch LocalEngineError.invalidToolArguments(let reason) {
                issue = reason
            } catch LocalEngineError.emptyReply where allowEmpty {
                return (Reply(text: ""), nil)
            } catch LocalEngineError.emptyReply where !tools.isEmpty || !completed.isEmpty || !feedback.isEmpty {
                issue = repair.incomplete
            }
            try Task.checkCancellation()
            self[response: row].text = previousText
            self[response: row].activities.append(.init(name: repair.checking, detail: "", privateRead: false,
                                               result: issue, failed: true))
            guard repairs < repair.attempts else {
                pendingMemory = memory
                self[response: row].recentCard = nil
                self[response: row].toolResponseFailed = true
                let note = repair.failed + issue
                self[response: row].text += note
                return (Reply(text: note), nil)
            }
            repairs += 1
            // The feedback and rejected call are transient. A later successful
            // repair is context for subsequent rounds, not an unassisted choice.
            generation = ChatGeneration(.repair)
            let nextStep = repairs == 1 ? repair.first : repair.next
            let correction = issue + repair.retry + nextStep
            if let rejected, let call = rejected.calls.first, !messages.contains(where: { $0.callID == call.id }) {
                // Preserve the model's own proposal next to the validation error.
                // These turns are for this retry only. Nothing was executed.
                messages.append(Turn(role: "assistant", text: rejected.text, calls: [call], reasoning: rejected.reasoning,
                                     responseItems: rejected.calls.count == 1 ? rejected.responseItems : nil))
                messages.append(Turn(role: "tool", text: Self.json(["error": correction]), callID: call.id))
            } else {
                feedback = "\n" + correction
            }
        }
    }

    private struct RejectedArguments: Error {
        let detail: String
    }

    private static func validateCalls(_ calls: [ToolCall], tools: [ToolSpec], completed: Set<String>, usedIDs: Set<String>) throws {
        // The editor can hold a single draft. Reject incompatible batches
        // before any action runs instead of partially applying them.
        guard calls.count(where: { $0.name == SkillDraft.creationTool.name }) <= 1 else {
            throw LocalEngineError.invalidToolArguments("За один ответ можно подготовить один черновик навыка.")
        }
        guard calls.count == 1 || !calls.contains(where: { ScreenRequestControl.reserved($0.name) }) else {
            throw LocalEngineError.invalidToolArguments("Действие с экраном должно быть единственным вызовом.")
        }
        guard calls.count == 1 || !calls.contains(where: { $0.name == "web_read" }) else {
            throw LocalEngineError.invalidToolArguments("Чтение страницы должно быть единственным вызовом на шаге.")
        }
        var seen = completed
        var ids = usedIDs
        for call in calls {
            guard !call.id.isEmpty, ids.insert(call.id).inserted else {
                throw LocalEngineError.invalidToolArguments("Каждому вызову нужен уникальный ID.")
            }
            guard let spec = tools.first(where: { $0.name == call.name }) else {
                throw LocalEngineError.unavailableTool(call.name, tools: tools)
            }
            guard seen.insert(call.name + json(call.arguments)).inserted else {
                throw LocalEngineError.invalidToolArguments("Повтор одного вызова «\(call.name)» с теми же данными. Используй уже полученный результат или выбери другой шаг.")
            }
            do {
                try SkillSchema.validate(call.arguments, against: spec.schema, path: call.name)
            } catch {
                var detail = error.localizedDescription
                if call.name == ChatToolCatalog.toolName,
                   tools.contains(where: { $0.name == SkillLibrary.activationName }) {
                    detail += " Для запуска навыка или карточки вызови \(SkillLibrary.activationName) с полем name."
                }
                // Only echo a single, well-framed proposal for an allowed
                // function. Unknown keys cannot safely form XML parameter tags.
                if calls.count == 1,
                   let fields = spec.schema["properties"] as? [String: Any],
                   call.arguments.keys.allSatisfy({ fields[$0] != nil }), json(call.arguments).utf8.count <= 1024 {
                    throw RejectedArguments(detail: detail)
                }
                throw LocalEngineError.invalidToolArguments(detail)
            }
            let required = spec.schema["required"] as? [String] ?? []
            for key in required {
                if let text = call.arguments[key] as? String, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw LocalEngineError.invalidToolArguments("В вызове «\(call.name)» поле «\(key)» не должно быть пустым.")
                }
            }
        }
    }

    static func json(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
