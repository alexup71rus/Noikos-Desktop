import Foundation

extension ToolSpec {
    static func workspaceTitle(_ name: String) -> String? {
        switch name {
        case "write_files": "Создание файлов"
        case "edit_file": "Изменение файла"
        case "create_chat_creation": "Создание в чате"
        case "read_chat_creation": "Чтение исходника"
        case "edit_chat_creation": "Правка в чате"
        default: nil
        }
    }
}

extension ChatSession {
    // A compacted result is still editable. A result from before a change
    // of provider must stay outside the new provider's tool context.
    var latestCreation: ChatCreation? {
        for item in items.dropFirst(contextStart).reversed() where !item.user && item.unavailable != true {
            #if os(macOS)
            if item.removed == true { continue }
            #endif
            if let value = item.creations?.last { return value }
        }
        return nil
    }

    var creationTools: [ToolSpec] { ChatCreation.tools(hasPrevious: latestCreation != nil) }
}

extension GenerationRequest {
    // When LFM sees an edit operation but not the source it guesses the
    // missing text. Offer exact replacement once a read or a creation in
    // this turn has supplied the original. A full revision is always possible.
    func prepareCreationTools(_ tools: inout [ToolSpec], current: [Turn]) {
        guard remote == nil, model?.family == .lfm3,
              tools.contains(where: { $0.name == "edit_chat_creation" }),
              !current.contains(where: { $0.calls.contains { ChatCreation.handles($0.name) } }) else { return }
        tools.removeAll { $0.name == "edit_chat_creation" }
    }
}

extension ChatSession {
    /// LFM learns the action from the latest completed revision. If we leave
    /// just the acknowledgement it can claim to have edited a card in prose.
    /// Keep a single receipt while the pair is visible in the current window.
    func withCreationReceipt(_ history: [(Int, Turn)], request: GenerationRequest,
                             tools: [ToolSpec], end: Int) -> [(Int, Turn)] {
        guard request.remote == nil, request.model?.family == .lfm3,
              tools.contains(where: { $0.name == "read_chat_creation" }),
              tools.contains(where: { $0.name == "create_chat_creation" }),
              let (row, final) = history.last, row == end - 1, row > 0, row >= contextStart, final.role == "assistant",
              items[row].creations?.count == 1, let revision = items[row].creations?.last,
              items[row].fileReceipts?.isEmpty != false else { return history }
        let answer = items[row]
        #if os(macOS)
        guard answer.removed != true, items[row - 1].removed != true else { return history }
        #endif
        guard answer.context.isEmpty, answer.unavailable != true, answer.problem == nil, !answer.failedToolResponse, answer.interruption == nil,
              let call = answer.toolTurns.flatMap(\.calls).last(where: {
                  ($0.name == "create_chat_creation" || $0.name == "edit_chat_creation")
              }),
              answer.activities.contains(where: { $0.callID == call.id && !$0.failed }),
              let result = answer.toolTurns.first(where: { $0.role == "tool" && $0.callID == call.id }) else { return history }
        // Represent a completed revision as a single saved result. A patch
        // alone cannot be replayed without the previous source, and the edit
        // tool isn't available until that source has been read again. Keep the
        // original action and arguments untouched in the chat's own record.
        // Do not insert placeholder content: a small model may copy it back.
        let compact = ToolCall(id: call.id, name: "create_chat_creation", arguments: [
            "kind": revision.kind.rawValue, "title": revision.title
        ])
        var replay = Array(history.dropLast())
        replay.append((row, Turn(role: "assistant", text: "", calls: [compact])))
        replay.append((row, Turn(role: "tool", text: ChatReplay.excerpt(result.text, bytes: 512), callID: call.id)))
        replay.append((row, Turn(role: "assistant", text: answer.text.isEmpty ? result.text : answer.text)))
        return replay
    }
}

extension ChatItem {
    var hasOutput: Bool {
        !artifacts.isEmpty || creations?.isEmpty == false || reminderReceipts?.isEmpty == false ||
            fileEvidence?.contains(where: { $0.photo != nil }) == true
    }

    var ranOutWhileThinking: Bool {
        interruption == .outputLimit && !user && unavailable != true && !reasoning.isEmpty &&
            text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !hasOutput &&
            activities.isEmpty && toolTurns.isEmpty && fileReceipts?.isEmpty != false
    }

    var displayedProblem: String? {
        ranOutWhileThinking ? "На ответ не осталось места после рассуждений." : problem
    }

    var artifactIDs: [UUID] {
        artifacts.map(\.id) + (creations?.filter { $0.kind == .html }.map(\.revision) ?? [])
    }

    mutating func recordCreation(_ value: ChatCreation) {
        // A follow-up in the same model turn can revise the preview. Keep
        // earlier messages unchanged so the user can still open that version.
        var list = creations ?? []
        list.removeAll { $0.id == value.id }
        list.append(value)
        creations = list
    }

    /// The live model gets normal paired calls. Later turns get a short receipt
    /// instead of dragging file bodies, source code and edit payloads forward.
    var outputSummary: String {
        var lines = (creations ?? []).map {
            ($0.kind == .html ? "Карточка" : "Документ") + " в чате «" + $0.title + "»."
        }
        if let receipts = fileReceipts {
            lines.append(contentsOf: receipts.map { ChatReplay.excerpt($0, bytes: 860) })
        }
        return lines.joined(separator: "\n")
    }

    mutating func recordFileResult(_ text: String, at index: Int) {
        guard let result = try? JSONDecoder().decode(FolderChanges.Outcome.self, from: Data(text.utf8)) else {
            activities[index].markUnknown()
            return
        }
        let receipt = result.description
        activities[index].result = receipt
        activities[index].failed = result.status != "applied"
        // A partial batch can include successful changes. Never offer to
        // repeat it automatically. Store the exact per-file outcome.
        activities[index].writeState = result.status == "failed" ? .failed : .completed
        fileReceipts = (fileReceipts ?? []) + [receipt]
    }
}
