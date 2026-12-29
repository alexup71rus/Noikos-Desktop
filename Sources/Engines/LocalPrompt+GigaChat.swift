import Foundation

extension LocalPrompt {
    static let gigaMessageSeparatorToken = "<|message_sep|>"
    static let gigaMessageSeparator = gigaMessageSeparatorToken + "\n\n"
    private static let gigaRoleSeparator = "<|role_sep|>\n"
    static let gigaCallMarker = "<|function_call|>"

    func renderGiga(system: [Turn], conversation: [Turn], tools: [ToolSpec]) throws -> String {
        func message(_ role: String, _ text: String) -> String {
            role + Self.gigaRoleSeparator + text + Self.gigaMessageSeparator
        }
        var prompt = "<s>" + message("developer system", Self.escapeGiga(gigaSystem ?? ""))
        prompt += message("system", Self.escapeGiga(system.map(\.text).joined(separator: "\n\n")))
        if !tools.isEmpty {
            let declarations = try tools.map(Self.gigaToolDefinition).joined(separator: "\n\n")
            prompt += message("function descriptions", Self.escapeGiga(
                "namespace functions {\n" + declarations + "\n\n} // namespace functions\n\n"
            ))
        }
        prompt += message("available functions", try Self.json(tools.map(\.name)))

        var history = conversation[...]
        while let turn = history.popFirst() {
            let content = Self.escapeGiga(turn.text)
            switch turn.role {
            case "user":
                prompt += message("user", content)
            case "tool":
                prompt += message("function result", content)
            case "assistant":
                if turn.calls.isEmpty {
                    prompt += message("assistant", content)
                    continue
                }
                // The native format has only one call per assistant message.
                // Older turns from another model may contain parallel calls.
                var results = Array(history.prefix { $0.role == "tool" })
                history = history.dropFirst(results.count)
                for (index, call) in turn.calls.enumerated() {
                    let name = try Self.json(call.name)
                    let arguments = try Self.json(call.arguments)
                    let body = Self.gigaCallMarker + "{\"name\": \(name), \"arguments\": \(arguments)}"
                    prompt += message("assistant", (index == 0 ? content : "") + body)
                    if let result = results.firstIndex(where: { $0.callID == call.id }) {
                        prompt += message("function result", Self.escapeGiga(results.remove(at: result).text))
                    }
                }
                for result in results {
                    prompt += message("function result", Self.escapeGiga(result.text))
                }
            default:
                break
            }
        }
        return prompt + "assistant" + Self.gigaRoleSeparator + (forcedToolPrefix ?? "")
    }

    private static func escapeGiga(_ text: String) -> String {
        text.replacingOccurrences(of: "<|", with: "＜|")
            .replacingOccurrences(of: "<s>", with: "＜s>")
            .replacingOccurrences(of: "</s>", with: "＜/s>")
    }

    private static func gigaToolDefinition(_ tool: ToolSpec) throws -> String {
        let notes = gigaComments(tool.summary, indent: "")
        let parameters: String
        if let properties = tool.schema["properties"] as? [String: Any], !properties.isEmpty {
            parameters = try "_: " + gigaType(tool.schema, indent: "  ")
        } else {
            parameters = ""
        }
        return notes + "type \(tool.name) = (\(parameters)) => any;"
    }

    private static func gigaComments(_ description: String, indent: String) -> String {
        description.split(whereSeparator: \.isNewline).filter { !$0.allSatisfy(\.isWhitespace) }
            .map { indent + "// " + $0 + "\n" }.joined()
    }

    private static func gigaType(_ schema: [String: Any], indent: String) throws -> String {
        switch schema["type"] as? String {
        case "object":
            let properties = schema["properties"] as? [String: [String: Any]] ?? [:]
            let required = Set(schema["required"] as? [String] ?? [])
            var result = "{\n"
            for name in properties.keys.sorted() {
                guard let rule = properties[name] else { continue }
                result += gigaComments(rule["description"] as? String ?? "", indent: indent)
                for key in ["format", "maxItems", "maximum", "minItems", "minimum", "pattern"] {
                    if let value = rule[key] { result += try indent + "// \(key): " + json(value) + "\n" }
                }
                let plainName = name.range(of: #"^[a-zA-Z_$][a-zA-Z0-9_$]*$"#, options: .regularExpression) != nil
                let key = try plainName ? name : json(name)
                let type = try gigaType(rule, indent: indent + "  ")
                result += indent + key + (required.contains(name) ? "" : "?") + ": " + type + ","
                if let value = rule["default"] ?? rule["defalut_value"] {
                    result += try " // default: " + json(value)
                }
                result += "\n"
            }
            if let additional = schema["additionalProperties"] as? [String: Any] {
                result += try indent + "[key: string]: " + gigaType(additional, indent: indent + "  ") + "\n"
            } else if schema["additionalProperties"] as? Bool == true {
                result += indent + "[key: string]: any\n"
            }
            return result + indent.dropLast(2) + "}"
        case "string", "number", "integer":
            if let values = schema["enum"] as? [Any], !values.isEmpty {
                return try values.map(json).joined(separator: " | ")
            }
            if schema["type"] as? String != "string" { return "number" }
            return ["date-time", "date"].contains(schema["format"] as? String ?? "") ? "Date" : "string"
        case "boolean":
            return "boolean"
        case "array":
            guard let items = schema["items"] as? [String: Any] else { return "Array<any>" }
            let type = try gigaType(items, indent: indent)
            return type.contains(" | ") ? "(\(type))[]" : type + "[]"
        default:
            return "any"
        }
    }
}
