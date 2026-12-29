import Foundation

struct AuthoredSkills {
    private static let folderName = ".authored"
    private static let prefix = "custom_"
    private static let fileExtension = ".json"
    private static let fileLimit = 1024 * 1024
    private static let staleDraft = SuperGemError("Навык изменился. Откройте его заново.")

    let directory: URL

    private struct Record: Codable {
        let revision: UUID
        let title: String
        let summary: String
        let instructions: String
        let cardSkillID: String?
        let source: String?
        let uses: [String]?

        // Builds before 18 stored these providers as system groups.
        static let legacySources = [
            "Напоминания": [NativeSkillDefinition.reminderList, .reminderAdd, .reminderEdit].map(\.spec.name),
            "Курсы валют": [NativeSkillDefinition.exchangeRates.spec.name]
        ]

        func draft(id: String) -> SkillDraft {
            var draft = SkillDraft(title: title, summary: summary, instructions: instructions,
                                   cardSkillID: cardSkillID, source: source.flatMap(ToolGroup.init(rawValue:)),
                                   skillID: id, revision: revision)
            draft.uses = uses ?? []
            if let source, let names = Self.legacySources[source] {
                draft.uses += names.filter { !draft.uses.contains($0) }
            }
            return draft
        }
    }

    static func isCollectionFolder(_ name: String) -> Bool { name == folderName }

    static func isCollectionFile(_ name: String) -> Bool {
        name.hasPrefix(prefix) && name.hasSuffix(fileExtension)
    }

    static func fileName(for id: String) -> String { id + fileExtension }

    static func openFolder(in root: SkillFolderFiles, create: Bool = false) throws -> SkillFolderFiles {
        if create { try root.createFolder(folderName, allowExisting: true) }
        return try root.folder(folderName)
    }

    private static func newID() -> String { prefix + UUID().uuidString.lowercased() }

    func draft(for id: String, entries: [String: SkillEntry]) throws -> SkillDraft {
        let file = try authoredFile(for: id, entries: entries)
        return try read(file).draft(id: id)
    }

    func save(_ draft: SkillDraft, entries: [String: SkillEntry]) throws -> String {
        if let message = draft.validationMessage { throw SuperGemError(message) }
        _ = try SkillTool.parseUses(draft.uses)
        let id: String
        let file: URL
        if let existingID = draft.skillID {
            id = existingID
            file = try authoredFile(for: id, entries: entries)
            let existing = try read(file)
            guard existing.revision == draft.revision else { throw Self.staleDraft }
        } else {
            let folder = try Self.openFolder(in: SkillFolderFiles(directory), create: true)
            var candidate: String
            repeat { candidate = Self.newID() } while entries[candidate] != nil
            id = candidate
            file = folder.url.appending(path: Self.fileName(for: id), directoryHint: .notDirectory)
        }

        let data = try JSONEncoder().encode(Record(
            revision: UUID(),
            title: SkillDraft.clean(draft.title), summary: SkillDraft.clean(draft.summary),
            instructions: SkillDraft.clean(draft.instructions), cardSkillID: draft.cardSkillID,
            source: draft.source?.rawValue, uses: draft.uses.isEmpty ? nil : draft.uses
        ))
        guard data.count <= Self.fileLimit else { throw SuperGemError("Черновик слишком большой.") }
        if draft.skillID == nil {
            let staging = file.deletingLastPathComponent().appending(path: "." + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: staging) }
            try data.write(to: staging, options: .withoutOverwriting)
            try FileManager.default.moveItem(at: staging, to: file)
        } else {
            try data.write(to: file, options: .atomic)
        }
        return id
    }

    func delete(_ draft: SkillDraft, entries: [String: SkillEntry]) throws -> String {
        guard let id = draft.skillID else { throw SuperGemError("Навык ещё не сохранён.") }
        let file = try authoredFile(for: id, entries: entries)
        let existing = try read(file)
        guard existing.revision == draft.revision else { throw Self.staleDraft }
        try FileManager.default.removeItem(at: file)
        return id
    }

    func load(from root: SkillFolderFiles, into entries: inout [String: SkillEntry], errors: inout [String]) {
        do {
            guard try root.kind(Self.folderName) != nil else { return }
            let folder = try Self.openFolder(in: root)
            for name in try folder.names() where name.hasSuffix(Self.fileExtension) && !name.hasPrefix(".") {
                let file = folder.url.appending(path: name, directoryHint: .notDirectory)
                let id = file.deletingPathExtension().lastPathComponent
                do {
                    guard id.hasPrefix(Self.prefix),
                          UUID(uuidString: String(id.dropFirst(Self.prefix.count))) != nil,
                          entries[id] == nil else { throw SuperGemError("Идентификатор навыка недоступен.") }
                    let record = try Self.decode(folder.read(name, limit: Self.fileLimit))
                    entries[id] = Self.entry(record, id: id, file: file)
                } catch {
                    errors.append("\(id) — \(error.localizedDescription)")
                }
            }
        } catch {
            errors.append(error.localizedDescription)
        }
    }

    func captureImport(_ source: SkillFolderFiles, name: String) throws -> (SkillEntry, Data) {
        let record = try Self.decode(source.read(name, limit: Self.fileLimit))
        let id = Self.newID()
        let draft = record.draft(id: id)
        let imported = Record(revision: UUID(), title: record.title, summary: record.summary,
                              instructions: record.instructions, cardSkillID: draft.cardSkillID,
                              source: draft.source?.rawValue, uses: draft.uses)
        let file = directory.appending(path: Self.folderName, directoryHint: .isDirectory)
            .appending(path: Self.fileName(for: id), directoryHint: .notDirectory)
        let data = try JSONEncoder().encode(imported)
        guard data.count <= Self.fileLimit else { throw SuperGemError("Навык слишком большой.") }
        return (Self.entry(imported, id: id, file: file), data)
    }

    func exportContents(at file: URL) throws -> Data {
        let data = try readData(file)
        _ = try Self.decode(data)
        return data
    }

    private func authoredFile(for id: String, entries: [String: SkillEntry]) throws -> URL {
        guard let entry = entries[id], case .authored(let file) = entry.source else {
            throw SuperGemError("Этот навык доступен для редактирования в Finder.")
        }
        return file
    }

    private func read(_ file: URL) throws -> Record {
        try Self.decode(readData(file))
    }

    private func readData(_ file: URL) throws -> Data {
        let folder = try Self.openFolder(in: SkillFolderFiles(directory))
        return try folder.read(file.lastPathComponent, limit: Self.fileLimit)
    }

    private static func decode(_ data: Data) throws -> Record {
        let record = try JSONDecoder().decode(Record.self, from: data)
        if let source = record.source, ToolGroup(rawValue: source) == nil, Record.legacySources[source] == nil {
            throw SuperGemError("Неизвестный источник навыка.")
        }
        if let message = record.draft(id: "").validationMessage { throw SuperGemError(message) }
        _ = try SkillTool.parseUses(record.uses)
        return record
    }

    private static func entry(_ record: Record, id: String, file: URL) -> SkillEntry {
        let draft = record.draft(id: id)
        let info = SkillInfo(id: id, title: record.title, summary: record.summary, servers: [],
                             artifactTool: nil, instant: false, isAuthored: true, cardSkillID: record.cardSkillID,
                             uses: draft.uses + (draft.source?.toolNames ?? []))
        return SkillEntry(info: info, source: .authored(file), tool: nil, templateFile: nil, height: 0)
    }
}
