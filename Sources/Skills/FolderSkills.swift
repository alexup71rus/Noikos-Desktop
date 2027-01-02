import CoreFoundation
import Foundation

struct SkillEntry {
    enum Source {
        case folder(URL)
        case authored(URL)

        var url: URL {
            switch self {
            case .folder(let url), .authored(let url): return url
            }
        }
    }

    let info: SkillInfo
    let source: Source
    let tool: ToolSpec?
    let templateFile: URL?
    let height: Double

    var canReuseCard: Bool {
        guard case .folder = source else { return false }
        return tool != nil && templateFile != nil && !info.instant &&
            info.servers.isEmpty && info.tools.isEmpty && info.uses.isEmpty
    }

    var hasActions: Bool {
        !info.servers.isEmpty || !info.tools.isEmpty || !info.uses.isEmpty || tool != nil
    }

    func checkAvailability(against existing: [String: SkillEntry], allowOverride: Bool = false) throws {
        let id = info.id
        guard !existing.keys.contains(where: {
            $0.caseInsensitiveCompare(id) == .orderedSame && (!allowOverride || $0 != id)
        }) else {
            throw NoikosError("Навык с идентификатором «\(id)» уже существует.")
        }
        let otherTools = Set(existing.values.filter { $0.info.id != id }.flatMap(\.registeredToolNames))
        if let conflict = registeredToolNames.first(where: otherTools.contains) {
            throw NoikosError("Название инструмента «\(conflict)» уже занято.")
        }
    }

    private var registeredToolNames: [String] {
        info.tools.filter { !$0.native }.map(\.name) + [tool?.name].compactMap { $0 }
    }
}

struct FolderSkills {
    static let manifestName = "manifest.json"
    static let manifestLimit = 128 * 1024
    static let instructionsName = "skill.md"
    static let defaultCardHeight: Double = 340
    private static let instructionsLimit = 128 * 1024
    private static let templateLimit = 512 * 1024
    private static let cardHeightRange: ClosedRange<Double> = 180...720
    private static let reservedToolNames = Set(
        [ToolSpec.activationName, SkillCatalogSpecs.listingName, SkillDraft.creationTool.name, ToolSpec.loaderName, ReminderSkillTools.undoName]
            + ToolGroup.allCases.flatMap(\.toolNames)
    ).union(ToolSpec.workspaceActions)

    let directory: URL
    let bundledDirectory: URL?

    func load(from source: SkillFolderFiles, into entries: inout [String: SkillEntry], errors: inout [String]) throws {
        for name in try source.names().sorted() where !name.hasPrefix(".") {
            do {
                guard let kind = try source.kind(name), kind != .file else { continue }
                guard kind == .directory else {
                    throw NoikosError("Папка навыка должна находиться внутри Skills.")
                }
                let folder = try source.folder(name)
                guard try folder.kind(Self.manifestName) != nil else { continue }
                let entry = try read(folder)
                try entry.checkAvailability(against: entries, allowOverride: true)
                entries[entry.info.id] = entry
            } catch {
                errors.append("\(name) — \(error.localizedDescription)")
            }
        }
    }

    func read(_ source: SkillFolderFiles, manifestData snapshot: Data? = nil) throws -> SkillEntry {
        let folder = source.url
        let id = folder.lastPathComponent
        guard SkillTool.validIdentifier(id) else {
            throw NoikosError("Идентификатор папки может содержать латинские буквы, цифры, дефис и подчёркивание.")
        }
        let manifestData = try snapshot ?? source.read(Self.manifestName, limit: Self.manifestLimit)
        guard let manifest = try JSONSerialization.jsonObject(with: manifestData) as? [String: Any],
              let title = manifest["title"] as? String, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let summary = manifest["description"] as? String, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              title.count <= 100, summary.count <= 240 else {
            throw NoikosError("В manifest.json нужны название title и краткое описание description.")
        }
        let hasInstructions = try source.kind(Self.instructionsName) != nil
        if hasInstructions { try source.check(Self.instructionsName, limit: Self.instructionsLimit) }
        let servers = try Self.parseServers(manifest["servers"])
        let tools = try SkillTool.parse(manifest["tools"], servers: servers)
        let uses = try SkillTool.parseUses(manifest["uses"])
        let example = try SkillExample.parse(manifest["example"])
        var tool: ToolSpec?
        var file: URL?
        var height = Self.defaultCardHeight
        var instant = false
        if let artifact = manifest["artifact"] {
            guard let config = artifact as? [String: Any], let name = config["tool"] as? String,
                  SkillTool.validIdentifier(name),
                  let schema = config["schema"] as? [String: Any], schema["type"] as? String == "object" else {
                throw NoikosError("У карточки должны быть tool, template и объектная schema.")
            }
            try SkillSchema.check(schema)
            if let value = config["instant"] {
                guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else {
                    throw NoikosError("Параметр instant должен быть true или false.")
                }
                instant = flag.boolValue
                if instant { try SkillSchema.validate([String: Any](), against: schema) }
            } else if (try? SkillSchema.validate([String: Any](), against: schema)) != nil {
                instant = bundledInstantDefault(id: id, tool: name)
            }
            if config["native"] as? String == BuiltInSkillCard.qr.rawValue,
               BuiltInSkillCard(skillID: id, toolName: name) == .qr {
                file = nil
            } else {
                guard let filename = config["template"] as? String, filename.hasSuffix(".html"),
                      SkillTool.validIdentifier(String(filename.dropLast(".html".count))) else {
                    throw NoikosError("В карточке нужен HTML-шаблон.")
                }
                let templateFile = folder.appending(path: filename)
                try source.check(filename, limit: Self.templateLimit)
                file = templateFile
            }
            tool = SkillCatalogSpecs.card(name: name, description: config["description"] as? String ?? summary,
                                          schema: schema, instant: instant)
            if let configuredHeight = config["height"] {
                guard let value = configuredHeight as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                      Self.cardHeightRange.contains(value.doubleValue) else {
                    throw NoikosError("Высота карточки должна быть от 180 до 720.")
                }
                height = value.doubleValue
            }
        }
        guard hasInstructions || !servers.isEmpty || !tools.isEmpty || !uses.isEmpty || tool != nil else {
            throw NoikosError("Добавь инструкции, инструменты, MCP-сервер или карточку навыка.")
        }
        var names = Self.reservedToolNames
        if let tool, !names.insert(tool.name).inserted {
            throw NoikosError("Название инструмента «\(tool.name)» уже занято.")
        }
        for binding in tools {
            guard names.insert(binding.name).inserted else {
                throw NoikosError("Название инструмента «\(binding.name)» уже занято.")
            }
            if binding.render == "self", tool == nil {
                throw NoikosError("Для render: self нужна карточка навыка.")
            }
            if binding.render == id, binding.render != "self" {
                throw NoikosError("Для карточки этого навыка используй render: self.")
            }
            if instant, binding.render != nil {
                throw NoikosError("Карточка instant не поддерживает показ по результату инструмента.")
            }
        }
        return SkillEntry(
            info: SkillInfo(id: id, title: title, summary: summary, servers: servers, artifactTool: tool?.name,
                            instant: instant, isAuthored: false, cardSkillID: nil, tools: tools, uses: uses, example: example),
            source: .folder(folder), tool: tool, templateFile: file, height: height
        )
    }

    // Existing Documents copies keep local edits when a bundled manifest gains this flag.
    private func bundledInstantDefault(id: String, tool: String) -> Bool {
        guard let bundledDirectory,
              let folder = try? SkillFolderFiles(bundledDirectory).folder(id),
              let data = try? folder.read(Self.manifestName, limit: Self.manifestLimit),
              let manifest = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let artifact = manifest["artifact"] as? [String: Any],
              artifact["tool"] as? String == tool else { return false }
        return artifact["instant"] as? Bool == true
    }

    private static func parseServers(_ source: Any?) throws -> [SkillServer] {
        guard let source else { return [] }
        guard let list = source as? [[String: Any]] else {
            throw NoikosError("Поле servers должно быть списком MCP-серверов.")
        }
        var names: Set<String> = []
        return try list.map { item in
            guard let name = item["name"] as? String, SkillTool.validIdentifier(name), names.insert(name).inserted,
                  item["command"] == nil, item["args"] == nil, item["env"] == nil,
                  let address = item["url"] as? String, let url = URL(string: address),
                  validMCPEndpoint(url) else {
                throw NoikosError("Укажите уникальное имя сервера MCP и адрес HTTPS или локальный HTTP на этом Mac.")
            }
            return SkillServer(name: name, url: url)
        }
    }

    static func instructions(in folder: SkillFolderFiles) throws -> String? {
        guard try folder.kind(instructionsName) != nil else { return nil }
        let text = try folder.readText(instructionsName, limit: instructionsLimit)
        guard !SkillDraft.clean(text).isEmpty else { throw NoikosError("Инструкции навыка пусты.") }
        return text
    }

    static func template(at file: URL, in folder: SkillFolderFiles) throws -> String {
        try folder.readText(file.lastPathComponent, limit: templateLimit)
    }

    func open(_ folder: URL) throws -> SkillFolderFiles {
        let parent = folder.deletingLastPathComponent()
        guard parent.path == directory.path || parent.path == bundledDirectory?.path else {
            throw NoikosError("Папка навыка находится вне выбранного каталога.")
        }
        return try SkillFolderFiles(parent).folder(folder.lastPathComponent)
    }
}
