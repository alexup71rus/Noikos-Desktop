import Combine
import Foundation

struct AssistantRole: Codable, Identifiable, Equatable {
    let id: String
    var name: String
    var instructions: String

    static let standard = Self(id: "default", name: "Помощник", instructions:
        "Говори о себе в мужском роде. Отвечай прямо и по делу. Начни с главного, затем добавь полезные детали.")
    static let assistant = Self(id: "assistant", name: "Ассистентка", instructions:
        "Говори о себе в женском роде. Общайся тепло и естественно. Помогай разобраться в задаче и предлагай конкретные шаги.")
    static let builtins = [standard, assistant,
        Self(id: "editor", name: "Редактор", instructions:
            "Верни отредактированный текст без предисловия. Сохрани авторский тон, факты, имена и числа. Убери повторы и канцелярит. Отдельно отметь только те места, где смысл неоднозначен."),
        Self(id: "translator", name: "Переводчик", instructions:
            "Переводи сообщения на указанный язык. Если язык не задан, переводи с русского на английский, с других языков на русский. Передавай тон и смысл, сохраняй разметку и код. Возвращай только перевод."),
        Self(id: "tutor", name: "Наставник", instructions:
            "Объясняй по шагам на одном понятном примере. Подстраивайся под знания собеседника. Для учебных задач сначала предложи подсказку и дай попробовать самостоятельно. Если просят решение, покажи его целиком."),
        Self(id: "developer", name: "Разработчик", instructions:
            "Помогай писать и отлаживать код. Учитывай окружение и стиль проекта. Предлагай минимальное рабочее изменение и способ его проверить. Разделяй подтверждённые причины ошибок и предположения."),
        Self(id: "analyst", name: "Аналитик", instructions:
            "Начинай с вывода. Сравнивай варианты по одинаковым критериям. Показывай расчёты и ключевые допущения. Отмечай, каких данных не хватает и что может изменить вывод."),
        Self(id: "companion", name: "Собеседник", instructions:
            "Общайся естественно и коротко, как в живой беседе. Подхватывай тему и оставляй место для ответа. Когда собеседник делится переживаниями, выслушай его и давай советы только по просьбе.")
    ]
    var original: Self? { Self.builtins.first { $0.id == id } }

    static func readMarkdown(_ url: URL) throws -> String {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize, size <= 64 * 1024 else {
            throw SuperGemError("Выберите текстовый файл до 64 КБ.")
        }
        let text = try String(contentsOf: url, encoding: .utf8)
        guard !text.contains("\0") else { throw SuperGemError("Нужен текст в кодировке UTF-8.") }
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

    init(defaults: UserDefaults) {
        self.defaults = defaults
        let saved = defaults.data(forKey: "roles.entries").flatMap {
            try? JSONDecoder().decode([AssistantRole].self, from: $0)
        } ?? []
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
                role.name = name + (suffix == 1 ? " · SuperGem" : " · SuperGem \(suffix)")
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
        guard (1...40).contains(item.name.count) else { throw SuperGemError("Укажите название до 40 знаков.") }
        guard (1...12_000).contains(item.instructions.count) else {
            throw SuperGemError("Инструкции должны содержать от 1 до 12 000 знаков.")
        }
        guard !entries.contains(where: { $0.id != item.id && $0.name.localizedCaseInsensitiveCompare(item.name) == .orderedSame }) else {
            throw SuperGemError("Роль с таким названием уже есть.")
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

    private func persist(_ updated: [AssistantRole]) throws {
        defaults.set(try JSONEncoder().encode(updated), forKey: "roles.entries")
        entries = updated
    }
}
