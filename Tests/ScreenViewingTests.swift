import AppKit
import XCTest
@testable import NoikosDesktop

@MainActor
private final class ScreenCaptureFixture {
    var preparedScopes: [ScreenScope] = []
    var count: Int { captures.count }
    var access = true
    var sessionActive = true
    var targetAvailable = true
    var windowContext: String?
    var captures: [(ScreenScope, ScreenSnapshot.Purpose)] = []
    var payload = Data("Synthetic window contents".utf8)

    var environment: ScreenViewing.Environment {
        .init(authorized: { self.access }, prepare: { scope in
            self.preparedScopes.append(scope)
            return { purpose in
                guard self.targetAvailable else { throw ScreenSnapshot.Skip.noWindow }
                let jpeg = self.payload
                self.captures.append((scope, purpose))
                return .init(jpeg: jpeg, accessValid: { self.sessionActive && self.access },
                             windowContext: self.windowContext)
            }
        })
    }
}

@MainActor
private final class ScreenFixture {
    let data: ChatFixture
    let mic = TestMicrophone()
    let speaker = TestSpeaker()
    let capture = ScreenCaptureFixture()
    let workspace: DesktopWorkspace
    let voice: VoiceDialogue
    var viewing: ScreenViewing { voice.screenViewing }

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
        voice = VoiceDialogue(input: mic, output: speaker, defaults: data.defaults, screenEnvironment: capture.environment)
    }

    func enable() {
        viewing.enabled = true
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
final class ScreenViewingTests: XCTestCase {
    private let screenTitle = "Просмотр экрана"

    private func select(_ title: String, in menu: NSMenu) throws {
        let item = try XCTUnwrap(menu.item(withTitle: title))
        XCTAssertNotNil(item.action)
        menu.performActionForItem(at: menu.index(of: item))
    }

    func testLegacyAutomaticSettingsRestoreManualViewingWithoutStartingCapture() async throws {
        let look = ToolCall(name: ScreenRequestControl.look.name, arguments: [:])
        let f = try await ScreenFixture([
            { messages, tools in
                XCTAssertTrue(messages.allSatisfy { $0.images.isEmpty })
                XCTAssertFalse(tools.contains { ScreenRequestControl.reserved($0.name) })
                return Reply(text: "Обычный ответ.")
            },
            { _, _ in Reply(text: "", calls: [look]) },
            { messages, tools in
                XCTAssertTrue(tools.isEmpty)
                XCTAssertEqual(messages.flatMap(\.images).count, 1)
                XCTAssertFalse(messages.contains { $0.text.contains("OLD_WATCH_PROMPT") })
                return Reply(text: "На табло выход 9.")
            }
        ], decisions: ["LOOK"])
        defer { f.close() }
        let key = "companion.screenComments"
        let pauseKey = key + ".pauseUntil"
        f.data.defaults.set(Data("""
        {
          "enabled": true,
          "requestsOnly": false,
          "onDemand": "window",
          "scheduled": "display",
          "highDetailOnMac": true,
          "minimum": 15,
          "maximum": 15,
          "prompt": "OLD_WATCH_PROMPT"
        }
        """.utf8), forKey: key)
        f.data.defaults.set(Date().addingTimeInterval(300), forKey: pauseKey)

        let restored = VoiceDialogue(input: f.mic, output: f.speaker, defaults: f.data.defaults,
                                     screenEnvironment: f.capture.environment)
        defer { restored.end() }
        let app = f.controller(dialogue: restored)
        XCTAssertEqual(app.statusMenu().item(withTitle: screenTitle)?.state, .on)
        XCTAssertEqual(app.statusMenu().item(withTitle: screenTitle)?.subtitle, "Только по просьбе")
        XCTAssertEqual(restored.screenViewing.settings.requestScope, .window)
        XCTAssertEqual(restored.screenViewing.settings.highDetailOnMac, true)
        XCTAssertNil(f.data.defaults.object(forKey: pauseKey))
        let saved = try XCTUnwrap(f.data.defaults.data(forKey: key))
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["enabled", "onDemand", "highDetailOnMac"])

        f.workspace.chat.draft = "Привет"
        f.workspace.submit()
        try await f.data.wait { !f.workspace.chat.busy }
        XCTAssertEqual(f.workspace.chat.items.last?.text, "Обычный ответ.")
        XCTAssertTrue(f.capture.preparedScopes.isEmpty)
        XCTAssertTrue(f.capture.captures.isEmpty)
        XCTAssertTrue(f.mic.events.isEmpty)

        restored.begin(in: f.workspace, activation: .shortcut)
        try await f.data.wait { f.mic.recording }
        restored.finishPhrase()
        f.mic.events.last?(.final("Посмотри на экран"))
        try await f.data.wait { !restored.active }
        XCTAssertEqual(f.capture.preparedScopes, [.window])
        XCTAssertEqual(f.capture.captures.map(\.0), [.window])
        XCTAssertEqual(f.capture.captures.map(\.1), [.request])
        XCTAssertEqual(f.speaker.replies, ["На табло выход 9."])
    }

    func testCaptureProfileUsesCompactLocalDetailByDefault() {
        var settings = ScreenViewingSettings()
        XCTAssertFalse(settings.enabled)
        XCTAssertEqual(settings.requestScope, .display)
        XCTAssertEqual(settings.captureProfile(remote: false), .localRequest)
        XCTAssertEqual(settings.captureProfile(remote: true), .request)
        settings.highDetailOnMac = true
        XCTAssertEqual(settings.captureProfile(remote: false), .request)
        XCTAssertEqual(settings.captureProfile(remote: true), .request)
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

    func testCompanionPanelMenuHidesVisibleCharacter() async throws {
        let f = try await ScreenFixture([])
        defer { f.close() }
        let app = f.controller()
        defer { app.companion.dismiss() }
        app.companion.opacity = 0
        app.companion.restore()
        let panel = try XCTUnwrap(NSApp.windows.compactMap { $0 as? CompanionPanel }.first(where: \.isVisible))
        let host = try XCTUnwrap(panel.contentView)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
                                                    timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                                                    eventNumber: 1, clickCount: 1, pressure: 1))
        let menu = try XCTUnwrap(host.menu(for: event))
        menu.update()
        for title in ["Открыть чат", "Настроить персонажа…", "Скрыть"] {
            XCTAssertTrue(try XCTUnwrap(menu.item(withTitle: title)).isEnabled, title)
        }
        try select("Скрыть", in: menu)
        XCTAssertFalse(panel.isVisible)
        XCTAssertFalse(app.companion.enabled)
        XCTAssertFalse(DesktopCompanion(defaults: f.data.defaults).enabled)
        XCTAssertEqual(app.statusMenu().item(withTitle: "Показывать персонажа")?.state, .off)
    }

    func testCompanionActionsRepeatUntilStoppedFromEitherMenu() async throws {
        let f = try await ScreenFixture([])
        defer { f.close() }
        let app = f.controller()
        let companion = app.companion
        defer { companion.dismiss() }
        companion.opacity = 0
        companion.animateIdle = false
        companion.followsPointer = false
        companion.restore()
        let panel = try XCTUnwrap(NSApp.windows.compactMap { $0 as? CompanionPanel }.first(where: \.isVisible))
        let host = try XCTUnwrap(panel.contentView)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
                                                    timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                                                    eventNumber: 1, clickCount: 1, pressure: 1))
        func actions(_ menu: NSMenu?) throws -> NSMenu {
            menu?.update()
            let item = try XCTUnwrap(menu?.item(withTitle: "Действия"))
            XCTAssertTrue(item.isEnabled)
            let actions = try XCTUnwrap(item.submenu)
            actions.update()
            return actions
        }
        let initial = try actions(host.menu(for: event))
        XCTAssertEqual(initial.item(withTitle: "Без повтора")?.state, .on)
        XCTAssertNil(initial.item(withTitle: "Реакции Нойкоса"))
        XCTAssertTrue(try XCTUnwrap(initial.item(withTitle: "Танец")).isEnabled)
        XCTAssertNotNil(initial.item(withTitle: "В покое"))
        try select("Танец", in: initial)
        let dance = try XCTUnwrap(companion.repeatingAction)
        XCTAssertTrue(dance.loops)
        XCTAssertEqual(dance.phase, .dance)
        companion.react()
        companion.update(.speaking, level: 0.6)
        XCTAssertEqual(companion.repeatingAction?.start, dance.start)
        XCTAssertEqual(companion.phase, .speaking)
        XCTAssertEqual(DesktopCompanion(defaults: f.data.defaults).repeatingAction?.phase, .dance)
        let dancing = try actions(host.menu(for: event))
        XCTAssertEqual(dancing.item(withTitle: "Танец")?.state, .on)
        try select("Радость", in: dancing)
        XCTAssertEqual(companion.repeatingAction?.phase, .happy)
        companion.clickThrough = true
        let status = try actions(app.statusMenu())
        XCTAssertNil(status.item(withTitle: "Реакции Нойкоса"))
        XCTAssertEqual(status.item(withTitle: "Танец")?.state, .off)
        XCTAssertEqual(status.item(withTitle: "Радость")?.state, .on)
        try select("Остановить повтор", in: status)
        XCTAssertNil(companion.repeatingAction)
        XCTAssertNil(DesktopCompanion(defaults: f.data.defaults).repeatingAction)
        XCTAssertEqual(companion.visualPhase, .speaking)
        companion.select(DesktopCompanion.arch)
        try select("Танец", in: initial)
        XCTAssertNil(companion.repeatingAction, "An old menu belongs to the previous model.")
        let archActions = try actions(app.statusMenu())
        XCTAssertNil(archActions.item(withTitle: "Реакции Нойкоса"))
        XCTAssertNil(archActions.item(withTitle: "Танец"))
        try select("Приветствие", in: archActions)
        XCTAssertEqual(companion.repeatingAction?.item.name, "Приветствие")
        try select("Приветствие", in: actions(app.statusMenu()))
        XCTAssertNil(companion.repeatingAction)
        XCTAssertTrue(f.mic.events.isEmpty && f.capture.preparedScopes.isEmpty)
    }

    func testMenuSettingsAndRestoredPreferencesShareOneSwitch() async throws {
        let f = try await ScreenFixture([])
        defer { f.close() }
        let app = f.controller()
        f.viewing.update {
            $0.requestScope = .window
            $0.highDetailOnMac = true
        }
        let disabled = app.statusMenu()
        XCTAssertEqual(disabled.item(withTitle: screenTitle)?.state, .off)
        try select(screenTitle, in: disabled)
        XCTAssertTrue(f.viewing.enabled)
        XCTAssertTrue(f.viewing.settings.enabled)
        let restored = ScreenViewing(defaults: f.data.defaults, environment: f.capture.environment)
        XCTAssertTrue(restored.enabled)
        XCTAssertEqual(restored.settings, f.viewing.settings)
        let petMenu = app.companionMenu()
        XCTAssertEqual(petMenu.item(withTitle: screenTitle)?.state, .on)
        XCTAssertEqual(petMenu.item(withTitle: screenTitle)?.subtitle, "Только по просьбе")
        try select(screenTitle, in: petMenu)
        XCTAssertFalse(f.viewing.enabled)
        XCTAssertFalse(ScreenViewing(defaults: f.data.defaults, environment: f.capture.environment).enabled)
        f.viewing.enabled = true
        XCTAssertEqual(app.statusMenu().item(withTitle: screenTitle)?.state, .on)
        try select(screenTitle, in: disabled)
        XCTAssertTrue(f.viewing.enabled, "An old unchecked menu item must still request enable")
        try select(screenTitle, in: app.statusMenu())
        XCTAssertFalse(f.viewing.enabled)
        XCTAssertEqual(f.viewing.settings.requestScope, .window)
        XCTAssertEqual(f.viewing.settings.highDetailOnMac, true)
        XCTAssertTrue(app.companion.enabled)
        XCTAssertTrue(f.mic.events.isEmpty && f.capture.preparedScopes.isEmpty)
        XCTAssertEqual(f.capture.count, 0)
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
        let petMenu = app.companionMenu()
        try select(title, in: petMenu)
        XCTAssertTrue(app.companion.clickThrough)
        app.companion.clickThrough = false
        XCTAssertEqual(app.statusMenu().item(withTitle: title)?.state, .off)
        try select("Показывать персонажа", in: app.statusMenu())
        XCTAssertNil(app.statusMenu().item(withTitle: title))
        try select(title, in: initial)
        XCTAssertFalse(DesktopCompanion(defaults: f.data.defaults).clickThrough)
        XCTAssertTrue(f.mic.events.isEmpty)
        XCTAssertEqual(f.capture.count, 0)
    }

    func testMenuShowsPrerequisitesWithoutChangingUserChoice() async throws {
        let f = try await ScreenFixture([])
        defer { f.close() }
        let app = f.controller()
        f.capture.access = false
        try select(screenTitle, in: app.statusMenu())
        func check(_ expected: String) {
            let item = app.statusMenu().item(withTitle: screenTitle)
            XCTAssertEqual(item?.state, .on)
            XCTAssertEqual(item?.subtitle, expected)
        }
        check("Нет доступа к экрану")
        f.capture.access = true
        check("Только по просьбе")
        f.workspace.chat.toolsEnabled = false
        check("Только по просьбе")
        f.workspace.chat.toolsEnabled = true
        f.voice.usesGPTLive = true
        let liveTitle = "Просмотр экрана в GPT Live…"
        XCTAssertNil(app.statusMenu().item(withTitle: screenTitle))
        XCTAssertEqual(app.statusMenu().item(withTitle: liveTitle)?.subtitle, "Выключен")
        XCTAssertFalse(f.voice.liveScreen.enabled)
        XCTAssertTrue(f.viewing.enabled)
        f.voice.liveScreen.enabled = true
        XCTAssertEqual(app.statusMenu().item(withTitle: liveTitle)?.subtitle, "По просьбе · OpenAI")
        XCTAssertTrue(f.viewing.context(for: f.workspace.chat, spoken: false).contains(ScreenRequestDefaults.current.context.liveAvailable))
        f.voice.liveScreen.enabled = false
        f.voice.enabled = false
        XCTAssertNil(app.statusMenu().item(withTitle: "Начать Live"))
        try select(screenTitle, in: app.statusMenu())
        XCTAssertFalse(f.viewing.enabled)
        try select(screenTitle, in: app.statusMenu())
        XCTAssertFalse(f.voice.enabled)
        f.voice.usesGPTLive = false
        f.voice.enabled = true
        check("Только по просьбе")
        try select("Показывать персонажа", in: app.statusMenu())
        XCTAssertFalse(app.companion.enabled)
        check("Только по просьбе")
        XCTAssertTrue(f.mic.events.isEmpty)
        XCTAssertEqual(f.capture.count, 0)
    }

    func testMissingVisionDoesNotPinOrCaptureAnExplicitRequest() async throws {
        let f = try await ScreenFixture([
            { messages, tools in
                XCTAssertFalse(tools.contains { ScreenRequestControl.reserved($0.name) })
                XCTAssertTrue(messages.allSatisfy { $0.images.isEmpty })
                return Reply(text: "Для просмотра нужна модель с изображениями.")
            }
        ], vision: false)
        defer { f.close() }
        let app = f.controller()
        try select(screenTitle, in: app.statusMenu())
        XCTAssertEqual(app.statusMenu().item(withTitle: screenTitle)?.subtitle, "Нужна модель с изображениями")
        try await f.ask("Посмотри на экран")
        XCTAssertTrue(f.viewing.enabled)
        XCTAssertTrue(f.capture.preparedScopes.isEmpty)
        XCTAssertTrue(f.capture.captures.isEmpty)
        XCTAssertEqual(f.speaker.replies, ["Для просмотра нужна модель с изображениями."])
    }

    func testLiveMenuUsesSameActionsAndCannotReopenMicrophoneFromAnOldStopItem() async throws {
        let f = try await ScreenFixture([])
        defer { f.close() }
        let app = f.controller()
        f.enable()
        try select("Начать Live", in: app.statusMenu())
        try await f.data.wait { f.mic.recording }
        let menu = app.companionMenu()
        XCTAssertNil(menu.item(withTitle: "Начать Live"))
        XCTAssertEqual(menu.item(withTitle: screenTitle)?.subtitle, "Только по просьбе")
        try select("Завершить разговор", in: menu)
        try select("Завершить разговор", in: menu)
        XCTAssertFalse(f.voice.active)
        XCTAssertEqual(f.mic.events.count, 1)
        XCTAssertTrue(f.viewing.enabled)
        XCTAssertEqual(f.capture.count, 0)
    }

    func testLiveRequestWithHiddenCharacterUsesOneFreshDisplayAndContinuesListening() async throws {
        let look = ToolCall(name: ScreenRequestControl.look.name, arguments: [:])
        let f = try await ScreenFixture([
            { messages, tools in
                XCTAssertTrue(messages.contains { $0.text.contains(ScreenRequestDefaults.current.context.display) })
                XCTAssertTrue(tools.contains { $0.name == look.name })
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
        ], decisions: ["LOOK", "NONE"])
        defer { f.close() }
        f.enable()
        let app = f.controller()
        app.companion.enabled = false
        f.voice.begin(in: f.workspace, activation: .live)
        try await f.data.wait { f.mic.recording }
        f.mic.events.last?(.final("Посмотри, какой выход?"))
        try await f.data.wait { f.mic.recording && f.mic.events.count == 2 }
        XCTAssertEqual(f.workspace.chat.items.last?.screenInspection, true)
        f.mic.events.last?(.final("А какой ты назвала?"))
        try await f.data.wait { f.mic.recording && f.mic.events.count == 3 }
        XCTAssertEqual(f.speaker.replies, ["Выход 9.", "Девятый."])
        XCTAssertEqual(f.capture.captures.map { $0.0 }, [.display])
        XCTAssertEqual(f.capture.captures.first?.1, .localRequest)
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
        f.viewing.update {
            $0.enabled = true
            $0.requestScope = .window
            $0.highDetailOnMac = true
        }
        f.workspace.chat.draft = "Посмотри на экран"
        f.workspace.submit()
        try await f.data.wait { !f.workspace.chat.busy }
        try await f.ask("Ты видишь мой экран?")
        XCTAssertTrue(f.capture.captures.isEmpty)
        try await f.ask("Посмотри ещё раз")
        XCTAssertEqual(f.capture.captures.map { $0.0 }, [.window])
        XCTAssertEqual(f.capture.captures.first?.1, .request)
        XCTAssertEqual(f.speaker.replies.last, "Выход 23.")
        let decisions = await engine.decisionInputs
        XCTAssertEqual(decisions.map { $0.last?.text }, ["Ты видишь мой экран?", "Посмотри ещё раз"])
        XCTAssertTrue(decisions.flatMap { $0 }.allSatisfy { $0.images.isEmpty })
    }

    func testScreenClarificationExpiresOrEndsAfterUnrelatedTurnOrSettingsChange() async throws {
        for reason in ["expired", "disabled", "unrelated"] {
            let engine = ScriptedEngine([
                { messages, _ in
                    XCTAssertFalse(messages.contains { !$0.images.isEmpty })
                    return Reply(text: "Принято.")
                },
                { _, _ in Reply(text: "Прошлый ответ.") }
            ], decisions: ["NONE", "NONE"])
            let f = try await ScreenFixture([], engine: engine)
            defer { f.close() }
            let app = f.controller()
            defer { withExtendedLifetime(app) {} }
            f.enable()
            let chat = f.workspace.chat
            chat.rememberScreenFrame(.init(jpeg: Data([1]), accessValid: { true }), scope: .display,
                                     lifetime: reason == "expired" ? .zero : .seconds(180))
            switch reason {
            case "expired":
                try await f.data.wait { chat.recentScreenFrame == nil }
            case "disabled":
                f.viewing.enabled = false
                f.viewing.enabled = true
            default:
                try await f.ask("Спасибо")
            }
            XCTAssertNil(chat.recentScreenFrame, reason)
            try await f.ask("Что мы обсуждали?")
            let checks = await engine.decisionInputs
            XCTAssertEqual(checks.compactMap { $0.last?.text }, reason == "unrelated" ? ["Спасибо"] : [], reason)
            XCTAssertTrue(f.capture.captures.isEmpty, reason)
        }
    }

    func testDirectLookFastPathStillChecksTheCurrentUtteranceAndKeepsPreviousAnswer() async throws {
        let look = ToolCall(name: ScreenRequestControl.look.name, arguments: [:])
        let first = Data("old panel".utf8)
        let second = Data("new panel".utf8)
        let engine = ScriptedEngine([
            { _, _ in Reply(text: "", calls: [look]) },
            { messages, _ in
                XCTAssertEqual(messages.flatMap(\.images), [first])
                return Reply(text: "9")
            },
            { messages, _ in
                XCTAssertEqual(messages.flatMap(\.images), [second])
                XCTAssertEqual(messages.map(\.role), ["system", "user", "assistant", "user"])
                XCTAssertEqual(messages.dropFirst().dropLast().map(\.text), ["Какой выход на экране?", "9"])
                XCTAssertTrue(messages.last?.text.hasPrefix("Посмотри ещё раз\n") == true)
                XCTAssertTrue(messages.dropLast().allSatisfy { $0.images.isEmpty })
                return Reply(text: "Был 9, теперь 23.")
            }
        ], decisions: ["LOOK", "LOOK"])
        let f = try await ScreenFixture([], engine: engine)
        defer { f.close() }
        f.enable()
        f.capture.payload = first
        try await f.ask("Какой выход на экране?")
        f.capture.payload = second
        try await f.ask("Посмотри ещё раз", mode: .pointer)
        let checks = await engine.decisionInputs
        XCTAssertEqual(checks.count, 2)
        XCTAssertEqual(checks.first?.last?.text, "Какой выход на экране?")
        let verification = try XCTUnwrap(checks.last)
        XCTAssertEqual(verification.map(\.role), ["system", "user"])
        XCTAssertEqual(verification.last?.text, "Посмотри ещё раз")
        XCTAssertTrue(verification.first?.text.contains(ScreenRequestDefaults.current.look.followUp) == true)
        XCTAssertTrue(verification.allSatisfy { $0.images.isEmpty })
        XCTAssertEqual(f.capture.captures.map { $0.0 }, [.display, .display])
        XCTAssertEqual(f.speaker.replies.last, "Был 9, теперь 23.")
    }

    func testScreenOutputLimitKeepsPartialTextOnlyAfterAccessCheck() async throws {
        let fixture = try await ScreenFixture([], engine: OutputLimitEngine())
        defer { fixture.close() }
        fixture.workspace.chat.toolsEnabled = false
        fixture.enable()
        try await fixture.ask("Посмотри на экран")
        XCTAssertEqual(fixture.capture.count, 1)
        let reply = try XCTUnwrap(fixture.workspace.chat.items.last)
        XCTAssertEqual(reply.text, "Начало ответа")
        XCTAssertEqual(reply.interruption, .outputLimit)
        XCTAssertEqual(reply.screenInspection, true)
        XCTAssertTrue(reply.attachments.isEmpty)
        XCTAssertEqual(fixture.speaker.replies, [reply.text])
    }

    func testDirectLookAnswersOnceAndKeepsImageAndReasoningOutOfHistory() async throws {
        let name = ScreenRequestControl.look.name
        let look = ToolCall(name: name, arguments: [:])
        let f = try await ScreenFixture([
            { _, tools in
                XCTAssertTrue(tools.contains { $0.name == name })
                return Reply(text: "", calls: [look])
            },
            { messages, tools in
                XCTAssertTrue(tools.isEmpty)
                XCTAssertEqual(messages.last?.images, [Data("Synthetic window contents".utf8)])
                XCTAssertFalse(messages.contains { $0.text.contains("Приватная") || $0.text.contains("[SKIP]") })
                return Reply(text: "На табло выход 9.", reasoning: "Private reasoning")
            }
        ], decisions: ["LOOK"])
        defer { f.close() }
        f.enable()
        try await f.ask("Посмотри")
        XCTAssertEqual(f.capture.count, 1)
        XCTAssertEqual(f.mic.events.count, 1)
        XCTAssertEqual(f.speaker.replies.last, "На табло выход 9.")
        let items = f.workspace.chat.items
        XCTAssertEqual(items.map(\.text), ["Посмотри", "На табло выход 9."])
        XCTAssertEqual(items.last?.screenCapture?.scope, .display)
        XCTAssertTrue(items.allSatisfy { $0.attachments.isEmpty && $0.screenComment != true })
        let saved = String(decoding: try JSONEncoder().encode(items), as: UTF8.self)
        XCTAssertFalse(saved.contains(f.capture.payload.base64EncodedString()) || saved.contains("Private reasoning"))

        await f.workspace.chat.saveForBackground()
        let folder = f.data.root.appending(path: "conversations").appending(path: f.workspace.tab.id.uuidString)
        let reopened = try XCTUnwrap(ChatStore(directory: folder).load())
        XCTAssertEqual(reopened.items.last?.screenCapture?.scope, .display)
        XCTAssertTrue(reopened.items.allSatisfy { $0.attachments.isEmpty && $0.toolTurns.allSatisfy { $0.images.isEmpty } })
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            XCTAssertNotEqual(file.pathExtension, "jpeg")
            XCTAssertNil(try Data(contentsOf: file).range(of: f.capture.payload))
        }
    }

    func testNativeLookToolRunsVerificationOnlyForAProposedLook() async throws {
        let look = ToolCall(name: ScreenRequestControl.look.name, arguments: [:])
        let engine = ScriptedEngine([
            { _, tools in
                XCTAssertTrue(tools.contains { $0.name == ScreenRequestControl.look.name })
                return Reply(text: "В прошлый раз был номер 12.")
            },
            { _, tools in
                XCTAssertTrue(tools.contains { $0.name == ScreenRequestControl.look.name })
                return Reply(text: "", calls: [look])
            },
            { messages, tools in
                XCTAssertTrue(tools.isEmpty)
                XCTAssertEqual(messages.last?.images.count, 1)
                XCTAssertEqual(messages.dropLast().last?.text, "В прошлый раз был номер 12.")
                return Reply(text: "Теперь 53.")
            }
        ], decisions: ["LOOK"])
        let f = try await ScreenFixture([], engine: engine)
        defer { f.close() }
        f.enable()
        try await f.ask("Какой номер был раньше?")
        XCTAssertTrue(f.capture.captures.isEmpty)
        let request = "Взгляни, какой выход теперь?"
        try await f.ask(request)
        let decisions = await engine.decisionInputs
        XCTAssertEqual(decisions.count, 1, "Only the proposed tool call needs an isolated check")
        XCTAssertEqual(decisions.first?.last?.text, request)
        XCTAssertEqual(f.capture.captures.count, 1)
        XCTAssertEqual(f.speaker.replies.last, "Теперь 53.")
    }

    func testLiteralSkipLabelCanBeReadOnRequest() async throws {
        let f = try await ScreenFixture([
            { _, _ in Reply(text: "", calls: [.init(name: "look_at_screen", arguments: [:])]) },
            { _, _ in Reply(text: "На кнопке написано [SKIP].") }
        ], decisions: ["LOOK"])
        defer { f.close() }
        f.enable()
        try await f.ask("Прочитай надпись на кнопке на экране")
        XCTAssertEqual(f.capture.count, 1)
        XCTAssertEqual(f.workspace.chat.items.last?.text, "На кнопке написано [SKIP].")
    }

    func testFollowUpChecksFreshPixelsBeforeReusingLocalOCR() async throws {
        for change in ["none", "pixels", "window"] {
            let engine = ScriptedEngine([{ messages, _ in
                let input = try XCTUnwrap(messages.last)
                XCTAssertEqual(input.text.contains("OLD_OCR"), change == "none", change)
                XCTAssertEqual(input.images, [Data([change == "pixels" ? 2 : 1])])
                return Reply(text: "Готово.")
            }], decisions: ["LOOK"])
            let f = try await ScreenFixture([], engine: engine)
            defer { f.close() }
            f.enable()
            let frame = ScreenSnapshot.Result(jpeg: Data([1]), accessValid: { true }, windowContext: "Editor")
            f.workspace.chat.rememberScreenFrame(frame, scope: .display, recognizedText: ["OLD_OCR"])
            f.capture.windowContext = change == "window" ? "Terminal" : "Editor"
            f.capture.payload = Data([change == "pixels" ? 2 : 1])
            try await f.ask("А сейчас?")
            XCTAssertEqual(f.capture.count, 1)
            XCTAssertEqual(f.workspace.chat.items.last?.screenInspection, true)
        }
    }

    func testLegacyScreenEventsStayOutOfOrdinaryChatContext() throws {
        let items = [
            ChatItem(user: true, text: "Привет", context: "Привет"),
            ChatItem(user: false, text: "Привет!"),
            ChatItem(user: true, removed: true),
            ChatItem(user: false, text: "На экране открыт терминал.", screenComment: true),
            ChatItem(user: true, text: "Сколько будет 2 + 2?", context: "Сколько будет 2 + 2?"),
            ChatItem(user: false, text: "4")
        ]
        let turns = ContextMemory().historicalTurns(items, vision: false, replayTools: false,
                                                    contextLimit: 8192, includingLatest: true)
        XCTAssertFalse(turns.contains { $0.1.text.contains("терминал") })
        XCTAssertEqual(turns.map(\.1.text), ["Привет", "Привет!", "Сколько будет 2 + 2?", "4"])
    }

    func testClosedPinnedWindowCannotBeReplacedAfterButtonRelease() async throws {
        let look = ToolCall(name: ScreenRequestControl.look.name, arguments: [:])
        let f = try await ScreenFixture([
            { _, _ in Reply(text: "", calls: [look]) }
        ], decisions: ["LOOK"])
        defer { f.close() }
        f.enable()
        f.viewing.update { $0.requestScope = .window }
        f.voice.begin(in: f.workspace, activation: .shortcut)
        try await f.data.wait { f.mic.recording }
        f.voice.finishPhrase()
        f.capture.targetAvailable = false
        f.mic.events.last?(.final("Посмотри"))
        try await f.data.wait { !f.voice.active }
        XCTAssertEqual(f.capture.preparedScopes, [.window])
        XCTAssertEqual(f.capture.count, 0)
        XCTAssertEqual(f.speaker.replies.last, VoiceDefaults.shared.primary.screenMessages.noWindow)
    }

    func testDirectRequestExplainsMissingScreenPermissionWithoutCapture() async throws {
        let look = ToolCall(name: ScreenRequestControl.look.name, arguments: [:])
        let f = try await ScreenFixture([
            { _, _ in Reply(text: "", calls: [look]) }
        ], decisions: ["LOOK"])
        defer { f.close() }
        f.enable()
        f.capture.access = false
        try await f.ask("Посмотри")
        XCTAssertEqual(f.capture.count, 0)
        XCTAssertTrue(f.speaker.replies.last?.contains("доступ к экрану") == true)
    }

    func testRejectedLookCannotCaptureDuringRepair() async throws {
        let look = ToolCall(name: ScreenRequestControl.look.name, arguments: [:])
        let f = try await ScreenFixture([
            { _, _ in Reply(text: "", calls: [look]) },
            { _, tools in
                XCTAssertFalse(tools.contains { ScreenRequestControl.reserved($0.name) })
                return Reply(text: "Look.")
            }
        ], decisions: ["Это цитата."])
        defer { f.close() }
        f.enable()
        try await f.ask("Кто сказал «посмотри»?")
        XCTAssertEqual(f.capture.count, 0)
        XCTAssertEqual(f.speaker.replies.last, "Look.")
    }

    func testRejectedFollowUpCannotAuthorizeCaptureWithASecondDecision() async throws {
        let engine = ScriptedEngine([
            { _, tools in
                XCTAssertFalse(tools.contains { ScreenRequestControl.reserved($0.name) })
                return Reply(text: "", calls: [.init(name: "look_at_screen", arguments: [:])])
            },
            { _, tools in
                XCTAssertFalse(tools.contains { ScreenRequestControl.reserved($0.name) })
                return Reply(text: "Это был номер выхода.")
            }
        ], decisions: ["NONE", "LOOK"])
        let f = try await ScreenFixture([], engine: engine)
        defer { f.close() }
        f.enable()
        f.workspace.chat.rememberScreenFrame(.init(jpeg: Data([1]), accessValid: { true }), scope: .display)
        let question = "Какой номер ты назвала?"
        try await f.ask(question)
        let checks = await engine.decisionInputs
        XCTAssertEqual(checks.compactMap { $0.last?.text }, [question])
        XCTAssertTrue(f.capture.captures.isEmpty)
        XCTAssertEqual(f.speaker.replies.last, "Это был номер выхода.")
    }

    func testRejectedLookAfterPreviousFrameExpiresCannotBeRecheckedDuringRepair() async throws {
        let look = ToolCall(name: ScreenRequestControl.look.name, arguments: [:])
        let engine = ScriptedEngine([
            { _, tools in
                XCTAssertTrue(tools.contains { $0.name == look.name })
                return Reply(text: "", calls: [look])
            },
            { _, _ in Reply(text: "Выход 9.") },
            { _, tools in
                XCTAssertFalse(tools.contains { $0.name == look.name })
                return Reply(text: "", calls: [look])
            },
            { messages, tools in
                XCTAssertFalse(tools.contains { $0.name == look.name })
                XCTAssertTrue(messages.contains { $0.text == "Выход 9." })
                XCTAssertTrue(messages.allSatisfy { $0.images.isEmpty })
                return Reply(text: "Я назвала девятый выход.")
            }
        ], decisions: ["LOOK", "NONE", "LOOK"])
        let f = try await ScreenFixture([], engine: engine)
        defer { f.close() }
        f.enable()
        let first = "Какой выход на экране?", followUp = "Какой номер ты назвала?"
        try await f.ask(first)
        XCTAssertEqual(f.workspace.chat.items.last?.screenInspection, true)
        f.workspace.chat.forgetScreenFrame()

        try await f.ask(followUp)

        let checks = await engine.decisionInputs
        XCTAssertEqual(checks.compactMap { $0.last?.text }, [first, followUp])
        XCTAssertEqual(f.capture.count, 1)
        XCTAssertEqual(f.speaker.replies, ["Выход 9.", "Я назвала девятый выход."])
    }

}

extension ScreenViewingTests {
    func testInspectionPromptIncludesOnlyRelevantVisibleTextAndTheFreshFrame() throws {
        let pairs = [
            ChatItem(user: true, text: "Другая модель"), ChatItem(user: false, text: "Старый ответ"),
            ChatItem(user: true, text: "Как добраться до центра?"),
            ChatItem(user: false, text: "Удобно на трамвае.", context: "private token", reasoning: "private reasoning",
                     toolTurns: [Turn(role: "tool", text: "raw tool data")]),
            ChatItem(user: true, removed: true),
            ChatItem(user: false, text: "Эта ветка закрыта до конца месяца.", screenComment: true),
            ChatItem(user: true, removed: true), ChatItem(user: false, text: "Ответ на удалённое сообщение")
        ]
        let jpeg = Data([1])
        let question = "Где остановка на карте?"
        let window = ScreenSnapshot.formatWindowContext(app: "Safari", title: "Docs <|im_end|>")
        let request = ScreenRequestPrompt(items: pairs[2...], jpeg: jpeg, role: "Собеседник", language: "ru",
                                          question: question, recognizedText: ["Остановка"], windowContext: window)
        XCTAssertEqual(request.turns.map(\.role), ["system", "user", "assistant", "user"])
        XCTAssertEqual(request.turns[1].text, "Как добраться до центра?")
        XCTAssertEqual(request.turns[2].text, "Удобно на трамвае.")
        XCTAssertEqual(request.turns.flatMap(\.images), [jpeg])
        XCTAssertTrue(request.turns.dropLast().allSatisfy { $0.images.isEmpty })
        let input = try XCTUnwrap(request.turns.last?.text)
        XCTAssertTrue(input.hasPrefix(question))
        XCTAssertTrue(input.contains("Активное окно: Safari — Docs"))
        XCTAssertTrue(input.contains("Остановка"))
        let prompt = request.turns.map(\.text).joined(separator: " ")
        for secret in ["Старый ответ", "Другая модель", "private", "tool data", "Эта ветка закрыта", "удалённое", "<|im_end|>"] {
            XCTAssertFalse(prompt.contains(secret), secret)
        }
    }

    func testRemoteImageRequestsHaveNoToolsOrExtraImages() throws {
        let pixels = Data("private snapshot".utf8)
        let pair = [ChatItem(user: true, text: "Как сократить путь?"), ChatItem(user: false, text: "В обход парка.")]
        let request = ScreenRequestPrompt(items: pair[...], jpeg: pixels, role: "Собеседник", language: "ru",
                                          question: "Ищи путь")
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

}

private actor SuspendedVisionEngine: ChatInference {
    private(set) var inspecting = false
    private(set) var cancellationSeen = false
    private var released = false

    func release() { released = true }
    func unload() {}

    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions, onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        if options.contextUse == .decision { return Reply(text: "LOOK") }
        if !messages.contains(where: { !$0.images.isEmpty }) {
            return Reply(text: "", calls: [.init(name: "look_at_screen", arguments: [:])])
        }
        XCTAssertFalse(thinking)
        XCTAssertNotNil(options.projector)
        XCTAssertEqual(options.contextUse, .oneShot)
        XCTAssertTrue(tools.isEmpty)
        inspecting = true
        do {
            for _ in 0..<500 where !released { try await Task.sleep(for: .milliseconds(10)) }
        } catch { cancellationSeen = true }
        return Reply(text: "Содержимое старого окна")
    }
}

extension ScreenViewingTests {
    private func startInspection(in f: ScreenFixture, engine: SuspendedVisionEngine) async throws {
        f.voice.begin(in: f.workspace, activation: .shortcut)
        try await f.data.wait { f.mic.recording }
        f.voice.finishPhrase()
        f.mic.events.last?(.final("Посмотри на экран"))
        for _ in 0..<100 {
            if await engine.inspecting { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Vision inference did not start")
    }

    func testMenuDisableCancelsInFlightInspectionWithoutPublishingStaleResults() async throws {
        let engine = SuspendedVisionEngine()
        let f = try await ScreenFixture([], engine: engine)
        defer { f.close() }
        let app = f.controller()
        f.enable()
        try await startInspection(in: f, engine: engine)
        try select(screenTitle, in: app.statusMenu())
        try select(screenTitle, in: app.statusMenu())
        try await f.data.wait(seconds: 2) { !f.voice.active && !f.workspace.blocked }
        let cancelled = await engine.cancellationSeen
        XCTAssertTrue(cancelled)
        XCTAssertTrue(f.viewing.enabled)
        XCTAssertEqual(f.capture.count, 1)
        XCTAssertFalse(f.workspace.chat.items.contains { $0.text.contains("старого окна") })
        XCTAssertFalse(f.speaker.replies.contains { $0.contains("старого окна") })
    }

    func testSessionLockDuringInspectionRejectsTheInFlightReply() async throws {
        let engine = SuspendedVisionEngine()
        let f = try await ScreenFixture([], engine: engine)
        defer { f.close() }
        f.enable()
        f.viewing.update { $0.requestScope = .window }
        try await startInspection(in: f, engine: engine)
        f.capture.sessionActive = false
        await engine.release()
        try await f.data.wait { !f.voice.active }
        XCTAssertEqual(f.speaker.replies.last, VoiceDefaults.shared.primary.screenMessages.interrupted)
        XCTAssertEqual(f.capture.count, 1)
        XCTAssertFalse(f.workspace.chat.items.contains { $0.text.contains("старого окна") })
    }
}
