import Foundation

/// Use the active chat's visible dialogue and a single fresh frame.
struct ScreenRequestPrompt {
    let history: ScreenDialogueHistory
    var turns: [Turn] { history.turns }

    init(items: ArraySlice<ChatItem>, jpeg: Data, role: String, language: String,
         question: String,
         recognizedText: [String] = [], windowContext: String? = nil, alongside: Bool = false,
         summary: String = "", contextLimit: Int = ScreenRequestDefaults.current.look.contextLimit) {
        let defaults = ScreenRequestDefaults.current
        let language = VoiceDefaults.shared.language(language).name
        func system(_ role: String) -> String {
            var instructions = DefaultResources.render(defaults.look.system.joined(separator: "\n"),
                ["role": role, "language": language])
            if alongside { instructions += "\n" + defaults.look.alongsideInstruction }
            return instructions
        }

        // Give the actual question priority over a long role, a window title
        // or OCR hints. Keep both ends when the request itself is very long.
        let attached = "\n\n[" + defaults.look.attachedFrame + "]"
        var room = ScreenDialogueHistory.textRoom(limit: contextLimit, output: defaults.look.outputLimit,
                                                   hasHistory: !items.isEmpty || !summary.isEmpty)
        room = max(0, room - system("").utf8.count - attached.utf8.count)
        let role = LocalPrompt.escape(String(role.prefix(defaults.look.roleLimit)))
        let reserveForRole = min(role.utf8.count, room / 4)
        let question = ScreenDialogueHistory.fit(question, bytes: room - reserveForRole)
        room -= question.utf8.count
        let roleText = ScreenDialogueHistory.fit(role, bytes: room)
        room -= roleText.utf8.count
        var instructions = system(roleText)
        var input = question + attached
        if let windowContext, !windowContext.isEmpty, room > 80 {
            let window = "\nАктивное окно: " + ScreenDialogueHistory.fit(LocalPrompt.escape(windowContext),
                                                                        bytes: min(480, room - 40))
            input += window
            room -= window.utf8.count
        }
        let hint = "\n" + defaults.look.recognizedTextInstruction
        let label = "\n" + defaults.look.recognizedTextLabel + ": "
        if !recognizedText.isEmpty, room > hint.utf8.count + label.utf8.count,
           let data = try? JSONSerialization.data(withJSONObject: recognizedText),
           data.count + label.utf8.count + hint.utf8.count <= room {
            instructions += hint
            input += label + String(decoding: data, as: UTF8.self)
        }
        history = ScreenDialogueHistory(items: items, summary: summary, instructions: instructions,
                                        frame: input, jpeg: jpeg, contextLimit: contextLimit,
                                        outputLimit: defaults.look.outputLimit)
    }
}

/// Local and remote screen requests share the active chat's visible dialogue.
/// Keep strings only. Earlier screenshots, file bodies, tools, hidden thoughts
/// and failed attempts cannot reappear when we fit a larger window.
struct ScreenDialogueHistory: Sendable {
    private struct Pair: Sendable {
        let question: String
        let answer: String
    }
    private let newest: [Pair]
    private let recap: String
    private let frame: String
    private let jpeg: Data
    private let instructions: String
    private let estimatedBytes: Int
    let maximumBytes: Int

    /// API providers do not all expose a tokenizer. Count the new frame
    /// and role tags exactly as the regular conversation's estimate does.
    static func textRoom(limit: Int, output: Int, hasHistory: Bool) -> Int {
        let overhead = ContextMemory.estimatedTokens([
            Turn(role: "system", text: ""), Turn(role: "user", text: "", images: [Data()])
        ])
        let available = max(0, limit - output - overhead - min(1_200, limit / 10)) * 3
        // When optional metadata is large, keep room for the previous pair.
        return available - (hasHistory ? min(1_200, available / 5) : 0)
    }

    init(items: ArraySlice<ChatItem>, summary: String, instructions: String, frame: String, jpeg: Data,
         contextLimit: Int, outputLimit: Int) {
        self.instructions = instructions
        self.frame = frame
        self.jpeg = jpeg
        let room = Self.textRoom(limit: contextLimit, output: outputLimit, hasHistory: false)
        estimatedBytes = max(0, room - instructions.utf8.count - frame.utf8.count)

        // Collect candidates for the native tokenizer, not an unbounded copy
        // of a potentially very long chat. Most conversations fit in one pass.
        let ceiling = min(512 * 1_024, contextLimit * 8)
        let summary = LocalPrompt.escape(ChatReplay.excerpt(summary, bytes: ceiling / 3))
        recap = summary.isEmpty ? "" : "[Сводка этого разговора до последних сообщений]\n" + summary + "\n\n"
        var size = recap.utf8.count
        var pairs = [Pair]()
        var end = items.endIndex
        while end - 2 >= items.startIndex && size < ceiling {
            end -= 2
            let question = items[end], answer = items[end + 1]
            guard question.user, !answer.user, question.removed != true, answer.removed != true,
                  question.unavailable != true, answer.unavailable != true, !answer.isLegacyScreenEvent,
                  answer.problem == nil, !answer.failedToolResponse, answer.interruption == nil,
                  !answer.text.isEmpty, !question.text.isEmpty else { continue }
            let pair = Pair(question: question.contextualized(question.text), answer: answer.text)
            pairs.append(pair)
            size += pair.question.utf8.count + pair.answer.utf8.count + Self.pairCost
        }
        newest = pairs
        maximumBytes = min(max(size, recap.utf8.count * 3), ceiling)
    }

    private static let pairCost = 2 * 8 * 3

    var turns: [Turn] {
        [Turn(role: "system", text: instructions)] + conversation(bytes: estimatedBytes)
    }

    func conversation(bytes: Int) -> [Turn] {
        var budget = max(0, bytes)
        var frame = Turn(role: "user", text: frame, images: [jpeg])
        let quote = Self.fit(recap, bytes: newest.isEmpty ? budget : budget / 3)
        budget -= quote.utf8.count
        var reversed = [Turn]()
        for pair in newest {
            let room = budget - Self.pairCost
            let questionBytes = pair.question.utf8.count
            let answerBytes = pair.answer.utf8.count
            guard room >= min(128, questionBytes + answerBytes) else { break }
            let askLimit = max(room / 2, room - min(answerBytes, room))
            let ask = Self.fit(pair.question, bytes: askLimit)
            let answer = Self.fit(pair.answer, bytes: room - ask.utf8.count)
            reversed.append(Turn(role: "assistant", text: answer))
            reversed.append(Turn(role: "user", text: ask))
            budget -= questionBytes + answerBytes + Self.pairCost
        }
        if reversed.isEmpty { frame.text = quote + frame.text }
        else { reversed[reversed.count - 1].text = quote + reversed[reversed.count - 1].text }
        return reversed.reversed() + [frame]
    }

    static func fit(_ text: String, bytes: Int) -> String {
        guard bytes > 0 else { return "" }
        guard text.utf8.count > bytes else { return text }
        let utf8 = text.utf8
        let gap = "\n…\n"
        let edge = bytes < 16 ? bytes : (bytes - gap.utf8.count) / 2
        var left = utf8.index(utf8.startIndex, offsetBy: edge)
        while String.Index(left, within: text) == nil { utf8.formIndex(before: &left) }
        guard bytes >= 16 else { return String(text[..<left]) }
        var right = utf8.index(utf8.endIndex, offsetBy: -edge)
        while String.Index(right, within: text) == nil { utf8.formIndex(after: &right) }
        return String(text[..<left]) + gap + String(text[right...])
    }
}
