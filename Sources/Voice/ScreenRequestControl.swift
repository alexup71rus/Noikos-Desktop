import Foundation

@MainActor
struct ScreenRequestControl {
    var alongside = false
    var inspect: (@MainActor () async throws -> ScreenViewing.Frame)?
    var trackInspection: (Task<Void, Never>?) -> Void = { _ in }
    var isCurrent: @MainActor () -> Bool = { true }
    var previous: ChatSession.RecentScreenFrame?
    var scope = ScreenRequestDefaults.current.settings.scope
    var imagePurpose = ScreenSnapshot.Purpose.request
    var language = VoiceDefaults.shared.primary.code

    static let look = ToolSpec(
        name: "look_at_screen",
        summary: ScreenRequestDefaults.current.look.toolSummary,
        schema: ["type": "object", "properties": [String: Any](), "additionalProperties": false]
    )

    // Keep the retired name reserved so an external tool cannot impersonate the control.
    static func reserved(_ name: String) -> Bool { name == "control_screen_comments" || name == look.name }
    var tools: [ToolSpec] { inspect == nil || alongside ? [] : [Self.look] }
    static let unavailableInstruction = ScreenRequestDefaults.current.look.unavailableInstruction
    static var instruction: String {
        DefaultResources.render(ScreenRequestDefaults.current.look.toolInstruction, ["tool": Self.look.name])
    }

    nonisolated static let decisionLimit = ScreenRequestDefaults.current.classifier.contextLimit
    nonisolated static let decisionOutput = ScreenRequestDefaults.current.classifier.outputLimit

    // A false positive in the model must not turn a capability question,
    // a prohibition or a quoted command into authorization. This can only veto.
    nonisolated static func excludesCapture(_ utterance: String) -> Bool {
        let text = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty || ScreenRequestDefaults.current.look.neverCapture.contains {
            text.range(of: $0, options: .regularExpression) != nil
        }
    }

    nonisolated static func verificationPrompt(_ question: String, followUp: Bool = false) -> [Turn] {
        let look = ScreenRequestDefaults.current.look
        let policy = followUp ? look.followUp : look.standaloneVerification
        return [Turn(role: "system", text: policy), Turn(role: "user", text: question)]
    }

    nonisolated static func requestsLook(_ output: String) -> Bool {
        output.trimmingCharacters(in: .whitespacesAndNewlines) == "LOOK"
    }
}
