import XCTest
#if os(macOS)
@testable import NoikosDesktop
#else
@testable import Noikos
#endif

final class ReminderTests: XCTestCase {
    @MainActor private func store() throws -> ReminderStore {
        let suite = "Reminders." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return ReminderStore(defaults: defaults)
    }

    @MainActor func testResolveClockIntervalAndRepetitionWithoutGuessingIntent() throws {
        let formatter = ISO8601DateFormatter()
        let friday = try XCTUnwrap(formatter.date(from: "2027-01-08T19:21:00Z"))
        let zone = try XCTUnwrap(TimeZone(identifier: "Europe/Moscow"))
        func resolve(_ input: [String: Any], _ repeatRule: ReminderRepeat = .none) throws -> Date? {
            try ReminderSkillTools.dueDate(input, cadence: repeatRule, now: friday, timeZone: zone)
        }
        XCTAssertEqual(try resolve(["after_minutes": 10]), friday.addingTimeInterval(600))
        XCTAssertEqual(try resolve(["due_at": "23:00"]), formatter.date(from: "2027-01-08T20:00:00Z"))
        XCTAssertEqual(try resolve(["due_at": "2027-01-09T18:00"]), formatter.date(from: "2027-01-09T15:00:00Z"))
        XCTAssertEqual(try resolve(["due_at": "2027-01-09T18:00+05:00"]), formatter.date(from: "2027-01-09T13:00:00Z"))
        XCTAssertEqual(try resolve(["due_at": "2027-01-09 18:00:00"]), formatter.date(from: "2027-01-09T15:00:00Z"))
        XCTAssertThrowsError(try resolve(["due_at": "2027-02-31T12:00"]))
        XCTAssertThrowsError(try resolve(["due_at": "2027-01-09"]))
        XCTAssertEqual(try resolve(["due_at": "10:00"]), formatter.date(from: "2027-01-09T07:00:00Z"))
        XCTAssertEqual(try resolve(["due_at": "09:00"], .weekdays), formatter.date(from: "2027-01-11T06:00:00Z"))
        XCTAssertEqual(try resolve(["due_at": "2027-01-08T12:00:00+03:00"], .daily),
                       formatter.date(from: "2027-01-09T09:00:00Z"))
        XCTAssertThrowsError(try resolve(["due_at": "2027-01-08T12:00:00+03:00"]))
        XCTAssertThrowsError(try resolve(["due_at": "09:00", "after_minutes": 10]))
        XCTAssertThrowsError(try resolve(["after_minutes": -10]))
        XCTAssertThrowsError(try resolve(["due_at": "50:99"]))
        XCTAssertNil(try resolve([:]))
    }

    @MainActor func testToolKeepsChosenTargetOnApprovalAndUsesOnlyLocalStorage() async throws {
        let suite = "Reminders." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let tools = ReminderSkillTools(defaults: defaults)
        let call = ToolCall(name: "reminder_add", arguments: [
            "title": "билет", "comment": "Обратный рейс тоже проверить?", "notes": "проверить багаж",
            "after_minutes": 30, "repeat": "weekly"
        ])
        let first = try XCTUnwrap(tools.proposal(call))
        XCTAssertTrue(first.detail.contains("еженедельно"))
        XCTAssertEqual(first.call.arguments["target"] as? String, "noikos")
        XCTAssertNotNil(first.call.arguments["due_at"])
        XCTAssertNil(first.call.arguments["after_minutes"])
        tools.store.defaultDestination = .apple
        let apple = try XCTUnwrap(tools.proposal(call))
        XCTAssertEqual(apple.call.arguments["target"] as? String, "apple")
        XCTAssertTrue(apple.detail.contains("Apple"))
        XCTAssertFalse(apple.detail.contains("Обратный рейс"))
        XCTAssertFalse(apple.detail.contains("after_minutes"))
        XCTAssertTrue(tools.store.items.isEmpty)
        let saved = try await tools.save(isNew: true, args: first.call.arguments, chatID: UUID())
        let receipt = try XCTUnwrap(saved.reminder)
        XCTAssertEqual(receipt.target, .noikos)
        XCTAssertEqual(receipt.title, "билет")
        let updated = try await tools.save(isNew: false, args: ["id": receipt.id, "paused": true])
        XCTAssertTrue(updated.text.contains("paused"))
        let list = try await tools.list(args: ["target": "noikos", "query": "багаж"])
        XCTAssertTrue(list.text.contains(receipt.id))
        XCTAssertFalse(list.text.contains("Обратный рейс"))
        XCTAssertTrue(try XCTUnwrap(tools.store.items.first).paused)
        let withoutDue = try await tools.save(isNew: false, args: ["id": receipt.id, "due_at": ""])
        XCTAssertFalse(withoutDue.text.contains("due_at"))
        XCTAssertNil(tools.store.items.first?.due)
        XCTAssertTrue(defaults.stringArray(forKey: "tools.reminders.ids") == nil)
        // Pausing is a Noikos feature. Do not request Apple access or present a raw edit for approval.
        defaults.set(["synthetic-apple-item"], forKey: "tools.reminders.ids")
        let pause = ToolCall(name: "reminder_edit", arguments: ["id": "synthetic-apple-item", "paused": true])
        XCTAssertThrowsError(try tools.proposal(pause)) { error in
            XCTAssertTrue(error.localizedDescription.contains("Пауза"))
        }
    }

    @MainActor func testCatchUpClaimsOneOccurrenceSurvivesRelaunchAndNeverRunsOnReplica() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "test.plist")
        let suite = "Reminders." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let origin = ReminderStore(defaults: defaults, file: url)
        let chat = UUID()
        let first = Date(timeIntervalSince1970: ceil(Date().timeIntervalSince1970) + 60)
        var record = NoikosReminder(title: "полить цветы", due: first)
        record.cadence = .daily
        record.timeZoneID = "GMT"
        try origin.save(record, chatID: chat, prepared: "Как там фикус?")
        let nextWeek = first.addingTimeInterval(86400 * 7)
        origin.collectDue(at: nextWeek)
        let event = try XCTUnwrap(origin.pending(in: chat))
        XCTAssertEqual(event.date, nextWeek)
        XCTAssertTrue(try origin.claim(event))
        XCTAssertFalse(try origin.claim(event))
        let restored = ReminderStore(defaults: defaults, file: url)
        restored.collectDue(at: nextWeek)
        let pending = try XCTUnwrap(restored.pending(in: chat))
        XCTAssertTrue(pending.attempted)
        XCTAssertEqual(pending.prepared, "Как там фикус?")
        XCTAssertFalse(try restored.claim(pending))
        let destination = try store()
        try destination.applySynchronized(restored.synchronizedRecords())
        destination.collectDue(at: nextWeek)
        XCTAssertNil(destination.pending(in: chat))
        XCTAssertNil(destination.chatID(for: record.id))
        XCTAssertEqual(destination.preparedLine(for: record.id), "Как там фикус?")
        try restored.delivered(pending)
        restored.collectDue(at: nextWeek)
        XCTAssertNil(restored.pending(in: chat))
        restored.collectDue(at: nextWeek.addingTimeInterval(86400))
        XCTAssertFalse(try XCTUnwrap(restored.pending(in: chat)).attempted)
        restored.detach(chatID: chat)
        XCTAssertNil(restored.pending(in: chat))
        XCTAssertEqual(restored.items.count, 1)
    }

    @MainActor func testPauseSnoozeDeleteAndStaleWrite() throws {
        let reminders = try store()
        var item = NoikosReminder(title: "перерыв", due: Date().addingTimeInterval(90))
        item.cadence = .daily
        try reminders.save(item, chatID: UUID(), prepared: "Глазам тоже нужен отдых")
        let original = try reminders.find(item.id)
        try reminders.snooze(item.id, minutes: 10)
        let snoozed = try reminders.find(item.id)
        XCTAssertEqual(snoozed.nextFire(after: Date()), snoozed.snoozedUntil)
        XCTAssertThrowsError(try reminders.save(original))
        try reminders.pause(item.id, paused: true)
        XCTAssertNil(try reminders.find(item.id).nextFire(after: Date()))
        try reminders.pause(item.id, paused: false)
        XCTAssertNotNil(try reminders.find(item.id).nextFire(after: Date()))
        try reminders.finishOccurrence(item.id, at: try XCTUnwrap(snoozed.snoozedUntil))
        XCTAssertGreaterThan(try XCTUnwrap(try reminders.find(item.id).nextFire(after: Date())), Date().addingTimeInterval(3600))
        var changed = try reminders.find(item.id)
        changed.title = "забрать заказ"
        try reminders.save(changed)
        XCTAssertNil(reminders.preparedLine(for: item.id))
        try reminders.remove(item.id)
        XCTAssertThrowsError(try reminders.save(changed))
        let deleted = try reminders.synchronizedRecords()
        XCTAssertTrue(deleted[0].title.isEmpty)
        XCTAssertTrue(deleted[0].deleted)
        XCTAssertEqual(try ReminderStore.merge([original], deleted), deleted)
    }

    @MainActor func testNotificationPlanHonorsFutureStartAndReservesEarliestSlots() throws {
        let now = Date()
        let first = Date(timeIntervalSince1970: ceil(now.timeIntervalSince1970) + 120)
        var weekdays = NoikosReminder(title: "будни", due: first.addingTimeInterval(-8 * 86400))
        weekdays.timeZoneID = "GMT"
        weekdays.cadence = .weekdays
        var delayed = NoikosReminder(title: "со следующей недели", due: first.addingTimeInterval(7 * 86400))
        delayed.timeZoneID = "GMT"
        delayed.cadence = .daily
        let one = NoikosReminder(title: "разовое", due: first.addingTimeInterval(-30))
        let plan = ReminderAlarm.plan([weekdays, delayed, one], after: now, capacity: 18)
        XCTAssertEqual(plan.alarms.count, 18)
        XCTAssertEqual(Set(plan.alarms.map(\.id)).count, 18)
        XCTAssertEqual(plan.alarms.filter(\.trigger.repeats).count, 5)
        for alarm in plan.alarms {
            XCTAssertEqual(try XCTUnwrap(alarm.trigger.nextTriggerDate()).timeIntervalSince1970,
                           alarm.time.timeIntervalSince1970, accuracy: 1)
            if alarm.record.id == delayed.id { XCTAssertGreaterThanOrEqual(alarm.time, try XCTUnwrap(delayed.due)) }
        }
        let short = ReminderAlarm.plan([weekdays, delayed, one], after: now, capacity: 1)
        XCTAssertTrue(short.limited)
        XCTAssertEqual(short.alarms.first?.record.id, one.id)
    }

    @MainActor func testReminderPromptsAvoidParrotingAndUnrelatedHistory() throws {
        let item = NoikosReminder(title: "Перезвонить маме")
        XCTAssertNil(ReminderComment.line("«Перезвонить маме»!", for: item))
        XCTAssertNil(ReminderComment.line("Напоминаю, перезвонить маме.", for: item))
        XCTAssertNotNil(ReminderComment.line("Заодно спроси, как прошла поездка.", for: item))
        let event = ReminderStore.Event(record: item, date: Date(), chatID: UUID(), prepared: nil, attempted: false)
        let history = (0...3).flatMap { n in
            [ChatItem(user: true, text: "Запрос №\(n)"), ChatItem(user: false, text: "Ответ №\(n)")]
        }
        let prompt = ReminderComment.prompt(event, role: "Дружелюбно.", recent: history)
        XCTAssertEqual(prompt.map(\.role), ["system", "user", "assistant", "user", "assistant", "user"])
        XCTAssertTrue(prompt.first?.text.contains("Дружелюбно.") == true)
        XCTAssertFalse(prompt.contains { $0.text.contains("№1") })
        XCTAssertTrue(prompt.last?.text.contains(item.title) == true)
    }
}

extension ReminderTests {
    @MainActor func testReminderDueAppendsOneSpokenReplyAndContextOnlyInOriginalChat() async throws {
        let bundle = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Vendor/Noikos/Skills/Bundled")
        let fixture = try ChatFixture(bundle: bundle)
        defer { fixture.close() }
        try await fixture.withModel()
        let speaker = "У кота, кажется, уже готова миска."
        let engine = ScriptedEngine([
            { _, tools in
                XCTAssertEqual(tools.map(\.name).filter { $0.hasPrefix("reminder_") }, ["reminder_add"])
                return Reply(text: "", calls: [ToolCall(name: "reminder_add", arguments: [
                    "title": "Покормить кота", "after_minutes": 5, "comment": "Кто-то проголодался!",
                    "notes": "У него есть паштет."
                ])])
            },
            { messages, _ in
                XCTAssertTrue(messages.contains { $0.role == "tool" && $0.text.contains("noikos") })
                return Reply(text: "Договорились.")
            },
            { messages, tools in
                XCTAssertTrue(tools.isEmpty)
                XCTAssertTrue(messages.last?.text.contains("паштет") == true)
                XCTAssertTrue(messages.contains { $0.text == "Договорились." })
                return Reply(text: speaker)
            },
            { messages, _ in
                XCTAssertTrue(messages.contains { $0.role == "assistant" && $0.text == speaker })
                XCTAssertEqual(messages.filter { $0.text.contains("[Сработало напоминание Noikos]") }.count, 1)
                return Reply(text: "Про кота.")
            }
        ])
        let chat = fixture.session(engine)
        let id = UUID()
        chat.bindFolder(to: id, defaults: fixture.defaults)
        let controller = ReminderConversation()
        var spoken = [String]()
        controller.speak = { spoken.append($0) }
        let store = fixture.hub.reminders
        store.speechEnabled = true
        chat.toolsEnabled = true
        defer { chat.stop() }
        chat.draft = "Через пять минут напомни покормить кота"
        chat.send()
        try await fixture.wait { !chat.busy || chat.approval != nil }
        XCTAssertTrue(try XCTUnwrap(chat.approval).detail.contains("Noikos"))
        XCTAssertTrue(store.items.isEmpty)
        chat.answer(true)
        try await fixture.wait { !chat.busy }
        let item = try XCTUnwrap(store.items.first)
        XCTAssertEqual(chat.items.last?.reminderReceipts?.first?.id, item.id.uuidString)
        let other = fixture.session(engine, history: "other")
        other.bindFolder(to: UUID(), defaults: fixture.defaults)
        controller.bind(other)
        let date = try XCTUnwrap(item.due)
        store.collectDue(at: date)
        XCTAssertTrue(other.items.isEmpty)
        // Another chat is selected. Speak only the pre-approved line, then
        // generate the conversational reply silently when its chat is opened.
        XCTAssertEqual(spoken, ["Кто-то проголодался!"])
        XCTAssertEqual(chat.items.count, 2)
        chat.draft = "Мой черновик"
        controller.bind(chat)
        store.collectDue(at: date)
        try await fixture.wait { store.pending(in: id) == nil }
        XCTAssertEqual(spoken, ["Кто-то проголодался!"])
        XCTAssertEqual(chat.items.count, 4)
        XCTAssertEqual(chat.items[2].reminderSignal, date)
        XCTAssertEqual(chat.items[2].reminderID, item.id)
        XCTAssertEqual(chat.items[3].text, speaker)
        XCTAssertEqual(chat.draft, "Мой черновик")
        controller.bind(nil)
        let reloaded = fixture.session(engine)
        reloaded.bindFolder(to: id, defaults: fixture.defaults)
        controller.bind(reloaded)
        store.collectDue(at: date)
        XCTAssertEqual(reloaded.items.last?.text, speaker)
        XCTAssertEqual(reloaded.items.count, 4)
        reloaded.draft = "Это ты про кого?"
        reloaded.send()
        try await fixture.wait { !reloaded.busy || reloaded.approval != nil }
        XCTAssertEqual(reloaded.items.last?.text, "Про кота.")
        XCTAssertEqual(spoken, ["Кто-то проголодался!"])
        XCTAssertTrue(other.items.isEmpty)
    }
}

extension ReminderTests {
    @MainActor func testOldChatRestoresOnlyBundledRemindersAndCreatesByVoice() async throws {
        let bundle = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Vendor/Noikos/Skills/Bundled")
        let fixture = try ChatFixture(bundle: bundle)
        defer { fixture.close() }
        try await fixture.withModel()
        let engine = ScriptedEngine([
            { _, _ in Reply(text: "Старый ответ.") },
            { messages, tools in
                XCTAssertTrue(messages.contains { $0.text.contains("Старый ответ.") })
                XCTAssertEqual(tools.map(\.name).filter { $0.hasPrefix("reminder_") }, ["reminder_add"])
                return Reply(text: "", calls: [.init(name: "reminder_add", arguments: [
                    "title": "Позвонить", "after_minutes": 5, "comment": "Самое время набрать номер."
                ])])
            },
            { messages, _ in
                XCTAssertTrue(messages.contains { $0.role == "tool" && $0.text.contains("noikos") })
                return Reply(text: "В Noikos, через пять минут.")
            },
            { _, tools in
                XCTAssertEqual(tools.filter { $0.name == "reminder_add" }.count, 1)
                return Reply(text: "После перезапуска.")
            }
        ])
        let first = fixture.session(engine)
        first.draft = "Старый вопрос"
        first.send()
        try await fixture.wait { !first.busy }
        await first.saveForBackground()
        let store = ChatStore(directory: fixture.root.appending(path: "chat"))
        var history = try XCTUnwrap(store.load())
        let old = try XCTUnwrap(history.configuration)
        let reminder = try XCTUnwrap(old.skills["reminders"])
        history.configuration?.skills["reminders"] = .init(instructions: "Apple only", textOnlyInstructions: nil,
            definition: "4d5bf942520254d9bb76f295eb5163a34cf372489f792b69442a1b84ef443092", templateDigest: nil)
        history.configuration?.skills["weather"] = nil
        let saved = history
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            store.save(saved, changedFrom: saved.items.count) { continuation.resume(with: $0) }
        }
        let chat = fixture.session(engine)
        let id = UUID()
        chat.bindFolder(to: id, defaults: fixture.defaults)
        defer { chat.stop() }
        XCTAssertEqual(chat.configuration?.skills["reminders"]?.definition, reminder.definition)
        XCTAssertEqual(chat.configuration?.skills["reminders"]?.instructions, reminder.instructions)
        XCTAssertNil(chat.configuration?.skills["weather"])
        XCTAssertEqual(chat.configuration?.role, old.role)
        XCTAssertEqual(chat.configuration?.voiceSources, old.voiceSources)
        chat.send(spokenText: "Напомни позвонить через пять минут", voiceSources: VoiceSources())
        try await fixture.wait { !chat.busy || chat.approval != nil }
        XCTAssertNil(chat.approval)
        let item = try XCTUnwrap(fixture.hub.reminders.items.first)
        XCTAssertEqual(chat.items.last?.reminderReceipts?.first?.id, item.id.uuidString)
        XCTAssertEqual(chat.items.last?.reminderReceipts?.first?.target, .noikos)
        XCTAssertEqual(chat.items.last?.text, "В Noikos, через пять минут.")
        await chat.saveForBackground()
        let reopened = fixture.session(engine)
        reopened.draft = "Проверка"
        reopened.send()
        try await fixture.wait { !reopened.busy }
        XCTAssertEqual(reopened.items.count, 6)
        XCTAssertEqual(fixture.hub.reminders.items.count, 1)
        fixture.hub.reminders.collectDue(at: try XCTUnwrap(item.due))
        XCTAssertEqual(fixture.hub.reminders.pending(in: id)?.record.id, item.id)
        XCTAssertNil(fixture.skills.upgradedReminders(nil))
        XCTAssertNil(fixture.skills.upgradedReminders(reminder))
    }

    @MainActor func testSpokenReminderAfterOpeningTheSkillDoesNotNeedATap() async throws {
        let bundle = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Vendor/Noikos/Skills/Bundled")
        let fixture = try ChatFixture(bundle: bundle)
        defer { fixture.close() }
        try await fixture.withModel()
        var sources = VoiceSources()
        sources.skills = true
        sources.save(to: fixture.defaults)
        let engine = ScriptedEngine([
            { _, tools in
                XCTAssertTrue(tools.contains { $0.name == SkillLibrary.activationName })
                return Reply(text: "", calls: [.init(name: SkillLibrary.activationName, arguments: ["name": "reminders"])])
            },
            { _, tools in
                XCTAssertTrue(tools.contains { $0.name == "reminder_list" })
                XCTAssertFalse(tools.contains { $0.name == "reminder_edit" })
                return Reply(text: "", calls: [.init(name: "reminder_add", arguments: ["title": "Сделать чай", "after_minutes": 5])])
            },
            { _, _ in Reply(text: "Записано.") }
        ])
        let chat = fixture.session(engine)
        defer { chat.stop() }
        chat.send(spokenText: "Напомни сделать чай через пять минут", voiceSources: sources)
        try await fixture.wait { !chat.busy || chat.approval != nil }
        XCTAssertNil(chat.approval)
        XCTAssertEqual(chat.items.last?.activities.map(\.failed), [false, false])
        XCTAssertEqual(fixture.hub.reminders.items.map(\.title), ["Сделать чай"])
        sources.reminders = false
        XCTAssertTrue(sources.excludes(try XCTUnwrap(fixture.skills.enabledSkills.first { $0.id == "reminders" })))
    }

    @MainActor func testLiveReminderUsesStoreAndRechecksAccessAndSchema() async throws {
        let bundle = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Vendor/Noikos/Skills/Bundled")
        let fixture = try ChatFixture(bundle: bundle)
        defer { fixture.close() }
        let chat = fixture.session(ScriptedEngine([]))
        let invoke = try XCTUnwrap(chat.liveReminderHandler())
        let malformed = await invoke("bad", #"{"title":"Test","target":"elsewhere"}"#)
        XCTAssertTrue(malformed.contains("error"))
        XCTAssertTrue(fixture.hub.reminders.items.isEmpty)
        fixture.hub.reminders.defaultDestination = .apple
        let valid = #"{"title":"Перерыв","target":"noikos","after_minutes":10}"#
        let result = await invoke("ok", valid)
        XCTAssertTrue(result.contains("noikos"))
        XCTAssertEqual(fixture.hub.reminders.items.map(\.title), ["Перерыв"])
        var options = VoiceSources()
        options.reminders = false
        options.save(to: fixture.defaults)
        XCTAssertNil(chat.liveReminderHandler())
        let unavailable = await invoke("off", valid)
        XCTAssertTrue(unavailable.contains("error"))
        XCTAssertEqual(fixture.hub.reminders.items.count, 1)
        options.reminders = true
        options.save(to: fixture.defaults)
        fixture.skills.setEnabled(false, for: "reminders")
        XCTAssertNil(chat.liveReminderHandler())
        fixture.skills.setEnabled(true, for: "reminders")
        chat.toolsEnabled = false
        XCTAssertNil(chat.liveReminderHandler())
    }
}

extension ReminderTests {
    @MainActor func testUndoUsesOneActualReceiptSurvivesReloadAndPropagatesDeletion() async throws {
        let suite = "Reminders." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let tools = ReminderSkillTools(defaults: defaults)
        let chat = UUID()
        let args: [String: Any] = ["title": "Одинаково", "after_minutes": 10, "target": "noikos"]
        let first = try await tools.save(isNew: true, args: args, chatID: chat)
        let second = try await tools.save(isNew: true, args: args, chatID: chat)
        let before = try tools.store.synchronizedRecords()
        let receipt = try XCTUnwrap(second.reminder)
        let id = try XCTUnwrap(UUID(uuidString: receipt.id))
        XCTAssertEqual(receipt.operation, .created)
        var reply = ChatItem(user: false)
        reply.reminderReceipts = [try XCTUnwrap(first.reminder), receipt]
        let request = ChatItem(user: true, text: "Два напоминания")
        let data = try JSONEncoder().encode([request, reply])
        var pairs = try JSONDecoder().decode([ChatItem].self, from: data)
        let restored = ReminderSkillTools(defaults: defaults)
        func latest() -> ReminderReceipt? {
            restored.recentCreation(in: pairs, since: 0, answering: false, chatID: chat)
        }
        XCTAssertEqual(latest(), receipt)
        XCTAssertNil(restored.recentCreation(in: pairs, since: 2, answering: false, chatID: chat))
        XCTAssertNil(restored.recentCreation(in: pairs, since: 0, answering: false, chatID: UUID()))
        XCTAssertThrowsError(try restored.undo(receipt, chatID: UUID()))
        XCTAssertEqual(restored.store.items.count, 2)
        restored.store.collectDue(at: try XCTUnwrap(restored.store.find(id).due))
        let cancelled = try restored.undo(XCTUnwrap(latest()), chatID: chat)
        XCTAssertEqual(cancelled.reminder?.operation, .undone)
        XCTAssertEqual(cancelled.reminder?.id, receipt.id)
        XCTAssertTrue(cancelled.text.contains(#""undone":true"#))
        XCTAssertNil(restored.store.chatID(for: id))
        XCTAssertNil(latest())
        XCTAssertThrowsError(try restored.undo(receipt, chatID: chat))
        var undoReply = ChatItem(user: false)
        undoReply.reminderReceipts = [try XCTUnwrap(cancelled.reminder)]
        pairs += [ChatItem(user: true), undoReply]
        XCTAssertNil(latest())
        let after = try ReminderSkillTools(defaults: defaults).store.synchronizedRecords()
        let merged = try ReminderStore.merge(before, after)
        XCTAssertEqual(merged.filter(\.deleted).map(\.id), [id])
        XCTAssertEqual(merged.filter { !$0.deleted }.map(\.id.uuidString), [first.reminder?.id])
    }

    @MainActor func testUndoCountsUserQuestionsOnlyAndNeverFallsThroughToOlderWrites() async throws {
        let suite = "Reminders." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let tools = ReminderSkillTools(defaults: defaults)
        let args: [String: Any] = ["title": "Зарядка", "after_minutes": 30, "target": "noikos"]
        let first = try await tools.save(isNew: true, args: args)
        let second = try await tools.save(isNew: true, args: args)
        var reply = ChatItem(user: false)
        let question = ChatItem(user: true)
        reply.reminderReceipts = [try XCTUnwrap(first.reminder)]
        var pairs = [question, reply]
        let receipt = try XCTUnwrap(second.reminder)
        let id = try XCTUnwrap(UUID(uuidString: receipt.id))
        reply.reminderReceipts = [receipt]
        pairs += [question, reply]
        let empty = ChatItem(user: false)
        func latest() -> ReminderReceipt? {
            tools.recentCreation(in: pairs + [question, empty], since: 0, answering: true, chatID: nil)
        }
        XCTAssertNil(tools.recentCreation(in: pairs, since: 0, answering: true, chatID: nil))
        var signal = question
        signal.reminderSignal = Date()
        pairs += [signal, empty]
        for _ in 1...4 { pairs += [question, empty] }
        XCTAssertEqual(latest(), receipt)
        pairs += [question, empty]
        XCTAssertNil(latest())
        pairs.removeLast(12)
        try tools.store.snooze(id, minutes: 25)
        XCTAssertNil(latest())
        XCTAssertThrowsError(try tools.undo(receipt, chatID: nil))
        let edited = try await tools.save(isNew: false, args: ["id": receipt.id, "title": "Позже"])
        XCTAssertEqual(edited.reminder?.operation, .edited)
        XCTAssertThrowsError(try tools.undo(XCTUnwrap(edited.reminder), chatID: nil))
        try tools.store.remove(id)
        XCTAssertNil(latest())
        XCTAssertEqual(tools.store.items.count, 1)
    }

    @MainActor func testLegacyUndoRequiresCompletedAddInsteadOfTextOrEdit() async throws {
        let suite = "Reminders." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let tools = ReminderSkillTools(defaults: defaults)
        let output = try await tools.save(isNew: true, args: ["title": "Перерыв", "target": "noikos"])
        var old = try XCTUnwrap(output.reminder)
        old.operation = nil
        old.modifiedAt = nil
        var reply = ChatItem(user: false, text: "reminder_add")
        reply.reminderReceipts = [old]
        func latest() -> ReminderReceipt? {
            tools.recentCreation(in: [ChatItem(user: true), reply], since: 0, answering: false, chatID: nil)
        }
        XCTAssertNil(latest())
        for name in ["reminder_edit", "reminder_add"] {
            let call = ToolCall(name: name, arguments: [:])
            reply.toolTurns = [Turn(role: "assistant", text: "", calls: [call]),
                               Turn(role: "tool", text: output.text, callID: call.id)]
            XCTAssertEqual(latest()?.id, name == "reminder_add" ? old.id : nil)
        }
    }
}

extension ReminderTests {
    @MainActor func testVoiceUndoRemovesOnlyTheLastReminderAndDisappearsAfterUse() async throws {
        let bundle = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Vendor/Noikos/Skills/Bundled")
        let fixture = try ChatFixture(bundle: bundle)
        defer { fixture.close() }
        try await fixture.withModel()
        let add: ScriptedEngine.Step = { _, _ in
            Reply(text: "", calls: [.init(name: "reminder_add", arguments: [
                "title": "Позвонить", "after_minutes": 5, "target": "noikos"
            ])])
        }
        let done: ScriptedEngine.Step = { _, tools in
            XCTAssertFalse(tools.contains { $0.name == "reminder_undo" })
            return Reply(text: "Записано.")
        }
        let engine = ScriptedEngine([add, done, add, done,
            { _, tools in
                let spec = try XCTUnwrap(tools.first { $0.name == "reminder_undo" })
                XCTAssertEqual(spec.schema["additionalProperties"] as? Bool, false)
                XCTAssertEqual((spec.schema["properties"] as? [String: Any])?.count, 0)
                return Reply(text: "", calls: [.init(name: spec.name, arguments: [:])])
            },
            { messages, tools in
                XCTAssertFalse(tools.contains { $0.name == "reminder_undo" })
                XCTAssertTrue(messages.contains { $0.role == "assistant" && $0.text.contains("Отменено только напоминание") })
                return Reply(text: "Другое напоминание осталось.")
            }
        ])
        let chat = fixture.session(engine)
        defer { chat.stop() }
        chat.bindFolder(to: UUID(), defaults: fixture.defaults)
        for text in ["Напомни позвонить", "И ещё одно", "Слушай, последнее уже ни к чему", "Что осталось?"] {
            chat.send(spokenText: text, voiceSources: VoiceSources())
            try await fixture.wait { !chat.busy || chat.approval != nil }
            XCTAssertNil(chat.approval)
            XCTAssertNil(chat.error)
        }
        let undoReply = try XCTUnwrap(chat.items.dropLast(2).last)
        XCTAssertEqual(undoReply.text, "Отменено только напоминание «Позвонить».")
        XCTAssertTrue(undoReply.toolTurns.last?.text.contains(#""undone":true"#) == true)
        let receipts = chat.items.flatMap { $0.reminderReceipts ?? [] }
        XCTAssertEqual(receipts.map(\.operation), [.created, .created, .undone])
        XCTAssertEqual(receipts.first?.id, fixture.hub.reminders.items.first?.id.uuidString)
        XCTAssertEqual(receipts.last?.id, receipts.dropFirst().first?.id)
        XCTAssertEqual(fixture.hub.reminders.items.count, 1)
        XCTAssertNil(chat.recentReminder)
    }

    @MainActor func testUndoRevalidatesAfterApprovalAndNeverDeletesAnEditedReminder() async throws {
        let bundle = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Vendor/Noikos/Skills/Bundled")
        let fixture = try ChatFixture(bundle: bundle)
        defer { fixture.close() }
        try await fixture.withModel()
        let engine = ScriptedEngine([
            { _, tools in
                XCTAssertFalse(tools.contains { $0.name == "reminder_undo" })
                return Reply(text: "", calls: [.init(name: "reminder_add", arguments: ["title": "Встреча", "after_minutes": 5])])
            },
            { _, _ in Reply(text: "Готово.") },
            { _, tools in
                XCTAssertTrue(tools.contains { $0.name == "reminder_undo" })
                return Reply(text: "", calls: [.init(name: "reminder_undo", arguments: [:])])
            },
            { messages, _ in
                XCTAssertTrue(messages.contains { $0.role == "tool" && $0.text.contains("error") })
                return Reply(text: "Уже изменилось.")
            }
        ])
        let chat = fixture.session(engine)
        defer { chat.stop() }
        chat.send(spokenText: "Напомни о встрече", voiceSources: VoiceSources())
        try await fixture.wait { !chat.busy || chat.approval != nil }
        let record = try XCTUnwrap(fixture.hub.reminders.items.first)
        chat.draft = "Давай без этого"
        chat.send()
        try await fixture.wait { chat.approval != nil || !chat.busy }
        let approval = try XCTUnwrap(chat.approval)
        XCTAssertTrue(approval.detail.contains("Встреча"))
        XCTAssertTrue(approval.detail.contains("Noikos"))
        try fixture.hub.reminders.snooze(record.id, minutes: 45)
        chat.answer(true)
        try await fixture.wait { !chat.busy }
        XCTAssertEqual(fixture.hub.reminders.items.first?.id, record.id)
        XCTAssertNotNil(chat.items.last?.reminderProblem)
        XCTAssertNil(chat.items.last?.reminderReceipts)
        XCTAssertNil(chat.recentReminder)
    }

    @MainActor func testLiveUndoOnlyUsesTheReceiptFromThisConnectionOnce() async throws {
        let bundle = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Vendor/Noikos/Skills/Bundled")
        let fixture = try ChatFixture(bundle: bundle)
        defer { fixture.close() }
        let chat = fixture.session(ScriptedEngine([]))
        let scope = LiveReminderReceipt()
        let create = try XCTUnwrap(chat.liveReminderHandler(in: scope))
        let undo = try XCTUnwrap(chat.liveReminderUndoHandler(in: scope))
        let other = try XCTUnwrap(chat.liveReminderUndoHandler(in: LiveReminderReceipt()))
        let args = #"{"title":"Чай","target":"noikos","after_minutes":5}"#
        _ = await create("1", args)
        let first = try XCTUnwrap(fixture.hub.reminders.items.first)
        _ = await create("2", args)
        let unavailable = await other()
        XCTAssertTrue(unavailable.contains("error"))
        XCTAssertEqual(fixture.hub.reminders.items.count, 2)
        let cancelled = await undo()
        XCTAssertTrue(cancelled.contains(#""undone":true"#))
        let repeated = await undo()
        XCTAssertTrue(repeated.contains("error"))
        XCTAssertEqual(fixture.hub.reminders.items, [first])
        _ = await create("3", args)
        chat.toolsEnabled = false
        let disabled = await undo()
        XCTAssertTrue(disabled.contains("error"))
        XCTAssertEqual(fixture.hub.reminders.items.count, 2)
    }
}
