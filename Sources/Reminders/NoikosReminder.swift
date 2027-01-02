import Foundation

enum ReminderDestination: String, Codable, CaseIterable, Sendable {
    case noikos, apple
}

enum ReminderRepeat: String, Codable, CaseIterable, Sendable {
    case none, daily, weekdays, weekly, monthly, yearly
}

struct NoikosReminder: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var title: String
    var notes = ""
    // Approved, editable notification line only. Audio and conversation context stay local.
    var comment: String?
    var due: Date?
    var cadence: ReminderRepeat = .none
    var paused = false
    var completed = false
    var deleted = false
    var modifiedAt: Date
    var snoozedUntil: Date?
    var skippedThrough: Date?
    var timeZoneID = TimeZone.current.identifier

    init(id: UUID = UUID(), title: String, due: Date? = nil, modifiedAt: Date = Date()) {
        self.id = id
        self.title = title
        self.due = due
        self.modifiedAt = modifiedAt
    }

    func nextFire(after date: Date) -> Date? {
        fire(relativeTo: date, direction: .forward)
    }

    func mostRecentFire(through date: Date) -> Date? {
        fire(relativeTo: date, direction: .backward)
    }

    static func firstWeekday(onOrAfter date: Date, timeZone: TimeZone) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        switch calendar.component(.weekday, from: date) {
        case 1: return calendar.date(byAdding: .day, value: 1, to: date) ?? date
        case 7: return calendar.date(byAdding: .day, value: 2, to: date) ?? date
        default: return date
        }
    }

    // These describe the recurrence pattern. The caller applies the start date,
    // skip cutoff, and snooze when registering notification triggers.
    var repeatingComponents: [DateComponents] {
        guard let due else { return [] }
        let calendar = calendar
        let anchor = calendar.dateComponents([.weekday, .day, .month, .hour, .minute, .second], from: due)
        var components = DateComponents(
            calendar: calendar, timeZone: calendar.timeZone,
            hour: anchor.hour, minute: anchor.minute, second: anchor.second
        )
        switch cadence {
        case .none:
            return []
        case .daily:
            break
        case .weekdays:
            return (2...6).map { weekday in
                var weekdayComponents = components
                weekdayComponents.weekday = weekday
                return weekdayComponents
            }
        case .weekly:
            components.weekday = anchor.weekday
        case .monthly:
            components.day = anchor.day
        case .yearly:
            components.month = anchor.month
            components.day = anchor.day
        }
        return [components]
    }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZoneID) ?? .gmt
        return calendar
    }

    private func fire(relativeTo date: Date, direction: Calendar.SearchDirection) -> Date? {
        guard !paused, !completed, !deleted, let due else { return nil }

        let forward = direction == .forward
        func includes(_ occurrence: Date) -> Bool {
            if let skippedThrough, occurrence <= skippedThrough { return false }
            return forward ? occurrence > date : occurrence <= date
        }

        guard let periodComponent else {
            let occurrence = snoozedUntil ?? due
            return includes(occurrence) ? occurrence : nil
        }

        // Start the forward search at the cutoff even when it is far in the future.
        let boundary = forward ? max(date, skippedThrough ?? date) : date
        let scheduled = recurringFire(due: due, periodComponent: periodComponent,
                                      relativeTo: boundary, direction: direction).flatMap {
            includes($0) ? $0 : nil
        }
        guard let snoozedUntil, includes(snoozedUntil) else { return scheduled }
        guard let scheduled else { return snoozedUntil }
        return forward ? min(scheduled, snoozedUntil) : max(scheduled, snoozedUntil)
    }

    private var periodComponent: Calendar.Component? {
        switch cadence {
        case .none: return nil
        case .daily, .weekdays: return .day
        case .weekly: return .weekOfYear
        case .monthly: return .month
        case .yearly: return .year
        }
    }

    private func recurringFire(due: Date, periodComponent: Calendar.Component,
                               relativeTo boundary: Date, direction: Calendar.SearchDirection) -> Date? {
        let calendar = calendar
        let first = cadence == .weekdays ? Self.firstWeekday(onOrAfter: due, timeZone: calendar.timeZone) : due
        let forward = direction == .forward
        if boundary < first { return forward ? first : nil }

        let anchor = calendar.dateComponents([.weekday, .day, .month, .hour, .minute, .second], from: due)
        guard var period = calendar.dateInterval(of: periodComponent, for: boundary) else { return nil }
        while period.end > first {
            let occurrence = first >= period.start ? first : occurrence(in: period, anchor: anchor, calendar: calendar)
            if let occurrence, forward ? occurrence > boundary : occurrence <= boundary {
                return occurrence
            }
            let adjacentDate = forward ? period.end : period.start.addingTimeInterval(-1)
            guard let adjacentPeriod = calendar.dateInterval(of: periodComponent, for: adjacentDate),
                  forward ? adjacentPeriod.start > period.start : adjacentPeriod.start < period.start else { return nil }
            period = adjacentPeriod
        }
        return nil
    }

    private func occurrence(in period: DateInterval, anchor: DateComponents, calendar: Calendar) -> Date? {
        let day: Date
        switch cadence {
        case .none:
            return nil
        case .daily:
            day = period.start
        case .weekdays:
            guard (2...6).contains(calendar.component(.weekday, from: period.start)) else { return nil }
            day = period.start
        case .weekly:
            let matching = DateComponents(weekday: anchor.weekday)
            guard let candidate = calendar.nextDate(after: period.start.addingTimeInterval(-1),
                                                    matching: matching, matchingPolicy: .strict),
                  candidate < period.end else { return nil }
            day = candidate
        case .monthly, .yearly:
            var civilDay = calendar.dateComponents([.era, .year, .month], from: period.start)
            if cadence == .yearly { civilDay.month = anchor.month }
            civilDay.day = anchor.day
            // Calendar.date(from:) can roll an invalid day into another date.
            guard let candidate = calendar.date(from: civilDay),
                  calendar.component(.month, from: candidate) == civilDay.month,
                  calendar.component(.day, from: candidate) == civilDay.day else { return nil }
            day = candidate
        }

        let dayStart = calendar.startOfDay(for: day)
        var civilTime = calendar.dateComponents([.era, .year, .month, .day], from: day)
        civilTime.hour = anchor.hour
        civilTime.minute = anchor.minute
        civilTime.second = anchor.second
        // Choose the first instance of a repeated time. Calendar.date(from:)
        // advances a nonexistent time by the size of the clock change.
        let exact = calendar.nextDate(after: dayStart.addingTimeInterval(-1), matching: civilTime,
                                      matchingPolicy: .strict, repeatedTimePolicy: .first)
        guard let result = exact ?? calendar.date(from: civilTime),
              calendar.isDate(result, inSameDayAs: day),
              result < period.end else { return nil }
        return result
    }
}
