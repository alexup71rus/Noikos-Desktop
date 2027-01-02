import XCTest
@testable import NoikosDesktop

@MainActor
final class DeviceSyncTests: XCTestCase {
    private let domain = "DeviceSyncTests." + UUID().uuidString
    private lazy var defaults = UserDefaults(suiteName: domain)!

    override func tearDown() async throws {
        await MainActor.run { defaults.removePersistentDomain(forName: domain) }
    }

    func testOneClickChoosesOnlyRequestedPartsAndStoresResults() async {
        var order = [DeviceSync.Part]()
        var connections = 0
        let sync = DeviceSync(defaults: defaults) {
            connections += 1
            return { part, report in
                report("В работе")
                order.append(part)
                if part == .kiwix { throw NoikosError("Недостаточно места") }
                return "Готово"
            }
        }
        XCTAssertFalse(sync.chosen.contains(.memory))
        XCTAssertFalse(sync.chosen.contains(.roles))
        XCTAssertFalse(sync.chosen.contains(.reminders))
        for part in DeviceSync.Part.allCases { sync.choose(part, false) }
        sync.start()
        XCTAssertFalse(sync.running)
        sync.choose(.kiwix, true)
        sync.choose(.roles, true)
        sync.choose(.memory, true)
        sync.choose(.reminders, true)
        sync.start()
        sync.start()
        sync.choose(.memory, false)
        XCTAssertTrue(sync.running)
        await sync.waitUntilFinished()
        XCTAssertEqual(connections, 1)
        XCTAssertEqual(order, [.kiwix, .roles, .memory, .reminders])
        XCTAssertEqual(sync.failedCount, 1)
        XCTAssertEqual(sync.results[.kiwix], .failed("Недостаточно места"))
        XCTAssertEqual(sync.results[.reminders], .done("Готово"))
        XCTAssertNil(sync.updated[.kiwix])
        let restored = DeviceSync(defaults: defaults) { throw NoikosError("Нет подключения") }
        XCTAssertEqual(restored.chosen, [.kiwix, .roles, .memory, .reminders])
        XCTAssertNotNil(restored.updated[.memory])
        XCTAssertNotNil(restored.updated[.reminders])
        restored.start()
        await restored.waitUntilFinished()
        XCTAssertEqual(restored.problem, "Нет подключения")
        XCTAssertTrue(restored.results.isEmpty)
    }

    func testStopDoesNotContinueWithOtherSections() async throws {
        var order = [DeviceSync.Part]()
        let sync = DeviceSync(defaults: defaults) {
            { part, _ in
                order.append(part)
                try await Task.sleep(for: .seconds(10))
                return "Не должно завершиться"
            }
        }
        sync.choose(.search, false)
        sync.choose(.memory, true)
        sync.start()
        for _ in 0..<100 where order.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        sync.cancel()
        await sync.waitUntilFinished()
        XCTAssertEqual(order, [.kiwix])
        XCTAssertTrue(sync.results.isEmpty)
        XCTAssertFalse(sync.running)
        XCTAssertNotNil(sync.problem)
    }

    func testMemoryCombinesTwoFullOldStoresAndRetainsConflictsOnlyOnce() throws {
        let local = (1...30).map { PersonalFact(text: "Mac \($0)") }
        let remote = (1...30).map { PersonalFact(text: "iPhone \($0)") }
        let initial = try ProfileBaseline().merge(mac: .memory(local), phone: .memory(remote))
        guard case .memory(let merged) = initial.data else { return XCTFail() }
        XCTAssertEqual(merged.count, 60)
        let baseline = ProfileBaseline(initial.data)
        var edited = merged
        edited[0].text = "Изменено на телефоне"
        let oneChange = try baseline.merge(mac: initial.data, phone: .memory(edited))
        XCTAssertEqual(oneChange.data, .memory(edited))
        var localEdit = merged
        localEdit[0].text = "Изменено на Mac"
        let conflict = try baseline.merge(mac: .memory(localEdit), phone: .memory(edited))
        guard case .memory(let both) = conflict.data else { return XCTFail() }
        XCTAssertEqual(conflict.conflicts, 1)
        XCTAssertEqual(both.count, 61)
        XCTAssertEqual(Set(both.map(\.id)).count, 61)
        XCTAssertTrue(both.contains { $0.text == "Изменено на телефоне" })
        XCTAssertTrue(both.contains { $0.text == "Изменено на Mac" })
        let again = try ProfileBaseline(conflict.data).merge(mac: conflict.data, phone: conflict.data)
        XCTAssertEqual(again.data, conflict.data)
        XCTAssertEqual(again.conflicts, 0)
    }

    func testMovedFactIsNotLostWhenAnotherItemTakesItsText() throws {
        let original = PersonalFact(text: "Первый текст")
        let current = USBProfile.memory([original])
        var edit = original
        edit.text = "Второй текст"
        let addition = PersonalFact(text: original.text)
        let remote = USBProfile.memory([addition, edit])
        let combined = try ProfileBaseline(current).merge(mac: current, phone: remote)
        XCTAssertEqual(combined.data, remote)
        XCTAssertEqual(try ProfileBaseline(current).merge(mac: current, phone: combined.data).data, combined.data)
    }

    func testConflictingRolesCanSharePromptAndRetryAfterLostAcknowledgment() throws {
        let original = AssistantRole.standard
        let other = AssistantRole(id: UUID().uuidString, name: "Проверка", instructions: "Исходная версия")
        func catalog(_ first: String, _ second: String) -> USBProfile {
            var a = original, b = other
            a.instructions = first
            b.instructions = second
            return .roles([a, b], defaultID: a.id, stock: [])
        }
        let baseline = ProfileBaseline(catalog("Старое", "Исходная версия"))
        let mac = catalog("Изменено 1", "Изменено 2")
        let phone = catalog("Совпадает", "Совпадает")
        let conflict = try baseline.merge(mac: mac, phone: phone)
        guard case .roles(let entries, _, _) = conflict.data else { return XCTFail() }
        XCTAssertEqual(entries.count, 4)
        XCTAssertEqual(entries.filter { $0.instructions == "Совпадает" }.count, 2)
        XCTAssertEqual(Set(entries.map(\.name)).count, 4)
        let repeated = try baseline.merge(mac: mac, phone: conflict.data)
        XCTAssertTrue(repeated.data.matches(conflict.data))
        XCTAssertEqual(repeated.conflicts, 0)
    }

    func testNoEvictionOrDuplicateOnPairing() throws {
        let list = (1...ToolHub.factLimit).map { PersonalFact(text: "Тест \($0)") }
        let same = try ProfileBaseline().merge(mac: .memory(list), phone: .memory([PersonalFact(text: "тест 1")]))
        XCTAssertEqual(same.data, .memory(list))
        XCTAssertThrowsError(try ProfileBaseline().merge(mac: .memory(list), phone: .memory([PersonalFact(text: "Ещё")])) )
        XCTAssertThrowsError(try ProfileBaseline().merge(mac: .memory(list), phone: .memory([list[0], list[0]])))
    }

    func testDefaultAndPromptsTravelBothWaysWithoutReplacingDivergentEdits() throws {
        let original = AssistantRole.standard
        var phone = original
        phone.instructions = "Промпт с телефона"
        let extra = AssistantRole(id: UUID().uuidString, name: "Проверка", instructions: "Отмечай опечатки.")
        let mac = USBProfile.roles([original, extra], defaultID: extra.id, stock: [original.id])
        let first = try ProfileBaseline().merge(mac: mac, phone: .roles([phone], defaultID: original.id, stock: []))
        guard case .roles(let pair, let roleID, _) = first.data else { return XCTFail() }
        XCTAssertEqual(pair, [phone, extra])
        XCTAssertEqual(roleID, extra.id)
        let baseline = ProfileBaseline(first.data)
        var changed = phone
        changed.instructions = "Свежее с телефона"
        let remote = USBProfile.roles([changed, extra], defaultID: changed.id, stock: [])
        let second = try baseline.merge(mac: first.data, phone: remote)
        XCTAssertTrue(second.data.matches(remote))
        var local = phone
        local.instructions = "Свежее с Mac"
        let both = try baseline.merge(mac: .roles([local, extra], defaultID: extra.id, stock: []), phone: remote)
        guard case .roles(let roles, _, _) = both.data else { return XCTFail() }
        XCTAssertEqual(Set(roles.map(\.instructions)), [changed.instructions, local.instructions, extra.instructions])
        XCTAssertEqual(Set(roles.map(\.name)).count, 3)
        XCTAssertEqual(Set(roles.map(\.id)).count, 3)
        XCTAssertTrue(try ProfileBaseline(both.data).merge(mac: both.data, phone: both.data).data.matches(both.data))
    }

    func testTransferCommitsOnlyOnPhoneAcknowledgmentAndPersists() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: domain)
        defer { try? FileManager.default.removeItem(at: root) }
        let roles = AssistantRoles(defaults: defaults)
        let hub = ToolHub(defaults: defaults, kiwix: KiwixStore(directory: root, defaults: defaults),
                          documentDirectory: root, hasSecret: { _ in false })
        let local = try hub.saveFact(id: nil, text: "Демо Mac")
        let foreign = PersonalFact(text: "Демо iPhone")
        let phone = InMemoryPhone(remote: .memory([foreign]))
        let transfer = ProfileTransfer(roles: roles, hub: hub, phone: phone, device: UUID())
        do {
            _ = try await transfer.sync(.memory)
            XCTFail("Should wait for acknowledgement")
        } catch { XCTAssertEqual(error.localizedDescription, "Изменено на iPhone") }
        XCTAssertEqual(hub.facts, [local])
        await phone.accept()
        _ = try await transfer.sync(.memory)
        XCTAssertEqual(hub.facts, [foreign, local])
        let same = try await transfer.sync(.memory)
        XCTAssertTrue(same.contains("совпадает"))
        let stored = try XCTUnwrap(defaults.data(forKey: "tools.facts"))
        XCTAssertEqual(try JSONDecoder().decode([PersonalFact].self, from: stored), hub.facts)
        let steps = await phone.steps
        XCTAssertEqual(steps, Array(repeating: ["memory", "reply", "input", "apply", "ack", "finish"], count: 3).flatMap { $0 })
        XCTAssertNoThrow(try hub.checkFact(local))
        _ = try hub.saveFact(id: local.id, text: "Поздняя правка")
        XCTAssertThrowsError(try hub.checkFact(local))
    }

    func testReminderTransferExchangesNewRecordsAndNewerStatesOnlyAfterAcknowledgment() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: domain)
        defer { try? FileManager.default.removeItem(at: root) }
        let roles = AssistantRoles(defaults: defaults)
        let kiwix = KiwixStore(directory: root, defaults: defaults)
        let hub = ToolHub(defaults: defaults, kiwix: kiwix, documentDirectory: root, hasSecret: { _ in false })
        let fact = try hub.saveFact(id: nil, text: "Факт")
        let earlier = Date(timeIntervalSince1970: 1_800_000_000)
        let later = earlier.addingTimeInterval(60)
        let localOnly = NoikosReminder(title: "С Mac")
        let phoneOnly = NoikosReminder(title: "С iPhone")
        let active = NoikosReminder(title: "Завершить", modifiedAt: earlier)
        let obsolete = NoikosReminder(title: "Удалить", modifiedAt: earlier)
        var completed = NoikosReminder(id: active.id, title: active.title, modifiedAt: later)
        completed.completed = true
        var deleted = NoikosReminder(id: obsolete.id, title: "", modifiedAt: later)
        deleted.deleted = true
        let local = USBProfile.reminders([localOnly, active, obsolete])
        let remote = USBProfile.reminders([phoneOnly, deleted, completed])
        let merged = USBProfile.reminders([phoneOnly, completed, deleted, localOnly])
        try hub.reminders.applySynchronized([localOnly, active, obsolete])
        let phone = InMemoryPhone(remote: remote)
        let transfer = ProfileTransfer(roles: roles, hub: hub, phone: phone, device: UUID())

        do {
            _ = try await transfer.sync(.reminders)
            XCTFail("Should wait for acknowledgment")
        } catch { XCTAssertEqual(error.localizedDescription, "Изменено на iPhone") }
        XCTAssertEqual(.reminders(try hub.reminders.synchronizedRecords()), local)

        await phone.accept()
        let changed = try await transfer.sync(.reminders)
        XCTAssertEqual(changed, "Напоминаний после обмена · 3")
        let savedOnPhone = await phone.remote
        XCTAssertEqual(savedOnPhone, merged)
        let reopened = ToolHub(defaults: defaults, kiwix: kiwix, documentDirectory: root, hasSecret: { _ in false })
        XCTAssertEqual(.reminders(try reopened.reminders.synchronizedRecords()), merged)
        XCTAssertEqual(reopened.facts, [fact])
        let repeated = try await transfer.sync(.reminders)
        XCTAssertEqual(repeated, "Напоминания совпадают · 3")
        let steps = await phone.steps
        XCTAssertEqual(steps, Array(repeating: ["reminders", "reply", "input", "apply", "ack", "finish"], count: 3).flatMap { $0 })
    }

    func testReminderMergeRejectsDuplicateIDsAndWrongSections() {
        let record = NoikosReminder(title: "Тест")
        let before = USBProfile.reminders([record])
        let baseline = ProfileBaseline()
        XCTAssertThrowsError(try baseline.merge(mac: before, phone: .reminders([record, record])))
        XCTAssertThrowsError(try baseline.merge(mac: before, phone: .memory([])))
    }
}

private actor InMemoryPhone: ProfileTransport {
    var remote: USBProfile
    var accepting = false
    var steps: [String] = []
    private var input: USBProfile?
    init(remote: USBProfile) { self.remote = remote }
    func accept() { accepting = true }

    func copyProfile(_ local: URL, toPhone: Bool) async throws {
        steps.append(local.pathExtension)
        switch local.pathExtension {
        case "memory", "reminders", "finish": break
        case "reply": try JSONEncoder().encode(USBProfile.Reply.snapshot(remote)).write(to: local)
        case "input": input = try USBProfile.read(USBProfile.self, at: local)
        case "apply": if accepting, let input { remote = input }
        case "ack":
            let result: USBProfile.Reply = accepting ? .saved : .failed("Изменено на iPhone")
            try JSONEncoder().encode(result).write(to: local)
        default: XCTFail("Unexpected request")
        }
    }
}
