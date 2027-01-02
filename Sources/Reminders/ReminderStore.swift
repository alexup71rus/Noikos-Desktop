import Combine
import Foundation

/// Only NoikosReminder crosses the cable. The source chat and delivery state
/// stay on the originating device, even when both devices have a model.
@MainActor
final class ReminderStore: ObservableObject {
    struct Link: Codable, Equatable {
        var chatID: UUID
        var through: Date
        var pending: Date?
        var attempted = false
    }

    struct Event: Equatable, Sendable {
        let record: NoikosReminder
        let date: Date
        let chatID: UUID
        let prepared: String?
        let attempted: Bool
    }

    private struct Archive: Codable {
        var records: [NoikosReminder] = []
        var links: [UUID: Link] = [:]
    }

    @Published private(set) var items: [NoikosReminder] = []
    @Published var defaultDestination: ReminderDestination {
        didSet { defaults.set(defaultDestination.rawValue, forKey: "reminders.destination") }
    }
    @Published var speechEnabled: Bool {
        didSet {
            defaults.set(speechEnabled, forKey: "reminders.speech")
            notifications?.refresh()
        }
    }

    @Published var showsReminders = false
    @Published private(set) var notificationsAllowed = false
    @Published private(set) var notificationsDenied = false
    @Published private(set) var notificationIssue: String?
    private let defaults: UserDefaults
    private let file: URL?
    private let key = "noikos.reminders.archive.v1"
    private var archive = Archive()
    private var loadFailed = false
    private(set) var notifications: ReminderNotifications?
    var onPending: (() -> Void)?
    #if os(iOS)
    static let application = ReminderStore(defaults: .standard)
    #endif

    private var opening: UUID?
    var onOpen: ((UUID?) -> Void)? {
        didSet {
            if let opening, let onOpen {
                self.opening = nil
                onOpen(chatID(for: opening))
            }
        }
    }

    func openNotification(_ id: UUID) {
        if let onOpen { onOpen(chatID(for: id)) }
        else { opening = id }
    }
    var onSignal: ((NoikosReminder, Date, UUID?) -> Void)?
    private var lastCheck = Date()

    init(defaults: UserDefaults, file: URL? = nil) {
        self.defaults = defaults
        self.defaultDestination = ReminderDestination(rawValue: defaults.string(forKey: "reminders.destination") ?? "") ?? .noikos
        self.speechEnabled = defaults.bool(forKey: "reminders.speech")
        if let file {
            self.file = file
        } else if defaults === UserDefaults.standard {
            #if os(macOS)
            self.file = DesktopPaths.root.appending(path: "Reminders/Records.plist")
            #else
            self.file = URL.applicationSupportDirectory.appending(path: "Reminders/Records.plist")
            #endif
        } else {
            // Isolated defaults suites (tests and previews) never use the live file.
            self.file = nil
        }
        do {
            let data: Data?
            if let url = self.file {
                do { data = try Data(contentsOf: url) }
                catch let error as CocoaError where error.code == .fileReadNoSuchFile { data = nil }
            } else {
                data = defaults.data(forKey: key)
            }
            if let data {
                let restored = try PropertyListDecoder().decode(Archive.self, from: data)
                try Self.validate(restored.records)
                archive = restored
                items = restored.records.filter { !$0.deleted }
            }
        } catch {
            loadFailed = true
            notificationIssue = "Не удалось открыть сохранённые напоминания."
        }
    }

    func connectNotifications() {
        guard notifications == nil, !loadFailed else { return }
        let service = ReminderNotifications(store: self)
        notifications = service
        service.start()
    }

    func requestNotifications() async { await notifications?.authorize() }
    func openNotificationSettings() { notifications?.openSettings() }

    func updatePermission(allowed: Bool, denied: Bool) {
        if allowed != notificationsAllowed { notificationsAllowed = allowed }
        if denied != notificationsDenied { notificationsDenied = denied }
    }

    func report(_ message: String?) {
        guard !loadFailed, notificationIssue != message else { return }
        notificationIssue = message
    }

    func chatID(for id: UUID) -> UUID? { archive.links[id]?.chatID }
    func preparedLine(for id: UUID) -> String? { items.first { $0.id == id }?.comment }

    func save(_ item: NoikosReminder, chatID: UUID? = nil, prepared: String? = nil) throws {
        var updated = item
        updated.title = updated.title.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.notes = updated.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        var next = archive
        let previous = next.records.first { $0.id == item.id }
        guard !item.deleted, previous?.deleted != true else { throw NoikosError("Напоминание удалено.") }
        if let previous, previous.modifiedAt != item.modifiedAt {
            throw NoikosError("Напоминание уже изменилось. Откройте его заново.")
        }
        let now = Date()
        updated.modifiedAt = max(now, previous?.modifiedAt.addingTimeInterval(0.001) ?? .distantPast)
        let textChanged = previous?.title != updated.title || previous?.notes != updated.notes
        if let prepared { updated.comment = prepared }
        else if textChanged, previous?.comment == updated.comment { updated.comment = nil }
        updated.comment = ReminderComment.line(updated.comment, for: updated)
        if let i = next.records.firstIndex(where: { $0.id == item.id }) { next.records[i] = updated }
        else { next.records.append(updated) }
        if let id = chatID ?? next.links[item.id]?.chatID {
            next.links[item.id] = Link(chatID: id, through: now)
        }
        try commit(next)
        notifications?.forgetDelivered(item.id)
        notifications?.refresh(ask: updated.nextFire(after: now) != nil)
    }

    func complete(_ id: UUID, completed: Bool) throws {
        var item = try find(id)
        item.completed = completed
        if completed { item.snoozedUntil = nil }
        try save(item)
    }

    func pause(_ id: UUID, paused: Bool) throws {
        var item = try find(id)
        item.paused = paused
        try save(item)
    }

    func finishOccurrence(_ id: UUID, at date: Date) throws {
        var item = try find(id)
        guard item.cadence != .none else { return try complete(id, completed: true) }
        item.skippedThrough = max(item.skippedThrough ?? .distantPast, date)
        if let time = item.snoozedUntil, time <= date { item.snoozedUntil = nil }
        try save(item)
    }

    func snooze(_ id: UUID, minutes: Int) throws {
        guard (1...525_600).contains(minutes) else { throw NoikosError("Укажите, на сколько минут отложить.") }
        let now = Date()
        var item = try find(id)
        let until = Date(timeIntervalSince1970: ceil(now.timeIntervalSince1970) + Double(minutes) * 60)
        if item.due == nil { item.due = until }
        item.skippedThrough = until.addingTimeInterval(-0.5)
        item.snoozedUntil = until
        item.paused = false
        item.completed = false
        try save(item)
    }

    func remove(_ id: UUID) throws {
        var next = archive
        guard let i = next.records.firstIndex(where: { $0.id == id && !$0.deleted }) else { throw NoikosError("Напоминание не найдено.") }
        let stamp = max(Date(), next.records[i].modifiedAt.addingTimeInterval(0.001))
        var tombstone = NoikosReminder(id: id, title: "", modifiedAt: stamp)
        tombstone.deleted = true
        next.records[i] = tombstone
        next.links[id] = nil
        try commit(next)
        notifications?.forgetDelivered(id)
        notifications?.refresh()
    }

    func find(_ id: UUID) throws -> NoikosReminder {
        guard let item = items.first(where: { $0.id == id }) else { throw NoikosError("Напоминание не найдено.") }
        return item
    }

    // Persist the most recent occurrence before inviting the model. Reopening an
    // old chat must never play or charge for a backlog of missed notifications.
    func resumeClock() { lastCheck = Date() }

    func collectDue(at now: Date = Date()) {
        var next = archive
        var changed = false
        let since = lastCheck
        lastCheck = now
        for item in items {
            guard let date = item.mostRecentFire(through: now) else { continue }
            if speechEnabled, item.comment != nil, date > since, now.timeIntervalSince(date) < 60 {
                onSignal?(item, date, next.links[item.id]?.chatID)
            }
            guard var link = next.links[item.id], date > link.through else { continue }
            link.through = date
            link.pending = date
            link.attempted = false
            next.links[item.id] = link
            changed = true
        }
        do {
            if changed { try commit(next) }
            if archive.links.values.contains(where: { $0.pending != nil }) { onPending?() }
        } catch { report(error.localizedDescription) }
    }

    func pending(in chatID: UUID) -> Event? {
        items.compactMap { item -> Event? in
            guard let link = archive.links[item.id], link.chatID == chatID, let date = link.pending else { return nil }
            return Event(record: item, date: date, chatID: link.chatID, prepared: item.comment, attempted: link.attempted)
        }.min { $0.date < $1.date }
    }

    func isCurrent(_ event: Event) -> Bool {
        guard let link = archive.links[event.record.id] else { return false }
        return link.chatID == event.chatID && link.pending == event.date && items.contains(event.record)
    }

    func claim(_ event: Event) throws -> Bool {
        guard isCurrent(event), archive.links[event.record.id]?.attempted == false else { return false }
        var next = archive
        next.links[event.record.id]?.attempted = true
        try commit(next)
        return true
    }

    func delivered(_ event: Event) throws {
        guard isCurrent(event) else { return }
        var next = archive
        next.links[event.record.id]?.pending = nil
        try commit(next)
    }

    func detach(chatID: UUID) {
        var next = archive
        next.links = next.links.filter { $0.value.chatID != chatID }
        guard next.links.count != archive.links.count else { return }
        do {
            try commit(next)
            notifications?.refresh()
        } catch { report(error.localizedDescription) }
    }

    private func checkArchive() throws {
        if loadFailed { throw NoikosError("Не удалось открыть сохранённые напоминания.") }
    }

    func synchronizedRecords() throws -> [NoikosReminder] {
        try checkArchive()
        return archive.records
    }

    private static func validate(_ records: [NoikosReminder]) throws {
        let validDate = { (value: Date) in (0...253402300799).contains(value.timeIntervalSince1970) }
        guard Set(records.map(\.id)).count == records.count, records.allSatisfy({ item in
            guard validDate(item.modifiedAt) else { return false }
            if item.deleted { return item.title.isEmpty && item.notes.isEmpty && item.due == nil && item.comment == nil }
            return !item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                item.title.count <= 400 && item.notes.count <= 2000 && (item.comment?.count ?? 0) <= 240 &&
                (item.cadence == .none || item.due != nil) &&
                [item.due, item.snoozedUntil, item.skippedThrough].compactMap { $0 }.allSatisfy(validDate) &&
                TimeZone(identifier: item.timeZoneID) != nil
        }) else { throw NoikosError("Проверьте напоминания. Укажите название до 400 символов, заметку до 2000 и дату для повторов.") }
    }

    static func merge(_ a: [NoikosReminder], _ b: [NoikosReminder]) throws -> [NoikosReminder] {
        try validate(a)
        try validate(b)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var result = Dictionary(uniqueKeysWithValues: a.map { ($0.id, $0) })
        for item in b {
            if let old = result[item.id] {
                // A deletion is final for this UUID. A stale offline edit must not revive an alarm.
                if old.deleted != item.deleted {
                    if old.deleted { continue }
                } else if old.modifiedAt == item.modifiedAt {
                    if try !encoder.encode(old).lexicographicallyPrecedes(encoder.encode(item)) { continue }
                } else if old.modifiedAt > item.modifiedAt { continue }
            }
            result[item.id] = item
        }
        return result.values.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    func applySynchronized(_ records: [NoikosReminder]) throws {
        try checkArchive()
        let merged = try Self.merge(archive.records, records)
        guard Set(merged.map(\.id)) == Set(records.map(\.id)), merged == records.sorted(by: { $0.id.uuidString < $1.id.uuidString }) else {
            throw NoikosError("Напоминания изменились во время обмена. Повторите синхронизацию.")
        }
        var next = archive
        let local = Dictionary(uniqueKeysWithValues: archive.records.map { ($0.id, $0) })
        var changed = [UUID]()
        for record in merged where local[record.id] != record {
            changed.append(record.id)
            if record.deleted { next.links[record.id] = nil }
            else if let old = next.links[record.id] {
                next.links[record.id] = Link(chatID: old.chatID, through: Date())
            }
        }
        guard !changed.isEmpty else { return }
        next.records = merged
        try commit(next)
        for id in changed { notifications?.forgetDelivered(id) }
        notifications?.refresh(ask: items.contains { $0.nextFire(after: Date()) != nil })
    }

    private func commit(_ next: Archive) throws {
        try checkArchive()
        try Self.validate(next.records)
        let data = try PropertyListEncoder().encode(next)
        if let file {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            #if os(iOS)
            try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: file, options: .atomic)
            #endif
        } else {
            defaults.set(data, forKey: key)
        }
        archive = next
        let visible = next.records.filter { !$0.deleted }
        if items != visible { items = visible }
    }
}
