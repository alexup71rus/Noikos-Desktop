import CryptoKit
import Foundation

// Only fingerprints of the last successful round are retained, scoped to this phone.
// This distinguishes an edit on one device from conflicting edits made on both.
struct ProfileBaseline: Codable {
    var values: [String: Data] = [:]
    var defaultID: String?

    init() {}

    init(_ profile: USBProfile) {
        switch profile {
        case .roles(let roles, let id, _):
            defaultID = id
            for role in roles { values[role.id] = Self.digest(role) }
        case .memory(let facts):
            for fact in facts { values[fact.id.uuidString] = Self.digest(fact.text) }
        case .reminders:
            break
        }
    }

    private static func digest(_ role: AssistantRole) -> Data {
        digest(role.name + "\0" + role.instructions)
    }

    private static func digest(_ text: String) -> Data { Data(SHA256.hash(data: Data(text.utf8))) }

    struct Merge {
        let data: USBProfile
        let conflicts: Int

        func summary(changed: Bool) -> String {
            switch data {
            case .roles(let entries, _, _):
                let result = changed ? "Ролей после обмена" : "Роли совпадают"
                return "\(result) · \(entries.count)" + (conflicts == 0 ? "" : ". Сохранены обе версии (\(conflicts)).")
            case .memory(let facts):
                let result = changed ? "Фактов после обмена" : "Память совпадает"
                return "\(result) · \(facts.count)" + (conflicts == 0 ? "" : ". Сохранены обе версии (\(conflicts)).")
            case .reminders(let reminders):
                let result = changed ? "Напоминаний после обмена" : "Напоминания совпадают"
                return "\(result) · \(reminders.filter { !$0.deleted }.count)"
            }
        }
    }

    @MainActor
    func merge(mac: USBProfile, phone: USBProfile) throws -> Merge {
        switch (mac, phone) {
        case let (.memory(local), .memory(remote)):
            return try mergeFacts(local, remote)
        case let (.roles(local, a, originals), .roles(remote, b, presets)):
            let preferred = a == defaultID || (defaultID == nil && a == AssistantRole.standard.id) ? b : a
            return try mergeRoles(local, remote, preferred: preferred, originals: originals, presets: presets)
        case let (.reminders(local), .reminders(remote)):
            return Merge(data: .reminders(try ReminderStore.merge(local, remote)), conflicts: 0)
        default:
            throw NoikosError("iPhone прислал данные другого раздела. Повторите обмен.")
        }
    }

    @MainActor
    private func mergeFacts(_ mac: [PersonalFact], _ phone: [PersonalFact]) throws -> Merge {
        for list in [mac, phone] {
            guard list.count <= ToolHub.factLimit, Set(list.map(\.id)).count == list.count,
                  list.allSatisfy({ (1...400).contains($0.text.count) && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                throw NoikosError("Проверьте сохранённые факты на обоих устройствах.")
            }
        }
        var result = mac
        var additions: [PersonalFact] = []
        var conflicts = 0
        for var incoming in phone {
            if let index = result.firstIndex(where: { $0.id == incoming.id }) {
                let current = result[index]
                guard current.text != incoming.text else { continue }
                if let before = values[current.id.uuidString] {
                    if before == Self.digest(current.text) {
                        result[index] = incoming
                        continue
                    }
                    if before == Self.digest(incoming.text) { continue }
                }
                // Independent changes to the same fact. Keep both versions.
                incoming.id = UUID()
                conflicts += 1
            }
            additions.append(incoming)
        }
        // Resolve all edits first. A new fact can match the old text of a later
        // edited entry, and dropping it early would lose it during this round.
        var unique: [PersonalFact] = []
        for fact in additions {
            let exists: (PersonalFact) -> Bool = { $0.text.localizedCaseInsensitiveCompare(fact.text) == .orderedSame }
            if !result.contains(where: exists) && !unique.contains(where: exists) { unique.append(fact) }
        }
        let merged = unique + result
        guard merged.count <= ToolHub.factLimit else {
            throw NoikosError("Вместе больше \(ToolHub.factLimit) фактов. Память на обоих устройствах сохранена без изменений.")
        }
        return Merge(data: .memory(merged), conflicts: conflicts)
    }

    private func mergeRoles(_ mac: [AssistantRole], _ phone: [AssistantRole], preferred: String,
                            originals: Set<String>, presets: Set<String>) throws -> Merge {
        for list in [mac, phone] {
            guard Set(list.map(\.id)).count == list.count, list.allSatisfy({ role in
                !role.id.isEmpty && (1...40).contains(role.name.count) &&
                    (1...12_000).contains(role.instructions.count) && !role.name.contains("\0") &&
                    !role.instructions.contains("\0")
            }) else { throw NoikosError("Проверьте названия и промпты ролей.") }
        }
        var result = mac
        var copies: [AssistantRole] = []
        for incoming in phone {
            guard let index = result.firstIndex(where: { $0.id == incoming.id }) else {
                result.append(incoming)
                continue
            }
            let current = result[index]
            guard current != incoming else { continue }
            if let before = values[current.id] {
                if before == Self.digest(current) { result[index] = incoming; continue }
                if before == Self.digest(incoming) { continue }
            } else {
                // Initial pairing: prefer a custom prompt to the other device's preset.
                if presets.contains(incoming.id) { continue }
                if originals.contains(current.id) { result[index] = incoming; continue }
            }
            copies.append(.init(id: UUID().uuidString, name: incoming.name, instructions: incoming.instructions))
        }
        guard result.contains(where: { $0.id == preferred }) else { throw NoikosError("Основная роль недоступна.") }
        var names = Set<String>()
        func unique(_ role: AssistantRole, copy: Bool) -> AssistantRole {
            var name = role.name
            var number = 1
            while (copy && number == 1) || !names.insert(name.folding(options: .caseInsensitive, locale: .current)).inserted {
                let suffix = number == 1 ? " · iPhone" : " · iPhone \(number)"
                name = String(role.name.prefix(40 - suffix.count)) + suffix
                number += 1
            }
            return .init(id: role.id, name: name, instructions: role.instructions)
        }
        result = result.map { unique($0, copy: false) }
        for copy in copies {
            result.append(unique(copy, copy: true))
        }
        return Merge(data: .roles(result, defaultID: preferred, stock: []), conflicts: copies.count)
    }
}
