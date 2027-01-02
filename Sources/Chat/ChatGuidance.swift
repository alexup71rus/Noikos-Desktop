import Foundation

/// Compact, non-secret routing choices. Never persist the rendered prompt, skill text,
/// retrieved documents, summaries or repair feedback as training metadata.
struct ChatGuidance: Codable, Equatable, Sendable {
    static let base = ChatDefaults.current.guidance.base.joined(separator: "\n")

    // For speech timing only. Prose is never a tool invocation or a reason to retry.
    static func promisesToolAction(_ answer: String) -> Bool {
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ChatDefaults.current.guidance.introduction,
                                  with: "", options: .regularExpression)
        // A clarification or an introduction followed by the actual answer is not an empty promise.
        guard text.count < ChatDefaults.current.guidance.promiseLength, !text.contains("?"),
              !text.contains(where: \.isNewline),
              text.range(of: ChatDefaults.current.guidance.nextSentence, options: .regularExpression) == nil else { return false }
        return text.range(
            of: ChatDefaults.current.guidance.promise,
            options: .regularExpression
        ) != nil
    }

    var group: ToolGroup?
    var automaticSearch = true
    var hasSkill = false
    var atLimit = false
    var awaitsLink: Bool?
    // Absent until this turn has saved web results; true after a read attempt.
    var savedSearchReadAttempted: Bool?

    // Keep system guidance minimal and non-redundant: tool schemas themselves
    // describe available functions. Only add non-obvious routing constraints.
    func instruction(tools: [ToolSpec], prefix: [String] = [Self.base], search: SearchProvider? = nil) -> String {
        let rules = ChatDefaults.current.guidance
        var instructions = prefix
        let names = Set(tools.map(\.name))
        if !hasSkill && names.contains("library_list") {
            instructions.append(rules.sharedProjects)
        }
        if awaitsLink == true && names.contains("web_search") && !names.contains("web_read") {
            instructions.append(search == .noikos ? rules.savedReader : rules.linkReader)
        }
        if let savedSearchReadAttempted {
            if names.contains("web_read") {
                if savedSearchReadAttempted {
                    instructions.append("Для фактов с сайта используй текст из web_read. Если сведений мало, отдельно прочитай нужный раздел или следующий результат. Скажи, какие сведения подтвердить не удалось.")
                } else {
                    instructions.append("Карточки Noikos Search — ориентиры. Перед фактическим ответом по сайтам вызови web_read отдельно с ID лучшей страницы. Если нужны только ссылки, перечисли источники: кликабельные ссылки уже приложены. Если хватает текста Kiwix, чтение сайта не нужно.")
                }
            } else {
                instructions.append("Карточки Noikos Search — ориентиры. Скажи, если нужные сведения со страниц остались непроверенными. Ссылки на найденные страницы уже приложены.")
            }
        }
        if let group {
            if tools.count == 1, tools[0].name != "web_read", [.kiwix, .web].contains(group) {
                instructions.append(DefaultResources.render(rules.forceLookup, ["group": group.rawValue, "tool": tools[0].name]))
            } else if !tools.isEmpty {
                instructions.append(DefaultResources.render(rules.selectedSource, ["group": group.rawValue]))
            }
        } else if automaticSearch {
            let web = names.contains("web_search")
            let offline = tools.contains(where: ToolGroup.kiwix.includes)
            if web {
                if search == .wikipedia { instructions.append(rules.wikipedia) }
                if offline && search == .noikos && !hasSkill {
                    instructions.append("web_search проверяет сохранённые страницы и включённые архивы Kiwix. Учитывай дату источника.")
                } else if offline && search != .noikos {
                    instructions.append(rules.offlineOnly)
                }
            } else if offline {
                instructions.append(rules.noWeb)
            }
        }
        if tools.isEmpty && !hasSkill && !atLimit {
            instructions.append(rules.textOnly)
        }
        if names.contains("write_files") {
            instructions.append("На просьбу что-то изменить сначала вызови подходящий инструмент. Прочитай содержимое перед правкой. Не выдумывай результаты.")
        }
        if names.contains("read_chat_creation"), !names.contains("edit_chat_creation") {
            instructions.append("Чтобы продолжить работу над карточкой или документом, сначала вызови read_chat_creation. Сохрани функциональность при правке.")
        }
        if atLimit {
            instructions.append(rules.exhausted)
        }
        return instructions.joined(separator: "\n")
    }
}
