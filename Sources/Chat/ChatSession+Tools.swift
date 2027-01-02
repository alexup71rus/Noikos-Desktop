import Foundation

extension ChatSession {
    func loadSkill(_ id: String) throws -> ActiveSkill {
        try withConversationSkills {
            try skills.activate(ToolCall(name: SkillLibrary.activationName, arguments: ["name": id]))
        }
    }

    // Explicit local preview from the picker. It never submits a prompt,
    // changes the selected tool or registers a skill server.
    func openCard(_ id: String) async throws -> Artifact {
        try Task.checkCancellation()
        return try skills.standaloneCard(id)
    }

    func updateActiveServers() {
        hub.setSkillServers(active.values.flatMap(\.servers), generic: active.values.flatMap(\.genericServers))
    }

    func activate(_ skill: ActiveSkill, callID: String? = nil, continuing: Bool = false,
                          voice: VoiceSources? = nil) throws {
        if let voice {
            guard let info = conversationSkills.first(where: { $0.id == skill.id }), !voice.excludes(info),
                  skill.servers.isEmpty else { throw NoikosError("Навык недоступен в голосовом режиме.") }
        }
        try SkillRuntime.check(skill)
        if let tool = skill.renderer, tool.name == ChatToolCatalog.toolName || hub.specs(preferences: conversationToolPreferences).contains(where: { $0.name == tool.name }) {
            throw NoikosError("Имя инструмента навыка совпадает со встроенным.")
        }
        let previous = active
        var updated = skill.isAuthored ? [:] : previous
        updated[skill.id] = skill
        setActiveSkills(updated)
        do {
            try checkSources(for: skill, tools: conversationToolSpecs(voice: voice), voice: voice)
        } catch {
            setActiveSkills(previous)
            throw error
        }
        if !continuing && skill.standaloneCard {
            self[response: items.count - 1].recentCard = .init(skillID: skill.id, callID: callID)
        }
    }

    func checkSources(for skill: ActiveSkill, tools: [ToolSpec], voice: VoiceSources? = nil) throws {
        if let source = skill.source, !tools.contains(where: source.includes) {
            throw NoikosError("Источник «\(source.rawValue)» недоступен. Проверьте настройки.")
        }
        guard skill.servers.isEmpty || conversationToolPreferences.mcpEnabled && hub.mcpEnabled && skill.servers.allSatisfy(conversationMCPApproved) else {
            throw NoikosError("Включите MCP и разрешите серверы навыка в настройках «Серверы MCP».")
        }
        let names = Set(tools.map(\.name))
        var required = skill.requestedTools
        if let voice {
            if skill.source == .facts { required.subtract(["fact_add", "fact_delete", "fact_update"]) }
            if voice.reminders && skill.id == "reminders" && skills.isBundled(skill.id) {
                required.remove("reminder_edit")
            }
        }
        if let missing = required.sorted().first(where: { !names.contains($0) }) {
            throw NoikosError("Инструмент «\(missing)» недоступен. Проверьте разрешения и включённые навыки.")
        }
    }

    // Opening the bundled skill is part of the spoken request. Never treat a
    // completed write or a lookup from another source as navigation.
    private func onlyReminderSetup(beforeCurrentCallIn reply: ChatItem) -> Bool {
        let remindersOnly = active.count == 1 && active["reminders"] != nil
        let setupIDs = Set(reply.toolTurns.flatMap(\.calls).filter {
            $0.name == SkillLibrary.listingName || ($0.name == SkillLibrary.activationName && remindersOnly)
        }.map(\.id))
        return reply.activities.dropLast().allSatisfy {
            $0.failed || ($0.writeState == nil && $0.callID.map(setupIDs.contains) == true)
        }
    }

    func execute(_ call: ToolCall, remote: Bool, limit: Int, preceding: [Turn], voice: VoiceSources?,
                 allowedReadURLs: Set<URL>, includeKiwix: Bool,
                 continuationNotice: String?, budget: inout ToolCallBudget) async throws -> String {
        let row = items.count - 1
        let idx = items[row].activities.count
        let isUndo = call.name == ReminderSkillTools.undoName
        let binding = withConversationSkills { runtime.binding(call.name) }
        let toolPreferences = conversationToolPreferences
        let renderer = active.values.first(where: { $0.renderer?.name == call.name })
        let permission = hub.permissionRevision
        let mcpCall = !isUndo && binding == nil && renderer == nil && !ToolSpec.workspaceActions.contains(call.name) ? try hub.proposal(for: call) : nil
        let writesFolder = FolderChanges.handles(call.name)
        let makesCreation = ChatCreation.handles(call.name)
        let detail = writesFolder || makesCreation ? "" : Self.json(mcpCall?.arguments ?? call.arguments)
        let mcpTitle = mcpCall.map { $0.command.route.server + " · " + $0.command.name }
        let localSearch = toolPreferences.searchProvider == .noikos && ToolGroup.web.toolNames.contains(call.name)
        let searchTitle = includeKiwix ? "Noikos Search + Kiwix" : "Noikos Search"
        let title = isUndo ? "Отменить последнее напоминание" : localSearch ? searchTitle : mcpTitle ?? binding?.title ?? conversationSkills.first { $0.artifactTool == call.name }?.title ?? ToolActivity.label(call.name)
        self[response: row].status = nil
        let readsPersonalData = localSearch || call.name == "read_chat_creation" || mcpCall != nil || binding?.destination != nil ||
            (binding?.privateRead ?? (call.name.hasPrefix("library_") || ["fact_search", "kiwix_search"].contains(call.name)))
        let hasPrivateContext = !items[row - 1].attachments.isEmpty || items[row].fileEvidence?.isEmpty == false ||
            items[row].activities.contains { $0.privateRead && !$0.failed }
        let mutates = isUndo || writesFolder || mcpCall != nil || binding?.destination != nil ||
            (binding?.mutates ?? ["fact_add", "fact_delete", "fact_update", "mcp_call"].contains(call.name))
        self[response: row].activities.append(.init(name: title, detail: detail, privateRead: readsPersonalData,
                                                   writeState: mutates ? .awaitingApproval : nil, callID: call.id))
        var announced = false
        func beganReading() {
            guard voice != nil, let source = VoiceCue(tool: call.name) else { return }
            announced = true
            voiceLookup.send((items[row].id, .started(source)))
        }
        defer {
            if announced {
                voiceLookup.send((items[row].id, .finished(failed: items[row].activities[idx].failed)))
            }
        }
        do {
            let freshURL = try hub.freshWebReadURL(call, question: items[row - 1].text, allowedURLs: allowedReadURLs, preferences: toolPreferences)
            let reminder = binding?.owner == "reminders" ? try hub.nativeSkills.reminders.proposal(call) : nil
            let undo = isUndo ? recentReminder : nil
            if isUndo && (undo == nil || !call.arguments.isEmpty) {
                throw NoikosError("Можно отменить только последнее недавнее напоминание из этого чата, без параметров.")
            }
            let preview = writesFolder ? try await previewChanges(call) : nil
            let privateRead = remote && readsPersonalData
            let outbound = !localSearch && (binding?.network ?? ToolGroup.web.toolNames.contains(call.name))
            let searchProvider = toolPreferences.searchProvider
            let voiceWeather = voice?.weather == true && active.values.allSatisfy { skills.isBundled($0.id) } &&
                binding.map { hub.isBuiltInWeather($0, skills: skills) } == true
            // Spoken creation and its one-shot undo need no second interaction.
            let spokenAdd = call.name == "reminder_add" && reminder != nil
                && binding?.declaration.native == true && skills.isBundled("reminders")
            let handsFree = voice?.reminders == true && (spokenAdd || undo != nil) && !hasPrivateContext
                && onlyReminderSetup(beforeCurrentCallIn: items[row])
            if (mutates && !handsFree) || freshURL != nil || (outbound && hasPrivateContext && !voiceWeather) || continuationNotice != nil {
                // The voice workflow has no approval surface.
                guard voice == nil else { throw ToolApprovalDenied() }
                var explanation = continuationNotice.map { $0 + "\n\n" } ?? ""
                if privateRead { explanation += "Результат получит внешний сервер модели.\n\n" }
                if let destination = mcpCall?.destination {
                    explanation += "MCP · \(destination)\n\n"
                } else if let server = binding?.declaration.server, let tool = binding?.declaration.remoteName {
                    explanation += "MCP · \(server.displayEndpoint) → \(tool)\n\n"
                } else if call.name == "web_search", !localSearch {
                    explanation += "Запрос получит \(searchProvider.rawValue).\n\n"
                } else if let freshURL {
                    explanation += "Загрузить оригинал страницы из интернета:\n\(freshURL.absoluteString)\n\n"
                } else if outbound { explanation += "Этот запрос будет отправлен в интернет.\n\n" }
                if call.name == "fact_add", hub.facts.count == ToolHub.factLimit, let oldest = hub.facts.last {
                    explanation += "Память заполнена. Новый факт заменит «\(oldest.text)».\n\n"
                }
                self[response: row].interruption = .approvalNotGranted
                saveChat(changedFrom: row)
                let info = undo.map { [$0.title, $0.when, $0.destination].joined(separator: "\n") }
                    ?? reminder?.detail ?? (preview == nil ? call.approvalDetail(fallback: detail) : (chatFolder?.name ?? ""))
                let approved = await requestApproval(title: title, detail: explanation + info,
                                                     files: preview?.files ?? [],
                                                     continuesSearch: continuationNotice != nil && !mutates && freshURL == nil && !outbound)
                try Task.checkCancellation()
                let keepLookups = items[row].completedWriteIDs.isEmpty && items[row].toolTurns.contains { turn in
                    turn.calls.contains { ChatReplay.retains($0.name, live: false) }
                }
                if approved || keepLookups || freshURL != nil { self[response: row].interruption = nil }
                guard approved else {
                    if freshURL != nil { throw NoikosError("Загрузка оригинала отменена.") }
                    throw ToolApprovalDenied()
                }
                budget.recordApproval(for: call.name)
            }
            if mutates {
                self[response: row].activities[idx].writeState = .executing
                try await checkpointWrite(row: row, completed: false)
            }
            try Task.checkCancellation()
            var photo: FileEvidence?
            let result: String
            guard conversationToolsEnabled else { throw NoikosError("Инструменты выключены.") }
            if let undo {
                guard recentReminder == undo else { throw NoikosError("Напоминание изменилось или больше недоступно.") }
                let output = try hub.nativeSkills.reminders.undo(undo, chatID: folderSessionID)
                self[response: row].reminderProblem = nil
                self[response: row].reminderReceipts = output.reminder.map { [$0] }
                self[response: row].activities[idx].resolvedPlace = output.detail
                result = output.text
            } else if let preview {
                result = try await applyChanges(preview)
                self[response: row].recordFileResult(result, at: idx)
                return result
            } else if makesCreation {
                let output = try ChatCreation.perform(call, previous: latestCreation)
                if let value = output.creation { self[response: row].recordCreation(value) }
                self[response: row].activities[idx].result = call.name == "read_chat_creation" ? "Исходник прочитан." : output.result
                return output.result
            } else if let mcpCall {
                let receipt = try await hub.executeApproved(mcpCall)
                result = conversationToolsEnabled ? receipt ?? Self.hiddenReceipt : Self.hiddenReceipt
            } else if let binding {
                guard (binding.destination == nil || permission == hub.permissionRevision), withConversationSkills({ runtime.isCurrent(binding) }) else { throw NoikosError("Инструмент навыка отключён.") }
                beganReading()
                let output = try await binding.invoke(reminder?.call ?? call, hub: hub, chatID: folderSessionID)
                if let receipt = output.reminder {
                    self[response: row].reminderProblem = nil
                    self[response: row].reminderReceipts = (self[response: row].reminderReceipts ?? []) + [receipt]
                }
                // A returned receipt survives cancellation. Re-check permission before presenting it.
                if !mutates { try Task.checkCancellation() }
                if conversationToolsEnabled, (binding.destination == nil || permission == hub.permissionRevision), withConversationSkills({ runtime.isCurrent(binding) }) {
                    let response = withConversationSkills { runtime.present(output, via: binding) }
                    if let card = response.card {
                        self[response: row].artifacts.append(card)
                        self[response: row].recordCard(output.text)
                    }
                    if let source = output.source, !items[row].sources.contains(where: { $0.url == source }) {
                        self[response: row].sources.append(SearchPage(title: binding.title, url: source))
                    }
                    self[response: row].activities[idx].resolvedPlace = output.detail
                    result = response.text
                } else {
                    guard mutates else { throw NoikosError("Инструмент навыка отключён.") }
                    result = Self.hiddenReceipt
                }
            } else if call.name == SkillDraft.creationTool.name {
                stageSkillDraft(try SkillDraft.proposal(call))
                result = "Черновик готов. Только пользователь может сохранить его в редакторе."
            } else if call.name == SkillLibrary.listingName {
                result = withConversationSkills {
                    skills.catalog(call.arguments, excluding: Set(active.keys).union(excludedSkillIDs(voice: voice)))
                }
            } else if call.name == SkillLibrary.activationName {
                let skill = try withConversationSkills { try skills.activate(call) }
                try activate(skill, callID: call.id, voice: voice)
                if skill.instant {
                    result = "Открыта карточка «" + (call.arguments["name"] as? String ?? skill.id) + "»."
                } else if let tool = skill.renderer {
                    result = "Карточка ещё не показана. Для показа вызови " + tool.name + "."
                } else {
                    result = "Навык активен. Инструкции подключены."
                }
                if skill.instant {
                    let artifact = try skill.render([:])
                    self[response: row].artifacts.append(artifact)
                    self[response: row].recordCard("Открыта карточка «" + artifact.title + "».")
                }
            } else if let skill = renderer {
                try Task.checkCancellation()
                guard conversationToolsEnabled, active[skill.id]?.renderer?.name == call.name else {
                    throw NoikosError("Инструмент навыка отключён.")
                }
                let artifact = try skill.render(call.arguments)
                if skill.standaloneCard {
                    let previous = items[row].recentCard
                    self[response: row].recentCard = .init(skillID: skill.id,
                                                  callID: previous?.skillID == skill.id ? previous?.callID : nil,
                                                  rendered: true)
                }
                self[response: row].artifacts.append(artifact)
                let shown = "Карточка «" + artifact.title + "» показана в чате."
                result = shown + " " + (artifact.initialResult ?? "Дальнейшие действия в ней видит только пользователь.")
                self[response: row].recordCard(skill.instant ? "Открыта карточка «" + title + "»." : detail)
            } else if voice == nil, conversationToolsEnabled, chatFolder != nil, ToolGroup.files.toolNames.contains(call.name) {
                let occupied = max(usage, ContextMemory.estimatedTokens(preceding))
                let free = ContextUsage(tokens: occupied, limit: limit).hardInputLimit - occupied
                result = try await readFromFolder(call, resultBytes: min(limit, max(225, free - 128)) * 2) { photo = $0 }
            } else {
                guard conversationToolSpecs(voice: voice).contains(where: { $0.name == call.name }) else {
                    throw NoikosError("Инструмент больше недоступен.")
                }
                let response = try await hub.execute(call, question: items[row - 1].text, allowedReadURLs: allowedReadURLs,
                                                     contextLimit: limit, freshReadApproved: freshURL != nil,
                                                     preferences: toolPreferences, onRead: beganReading,
                                                     onPhoto: { photo = $0 })
                if !mutates { try Task.checkCancellation() }
                if call.name == "kiwix_search" {
                    let match = try JSONDecoder().decode(KiwixResults.self, from: Data(response.utf8))
                    let evidence = SearchEvidence(provider: "Kiwix", articles: match.results, unavailable: match.unavailable)
                    self[response: row].activities[idx].search = evidence
                    result = ContextMemory.searchResult(evidence, limit: limit, preceding: preceding)
                    let seen = Set(items[row].references.map(\.id))
                    self[response: row].references += match.results.filter { !seen.contains($0.id) }
                } else if ToolGroup.web.toolNames.contains(call.name) {
                    var evidence = try SearchEvidence.web(response)
                    if call.name == "web_read", call.arguments["offset"] != nil {
                        try evidence.pages.first?.checkContinuation(after: items[row].activities)
                    }
                    if includeKiwix, conversationToolsEnabled, hub.hasArchives(in: toolPreferences),
                       let query = call.arguments["query"] as? String {
                        let match = try? await hub.kiwix.search(query.trimmingCharacters(in: .whitespacesAndNewlines),
                                                                question: items[row - 1].text, allowedArchives: toolPreferences.kiwixArchives)
                        try Task.checkCancellation()
                        if hub.hasArchives(in: toolPreferences) {
                            evidence = SearchEvidence(provider: evidence.provider + " + Kiwix", pages: evidence.pages,
                                                      articles: match?.results ?? [], unavailable: match?.unavailable ?? ["Kiwix"])
                        }
                    }
                    if call.name == "web_search", let query = call.arguments["query"] as? String {
                        evidence.rankLocalResults(query: query)
                    }
                    if !evidence.articles.isEmpty {
                        let seen = Set(items[row].references.map(\.id))
                        self[response: row].references += evidence.articles.filter { !seen.contains($0.id) }
                    }
                    self[response: row].activities[idx].search = evidence
                    result = ContextMemory.searchResult(evidence, limit: limit, preceding: preceding,
                                                        readingPage: call.name == "web_read",
                                                        query: call.arguments["query"] as? String)
                    let seen = Set(items[row].sources.map(\.url))
                    self[response: row].sources += evidence.pages.filter { !seen.contains($0.url) }
                } else {
                    result = response
                }
            }
            if ToolGroup.files.toolNames.contains(call.name) {
                self[response: row].recordFiles(photo.map { [$0] } ?? FileEvidence.fromResult(result, tool: call.name))
            }
            self[response: row].activities[idx].result = result
            if mutates { self[response: row].activities[idx].writeState = .completed }
            return result
        } catch {
            if mutates {
                if error is MCPHTTP.UnconfirmedResult {
                    self[response: row].activities[idx].markUnknown()
                    throw error
                }
                self[response: row].activities[idx].writeState =
                    error is ToolApprovalDenied || error is CancellationError ? .declined : .failed
            } else if error is ToolApprovalDenied || error is CancellationError {
                self[response: row].activities[idx].writeState = .declined
            }
            self[response: row].activities[idx].failed = true
            self[response: row].activities[idx].result = error.localizedDescription
            if (isUndo || call.name == "reminder_add" || call.name == "reminder_edit"),
               !(error is ToolApprovalDenied || error is CancellationError) {
                let failure = isUndo ? "Напоминание не отменено. " : "Напоминание не сохранено. "
                self[response: row].reminderProblem = failure + error.localizedDescription
            }
            throw error
        }
    }

    private static var hiddenReceipt: String { "Действие выполнено. Инструмент отключён, подробности скрыты." }
}
