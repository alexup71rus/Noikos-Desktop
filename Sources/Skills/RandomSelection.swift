import Foundation

/// Draw once on the device so the model and the saved card get the same outcome.
/// Reopening a chat never draws again. Later taps stay inside the card.
enum RandomSelection {
    static func prepare(_ payload: inout [String: Any]) throws -> String? {
        let mode = payload["mode"] as? String ?? (payload["min"] != nil || payload["max"] != nil ? "numbers" : "draw")
        // User-edited folders can still contain the original dice template.
        if mode == "dice" || (payload["mode"] == nil && payload["sides"] != nil) {
            let count = payload["count"] as? Int ?? 2
            let sides = payload["sides"] as? Int ?? 6
            guard (1...12).contains(count), (2...1000).contains(sides) else { throw NoikosError("Проверьте диапазон.") }
            let values = (0..<count).map { _ in Int.random(in: 1...sides) }
            payload["mode"] = "dice"
            payload["initialRoll"] = values
            return "Выпало " + values.map(String.init).joined(separator: ", ") + ". Сумма \(values.reduce(0, +))."
        }
        let count = payload["count"] as? Int ?? (mode == "teams" ? 2 : 1)
        guard (1...20).contains(count) else { throw NoikosError("Выберите количество от 1 до 20.") }
        if mode == "numbers" {
            let lower = payload["min"] as? Int ?? 1
            let upper = payload["max"] as? Int ?? 100
            let unique = payload["unique"] as? Bool ?? false
            guard lower >= -1_000_000, upper <= 1_000_000, lower <= upper else {
                throw NoikosError("Проверьте границы диапазона от −1 000 000 до 1 000 000.")
            }
            guard !unique || count <= upper - lower + 1 else {
                throw NoikosError("В диапазоне недостаточно разных чисел.")
            }
            // Sample without replacement in bounded time and space, even for wide ranges.
            var swaps: [Int: Int] = [:]
            let values = (0..<count).map { i in
                let end = unique ? upper - i : upper
                let pick = Int.random(in: lower...end)
                let value = swaps[pick] ?? pick
                if unique { swaps[pick] = swaps[end] ?? end }
                return value
            }
            payload["mode"] = mode
            payload["initialRoll"] = values
            let result = "Результат — " + values.map(String.init).joined(separator: ", ")
            return count > 1 ? result + ". Сумма \(values.reduce(0, +))." : result
        }
        guard let raw = payload["items"] as? String, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        var seen = Set<String>()
        let choices = raw.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        guard choices.count <= 20, count <= choices.count else {
            throw NoikosError("Укажите до 20 разных вариантов, не меньше выбранного количества.")
        }
        if mode == "teams" {
            guard count >= 2 else { throw NoikosError("Нужно хотя бы две команды.") }
            var teams = Array(repeating: [String](), count: count)
            for (index, item) in choices.shuffled().enumerated() { teams[index % count].append(item) }
            payload["initialGroups"] = teams
            return teams.enumerated().map { "Команда \($0.offset + 1) — " + $0.element.joined(separator: ", ") }
                .joined(separator: "\n")
        }
        let picked = Array(choices.shuffled().prefix(count))
        payload["initialDraw"] = picked
        return "Выбрано — " + picked.joined(separator: ", ")
    }
}
