import Foundation

extension ChatSession {
    /// The saved tool menu and request digest already distinguish text and voice
    /// in existing chats. Don't persist another copy of a prompt or a KV cache.
    private func preferredMode(screen: ScreenViewing?, model: ModelFile) -> LocalOptions.ChatMode {
        if let screen, !screen.hasLocalVoice { return .text }
        if let lastChatMode { return lastChatMode }
        let start = max(contextStart, memory.start)
        for index in stride(from: items.count - 1, to: start, by: -2) {
            let answer = items[index]
            guard !answer.user, answer.removed != true, !answer.isLegacyScreenEvent,
                  answer.problem == nil, answer.interruption == nil else { continue }
            if answer.screenInspection == true { return .voice }
            guard let names = answer.toolNamesByStep?.first else { continue }
            if names.contains(ScreenRequestControl.look.name) { return .voice }
            if names.contains(SkillDraft.creationTool.name) || answer.guidanceByStep?.first?.group != nil {
                return .text
            }
            // With tools disabled, compare the ordinary voice input with its
            // existing digest. No inference and no lookup or capture is involved.
            if let digest = answer.generationByStep?.first?.fingerprint,
               let voice = try? historyTemplate(mode: .voice, model: model, screen: screen) {
                let prior = memory.historicalTurns(items, vision: conversationCapabilities.vision, replayTools: !voice.tools.isEmpty,
                                                   contextLimit: contextLimit, includingLatest: true)
                    .prefix { $0.0 < index - 1 }
                let prompt = memory.prompt(system: voice.system, history: Array(prior),
                                           current: [items[index - 1].turn(vision: conversationCapabilities.vision)],
                                           remindTools: !voice.tools.isEmpty)
                if ChatReplay.matchesFingerprint(digest, prompt: prompt, tools: voice.tools) { return .voice }
            }
            return .text
        }
        return .text
    }

    private func historyTemplate(mode: LocalOptions.ChatMode, model: ModelFile, screen: ScreenViewing?) throws
        -> (system: String, tools: [ToolSpec]) {
        let spoken = mode == .voice
        let enabled = conversationSupportsTools && conversationToolsEnabled
        let voice = spoken ? conversationVoiceSources : nil
        var plan = ChatToolPlan(pinnedSkill: nil, pinnedGroup: nil, allowTools: enabled, voice: voice)
        var tools = try toolCatalog(plan)
        // Direct links, pinned skills and tool results are only known at send time.
        // The native prefix check will reject a different tool menu.
        plan.awaitsLink = tools.contains { $0.name == "web_read" }
        tools.removeAll { $0.name == "web_read" }
        let offersLook = spoken && screen?.offersInspection(in: self) == true
        if enabled && offersLook { tools.append(ScreenRequestControl.look) }
        let (system, _, _) = responseInstructions(plan: plan, tools: tools, role: conversationRole.instructions,
            screenContext: spoken && screen?.enabled(in: self) == true ? screen?.context(for: self, spoken: true) : nil, offersLook: offersLook,
            usesJoyCaption: model.family == .joyCaption,
            runtime: Self.runtimeDescription(profile: nil, localID: model.id, limit: contextLimit, vision: conversationCapabilities.vision))
        return (system, tools)
    }

    func maintainLocalHistory(screen: ScreenViewing?, trigger: HistoryMaintenance.Trigger, modelMemory: ModelMemory,
                              progress: @escaping @Sendable (Int, Int) -> Void) async throws {
        guard let local = engine as? any LocalHistoryPreparing, conversationRemote == nil,
              let model = conversationModel, !checkingConversationModel, currentScope == Self.historyScope(for: nil),
              !localGenerationActive, historyAvailable, active.isEmpty,
              !items.isEmpty, items.count > memory.start || !memory.summary.isEmpty, items.count.isMultiple(of: 2) else { return }
        if configuration == nil { try await adapters.waitForSelection(for: model) }
        let mode = preferredMode(screen: screen, model: model)
        let (system, tools) = try historyTemplate(mode: mode, model: model, screen: screen)
        var tuning = conversationSettings
        if mode == .voice && conversationFastVoice { tuning.thinking = false }
        let request = GenerationRequest(model: model, remote: nil, settings: tuning, capabilities: conversationCapabilities, chatMode: mode,
                                        adapter: try conversationAdapter(for: model), compute: conversationCompute(for: model))
        let original = memory
        let last = items.last?.id
        func checkCurrent() throws {
            try Task.checkCancellation()
            guard !localGenerationActive, historyAvailable, items.last?.id == last,
                  conversationModel?.id == model.id, conversationRemote == nil, contextLimit == request.limit,
                  try conversationAdapter(for: model) == request.adapter,
                  currentScope == Self.historyScope(for: nil) else { throw CancellationError() }
        }
        let options = LocalOptions(contextLimit: request.limit, chatMode: mode, onPrefill: progress,
                                   adapter: request.adapter, compute: request.compute, residentOnly: true)
        var candidate = original
        var current = [Turn]()
        var estimated = false
        let (measured, _, prompt, _) = try await withFittingContext(
            request, system: system, current: &current, tools: tools, candidate: &candidate, betweenTurns: true
        ) { prompt, earlyLimit, measurement -> ContextUsage in
            try checkCurrent()
            let count: ContextUsage
            if prompt.contains(where: { !$0.images.isEmpty }) {
                // Never re-run a photo encoder in the background. Use the actual
                // completed round when available and keep the normal on-send check.
                let useReported = trigger == .answered && !compactingHistory && usage > 0
                estimated = !useReported || usageIsEstimate
                let tokens = useReported ? usage : ContextMemory.estimatedTokens(prompt, tools: tools)
                count = ContextUsage(tokens: tokens, limit: request.limit)
            } else {
                estimated = false
                count = try await local.prepareHistory(file: model.localURL, family: model.family, messages: prompt,
                                                       tools: tools, thinking: request.thinking, options: options, prefill: false)
            }
            try checkCurrent()
            measurement = count
            if earlyLimit && count.reachedCompactionThreshold || count.tokens > count.hardInputLimit {
                throw LocalEngineError.promptTooLong
            }
            return count
        }
        try checkCurrent()
        guard memory == original else { throw CancellationError() }
        clearCompactionInterruption()
        let changed = candidate != original
        if measured.tokens != usage || estimated != usageIsEstimate {
            recordUsage(measured.tokens, estimated: estimated)
        }
        if changed {
            // The new boundary and recap are complete. Commit before the slower
            // prefill, so interrupting it cannot lose a successful compaction.
            commitMemory(candidate)
            saveChat(changedFrom: items.count)
            endHistoryWork()
        }
        guard modelMemory.preloadEnabled && modelMemory.preloadHistoryEnabled, trigger != .answered || changed,
              !prompt.contains(where: { !$0.images.isEmpty }) else { return }
        modelMemory.historyPreparationProgress = 0
        _ = try await local.prepareHistory(file: model.localURL, family: model.family, messages: prompt, tools: tools,
                                           thinking: request.thinking, options: options, prefill: true)
    }

    func respond(_ request: GenerationRequest, system: String, current: inout [Turn],
                           tools: [ToolSpec], streamText: Bool,
                           candidate: inout ContextMemory, generation: inout ChatGeneration) async throws -> Reply {
        let currentRow = items.count - 2
        let (result, previous, prompt, window) = try await withFittingContext(
            request, system: system, current: &current, tools: tools, candidate: &candidate, betweenTurns: false
        ) { prompt, earlyLimit, measurement in
            try await generate(request, messages: prompt, tools: tools,
                               streamText: streamText, canCompact: earlyLimit, measurement: &measurement)
        }
        // Capture the successful pass only, after any compaction. Studio
        // checks the digest before edits and never imports the recap.
        generation.recordMenu(tools)
        generation.contextLimit = window
        generation.thinking = request.thinking
        generation.historyCount = previous.count(where: { $0.1.role == "user" })
        generation.briefBeforeDepth = candidate.briefToolsBefore.map { (currentRow - $0) / 2 }
        if let live = previous.last(where: { $0.1.calls.contains { $0.name == ToolSpec.activationName } }) {
            generation.liveCardDepth = (currentRow - live.0 + 1) / 2
        }
        if generation.source == .model {
            generation.fingerprint = ChatReplay.fingerprint(prompt, tools: tools)
        }
        return result
    }

    // The same retirement policy handles post-turn maintenance and an unexpectedly
    // large new question or tool result. Only the latter has an in-flight pair.
    private func withFittingContext<Result>(
        _ request: GenerationRequest, system: String, current: inout [Turn], tools: [ToolSpec],
        candidate: inout ContextMemory, betweenTurns: Bool,
        evaluate: ([Turn], Bool, inout ContextUsage?) async throws -> Result
    ) async throws -> (Result, [(Int, Turn)], [Turn], Int) {
        let currentRow = items.count - (betweenTurns ? 0 : 2)
        let autoCompact = request.settings.autoCompact
        var window = request.limit
        var allowSoftLimit = true
        if !betweenTurns, interruptedCompaction {
            // Don't restart the same just-cancelled recap in front of a short
            // follow-up. The hard limit is still enforced on every request.
            if request.remote == nil && current.count == 1 { allowSoftLimit = false }
            clearCompactionInterruption()
        }
        var includeRecap = true
        var includeInterruption = true
        let preserveCatalog = request.remote?.usesResponses == true && tools.contains { $0.name == SkillLibrary.listingName }
        func history(for memory: ContextMemory) -> [(Int, Turn)] {
            let turns = memory.historicalTurns(items, vision: request.capabilities.vision,
                                               replayTools: !tools.isEmpty, activeSkills: Set(active.keys),
                                               preserveCardCatalog: preserveCatalog, contextLimit: window,
                                               includingLatest: betweenTurns)
            let visible = includeInterruption ? turns : turns.filter {
                items[$0.0 | 1].interruption?.continuationNotice == nil
            }
            return withCreationReceipt(visible, request: request, tools: tools,
                                       end: items.count - (betweenTurns ? 0 : 2))
        }
        while true {
            try Task.checkCancellation()
            let previous = history(for: candidate)
            let exchanges = previous.count(where: { $0.1.role == "user" })
            let prompt = candidate.prompt(system: system, history: previous, current: current, includeRecap: includeRecap,
                                          remindTools: !tools.isEmpty)
            let earlyLimit = autoCompact && allowSoftLimit &&
                (exchanges > (betweenTurns ? 0 : 1) || !ContextMemory.searchCallIDs(current).isEmpty)
            var measurement: ContextUsage?
            do {
                if request.remote != nil {
                    recordUsage(ContextMemory.estimatedTokens(prompt, tools: tools), estimated: true)
                    let estimated = ContextUsage(tokens: usage, limit: window)
                    if earlyLimit ? estimated.reachedCompactionThreshold : usage > estimated.hardInputLimit {
                        measurement = estimated
                        throw LocalEngineError.promptTooLong
                    }
                }
                let result = try await evaluate(prompt, earlyLimit, &measurement)
                return (result, previous, prompt, window)
            } catch LocalEngineError.outputLimitReached {
                try Task.checkCancellation()
                if !betweenTurns, let partial = items.last, !partial.text.isEmpty {
                    commitMemory(candidate)
                }
                throw LocalEngineError.outputLimitReached
            } catch LocalEngineError.promptTooLong {
                try Task.checkCancellation()
                let tooLong = request.model?.family == .joyCaption
                    ? NoikosError("Запрос не помещается в контекст JoyCaption. Сократите текст, уберите часть фото или создайте новый чат с большим окном.")
                    : NoikosError("Запрос не помещается в контекст. Сократите вложение или создайте новый чат с большим окном.")
                guard autoCompact else {
                    if previous.isEmpty && candidate.summary.isEmpty { throw tooLong }
                    throw NoikosError("Контекст заполнен. Создайте новый чат с автосжатием или большим окном.")
                }

                let estimated = ContextMemory.estimatedTokens(prompt, tools: tools)
                let measured = measurement ?? ContextUsage(tokens: max(estimated, window - ContextUsage.reserve(in: window) + 1),
                                                           limit: window)
                window = measured.limit
                let softOnly = earlyLimit && measured.reachedCompactionThreshold &&
                    measured.tokens <= measured.hardInputLimit
                let occupancy = softOnly ? measured.tokens : max(measured.tokens, measured.hardInputLimit + 1)
                // Convert the measured deficit to the units used by the
                // cheap per-exchange estimate. Only the engine decides if it fits.
                let target = tools.isEmpty ? window * 3 / 4 : window * 2 / 3
                let saving = (occupancy - target) * estimated / occupancy + 1

                let searchIDs = ContextMemory.searchCallIDs(previous.map(\.1))
                if !searchIDs.isEmpty { candidate.briefSearchBefore = currentRow }
                if previous.contains(where: { $0.1.role == "tool" && !searchIDs.contains($0.1.callID ?? "") }) {
                    candidate.briefToolsBefore = currentRow
                }
                ContextMemory.compactActiveToolResults(&current, limit: window, includingLatest: false)
                let shorter = history(for: candidate)
                let compactPrompt = candidate.prompt(system: system, history: shorter, current: current,
                                                     includeRecap: includeRecap, remindTools: !tools.isEmpty)
                let saved = estimated - ContextMemory.estimatedTokens(compactPrompt, tools: tools)
                if saved >= saving || (saved > 0 && measurement == nil) { continue }

                // Prefer keeping recent exchanges. Always try making
                // room from older history before dropping the latest pair.
                let protected = min(HistoryDefaults.current.keepRecentPairs, max(0, exchanges - 1))
                let recapCost = includeRecap && candidate.summary.isEmpty ? ContextMemory.recapBytes(limit: window) / 3 : 0
                let retired = ContextMemory.retiredPrefix(shorter, saving: saving - saved + recapCost,
                                                          keepingRecent: protected)
                if !retired.isEmpty, protected > 0 || betweenTurns {
                    candidate = try await compact(request, memory: candidate, retired: retired, limit: window, betweenTurns: betweenTurns)
                    continue
                }

                if saved > 0 { continue }
                if softOnly {
                    allowSoftLimit = false
                    continue
                }
                let beforeTools = ContextMemory.estimatedTokens(current)
                ContextMemory.compactActiveToolResults(&current, limit: window, includingLatest: true)
                if ContextMemory.estimatedTokens(current) < beforeTools { continue }
                // Temporarily leave the recap out before dropping the last
                // completed exchange. It remains available for the next turn.
                if includeRecap, exchanges <= 1, !candidate.summary.isEmpty {
                    includeRecap = false
                    continue
                }
                let completed = retired.filter { items[$0.0 | 1].interruption?.continuationNotice == nil }
                if !completed.isEmpty {
                    candidate = try await compact(request, memory: candidate, retired: completed, limit: window, betweenTurns: betweenTurns)
                    includeRecap = true
                    continue
                }
                if !retired.isEmpty {
                    includeInterruption = false
                    continue
                }
                throw tooLong
            }
        }
    }

    private func compact(_ request: GenerationRequest, memory candidate: ContextMemory,
                         retired: [(Int, Turn)], limit: Int, betweenTurns: Bool) async throws -> ContextMemory {
        if betweenTurns {
            guard request.remote == nil else { throw CancellationError() }
            beginCompaction()
        } else {
            self[response: items.count - 1].status = "Сжимаю историю…"
        }
        let retired = ContextMemory.recapTurns(retired, items: items)
        if candidate.compressions != memory.compressions {
            return try await candidate.compressed(history: retired, limit: limit, retainingRecent: false)
        }
        return try await candidate.compressed(history: retired, limit: limit, retainingRecent: false) { messages in
            let budget = min(HistoryDefaults.current.summaryTokenLimit, max(64, ContextMemory.recapBytes(limit: limit) / 5))
            var options = LocalOptions(contextLimit: request.limit, contextUse: .oneShot, temperature: 0, maxOutputTokens: budget)
            if var remote = request.remote {
                remote.reasoning = remote.briefReasoning
                options.temperature = nil
                return try await self.generateRemote(profile: remote, messages: messages, tools: [],
                                                       options: options, onText: { _ in }).text
            }
            guard let model = request.model else { throw NoikosError("Выберите модель.") }
            options.adapter = request.adapter
            options.compute = request.compute
            options.residentOnly = betweenTurns
            return try await self.engine.generate(file: model.localURL, family: model.family, messages: messages,
                                                  tools: [], thinking: false, forceTool: false, options: options,
                                                  onText: { _ in }).text
        }
    }
}
