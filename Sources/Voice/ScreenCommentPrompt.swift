import Foundation

/// Preserve the speakers and chronology of the active conversation. There is
/// just one frame, with no tool transcripts, reasoning or historical attachments.
struct ScreenCommentPrompt {
    let history: ScreenDialogueHistory
    var turns: [Turn] { history.turns }

    init(items: ArraySlice<ChatItem>, jpeg: Data, role: String, prompt: String,
         language: String, recent: [String], recognizedText: [String],
         summary: String = "", contextLimit: Int, family: ModelFamily? = nil) {
        let config = ScreenRequestDefaults.current
        let language = VoiceDefaults.shared.language(language).name
        func system(role: String, instruction: String) -> String {
            DefaultResources.render(config.comments.system.joined(separator: "\n"),
                                    ["role": role, "language": language, "prompt": instruction])
        }
        // Keep the editable instruction and the final task even when every
        // optional field is full. Recent speech is more useful than OCR.
        let hasHistory = !items.isEmpty || !summary.isEmpty
        // The small local vision model tends to skip specific requests when
        // asked only for a general impression. Keep casual comments unchanged.
        let request: String
        if !hasHistory {
            request = config.comments.request
        } else if family == .lfm3, prompt != config.comments.prompt {
            request = config.comments.focusedDialogueRequest
        } else {
            request = config.comments.dialogueRequest
        }
        var room = ScreenDialogueHistory.textRoom(limit: contextLimit, output: config.comments.outputLimit,
                                                   hasHistory: hasHistory)
        room = max(0, room - system(role: "", instruction: "").utf8.count - request.utf8.count)
        let instruction = ScreenDialogueHistory.fit(LocalPrompt.escape(String(prompt.prefix(config.comments.promptLimit))),
                                                     bytes: room * 2 / 3)
        room -= instruction.utf8.count
        let role = ScreenDialogueHistory.fit(LocalPrompt.escape(role), bytes: min(1_800, recent.isEmpty ? room : room / 2))
        room -= role.utf8.count
        var input = [String]()
        if !recent.isEmpty, room > 90 {
            let lines = recent.suffix(config.comments.unansweredLimit).joined(separator: "\n")
            let label = "Уже сказано вслух:\n"
            let spoken = label + ScreenDialogueHistory.fit(LocalPrompt.escape(lines),
                                                           bytes: min(1_800, room - label.utf8.count - 2))
            input.append(spoken)
            room -= spoken.utf8.count + 2
        }
        let label = config.look.recognizedTextLabel + ": "
        if !recognizedText.isEmpty, room > label.utf8.count + 60 {
            input.append(label + ScreenDialogueHistory.fit(LocalPrompt.escape(recognizedText.joined(separator: " ")),
                                                           bytes: min(960, room - label.utf8.count - 2)))
        }
        input.append(request)
        history = ScreenDialogueHistory(items: items, summary: summary, instructions: system(role: role, instruction: instruction),
                                        frame: input.joined(separator: "\n\n"), jpeg: jpeg,
                                        contextLimit: contextLimit, outputLimit: config.comments.outputLimit)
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
        let silence = ["skip", "пропуск", "нечего добавить", "нечего комментировать", "без комментариев",
                       "no comment", "nothing to add"]
        guard (1...20).contains(tokens.count), !silence.contains(tokens.joined(separator: " ")),
              !recent.contains(where: { words($0) == tokens }) else { return nil }
        return text
    }
}
