import Combine
import Foundation

struct AssistantRole: Codable, Identifiable, Equatable {
    let id: String
    var name: String
    var instructions: String

    private struct Presets: Decodable {
        let defaultID: String
        let roles: [AssistantRole]
    }

    private static let presets: Presets = {
        let value = DefaultResources.load(Presets.self, "Roles")
        let ids = Set(value.roles.map(\.id))
        precondition(ids.count == value.roles.count && ids.contains(value.defaultID) &&
                     value.roles.allSatisfy { !$0.id.isEmpty && (1...40).contains($0.name.count) &&
                                             (1...12_000).contains($0.instructions.count) },
                     "Invalid presets in Roles.json")
        return value
    }()

    static let builtins = presets.roles
    static let standard = builtins.first { $0.id == presets.defaultID }!
    var original: Self? { Self.builtins.first { $0.id == id } }

    static func readMarkdown(_ url: URL) throws -> String {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize, size <= 64 * 1024 else {
            throw NoikosError("Выберите текстовый файл до 64 КБ.")
        }
        let text = try String(contentsOf: url, encoding: .utf8)
        guard !text.contains("\0") else { throw NoikosError("Нужен текст в кодировке UTF-8.") }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

@MainActor
final class AssistantRoles: ObservableObject {
    private let defaults: UserDefaults
    @Published private(set) var entries: [AssistantRole]
    @Published private(set) var defaultID: String
    // Only an explicit override belongs to a conversation. New chats inherit the preference.
    @Published private(set) var selection: String?
    var current: AssistantRole { role(selection ?? defaultID) }

    // Older installs offered this role even when no override had been saved.
    // Store it once as an ordinary editable role, without reviving it after deletion.
    private static func savedRoles(_ defaults: UserDefaults) -> [AssistantRole] {
        var saved: [AssistantRole] = []
        if let data = defaults.data(forKey: "roles.entries") {
            guard let entries = try? JSONDecoder().decode([AssistantRole].self, from: data) else { return [] }
            saved = entries
        }
        guard !defaults.bool(forKey: "roles.migratedAssistant") else { return saved }
        let previous = saved
        let oldDefault = "Говори о себе в мужском роде. Отвечай прямо и по делу. Начни с главного, затем добавь полезные детали."
        if let index = saved.firstIndex(where: { $0.id == AssistantRole.standard.id && $0.instructions == oldDefault }) {
            saved[index].instructions = AssistantRole.standard.instructions
        }
        let id = "assistant"
        let isUpgrade = defaults.string(forKey: "conversation.selected") != nil || defaults.string(forKey: "roles.default") == id
        let existing = saved.firstIndex { $0.id == id }
        // A stock display name and an edited prompt can coexist in older snapshots.
        if existing.map({ saved[$0].name == "Ассистентка" }) ?? isUpgrade {
            var name = "Помощница"
            var suffix = 2
            while saved.contains(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) {
                name = "Помощница \(suffix)"
                suffix += 1
            }
            if let existing { saved[existing].name = name }
            else {
                saved.append(.init(id: id, name: name, instructions: "Говори о себе в женском роде. Общайся тепло и естественно. Помогай разобраться в задаче и предлагай конкретные шаги."))
            }
        }
        if previous != saved {
            guard let encoded = try? JSONEncoder().encode(saved.filter { $0.original != $0 }) else { return previous }
            defaults.set(encoded, forKey: "roles.entries")
        }
        defaults.set(true, forKey: "roles.migratedAssistant")
        return saved
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        let saved = Self.savedRoles(defaults)
        // Earlier versions stored a snapshot of the whole list after any edit.
        var merged = [AssistantRole]()
        for var role in AssistantRole.builtins {
            if let edited = saved.first(where: { $0.id == role.id }) {
                merged.append(edited)
                continue
            }
            let name = role.name
            var suffix = 1
            while (saved + merged).contains(where: { $0.name.localizedCaseInsensitiveCompare(role.name) == .orderedSame }) {
                role.name = name + (suffix == 1 ? " · Noikos" : " · Noikos \(suffix)")
                suffix += 1
            }
            merged.append(role)
        }
        entries = merged + saved.filter { $0.original == nil }
        defaultID = defaults.string(forKey: "roles.default") ?? AssistantRole.standard.id
        if !entries.contains(where: { $0.id == defaultID }) { defaultID = AssistantRole.standard.id }
    }

    private func role(_ id: String) -> AssistantRole {
        entries.first { $0.id == id } ?? entries.first { $0.id == defaultID } ?? .standard
    }

    func select(_ id: String?) {
        selection = id.flatMap { key in entries.first { $0.id == key }?.id }
    }

    func setDefault(_ id: String) {
        defaultID = role(id).id
        defaults.set(defaultID, forKey: "roles.default")
    }

    func save(_ role: AssistantRole) throws {
        var item = role
        item.name = role.name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        item.instructions = role.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...40).contains(item.name.count) else { throw NoikosError("Укажите название до 40 знаков.") }
        guard (1...12_000).contains(item.instructions.count) else {
            throw NoikosError("Инструкции должны содержать от 1 до 12 000 знаков.")
        }
        guard !entries.contains(where: { $0.id != item.id && $0.name.localizedCaseInsensitiveCompare(item.name) == .orderedSame }) else {
            throw NoikosError("Роль с таким названием уже есть.")
        }
        var updated = entries
        if let index = updated.firstIndex(where: { $0.id == item.id }) { updated[index] = item }
        else { updated.append(item) }
        try persist(updated)
    }

    func remove(_ id: String) throws {
        guard entries.first(where: { $0.id == id })?.original == nil else { return }
        try persist(entries.filter { $0.id != id })
        if defaultID == id { setDefault(AssistantRole.standard.id) }
        if selection == id { select(nil) }
    }

    func synchronizedRoles() throws -> USBProfile {
        if let stored = defaults.data(forKey: "roles.entries"),
           (try? JSONDecoder().decode([AssistantRole].self, from: stored)) == nil {
            throw NoikosError("Не удалось открыть сохранённые роли на Mac.")
        }
        return .roles(entries, defaultID: defaultID, stock: Set(entries.filter { $0 == $0.original }.map(\.id)))
    }

    func applySynchronizedRoles(_ incoming: [AssistantRole], defaultID id: String) throws {
        let ids = Set(incoming.map(\.id))
        guard ids.contains(id), ids.count == incoming.count, entries.allSatisfy({ ids.contains($0.id) }) else {
            throw NoikosError("Не удалось объединить роли без потерь.")
        }
        if entries != incoming { try persist(incoming) }
        if defaultID != id { setDefault(id) }
    }

    private func persist(_ updated: [AssistantRole]) throws {
        // Unedited roles inherit updates to the bundled presets. Existing saved
        // snapshots and user edits still win when restoring an older installation.
        let overrides = updated.filter { $0 != $0.original }
        defaults.set(try JSONEncoder().encode(overrides), forKey: "roles.entries")
        entries = updated
    }
}
