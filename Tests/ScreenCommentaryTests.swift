import AppKit
import XCTest
@testable import SuperGemDesktop

private func observation(_ text: String, detail: String = "Цвет кнопки изменился", calls: [ToolCall] = []) throws -> Reply {
    let payload = try JSONSerialization.data(withJSONObject: ["event": "action", "detail": detail, "comment": text])
    return Reply(text: String(decoding: payload, as: UTF8.self), calls: calls, reasoning: "Private reasoning")
}

@MainActor
private final class ScreenClock {
    var now = Date(timeIntervalSince1970: 1000)
    var waits = [Double]()
    var count = 0
    var access = true
    var sessionActive = true
    var targetAvailable = true
    var suspended = false
    var idleSeconds: TimeInterval = 0
    var windowContext: String?
    var captures: [(ScreenScope, ScreenSnapshot.Purpose)] = []
    var payload = Data("Synthetic window contents".utf8)

    var environment: ScreenCommentary.Environment {
        .init(authorized: { self.access }, prepare: { scope in
            return { purpose in
                guard self.targetAvailable else { throw ScreenSnapshot.Skip.noWindow }
                let jpeg = self.payload
                self.captures.append((scope, purpose))
                self.count += 1
                while self.suspended { try? await Task.sleep(for: .milliseconds(5)); if Task.isCancelled { break } }
                return .init(jpeg: jpeg, accessValid: { self.sessionActive && self.access },
                             windowContext: self.windowContext)
            }
        }, now: { self.now }, idleSeconds: { self.idleSeconds }, sleep: { delay in
            self.waits.append(delay)
            let until = self.now.addingTimeInterval(delay)
            while self.now < until { try await Task.sleep(for: .milliseconds(5)) }
        })
    }

    func advance(_ seconds: Double) { now.addTimeInterval(seconds) }
}

@MainActor
private final class ScreenFixture {
    let data: ChatFixture
    let mic = TestMicrophone()
    let speaker = TestSpeaker()
    let clock = ScreenClock()
    let workspace: DesktopWorkspace
    let voice: VoiceDialogue
    var comments: ScreenCommentary { voice.screenComments }

    init(_ steps: [ScriptedEngine.Step], vision: Bool = true, engine: (any ChatInference)? = nil,
         decisions: [String] = []) async throws {
        let data = try ChatFixture()
        self.data = data
        try await data.withModel()
        if vision {
            let projector = data.root.appending(path: "Synthetic mmproj.gguf")
            try modelFixture(strings: ["general.architecture": "clip", "general.name": "Fixture",
                                       "clip.vision.projector_type": "qwen3vl_merger"],
                             integers: ["clip.has_vision_encoder": 1]).write(to: projector)
            try await data.models.setProjector(projector, for: XCTUnwrap(data.models.current))
            XCTAssertTrue(data.models.capabilities.vision)
        }
        workspace = data.workspace(engine ?? ScriptedEngine(steps, decisions: decisions))
        voice = VoiceDialogue(input: mic, output: speaker, defaults: data.defaults, screenEnvironment: clock.environment)
        comments.companionVisible = true
    }

    func enable() {
        comments.update {
            $0.enabled = true
            $0.minimum = 15
            $0.maximum = 15
            $0.prompt = "Приватная тестовая инструкция"
        }
    }

    func ask(_ question: String = "Вопрос", mode: VoiceDialogue.Activation = .shortcut) async throws {
        voice.begin(in: workspace, activation: mode)
        try await data.wait { self.mic.recording }
        voice.finishPhrase()
        mic.events.last?(.final(question))
        try await data.wait { !self.voice.active }
    }

    func close() { voice.end(); data.close() }

    func controller(dialogue: VoiceDialogue? = nil) -> ApplicationController {
        _ = NSApplication.shared
        data.defaults.set(true, forKey: "companion.enabled")
        return ApplicationController(workspace: workspace, dialogue: dialogue ?? voice, companion: DesktopCompanion(defaults: data.defaults))
    }
}

@MainActor
final class ScreenCommentaryTests: XCTestCase {
    private let screenTitle = "Комментарии к экрану"

    func testPromptDefaultMigrationResetAndCustomInstructionPersistence() throws {
        let data = try ChatFixture()
        defer { data.close() }
        let clock = ScreenClock()
        func load() -> ScreenCommentary { ScreenCommentary(defaults: data.defaults, environment: clock.environment) }
        let original = load()
        XCTAssertFalse(original.enabled)
        let standard = ScreenCommentSettings.standardPrompt
        XCTAssertTrue(standard.contains("при необходимости комментируй"))
        XCTAssertEqual(original.settings.prompt, standard)
        let key = "companion.screenComments"
        let legacy = Data("""
        {
          "enabled": true,
          "requestsOnly": true,
          "duration": 90,
          "minimum": 30,
          "maximum": 60,
          "prompt": "Опирайся на то, что мы обсуждали. Замечай детали, которые помогают с моей задачей. Если нечего добавить, лучше промолчи."
        }
        """.utf8)
        data.defaults.set(legacy, forKey: key)
        let updated = load()
        XCTAssertEqual(updated.settings.prompt, standard)
        XCTAssertTrue(updated.enabled)
        XCTAssertEqual(updated.settings.requestsOnly, true)
        XCTAssertEqual(updated.settings.minimum, 30)
        XCTAssertEqual(updated.settings.maximum, 60)
        let migrated = try XCTUnwrap(data.defaults.data(forKey: key))
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: migrated) as? [String: Any])
        XCTAssertNil(fields["duration"])
        updated.update { $0.prompt = "Только если вижу ошибку." }
        let custom = load()
        XCTAssertEqual(custom.settings.prompt, "Только если вижу ошибку.")
        custom.update { $0.prompt = " \n " }
        XCTAssertEqual(load().settings.effectivePrompt, standard)
        custom.update { $0.prompt = standard }
        XCTAssertEqual(load().settings.prompt, standard)
        XCTAssertEqual(clock.count, 0)
    }

    private func select(_ title: String, in menu: NSMenu) throws {
        let item = try XCTUnwrap(menu.item(withTitle: title))
        XCTAssertNotNil(item.action)
        menu.performActionForItem(at: menu.index(of: item))
    }

    func testStatusAndApplicationMenusShareShortcutsAndTargets() async throws {
        let f = try await ScreenFixture([])
        defer { f.close() }
        let app = f.controller()
        let commands = app.makeMenu().items.compactMap(\.submenu).flatMap(\.items)
        let status = app.statusMenu()
        for key in [",", "n", "q"] {
            let item = try XCTUnwrap(commands.first { $0.keyEquivalent == key })
            let other = try XCTUnwrap(status.items.first { $0.keyEquivalent == key })
            XCTAssertEqual(item.title, other.title)
            XCTAssertNotNil(item.action)
            XCTAssertEqual(item.action, other.action)
            XCTAssertTrue(item.target === app && other.target === app)
        }
        XCTAssertFalse(app.handleMenuShortcut("v"))
    }

    func testMenuSettingsAndRestoredPreferencesShareOneSwitch() async throws {
        let f = try await ScreenFixture([])
        defer { f.close() }
        let app = f.controller()
        f.comments.update { $0.requestsOnly = true; $0.prompt = "Моя инструкция" }
        let disabled = app.statusMenu()
        XCTAssertEqual(disabled.item(withTitle: screenTitle)?.state, .off)
        try select(screenTitle, in: disabled)
        XCTAssertTrue(f.comments.enabled)
        XCTAssertTrue(f.comments.settings.enabled)
        let restored = ScreenCommentary(defaults: f.data.defaults, environment: f.clock.environment)
        XCTAssertTrue(restored.enabled)
        XCTAssertEqual(restored.settings.requestsOnly, true)
        XCTAssertEqual(restored.state, .off)
        let petMenu = NSMenu()
        app.addConversationControls(to: petMenu)
        XCTAssertEqual(petMenu.item(withTitle: screenTitle)?.state, .on)
        XCTAssertEqual(petMenu.item(withTitle: screenTitle)?.subtitle, "Только по просьбе")
        try select(screenTitle, in: petMenu)
        XCTAssertFalse(f.comments.enabled)
        XCTAssertFalse(ScreenCommentary(defaults: f.data.defaults, environment: f.clock.environment).enabled)
        f.comments.enabled = true
        XCTAssertEqual(app.statusMenu().item(withTitle: screenTitle)?.state, .on)
        try select(screenTitle, in: disabled)
        XCTAssertTrue(f.comments.enabled, "An old unchecked menu item must still request enable")
        try select(screenTitle, in: app.statusMenu())
        XCTAssertFalse(f.comments.enabled)
        XCTAssertEqual(f.comments.settings.prompt, "Моя инструкция")
        XCTAssertEqual(f.comments.settings.requestsOnly, true)
        XCTAssertTrue(app.companion.enabled)
        XCTAssertTrue(f.mic.events.isEmpty && f.clock.waits.isEmpty)
        XCTAssertEqual(f.clock.count, 0)
    }

    func testClickThroughMenuFollowsVisibilityAndSharedPreference() async throws {
        let f = try await ScreenFixture([])
        defer { f.close() }
        let app = f.controller()
        let title = "Пропускать клики"
        let initial = app.statusMenu()
        XCTAssertEqual(initial.item(withTitle: title)?.state, .off)
        try select(title, in: initial)
        XCTAssertTrue(app.companion.clickThrough)
        XCTAssertTrue(DesktopCompanion(defaults: f.data.defaults).clickThrough)
        try select(title, in: initial)
        XCTAssertTrue(app.companion.clickThrough)
        XCTAssertEqual(app.statusMenu().item(withTitle: title)?.state, .on)
        try select(title, in: app.statusMenu())
        XCTAssertFalse(app.companion.clickThrough)
        let petMenu = NSMenu()
        app.addConversationControls(to: petMenu)
        try select(title, in: petMenu)
        XCTAssertTrue(app.companion.clickThrough)
        app.companion.clickThrough = false
        XCTAssertEqual(app.statusMenu().item(withTitle: title)?.state, .off)
        try select("Показывать персонажа", in: app.statusMenu())
        XCTAssertNil(app.statusMenu().item(withTitle: title))
        try select(title, in: initial)
        XCTAssertFalse(DesktopCompanion(defaults: f.data.defaults).clickThrough)
        XCTAssertTrue(f.mic.events.isEmpty)
        XCTAssertEqual(f.clock.count, 0)
    }

    func testRelaunchWaitsForLocalVisionAndAllowsTwoCommentsBeforeFirstQuestion() async throws {
        let first = "На соседней улице есть парковка."
        let second = "До последнего поезда осталось пять минут."
        let f = try await ScreenFixture([
            { turns, _ in
                XCTAssertEqual(turns.map(\.role), ["system", "user"])
                return try observation(first)
            },
            { turns, _ in
                XCTAssertEqual(turns.map(\.role), ["system", "user"])
                XCTAssertTrue(turns.last?.text.contains(first) == true)
                XCTAssertEqual(turns.last?.images, [Data([2])])
                return try observation(second, detail: "Отправление в 22:15")
            },
            { turns, _ in
                let context = turns.filter { $0.role != "system" }
                XCTAssertEqual(context.map(\.role), ["user", "assistant", "user", "assistant", "user"])
                XCTAssertEqual(context.filter { $0.role == "assistant" }.map(\.text), [first, second])
                XCTAssertTrue(turns.allSatisfy { $0.images.isEmpty && !$0.text.contains("Приватная тестовая инструкция") })
                return Reply(text: "С первой платформы.")
            }
        ])
        defer { f.close() }
        f.enable()
        let restored = VoiceDialogue(input: f.mic, output: f.speaker, defaults: f.data.defaults,
                                     screenEnvironment: f.clock.environment)
        defer { restored.end() }
        f.data.models.refreshDirectories()
        XCTAssertTrue(f.data.models.checkingModel)
        let app = f.controller(dialogue: restored)
        XCTAssertNil(restored.screenComments.nextCheck)
        XCTAssertEqual(app.statusMenu().item(withTitle: screenTitle)?.subtitle, "Проверяю поддержку изображений…")
        try await f.data.wait { f.clock.waits.count == 1 }
        XCTAssertEqual(restored.screenComments.nextCheck, f.clock.now.addingTimeInterval(15))
        XCTAssertTrue(app.statusMenu().item(withTitle: screenTitle)?.subtitle?.hasPrefix("Проверю экран в ") == true)
        XCTAssertEqual(f.clock.count, 0)
        f.clock.advance(15)
        try await f.data.wait { f.clock.waits.count == 2 }
        f.clock.payload = Data([2])
        f.clock.advance(15)
        try await f.data.wait { f.clock.waits.count == 3 }
        XCTAssertEqual(restored.screenComments.nextCheck, f.clock.now.addingTimeInterval(15))
        XCTAssertEqual(f.speaker.replies, [first, second])
        XCTAssertEqual(f.workspace.chat.messages.map(\.text), [first, second])
        XCTAssertEqual(f.clock.count, 2)
        XCTAssertTrue(f.mic.events.isEmpty)
        f.workspace.chat.toolsEnabled = false
        f.workspace.chat.draft = "С какой платформы?"
        f.workspace.submit()
        try await f.data.wait { !f.workspace.chat.busy && restored.screenComments.state == .waiting }
        XCTAssertEqual(f.workspace.chat.messages.last?.text, "С первой платформы.")
    }

    func testRelaunchHonorsRequestsOnlyAndWaitsForScreenAvailability() async throws {
        let f = try await ScreenFixture([])
        defer { f.close() }
        f.enable()
        f.comments.update { $0.requestsOnly = true }
        let app = f.controller()
        XCTAssertEqual(app.statusMenu().item(withTitle: screenTitle)?.subtitle, "Только по просьбе")
        XCTAssertNil(f.comments.nextCheck)
        f.data.models.refreshDirectories()
        f.comments.update { $0.requestsOnly = false }
        XCTAssertTrue(f.data.models.checkingModel)
        f.comments.canObserve = false
        try await f.data.wait { !f.data.models.checkingModel && !f.data.models.scanningFolder }
        await Task.yield()
        XCTAssertTrue(f.comments.enabled)
        XCTAssertNil(f.comments.nextCheck)
        XCTAssertTrue(f.clock.waits.isEmpty)
        XCTAssertEqual(f.clock.count, 0)
        f.comments.canObserve = true
        try await f.data.wait { f.clock.waits.count == 1 }
        XCTAssertEqual(f.comments.nextCheck, f.clock.now.addingTimeInterval(15))
    }

    func testMenuStartsEmptyChatAndContinuesPastTenMinutes() async throws {
        let f = try await ScreenFixture([
            { turns, tools in
                XCTAssertTrue(tools.isEmpty)
                XCTAssertEqual(turns.last?.images.count, 1)
                return try observation("Можно сократить путь через парк.")
            },
            { turns, _ in
                XCTAssertTrue(turns.last?.text.contains("Можно сократить путь через парк.") == true)
                return Reply(text: "[SKIP]")
            }
        ])
        defer { f.close() }
        let app = f.controller()
        f.comments.update { $0.minimum = 600; $0.maximum = 600 }
        try select(screenTitle, in: app.statusMenu())
        XCTAssertEqual(f.comments.nextCheck, f.clock.now.addingTimeInterval(600))
        XCTAssertTrue(f.workspace.chat.items.isEmpty)
        XCTAssertEqual(f.clock.count, 0)
        try await f.data.wait { f.clock.waits.count == 1 }
        f.clock.advance(600)
        try await f.data.wait { f.clock.waits.count == 2 }
        XCTAssertEqual(f.speaker.replies, ["Можно сократить путь через парк."])
        XCTAssertTrue(f.workspace.chat.messages.first?.screenComment == true)
        XCTAssertEqual(f.workspace.conversations.count, 1)
        XCTAssertEqual(f.comments.nextCheck, f.clock.now.addingTimeInterval(600))
        f.clock.payload = Data("Updated window contents".utf8)
        f.clock.advance(600)
        try await f.data.wait { f.clock.waits.count == 3 }
        XCTAssertEqual(f.clock.count, 2)
        XCTAssertTrue(f.comments.lastCheck?.contains("Модель решила промолчать") == true)
        XCTAssertTrue(f.mic.events.isEmpty)
        XCTAssertEqual(f.comments.nextCheck, f.clock.now.addingTimeInterval(600))
    }

    func testQuietEventsDoNotEnterChatOrBlockTheNextRequestedEvent() async throws {
        let f = try await ScreenFixture([
            { turns, _ in
                let instructions = try XCTUnwrap(turns.first?.text)
                for event in ScreenCommentDefaults.current.automatic.events {
                    XCTAssertTrue(instructions.contains(event.instruction))
                }
                return Reply(text: #"{"event":"routine","detail":"Страница 7","comment":"Идёт экспорт."}"#)
            },
            { _, _ in Reply(text: #"{"event":"known"}"#) },
            { _, _ in Reply(text: #"{"event":"requested","detail":"Файл готов","comment":"Экспорт завершён."}"#) }
        ])
        defer { f.close() }
        let app = f.controller()
        f.comments.update { $0.minimum = 15; $0.maximum = 15 }
        try select(screenTitle, in: app.statusMenu())
        try await f.data.wait { f.clock.waits.count == 1 }
        for index in 2...4 {
            XCTAssertTrue(f.workspace.chat.items.isEmpty)
            XCTAssertTrue(f.speaker.replies.isEmpty)
            f.clock.payload = Data("Frame \(index)".utf8)
            f.clock.advance(15)
            try await f.data.wait { f.clock.waits.count == index }
        }
        XCTAssertEqual(f.clock.count, 3)
        XCTAssertEqual(f.speaker.replies, ["Экспорт завершён."])
        XCTAssertEqual(f.workspace.chat.messages.map(\.text), ["Экспорт завершён."])
    }

    func testTemporaryErrorsCannotDisableTheNextCheck() async throws {
        let f = try await ScreenFixture([
            { _, _ in throw SuperGemError("Temporary failure") },
            { _, _ in throw SuperGemError("Temporary failure") },
            { _, _ in try observation("Вход перенесли на соседнюю улицу.") }
        ])
        defer { f.close() }
        let app = f.controller()
        f.enable()
        for i in 1...3 {
            try await f.data.wait { f.clock.waits.count == i }
            f.clock.advance(15)
            try await f.data.wait { f.clock.waits.count == i + 1 }
            XCTAssertEqual(f.comments.nextCheck, f.clock.now.addingTimeInterval(15))
        }
        XCTAssertEqual(f.speaker.replies, ["Вход перенесли на соседнюю улицу."])
        app.companion.enabled = false
        XCTAssertNil(f.comments.nextCheck)
        f.comments.companionVisible = true
        XCTAssertEqual(f.comments.nextCheck, f.clock.now.addingTimeInterval(15))
        f.comments.enabled = false
        f.comments.canObserve = false
        f.comments.canObserve = true
        XCTAssertNil(f.comments.nextCheck)
    }

    func testVoicePauseKeepsItsOwnDeadlineAcrossLaunchAndExplicitDisableClearsIt() async throws {
        let f = try await ScreenFixture([], decisions: ["PAUSE 3"])
        defer { f.close() }
        f.enable()
        try await f.ask("Дай сосредоточиться три минуты")
        let until = f.clock.now.addingTimeInterval(180)
        XCTAssertEqual(f.comments.pauseUntil, until)
        f.clock.advance(70)
        let voice = VoiceDialogue(input: f.mic, output: f.speaker, defaults: f.data.defaults,
                                  screenEnvironment: f.clock.environment)
        defer { voice.end() }
        let app = f.controller(dialogue: voice)
        XCTAssertEqual(voice.screenComments.pauseUntil, until)
        XCTAssertNil(voice.screenComments.nextCheck)
        try await f.data.wait { f.clock.waits.contains(110) }
        try select(screenTitle, in: app.statusMenu())
        XCTAssertNil(voice.screenComments.pauseUntil)
        let restored = ScreenCommentary(defaults: f.data.defaults, environment: f.clock.environment)
        XCTAssertNil(restored.pauseUntil)
        XCTAssertFalse(restored.enabled)
        try select(screenTitle, in: app.statusMenu())
        XCTAssertEqual(voice.screenComments.nextCheck, f.clock.now.addingTimeInterval(15))
    }

    func testTextReplyResetsTimerWithoutReplayingOldAlarmOrStartingMicrophone() async throws {
        let f = try await ScreenFixture([
            { _, _ in Reply(text: "Сверь время на билете.") },
            { messages, _ in
                XCTAssertTrue(messages.last?.text.contains("Сверь время на билете.") == true)
                return try observation("Пора выходить!", detail: "До отправления осталось 5 минут")
            }
        ])
        defer { f.close() }
        let app = f.controller()
        f.enable()
        try await f.data.wait { f.clock.waits.count == 1 }
        f.clock.advance(12)
        f.workspace.chat.draft = "Сколько у меня ещё времени?"
        XCTAssertEqual(f.comments.nextCheck, f.clock.now.addingTimeInterval(3))
        f.workspace.submit()
        XCTAssertNil(f.comments.nextCheck)
        try await f.data.wait { f.clock.waits.count == 2 }
        XCTAssertEqual(f.comments.nextCheck, f.clock.now.addingTimeInterval(15))
        XCTAssertTrue(app.statusMenu().item(withTitle: screenTitle)?.subtitle?.hasPrefix("Проверю экран в ") == true)
        f.clock.advance(15)
        try await f.data.wait { f.clock.waits.count == 3 }
        XCTAssertEqual(f.clock.count, 1)
        XCTAssertEqual(f.comments.nextCheck, f.clock.now.addingTimeInterval(15))
        XCTAssertEqual(f.speaker.replies, ["Пора выходить!"])
        XCTAssertTrue(f.mic.events.isEmpty)
    }

    func testNewWindowDoesNotResetCheckAndNextCaptureContainsOnlyNewPixels() async throws {
        let first = Data([1]), second = Data([2])
        let f = try await ScreenFixture([
            { turns, _ in
                XCTAssertEqual(turns.flatMap(\.images), [first])
                return Reply(text: "[SKIP]")
            },
            { turns, _ in
                XCTAssertEqual(turns.flatMap(\.images), [second])
                return try observation("Пришло время пересадки.")
            }
        ])
        f.clock.payload = first
        defer { f.close() }
        let app = f.controller()
        f.enable()
        try await f.data.wait { f.clock.waits.count == 1 }
        f.clock.suspended = true
        f.clock.advance(15)
        try await f.data.wait { f.clock.count == 1 }
        f.clock.advance(7)
        f.clock.payload = second
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didActivateApplicationNotification, object: nil)
        f.clock.suspended = false
        try await f.data.wait { f.clock.waits.count == 2 }
        XCTAssertTrue(f.workspace.chat.items.isEmpty)
        XCTAssertEqual(f.clock.waits, [15, 8])
        XCTAssertTrue(f.comments.lastCheck?.contains("Модель решила промолчать") == true)
        f.data.models.selectionChanged.send()
        f.data.models.localModelChanged.send()
        XCTAssertEqual(f.comments.nextCheck, f.clock.now.addingTimeInterval(8))
        f.clock.advance(8)
        try await f.data.wait { f.clock.waits.count == 3 }
        XCTAssertEqual(f.comments.nextCheck, f.clock.now.addingTimeInterval(15))
        XCTAssertEqual(f.speaker.replies, ["Пришло время пересадки."])
        XCTAssertEqual(f.clock.count, 2)
        XCTAssertEqual(f.clock.captures.map(\.0), [.display, .display])
        XCTAssertTrue(app.companion.enabled)
    }

    func testReconfiguringIntervalReplacesTimerAndChangingModelCancelsIt() async throws {
        let f = try await ScreenFixture([])
        defer { f.close() }
        let app = f.controller()
        f.enable()
        f.clock.advance(4)
        f.comments.update { $0.minimum = 20; $0.maximum = 20 }
        XCTAssertEqual(f.comments.nextCheck, f.clock.now.addingTimeInterval(20))
        f.data.models.selection = ""
        XCTAssertNil(f.comments.nextCheck)
        XCTAssertTrue(f.comments.enabled)
        XCTAssertEqual(app.statusMenu().item(withTitle: screenTitle)?.subtitle, "Нужна модель с изображениями")
        XCTAssertEqual(f.clock.count, 0)
    }

    func testMenuShowsPrerequisitesWithoutChangingUserChoice() async throws {
        let f = try await ScreenFixture([])
        defer { f.close() }
        let app = f.controller()
        f.clock.access = false
        try select(screenTitle, in: app.statusMenu())
        func check(_ expected: String) {
            let item = app.statusMenu().item(withTitle: screenTitle)
            XCTAssertEqual(item?.state, .on)
            XCTAssertEqual(item?.subtitle, expected)
        }
        check("Нет доступа к экрану")
        f.clock.access = true
        XCTAssertTrue(app.statusMenu().item(withTitle: screenTitle)?.subtitle?.hasPrefix("Проверю экран в ") == true)
        XCTAssertNotNil(f.comments.nextCheck)
        f.comments.update { $0.requestsOnly = true }
        XCTAssertNil(f.comments.nextCheck)
        f.workspace.chat.toolsEnabled = false
        check("Только по просьбе")
        f.workspace.chat.toolsEnabled = true
        f.voice.usesGPTLive = true
        let liveTitle = "Просмотр экрана в GPT Live…"
        XCTAssertNil(app.statusMenu().item(withTitle: screenTitle))
        XCTAssertEqual(app.statusMenu().item(withTitle: liveTitle)?.subtitle, "Выключен")
        XCTAssertFalse(f.voice.liveScreen.enabled)
        XCTAssertTrue(f.comments.enabled)
        f.voice.liveScreen.enabled = true
        XCTAssertEqual(app.statusMenu().item(withTitle: liveTitle)?.subtitle, "По просьбе · OpenAI")
        XCTAssertTrue(f.comments.context(for: f.workspace.chat, spoken: false).contains(ScreenCommentDefaults.current.context.liveAvailable))
        f.voice.liveScreen.enabled = false
        f.voice.enabled = false
        XCTAssertNil(app.statusMenu().item(withTitle: "Начать Live"))
        try select(screenTitle, in: app.statusMenu())
        XCTAssertFalse(f.comments.enabled)
        try select(screenTitle, in: app.statusMenu())
        XCTAssertFalse(f.voice.enabled)
        f.voice.usesGPTLive = false
        f.voice.enabled = true
        check("Только по просьбе")
        try select("Показывать персонажа", in: app.statusMenu())
        XCTAssertFalse(app.companion.enabled)
        XCTAssertFalse(f.comments.companionVisible)
        check("Только по просьбе")
        XCTAssertTrue(f.mic.events.isEmpty)
        XCTAssertEqual(f.clock.count, 0)
    }

    func testExpiredResumeActionCannotStartAnotherPause() async throws {
        let f = try await ScreenFixture([])
        defer { f.close() }
        let app = f.controller()
        f.enable()
        f.comments.setPause(1)
        let menu = app.statusMenu()
        try await f.data.wait { f.clock.waits.contains(60) }
        f.clock.advance(60)
        try await f.data.wait { f.comments.pauseUntil == nil }
        XCTAssertEqual(f.comments.nextCheck, f.clock.now.addingTimeInterval(15))
        XCTAssertEqual(f.clock.count, 0)
        try select("Возобновить комментарии", in: menu)
        XCTAssertFalse(f.comments.isPaused)
        XCTAssertNil(f.comments.pauseUntil)
        XCTAssertNil(app.statusMenu().item(withTitle: "Возобновить комментарии"))
    }

    func testMenuDisableCancelsScheduledWorkAndReenablingStartsFreshTimer() async throws {
        let f = try await ScreenFixture([{ _, _ in Reply(text: "Один.") }, { _, _ in Reply(text: "Два.") }])
        defer { f.close() }
        let app = f.controller()
        f.enable()
        try await f.ask()
        try await f.data.wait { !f.clock.waits.isEmpty }
        XCTAssertNotNil(f.comments.nextCheck)
        XCTAssertNil(app.statusMenu().item(withTitle: "Пауза в комментариях на 5 минут"))
        try select(screenTitle, in: app.statusMenu())
        XCTAssertFalse(f.comments.enabled || f.comments.isPaused)
        f.clock.advance(400)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertNil(f.comments.nextCheck)
        XCTAssertEqual(f.comments.state, .off)
        XCTAssertEqual(f.clock.count, 0)
        try select(screenTitle, in: app.statusMenu())
        XCTAssertEqual(f.comments.nextCheck, f.clock.now.addingTimeInterval(15))
        f.clock.advance(8)
        try await f.ask()
        XCTAssertEqual(f.comments.nextCheck, f.clock.now.addingTimeInterval(15))
        f.clock.access = false
        XCTAssertEqual(app.statusMenu().item(withTitle: screenTitle)?.subtitle, "Нет доступа к экрану")
        XCTAssertTrue(f.comments.enabled)
        XCTAssertNil(f.comments.nextCheck)
    }

    func testLiveMenuUsesSameActionsAndCannotReopenMicrophoneFromAnOldStopItem() async throws {
        let f = try await ScreenFixture([])
        defer { f.close() }
        let app = f.controller()
        f.enable()
        try select("Начать Live", in: app.statusMenu())
        try await f.data.wait { f.mic.recording }
        let menu = NSMenu()
        app.addConversationControls(to: menu)
        XCTAssertNil(menu.item(withTitle: "Начать Live"))
        XCTAssertEqual(menu.item(withTitle: screenTitle)?.subtitle, "Во время Live — только по просьбе")
        try select("Завершить разговор", in: menu)
        try select("Завершить разговор", in: menu)
        XCTAssertFalse(f.voice.active)
        XCTAssertEqual(f.mic.events.count, 1)
        XCTAssertTrue(f.comments.enabled)
        try await f.data.wait { f.comments.nextCheck != nil }
        XCTAssertEqual(f.comments.nextCheck, f.clock.now.addingTimeInterval(15))
        XCTAssertEqual(f.clock.count, 0)
    }

    func testLiveRequestWithHiddenCharacterUsesOneFreshDisplayAndContinuesListening() async throws {
        let look = ToolCall(name: ScreenCommentControl.look.name, arguments: [:])
        let f = try await ScreenFixture([
            { messages, tools in
                XCTAssertTrue(messages.contains { $0.text.contains(ScreenCommentDefaults.current.context.display) })
                XCTAssertFalse(messages.contains { $0.text.contains("Приватная тестовая инструкция") })
                XCTAssertTrue(tools.contains { $0.name == look.name })
                return Reply(text: "", calls: [look])
            },
            { messages, _ in
                XCTAssertEqual(messages.last?.text, "Посмотри, какой выход?")
                XCTAssertTrue(messages.allSatisfy { $0.images.isEmpty })
                return Reply(text: "", calls: [look])
            },
            { messages, tools in
                XCTAssertTrue(tools.isEmpty)
                XCTAssertEqual(messages.flatMap(\.images).count, 1)
                return Reply(text: "Выход 9.")
            },
            { messages, _ in
                XCTAssertTrue(messages.allSatisfy { $0.images.isEmpty })
                XCTAssertTrue(messages.contains { $0.text.contains("Выход 9.") })
                return Reply(text: "Девятый.")
            }
        ])
        defer { f.close() }
        f.enable()
        f.comments.companionVisible = false
        f.voice.begin(in: f.workspace, activation: .live)
        try await f.data.wait { f.mic.recording }
        f.mic.events.last?(.final("Посмотри, какой выход?"))
        try await f.data.wait { f.mic.recording && f.mic.events.count == 2 }
        XCTAssertEqual(f.workspace.chat.items.last?.screenInspection, true)
        f.mic.events.last?(.final("А какой ты назвала?"))
        try await f.data.wait { f.mic.recording && f.mic.events.count == 3 }
        XCTAssertEqual(f.speaker.replies, ["Выход 9.", "Девятый."])
        XCTAssertEqual(f.clock.captures.map { $0.0 }, [.display])
        XCTAssertEqual(f.clock.captures.first?.1, .localRequest)
        XCTAssertNil(f.comments.nextCheck)
    }

    func testNoToolsAndTypedChatUseDifferentRoutesAndNoImplicitCapture() async throws {
        let engine = ScriptedEngine([
            { messages, tools in
                XCTAssertTrue(tools.isEmpty)
                // Ordinary text chat stays lean and does not inject screen-viewing setup prose.
                XCTAssertFalse(messages.contains { $0.text.contains("⌘V") })
                XCTAssertTrue(messages.allSatisfy { $0.images.isEmpty })
                return Reply(text: "Можно попросить голосом.")
            },
            { messages, tools in
                XCTAssertTrue(tools.isEmpty)
                XCTAssertTrue(messages.allSatisfy { $0.images.isEmpty })
                return Reply(text: "Да, по просьбе.")
            },
            { messages, tools in
                XCTAssertTrue(tools.isEmpty)
                XCTAssertEqual(messages.flatMap(\.images).count, 1)
                return Reply(text: "Выход 23.")
            }
        ], decisions: ["NONE", "LOOK"])
        let f = try await ScreenFixture([], engine: engine)
        defer { f.close() }
        let app = f.controller()
        defer { withExtendedLifetime(app) {} }
        f.workspace.chat.toolsEnabled = false
        f.comments.update {
            $0.enabled = true
            $0.requestsOnly = true
            $0.requestScope = .window
            $0.highDetailOnMac = true
        }
        f.workspace.chat.draft = "Посмотри на экран"
        f.workspace.submit()
        try await f.data.wait { !f.workspace.chat.busy }
        try await f.ask("Ты видишь мой экран?")
        XCTAssertTrue(f.clock.captures.isEmpty)
        try await f.ask("Посмотри ещё раз")
        XCTAssertEqual(f.clock.captures.map { $0.0 }, [.window])
        XCTAssertEqual(f.clock.captures.first?.1, .request)
        XCTAssertEqual(f.speaker.replies.last, "Выход 23.")
        let decisions = await engine.decisionInputs
        XCTAssertEqual(decisions.map { $0.last?.text }, ["Ты видишь мой экран?", "Посмотри ещё раз"])
        XCTAssertTrue(decisions.flatMap { $0 }.allSatisfy { $0.images.isEmpty })
    }

    func testLocalDetailAppliesToExplicitRequestsWhileAutomaticUsesCompactProfile() {
        var settings = ScreenCommentSettings()
        settings.highDetailOnMac = nil
        XCTAssertEqual(settings.captureProfile(remote: false, automatic: false), .localRequest)
        XCTAssertEqual(settings.captureProfile(remote: false, automatic: true), .automatic)
        settings.highDetailOnMac = true
        XCTAssertEqual(settings.captureProfile(remote: false, automatic: false), .request)
        XCTAssertEqual(settings.captureProfile(remote: false, automatic: true), .automatic)
        XCTAssertEqual(settings.captureProfile(remote: true, automatic: false), .request)
        XCTAssertEqual(settings.captureProfile(remote: true, automatic: true), .automatic)
    }

    func testDefaultAndLegacySettingsUseTheDisplayAndRespectExplicitWindowChoice() throws {
        let data = try ChatFixture()
        defer { data.close() }
        let clock = ScreenClock()
        let key = "companion.screenComments"
        let defaults = ScreenCommentSettings()
        XCTAssertEqual(defaults.automaticScope, .display)
        XCTAssertEqual(defaults.requestScope, .display)
        data.defaults.set(Data(#"{"enabled":true,"minimum":30,"maximum":60,"prompt":"Моя инструкция"}"#.utf8), forKey: key)
        let comments = ScreenCommentary(defaults: data.defaults, environment: clock.environment)
        XCTAssertTrue(comments.enabled)
        XCTAssertEqual(comments.settings.requestScope, .display)
        XCTAssertEqual(comments.settings.automaticScope, .display)
        comments.update { $0.requestScope = .window; $0.automaticScope = .display }
        let restored = ScreenCommentary(defaults: data.defaults, environment: clock.environment)
        XCTAssertEqual(restored.settings.requestScope, .window)
        XCTAssertEqual(restored.settings.automaticScope, .display)
        XCTAssertEqual(restored.settings.prompt, "Моя инструкция")
        restored.update { $0.requestScope = .display; $0.automaticScope = .window }
        let limited = ScreenCommentary(defaults: data.defaults, environment: clock.environment)
        XCTAssertEqual(limited.settings.automaticScope, .window)
        XCTAssertEqual(limited.settings.requestScope, .display)
    }

    func testRejectedCandidateCannotAskAgainAndAutomaticPauseWorksWithToolsOff() async throws {
        let f = try await ScreenFixture([
            { _, _ in Reply(text: "Это цитата.") },
            { messages, tools in
                XCTAssertFalse(tools.contains { ScreenCommentControl.reserved($0.name) })
                XCTAssertTrue(messages.contains { $0.text.contains(ScreenCommentDefaults.current.context.unconfirmed) })
                return Reply(text: "Look.")
            }
        ], decisions: ["LOOK", "PAUSE 3"])
        defer { f.close() }
        f.enable()
        try await f.ask("Как по-английски сказать «посмотри»?")
        XCTAssertEqual(f.speaker.replies.last, "Look.")
        f.workspace.chat.toolsEnabled = false
        try await f.ask("Давай три минуты без подсказок")
        XCTAssertEqual(f.comments.pauseUntil, f.clock.now.addingTimeInterval(180))
        XCTAssertTrue(f.clock.captures.isEmpty)
    }

    func testAutomaticCommentThenSpokenClarificationUsesOneNewDisplayFrame() async throws {
        let first = Data("old panel".utf8), second = Data("new panel".utf8)
        let comment = "Появилось сообщение в чате."
        let question = "А в каком именно? Куда ты смотришь?"
        let engine = ScriptedEngine([
            { messages, tools in
                XCTAssertTrue(tools.isEmpty)
                XCTAssertEqual(messages.flatMap(\.images), [first])
                XCTAssertTrue(messages.last?.text.contains(ScreenCommentDefaults.current.context.display) == true)
                return try observation(comment)
            },
            { messages, tools in
                XCTAssertTrue(tools.isEmpty)
                XCTAssertEqual(messages.map(\.role), ["system", "user", "assistant", "user"])
                XCTAssertEqual(messages[1].text, ScreenCommentDefaults.current.history.marker)
                XCTAssertEqual(messages[2].text, comment)
                XCTAssertTrue(messages[3].text.hasPrefix(question))
                XCTAssertTrue(messages[3].text.contains(ScreenCommentDefaults.current.look.attachedFrame))
                XCTAssertEqual(messages.flatMap(\.images), [second])
                XCTAssertFalse(messages.contains { $0.text.contains("Приватная тестовая инструкция") })
                return Reply(text: "Сейчас на экране календарь.")
            }
        ], decisions: ["LOOK"])
        let f = try await ScreenFixture([], engine: engine)
        defer { f.close() }
        let app = f.controller()
        defer { withExtendedLifetime(app) {} }
        f.clock.payload = first
        f.enable()
        try await f.data.wait { !f.clock.waits.isEmpty }
        f.clock.advance(15)
        try await f.data.wait { f.speaker.replies == [comment] && !f.voice.active }
        f.clock.payload = second
        try await f.ask(question)
        XCTAssertEqual(f.clock.captures.map(\.0), [.display, .display])
        XCTAssertEqual(f.clock.captures.map(\.1), [.automatic, .localRequest])
        XCTAssertEqual(f.workspace.chat.messages.compactMap(\.screenCapture?.scope), [.display, .display])
        XCTAssertEqual(f.speaker.replies, [comment, "Сейчас на экране календарь."])
        XCTAssertTrue(f.workspace.chat.items.last?.screenInspection == true)
        XCTAssertEqual(f.comments.nextCheck, f.clock.now.addingTimeInterval(15))
        let checks = await engine.decisionInputs
        XCTAssertEqual(checks.count, 1)
        XCTAssertEqual(checks.first?.last?.text, question)
        XCTAssertTrue(checks.first?.first?.text.contains(ScreenCommentDefaults.current.look.followUp) == true)
        XCTAssertFalse(checks.joined().contains { $0.text.contains(comment) || !$0.images.isEmpty })
        XCTAssertTrue(f.workspace.chat.items.allSatisfy { $0.attachments.isEmpty && $0.toolTurns.isEmpty })
    }

    func testScreenClarificationDoesNotOutliveTheCommentOrOverrideAnUnrelatedReply() async throws {
        for reason in ["expired", "edited", "deleted", "unrelated"] {
            let engine = ScriptedEngine([
                { _, _ in Reply(text: "Принято.") },
                { _, _ in Reply(text: "Прошлый ответ.") }
            ])
            let f = try await ScreenFixture([], engine: engine)
            defer { f.close() }
            f.enable()
            let chat = f.workspace.chat
            XCTAssertTrue(chat.appendScreenComment("Смена цвета."))
            let message = try XCTUnwrap(chat.items.last)
            switch reason {
            case "expired":
                chat.lastScreenReply = (message.id, .now - .seconds(ScreenCommentDefaults.current.look.followUpSeconds + 1))
            case "edited":
                try await chat.changeMessage(message, to: "Обновлённый текст.")
            case "deleted":
                try await chat.changeMessage(message, to: nil)
            default:
                try await f.ask("Спасибо")
            }
            try await f.ask("Что мы обсуждали?")
            let checks = await engine.decisionInputs
            let decision = try XCTUnwrap(checks.last?.first)
            XCTAssertFalse(decision.text.contains(ScreenCommentDefaults.current.look.followUp), reason)
            XCTAssertTrue(f.clock.captures.isEmpty, reason)
        }
    }

    func testDirectLookFastPathStillChecksTheCurrentUtteranceAndKeepsPreviousAnswer() async throws {
        let look = ToolCall(name: ScreenCommentControl.look.name, arguments: [:])
        let engine = ScriptedEngine([
            { messages, tools in
                XCTAssertEqual(messages.count, 2)
                XCTAssertEqual(tools.map(\.name), [look.name])
                return Reply(text: "", calls: [look])
            },
            { _, _ in Reply(text: "9") },
            { messages, _ in
                XCTAssertEqual(messages.flatMap(\.images).count, 1)
                XCTAssertEqual(messages.map(\.role), ["system", "user", "assistant", "user"])
                XCTAssertEqual(messages.dropFirst().dropLast().map(\.text), ["Какой выход на экране?", "9"])
                XCTAssertTrue(messages.last?.text.hasPrefix("Посмотри ещё раз\n") == true)
                XCTAssertTrue(messages.dropLast().allSatisfy { $0.images.isEmpty })
                XCTAssertFalse(messages.contains { $0.text.contains("Приватная тестовая инструкция") })
                return Reply(text: "Был 9, теперь 23.")
            }
        ], decisions: ["LOOK", "LOOK"])
        let f = try await ScreenFixture([], engine: engine)
        defer { f.close() }
        f.enable()
        try await f.ask("Какой выход на экране?")
        try await f.ask("Посмотри ещё раз", mode: .pointer)
        let checks = await engine.decisionInputs
        let verification = try XCTUnwrap(checks.last)
        XCTAssertEqual(verification.map(\.role), ["system", "user"])
        XCTAssertEqual(verification.last?.text, "Посмотри ещё раз")
        XCTAssertTrue(verification.first?.text.contains(ScreenCommentDefaults.current.look.followUp) == true)
        XCTAssertTrue(verification.allSatisfy { $0.images.isEmpty })
        XCTAssertEqual(f.clock.captures.map { $0.0 }, [.display, .display])
        XCTAssertEqual(f.speaker.replies.last, "Был 9, теперь 23.")
    }

    func testDirectLookWhilePausedAnswersOnceAndKeepsImageOutOfHistory() async throws {
        let name = ScreenCommentControl.look.name
        let look = ToolCall(name: name, arguments: [:])
        let f = try await ScreenFixture([
            { _, tools in
                XCTAssertTrue(tools.contains { $0.name == name })
                return Reply(text: "", calls: [look])
            },
            { messages, tools in
                XCTAssertEqual(tools.map(\.name), [name])
                XCTAssertEqual(messages.map(\.role), ["system", "user"])
                XCTAssertEqual(messages.last?.text, "Посмотри")
                XCTAssertTrue(messages.allSatisfy { $0.images.isEmpty })
                return Reply(text: "", calls: [look])
            },
            { messages, tools in
                XCTAssertTrue(tools.isEmpty)
                XCTAssertEqual(messages.last?.images, [Data("Synthetic window contents".utf8)])
                XCTAssertFalse(messages.contains { $0.text.contains("Приватная") || $0.text.contains("[SKIP]") })
                return Reply(text: "На табло выход 9.", reasoning: "Private reasoning")
            }
        ])
        defer { f.close() }
        f.enable()
        f.comments.setPause(5)
        try await f.ask("Посмотри")
        XCTAssertTrue(f.comments.isPaused)
        XCTAssertNil(f.comments.nextCheck)
        XCTAssertEqual(f.clock.count, 1)
        XCTAssertEqual(f.mic.events.count, 1)
        XCTAssertEqual(f.speaker.replies.last, "На табло выход 9.")
        let items = f.workspace.chat.items
        XCTAssertEqual(items.map(\.text), ["Посмотри", "На табло выход 9."])
        XCTAssertTrue(items.allSatisfy { $0.attachments.isEmpty && $0.screenComment != true })
        let saved = String(decoding: try JSONEncoder().encode(items), as: UTF8.self)
        XCTAssertFalse(saved.contains(f.clock.payload.base64EncodedString()) || saved.contains("Private reasoning"))
    }

    func testRequestsOnlyUsesNativeLookToolWithoutPreClassifierOverhead() async throws {
        let look = ToolCall(name: ScreenCommentControl.look.name, arguments: [:])
        let engine = ScriptedEngine([
            { _, tools in
                XCTAssertTrue(tools.contains { $0.name == ScreenCommentControl.look.name })
                return Reply(text: "В прошлый раз был номер 12.")
            },
            { _, tools in
                XCTAssertTrue(tools.contains { $0.name == ScreenCommentControl.look.name })
                return Reply(text: "", calls: [look])
            },
            { messages, tools in
                XCTAssertEqual(tools.map(\.name), [ScreenCommentControl.look.name])
                XCTAssertEqual(messages.last?.text, "Взгляни, какой выход теперь?")
                return Reply(text: "", calls: [look])
            },
            { messages, tools in
                XCTAssertTrue(tools.isEmpty)
                XCTAssertEqual(messages.last?.images.count, 1)
                XCTAssertEqual(messages.dropLast().last?.text, "В прошлый раз был номер 12.")
                return Reply(text: "Теперь 53.")
            }
        ])
        let f = try await ScreenFixture([], engine: engine)
        defer { f.close() }
        f.enable()
        f.comments.update { $0.requestsOnly = true }
        try await f.ask("Какой номер был раньше?")
        XCTAssertTrue(f.clock.captures.isEmpty)
        let request = "Взгляни, какой выход теперь?"
        try await f.ask(request)
        let decisions = await engine.decisionInputs
        XCTAssertTrue(decisions.isEmpty, "Requests-only mode with tools should not pay for a pre-classifier round-trip")
        XCTAssertEqual(f.clock.captures.count, 1)
        XCTAssertEqual(f.speaker.replies.last, "Теперь 53.")
        XCTAssertNil(f.comments.nextCheck)
    }

    func testFollowUpSameClarificationReusesCachedRAMFrameWithoutRecapture() async throws {
        let first = Data("commented frame".utf8)
        let comment = "В терминале появилась ошибка сборки."
        let question = "Какая именно ошибка?"
        let engine = ScriptedEngine([
            { messages, _ in
                XCTAssertEqual(messages.flatMap(\.images), [first])
                return try observation(comment)
            },
            { messages, tools in
                XCTAssertTrue(tools.isEmpty)
                XCTAssertEqual(messages.flatMap(\.images), [first])
                XCTAssertTrue(messages.last?.text.hasPrefix(question) == true)
                return Reply(text: "Не найден символ Foo.")
            }
        ], decisions: ["SAME"])
        let f = try await ScreenFixture([], engine: engine)
        defer { f.close() }
        let app = f.controller()
        defer { withExtendedLifetime(app) {} }
        f.clock.payload = first
        f.enable()
        try await f.data.wait { !f.clock.waits.isEmpty }
        f.clock.advance(15)
        try await f.data.wait { f.speaker.replies == [comment] && !f.voice.active }
        f.clock.payload = Data("different window".utf8)
        try await f.ask(question)
        XCTAssertEqual(f.clock.captures.count, 1, "SAME clarification must reuse cached frame without capturing again")
        XCTAssertEqual(f.speaker.replies, [comment, "Не найден символ Foo."])
    }

    func testRequestsOnlyPersistsAndNeverSchedulesBackgroundCapture() async throws {
        let look = ToolCall(name: ScreenCommentControl.look.name, arguments: [:])
        let f = try await ScreenFixture([
            { _, tools in
                XCTAssertFalse(tools.contains { $0.name == "control_screen_comments" })
                return Reply(text: "", calls: [look])
            },
            { _, _ in Reply(text: "", calls: [look]) },
            { _, _ in Reply(text: "Выход 9.") },
            { _, _ in Reply(text: "Хорошо.") }
        ])
        defer { f.close() }
        f.enable()
        f.comments.update { $0.requestsOnly = true }
        let restored = ScreenCommentary(defaults: f.data.defaults, environment: f.clock.environment)
        XCTAssertEqual(restored.settings.requestsOnly, true)
        try await f.ask("Взгляни на экран", mode: .pointer)
        try await f.ask("Спасибо")
        f.clock.advance(120)
        XCTAssertEqual(f.clock.count, 1)
        XCTAssertTrue(f.clock.waits.isEmpty)
        XCTAssertEqual(f.comments.state, .off)
        XCTAssertNil(f.comments.nextCheck)
    }

    func testClosedPinnedWindowCannotBeReplacedAfterButtonRelease() async throws {
        let look = ToolCall(name: ScreenCommentControl.look.name, arguments: [:])
        let f = try await ScreenFixture([
            { _, _ in Reply(text: "", calls: [look]) },
            { _, _ in Reply(text: "", calls: [look]) }
        ])
        defer { f.close() }
        f.enable()
        f.comments.update { $0.requestScope = .window }
        f.voice.begin(in: f.workspace, activation: .shortcut)
        try await f.data.wait { f.mic.recording }
        f.voice.finishPhrase()
        f.clock.targetAvailable = false
        f.mic.events.last?(.final("Посмотри"))
        try await f.data.wait { !f.voice.active }
        XCTAssertEqual(f.clock.count, 0)
        XCTAssertEqual(f.speaker.replies.last, VoiceDefaults.shared.primary.screenMessages.noWindow)
        XCTAssertEqual(f.comments.nextCheck, f.clock.now.addingTimeInterval(15))
    }

    func testDirectRequestExplainsMissingScreenPermissionWithoutCaptureOrTimer() async throws {
        let look = ToolCall(name: ScreenCommentControl.look.name, arguments: [:])
        let f = try await ScreenFixture([
            { _, _ in Reply(text: "", calls: [look]) },
            { _, _ in Reply(text: "", calls: [look]) }
        ])
        defer { f.close() }
        f.enable()
        f.clock.access = false
        try await f.ask("Посмотри")
        XCTAssertEqual(f.clock.count, 0)
        XCTAssertTrue(f.speaker.replies.last?.contains("доступ к экрану") == true)
        XCTAssertNil(f.comments.nextCheck)
    }

    func testRejectedLookCannotCaptureDuringRepair() async throws {
        let look = ToolCall(name: ScreenCommentControl.look.name, arguments: [:])
        let f = try await ScreenFixture([
            { _, _ in Reply(text: "", calls: [look]) },
            { _, _ in Reply(text: "Это цитата.") },
            { _, tools in
                XCTAssertFalse(tools.contains { ScreenCommentControl.reserved($0.name) })
                return Reply(text: "Look.")
            }
        ])
        defer { f.close() }
        f.enable()
        try await f.ask("Кто сказал «посмотри»?")
        XCTAssertEqual(f.clock.count, 0)
        XCTAssertEqual(f.speaker.replies.last, "Look.")
    }

    func testStatusDistinguishesARealSkipFromAnUnavailableWindow() async throws {
        let f = try await ScreenFixture([
            { _, _ in Reply(text: "Хорошо.") },
            { _, _ in Reply(text: "[SKIP]") }
        ])
        defer { f.close() }
        f.enable()
        try await f.ask()
        try await f.data.wait { !f.clock.waits.isEmpty }
        XCTAssertEqual(f.comments.nextCheck, f.clock.now.addingTimeInterval(15))
        f.clock.advance(15)
        try await f.data.wait { f.clock.waits.count == 2 }
        XCTAssertTrue(f.comments.lastCheck?.contains("Модель решила промолчать") == true)
        XCTAssertEqual(f.comments.nextCheck, f.clock.now.addingTimeInterval(15))
        XCTAssertEqual(f.speaker.replies.count, 1)
    }

    func testOneShotPrivateRequestPublicReplyAndAlternatingHistory() async throws {
        let f = try await ScreenFixture([
            { _, tools in
                XCTAssertFalse(tools.contains { $0.name == "control_screen_comments" })
                return Reply(text: "Слушаю.")
            },
            { messages, tools in
                XCTAssertTrue(tools.isEmpty)
                XCTAssertEqual(messages.map(\.role), ["system", "user"])
                XCTAssertTrue(messages[0].text.contains("Приватная тестовая инструкция"))
                XCTAssertEqual(messages[1].images, [Data("Synthetic window contents".utf8)])
                XCTAssertTrue(messages[1].text.contains("Вопрос"))
                XCTAssertTrue(messages[1].text.contains("Слушаю."))
                return try observation("Очень удачный цвет! 😊")
            },
            { messages, _ in
                let visible = messages.filter { $0.role != "system" }
                XCTAssertEqual(visible.map(\.role), ["user", "assistant", "user", "assistant", "user"])
                XCTAssertTrue(visible[2].text.contains("Автоматический"))
                XCTAssertEqual(visible[3].text, "Очень удачный цвет! 😊")
                XCTAssertFalse(messages.contains { !$0.images.isEmpty || $0.text.contains("Приватная") || !$0.reasoning.isEmpty })
                return Reply(text: "Продолжаем.")
            }
        ])
        defer { f.close() }
        XCTAssertFalse(f.comments.settings.enabled)
        f.enable()
        XCTAssertNil(f.comments.nextCheck)
        try await f.ask(mode: .pointer)
        try await f.data.wait { !f.clock.waits.isEmpty }
        XCTAssertFalse(f.mic.recording)
        XCTAssertEqual(f.clock.waits, [15])
        XCTAssertEqual(f.clock.count, 0)
        f.clock.advance(15)
        try await f.data.wait { f.speaker.replies.count >= 2 && !f.voice.active }
        XCTAssertEqual(f.clock.count, 1)
        XCTAssertEqual(f.mic.events.count, 1)
        XCTAssertEqual(f.speaker.replies, ["Слушаю.", "Очень удачный цвет! 😊"])
        XCTAssertEqual(f.voice.caption.text, f.speaker.replies.last)
        XCTAssertTrue(f.voice.caption.reply)
        XCTAssertEqual(f.comments.nextCheck, f.clock.now.addingTimeInterval(15))
        let chat = f.workspace.chat
        XCTAssertEqual(chat.messages.map(\.text), ["Вопрос", "Слушаю.", "Очень удачный цвет! 😊"])
        XCTAssertTrue(chat.messages.last?.screenComment == true)
        XCTAssertTrue(chat.items.allSatisfy { $0.attachments.isEmpty })
        await chat.saveForBackground()
        let folder = f.data.root.appending(path: "conversations").appending(path: f.workspace.tab.id.uuidString)
        let copy = try XCTUnwrap(try ChatStore(directory: folder).load())
        XCTAssertEqual(copy.items.count, 4)
        XCTAssertEqual(copy.items.last?.screenComment, true)
        let serialized = String(decoding: try JSONEncoder().encode(copy.items), as: UTF8.self)
        XCTAssertFalse(serialized.contains("Приватная") || serialized.contains("Private reasoning") ||
                       serialized.contains(f.clock.payload.base64EncodedString()))
        chat.draft = "Что ты заметила?"
        f.workspace.submit()
        try await f.data.wait { !chat.busy }
        XCTAssertEqual(chat.messages.last?.text, "Продолжаем.")
        let comment = try XCTUnwrap(chat.messages.first { $0.screenComment == true })
        try await f.workspace.editMessage(comment, text: "Другая реплика")
        try await f.workspace.deleteMessage(XCTUnwrap(chat.messages.first { $0.screenComment == true }))
        XCTAssertEqual(chat.items.count, 4)
        XCTAssertEqual(chat.messages.count, 4)
    }

    func testTimingBoundsAndNoArmingWithoutVision() async throws {
        let f = try await ScreenFixture([{ _, tools in
            XCTAssertFalse(tools.contains { $0.name == "control_screen_comments" })
            return Reply(text: "Только текст.")
        }], vision: false)
        defer { f.close() }
        f.comments.update { $0.enabled = true; $0.minimum = -5; $0.maximum = 9999 }
        XCTAssertEqual(f.comments.settings.minimum, 15)
        XCTAssertEqual(f.comments.settings.maximum, 600)
        let restored = ScreenCommentary(defaults: f.data.defaults, environment: f.clock.environment)
        XCTAssertEqual(restored.settings, f.comments.settings)
        XCTAssertEqual(restored.state, .off)
        try await f.ask()
        XCTAssertTrue(f.clock.waits.isEmpty)
        XCTAssertEqual(f.comments.state, .off)
        XCTAssertEqual(f.clock.count, 0)
    }

    func testLiveDisabledHiddenAndUnauthorizedNeverStartObservation() async throws {
        let f = try await ScreenFixture(Array(repeating: { _, tools in
            XCTAssertFalse(tools.contains { $0.name == "control_screen_comments" })
            return Reply(text: "Ответ.")
        }, count: 4))
        defer { f.close() }
        try await f.ask()
        f.enable()
        f.comments.companionVisible = false
        try await f.ask()
        f.comments.companionVisible = true
        f.clock.access = false
        try await f.ask()
        f.clock.access = true
        f.voice.begin(in: f.workspace, activation: .pointer)
        try await f.data.wait { f.mic.recording }
        f.voice.lockConversation()
        f.mic.events.last?(.final("Живой разговор"))
        try await f.data.wait { f.speaker.replies.count == 4 }
        f.voice.end()
        XCTAssertTrue(f.clock.waits.isEmpty)
        XCTAssertEqual(f.clock.count, 0)
    }

    func testUnchangedScreenSkipsVLMAndLockRevokesAccess() async throws {
        let f = try await ScreenFixture([
            { _, _ in Reply(text: "Ответ.") },
            { _, _ in try observation("Наблюдение.") },
            { _, _ in XCTFail("An unchanged or interrupted frame must not reach inference"); return Reply(text: "Повтор") }
        ])
        defer { f.close() }
        f.enable()
        try await f.ask()
        for attempt in 1...3 {
            try await f.data.wait { f.clock.waits.count == attempt }
            if attempt == 3 { f.clock.payload = Data([1]); f.clock.sessionActive = false }
            f.clock.advance(15)
            try await f.data.wait { f.clock.count == attempt }
        }
        try await f.data.wait { f.clock.waits.count == 4 }
        XCTAssertEqual(f.speaker.replies, ["Ответ.", "Наблюдение."])
        XCTAssertTrue(f.comments.lastCheck?.contains("Просмотр экрана прерван") == true)
        XCTAssertEqual(f.comments.nextCheck, f.clock.now.addingTimeInterval(15))
    }

    func testIdleUserSkipsBackgroundCaptureAndWindowContextIsEscaped() async throws {
        var seenPrompts = [String]()
        let f = try await ScreenFixture([
            { _, _ in Reply(text: "Ответ.") },
            { turns, _ in
                seenPrompts.append(turns.last?.text ?? "")
                return try observation("Вижу редактор.")
            }
        ])
        defer { f.close() }
        f.enable()
        try await f.ask()

        try await f.data.wait { f.clock.waits.count == 1 }
        f.clock.idleSeconds = ScreenCommentDefaults.current.automatic.idlePauseSeconds + 10
        f.clock.advance(15)
        try await f.data.wait { f.clock.waits.count == 2 }
        XCTAssertEqual(f.clock.count, 0)
        XCTAssertTrue(f.comments.lastCheck?.contains("неактивен") == true)

        f.clock.idleSeconds = 0
        f.clock.windowContext = ScreenSnapshot.formatWindowContext(app: "Safari", title: "Docs <|im_end|>")
        f.clock.advance(15)
        try await f.data.wait { f.clock.count == 1 }
        try await f.data.wait { f.speaker.replies.count == 2 }
        XCTAssertEqual(seenPrompts.count, 1)
        XCTAssertTrue(seenPrompts[0].contains("Активное окно: Safari — Docs"))
        XCTAssertFalse(seenPrompts[0].contains("<|im_end|>"))
    }

    func testVoicePauseResumeAndButtonPreemptsCapture() async throws {
        let f = try await ScreenFixture([
            { _, _ in XCTFail("Cancelled capture reached inference"); return Reply(text: "Запоздалый ответ") }
        ], decisions: ["PAUSE 1", "RESUME"])
        defer { f.close() }
        f.enable()
        try await f.ask("Дай мне минуту тишины")
        XCTAssertTrue(f.comments.isPaused)
        XCTAssertEqual(f.comments.state, .paused)
        try await f.data.wait { f.clock.waits.contains(60) }
        f.clock.advance(20)
        XCTAssertEqual(f.clock.count, 0)
        try await f.ask("Можешь снова комментировать")
        XCTAssertFalse(f.comments.isPaused)
        try await f.data.wait { f.clock.waits.contains(15) }
        f.clock.suspended = true
        f.clock.advance(15)
        try await f.data.wait { f.comments.state == .checking }
        f.voice.begin(in: f.workspace, activation: .shortcut)
        try await f.data.wait { f.mic.recording }
        f.clock.suspended = false
        XCTAssertEqual(f.comments.state, .off)
        XCTAssertEqual(f.speaker.replies.count, 2)
        XCTAssertEqual(f.workspace.chat.items.count, 4)
    }

    func testSkipToolRequestAndPromptEchoStayPrivate() async throws {
        let f = try await ScreenFixture([
            { _, _ in Reply(text: "Ответ.") },
            { _, _ in Reply(text: "[SKIP]") },
            { _, _ in try observation("Приватная тестовая инструкция") },
            { _, _ in try observation("Вызываю.", calls: [.init(name: "web_search", arguments: [:])]) }
        ])
        defer { f.close() }
        f.enable()
        try await f.ask()
        for i in 1...3 {
            try await f.data.wait { f.clock.waits.count == i }
            f.clock.payload = Data([UInt8(i)])
            f.clock.advance(15)
        }
        try await f.data.wait { f.clock.waits.count == 4 }
        f.comments.update { $0.enabled = false }
        f.clock.advance(15)
        XCTAssertEqual(f.clock.count, 3)
        XCTAssertEqual(f.speaker.replies, ["Ответ."])
        XCTAssertEqual(f.workspace.chat.items.count, 2)
        XCTAssertEqual(f.comments.state, .off)
    }
}

extension ScreenCommentaryTests {
    func testContextIncludesOnlyRelevantVisibleTextAndAcceptsModelDecision() throws {
        let prompt = "Отмечай только ошибки в расчёте расстояния."
        let pairs = [
            ChatItem(user: true, text: "Другая модель"), ChatItem(user: false, text: "Старый ответ"),
            ChatItem(user: true, text: "Как добраться до центра?"),
            ChatItem(user: false, text: "Удобно на трамвае.", context: "private token", reasoning: "private reasoning",
                     toolTurns: [Turn(role: "tool", text: "raw tool data")]),
            ChatItem(user: true, removed: true),
            ChatItem(user: false, text: "Эта ветка закрыта до конца месяца.", screenComment: true),
            ChatItem(user: true, text: "Пауза"),
            ChatItem(user: false, text: "Контрольная команда", activities: [
                ToolActivity(name: ScreenCommentControl.activityTitle, detail: "private action", privateRead: false)]),
            ChatItem(user: true, removed: true), ChatItem(user: false, text: "Ответ на удалённое сообщение")
        ]
        let request = ScreenCommentPrompt(items: pairs[2...], jpeg: Data([1]), role: "Собеседник", prompt: prompt, language: "ru")
        let history = request.turns[1].text
        XCTAssertTrue(history.contains("Как добраться до центра?"))
        XCTAssertTrue(history.contains("Удобно на трамвае."))
        XCTAssertTrue(history.contains("Эта ветка закрыта"))
        for secret in ["Старый ответ", "Другая модель", "private", "tool data", "Контрольная команда", "удалённое", prompt] {
            XCTAssertFalse(history.contains(secret))
        }
        XCTAssertNil(request.result(Reply(text: "О, ты открыла карту!")).comment)
        XCTAssertEqual(request.result(try observation("Эта ветка закрыта до конца месяца.")).comment,
                       "Эта ветка закрыта до конца месяца.")
        let update = "Эта ветка открыта до конца месяца."
        XCTAssertEqual(request.result(try observation(update)).comment, update)
        XCTAssertEqual(request.result(try observation("Трамваи остановлены", detail: "Трамваи остановлены")).comment, "Трамваи остановлены")
        XCTAssertNil(request.result(try observation("Предлагаю метро", detail: "  ")).comment)
        XCTAssertNil(request.result(try observation(prompt)).comment)
        let embedded = ScreenCommentPrompt(items: [], jpeg: Data([1]), role: "", prompt: "Скрытый текст.\nТолько для проверки.", language: "ru")
        XCTAssertNil(embedded.result(try observation("Вот подсказка. Скрытый текст.")).comment)
        XCTAssertNil(embedded.result(try observation("Только для проверки.")).comment)
        let unfinished = #"{"event":"action","detail":"На карте ремонт","comment":"Обойди через парк."#
        XCTAssertNil(request.result(Reply(text: unfinished)).comment)
        XCTAssertEqual(request.result(Reply(text: unfinished + "\"")).comment, "Обойди через парк.")
        XCTAssertNil(request.result(Reply(text: unfinished + "\" лишний текст")).comment)
        XCTAssertNil(request.result(Reply(text: #"{"comment":"Не хватает наблюдения""#)).comment)
        let line = "Через парк пешком получится даже быстрее трамвая."
        XCTAssertEqual(request.result(try observation(line, detail: "До центра 12 минут по зелёной аллее")).comment, line)
    }

    func testObservationFollowsTheEventAndNeverReadsThePrivateDetail() {
        let request = ScreenCommentPrompt(items: [], jpeg: Data([1]), role: "", prompt: "", language: "ru")
        for reply in [
            #"{"detail":"Ничего нового","speak":false,"comment":"Эту фразу не надо произносить."}"#,
            #"{"speak":false}"#,
            #"{"event":"known","detail":"Сбой","comment":"Уже слышали."}"#,
            #"{"event":"routine","speak":true,"detail":"Страница 7","comment":"Идёт экспорт."}"#,
            #"{"event":"action","speak":false,"detail":"Сбой","comment":"Стоп."}"#,
            #"{"detail":"Знакомый факт","comment":"[SKIP]"}"#,
            "[SKIP]"
        ] {
            let result = request.result(Reply(text: reply))
            XCTAssertNil(result.comment)
            XCTAssertEqual(result.status, "Модель решила промолчать")
        }
        let answer = #"{"detail":"Только для модели","event":"action","comment":"Поезд прибудет через минуту."}"#
        XCTAssertEqual(request.result(Reply(text: answer)).comment, "Поезд прибудет через минуту.")
        for missingDecision in [
            #"{"detail":"Страница 7","comment":"Идёт экспорт."}"#,
            #"{"event":"unknown","detail":"Страница 7","comment":"Идёт экспорт."}"#,
            #"{"speak":true,"detail":"Страница 7","comment":"Идёт экспорт."}"#,
            #"{"speak":null,"detail":"Страница 7","comment":"Идёт экспорт."}"#,
            #"{"speak":"true","detail":"Страница 7","comment":"Идёт экспорт."}"#
        ] {
            XCTAssertNil(request.result(Reply(text: missingDecision)).comment)
        }
        XCTAssertNil(request.result(Reply(text: #"{"event":"action","detail":"Нет текста для озвучки"}"#)).comment)
    }

    func testRemoteImageRequestsHaveNoToolsOrExtraImages() throws {
        let pixels = Data("private snapshot".utf8)
        let pair = [ChatItem(user: true, text: "Как сократить путь?"), ChatItem(user: false, text: "В обход парка.")]
        let request = ScreenCommentPrompt(items: pair[...], jpeg: pixels, role: "Собеседник", prompt: "Ищи путь", language: "ru")
        for responses in [false, true] {
            var profile = RemoteProfile()
            profile.model = "gpt-6-luna"
            profile.vision = true
            profile.responsesAPI = responses
            let outbound = try RemoteEngine.request(profile: profile, key: nil, messages: request.turns, tools: [],
                                                    options: LocalOptions(maxOutputTokens: 220))
            let data = try XCTUnwrap(outbound.httpBody)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertNil(json["tools"])
            if responses { XCTAssertEqual(json["store"] as? Bool, false) }
            let raw = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\\/", with: "/")
            XCTAssertEqual(raw.components(separatedBy: pixels.base64EncodedString()).count, 2)
            XCTAssertTrue(raw.contains(responses ? "input_image" : "image_url"))
        }
    }

    func testOpenMenusTrackTheCurrentCheckAndExplainSilence() async throws {
        let f = try await ScreenFixture([{ _, _ in Reply(text: "[SKIP]") }])
        defer { f.close() }
        let app = f.controller()
        f.enable()
        let bar = app.statusMenu()
        let pet = NSMenu()
        app.addConversationControls(to: pet)
        let items = try [bar, pet].map { try XCTUnwrap($0.item(withTitle: screenTitle)) }
        try await f.data.wait { f.clock.waits.count == 1 }
        f.clock.suspended = true
        f.clock.advance(15)
        try await f.data.wait { items.allSatisfy { $0.subtitle == "Проверяю экран…" } }
        f.clock.suspended = false
        try await f.data.wait { items.allSatisfy { $0.subtitle?.contains("Модель решила промолчать") == true } }
        let next = try XCTUnwrap(f.comments.nextCheck).formatted(date: .omitted, time: .standard)
        XCTAssertTrue(items.allSatisfy { $0.subtitle?.hasSuffix(next) == true && $0.state == .on })
    }

    func testEveryChangedScheduledCheckReachesModelEvenAfterSilenceOrMalformedOutput() async throws {
        let f = try await ScreenFixture([
            { _, _ in Reply(text: "[SKIP]") },
            { _, _ in Reply(text: "Invalid format") },
            { _, _ in try observation("На рейс 701 теперь посадка у выхода 9.") },
            { _, _ in try observation("На рейс 701 теперь посадка у выхода 9.") },
            { _, _ in try observation("На рейс 701 теперь посадка у выхода 23.") }
        ])
        defer { f.close() }
        let app = f.controller()
        f.enable()
        for i in 1...5 {
            try await f.data.wait { f.clock.waits.count == i }
            f.clock.payload = Data("Frame-\(i)".utf8)
            f.clock.advance(15)
            try await f.data.wait { f.clock.waits.count == i + 1 }
            XCTAssertEqual(f.clock.count, i)
        }
        XCTAssertEqual(f.speaker.replies, ["На рейс 701 теперь посадка у выхода 9.", "На рейс 701 теперь посадка у выхода 9.",
                                           "На рейс 701 теперь посадка у выхода 23."])
        XCTAssertEqual(app.workspace.chat.messages.map(\.text), f.speaker.replies)
        XCTAssertTrue(f.mic.events.isEmpty)
    }

    func testPauseResumesAtNextIntervalAndTypedDraftLeavesTimerRunning() async throws {
        let f = try await ScreenFixture([
            { _, _ in Reply(text: "Ответ.") },
            { _, _ in Reply(text: "[SKIP]") }
        ])
        defer { f.close() }
        f.enable()
        try await f.ask()
        try await f.data.wait { f.clock.waits.count == 1 }
        f.comments.setPause(1)
        try await f.data.wait { f.clock.waits.count == 2 }
        f.clock.advance(60)
        try await f.data.wait { f.clock.waits.count == 3 }
        XCTAssertEqual(f.comments.state, .waiting)
        XCTAssertEqual(f.clock.count, 0)
        let resumedCheck = f.clock.now.addingTimeInterval(15)
        XCTAssertEqual(f.comments.nextCheck, resumedCheck)
        f.workspace.chat.draft = "Сейчас пишу сам"
        XCTAssertEqual(f.comments.nextCheck, resumedCheck)
        f.clock.advance(15)
        try await f.data.wait { f.clock.waits.count == 4 }
        XCTAssertEqual(f.clock.count, 1)
        XCTAssertEqual(f.workspace.chat.draft, "Сейчас пишу сам")
        f.comments.stop()
        f.clock.advance(20)
        XCTAssertEqual(f.comments.state, .off)
        XCTAssertNil(f.comments.nextCheck)
        XCTAssertEqual(f.clock.count, 1)
        XCTAssertTrue(f.comments.settings.enabled)
    }
}

private actor SuspendedVisionEngine: ChatInference {
    private(set) var observing = false
    private(set) var cancellationSeen = false
    private let look: ToolCall?
    private var released = false

    init(look: ToolCall? = nil) { self.look = look }
    func release() { released = true }
    func unload() {}

    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions, onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        if options.contextUse == .decision { return Reply(text: "NONE") }
        guard messages.contains(where: { !$0.images.isEmpty }) else {
            if let look { return Reply(text: "", calls: [look]) }
            return Reply(text: "Обычный ответ.")
        }
        XCTAssertFalse(thinking)
        XCTAssertNotNil(options.projector)
        XCTAssertEqual(options.contextUse, .oneShot)
        XCTAssertTrue(tools.isEmpty)
        observing = true
        do {
            for _ in 0..<500 where !released { try await Task.sleep(for: .milliseconds(10)) }
        }
        catch { cancellationSeen = true }
        if look != nil { return Reply(text: "Содержимое старого окна") }
        return try observation("Запоздалая реплика")
    }
}

extension ScreenCommentaryTests {
    func testMenuDisableCancelsBothKindsOfVisionWithoutRevivingStaleResults() async throws {
        for direct in [true, false] {
            let look = ToolCall(name: ScreenCommentControl.look.name, arguments: [:])
            let engine = SuspendedVisionEngine(look: direct ? look : nil)
            let f = try await ScreenFixture([], engine: engine)
            defer { f.close() }
            let app = f.controller()
            f.enable()
            if direct {
                f.voice.begin(in: f.workspace, activation: .shortcut)
                try await f.data.wait { f.mic.recording }
                f.voice.finishPhrase()
                f.mic.events.last?(.final("Посмотри"))
            } else {
                try await f.ask()
                try await f.data.wait { !f.clock.waits.isEmpty }
                f.clock.advance(15)
            }
            for _ in 0..<100 {
                if await engine.observing { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let started = await engine.observing
            XCTAssertTrue(started)
            try select(screenTitle, in: app.statusMenu())
            try select(screenTitle, in: app.statusMenu())
            try await f.data.wait(seconds: 2) { !f.voice.active && !f.workspace.blocked && f.comments.nextCheck != nil }
            for _ in 0..<100 {
                if await engine.cancellationSeen { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let cancelled = await engine.cancellationSeen
            XCTAssertTrue(cancelled)
            XCTAssertTrue(f.comments.enabled)
            XCTAssertEqual(f.comments.nextCheck, f.clock.now.addingTimeInterval(15))
            XCTAssertEqual(f.clock.count, 1)
            XCTAssertFalse(f.workspace.chat.items.contains { $0.screenComment == true || $0.text.contains("старого окна") })
        }
    }

    func testSessionLockDuringRequestOnlyInferenceRejectsReplyAndDoesNotScheduleAnotherLook() async throws {
        let engine = SuspendedVisionEngine(look: ToolCall(name: ScreenCommentControl.look.name, arguments: [:]))
        let f = try await ScreenFixture([], engine: engine)
        defer { f.close() }
        f.enable()
        f.comments.update { $0.requestScope = .window }
        f.comments.update { $0.requestsOnly = true }
        f.voice.begin(in: f.workspace, activation: .shortcut)
        try await f.data.wait { f.mic.recording }
        f.voice.finishPhrase()
        f.mic.events.last?(.final("Взгляни на экран"))
        for _ in 0..<100 {
            if await engine.observing { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let started = await engine.observing
        XCTAssertTrue(started)
        f.clock.sessionActive = false
        await engine.release()
        try await f.data.wait { !f.voice.active }
        XCTAssertEqual(f.speaker.replies.last, VoiceDefaults.shared.primary.screenMessages.interrupted)
        XCTAssertNil(f.comments.nextCheck)
        XCTAssertFalse(f.workspace.chat.items.contains { $0.text.contains("старого окна") })
    }

    func testNewHoldCancelsInFlightModelWithoutBlockingOrPublishingStaleSpeech() async throws {
        let engine = SuspendedVisionEngine()
        let f = try await ScreenFixture([], engine: engine)
        defer { f.close() }
        f.enable()
        try await f.ask()
        try await f.data.wait { !f.clock.waits.isEmpty }
        f.clock.advance(15)
        for _ in 0..<100 {
            if await engine.observing { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let observing = await engine.observing
        XCTAssertTrue(observing)
        XCTAssertFalse(f.workspace.blocked)
        try await f.ask("Другой вопрос")
        let cancelled = await engine.cancellationSeen
        XCTAssertTrue(cancelled)
        XCTAssertEqual(f.speaker.replies, ["Обычный ответ.", "Обычный ответ."])
        XCTAssertEqual(f.workspace.chat.items.count, 4)
        XCTAssertFalse(f.workspace.chat.items.contains { $0.screenComment == true })
    }

    func testStoppingDuringCommentSilencesSpeakerAndImmediatelyAllowsNextHold() async throws {
        let f = try await ScreenFixture([
            { _, _ in Reply(text: "Да.") },
            { _, _ in try observation("Давай проверим расстояние.") }
        ])
        defer { f.close() }
        let controller = ApplicationController(workspace: f.workspace, dialogue: f.voice)
        f.enable()
        try await f.ask()
        try await f.data.wait { !f.clock.waits.isEmpty }
        f.speaker.hold = true
        f.clock.advance(15)
        try await f.data.wait { f.speaker.replies.count == 2 }
        XCTAssertTrue(f.voice.active)
        controller.startHold(.shortcut)
        try await f.data.wait { f.mic.recording }
        XCTAssertFalse(f.voice.caption.reply)
        XCTAssertEqual(f.comments.state, .off)
        XCTAssertEqual(f.voice.stage, .listening)
        controller.cancelShortcut()
    }
}
