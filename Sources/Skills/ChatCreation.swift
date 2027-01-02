import Combine
import Foundation

struct ChatCreation: Identifiable, Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case html
        case markdown
    }

    let id: UUID
    let revision: UUID
    let title: String
    let kind: Kind
    let content: String

    private static let maximumTitleLength = 120
    fileprivate static let maximumContentBytes = 12 * 1_024

    private enum CodingKeys: String, CodingKey { case id, revision, title, kind, content }

    private init(id: UUID = UUID(), revision: UUID = UUID(), title: String, kind: Kind, content: String) throws {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.unicodeScalars.count <= Self.maximumTitleLength,
              title.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.newlines)) == nil else {
            throw NoikosError("Укажите название до 120 символов в одну строку.")
        }
        guard content.utf8.count <= Self.maximumContentBytes, !content.contains("\0"),
              !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NoikosError("Нужен непустой исходник размером до 12 КБ.")
        }
        self.id = id
        self.revision = revision
        self.title = title
        self.kind = kind
        self.content = content
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(id: fields.decode(UUID.self, forKey: .id), revision: fields.decode(UUID.self, forKey: .revision),
                      title: fields.decode(String.self, forKey: .title), kind: fields.decode(Kind.self, forKey: .kind),
                      content: fields.decode(String.self, forKey: .content))
    }

    var standaloneID: String { "saved." + id.uuidString }

    var artifact: Artifact? {
        guard kind == .html else { return nil }
        // The markup follows the policy so its own head or script cannot precede it.
        let html = """
        <!doctype html>
        <html lang="ru"><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; connect-src 'none'; form-action 'none'; base-uri 'none'; frame-src 'none'; object-src 'none'">
        <meta http-equiv="x-dns-prefetch-control" content="off">
        <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
        <meta name="color-scheme" content="light dark">
        </head><body>
        \(content)
        </body></html>
        """
        return Artifact(id: revision, title: title, height: 420, html: html)
    }

    private enum Action: String {
        case create = "create_chat_creation"
        case read = "read_chat_creation"
        case edit = "edit_chat_creation"

        var spec: ToolSpec {
            let text: [String: Any] = ["type": "string", "maxLength": ChatCreation.maximumContentBytes]
            let title: [String: Any] = ["type": "string", "minLength": 1, "maxLength": ChatCreation.maximumTitleLength]
            let summary: String
            let properties: [String: [String: Any]]
            let required: [String]
            switch self {
            case .create:
                summary = "По просьбе пользователя создать в чате интерактивную HTML-карточку или документ Markdown. Включи весь рабочий JavaScript в HTML. Убедись, что каждое нажатие меняет видимый результат."
                properties = [
                    "kind": ["type": "string", "enum": ["html", "markdown"]],
                    "title": title,
                    "content": ["type": "string", "minLength": 1, "maxLength": ChatCreation.maximumContentBytes,
                                "description": "Исходник до 12 КБ. Для HTML используйте фрагмент с локальными стилями и скриптом, без внешних ресурсов."]
                ]
                required = ["kind", "title", "content"]
            case .read:
                summary = "Прочитать исходник последней карточки или документа в этом чате."
                properties = [:]
                required = []
            case .edit:
                summary = "По просьбе пользователя исправить последний результат в этом чате. Укажите точный уникальный фрагмент и замену, новое название при необходимости."
                properties = [
                    "find": ["type": "string", "minLength": 1, "maxLength": ChatCreation.maximumContentBytes],
                    "replace": text,
                    "title": title
                ]
                required = ["find", "replace"]
            }
            return ToolSpec(name: rawValue, summary: summary, schema: [
                "type": "object", "properties": properties, "required": required, "additionalProperties": false
            ])
        }
    }

    static func tools(hasPrevious: Bool) -> [ToolSpec] {
        let actions: [Action] = hasPrevious ? [.create, .read, .edit] : [.create]
        return actions.map(\.spec)
    }

    static func handles(_ name: String) -> Bool { Action(rawValue: name) != nil }

    static func perform(_ call: ToolCall, previous: ChatCreation?) throws -> (creation: ChatCreation?, result: String) {
        guard let action = Action(rawValue: call.name) else {
            throw NoikosError("Неизвестный инструмент для карточек и документов.")
        }
        try SkillSchema.validate(call.arguments, against: action.spec.schema)
        switch action {
        case .create:
            guard let rawKind = call.arguments["kind"] as? String, let kind = Kind(rawValue: rawKind),
                  let title = call.arguments["title"] as? String, let content = call.arguments["content"] as? String else {
                throw NoikosError("Укажите формат, название и исходник.")
            }
            let created = try ChatCreation(title: title, kind: kind, content: content)
            // A model can return a complete replacement instead of a patch.
            // Keep the link to the saved card. Saving the revision is still manual.
            if let previous, previous.title == created.title, previous.kind == created.kind {
                guard !previous.content.utf8.elementsEqual(created.content.utf8) else {
                    return (nil, "Этот результат уже есть в чате.")
                }
                let revision = try ChatCreation(id: previous.id, title: created.title,
                                                kind: created.kind, content: created.content)
                return (revision, "Результат «\(revision.title)» обновлён в чате.")
            }
            return (created, "Результат «\(created.title)» показан в чате.")
        case .read:
            let creation = try requirePrevious(previous)
            return (nil, "Исходник «\(creation.title)» (\(creation.kind.rawValue)):\n\(creation.content)")
        case .edit:
            let creation = try requirePrevious(previous)
            guard let find = call.arguments["find"] as? String, let replace = call.arguments["replace"] as? String,
                  let match = creation.content.range(of: find, options: .literal) else {
                throw NoikosError("Фрагмент для правки не найден. Прочитайте исходник и скопируйте точный фрагмент.")
            }
            let next = creation.content.index(after: match.lowerBound)
            guard creation.content.range(of: find, options: .literal, range: next..<creation.content.endIndex) == nil else {
                throw NoikosError("Фрагмент встречается несколько раз. Добавьте соседний текст, чтобы выбрать одно место.")
            }
            let content = creation.content.replacingCharacters(in: match, with: replace)
            let edited = try ChatCreation(id: creation.id, title: call.arguments["title"] as? String ?? creation.title,
                                          kind: creation.kind, content: content)
            guard edited.title != creation.title || !edited.content.utf8.elementsEqual(creation.content.utf8) else {
                return (nil, "Результат уже соответствует этой правке.")
            }
            return (edited, "Результат «\(edited.title)» обновлён в чате.")
        }
    }

    private static func requirePrevious(_ previous: ChatCreation?) throws -> ChatCreation {
        guard let previous else { throw NoikosError("В этом чате ещё нет созданной карточки или документа.") }
        return previous
    }
}

@MainActor
final class ChatCreationLibrary: ObservableObject {
    @Published private(set) var cards: [ChatCreation] = []
    private let root: URL
    private static let fileLimit = ChatCreation.maximumContentBytes * 6 + 4_096

    init(root: URL) {
        self.root = root
        try? reload()
    }

    func reload() throws {
        guard try directoryExists() else { cards = []; return }
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        cards = files.compactMap { file in
            guard file.pathExtension == "json",
                  let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                  file.lastPathComponent == self.file(for: id).lastPathComponent else { return nil }
            return try? Self.read(file, id: id)
        }.sorted(by: Self.precedes)
    }

    func open(_ id: UUID) throws -> ChatCreation {
        guard try directoryExists() else { throw NoikosError("Карточка не найдена в библиотеке.") }
        return try Self.read(file(for: id), id: id)
    }

    func save(_ creation: ChatCreation) throws {
        guard creation.kind == .html else { throw NoikosError("В библиотеку можно сохранить HTML-карточку.") }
        if try !directoryExists() {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let file = file(for: creation.id)
        do {
            try Self.checkFile(file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            // The first save creates a new entry at this ID.
        }
        let data = try JSONEncoder().encode(creation)
        #if os(iOS)
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: file, options: .atomic)
        #endif
        cards = (cards.filter { $0.id != creation.id } + [creation]).sorted(by: Self.precedes)
    }

    func delete(_ id: UUID) throws {
        _ = try open(id)
        try FileManager.default.removeItem(at: file(for: id))
        cards.removeAll { $0.id == id }
    }

    private static func precedes(_ first: ChatCreation, _ second: ChatCreation) -> Bool {
        let titleOrder = first.title.localizedStandardCompare(second.title)
        return titleOrder == .orderedSame ? first.id.uuidString < second.id.uuidString : titleOrder == .orderedAscending
    }

    private func directoryExists() throws -> Bool {
        do {
            let info = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard info.isDirectory == true, info.isSymbolicLink == false else {
                throw NoikosError("Папка карточек недоступна.")
            }
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return false
        }
    }

    private func file(for id: UUID) -> URL {
        root.appending(path: id.uuidString + ".json", directoryHint: .notDirectory)
    }

    private static func checkFile(_ file: URL) throws {
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink == false, (info.fileSize ?? Int.max) <= fileLimit else {
            throw NoikosError("Файл карточки недоступен.")
        }
    }

    private static func read(_ file: URL, id: UUID) throws -> ChatCreation {
        try checkFile(file)
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: fileLimit + 1), data.count <= fileLimit else {
            throw NoikosError("Файл карточки повреждён.")
        }
        let creation = try JSONDecoder().decode(ChatCreation.self, from: data)
        guard creation.id == id, creation.kind == .html else { throw NoikosError("Файл карточки повреждён.") }
        return creation
    }
}
