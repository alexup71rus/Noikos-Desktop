import Foundation

/// Only short stretches of visible dialogue from the active provider's scope are
/// relevant. No tool transcripts, files, reasoning, recaps or previous images.
struct ScreenRequestPrompt {
    let turns: [Turn]

    init(items: ArraySlice<ChatItem>, jpeg: Data, role: String, language: String,
         question: String,
         recognizedText: [String] = [], windowContext: String? = nil, alongside: Bool = false) {
        let defaults = ScreenRequestDefaults.current
        let role = String(role.prefix(defaults.look.roleLimit))
        var recent = [(question: String, answer: String)]()
        var end = items.endIndex
        while end - 2 >= items.startIndex && recent.count < 3 {
            end -= 2
            let question = items[end], answer = items[end + 1]
            guard answer.removed != true, answer.interruption == nil, !answer.failedToolResponse,
                  answer.problem == nil, !answer.text.isEmpty else { continue }
            guard !answer.isLegacyScreenEvent, question.removed != true, !question.text.isEmpty else { continue }
            recent.append((question.contextualized(String(question.text.prefix(360))), String(answer.text.prefix(440))))
        }
        // Give the model an ordinary chat. Earlier text retains its speaker,
        // and the sole image is attached directly to the new user request.
        var instructions = DefaultResources.render(defaults.look.system.joined(separator: "\n"),
            ["role": role, "language": VoiceDefaults.shared.language(language).name])
        if alongside { instructions += "\n" + defaults.look.alongsideInstruction }
        var input = question + "\n\n[" + defaults.look.attachedFrame + "]"
        if let windowContext, !windowContext.isEmpty {
            input += "\nАктивное окно: " + LocalPrompt.escape(windowContext)
        }
        if !recognizedText.isEmpty, let data = try? JSONSerialization.data(withJSONObject: recognizedText) {
            instructions += "\n" + defaults.look.recognizedTextInstruction
            input += "\n" + defaults.look.recognizedTextLabel + ": " + String(decoding: data, as: UTF8.self)
        }
        var dialogue = [Turn(role: "system", text: instructions)]
        for pair in recent.reversed() {
            dialogue.append(Turn(role: "user", text: pair.question))
            dialogue.append(Turn(role: "assistant", text: pair.answer))
        }
        dialogue.append(Turn(role: "user", text: input, images: [jpeg]))
        turns = dialogue
    }
}
