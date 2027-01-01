import Foundation

/// A background observation is independent of the conversation transcript.
/// Only the three most recent visible messages and one fresh frame can enter it.
struct ScreenCommentPrompt {
    let turns: [Turn]

    init(items: ArraySlice<ChatItem>, jpeg: Data, role: String, prompt: String,
         language: String, recent: [String], recognizedText: [String]) {
        let config = ScreenRequestDefaults.current
        let instructions = DefaultResources.render(config.comments.system.joined(separator: "\n"), [
            "role": LocalPrompt.escape(String(role.prefix(480))),
            "language": VoiceDefaults.shared.language(language).name,
            "prompt": LocalPrompt.escape(String(prompt.prefix(config.comments.promptLimit)))
        ])
        var context = [String]()
        var end = items.endIndex
        while end - 2 >= items.startIndex && context.count < 3 {
            end -= 2
            let question = items[end], answer = items[end + 1]
            guard question.user, !answer.user, question.removed != true, answer.removed != true,
                  !answer.isLegacyScreenEvent, answer.problem == nil, !answer.failedToolResponse,
                  answer.interruption == nil, !answer.text.isEmpty, !question.text.isEmpty else { continue }
            context.append("Ты: " + String(answer.text.suffix(300)))
            if context.count < 3 { context.append("Собеседник: " + String(question.text.suffix(300))) }
        }
        var input = [String]()
        if !context.isEmpty { input.append("Недавний разговор:\n" + context.reversed().joined(separator: "\n")) }
        if !recent.isEmpty { input.append("Твои предыдущие комментарии:\n" + recent.suffix(3).joined(separator: "\n")) }
        if !recognizedText.isEmpty {
            input.append(config.look.recognizedTextLabel + ": " + String(recognizedText.joined(separator: " ").prefix(480)))
        }
        input.append(config.comments.request)
        turns = [Turn(role: "system", text: instructions),
                 Turn(role: "user", text: LocalPrompt.escape(input.joined(separator: "\n\n")), images: [jpeg])]
    }

    static func spokenText(_ reply: Reply, recent: [String]) -> String? {
        let text = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard reply.calls.isEmpty, (2...180).contains(text.count), !text.contains("\n"),
              !text.contains("<"), !text.hasPrefix("{"), !text.hasPrefix("["),
              !text.localizedCaseInsensitiveContains("[skip]") else { return nil }
        func words(_ value: String) -> [String] {
            value.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        }
        let tokens = words(text)
        guard (1...20).contains(tokens.count), tokens != ["skip"],
              !recent.contains(where: { words($0) == tokens }) else { return nil }
        return text
    }
}
