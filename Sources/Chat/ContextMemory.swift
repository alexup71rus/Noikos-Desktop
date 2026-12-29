import Foundation

struct ContextMemory: Codable, Equatable {
    var start = 0
    var summary = ""
    var compressions = 0
    // Keep a small verbatim record of what the user asked, even if a small
    // model drops a name or other detail while updating the recap.
    var earlierRequests: [String] = []
    var briefSearchBefore: Int?
    var briefToolsBefore: Int?

    // Keep tool calls with their results. An interrupted request can inform
    // the immediate follow-up through its text and the interruption notice.
    func historicalTurns(_ items: [ChatItem], vision: Bool, replayTools: Bool = true,
                         briefResults: Bool = false, briefSearchResults: Bool = false,
                         activeSkills: Set<String> = [], preserveCardCatalog: Bool = false,
                         contextLimit: Int = ContextWindow.fallback, includingLatest: Bool = false) -> [(Int, Turn)] {
        var result: [(Int, Turn)] = []
        // In-flight requests own the last pair. Between turns the same builder
        // includes that pair, now completed, without appending a fake question.
        let end = items.count - (includingLatest ? 0 : 2)
        let loader = replayTools ? activeCardLoader(in: items, last: end - 1, skills: activeSkills) : nil
        for i in stride(from: start, to: end - 1, by: 2) {
            let question = items[i], answer = items[i + 1]
            guard question.user, !answer.user else { continue }
            // Remember a confirmed change without replaying the command or
            // exposing the classifier prompt, its decisions or screen data.
            if let minutes = answer.screenPauseMinutes {
                if question.removed != true, answer.removed != true {
                    let config = ScreenCommentDefaults.current
                    let event = config.classifier.controlEvent(minutes: minutes)
                    result.append((i, Turn(role: "user", text: config.history.controlEvent)))
                    result.append((i + 1, Turn(role: "assistant", text: event)))
                }
                continue
            }
            // Legacy control entries do not have a typed outcome.
            if answer.activities.contains(where: { $0.name == ScreenCommentControl.activityTitle }) { continue }
            // Some local templates require strict user/assistant alternation.
            // Keep the surviving side in its own role, without replaying deleted data.
            if question.removed == true {
                guard !answer.text.isEmpty, answer.interruption == nil, answer.problem == nil,
                      !answer.failedToolResponse else { continue }
                // Automatic observations have no user-authored text or persistent image.
                let marker = answer.screenComment == true ? ScreenCommentDefaults.current.history.marker : "[Вопрос удалён]"
                result.append((i, Turn(role: "user", text: marker)))
                result.append((i + 1, Turn(role: "assistant", text: answer.text)))
                continue
            }
            if answer.removed == true {
                let keepPhotos = vision && i >= end - 2
                result.append((i, question.turn(vision: vision, omitImages: vision && !keepPhotos)))
                result.append((i + 1, Turn(role: "assistant", text: "[Ответ удалён]")))
                continue
            }
            let interruptedBatch = answer.interruption != nil && replayTools && !answer.toolTurns.isEmpty
            if let interruption = answer.interruption, !interruptedBatch {
                if i == end - 2, let notice = interruption.continuationNotice, !question.text.isEmpty {
                    result.append((i, Turn(role: "user", text: question.text, sentAt: question.createdAt, utcOffset: question.utcOffset)))
                    result.append((i + 1, Turn(role: "assistant", text: notice)))
                }
                continue
            }
            guard !question.context.isEmpty || !question.attachments.isEmpty else { continue }
            // A generation error can occur after a search has succeeded. Replay
            // the completed lookup, never a partial answer or the diagnostic.
            let failed = !interruptedBatch && (answer.problem != nil || answer.failedToolResponse)
            if failed && (!replayTools || (answer.sources.isEmpty && answer.references.isEmpty)) { continue }
            let liveID = loader == i + 1 ? answer.recentCard?.callID : nil
            let toolTurns = replayTools ? Self.completedToolTurns(answer.toolTurns, liveActivation: liveID,
                                                                   keepListing: preserveCardCatalog && liveID != nil,
                                                                   searchesOnly: failed) : []
            if (failed || interruptedBatch) && toolTurns.isEmpty { continue }
            // Render arguments and service results are already present in the
            // native tool turns. Preserve the text fallback for text-only turns.
            let cards = toolTurns.isEmpty ? answer.context : ""
            var text: String
            if interruptedBatch {
                text = ChatDefaults.current.repair.interruptedBatch
            } else if failed {
                text = "Результаты поиска получены. Ответ не завершён."
            } else {
                text = [cards, answer.text].filter { !$0.isEmpty }.joined(separator: "\n")
            }
            guard !text.isEmpty || !toolTurns.isEmpty else { continue }
            if text.isEmpty {
                text = answer.artifacts.isEmpty ? "Вызов инструмента завершён." : "Карточка показана."
            }
            // Keep raw images only on the immediately preceding exchange so
            // follow-up clarifications can inspect them without re-encoding old
            // screenshots and wiping the KV cache on every turn in an 8K window.
            let keepPhotos = vision && i >= end - 2
            result.append((i, question.turn(vision: vision, omitImages: vision && !keepPhotos)))
            let count = toolTurns.count(where: { $0.role == "tool" })
            let briefTools = briefResults || i < (briefToolsBefore ?? 0)
            let briefSearch = briefSearchResults || i < (briefSearchBefore ?? 0)
            let bytesPerResult = ChatReplay.resultBudget(count: count, brief: briefTools)
            let searchIDs = Self.searchCallIDs(toolTurns)
            result += toolTurns.map { turn in
                var previous = turn
                if turn.role == "tool" {
                    if let id = turn.callID, searchIDs.contains(id) {
                        if briefSearch {
                            previous.text = Self.searchResultForHistory(turn.text, limit: contextLimit)
                        }
                    } else {
                        previous.text = ChatReplay.excerpt(turn.text, bytes: bytesPerResult)
                    }
                }
                return (i + 1, previous)
            }
            result.append((i + 1, Turn(role: "assistant", text: text)))
        }
        return result
    }

    // Consecutive refinements call the renderer directly. Keep its original
    // declaration at the loader until the card expires or history is compacted.
    private func activeCardLoader(in items: [ChatItem], last: Int, skills: Set<String>) -> Int? {
        guard last > start, let skill = items[last].recentCard?.skillID, skills.contains(skill) else { return nil }
        for index in stride(from: last, through: start + 1, by: -2) {
            let answer = items[index]
            guard answer.interruption == nil, answer.problem == nil,
                  let card = answer.recentCard, card.skillID == skill else { break }
            if let id = card.callID {
                if index == last { return index }
                return answer.toolTurns.contains { $0.callID == id && $0.introducedTools?.isEmpty == false } ? index : nil
            }
        }
        return nil
    }

    private static func completedToolTurns(_ turns: [Turn], liveActivation: String?, keepListing: Bool,
                                           searchesOnly: Bool) -> [Turn] {
        let searches = searchesOnly ? searchCallIDs(turns) : nil
        var index = 0
        var result: [Turn] = []
        while index < turns.count {
            let turn = turns[index]
            index += 1
            guard turn.role == "assistant", !turn.calls.isEmpty else { continue }
            let counts = Dictionary(grouping: turn.calls, by: \.id).mapValues(\.count)
            var responses: [String: Turn] = [:]
            while index < turns.count, turns[index].role == "tool" {
                let response = turns[index]
                index += 1
                guard let id = response.callID, !id.isEmpty, counts[id] == 1, responses[id] == nil else { continue }
                responses[id] = Turn(role: "tool", text: response.text, callID: id, introducedTools: response.introducedTools)
            }
            // Removing the discovery result before an active Responses card
            // would change the prefix before its additional_tools declaration.
            // Discard both when the renderer expires, keeping actual results.
            let calls = turn.calls.filter {
                responses[$0.id] != nil && (searches?.contains($0.id) ?? true) &&
                    ChatReplay.retains($0.name, live: $0.id == liveActivation, keepListing: keepListing)
            }
            guard !calls.isEmpty else { continue }
            // The chat row already contains any visible preamble.
            result.append(Turn(role: "assistant", text: "", calls: calls))
            // Some local templates pair parallel results by order. Stored
            // results still use the call ID as the source of truth.
            result += calls.compactMap { responses[$0.id] }
        }
        return result
    }

    // Keep an explicit recap distinct from real user messages, even after several compactions.
    func prompt(system: String, history: [(Int, Turn)], current: [Turn], includeRecap: Bool = true) -> [Turn] {
        var instruction = system
        if includeRecap, !summary.isEmpty {
            let quoted = (try? JSONEncoder().encode(notes)).map { String(decoding: $0, as: UTF8.self) } ?? ""
            instruction += "\n" + DefaultResources.render(HistoryDefaults.current.context, ["summary": quoted])
        }
        let prefix = instruction.isEmpty ? [] : [Turn(role: "system", text: instruction)]
        return prefix + history.map(\.1) + current
    }

    static func estimatedTokens(_ messages: [Turn], tools: [ToolSpec] = []) -> Int {
        var total = 0
        for message in messages {
            total += 8 + (message.text.utf8.count + message.reasoning.utf8.count) / 3 + message.images.count * 1200
            for call in message.calls {
                total += 12 + ((try? JSONSerialization.data(withJSONObject: call.arguments).count) ?? 0) / 3
            }
        }
        for tool in tools {
            total += 20 + (tool.summary.utf8.count + ((try? JSONSerialization.data(withJSONObject: tool.schema).count) ?? 0)) / 3
        }
        return total
    }

    private var notes: String {
        let fragments = earlierRequests.filter { !summary.contains($0) }
        guard !fragments.isEmpty else { return summary }
        return summary + "\n" + DefaultResources.render(HistoryDefaults.current.requestExcerpts,
                                                        ["requests": fragments.joined(separator: "\n")])
    }

    // Reserve room for the first recap when choosing how much history to retire.
    static func recapBytes(limit: Int) -> Int { min(1200, max(240, limit / 3)) }

    static func compactActiveToolResults(_ turns: inout [Turn], limit: Int, includingLatest: Bool) {
        guard let latest = turns.lastIndex(where: { !$0.calls.isEmpty }) else { return }
        let search = searchCallIDs(turns)
        let searchBytes = max(360, limit / 8)
        let otherBytes = max(450, limit / (includingLatest ? 6 : 4))
        for index in turns.indices where turns[index].role == "tool" && (includingLatest || index < latest) {
            let text = turns[index].text
            let result: String
            if search.contains(turns[index].callID ?? "") {
                result = compactSearchResult(text, bytes: searchBytes)
            } else {
                guard text.utf8.count > otherBytes else { continue }
                if let payload = try? JSONSerialization.jsonObject(with: Data(text.utf8)) {
                    if let object = payload as? [String: Any] {
                        guard object["error"] == nil, object["excerpt"] == nil else { continue }
                    }
                    let fragment = ChatReplay.excerpt(text, bytes: otherBytes / 2)
                    guard let json = try? JSONSerialization.data(withJSONObject: ["excerpt": fragment, "truncated": true]) else {
                        continue
                    }
                    result = String(decoding: json, as: UTF8.self)
                } else {
                    result = ChatReplay.excerpt(text, bytes: otherBytes - 3)
                }
            }
            if result.utf8.count < text.utf8.count { turns[index].text = result }
        }
    }

    static func retiredPrefix(_ history: [(Int, Turn)], saving tokens: Int,
                              keepingRecent: Int) -> [(Int, Turn)] {
        let questions = history.indices.filter { history[$0].1.role == "user" }
        let count = max(0, questions.count - keepingRecent)
        var saved = 0
        for exchange in 0..<count {
            let end = exchange + 1 == questions.count ? history.count : questions[exchange + 1]
            saved += estimatedTokens(history[questions[exchange]..<end].map(\.1))
            if saved >= tokens || exchange == count - 1 { return Array(history.prefix(end)) }
        }
        return []
    }

    // Roll forward once per user turn. Further retirement can keep a bounded
    // excerpt without another generation.
    func compressed(history: [(Int, Turn)], limit: Int, retainingRecent: Bool = true,
                    summarize: (([Turn]) async throws -> String)? = nil) async throws -> Self {
        guard !history.isEmpty else { throw LocalEngineError.promptTooLong }
        let nextQuestion = history.indices.dropFirst().first { history[$0].1.role == "user" }
        let end = retainingRecent ? nextQuestion ?? history.count : history.count
        let retired = history.prefix(end)
        let searchIDs = Self.searchCallIDs(retired.map(\.1))
        let lines = retired.map { _, turn in
            Self.transcriptLine(turn, search: searchIDs.contains(turn.callID ?? ""), limit: limit)
        }
        let transcript = Self.boundedTranscript(lines, bytes: min(9400, limit * 3 / 2))
        // A short exchange must not expand into a full-window recap.
        let recapBytes = min(Self.recapBytes(limit: limit), max(96, notes.utf8.count + transcript.utf8.count / 2))
        let prior = ChatReplay.excerpt(notes, bytes: recapBytes - 3)
        try Task.checkCancellation()
        var recap = ""
        if let summarize {
            let config = HistoryDefaults.current
            let input = DefaultResources.render(config.input, [
                "previous": prior, "dialogue": transcript, "words": String(max(12, recapBytes / 14))
            ])
            let prompt = [Turn(role: "system", text: config.instructions.joined(separator: "\n")),
                          Turn(role: "user", text: input)]
            do {
                recap = try await summarize(prompt).trimmingCharacters(in: .whitespacesAndNewlines)
            } catch LocalEngineError.promptTooLong {
                // The transcript budget is an estimate. Use the same fallback
                // as an empty recap if the tokenizer finds it too large.
            } catch LocalEngineError.emptyReply {}
        }
        try Task.checkCancellation()
        if recap.isEmpty {
            let older = ChatReplay.excerpt(summary, bytes: recapBytes / 2 - 3)
            let recent = Self.boundedTranscript(lines, bytes: recapBytes - older.utf8.count - 1)
            recap = [older, recent].filter { !$0.isEmpty }.joined(separator: "\n")
        }
        if recap.utf8.count > recapBytes { recap = ChatReplay.excerpt(recap, bytes: recapBytes - 3) }
        var requests: [String] = []
        for (_, turn) in retired where turn.role == "user" {
            let text = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let fragment = text.utf8.count <= 360 ? text : ChatReplay.excerpt(text, bytes: 357)
            requests.removeAll { $0 == fragment }
            requests.append(fragment)
        }
        var updated = self
        updated.start = history[end - 1].0 + 1
        updated.summary = recap
        updated.compressions += 1
        updated.earlierRequests = Array(requests.suffix(2))
        return updated
    }

    private static func boundedTranscript(_ lines: [String], bytes: Int) -> String {
        var remaining = bytes
        var excerpts = Array(repeating: "", count: lines.count)
        let order = lines.indices.sorted { lines[$0].utf8.count < lines[$1].utf8.count }
        for (position, index) in order.enumerated() {
            let share = remaining / (order.count - position)
            guard share >= 12 else { break }
            let line = lines[index]
            let value = line.utf8.count < share ? line : ChatReplay.excerpt(line, bytes: share - 4)
            excerpts[index] = value
            remaining -= value.utf8.count + 1
        }
        return excerpts.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private static func transcriptLine(_ turn: Turn, search: Bool, limit: Int) -> String {
        switch turn.role {
        case "user":
            return "Пользователь: " + turn.text + (turn.images.isEmpty ? "" : " [изображение]")
        case "tool":
            let text = search ? searchResultForHistory(turn.text, limit: limit) : ChatReplay.excerpt(turn.text, bytes: 1200)
            return "Результат инструмента [\(turn.callID ?? "")]: " + text
        default:
            let calls = turn.calls.map { call in
                let json = (try? JSONSerialization.data(withJSONObject: call.arguments, options: [.sortedKeys]))
                    .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                return "Вызов инструмента [\(call.id)]: \(call.name) " + ChatReplay.excerpt(json, bytes: 640)
            }
            return (turn.text.isEmpty ? calls : ["Ассистент: " + turn.text] + calls).joined(separator: "\n")
        }
    }
}
