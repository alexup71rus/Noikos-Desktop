import Foundation

/// Only short stretches of visible dialogue from the active provider's scope are
/// relevant. No tool transcripts, files, reasoning, recaps or previous images.
struct ScreenCommentPrompt {
    private let privateInstruction: String
    let turns: [Turn]

    init(items: ArraySlice<ChatItem>, jpeg: Data, role: String, prompt: String, language: String,
         scope: ScreenScope = ScreenCommentDefaults.current.settings.scope, question: String? = nil,
         recognizedText: [String] = [], windowContext: String? = nil) {
        let defaults = ScreenCommentDefaults.current
        let role = String(role.prefix(defaults.settings.promptLimit))
        let area = defaults.context.area(scope)
        var recent = [(question: String, answer: String, automatic: Bool, inspection: Bool)]()
        var exchanges = 0, comments = 0
        var end = items.endIndex
        while end - 2 >= items.startIndex && exchanges < 3 {
            end -= 2
            let question = items[end], answer = items[end + 1]
            guard answer.removed != true, answer.interruption == nil, !answer.failedToolResponse,
                  answer.problem == nil, !answer.text.isEmpty else { continue }
            if answer.screenComment == true {
                guard comments < 3 else { continue }
                recent.append((defaults.history.marker, String(answer.text.prefix(360)), true, false))
                comments += 1
                continue
            }
            guard question.removed != true, !question.text.isEmpty,
                  !answer.activities.contains(where: { $0.name == ScreenCommentControl.activityTitle }) else { continue }
            recent.append((String(question.text.prefix(360)), String(answer.text.prefix(440)), false,
                           answer.screenInspection == true))
            exchanges += 1
        }
        privateInstruction = question == nil ? prompt : ""
        if let question {
            // Give the model an ordinary chat. Earlier text retains its speaker,
            // and the sole image is attached directly to the new user request.
            var instructions = DefaultResources.render(defaults.look.system.joined(separator: "\n"),
                ["role": role, "language": VoiceDefaults.shared.language(language).name])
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
            return
        }
        let history = recent.reversed().map { pair in
            if pair.automatic {
                return DefaultResources.render(defaults.history.screenComment, ["comment": pair.answer])
            }
            let template = pair.inspection ? defaults.history.inspection : defaults.history.exchange
            return DefaultResources.render(template, ["question": pair.question, "answer": pair.answer])
        }.joined(separator: "\n")
        let automatic = defaults.automatic
        let system = DefaultResources.render(automatic.system.joined(separator: "\n"),
            ["role": role, "events": automatic.events.map(\.instruction).joined(separator: "\n"),
             "prompt": prompt, "language": VoiceDefaults.shared.language(language).name])
        var input = DefaultResources.render(history.isEmpty ? automatic.inputWithoutHistory : automatic.inputWithHistory,
                                            ["scope": area, "history": history])
        if let windowContext, !windowContext.isEmpty {
            input += "\nАктивное окно: " + LocalPrompt.escape(windowContext)
        }
        turns = [Turn(role: "system", text: system), Turn(role: "user", text: input, images: [jpeg])]
    }

    private struct Observation: Decodable {
        let event: String?
        let detail: String?
        let speak: Bool?
        let comment: String?
    }

    enum Result {
        case spoken(String), skipped(String)
        var comment: String? { if case let .spoken(text) = self { return text }; return nil }
        var status: String { if case let .skipped(reason) = self { return reason }; return "Комментарий добавлен в чат" }
    }

    func result(_ reply: Reply) -> Result {
        guard reply.calls.isEmpty, reply.text.utf8.count <= 4096 else { return .skipped("Ответ не подходит для озвучки") }
        var payload = reply.text.split(whereSeparator: \.isNewline).filter {
            !$0.trimmingCharacters(in: .whitespaces).hasPrefix("```")
        }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if payload.uppercased() == "[SKIP]" { return .skipped("Модель решила промолчать") }
        // Some local models finish both strings and omit the final object delimiter.
        // Never complete a string or send malformed output to the speech engine.
        if payload.first == "{", payload.last == "\"" { payload.append("}") }
        guard let result = try? JSONDecoder().decode(Observation.self, from: Data(payload.utf8)) else {
            return .skipped("Модель не соблюла формат ответа")
        }
        if result.speak == false || result.comment?.localizedCaseInsensitiveContains("[SKIP]") == true {
            return .skipped("Модель решила промолчать")
        }
        // The model chooses one event in the same pass as the observation. Extra
        // prose never turns a quiet or unknown event into an interruption.
        guard let event = ScreenCommentDefaults.current.automatic.events.first(where: { $0.id == result.event })
        else { return .skipped("Модель не соблюла формат ответа") }
        guard event.speak else { return .skipped("Модель решила промолчать") }
        guard let comment = result.comment, let detail = result.detail,
              detail.contains(where: { $0.isLetter || $0.isNumber })
        else { return .skipped("Модель не соблюла формат ответа") }
        let text = comment.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard (1...360).contains(text.count), text.contains(where: \.isLetter), !text.contains("<think>") else {
            return .skipped("Ответ не подходит для озвучки")
        }
        // Check the private prompt independently of its surrounding template.
        let instructions = privateInstruction + "\n" + turns[0].text
        for line in instructions.split(whereSeparator: \.isNewline) where line.count >= 8 {
            let fragment = line.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if text.localizedCaseInsensitiveContains(fragment) || Self.copiesInstruction(text, fragment) { return .skipped("Ответ повторяет инструкцию") }
        }
        return .spoken(text)
    }

    private static func copiesInstruction(_ text: String, _ previous: String) -> Bool {
        func words(_ input: String) -> Set<Substring> {
            Set(input.lowercased().split { !$0.isLetter && !$0.isNumber })
        }
        let now = words(text), before = words(previous)
        // Sørensen–Dice similarity tolerates short interjections and punctuation changes.
        let count = now.count + before.count
        guard count > 0 else { return false }
        return now.intersection(before).count * 5 >= count * 2
    }
}
