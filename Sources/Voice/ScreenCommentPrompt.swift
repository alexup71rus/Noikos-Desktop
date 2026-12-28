import Foundation

/// Only short stretches of visible dialogue from the active provider's scope are
/// relevant. No tool transcripts, files, reasoning, recaps or previous images.
struct ScreenCommentPrompt {
    private let privateInstruction: String
    let turns: [Turn]

    init(items: ArraySlice<ChatItem>, jpeg: Data, role: String, prompt: String, language: String,
         scope: ScreenScope = .window, question: String? = nil) {
        let defaults = ScreenCommentDefaults.current
        let role = String(role.prefix(defaults.settings.promptLimit))
        let area = defaults.context.area(scope)
        var lines = [String]()
        var exchanges = 0, comments = 0
        var end = items.endIndex
        while end - 2 >= items.startIndex && exchanges < 3 {
            end -= 2
            let question = items[end], answer = items[end + 1]
            guard answer.removed != true, answer.interruption == nil, !answer.failedToolResponse,
                  answer.problem == nil, !answer.text.isEmpty else { continue }
            if answer.screenComment == true {
                guard comments < 3 else { continue }
                lines.append(DefaultResources.render(defaults.history.screenComment,
                    ["comment": String(answer.text.prefix(360))]))
                comments += 1
                continue
            }
            guard question.removed != true, !question.text.isEmpty,
                  !answer.activities.contains(where: { $0.name == ScreenCommentControl.activityTitle }) else { continue }
            let exchange = answer.screenInspection == true ? defaults.history.inspection : defaults.history.exchange
            lines.append(DefaultResources.render(exchange,
                ["question": String(question.text.prefix(360)), "answer": String(answer.text.prefix(440))]))
            exchanges += 1
        }
        privateInstruction = question == nil ? prompt : ""
        let history = lines.reversed().joined(separator: "\n")
        if let question {
            let instructions = DefaultResources.render(defaults.look.system.joined(separator: "\n"),
                ["role": role, "language": language, "scope": area])
            let input = history.isEmpty ? question : DefaultResources.render(defaults.look.inputWithHistory,
                ["history": history, "question": question])
            turns = [Turn(role: "system", text: instructions), Turn(role: "user", text: input, images: [jpeg])]
            return
        }
        let automatic = defaults.automatic
        let task = lines.isEmpty ? automatic.taskWithoutHistory : automatic.taskWithHistory
        let system = DefaultResources.render(automatic.system.joined(separator: "\n"),
            ["role": role, "task": task, "prompt": prompt, "language": language])
        let input = DefaultResources.render(history.isEmpty ? automatic.inputWithoutHistory : automatic.inputWithHistory,
                                            ["scope": area, "history": history])
        turns = [Turn(role: "system", text: system), Turn(role: "user", text: input, images: [jpeg])]
    }

    private struct Observation: Decodable {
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
        guard let comment = result.comment, let detail = result.detail, detail.contains(where: { $0.isLetter || $0.isNumber })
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
