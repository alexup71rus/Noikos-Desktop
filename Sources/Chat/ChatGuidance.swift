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

    // Describe only the actual menu for this step, never saved preferences
    // or a previous turn. Keep external descriptions out of system instructions.
    func instruction(tools: [ToolSpec], prefix: [String] = [Self.base], search: SearchProvider? = nil) -> String {
        let rules = ChatDefaults.current.guidance
        var instructions = prefix
        let names = Set(tools.map(\.name))
        if !hasSkill && !atLimit {
            var actions = [String]()
            for tool in tools {
                if tool.name == ChatToolCatalog.toolName,
                   let properties = tool.schema["properties"] as? [String: Any],
                   let category = properties[ChatToolCatalog.categoryArgument] as? [String: Any],
                   let categories = category["enum"] as? [String] {
                    actions += categories.filter { ChatToolCatalog.Category(rawValue: $0) != nil }
                } else if let title = ChatDefaults.current.activityLabels[tool.name] {
                    actions.append(tool.name == "web_search" && search == .wikipedia ? SearchProvider.wikipedia.rawValue : title)
                }
            }
            if !actions.isEmpty {
                instructions.append(DefaultResources.render(rules.capabilities, ["actions": actions.joined(separator: ", ")]))
            }
            if names.contains(ChatToolCatalog.toolName) { instructions.append(rules.moreTools) }
        }
        if let group {
            if tools.count == 1, [.kiwix, .web].contains(group) {
                instructions.append(DefaultResources.render(rules.forceLookup, ["group": group.rawValue, "tool": tools[0].name]))
            } else if !tools.isEmpty {
                instructions.append(DefaultResources.render(rules.selectedSource, ["group": group.rawValue]))
            }
        } else if automaticSearch {
            let web = names.contains("web_search")
            let offline = tools.contains(where: ToolGroup.kiwix.includes)
            if web {
                instructions.append(search == .wikipedia ? rules.wikipedia : rules.webSearch)
                if offline {
                    instructions.append(rules.offlineOnly)
                }
            } else if offline {
                instructions.append(rules.noWeb)
            }
        }
        if tools.isEmpty && !hasSkill && !atLimit {
            instructions.append(rules.textOnly)
        }
        if atLimit {
            instructions.append(rules.exhausted)
        }
        return instructions.joined(separator: "\n")
    }
}
