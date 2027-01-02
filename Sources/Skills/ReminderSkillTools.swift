import EventKit
import Foundation

/// A snapshot of the actual write, not a reconstruction from model prose.
struct ReminderReceipt: Codable, Equatable, Sendable {
    let title: String
    let when: String
    let target: ReminderDestination
    let id: String
    enum Operation: String, Codable, Sendable { case created, edited, undone }
    // Older chats only recorded the display values and the actual identifier.
    var operation: Operation?
    var modifiedAt: Date?

    var destination: String { target == .apple ? "Apple · Напоминания" : "Noikos" }
    var undoConfirmation: String? { operation == .undone ? "Отменено только напоминание «\(title)»." : nil }

    init(_ item: NoikosReminder, target: ReminderDestination, id: String, now: Date = Date()) {
        self.title = item.title
        self.id = id
        self.target = target
        var parts = [String]()
        if item.completed { parts.append("Выполнено") }
        else if item.paused { parts.append("На паузе") }
        if let date = item.nextFire(after: now) ?? item.snoozedUntil ?? item.due {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "ru_RU")
            formatter.doesRelativeDateFormatting = false
            formatter.dateFormat = "d MMM yyyy, HH:mm"
            parts.append(formatter.string(from: date))
        } else { parts.append("Без срока") }
        switch item.cadence {
        case .none: break
        case .weekdays: parts.append("по будням")
        case .daily: parts.append("ежедневно")
        case .weekly: parts.append("еженедельно")
        case .monthly: parts.append("ежемесячно")
        case .yearly: parts.append("ежегодно")
        }
        self.when = parts.joined(separator: " · ")
    }
}

@MainActor
final class ReminderSkillTools {
    nonisolated static let listDefinition = NativeSkillDefinition.reminderList
    nonisolated static let addDefinition = NativeSkillDefinition.reminderAdd
    nonisolated static let editDefinition = NativeSkillDefinition.reminderEdit

    nonisolated static let undoWindow = 5
    nonisolated static let undoName = "reminder_undo"
    nonisolated static var undoSpec: ToolSpec {
        ToolSpec(name: undoName,
                 summary: "Отменить последнее напоминание, созданное в этом разговоре за \(undoWindow) реплик. Вызывай только если пользователь просит удалить именно его. Если просит удалить несколько или все, объясни ограничение без вызова.",
                 schema: ["type": "object", "properties": [String: Any](), "required": [String](),
                          "additionalProperties": false], isTemporary: true)
    }

    private let defaults: UserDefaults
    private lazy var apple = EKEventStore()
    let store: ReminderStore

    init(defaults: UserDefaults) {
        self.defaults = defaults
        #if os(iOS)
        store = defaults === UserDefaults.standard ? .application : ReminderStore(defaults: defaults)
        #else
        store = ReminderStore(defaults: defaults)
        #endif
    }

    private var appleIDs: [String] { defaults.stringArray(forKey: "tools.reminders.ids") ?? [] }

    private func destination(_ args: [String: Any]) -> ReminderDestination {
        if let id = args["id"] as? String {
            return appleIDs.contains(id) ? .apple : .noikos
        }
        return (args["target"] as? String).flatMap(ReminderDestination.init) ?? store.defaultDestination
    }

    nonisolated static func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        return formatter.string(from: date)
    }

    private nonisolated static func parseTimestamp(_ value: String, zone: TimeZone) -> Date? {
        // Model APIs commonly omit seconds, the UTC offset, or both. Interpret
        // an unqualified timestamp on this device. A supplied offset wins.
        var text = value
        if text.count > 10, text.dropFirst(10).first == " " {
            text = String(text.prefix(10)) + "T" + text.dropFirst(11)
        }
        let minute = 16
        if text.count >= minute, text.dropFirst(minute).first != ":" {
            text.insert(contentsOf: ":00", at: text.index(text.startIndex, offsetBy: minute))
        }
        if text.count == 19 {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.timeZone = zone
            formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
            formatter.isLenient = false
            guard let date = formatter.date(from: text), formatter.string(from: date) == text else { return nil }
            return date
        }
        let parser = ISO8601DateFormatter()
        if let date = parser.date(from: text) { return date }
        parser.formatOptions.insert(.withFractionalSeconds)
        return parser.date(from: text)
    }

    /// The model supplies the intent. The device clock resolves intervals and
    /// the first occurrence of a daily/weekday pattern in the user's zone.
    nonisolated static func dueDate(_ args: [String: Any], cadence: ReminderRepeat,
                                    now: Date = Date(), timeZone: TimeZone = .current) throws -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let date: Date
        if let interval = args["after_minutes"] as? Int {
            guard (1...525600).contains(interval), args["due_at"] == nil || args["due_at"] as? String == "" else {
                throw NoikosError("Укажите либо срок, либо интервал в минутах.")
            }
            date = now.addingTimeInterval(Double(interval * 60))
        } else if let input = (args["due_at"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !input.isEmpty {
            let clock = input.split(separator: ":", omittingEmptySubsequences: false)
            if (clock.count == 2 || clock.count == 3), (1...2).contains(clock[0].count), clock[1].count == 2,
               let hour = Int(clock[0]), let minute = Int(clock[1]), (0...23).contains(hour), (0...59).contains(minute),
               let second = clock.count == 3 ? Int(clock[2]) : 0, (0...59).contains(second),
               let next = calendar.nextDate(after: now, matching: DateComponents(hour: hour, minute: minute, second: second),
                                            matchingPolicy: .nextTimePreservingSmallerComponents) {
                date = next
            } else {
                guard let parsed = parseTimestamp(input, zone: timeZone) else {
                    throw NoikosError("Укажите время ЧЧ:ММ или дату со временем.")
                }
                date = parsed
            }
        } else { return nil }
        let first = cadence == .weekdays ? NoikosReminder.firstWeekday(onOrAfter: date, timeZone: timeZone) : date
        if first <= now {
            guard cadence != .none else { throw NoikosError("Этот срок уже прошёл. Укажите будущую дату.") }
            var recurring = NoikosReminder(title: "", due: first)
            recurring.timeZoneID = timeZone.identifier
            recurring.cadence = cadence
            return recurring.nextFire(after: now)
        }
        return first
    }

    private func draft(_ args: [String: Any], replacing previous: NoikosReminder?) throws -> NoikosReminder {
        var item = previous ?? NoikosReminder(title: "")
        if args["title"] != nil || previous == nil {
            item.title = try NativeSkillTools.requiredText(args["title"], field: "название")
        }
        if let notes = args["notes"] as? String { item.notes = notes }
        if let repeatRule = args["repeat"] as? String {
            guard let cadence = ReminderRepeat(rawValue: repeatRule) else { throw NoikosError("Неизвестный повтор.") }
            item.cadence = cadence
        }
        if args["due_at"] != nil || args["after_minutes"] != nil {
            item.due = try Self.dueDate(args, cadence: item.cadence)
            item.timeZoneID = TimeZone.current.identifier
            item.skippedThrough = nil
            item.snoozedUntil = nil
            if item.due == nil, args["repeat"] == nil { item.cadence = .none }
            if item.due != nil { item.completed = false; item.paused = false }
        }
        guard item.cadence == .none || item.due != nil else { throw NoikosError("Для повтора укажите время.") }
        if let value = args["completed"] as? Bool { item.completed = value }
        if let value = args["paused"] as? Bool { item.paused = value }
        return item
    }

    /// Freeze both the destination and an interval before requesting approval.
    func proposal(_ call: ToolCall) throws -> (call: ToolCall, detail: String)? {
        let isNew = call.name == "reminder_add"
        guard isNew || call.name == "reminder_edit" else { return nil }
        let target = destination(call.arguments)
        var args = call.arguments
        if isNew && args["target"] == nil { args["target"] = target.rawValue }
        let previous: NoikosReminder?
        if isNew {
            previous = nil
        } else if target == .apple {
            guard args["paused"] == nil else { throw NoikosError("Пауза доступна только для напоминаний Noikos.") }
            // An edit can only target a record already known to this app.
            // Prepare the same human-readable preview for both destinations.
            guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else {
                throw NoikosError("Разрешите Noikos доступ к «Напоминаниям» в настройках системы.")
            }
            previous = appleItem(try existingApple(args))
        } else {
            previous = try localItem(args)
        }
        let item = try draft(args, replacing: previous)
        if let due = item.due, args["due_at"] != nil || args["after_minutes"] != nil {
            args["due_at"] = Self.iso(due)
            args["after_minutes"] = nil
        }
        let receipt = ReminderReceipt(item, target: target, id: "")
        var lines = [receipt.title, receipt.when, receipt.destination]
        if !item.notes.isEmpty { lines.append(item.notes) }
        if target == .noikos, let comment = args["comment"] as? String, !comment.isEmpty {
            lines.append("«\(comment)»")
        }
        return (ToolCall(id: call.id, name: call.name, arguments: args), lines.joined(separator: "\n"))
    }

    private func localItem(_ args: [String: Any]) throws -> NoikosReminder {
        guard let raw = args["id"] as? String, let id = UUID(uuidString: raw) else { throw NoikosError("Напоминание не найдено.") }
        return try store.find(id)
    }

    private func result(_ item: NoikosReminder, id: String, target: ReminderDestination) -> [String: Any] {
        var value: [String: Any] = ["id": id, "title": item.title, "completed": item.completed, "target": target.rawValue]
        if !item.notes.isEmpty { value["notes"] = item.notes }
        if let due = item.nextFire(after: Date()) ?? item.snoozedUntil ?? item.due { value["due_at"] = Self.iso(due) }
        if item.paused { value["paused"] = true }
        if item.cadence != .none { value["repeat"] = item.cadence.rawValue }
        return value
    }

    func list(args: [String: Any] = [:]) async throws -> SkillToolOutput {
        let target = destination(args)
        var rows: [(String, NoikosReminder)]
        if target == .apple {
            try await ensureAppleAccess()
            try Task.checkCancellation()
            rows = appleIDs.compactMap { id in
                guard let event = apple.calendarItem(withIdentifier: id) as? EKReminder else { return nil }
                return (id, appleItem(event))
            }
        } else {
            rows = try store.synchronizedRecords().filter { !$0.deleted }.map { ($0.id.uuidString, $0) }
        }
        let query = (args["query"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let offset = max(0, args["offset"] as? Int ?? 0)
        let now = Date()
        let visible = rows.filter { query.isEmpty || $0.1.title.localizedCaseInsensitiveContains(query) || $0.1.notes.localizedCaseInsensitiveContains(query) }
            .sorted { a, b in
                if a.1.completed != b.1.completed { return !a.1.completed }
                let x = a.1.nextFire(after: now) ?? a.1.due ?? .distantFuture
                let y = b.1.nextFire(after: now) ?? b.1.due ?? .distantFuture
                return x == y ? a.0 < b.0 : x < y
            }
        var entries = [[String: Any]]()
        for (id, item) in visible.dropFirst(offset).prefix(10) {
            var entry = result(item, id: id, target: target)
            if let notes = entry["notes"] as? String { entry["notes"] = String(notes.prefix(120)) }
            entries.append(entry)
        }
        var data: [String: Any] = ["items": entries, "total": visible.count]
        if offset + entries.count < visible.count { data["next_offset"] = offset + entries.count }
        return SkillToolOutput(text: try toolJSON(data))
    }

    func save(isNew: Bool, args: [String: Any], chatID: UUID? = nil) async throws -> SkillToolOutput {
        let target = destination(args)
        let item: NoikosReminder
        let id: String
        if target == .apple {
            (item, id) = try await saveApple(isNew: isNew, args: args)
        } else {
            let previous = try isNew ? nil : localItem(args)
            let draft = try draft(args, replacing: previous)
            try Task.checkCancellation()
            try store.save(draft, chatID: isNew ? chatID : nil, prepared: args["comment"] as? String)
            item = try store.find(draft.id)
            id = item.id.uuidString
        }
        var receipt = ReminderReceipt(item, target: target, id: id)
        receipt.operation = isNew ? .created : .edited
        receipt.modifiedAt = target == .noikos ? item.modifiedAt : apple.calendarItem(withIdentifier: id)?.lastModifiedDate
        var data = result(item, id: id, target: target)
        data["next_step"] = "Кратко подтверди место сохранения и срок: \(receipt.destination), \(receipt.when)."
        if target == .noikos && store.notificationsDenied { data["notifications"] = "Отключены в системе" }
        return SkillToolOutput(text: try toolJSON(data), detail: receipt.when, reminder: receipt)
    }

    // Inspect completed pairs only. A later write (including a cancellation)
    // is a boundary, even if its record no longer exists. Never pop a stack.
    func recentCreation(in items: [ChatItem], since start: Int, answering: Bool, chatID: UUID?) -> ReminderReceipt? {
        var end = items.count
        if answering {
            guard end >= 2, items[end - 1].reminderReceipts?.isEmpty != false else { return nil }
            end -= 2
        }
        var remaining = Self.undoWindow
        while end >= start + 2, remaining > 0 {
            let question = items[end - 2], reply = items[end - 1]
            end -= 2
            guard question.user, !reply.user, question.unavailable != true, reply.unavailable != true,
                  !reply.hasUnconfirmedWrite else { return nil }
            #if os(macOS)
            guard question.removed != true, reply.removed != true else { return nil }
            if question.isLegacyScreenEvent || reply.isLegacyScreenEvent { continue }
            #endif
            if question.reminderSignal != nil { continue }
            remaining -= 1
            guard var receipt = reply.reminderReceipts?.last else { continue }
            if receipt.operation == nil {
                // In pre-undo chats require evidence of the completed native add.
                let writes = reply.completedWriteIDs
                let last = reply.toolTurns.lazy.flatMap(\.calls).last {
                    writes.contains($0.id) && ($0.name == "reminder_add" || $0.name == "reminder_edit")
                }
                guard last?.name == "reminder_add" else { return nil }
                receipt.operation = .created
            }
            guard receipt.operation == .created else { return nil }
            switch receipt.target {
            case .noikos:
                guard (try? undoItem(receipt, chatID: chatID)) != nil else { return nil }
            case .apple:
                guard appleIDs.contains(receipt.id) else { return nil }
            }
            return receipt
        }
        return nil
    }

    private func undoItem(_ receipt: ReminderReceipt, chatID: UUID?) throws -> UUID {
        guard let id = UUID(uuidString: receipt.id), store.chatID(for: id) == chatID else {
            throw NoikosError("В этом чате нет недавнего напоминания для отмены.")
        }
        let item = try store.find(id)
        try checkVersion(receipt, item: item, modifiedAt: item.modifiedAt)
        return id
    }

    private func checkVersion(_ receipt: ReminderReceipt, item: NoikosReminder, modifiedAt: Date?) throws {
        let sameVersion = receipt.modifiedAt.map { $0 == modifiedAt }
            ?? (ReminderReceipt(item, target: receipt.target, id: receipt.id).when == receipt.when)
        guard item.title == receipt.title, sameVersion else {
            throw NoikosError("Напоминание уже изменилось. Откройте его в списке напоминаний.")
        }
    }

    /// The caller supplies the original, in-app receipt. Model arguments never select a record.
    func undo(_ receipt: ReminderReceipt, chatID: UUID?) throws -> SkillToolOutput {
        try Task.checkCancellation()
        guard receipt.operation == .created else { throw NoikosError("Отменить можно только создание напоминания.") }
        let result = try toolJSON([
            "undone": true, "count": 1, "title": receipt.title, "target": receipt.target.rawValue,
            "next_step": "Отменено одно последнее напоминание. Остальные не изменились."
        ])
        switch receipt.target {
        case .noikos:
            try store.remove(undoItem(receipt, chatID: chatID))
        case .apple:
            guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else {
                throw NoikosError("Разрешите Noikos доступ к «Напоминаниям» в настройках системы.")
            }
            let event = try existingApple(["id": receipt.id])
            try checkVersion(receipt, item: appleItem(event), modifiedAt: event.lastModifiedDate)
            try apple.remove(event, commit: true)
            defaults.set(appleIDs.filter { $0 != receipt.id }, forKey: "tools.reminders.ids")
        }
        var cancelled = receipt
        cancelled.operation = .undone
        return SkillToolOutput(text: result, detail: "Отменено", reminder: cancelled)
    }

    private func ensureAppleAccess() async throws {
        let status = EKEventStore.authorizationStatus(for: .reminder)
        if status == .fullAccess { return }
        if status == .notDetermined, (try await apple.requestFullAccessToReminders()) { return }
        throw NoikosError("Разрешите Noikos доступ к «Напоминаниям» в настройках системы.")
    }

    private func appleItem(_ event: EKReminder) -> NoikosReminder {
        let due = event.dueDateComponents.flatMap { $0.date ?? Calendar.current.date(from: $0) }
        var item = NoikosReminder(title: event.title ?? "", due: due)
        item.notes = event.notes ?? ""
        item.completed = event.isCompleted
        if let rule = event.recurrenceRules?.first {
            switch rule.frequency {
            case .daily: item.cadence = .daily
            case .weekly: item.cadence = rule.daysOfTheWeek?.count == 5 ? .weekdays : .weekly
            case .monthly: item.cadence = .monthly
            case .yearly: item.cadence = .yearly
            @unknown default: break
            }
        }
        return item
    }

    private func existingApple(_ args: [String: Any]) throws -> EKReminder {
        guard let id = args["id"] as? String, appleIDs.contains(id),
              let event = apple.calendarItem(withIdentifier: id) as? EKReminder else {
            throw NoikosError("Напоминание Noikos в Apple не найдено.")
        }
        return event
    }

    private func saveApple(isNew: Bool, args: [String: Any]) async throws -> (NoikosReminder, String) {
        guard args["paused"] == nil else { throw NoikosError("Пауза доступна только для напоминаний Noikos.") }
        try await ensureAppleAccess()
        try Task.checkCancellation()
        let event: EKReminder
        if isNew {
            guard let calendar = apple.defaultCalendarForNewReminders() else {
                throw NoikosError("В приложении «Напоминания» нет доступного списка.")
            }
            event = EKReminder(eventStore: apple)
            event.calendar = calendar
        } else {
            event = try existingApple(args)
        }
        let item = try draft(args, replacing: isNew ? nil : appleItem(event))
        if isNew || args["title"] != nil { event.title = item.title }
        if args["notes"] != nil { event.notes = item.notes.isEmpty ? nil : item.notes }
        if args["due_at"] != nil || args["after_minutes"] != nil {
            event.dueDateComponents = item.due.map {
                Calendar.current.dateComponents([.calendar, .timeZone, .year, .month, .day, .hour, .minute, .second], from: $0)
            }
            event.alarms = item.due.map { [EKAlarm(absoluteDate: $0)] }
        }
        if isNew || args["repeat"] != nil || item.due == nil {
            let rule: EKRecurrenceRule?
            switch item.cadence {
            case .none: rule = nil
            case .weekdays:
                let days: [EKWeekday] = [.monday, .tuesday, .wednesday, .thursday, .friday]
                rule = EKRecurrenceRule(recurrenceWith: .weekly, interval: 1,
                    daysOfTheWeek: days.map { EKRecurrenceDayOfWeek($0) },
                    daysOfTheMonth: nil, monthsOfTheYear: nil, weeksOfTheYear: nil,
                    daysOfTheYear: nil, setPositions: nil, end: nil)
            case .daily: rule = EKRecurrenceRule(recurrenceWith: .daily, interval: 1, end: nil)
            case .weekly: rule = EKRecurrenceRule(recurrenceWith: .weekly, interval: 1, end: nil)
            case .monthly: rule = EKRecurrenceRule(recurrenceWith: .monthly, interval: 1, end: nil)
            case .yearly: rule = EKRecurrenceRule(recurrenceWith: .yearly, interval: 1, end: nil)
            }
            event.recurrenceRules = rule.map { [$0] }
        }
        if args["completed"] != nil || args["due_at"] != nil || args["after_minutes"] != nil {
            event.isCompleted = item.completed
        }
        try apple.save(event, commit: true)
        if isNew { defaults.set(appleIDs + [event.calendarItemIdentifier], forKey: "tools.reminders.ids") }
        return (appleItem(event), event.calendarItemIdentifier)
    }
}
