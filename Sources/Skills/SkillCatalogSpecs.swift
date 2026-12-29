import Foundation

extension ToolSpec {
    static func object(_ name: String, _ summary: String, _ required: [String] = [],
                       optional: [String] = [], typed: [String: String] = [:],
                       needsMessageTimes: Bool = false) -> ToolSpec {
        let properties = Dictionary(uniqueKeysWithValues: (required + optional).map { ($0, ["type": typed[$0] ?? "string"]) })
        return ToolSpec(name: name, summary: summary, schema: [
            "type": "object", "properties": properties, "required": required, "additionalProperties": false
        ], needsMessageTimes: needsMessageTimes)
    }
}

enum SkillCatalogSpecs {
    static let listingName = "list_skills"
    static let maximumPage = 100_000
    static let pageSize = 16
    static let labelLimit = 72
    private static let activationIndexLimit = 156

    static func activation(names: [String]) -> ToolSpec {
        // Keep descriptions and arbitrary user collections out of this short index.
        var index = ""
        for name in names {
            guard index.count + name.count + 2 <= activationIndexLimit else { continue }
            index += (index.isEmpty ? "" : ", ") + name
        }
        let hint = index.isEmpty ? "" : " " + index + "."
        return .object(ToolSpec.activationName,
            "Подключить навык или карточку по имени.\(hint) Все навыки через \(listingName).", ["name"])
    }

    static let listing = ToolSpec(
        name: listingName,
        summary: "Список навыков с описаниями. Без query — весь каталог по страницам. Для запуска используй \(ToolSpec.activationName).",
        schema: ["type": "object", "additionalProperties": false, "properties": [
            "query": ["type": "string", "maxLength": 120] as [String: Any],
            "page": ["type": "integer", "minimum": 1, "maximum": maximumPage] as [String: Any]
        ]]
    )

    static let creation = ToolSpec.object("create_skill",
        "Создать черновик нового многоразового навыка только по прямой просьбе создать навык.",
        ["title", "instructions"])

    static func card(name: String, description: String, schema: [String: Any], instant: Bool) -> ToolSpec {
        let acceptsEmpty = !instant && (try? SkillSchema.validate([String: Any](), against: schema)) != nil
        let suffix = acceptsEmpty ? ". Можно открыть без аргументов." : ""
        return ToolSpec(name: name, summary: description + suffix, schema: schema)
    }
}
