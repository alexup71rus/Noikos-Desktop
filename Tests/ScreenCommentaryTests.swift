import AppKit
import XCTest
@testable import SuperGemDesktop

private func observation(_ text: String, detail: String = "Цвет кнопки изменился", calls: [ToolCall] = []) throws -> Reply {
    let payload = try JSONEncoder().encode(["detail": detail, "comment": text])
    return Reply(text: String(decoding: payload, as: UTF8.self), calls: calls, reasoning: "Private reasoning")
}

@MainActor
private final class ScreenClock {
    var now = Date(timeIntervalSince1970: 1000)
    var waits = [Double]()
    var count = 0
    var access = true
    var current = true
    var target = 1
    var suspended = false
    var fingerprint: ScreenFingerprint?
    var payload = Data("Synthetic window contents".utf8)

    var environment: ScreenCommentary.Environment {
        .init(authorized: { self.access }, pinWindow: {
            let target = self.target
            return { if target != self.target { throw ScreenSnapshot.Skip.contextChanged } }
        }, capture: {
            self.count += 1
            while self.suspended { try? await Task.sleep(for: .milliseconds(5)); if Task.isCancelled { break } }
            return .init(jpeg: self.payload, fingerprint: self.fingerprint, isCurrent: { self.current })
        }, now: { self.now }, sleep: { delay in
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

    init(_ steps: [ScriptedEngine.Step], vision: Bool = true, engine: (any ChatInference)? = nil) async throws {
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
        workspace = data.workspace(engine ?? ScriptedEngine(steps))
        voice = VoiceDialogue(input: mic, output: speaker, defaults: data.defaults, screenEnvironment: clock.environment)
        comments.companionVisible = true
    }

    func enable(duration: Int = 60) {
        comments.update {
            $0.enabled = true
            $0.minimum = 15
            $0.maximum = 15
            $0.duration = duration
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

    func controller() -> ApplicationController {
        data.defaults.set(true, forKey: "companion.enabled")
        return ApplicationController(workspace: workspace, dialogue: voice, companion: DesktopCompanion(defaults: data.defaults))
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
        original.update {
            $0.enabled = true
            $0.requestsOnly = true
            $0.duration = 90
            $0.prompt = "Опирайся на то, что мы обсуждали. Замечай детали, которые помогают с моей задачей. Если нечего добавить, лучше промолчи."
        }
        let updated = load()
        XCTAssertEqual(updated.settings.prompt, standard)
        XCTAssertTrue(updated.enabled)
        XCTAssertEqual(updated.settings.requestsOnly, true)
        XCTAssertEqual(updated.settings.duration, 90)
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
        check("По просьбе и автоматически")
        f.comments.update { $0.requestsOnly = true }
        f.workspace.chat.toolsEnabled = false
        check("Нужны инструменты")
        f.workspace.chat.toolsEnabled = true
        f.voice.usesGPTLive = true
        check("Нужен режим «Модель чата»")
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
        check("Персонаж скрыт")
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
        try select("Возобновить комментарии", in: menu)
        XCTAssertFalse(f.comments.isPaused)
        XCTAssertNil(f.comments.pauseUntil)
        XCTAssertNil(app.statusMenu().item(withTitle: "Возобновить комментарии"))
    }

    func testMenuDisableCancelsScheduledWorkAndRequiresNewVoiceTurnAfterEnabling() async throws {
        let f = try await ScreenFixture([{ _, _ in Reply(text: "Один.") }, { _, _ in Reply(text: "Два.") }])
        defer { f.close() }
        let app = f.controller()
        f.enable()
        try await f.ask()
        try await f.data.wait { !f.clock.waits.isEmpty }
        try select("Пауза в комментариях на 5 минут", in: app.statusMenu())
        XCTAssertTrue(f.comments.isPaused)
        try select(screenTitle, in: app.statusMenu())
        XCTAssertFalse(f.comments.enabled || f.comments.isPaused)
        try select(screenTitle, in: app.statusMenu())
        f.clock.advance(400)
        XCTAssertNil(f.comments.nextCheck)
        XCTAssertEqual(f.comments.state, .off)
        XCTAssertEqual(f.clock.count, 0)
        try await f.ask()
        XCTAssertNotNil(f.comments.nextCheck)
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
        XCTAssertEqual(menu.item(withTitle: screenTitle)?.subtitle, "Доступно после разговора по кнопке")
        try select("Завершить разговор", in: menu)
        try select("Завершить разговор", in: menu)
        XCTAssertFalse(f.voice.active)
        XCTAssertEqual(f.mic.events.count, 1)
        XCTAssertTrue(f.comments.enabled)
        XCTAssertEqual(f.clock.count, 0)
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

    func testRequestsOnlyPersistsAndNeverSchedulesBackgroundCapture() async throws {
        let look = ToolCall(name: ScreenCommentControl.look.name, arguments: [:])
        let f = try await ScreenFixture([
            { _, tools in
                XCTAssertFalse(tools.contains { $0.name == ScreenCommentControl.tool.name })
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

    func testChangedWindowBetweenButtonReleaseAndRecognitionCannotBeRead() async throws {
        let look = ToolCall(name: ScreenCommentControl.look.name, arguments: [:])
        let f = try await ScreenFixture([
            { _, _ in Reply(text: "", calls: [look]) },
            { _, _ in Reply(text: "", calls: [look]) }
        ])
        defer { f.close() }
        f.enable()
        f.voice.begin(in: f.workspace, activation: .shortcut)
        try await f.data.wait { f.mic.recording }
        f.voice.finishPhrase()
        f.clock.target += 1
        f.mic.events.last?(.final("Посмотри"))
        try await f.data.wait { !f.voice.active }
        XCTAssertEqual(f.clock.count, 0)
        XCTAssertTrue(f.speaker.replies.last?.contains("Окно сменилось") == true)
        XCTAssertNil(f.comments.nextCheck)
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
        try await f.ask("Как перевести слово «посмотри»?")
        XCTAssertEqual(f.clock.count, 0)
        XCTAssertEqual(f.speaker.replies.last, "Look.")
    }

    func testStatusDistinguishesARealSkipFromAnUnavailableWindow() async throws {
        let f = try await ScreenFixture([
            { _, _ in Reply(text: "Хорошо.") },
            { _, _ in Reply(text: "[SKIP]") }
        ])
        defer { f.close() }
        f.enable(duration: 15)
        try await f.ask()
        try await f.data.wait { !f.clock.waits.isEmpty }
        XCTAssertEqual(f.comments.nextCheck, f.clock.now.addingTimeInterval(15))
        f.clock.advance(15)
        try await f.data.wait { f.comments.state == .off }
        XCTAssertTrue(f.comments.checkStatus?.contains("Модель решила промолчать") == true)
        XCTAssertNil(f.comments.nextCheck)
        XCTAssertEqual(f.speaker.replies.count, 1)
    }

    func testOneShotPrivateRequestPublicReplyAndAlternatingHistory() async throws {
        let f = try await ScreenFixture([
            { _, tools in
                XCTAssertTrue(tools.contains { $0.name == ScreenCommentControl.tool.name })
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
        f.enable(duration: 15)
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
        XCTAssertEqual(f.comments.state, .off)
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

    func testTimingBoundsAndNoArmingOnLaunchOrWithoutVision() async throws {
        let f = try await ScreenFixture([{ _, tools in
            XCTAssertFalse(tools.contains { $0.name == ScreenCommentControl.tool.name })
            return Reply(text: "Только текст.")
        }], vision: false)
        defer { f.close() }
        f.comments.update { $0.enabled = true; $0.minimum = -5; $0.maximum = 9999; $0.duration = 750 }
        XCTAssertEqual(f.comments.settings.minimum, 15)
        XCTAssertEqual(f.comments.settings.maximum, 600)
        XCTAssertEqual(f.comments.settings.duration, 600)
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
            XCTAssertFalse(tools.contains { $0.name == ScreenCommentControl.tool.name })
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

    func testUnchangedAndStaleFramesCannotReachChatTwice() async throws {
        let f = try await ScreenFixture([
            { _, _ in Reply(text: "Ответ.") },
            { _, _ in try observation("Наблюдение.") },
            { _, _ in XCTFail("Unchanged or stale image reached inference"); return Reply(text: "Повтор") }
        ])
        defer { f.close() }
        f.enable(duration: 45)
        try await f.ask()
        for attempt in 1...3 {
            try await f.data.wait { f.clock.waits.count == attempt }
            if attempt == 3 { f.clock.payload = Data([1]); f.clock.current = false }
            f.clock.advance(15)
            try await f.data.wait { f.clock.count == attempt }
        }
        XCTAssertEqual(f.speaker.replies, ["Ответ.", "Наблюдение."])
        XCTAssertEqual(f.comments.state, .off)
    }

    func testVoicePauseResumeAndButtonPreemptsCapture() async throws {
        let name = ScreenCommentControl.tool.name
        let pause = ToolCall(name: name, arguments: ["action": "pause", "minutes": 1])
        let resume = ToolCall(name: name, arguments: ["action": "resume"])
        let f = try await ScreenFixture([
            { _, _ in Reply(text: "", calls: [pause]) }, { _, _ in Reply(text: "", calls: [pause]) },
            { _, _ in Reply(text: "", calls: [resume]) }, { _, _ in Reply(text: "", calls: [resume]) },
            { _, _ in XCTFail("Cancelled capture reached inference"); return Reply(text: "Запоздалый ответ") }
        ])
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
    func testContextIncludesOnlyRelevantVisibleTextAndRequiresSomethingNew() throws {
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
        XCTAssertNil(request.result(try observation("Эта ветка всё-таки закрыта до конца месяца!")).comment)
        XCTAssertNil(request.result(try observation("Трамваи остановлены", detail: "Трамваи остановлены")).comment)
        XCTAssertNil(request.result(try observation("Предлагаю метро", detail: "  ")).comment)
        XCTAssertNil(request.result(try observation(prompt)).comment)
        let unfinished = #"{"detail":"На карте ремонт","comment":"Обойди через парк."#
        XCTAssertNil(request.result(Reply(text: unfinished)).comment)
        XCTAssertEqual(request.result(Reply(text: unfinished + "\"")).comment, "Обойди через парк.")
        XCTAssertNil(request.result(Reply(text: unfinished + "\" лишний текст")).comment)
        XCTAssertNil(request.result(Reply(text: #"{"comment":"Не хватает наблюдения""#)).comment)
        let line = "Через парк пешком получится даже быстрее трамвая."
        XCTAssertEqual(request.result(try observation(line, detail: "До центра 12 минут по зелёной аллее")).comment, line)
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

    func testFingerprintIgnoresCaretButDetectsNewContent() throws {
        func sample(caret: Bool, page: Bool) throws -> ScreenFingerprint {
            let context = try XCTUnwrap(CGContext(data: nil, width: 660, height: 480, bitsPerComponent: 8, bytesPerRow: 660,
                                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 660, height: 480))
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(CGRect(x: 40, y: 200, width: 240, height: 20))
            if caret { context.fill(CGRect(x: 282, y: 200, width: 2, height: 20)) }
            if page { context.fill(CGRect(x: 45, y: 250, width: 375, height: 130)) }
            return try XCTUnwrap(ScreenFingerprint(XCTUnwrap(context.makeImage())))
        }
        let base = try sample(caret: false, page: false)
        XCTAssertFalse(base.isUniform)
        XCTAssertTrue(try base.resembles(sample(caret: true, page: false)))
        XCTAssertFalse(try base.resembles(sample(caret: false, page: true)))
    }

    func testBlankWindowDoesNotSpendAnAutomaticVisionRequest() async throws {
        let f = try await ScreenFixture([
            { _, _ in Reply(text: "Проверим расписание.") },
            { _, _ in XCTFail("No details on screen"); return Reply(text: "[SKIP]") }
        ])
        defer { f.close() }
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 400,
                                             space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        bitmap.setFillColor(gray: 1, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        f.clock.fingerprint = try XCTUnwrap(ScreenFingerprint(XCTUnwrap(bitmap.makeImage())))
        f.enable(duration: 15)
        try await f.ask()
        try await f.data.wait { !f.clock.waits.isEmpty }
        f.clock.advance(15)
        try await f.data.wait { f.comments.state == .off }
        XCTAssertTrue(f.comments.lastCheck?.contains("нет видимых деталей") == true)
        XCTAssertEqual(f.clock.count, 1)
        XCTAssertEqual(f.speaker.replies.count, 1)
    }

    func testPauseAndTypedDraftCancelScheduledWorkWithoutRestart() async throws {
        let f = try await ScreenFixture([{ _, _ in Reply(text: "Ответ.") }])
        defer { f.close() }
        f.enable(duration: 120)
        try await f.ask()
        try await f.data.wait { f.clock.waits.count == 1 }
        f.comments.setPause(1)
        try await f.data.wait { f.clock.waits.count == 2 }
        f.clock.advance(60)
        try await f.data.wait { f.clock.waits.count == 3 }
        XCTAssertEqual(f.comments.state, .waiting)
        XCTAssertEqual(f.clock.count, 0)
        f.workspace.chat.draft = "Сейчас пишу сам"
        f.clock.advance(20)
        XCTAssertEqual(f.comments.state, .off)
        XCTAssertEqual(f.clock.count, 0)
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
        guard messages.contains(where: { !$0.images.isEmpty }) else {
            if let look { return Reply(text: "", calls: [look]) }
            return Reply(text: "Обычный ответ.")
        }
        XCTAssertFalse(thinking)
        XCTAssertNotNil(options.projector)
        XCTAssertTrue(options.releaseProjector)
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
    func testMenuDisableCancelsBothBackgroundAndRequestedVisionWithoutRevivingOnEnable() async throws {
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
            try await f.data.wait(seconds: 2) { !f.voice.active && !f.workspace.blocked }
            for _ in 0..<100 {
                if await engine.cancellationSeen { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let cancelled = await engine.cancellationSeen
            XCTAssertTrue(cancelled)
            XCTAssertTrue(f.comments.enabled)
            XCTAssertNil(f.comments.nextCheck)
            XCTAssertEqual(f.clock.count, 1)
            XCTAssertFalse(f.workspace.chat.items.contains { $0.screenComment == true || $0.text.contains("старого окна") })
        }
    }

    func testChangingWindowDuringInferenceRejectsReplyAndDoesNotScheduleAnotherLook() async throws {
        let engine = SuspendedVisionEngine(look: ToolCall(name: ScreenCommentControl.look.name, arguments: [:]))
        let f = try await ScreenFixture([], engine: engine)
        defer { f.close() }
        f.enable()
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
        f.clock.current = false
        await engine.release()
        try await f.data.wait { !f.voice.active }
        XCTAssertTrue(f.speaker.replies.last?.contains("Окно сменилось") == true)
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
