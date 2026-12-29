import Foundation

extension ChatSession {
    var screenTransportAllowed: Bool {
        guard let remote = selectedRemote else { return true }
        guard let url = remote.endpoint else { return false }
        return url.scheme == "https" || url.host == "localhost" || url.host == "127.0.0.1"
    }

    // A one-shot vision request must never enter chat generation, tool routing, or the checkpoint writer.
    func describeScreen(_ jpeg: Data, prompt: String, language: String,
                        scope: ScreenScope = ScreenCommentDefaults.current.settings.scope,
                        imageProfile: ScreenSnapshot.Purpose = .localRequest,
                        windowContext: String? = nil) async throws -> ScreenCommentPrompt.Result {
        try Task.checkCancellation()
        guard canCommentOnScreen, !jpeg.isEmpty else { throw CancellationError() }
        // A model can be selected before the next send commits its scope.
        // A skipped observation leaves the saved history boundary intact.
        let start = currentScope == Self.historyScope(for: selectedRemote)
            ? min(items.count, max(contextStart, memory.start)) : items.count
        let request = ScreenCommentPrompt(items: items[start...], jpeg: jpeg, role: roles.current.instructions,
                                          prompt: prompt, language: language, scope: scope,
                                          windowContext: windowContext)
        let automatic = ScreenCommentDefaults.current.automatic
        let reply = try await ephemeralReply(messages: request.turns, limit: automatic.outputLimit,
                                              imageProfile: imageProfile, localTemperature: automatic.localTemperature)
        return request.result(reply)
    }

    enum ScreenRoute { case conversation, handled, declined }

    // Keep the normal chat's KV cache. A contextual decision can change a
    // pause, but only a separate check of this utterance can authorize a frame.
    func routeScreenRequest(_ control: ScreenCommentControl, index: Int, request: GenerationRequest,
                            allowTools: Bool) async throws -> ScreenRoute {
        let id = items[index].id
        let scope = Self.historyScope(for: request.remote)
        func current() -> Bool {
            control.isCurrent() && items.last?.id == id && currentScope == scope &&
                Self.historyScope(for: selectedRemote) == scope
        }
        guard current() else { return .conversation }
        let question = items[index - 1].text
        // Keep the regular chat prefix stable for ordinary questions. The
        // execution guard below still rejects any proposed capture.
        if control.inspect != nil, ScreenCommentControl.excludesCapture(question) { return .conversation }
        let followUp = isScreenFollowUp(at: index)
        // Native fast path: in requests-only mode with tools enabled and no prior
        // screen observation in active history, let the main model call look_at_screen
        // directly without paying for an extra pre-classifier LLM round-trip.
        // Once a previous screen reading sits in history, small local models tend
        // to repeat that stale number instead of calling look_at_screen.
        let historyStart = min(index - 1, max(contextStart, memory.start))
        let hasPriorScreenHistory = items[historyStart..<(index - 1)].contains {
            $0.removed != true && ($0.screenInspection == true || $0.screenComment == true)
        }
        if !followUp && !hasPriorScreenHistory && !control.automatic && allowTools && toolsEnabled && control.inspect != nil {
            return .conversation
        }
        let standalone = followUp || !control.automatic
        let prompt: [Turn]
        if standalone, control.inspect != nil {
            prompt = ScreenCommentControl.verificationPrompt(question, followUp: followUp,
                includeControls: control.automatic)
        } else {
            // Automatic comments also support contextual pause commands.
            let start = min(index - 1, max(contextStart, memory.start))
            guard control.automatic,
                  let intent = control.pausePrompt(question: question, history: items[start..<(index - 1)],
                                                   contextLimit: request.limit) else { return .conversation }
            prompt = intent
        }
        let response = try await screenDecision(prompt)
        guard current() else { return .conversation }
        guard let decision = response else { return followUp ? .declined : .conversation }
        if control.automatic, let minutes = ScreenCommentControl.pauseMinutes(decision),
           minutes > 0 || control.isPaused, control.apply(minutes) {
            let result = control.confirmation(pauseMinutes: minutes)
            self[response: index].screenPauseMinutes = minutes
            self[response: index].text = result
            self[response: index].activities.append(.init(name: ScreenCommentControl.activityTitle, detail: "",
                                                         privateRead: false, result: result))
            return .handled
        }
        if followUp, ScreenCommentControl.reusesRecentFrame(decision), let cached = validCachedScreenFrame(at: index) {
            try await answerScreenQuestion(control, index: index, reusedFrame: cached)
            return .handled
        }
        guard control.inspect != nil,
              ScreenCommentControl.requestsLook(decision) || (followUp && ScreenCommentControl.reusesRecentFrame(decision))
        else { return .conversation }
        // An intent that saw any prior text cannot authorize capture by itself.
        if !standalone {
            guard try await confirmsScreenLook(control, row: index, turnID: id, scope: scope,
                                               useTools: allowTools) else { return .declined }
        }
        try await answerScreenQuestion(control, index: index)
        return .handled
    }

    private func validCachedScreenFrame(at row: Int) -> RecentScreenFrame? {
        guard let cached = recentScreenFrame, isScreenFollowUp(at: row),
              cached.replyID == items[row - 2].id,
              cached.recordedAt.duration(to: .now) < .seconds(ScreenCommentDefaults.current.look.followUpSeconds)
        else { return nil }
        return cached
    }

    private func isScreenFollowUp(at row: Int) -> Bool {
        guard let lastScreenReply, row - 3 >= max(contextStart, memory.start),
              lastScreenReply.completed.duration(to: .now) < .seconds(ScreenCommentDefaults.current.look.followUpSeconds)
        else { return false }
        let previous = items[row - 2]
        guard previous.id == lastScreenReply.id, previous.removed != true else { return false }
        // A comment has an intentionally empty, hidden user turn. For a direct
        // inspection, deleting the question really does end that exchange.
        return previous.screenComment == true || (previous.screenInspection == true && items[row - 3].removed != true)
    }

    private func screenDecision(_ messages: [Turn]) async throws -> String? {
        // A cold local load may take longer than the entire intent budget.
        // Start the clock at prefill, or at dispatch for a remote request.
        let (ready, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let decision = Task {
            defer { signal.finish() }
            return try await ephemeralReply(messages: messages, limit: ScreenCommentControl.decisionOutput,
                                            decisionReady: { signal.yield() })
        }
        let timeout = Task {
            for await _ in ready {
                try await Task.sleep(for: .seconds(ScreenCommentDefaults.current.classifier.timeoutSeconds))
                decision.cancel()
                break
            }
        }
        defer { timeout.cancel() }
        let reply = await withTaskCancellationHandler {
            try? await decision.value
        } onCancel: { decision.cancel() }
        try Task.checkCancellation()
        guard let reply, reply.calls.isEmpty else { return nil }
        return reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func confirmsScreenLook(_ control: ScreenCommentControl, row: Int, turnID: UUID, scope: String,
                            useTools: Bool = true) async throws -> Bool {
        func isCurrent() -> Bool {
            items.last?.id == turnID && control.isCurrent() && currentScope == scope &&
                Self.historyScope(for: selectedRemote) == scope
        }
        guard isCurrent(), !ScreenCommentControl.excludesCapture(items[row - 1].text) else { return false }
        // No earlier text, pixels, search results or proposed calls reach this check.
        let tool = ScreenCommentControl.look
        let defaults = ScreenCommentDefaults.current.look
        // A follow-up already had its current-only check. A tool proposal
        // after a negative decision must not run the same check again.
        guard !isScreenFollowUp(at: row) else { return false }
        if !useTools {
            // Only the exact label authorizes a screenshot.
            let question = items[row - 1].text
            let verification = try await screenDecision(ScreenCommentControl.verificationPrompt(question))
            return isCurrent() && verification.map(ScreenCommentControl.requestsLook) == true
        }
        let prompt = [
            Turn(role: "system", text: defaults.verificationInstruction),
            Turn(role: "user", text: items[row - 1].text)
        ]
        let verification = try? await ephemeralReply(messages: prompt, tools: [tool], limit: defaults.verificationOutput, localTemperature: 0)
        try Task.checkCancellation()
        guard isCurrent(), let calls = verification?.calls, calls.count == 1, let verified = calls.first else { return false }
        return verified.name == tool.name && verified.arguments.isEmpty
    }

    func answerScreenQuestion(_ control: ScreenCommentControl, index: Int,
                              reusedFrame: RecentScreenFrame? = nil) async throws {
        guard control.isCurrent(), reusedFrame != nil || control.inspect != nil else { throw CancellationError() }
        // Only this part of the chat turn owns screen access. Disabling comments
        // must cancel the capture/inference without interrupting unrelated replies.
        control.trackInspection(work)
        defer { control.trackInspection(nil) }
        self[response: index].text = ""
        let id = items[index].id
        let messages = VoiceDefaults.shared.language(control.language).screenMessages
        voiceLookup.send((id, .started(.screen)))
        defer { voiceLookup.send((id, .finished(failed: false))) }
        do {
            let jpeg: Data
            let scope: ScreenScope
            let capturedAt: Date
            let windowContext: String?
            let accessValid: @MainActor () -> Bool
            let look = ScreenCommentDefaults.current.look
            var recognizedText: [String]
            if let reusedFrame {
                jpeg = reusedFrame.jpeg
                scope = reusedFrame.scope
                capturedAt = reusedFrame.capturedAt
                windowContext = reusedFrame.windowContext
                accessValid = { true }
                if selectedRemote == nil, reusedFrame.recognizedText.isEmpty {
                    recognizedText = await ScreenTextHint.read(jpeg, timeout: .seconds(look.recognizedTextTimeoutSeconds))
                    try Task.checkCancellation()
                    guard control.isCurrent(), items.last?.id == id, selectedRemote == nil else { throw CancellationError() }
                } else {
                    recognizedText = reusedFrame.recognizedText
                }
            } else {
                guard let inspect = control.inspect else { throw CancellationError() }
                let frame = try await inspect()
                try Task.checkCancellation()
                guard control.isCurrent() else { throw CancellationError() }
                guard frame.accessValid(), !frame.jpeg.isEmpty else { throw ScreenSnapshot.Skip.interrupted }
                jpeg = frame.jpeg
                scope = control.scope
                capturedAt = frame.capturedAt
                windowContext = frame.windowContext
                accessValid = frame.accessValid
                if selectedRemote == nil, control.imagePurpose == .localRequest || control.imagePurpose == .request {
                    recognizedText = await ScreenTextHint.read(jpeg, timeout: .seconds(look.recognizedTextTimeoutSeconds))
                    try Task.checkCancellation()
                    guard control.isCurrent(), items.last?.id == id, selectedRemote == nil else { throw CancellationError() }
                    guard accessValid() else { throw ScreenSnapshot.Skip.interrupted }
                } else {
                    recognizedText = []
                }
            }
            func answer(using text: [String]) async throws -> Reply {
                let start = min(index - 1, max(contextStart, memory.start))
                let request = ScreenCommentPrompt(items: items[start..<(index - 1)], jpeg: jpeg, role: roles.current.instructions,
                                                  prompt: "", language: control.language, scope: scope,
                                                  question: items[index - 1].text, recognizedText: text,
                                                  windowContext: windowContext)
                return try await ephemeralReply(messages: request.turns, limit: look.outputLimit,
                                                imageProfile: control.imagePurpose, localTemperature: look.localTemperature)
            }
            let reply: Reply
            do {
                reply = try await answer(using: recognizedText)
            } catch LocalEngineError.promptTooLong where !recognizedText.isEmpty {
                try Task.checkCancellation()
                guard control.isCurrent(), items.last?.id == id, selectedRemote == nil else { throw CancellationError() }
                guard accessValid() else { throw ScreenSnapshot.Skip.interrupted }
                recognizedText = []
                reply = try await answer(using: [])
            }
            guard control.isCurrent() else { throw CancellationError() }
            guard accessValid() else { throw ScreenSnapshot.Skip.interrupted }
            let text = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard reply.calls.isEmpty, !text.isEmpty, !text.contains("[SKIP]"), !text.contains("<think>") else {
                self[response: index].text = messages.unreadable
                return
            }
            let now = ContinuousClock.now
            lastScreenReply = (id, now)
            recentScreenFrame = RecentScreenFrame(replyID: id, jpeg: jpeg, scope: scope,
                                                  capturedAt: capturedAt, recognizedText: recognizedText,
                                                  recordedAt: now, windowContext: windowContext)
            self[response: index].screenInspection = true
            self[response: index].screenCapture = .init(scope: scope, capturedAt: capturedAt)
            self[response: index].text = text
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            switch error {
            case ScreenSnapshot.Skip.unauthorized:
                self[response: index].text = messages.permission
            case ScreenSnapshot.Skip.noDisplay:
                self[response: index].text = messages.noDisplay
            case ScreenSnapshot.Skip.noWindow:
                self[response: index].text = messages.noWindow
            case ScreenSnapshot.Skip.interrupted:
                control.inspectionInterrupted()
                self[response: index].text = messages.interrupted
            case LocalEngineError.promptTooLong:
                self[response: index].text = messages.tooLong
            default:
                self[response: index].text = messages.failure
            }
        }
    }

    private func ephemeralReply(messages: [Turn], tools: [ToolSpec] = [], limit: Int,
                                decisionReady: (@Sendable () -> Void)? = nil,
                                imageProfile: ScreenSnapshot.Purpose? = nil, localTemperature: Float? = nil) async throws -> Reply {
        try Task.checkCancellation()
        let image = messages.contains { !$0.images.isEmpty }
        guard !image || (capabilities.vision && screenTransportAllowed && tools.isEmpty) else { throw CancellationError() }
        let ceiling = image ? ScreenCommentDefaults.current.automatic.contextLimit : ScreenCommentControl.decisionLimit
        var options = LocalOptions(contextLimit: min(contextLimit, ceiling), contextUse: decisionReady == nil ? .oneShot : .decision,
                                   temperature: decisionReady == nil ? localTemperature : 0, maxOutputTokens: limit)
        let reply: Reply
        if var profile = selectedRemote {
            profile.reasoning = profile.briefReasoning
            decisionReady?()
            reply = try await RemoteEngine.generate(profile: profile, messages: messages, tools: tools, options: options, onText: { _ in })
        } else if let model = catalog.current {
            if let decisionReady { options.onContext = { _ in decisionReady() } }
            options.adapter = try adapters.activeAdapter(for: model)
            options.compute = computeSettings(for: model)
            if image {
                if let imageProfile { options.imagePixelLimit = imageProfile.profile.maximumPixelSize }
                guard let projector = model.projectorURL else { throw LocalEngineError.missingProjector }
                options.projector = projector
            }
            reply = try await engine.generate(file: model.localURL, family: model.family, messages: messages,
                                              tools: tools, thinking: false, forceTool: false, options: options, onText: { _ in })
        } else { throw CancellationError() }
        try Task.checkCancellation()
        return reply
    }
}
