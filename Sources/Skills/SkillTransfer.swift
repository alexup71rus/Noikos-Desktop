import Foundation

struct SkillTransfer {
    struct Preview: Identifiable {
        let id = UUID()
        let destination: URL
        fileprivate let snapshots: [Snapshot]

        var skills: [SkillInfo] { snapshots.map(\.entry.info) }
    }

    fileprivate enum Snapshot {
        case folder(SkillEntry, [String: Data])
        case authored(SkillEntry, Data)

        var entry: SkillEntry {
            switch self {
            case .folder(let entry, _), .authored(let entry, _): return entry
            }
        }
    }

    private static let maximumImportCount = 64
    let folders: FolderSkills
    let authored: AuthoredSkills

    func preview(from url: URL, entries: [String: SkillEntry]) throws -> Preview {
        let parent = try SkillFolderFiles(url.deletingLastPathComponent())
        let name = url.lastPathComponent
        var snapshots: [Snapshot] = []
        switch try parent.kind(name) {
        case .directory:
            let source = try parent.folder(name)
            if try source.kind(FolderSkills.manifestName) != nil {
                let (entry, contents) = try captureFolder(source)
                snapshots.append(.folder(entry, contents))
            } else {
                snapshots = try captureCollection(source)
            }
        case .file where url.pathExtension.lowercased() == "json" && name != FolderSkills.manifestName:
            let (entry, data) = try authored.captureImport(parent, name: name)
            snapshots.append(.authored(entry, data))
        default: break
        }
        guard !snapshots.isEmpty else {
            throw SuperGemError("Выберите папку с manifest.json, папку с несколькими навыками или экспортированный файл навыка JSON.")
        }
        var available = entries
        for snapshot in snapshots {
            let entry = snapshot.entry
            try entry.checkAvailability(against: available)
            available[entry.info.id] = entry
        }
        return Preview(destination: folders.directory, snapshots: snapshots)
    }

    private func captureCollection(_ source: SkillFolderFiles) throws -> [Snapshot] {
        var snapshots: [Snapshot] = []

        func append(_ capture: () throws -> Snapshot) throws {
            guard snapshots.count < Self.maximumImportCount else {
                throw SuperGemError("За один раз можно импортировать до \(Self.maximumImportCount) навыков.")
            }
            snapshots.append(try capture())
        }

        for child in try source.names().sorted() where !child.hasPrefix(".") || AuthoredSkills.isCollectionFolder(child) {
            switch try source.kind(child) {
            case .directory where AuthoredSkills.isCollectionFolder(child):
                let folder = try source.folder(child)
                for file in try folder.names().sorted() where AuthoredSkills.isCollectionFile(file) {
                    try append {
                        let (entry, data) = try authored.captureImport(folder, name: file)
                        return .authored(entry, data)
                    }
                }
            case .directory:
                let folder = try source.folder(child)
                if try folder.kind(FolderSkills.manifestName) != nil {
                    try append {
                        let (entry, contents) = try captureFolder(folder)
                        return .folder(entry, contents)
                    }
                }
            case .file where AuthoredSkills.isCollectionFile(child):
                try append {
                    let (entry, data) = try authored.captureImport(source, name: child)
                    return .authored(entry, data)
                }
            case .unsupported:
                throw SuperGemError("«\(child)» — ссылка или неподдерживаемый файл в коллекции.")
            default: break
            }
        }
        return snapshots
    }

    func install(_ preview: Preview, entries: [String: SkillEntry]) throws -> [String] {
        let root = try SkillFolderFiles(folders.directory)
        let staging = try makeStagingFolder(in: root, operation: "import")
        defer { try? FileManager.default.removeItem(at: staging.url) }

        var available = entries
        var pending: [(name: String, destination: SkillFolderFiles)] = []
        var authoredDestination: SkillFolderFiles?
        for snapshot in preview.snapshots {
            let entry: SkillEntry
            switch snapshot {
            case .authored(let draft, let data):
                try draft.checkAvailability(against: available)
                let destination = try authoredDestination ?? AuthoredSkills.openFolder(in: root, create: true)
                authoredDestination = destination
                let name = AuthoredSkills.fileName(for: draft.info.id)
                try staging.writeNew(data, named: name)
                pending.append((name, destination))
                entry = draft
            case .folder(let folderEntry, let contents):
                let id = folderEntry.info.id
                let folder = try stageFolder(id, contents: contents, in: staging)
                entry = try folders.read(folder)
                try entry.checkAvailability(against: available)
                pending.append((id, root))
            }
            available[entry.info.id] = entry
        }

        var installed: [(name: String, destination: SkillFolderFiles)] = []
        do {
            for item in pending {
                try staging.move(item.name, to: item.destination, as: item.name)
                installed.append(item)
            }
        } catch {
            for item in installed.reversed() {
                try? item.destination.move(item.name, to: staging, as: item.name)
            }
            throw error
        }
        return preview.snapshots.map(\.entry.info.id)
    }

    func export(_ entry: SkillEntry, to destination: URL) throws {
        let target = try SkillFolderFiles(destination)
        let staging = try makeStagingFolder(in: target, operation: "export")
        defer { try? FileManager.default.removeItem(at: staging.url) }

        switch entry.source {
        case .authored(let file):
            let data = try authored.exportContents(at: file)
            try staging.writeNew(data, named: file.lastPathComponent)
            try staging.move(file.lastPathComponent, to: target, as: file.lastPathComponent)
        case .folder(let file):
            let (current, contents) = try captureFolder(folders.open(file))
            let id = current.info.id
            _ = try stageFolder(id, contents: contents, in: staging)
            try staging.move(id, to: target, as: id)
        }
    }

    private func makeStagingFolder(in parent: SkillFolderFiles, operation: String) throws -> SkillFolderFiles {
        let name = ".\(operation)-\(UUID().uuidString)"
        try parent.createFolder(name)
        return try parent.folder(name)
    }

    private func stageFolder(_ id: String, contents: [String: Data], in staging: SkillFolderFiles) throws -> SkillFolderFiles {
        try staging.createFolder(id)
        let folder = try staging.folder(id)
        for (name, data) in contents { try folder.writeNew(data, named: name) }
        return folder
    }

    private func captureFolder(_ source: SkillFolderFiles) throws -> (SkillEntry, [String: Data]) {
        for name in try source.names() where try source.kind(name) == .unsupported {
            throw SuperGemError("«\(name)» — ссылка или неподдерживаемый файл в папке навыка.")
        }
        let manifest = try source.read(FolderSkills.manifestName, limit: FolderSkills.manifestLimit)
        let entry = try folders.read(source, manifestData: manifest)
        for tool in entry.info.tools {
            if tool.native, NativeSkillTools.definitions[tool.name]?.owner != entry.info.id {
                throw SuperGemError("Навыку недоступен обработчик «\(tool.name)».")
            }
            if !tool.native, NativeSkillTools.definitions[tool.name] != nil {
                throw SuperGemError("Название инструмента «\(tool.name)» уже занято.")
            }
        }
        if let tool = entry.tool, NativeSkillTools.definitions[tool.name] != nil {
            throw SuperGemError("Название инструмента «\(tool.name)» уже занято.")
        }

        var contents = [FolderSkills.manifestName: manifest]
        if let instructions = try FolderSkills.instructions(in: source) {
            contents[FolderSkills.instructionsName] = Data(instructions.utf8)
        }
        if let file = entry.templateFile {
            contents[file.lastPathComponent] = Data(try FolderSkills.template(at: file, in: source).utf8)
        }
        return (entry, contents)
    }
}
