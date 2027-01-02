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

    // A small model may answer its own offer as if it already saw the screen.
    // Route a short reply to that offer straight to the same verifier used by
    // the tool. A match here never grants permission to capture a frame.
    nonisolated static func needsConsentCheck(_ utterance: String, after preceding: [Turn]) -> Bool {
        let filter = ScreenRequestDefaults.current.look.reference
        guard let last = preceding.last, last.role == "assistant", utterance.utf8.count <= 256,
              last.text.range(of: filter.visualContext, options: .regularExpression) != nil else { return false }
        // An offer to view a specific screen can be accepted in many ways.
        // Leave the meaning of short, free-form replies to the verifier.
        if last.text.range(of: filter.display, options: .regularExpression) != nil,
           utterance.split(whereSeparator: \.isWhitespace).count <= 8,
           utterance.range(of: filter.quotation, options: .regularExpression) == nil {
            return true
        }
        return utterance.range(of: filter.shortReply, options: .regularExpression) != nil
    }

    /// Quoted history is data for the intent check. Giving small models an
    /// actual assistant turn here encourages them to continue that dialogue.
    /// No match in this filter grants access. The model must still return LOOK.
    nonisolated static func verificationPrompt(_ question: String, followUp: Bool = false,
                                               preceding: [Turn] = []) -> [Turn] {
        let look = ScreenRequestDefaults.current.look
        let policy = followUp ? look.followUp : look.standaloneVerification
        let plain = LocalPrompt.escape(question)
        func matches(_ text: String, _ pattern: String) -> Bool {
            text.range(of: pattern, options: .regularExpression) != nil
        }
        let filter = look.reference
        let explicit = matches(question, filter.display)
        let reply = preceding.last.flatMap { $0.role == "assistant" ? $0.text : nil } ?? ""
        let prior = preceding.first.flatMap { $0.role == "user" ? $0.text : nil } ?? ""
        if matches(question, filter.externalSource) { return [] }
        if !explicit {
            if matches(question, filter.decline) { return [] }
            // Reading an already visible object can still be a screen
            // follow-up. Opening or finding that object requires another route.
            if matches(question, filter.otherSource), !(followUp && matches(question, filter.observation)) { return [] }
            if matches(question, filter.shortReply) {
                let asksToLook = matches(question, filter.visualContext)
                if reply.isEmpty {
                    // A standalone request to look can still be checked. A bare
                    // "yes" without an offer cannot grant a new permission.
                    guard asksToLook else { return [] }
                } else {
                    let sentences = reply.split(whereSeparator: { ".!?…\n".contains($0) }).map(String.init)
                    let offer = sentences.last ?? reply
                    if matches(offer, filter.externalSource) { return [] }
                    if matches(offer, filter.otherSource) && !matches(offer, filter.display) { return [] }
                    // A confirmation can refer back to a visual offer followed by a
                    // separate question. A mention of a display alone is insufficient.
                    let offeredLook = matches(offer, filter.visualContext) || sentences.dropLast().contains {
                        matches($0, filter.display) && matches($0, filter.observation)
                    }
                    let continuingInspection = followUp && !prior.isEmpty && asksToLook
                    guard offeredLook || continuingInspection else { return [] }
                }
            }
        }
        let contextual = !reply.isEmpty && !explicit && !matches(question, filter.quotation) &&
            (followUp || matches(reply + "\n" + prior, filter.visualContext))
        let user: String
        if contextual {
            func quote(_ text: String) -> String {
                guard let data = try? JSONEncoder().encode(text) else { return "" }
                return LocalPrompt.escape(String(decoding: data, as: UTF8.self))
            }
            user = (prior.isEmpty ? "" : "Ранее пользователь: \(quote(prior))\n") +
                "Ассистент: \(quote(reply))\nПользователь: \(quote(question))"
        } else {
            user = plain
        }
        return [Turn(role: "system", text: policy), Turn(role: "user", text: user)]
    }

    nonisolated static func requestsLook(_ output: String) -> Bool {
        output.trimmingCharacters(in: .whitespacesAndNewlines) == "LOOK"
    }
}
