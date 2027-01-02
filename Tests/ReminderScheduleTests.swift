import Foundation
import XCTest
@testable import NoikosDesktop

final class ReminderScheduleTests: XCTestCase {
    func testOneTimeReminderAndSnoozeHaveStrictFutureAndInclusiveHistory() {
        let due = date("2026-03-06T09:00:00Z")
        let snooze = date("2026-03-06T09:15:00Z")
        var reminder = makeReminder(due: due)

        XCTAssertEqual(reminder.nextFire(after: due.addingTimeInterval(-1)), due)
        XCTAssertNil(reminder.nextFire(after: due))
        XCTAssertNil(reminder.mostRecentFire(through: due.addingTimeInterval(-1)))
        XCTAssertEqual(reminder.mostRecentFire(through: due), due)

        reminder.snoozedUntil = snooze
        reminder.skippedThrough = due
        XCTAssertEqual(reminder.nextFire(after: due), snooze)
        XCTAssertNil(reminder.mostRecentFire(through: due))
        XCTAssertNil(reminder.nextFire(after: snooze))
        XCTAssertEqual(reminder.mostRecentFire(through: snooze), snooze)
    }

    func testDisabledAndUndatedRemindersHaveNoFireTime() {
        let due = date("2026-03-06T09:00:00Z")
        let before = due.addingTimeInterval(-1)
        let after = due.addingTimeInterval(60)
        let active = makeReminder(due: due, cadence: .daily)

        var undated = active
        undated.due = nil
        var paused = active
        paused.paused = true
        var completed = active
        completed.completed = true
        var deleted = active
        deleted.deleted = true

        for var reminder in [undated, paused, completed, deleted] {
            reminder.snoozedUntil = after
            XCTAssertNil(reminder.nextFire(after: before))
            XCTAssertNil(reminder.mostRecentFire(through: after))
        }
        XCTAssertEqual(undated.repeatingComponents, [])
    }

    func testSnoozeAddsARepeatWithoutMovingTheCalendarPattern() {
        let friday = date("2026-03-06T09:00:00Z")
        let saturday = date("2026-03-07T09:00:00Z")
        let snooze = date("2026-03-07T11:00:00Z")
        let sunday = date("2026-03-08T09:00:00Z")
        var reminder = makeReminder(due: friday, cadence: .daily)
        reminder.skippedThrough = friday
        reminder.snoozedUntil = snooze

        XCTAssertEqual(reminder.nextFire(after: friday.addingTimeInterval(-1)), saturday)
        XCTAssertNil(reminder.mostRecentFire(through: friday))
        XCTAssertEqual(reminder.nextFire(after: saturday), snooze)
        XCTAssertEqual(reminder.mostRecentFire(through: saturday), saturday)
        XCTAssertEqual(reminder.nextFire(after: snooze), sunday)
        XCTAssertEqual(reminder.mostRecentFire(through: snooze), snooze)
        XCTAssertEqual(reminder.mostRecentFire(through: sunday), sunday)

        reminder.skippedThrough = sunday
        XCTAssertNil(reminder.mostRecentFire(through: sunday))
        XCTAssertEqual(reminder.nextFire(after: friday), date("2026-03-09T09:00:00Z"))
    }

    func testWeekdaysMoveWeekendStartsAndPreserveLocalTime() {
        let zone = TimeZone(identifier: "America/New_York")!
        let friday = date("2026-03-06T14:00:00Z")
        let saturday = date("2026-03-07T14:00:00Z")
        let sunday = date("2026-03-08T13:00:00Z")
        let monday = date("2026-03-09T13:00:00Z")

        XCTAssertEqual(NoikosReminder.firstWeekday(onOrAfter: friday, timeZone: zone), friday)
        XCTAssertEqual(NoikosReminder.firstWeekday(onOrAfter: saturday, timeZone: zone), monday)
        XCTAssertEqual(NoikosReminder.firstWeekday(onOrAfter: sunday, timeZone: zone), monday)

        let existing = makeReminder(due: friday, cadence: .weekdays, timeZoneID: zone.identifier)
        let new = makeReminder(due: saturday, cadence: .weekdays, timeZoneID: zone.identifier)
        XCTAssertEqual(existing.nextFire(after: friday), monday)
        XCTAssertEqual(existing.mostRecentFire(through: sunday), friday)
        XCTAssertEqual(new.nextFire(after: friday), monday)
        XCTAssertNil(new.mostRecentFire(through: sunday))
        XCTAssertEqual(new.mostRecentFire(through: monday), monday)
    }

    func testWeeklyRepeatKeepsItsWeekdayAcrossDaylightSavingTime() {
        let beforeChange = date("2026-03-06T14:00:00Z")
        let afterChange = date("2026-03-13T13:00:00Z")
        let reminder = makeReminder(due: beforeChange, cadence: .weekly, timeZoneID: "America/New_York")

        XCTAssertEqual(reminder.nextFire(after: beforeChange), afterChange)
        XCTAssertEqual(reminder.mostRecentFire(through: afterChange.addingTimeInterval(-1)), beforeChange)
        XCTAssertEqual(reminder.mostRecentFire(through: afterChange), afterChange)
    }

    func testSpringForwardPreservesMinutesAndFallBackFiresOnce() {
        let zone = "America/New_York"
        let beforeSpring = date("2026-03-07T07:30:45Z")
        let spring = date("2026-03-08T07:30:45Z")
        let springReminder = makeReminder(due: beforeSpring, cadence: .daily, timeZoneID: zone)

        XCTAssertEqual(springReminder.nextFire(after: beforeSpring), spring)
        XCTAssertEqual(springReminder.mostRecentFire(through: spring), spring)
        XCTAssertEqual(springReminder.nextFire(after: spring), date("2026-03-09T06:30:45Z"))

        let beforeFall = date("2026-10-31T05:30:00Z")
        let first = date("2026-11-01T05:30:00Z")
        let second = date("2026-11-01T06:30:00Z")
        let nextDay = date("2026-11-02T06:30:00Z")
        let fallReminder = makeReminder(due: beforeFall, cadence: .daily, timeZoneID: zone)

        XCTAssertEqual(fallReminder.nextFire(after: beforeFall), first)
        XCTAssertEqual(fallReminder.nextFire(after: first), nextDay)
        XCTAssertEqual(fallReminder.mostRecentFire(through: second), first)
    }

    func testHalfHourDaylightSavingGapAdvancesByItsActualLength() {
        let before = date("2026-10-02T15:45:00Z")
        let duringGap = date("2026-10-03T15:45:00Z")
        let after = date("2026-10-04T15:15:00Z")
        let reminder = makeReminder(due: before, cadence: .daily, timeZoneID: "Australia/Lord_Howe")

        XCTAssertEqual(reminder.nextFire(after: before), duringGap)
        XCTAssertEqual(reminder.mostRecentFire(through: duringGap), duringGap)
        XCTAssertEqual(reminder.nextFire(after: duringGap), after)
    }

    func testWeeklyRepeatAfterCalendarSkipsEntireLocalDay() {
        let zone = "Pacific/Apia"
        let friday = date("2011-12-23T20:00:00Z")
        let saturday = date("2011-12-24T20:00:00Z")
        let nextFriday = date("2012-01-05T20:00:00Z")
        let nextSaturday = date("2011-12-30T20:00:00Z")
        let fridays = makeReminder(due: friday, cadence: .weekly, timeZoneID: zone)
        let saturdays = makeReminder(due: saturday, cadence: .weekly, timeZoneID: zone)

        XCTAssertEqual(fridays.nextFire(after: friday), nextFriday)
        XCTAssertEqual(saturdays.nextFire(after: saturday), nextSaturday)
        XCTAssertEqual(saturdays.mostRecentFire(through: nextSaturday), nextSaturday)
    }

    func testMonthlyRepeatSkipsMissingDayAndCanSearchFromDistantDates() {
        let january = date("1996-01-31T09:00:00Z")
        let march = date("1996-03-31T09:00:00Z")
        let futureMarch = date("2076-03-31T09:00:00Z")
        let futureMay = date("2076-05-31T09:00:00Z")
        let futureApril = date("2076-04-15T00:00:00Z")
        let reminder = makeReminder(due: january, cadence: .monthly)

        XCTAssertEqual(reminder.nextFire(after: january), march)
        XCTAssertEqual(reminder.mostRecentFire(through: march.addingTimeInterval(-1)), january)
        XCTAssertEqual(reminder.nextFire(after: futureApril), futureMay)
        XCTAssertEqual(reminder.mostRecentFire(through: futureApril), futureMarch)
    }

    func testYearlyLeapDayRepeatSkipsNonLeapCenturyYear() {
        let last = date("2096-02-29T13:00:00Z")
        let next = date("2104-02-29T13:00:00Z")
        let reminder = makeReminder(due: last, cadence: .yearly)
        XCTAssertEqual(reminder.nextFire(after: last), next)
        XCTAssertEqual(reminder.mostRecentFire(through: next.addingTimeInterval(-1)), last)
        XCTAssertEqual(reminder.mostRecentFire(through: next), next)
    }

    func testRepeatingComponentsUseReminderCalendarAndPattern() throws {
        let due = date("2026-05-31T03:12:34Z")
        let zone = "America/New_York"
        var reminder = makeReminder(due: due, timeZoneID: zone)
        XCTAssertEqual(reminder.repeatingComponents, [])

        for cadence in [ReminderRepeat.daily, .weekdays, .weekly, .monthly, .yearly] {
            reminder.cadence = cadence
            let components = reminder.repeatingComponents
            XCTAssertEqual(components.count, cadence == .weekdays ? 5 : 1)
            for component in components {
                XCTAssertEqual(component.calendar?.identifier, .gregorian)
                XCTAssertEqual(component.timeZone?.identifier, zone)
                XCTAssertEqual(component.hour, 23)
                XCTAssertEqual(component.minute, 12)
                XCTAssertEqual(component.second, 34)
                XCTAssertNil(component.year)
            }
            let first = try XCTUnwrap(components.first)
            switch cadence {
            case .none, .daily:
                XCTAssertNil(first.day)
                XCTAssertNil(first.weekday)
                XCTAssertNil(first.month)
            case .weekdays:
                XCTAssertEqual(components.compactMap(\.weekday), [2, 3, 4, 5, 6])
            case .weekly:
                XCTAssertEqual(first.weekday, 7)
            case .monthly:
                XCTAssertEqual(first.day, 30)
                XCTAssertNil(first.month)
            case .yearly:
                XCTAssertEqual(first.day, 30)
                XCTAssertEqual(first.month, 5)
            }
        }
    }

    func testReminderCodablePreservesScheduleState() throws {
        let due = date("2026-03-06T09:00:00Z")
        var reminder = makeReminder(due: due, cadence: .weekly, timeZoneID: "America/New_York")
        reminder.notes = "Instructions"
        reminder.paused = true
        reminder.snoozedUntil = due.addingTimeInterval(60)
        reminder.skippedThrough = due

        let encoded = try JSONEncoder().encode(reminder)
        XCTAssertEqual(try JSONDecoder().decode(NoikosReminder.self, from: encoded), reminder)
    }

    private func date(_ string: String) -> Date {
        ISO8601DateFormatter().date(from: string)!
    }

    private func makeReminder(due: Date, cadence: ReminderRepeat = .none,
                              timeZoneID: String = "GMT") -> NoikosReminder {
        var reminder = NoikosReminder(title: "Reminder", due: due)
        reminder.cadence = cadence
        reminder.timeZoneID = timeZoneID
        return reminder
    }
}
