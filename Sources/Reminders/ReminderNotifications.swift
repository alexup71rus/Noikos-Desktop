import Foundation
import UserNotifications
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Calendar triggers continue to work when the app is closed. For a recurrence
/// with a future start (or a skip) a plain repeating trigger would fire too
/// early. Keep dated requests until the repeating pattern becomes applicable.
struct ReminderAlarm: Equatable {
    let record: NoikosReminder
    let time: Date
    let pattern: DateComponents?
    let suffix: String
    static let prefix = "noikos.reminder."
    var id: String { Self.prefix + record.id.uuidString + "." + suffix }

    var trigger: UNCalendarNotificationTrigger {
        if let pattern { return UNCalendarNotificationTrigger(dateMatching: pattern, repeats: true) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let date = Date(timeIntervalSince1970: time.timeIntervalSince1970.rounded(.up))
        return UNCalendarNotificationTrigger(
            dateMatching: calendar.dateComponents([.calendar, .timeZone, .year, .month, .day, .hour, .minute, .second], from: date),
            repeats: false
        )
    }

    static func plan(_ items: [NoikosReminder], after now: Date, capacity: Int) -> (alarms: [Self], limited: Bool) {
        var alarms: [Self] = []
        var rolling: [(NoikosReminder, Date)] = []
        for record in items {
            guard let next = record.nextFire(after: now) else { continue }
            let patterns = record.repeatingComponents
            let dates = patterns.compactMap { pattern -> Date? in
                guard let calendar = pattern.calendar else { return nil }
                return calendar.nextDate(after: now, matching: pattern, matchingPolicy: .nextTimePreservingSmallerComponents)
            }
            if !patterns.isEmpty, dates.count == patterns.count, let first = dates.min(),
               let due = record.due, first >= due, first > (record.skippedThrough ?? .distantPast) {
                for (i, pattern) in patterns.enumerated() {
                    alarms.append(Self(record: record, time: dates[i], pattern: pattern, suffix: "repeat-\(i)"))
                }
                if let snooze = record.snoozedUntil, snooze > now, snooze > (record.skippedThrough ?? .distantPast),
                   !dates.contains(where: { abs($0.timeIntervalSince(snooze)) < 1 }) {
                    alarms.append(Self(record: record, time: snooze, pattern: nil, suffix: "snooze"))
                }
            } else {
                alarms.append(Self(record: record, time: next, pattern: nil, suffix: "once"))
                if record.cadence != .none { rolling.append((record, next)) }
            }
        }
        let limit = max(0, capacity)
        let limited = alarms.count > limit
        while !rolling.isEmpty && alarms.count < limit {
            var following: [(NoikosReminder, Date)] = []
            for (record, last) in rolling {
                guard let next = record.nextFire(after: last) else { continue }
                alarms.append(Self(record: record, time: next, pattern: nil, suffix: "date-\(Int(next.timeIntervalSince1970))"))
                following.append((record, next))
            }
            rolling = following
        }
        let ordered = alarms.sorted { a, b in a.time == b.time ? a.id < b.id : a.time < b.time }
        return (Array(ordered.prefix(limit)), limited)
    }
}

/// Installed before launch finishes so tapping a notification also works on cold start.
final class ReminderNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = ReminderNotificationDelegate()
    static let category = "noikos.reminders"
    static let done = "noikos.reminders.done"
    static let later = "noikos.reminders.later"

    @MainActor private weak var receiver: ReminderNotifications?
    @MainActor private var pending: [(UUID, String, String, Date)] = []

    @MainActor static func install() {
        guard Bundle.main.bundleURL.pathExtension == "app", NSClassFromString("XCTestCase") == nil else { return }
        UNUserNotificationCenter.current().delegate = shared
    }

    @MainActor func connect(_ receiver: ReminderNotifications) {
        self.receiver = receiver
        let actions = pending
        pending.removeAll()
        for (id, version, action, date) in actions { receiver.handle(id, version, action, date) }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completion: @escaping (UNNotificationPresentationOptions) -> Void) {
        let custom = notification.request.content.userInfo["preparedSpeech"] as? Bool == true
        // The active chat uses its own voice. Do not speak the prepared clip over it.
        completion(custom ? [.banner, .list] : [.banner, .list, .sound])
        Task { @MainActor in self.receiver?.checkDue() }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completion: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        guard let value = info["reminder"] as? String, let id = UUID(uuidString: value),
              let version = info["revision"] as? String else { return completion() }
        let action = response.actionIdentifier
        let date = response.notification.date
        Task { @MainActor in
            if let receiver = self.receiver {
                receiver.handle(id, version, action, date)
                if action == Self.later || action == Self.done {
                    // iOS may suspend us as soon as the callback returns.
                    await receiver.finishRescheduling()
                }
            } else { self.pending.append((id, version, action, date)) }
            completion()
        }
    }
}

@MainActor
final class ReminderNotifications {
    private weak var store: ReminderStore?
    private let center: UNUserNotificationCenter
    private var current: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var needsRefresh = false
    private var needsAccess = false
    #if os(iOS)
    private var active = false
    private let audio = ReminderSound()
    #else
    private var active = true
    #endif

    init(store: ReminderStore) {
        self.store = store
        self.center = .current()
    }

    func start() {
        ReminderNotificationDelegate.install()
        let done = UNNotificationAction(identifier: ReminderNotificationDelegate.done, title: "Готово", options: [])
        let snooze = UNNotificationAction(identifier: ReminderNotificationDelegate.later, title: "Через 10 минут", options: [])
        let category = UNNotificationCategory(identifier: ReminderNotificationDelegate.category,
                                              actions: [done, snooze], intentIdentifiers: [], options: [])
        center.setNotificationCategories([category])
        ReminderNotificationDelegate.shared.connect(self)
        refresh()
    }

    func setActive(_ value: Bool) {
        if value && !active { store?.resumeClock() }
        active = value
        if value { refresh() }
        else { timer?.cancel(); timer = nil }
    }

    func refresh(ask: Bool = false) {
        needsRefresh = true
        needsAccess = needsAccess || ask
        armTimer()
        guard current == nil else { return }
        current = Task { [weak self] in
            guard let self else { return }
            defer { current = nil }
            while needsRefresh {
                needsRefresh = false
                let ask = needsAccess
                needsAccess = false
                if ask { await authorize() }
                await reconcile()
            }
        }
    }

    func finishRescheduling() async { await current?.value }

    func authorize() async {
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            do { _ = try await center.requestAuthorization(options: [.alert, .sound]) }
            catch { store?.report("Не удалось разрешить уведомления. Проверьте системные настройки.") }
        }
        await updatePermission()
        if current == nil { refresh() }
    }

    private func updatePermission() async {
        let settings = await center.notificationSettings()
        let status = settings.authorizationStatus
        store?.updatePermission(allowed: status == .authorized || status == .provisional,
                                denied: status == .denied)
    }

    func openSettings() {
        #if os(iOS)
        if let url = URL(string: UIApplication.openNotificationSettingsURLString) { UIApplication.shared.open(url) }
        #else
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
        #endif
    }

    func checkDue() {
        if active { store?.collectDue() }
        refresh()
    }

    private func armTimer() {
        timer?.cancel()
        timer = nil
        guard active, let store else { return }
        let now = Date()
        store.collectDue(at: now)
        guard let date = store.items.compactMap({ $0.nextFire(after: now) }).min() else { return }
        // A foreground refresh must not cancel an OS alarm rounded up to
        // the next whole second. The delegate can still signal us first.
        let delivery = Date(timeIntervalSince1970: ceil(date.timeIntervalSince1970))
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0.05, delivery.timeIntervalSinceNow + 0.25))) }
            catch { return }
            self?.checkDue()
        }
    }

    private func revision(_ item: NoikosReminder) -> String {
        String(item.modifiedAt.timeIntervalSinceReferenceDate.bitPattern)
    }

    func handle(_ id: UUID, _ version: String, _ action: String, _ date: Date) {
        guard let store else { return }
        do {
            if action == UNNotificationDefaultActionIdentifier {
                store.openNotification(id)
                checkDue()
                return
            }
            guard let item = try? store.find(id), version == revision(item) else { return }
            switch action {
            case ReminderNotificationDelegate.done: try store.finishOccurrence(id, at: date)
            case ReminderNotificationDelegate.later: try store.snooze(id, minutes: 10)
            default: break
            }
        } catch { store.report(error.localizedDescription) }
    }

    func forgetDelivered(_ id: UUID) {
        let prefix = ReminderAlarm.prefix + id.uuidString + "."
        Task {
            let notices = await center.deliveredNotifications()
            center.removeDeliveredNotifications(withIdentifiers: notices.map(\.request.identifier).filter { $0.hasPrefix(prefix) })
        }
    }

    private func reconcile() async {
        guard let store else { return }
        await updatePermission()
        let all = await center.pendingNotificationRequests()
        let existing = all.filter { $0.identifier.hasPrefix(ReminderAlarm.prefix) }
        let previous = Dictionary(uniqueKeysWithValues: existing.map { ($0.identifier, $0) })
        let available = 64 - (all.count - existing.count)
        let plan = ReminderAlarm.plan(store.notificationsAllowed ? store.items : [], after: Date(), capacity: available)
        if needsRefresh { return }
        let keep = Set(plan.alarms.map(\.id))
        let obsolete = Set(previous.keys).subtracting(keep)
        if !obsolete.isEmpty { center.removePendingNotificationRequests(withIdentifiers: Array(obsolete)) }
        var failed = false
        var clips: [UUID: String] = [:]
        for alarm in plan.alarms {
            if needsRefresh { return }
            let item = alarm.record
            let version = revision(item)
            let content = UNMutableNotificationContent()
            content.title = "Напоминание"
            content.body = item.title
            content.sound = .default
            content.categoryIdentifier = ReminderNotificationDelegate.category
            content.threadIdentifier = ReminderNotificationDelegate.category
            var soundName = ""
            #if os(iOS)
            if store.speechEnabled, let line = item.comment {
                if let name = clips[item.id] ?? audio.existing(id: item.id, text: line) {
                    soundName = name
                    clips[item.id] = name
                    content.sound = UNNotificationSound(named: UNNotificationSoundName(rawValue: name))
                }
            }
            #endif
            content.userInfo = ["reminder": item.id.uuidString, "revision": version, "clip": soundName,
                                "preparedSpeech": !soundName.isEmpty]
            let trigger = alarm.trigger
            if let request = previous[alarm.id], request.content.userInfo["revision"] as? String == version,
               request.content.userInfo["clip"] as? String == soundName,
               let prior = request.trigger as? UNCalendarNotificationTrigger,
               prior.repeats == trigger.repeats && prior.dateComponents == trigger.dateComponents { continue }
            guard trigger.nextTriggerDate() != nil else { continue }
            do { try await center.add(UNNotificationRequest(identifier: alarm.id, content: content, trigger: trigger)) }
            catch { failed = true }
        }
        if failed { store.report("Часть уведомлений не удалось запланировать.") }
        else if plan.limited { store.report("Запланированы ближайшие уведомления. Остальные добавятся при открытии Noikos.") }
        else { store.report(nil) }
        #if os(iOS)
        guard !needsRefresh else { return }
        let lines = store.speechEnabled ? plan.alarms.reduce(into: [UUID: String]()) { result, alarm in
            let id = alarm.record.id
            if let line = alarm.record.comment { result[id] = line }
        } : [:]
        audio.prepare(lines) { [weak self] in self?.refresh() }
        #endif
    }
}
