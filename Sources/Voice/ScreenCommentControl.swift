import Foundation

@MainActor
struct ScreenCommentControl {
    let isPaused: Bool
    let apply: (_ pauseMinutes: Int) -> Bool
    var inspect: (@MainActor () async throws -> ScreenCommentary.Frame)?
    var trackInspection: (Task<Void, Never>?) -> Void = { _ in }
    var inspectionInterrupted: () -> Void = {}
    var isCurrent: @MainActor () -> Bool = { true }
    var automatic = true
    var scope = ScreenCommentDefaults.current.settings.scope
    var imagePurpose = ScreenSnapshot.Purpose.request
    var language = VoiceDefaults.shared.primary.code

    init(isPaused: Bool, apply: @escaping (Int) -> Bool) {
        self.isPaused = isPaused
        self.apply = apply
    }

    nonisolated static let activityTitle = "Комментарии экрана"

    static let look = ToolSpec(
        name: "look_at_screen",
        summary: ScreenCommentDefaults.current.look.toolSummary,
        schema: ["type": "object", "properties": [String: Any](), "additionalProperties": false]
    )

    // Keep the retired name reserved so an external tool cannot impersonate the control.
    static func reserved(_ name: String) -> Bool { name == "control_screen_comments" || name == look.name }
    var tools: [ToolSpec] { inspect == nil ? [] : [Self.look] }
    static let unavailableInstruction = ScreenCommentDefaults.current.look.unavailableInstruction
    static var instruction: String {
        DefaultResources.render(ScreenCommentDefaults.current.look.toolInstruction, ["tool": Self.look.name])
    }

    nonisolated static let decisionLimit = ScreenCommentDefaults.current.classifier.contextLimit
    nonisolated static let decisionOutput = ScreenCommentDefaults.current.classifier.outputLimit

    func pausePrompt(question: String, history: ArraySlice<ChatItem>, contextLimit: Int = decisionLimit) -> [Turn]? {
        let defaults = ScreenCommentDefaults.current.classifier
        let system = defaults.instructions
        let state = isPaused ? defaults.pausedState : defaults.activeState
        // UTF-8 bytes conservatively bound ordinary text for byte-fallback tokenizers.
        // Leave headroom for the chat template, then let the local tokenizer enforce the limit.
        let budget = min(Self.decisionLimit, contextLimit) - 256 - Self.decisionOutput - system.utf8.count
        guard question.utf8.count <= budget else { return nil }
        var recent = history.suffix(6)
        while true {
            let input = state + "\n" + Self.pauseConfirmationInput(question: question, history: recent)
            if input.utf8.count <= budget {
                return [Turn(role: "system", text: system), Turn(role: "user", text: input)]
            }
            guard !recent.isEmpty else { return nil }
            recent = recent.dropFirst(2)
        }
    }

    static func pauseConfirmationInput(question: String, history: ArraySlice<ChatItem>) -> String {
        let defaults = ScreenCommentDefaults.current.classifier
        let recent = history.suffix(6)
        var dialogue = [[String: String]]()
        let lastControl = recent.lastIndex { !$0.user && $0.screenPauseMinutes != nil && $0.removed != true }
        for index in stride(from: recent.startIndex, to: recent.endIndex - 1, by: 2) {
            let user = recent[index], assistant = recent[index + 1]
            guard user.user, !assistant.user, assistant.removed != true, assistant.interruption == nil,
                  assistant.problem == nil, !assistant.failedToolResponse, !assistant.text.isEmpty else { continue }
            // Supply only the confirmed state change, never the old voice command
            // or text derived from a screen. A follow-up can change the duration.
            if let minutes = assistant.screenPauseMinutes, user.removed != true {
                if index + 1 == lastControl {
                    dialogue.append(["событие": defaults.controlEvent(minutes: minutes)])
                }
                continue
            }
            if assistant.screenInspection == true, user.removed != true {
                dialogue.append(["событие": defaults.inspectionEvent])
                continue
            }
            if assistant.screenComment == true {
                dialogue.append(["событие": defaults.screenCommentEvent])
                continue
            }
            // Only completed text replies with known provenance. A look has no normal
            // generation metadata, and the answer after a lookup may quote its results.
            guard user.removed != true, !user.text.isEmpty, user.attachments.isEmpty,
                  assistant.generationByStep?.count == 1, assistant.guidanceByStep?.first?.hasSkill == false,
                  assistant.toolTurns.isEmpty, assistant.activities.isEmpty, assistant.sources.isEmpty,
                  assistant.references.isEmpty, assistant.artifacts.isEmpty, assistant.context.isEmpty else { continue }
            dialogue.append(["собеседник": String(user.text.prefix(240)), "ассистент": String(assistant.text.prefix(240))])
        }
        guard !dialogue.isEmpty, let data = try? JSONSerialization.data(withJSONObject: dialogue, options: [.sortedKeys]) else {
            return DefaultResources.render(defaults.inputWithoutHistory, ["question": question])
        }
        let excerpts = String(decoding: data, as: UTF8.self)
        return DefaultResources.render(defaults.inputWithHistory, ["history": excerpts, "question": question])
    }

    // A false positive in the model must not turn a capability question,
    // a prohibition or a quoted command into authorization. This can only veto.
    nonisolated static func excludesCapture(_ utterance: String) -> Bool {
        let text = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty || ScreenCommentDefaults.current.look.neverCapture.contains {
            text.range(of: $0, options: .regularExpression) != nil
        }
    }

    nonisolated static func verificationPrompt(_ question: String, followUp: Bool = false,
                                               includeControls: Bool = false) -> [Turn] {
        let defaults = ScreenCommentDefaults.current
        let base = followUp ? defaults.look.followUp : defaults.look.standaloneVerification
        let policy = base + (includeControls ? "\n" + defaults.classifier.controlInstructions : "")
        return [Turn(role: "system", text: policy), Turn(role: "user", text: question)]
    }

    nonisolated static func requestsLook(_ output: String) -> Bool {
        output.trimmingCharacters(in: .whitespacesAndNewlines) == "LOOK"
    }

    nonisolated static func reusesRecentFrame(_ output: String) -> Bool {
        output.trimmingCharacters(in: .whitespacesAndNewlines) == "SAME"
    }

    static func pauseMinutes(_ output: String) -> Int? {
        let label = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if label == "RESUME" { return 0 }
        if label == "PAUSE" { return ScreenCommentDefaults.current.classifier.defaultPauseMinutes }
        guard label.hasPrefix("PAUSE "), let minutes = Int(label.dropFirst(6)),
              ScreenCommentDefaults.Classifier.durationRange.contains(minutes), label == "PAUSE \(minutes)" else { return nil }
        return minutes
    }

    func confirmation(pauseMinutes: Int) -> String {
        let pack = VoiceDefaults.shared.language(language)
        return pauseMinutes == 0 ? pack.resume : pack.pause.replacingOccurrences(of: "{minutes}", with: String(pauseMinutes))
    }
}
