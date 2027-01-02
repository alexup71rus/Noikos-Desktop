import Foundation
import os

extension ChatSession {
    var screenTransportAllowed: Bool {
        guard hasConversationModel else { return false }
        guard let remote = conversationRemote else { return true }
        guard let url = remote.endpoint else { return false }
        return url.scheme == "https" || url.host == "localhost" || url.host == "127.0.0.1"
    }

    enum ScreenRoute { case conversation, withoutInspection, handled, declined }

    func routeScreenRequest(_ control: ScreenRequestControl, index: Int, request: GenerationRequest,
                            allowTools: Bool) async throws -> ScreenRoute {
        let id = items[index].id
        let scope = Self.historyScope(for: request.remote)
        func current() -> Bool {
            control.isCurrent() && items.last?.id == id && currentScope == scope &&
                Self.historyScope(for: conversationRemote) == scope
        }
        guard current() else { return .withoutInspection }
        let question = items[index - 1].text
        if control.alongside {
            // The person opted into a fresh frame per spoken turn. A veto must
            // never fall through to a tool proposal or a second inspection.
            guard control.inspect != nil, !ScreenRequestControl.excludesCapture(question) else { return .withoutInspection }
            return try await answerScreenQuestion(control, index: index)
        }
        // Keep the regular chat prefix stable for ordinary questions. The
        // execution guard below still rejects any proposed capture.
        guard control.inspect != nil, !ScreenRequestControl.excludesCapture(question) else { return .conversation }
        let followUp = control.previous != nil
        // Native fast path: with tools enabled and no prior
        // screen observation in active history, let the main model call look_at_screen
        // directly without paying for an extra pre-classifier LLM round-trip.
        // Once a previous screen reading sits in history, small local models tend
        // to repeat that stale number instead of calling look_at_screen.
        let historyStart = min(index - 1, max(contextStart, memory.start))
        let hasPriorScreenHistory = items[historyStart..<(index - 1)].contains {
            $0.removed != true && $0.screenInspection == true
        }
        let preceding = screenPreceding(row: index, followUp: followUp)
        if !followUp && !hasPriorScreenHistory && allowTools && conversationToolsEnabled,
           !ScreenRequestControl.needsConsentCheck(question, after: preceding) {
            return .conversation
        }
        let prompt = ScreenRequestControl.verificationPrompt(question, followUp: followUp, preceding: preceding)
        let response = try await screenDecision(prompt)
        // This utterance already used its isolated check. A tool proposal or
        // repair in ordinary conversation cannot reopen screen inspection.
        guard current() else { return .withoutInspection }
        guard let decision = response else { return followUp ? .declined : .withoutInspection }
        guard ScreenRequestControl.requestsLook(decision) else { return .withoutInspection }
        return try await answerScreenQuestion(control, index: index)
    }

    /// A short confirmation only makes sense next to the offer it answers.
    /// The preceding exchange disambiguates the object of the request. Only
    /// the current utterance can authorize a capture.
    private func screenPreceding(row: Int, followUp: Bool) -> [Turn] {
        let user = items[row - 1]
        var preceding: [Turn] = []
        if row - 3 >= max(contextStart, memory.start) {
            let question = items[row - 3], answer = items[row - 2]
            if question.user, !answer.user, question.removed != true, answer.removed != true,
               question.unavailable != true, answer.unavailable != true,
               answer.problem == nil, !answer.failedToolResponse, answer.interruption == nil,
               !answer.isLegacyScreenEvent, followUp || answer.screenInspection != true,
               !question.text.isEmpty, !answer.text.isEmpty {
                preceding = [
                    Turn(role: "user", text: ScreenDialogueHistory.fit(question.historyText, bytes: 480)),
                    Turn(role: "assistant", text: ScreenDialogueHistory.fit(answer.text, bytes: 720))
                ]
            }
        }
        // A spoken comment is newer than the last dialogue pair. Do not
        // attribute it to the person replying or pass a stale offer instead.
        if let latest = user.spokenContext.last {
            preceding = [Turn(role: "assistant", text: latest)]
        }
        return preceding
    }

    private func screenDecision(_ messages: [Turn]) async throws -> String? {
        guard !messages.isEmpty else { return "NONE" }
        // A cold local load may take longer than the entire intent budget.
        // Start the clock at prefill, or at dispatch for a remote request.
        let (ready, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let decision = Task {
            defer { signal.finish() }
            return try await ephemeralReply(messages: messages, limit: ScreenRequestControl.decisionOutput,
                                            decisionReady: { signal.yield() })
        }
        let timeout = Task {
            for await _ in ready {
                try await Task.sleep(for: .seconds(ScreenRequestDefaults.current.classifier.timeoutSeconds))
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

    func confirmsScreenLook(_ control: ScreenRequestControl, row: Int, turnID: UUID, scope: String) async throws -> Bool {
        func isCurrent() -> Bool {
            items.last?.id == turnID && control.isCurrent() && currentScope == scope &&
                Self.historyScope(for: conversationRemote) == scope
        }
        guard isCurrent(), !ScreenRequestControl.excludesCapture(items[row - 1].text) else { return false }
        // A follow-up already had its isolated check. A tool proposal cannot retry it.
        guard control.previous == nil else { return false }
        let prompt = ScreenRequestControl.verificationPrompt(items[row - 1].text,
                                                             preceding: screenPreceding(row: row, followUp: false))
        let verification = try await screenDecision(prompt)
        return isCurrent() && verification.map(ScreenRequestControl.requestsLook) == true
    }

    @discardableResult
    func answerScreenQuestion(_ control: ScreenRequestControl, index: Int) async throws -> ScreenRoute {
        guard control.isCurrent(), let inspect = control.inspect else { throw CancellationError() }
        // Only this part of the chat turn owns screen access. Disabling screen access
        // must cancel the capture/inference without interrupting unrelated replies.
        control.trackInspection(work)
        defer { control.trackInspection(nil) }
        self[response: index].text = ""
        let id = items[index].id
        let messages = VoiceDefaults.shared.language(control.language).screenMessages
        voiceLookup.send((id, .started(.screen)))
        defer { voiceLookup.send((id, .finished(failed: false))) }
        do {
            let look = ScreenRequestDefaults.current.look
            let frame = try await inspect()
            try Task.checkCancellation()
            guard control.isCurrent() else { throw CancellationError() }
            guard frame.accessValid(), !frame.jpeg.isEmpty else { throw ScreenSnapshot.Skip.interrupted }
            let jpeg = frame.jpeg
            let scope = control.scope
            let capturedAt = frame.capturedAt
            let windowContext = frame.windowContext
            let accessValid = frame.accessValid
            var recognizedText: [String]
            // LOOK always checks the pinned target. Reuse OCR only for identical pixels.
            if conversationRemote == nil, let prior = control.previous, prior.scope == scope, prior.windowContext == windowContext,
               !prior.recognizedText.isEmpty, prior.jpeg == jpeg {
                recognizedText = prior.recognizedText
            } else if conversationRemote == nil, control.imagePurpose == .localRequest || control.imagePurpose == .request {
                recognizedText = await ScreenTextHint.read(jpeg, timeout: .seconds(look.recognizedTextTimeoutSeconds))
                try Task.checkCancellation()
                guard control.isCurrent(), items.last?.id == id, conversationRemote == nil else { throw CancellationError() }
                guard accessValid() else { throw ScreenSnapshot.Skip.interrupted }
            } else {
                recognizedText = []
            }
            var truncated = false
            func answer(using text: [String]) async throws -> Reply {
                let start = min(index - 1, max(contextStart, memory.start))
                let request = ScreenRequestPrompt(items: items[start..<(index - 1)], jpeg: jpeg, role: conversationRole.instructions,
                                                  language: control.language,
                                                  question: items[index - 1].contextualized(items[index - 1].text), recognizedText: text,
                                                  windowContext: windowContext, alongside: control.alongside,
                                                  summary: memory.start >= contextStart ? memory.summary : "", contextLimit: contextLimit)
                // Don't expose the stream until the pinned target and its access
                // have been rechecked, including when the output budget runs out.
                let partial = OSAllocatedUnfairLock(initialState: "")
                do {
                    return try await ephemeralReply(messages: request.turns, limit: look.outputLimit,
                                                    screenHistory: request.history, imageProfile: control.imagePurpose, localTemperature: look.localTemperature,
                                                    onText: { part in partial.withLock { $0 += part } })
                } catch LocalEngineError.outputLimitReached {
                    truncated = true
                    return Reply(text: partial.withLock { $0 })
                }
            }
            let reply: Reply
            do {
                reply = try await answer(using: recognizedText)
            } catch LocalEngineError.promptTooLong where !recognizedText.isEmpty {
                try Task.checkCancellation()
                guard control.isCurrent(), items.last?.id == id, conversationRemote == nil else { throw CancellationError() }
                guard accessValid() else { throw ScreenSnapshot.Skip.interrupted }
                recognizedText = []
                reply = try await answer(using: [])
            }
            try Task.checkCancellation()
            guard control.isCurrent() else { throw CancellationError() }
            guard accessValid() else { throw ScreenSnapshot.Skip.interrupted }
            let text = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if truncated { self[response: index].markInterrupted(.outputLimit) }
            guard reply.calls.isEmpty, !text.isEmpty, !text.contains("<think>") else {
                self[response: index].text = messages.unreadable
                return .handled
            }
            rememberScreenFrame(frame, scope: scope, recognizedText: recognizedText)
            self[response: index].screenInspection = true
            self[response: index].screenCapture = .init(scope: scope, capturedAt: capturedAt,
                                                       alongside: control.alongside ? true : nil)
            self[response: index].text = text
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            switch error {
            case ScreenSnapshot.Skip.unauthorized:
                self[response: index].text = messages.permission
            case ScreenSnapshot.Skip.noDisplay:
                if control.alongside { return .withoutInspection }
                self[response: index].text = messages.noDisplay
            case ScreenSnapshot.Skip.noWindow:
                // A missing active window (e.g. Noikos is foreground) must not
                // block a voice conversation or widen the scope to the display.
                if control.alongside { return .withoutInspection }
                self[response: index].text = messages.noWindow
            case ScreenSnapshot.Skip.interrupted:
                self[response: index].text = messages.interrupted
            case LocalEngineError.promptTooLong:
                self[response: index].text = messages.tooLong
            default:
                self[response: index].text = messages.failure
            }
        }
        return .handled
    }

    // The active chat supplies the same role, provider, summary and text turns.
    // The current frame and the decision to stay silent remain transient.
    func screenComment(jpeg: Data, prompt: String, language: String,
                       recognizedText: [String]) async throws -> String? {
        let sameScope = currentScope == Self.historyScope(for: conversationRemote)
        let start = sameScope ? min(items.count, max(contextStart, memory.start)) : items.count
        let recap = sameScope && memory.start >= contextStart ? memory.summary : ""
        let request = ScreenCommentPrompt(items: items[start...], jpeg: jpeg, role: conversationRole.instructions,
                                          prompt: prompt, language: language, recent: pendingCommentLines,
                                          recognizedText: recognizedText, summary: recap, contextLimit: contextLimit,
                                          family: conversationRemote == nil ? conversationModel?.family : nil)
        let messages = request.turns
        // A small model can echo the last user sentence as its observation.
        // Compare locally, without adding the exchange to the prompt twice.
        let lastExchange = messages.dropFirst().dropLast().suffix(2).compactMap {
            $0.text.utf8.count <= 1_024 ? $0.text : nil
        }
        let reply = try await ephemeralReply(messages: messages, limit: ScreenRequestDefaults.current.comments.outputLimit,
                                             screenHistory: request.history, imageProfile: .comment, localTemperature: 0.65)
        let recent = recentScreenRemarks
        guard let line = ScreenCommentPrompt.spokenText(reply, recent: recent + lastExchange) else { return nil }
        guard !recent.isEmpty else { return line }
        let repeated = await Task.detached(priority: .utility) {
            ScreenCommentComparison.repeats(line, recent: recent)
        }.value
        try Task.checkCancellation()
        return repeated ? nil : line
    }

    func ephemeralReply(messages: [Turn], limit: Int,
                                decisionReady: (@Sendable () -> Void)? = nil,
                                screenHistory: ScreenDialogueHistory? = nil,
                                imageProfile: ScreenSnapshot.Purpose? = nil, localTemperature: Float? = nil,
                                onText: @escaping @Sendable (String) -> Void = { _ in }) async throws -> Reply {
        try Task.checkCancellation()
        let image = messages.contains { !$0.images.isEmpty }
        guard !image || (conversationCapabilities.vision && screenTransportAllowed) else { throw CancellationError() }
        let window = image ? contextLimit : min(contextLimit, ScreenRequestControl.decisionLimit)
        var options = LocalOptions(contextLimit: window, contextUse: decisionReady == nil ? .oneShot : .decision,
                                   temperature: decisionReady == nil ? localTemperature : 0, maxOutputTokens: limit)
        let reply: Reply
        if var profile = conversationRemote {
            profile.reasoning = profile.briefReasoning
            decisionReady?()
            reply = try await generateRemote(profile: profile, messages: messages, tools: [], options: options, onText: onText)
        } else if let model = conversationModel {
            options.residentOnly = imageProfile == .comment
            if let decisionReady { options.onContext = { _ in decisionReady() } }
            options.adapter = try conversationAdapter(for: model)
            options.compute = conversationCompute(for: model)
            if image {
                options.screenHistory = screenHistory
                if let imageProfile { options.imagePixelLimit = imageProfile.profile.maximumPixelSize }
                guard let projector = model.projectorURL else { throw LocalEngineError.missingProjector }
                options.projector = projector
            }
            reply = try await engine.generate(file: model.localURL, family: model.family, messages: messages,
                                              tools: [], thinking: false, forceTool: false, options: options, onText: onText)
        } else { throw CancellationError() }
        try Task.checkCancellation()
        return reply
    }
}
