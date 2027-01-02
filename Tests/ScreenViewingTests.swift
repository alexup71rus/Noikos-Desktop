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
    var idle: TimeInterval = 0
    var retries = [Int]()
    var holdRetry = false
    var delays: [Int] = []
    var automaticChecks = 0
    var controlAutomaticChecks = false
    var expireRequest = false
    var signature: ScreenFrameSignature?

    func changeFrame(_ gray: CGFloat) throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 64, height: 36, bitsPerComponent: 8,
                                             bytesPerRow: 64, space: CGColorSpaceCreateDeviceGray(),
                                             bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.setFillColor(gray: gray, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 36))
        signature = ScreenFrameSignature(image: try XCTUnwrap(context.makeImage()), target: .window(2, 1))
    }

    var environment: ScreenViewing.Environment {
        .init(authorized: { self.access }, prepare: { scope in
            self.preparedScopes.append(scope)
            return { purpose in
                guard self.targetAvailable else { throw ScreenSnapshot.Skip.noWindow }
                let jpeg = self.payload
                self.captures.append((scope, purpose))
                return .init(jpeg: jpeg, accessValid: { self.sessionActive && self.access },
                             windowContext: self.windowContext, signature: self.signature)
            }
        }, idleSeconds: { self.idle }, waitForCheck: { delay in
            self.delays.append(delay)
            while self.controlAutomaticChecks, self.automaticChecks == 0 {
                try await Task.sleep(for: .milliseconds(10))
            }
            if self.automaticChecks > 0 { self.automaticChecks -= 1; return }
            try await Task.sleep(for: .seconds(3600))
        }, waitForTimeout: { _ in
            while !self.expireRequest { try await Task.sleep(for: .milliseconds(10)) }
        }, waitForRetry: { seconds in
            self.retries.append(seconds)
            while self.holdRetry { try await Task.sleep(for: .milliseconds(10)) }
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
         decisions: [String] = [], timing: VoiceDialogue.FeedbackTiming = .init()) async throws {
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
        voice = VoiceDialogue(input: mic, output: speaker, defaults: data.defaults, timing: timing,
                              screenEnvironment: capture.environment)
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

    func close() { viewing.endSharing(); voice.end(); data.close() }

    func controller(dialogue: VoiceDialogue? = nil) -> ApplicationController {
        _ = NSApplication.shared
        data.defaults.set(true, forKey: "companion.enabled")
        return ApplicationController(workspace: workspace, dialogue: dialogue ?? voice, companion: DesktopCompanion(defaults: data.defaults))
    }
}

@MainActor
final class ScreenViewingTests: XCTestCase {
    func testSpokenHistorySurvivesRestartBeforeFirstQuestionAndCompaction() async throws {
        let f = try await ScreenFixture([])
        defer { f.close() }
        let chat = f.workspace.chat
        let lines = (1...5).map { "Реплика \($0)." }
        let request = "Про что была первая?"
        XCTAssertEqual(f.viewing.commentContextLimit, 0)
        chat.rememberSpokenComment("Реплика")
        let first = try XCTUnwrap(chat.messages.first)
        chat.rememberSpokenComment(lines[0], replacing: first.text)
        for line in lines.dropFirst() { chat.rememberSpokenComment(line) }
        XCTAssertEqual(chat.messages.map(\.text), lines)
        XCTAssertEqual(chat.messages.first?.id, first.id)
        XCTAssertTrue(chat.hasTranscript)
        XCTAssertEqual(f.workspace.conversations.first?.title, "Комментарии к экрану")
        let ids = chat.messages.map(\.id)
        try await chat.saveForTermination()

        let reopened = f.data.workspace(ScriptedEngine([{ messages, _ in
            let current = try XCTUnwrap(messages.last)
            for line in lines { XCTAssertEqual(current.text.components(separatedBy: line).count, 2) }
            XCTAssertTrue(current.text.hasSuffix(request))
            XCTAssertTrue(current.images.isEmpty)
            return Reply(text: "Объясняю.")
        }]))
        await reopened.chat.waitForHistory()
        XCTAssertEqual(reopened.tab.id, f.workspace.tab.id)
        XCTAssertEqual(reopened.chat.messages.map(\.id), ids)
        XCTAssertTrue(reopened.chat.items.isEmpty)
        XCTAssertNil(reopened.chat.configuration)
        reopened.chat.draft = request
        reopened.submit()
        try await f.data.wait { !reopened.chat.busy }
        XCTAssertEqual(reopened.conversations.first?.title, request)
        XCTAssertEqual(reopened.chat.messages.map(\.text), lines + [request, "Объясняю."])
        let items = reopened.chat.items
        XCTAssertEqual(items.count, 2)
        let memory = ContextMemory()
        let turns = memory.historicalTurns(items, vision: true, includingLatest: true)
        let retired = ContextMemory.recapTurns(turns, items: items)
        let recap = try await memory.compressed(history: retired, limit: 8192, retainingRecent: false) { prompts in
            let dialogue = try XCTUnwrap(prompts.last?.text)
            for line in lines { XCTAssertTrue(dialogue.contains("Ассистент: Комментарий к экрану — " + line)) }
            XCTAssertTrue(dialogue.contains("Пользователь: " + request))
            return "Пять реплик о тестах."
        }
        XCTAssertEqual(recap.earlierRequests, [request])
        XCTAssertEqual(recap.start, 2)
        XCTAssertTrue(recap.prompt(system: "", history: [], current: []).first?.text.contains("Пять реплик о тестах.") == true)
        XCTAssertTrue(recap.historicalTurns(items, vision: true, includingLatest: true).isEmpty)
        var snapshot = ChatSnapshot(items: items, contextStart: 0, currentScope: "local", memory: recap,
                                    usage: 100, generating: false)
        _ = try snapshot.changeMessage(reopened.chat.messages[0], to: nil)
        XCTAssertTrue(snapshot.memory.summary.isEmpty)
        XCTAssertEqual(snapshot.items.first?.spokenContext, Array(lines.dropFirst()))
        try await reopened.chat.saveForTermination()
    }

    func testCommentEditingDeletionAndContextSelectionStayInSync() async throws {
        let f = try await ScreenFixture([{ _, _ in Reply(text: "Готово.") }])
        defer { f.close() }
        let w = f.workspace
        let id = w.tab.id
        w.chat.rememberSpokenComment("Первый")
        w.chat.rememberSpokenComment("Второй")
        w.chat.rememberSpokenComment("Третий")
        f.viewing.commentContextLimit = 1
        XCTAssertEqual(ScreenViewing(defaults: f.data.defaults).commentContextLimit, 1)
        XCTAssertEqual(w.chat.pendingCommentLines, ["Третий"])
        try await w.deleteMessage(w.chat.messages[1])
        try await w.editMessage(w.chat.messages[1], text: "Последний")
        XCTAssertEqual(w.chat.recentScreenRemarks, ["Первый", "Последний"])
        XCTAssertEqual(w.chat.pendingCommentLines, ["Последний"])
        w.chat.draft = "Поясни"
        w.submit()
        try await f.data.wait { !w.chat.busy }
        f.viewing.commentContextLimit = 0
        XCTAssertEqual(w.chat.items.first?.spokenContext, ["Последний"])
        try await w.editMessage(w.chat.messages[1], text: "Уточнение")
        await w.newChat()
        await w.select(id)
        XCTAssertEqual(w.chat.messages.map(\.text), ["Первый", "Уточнение", "Поясни", "Готово."])
        XCTAssertEqual(w.chat.items.first?.spokenContext, ["Уточнение"])
        try await w.deleteMessage(w.chat.messages[1])
        XCTAssertTrue(w.chat.items.first?.spokenContext.isEmpty == true)
        XCTAssertTrue(w.chat.recentScreenRemarks.isEmpty)
        try await w.deleteMessage(w.chat.messages[1])
        try await w.deleteMessage(w.chat.messages[1])
        XCTAssertEqual(w.chat.messages.map(\.text), ["Первый"])
        try await w.deleteMessage(w.chat.messages[0])
        XCTAssertFalse(w.chat.hasTranscript)
        XCTAssertTrue(w.conversations.isEmpty)
        w.chat.rememberSpokenComment("Отдельный комментарий")
        try await w.deleteMessage(try XCTUnwrap(w.chat.messages.first))
        XCTAssertFalse(w.chat.hasTranscript)
        XCTAssertTrue(w.conversations.isEmpty)
    }

    func testCommentMigrationAndProviderBoundary() throws {
        let data = Data(#"{"selection":"A","lines":["Замечание"]}"#.utf8)
        let old = try JSONDecoder().decode(SpokenScreenComments.self, from: data)
        XCTAssertEqual(old.remarks.map(\.text), ["Замечание"])
        XCTAssertTrue(old.forQuestion(selection: "B", limit: 0).allSatisfy { !$0.included })
        var item = ChatItem(user: true, text: "Почему?", precedingScreenComments: ["Первое", "Второе"])
        item.restoreScreenRemarks()
        XCTAssertEqual(item.screenRemarks?.map(\.text), ["Первое", "Второе"])
        XCTAssertNil(item.precedingScreenComments)
        XCTAssertEqual(item.spokenContext, ["Первое", "Второе"])
    }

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
        XCTAssertNil(app.statusMenu().item(withTitle: screenTitle))
        XCTAssertTrue(restored.screenViewing.enabled)
        XCTAssertNil(restored.screenViewing.comments)
        XCTAssertNil(restored.screenViewing.alongside)
        XCTAssertEqual(restored.screenViewing.settings.requestScope, .window)
        XCTAssertEqual(restored.screenViewing.settings.highDetailOnMac, true)
        XCTAssertNil(f.data.defaults.object(forKey: pauseKey))
        let saved = try XCTUnwrap(f.data.defaults.data(forKey: key))
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["enabled", "onDemand", "highDetailOnMac", "minimum", "maximum"])
        XCTAssertEqual(restored.screenViewing.commentInterval, 15...15)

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
        XCTAssertNotNil(status.item(withTitle: "Настройки экрана…")?.action)
        let mobile = try XCTUnwrap(status.item(withTitle: "Мобильная версия на GitHub"))
        XCTAssertEqual(commands.first { $0.title == mobile.title }?.action, mobile.action)
        XCTAssertEqual(GeneralPreferences.mobileRepository.absoluteString, "https://github.com/alexup71rus/Noikos")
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

    func testScreenSkillChoiceIsFrozenAtFirstTurnAndRevocationIsImmediate() async throws {
        let f = try await ScreenFixture([
            { _, _ in Reply(text: "Первый ответ") },
            { messages, tools in
                XCTAssertFalse(tools.contains { ScreenRequestControl.reserved($0.name) })
                XCTAssertTrue(messages.allSatisfy { $0.images.isEmpty })
                return Reply(text: "Без просмотра")
            },
            { _, _ in Reply(text: "Новый чат") }
        ])
        defer { f.close() }
        let app = f.controller()
        XCTAssertNil(app.statusMenu().item(withTitle: screenTitle))
        XCTAssertNil(app.companionMenu().item(withTitle: screenTitle))
        f.workspace.chat.draft = "Сначала текст"
        f.workspace.submit()
        try await f.data.wait { !f.workspace.blocked }
        XCTAssertEqual(f.workspace.chat.configuration?.voiceSources.screen, false)
        let old = f.workspace.tab.id
        f.viewing.update { $0.enabled = true; $0.requestScope = .window; $0.highDetailOnMac = true }
        let restored = ScreenViewing(defaults: f.data.defaults, environment: f.capture.environment)
        XCTAssertEqual(restored.settings, f.viewing.settings)
        XCTAssertTrue(restored.enabled)
        XCTAssertFalse(f.viewing.offersInspection(in: f.workspace.chat))
        XCTAssertNil(app.statusMenu().item(withTitle: "Побыть рядом"))
        XCTAssertNil(app.statusMenu().item(withTitle: "Комментарии к экрану"))
        try await f.ask("Посмотри на экран")
        XCTAssertTrue(f.capture.preparedScopes.isEmpty)
        await f.workspace.newChat()
        XCTAssertTrue(f.viewing.offersInspection(in: f.workspace.chat))
        try await f.ask("Привет")
        let current = f.workspace.tab.id
        XCTAssertEqual(f.workspace.chat.configuration?.voiceSources.screen, true)
        try select("Побыть рядом", in: app.statusMenu())
        try select("Комментарии к экрану", in: app.companionMenu())
        f.viewing.enabled = false
        XCTAssertNil(f.viewing.comments)
        XCTAssertNil(f.viewing.alongside)
        XCTAssertFalse(f.viewing.offersInspection(in: f.workspace.chat))
        f.viewing.enabled = true
        await f.workspace.select(old)
        XCTAssertEqual(f.workspace.tab.id, old)
        XCTAssertFalse(f.viewing.enabled(in: f.workspace.chat))
        await f.workspace.select(current)
        XCTAssertEqual(f.workspace.tab.id, current)
        XCTAssertTrue(f.viewing.enabled(in: f.workspace.chat))
        XCTAssertNil(f.viewing.comments)
        XCTAssertNil(f.viewing.alongside)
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
        f.enable()
        func check(_ expected: String) {
            XCTAssertNil(app.statusMenu().item(withTitle: screenTitle))
            let availability = ScreenViewingAvailability(viewing: f.viewing, dialogue: f.voice, models: f.data.models,
                                                          chat: f.workspace.chat)
            XCTAssertEqual(availability.summary, expected)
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
        f.viewing.enabled = false
        XCTAssertFalse(f.viewing.enabled)
        f.enable()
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
        f.enable()
        XCTAssertNil(app.statusMenu().item(withTitle: "Побыть рядом"))
        XCTAssertEqual(ScreenViewingAvailability(viewing: f.viewing, dialogue: f.voice, models: f.data.models,
                                                   chat: f.workspace.chat).issue, .model)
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
        XCTAssertNil(menu.item(withTitle: screenTitle))
        try select("Завершить разговор", in: menu)
        try select("Завершить разговор", in: menu)
        XCTAssertFalse(f.voice.active)
        XCTAssertEqual(f.mic.events.count, 1)
        XCTAssertTrue(f.viewing.enabled)
        XCTAssertEqual(f.capture.count, 0)
    }

    func testAlongsideShortcutSendsOneFrameWithoutDecisionAndLeavesTypedChatAlone() async throws {
        let engine = ScriptedEngine([
            { messages, tools in
                XCTAssertTrue(tools.isEmpty)
                XCTAssertEqual(messages.flatMap(\.images), [Data("Synthetic window contents".utf8)])
                XCTAssertTrue(messages[0].text.contains(ScreenRequestDefaults.current.look.alongsideInstruction))
                XCTAssertTrue(messages.last?.text.contains("Ну и как тебе?") == true)
                return Reply(text: "Похоже, обещанные тесты пропустили.")
            },
            { messages, tools in
                XCTAssertFalse(tools.contains { ScreenRequestControl.reserved($0.name) })
                XCTAssertTrue(messages.allSatisfy { $0.images.isEmpty })
                XCTAssertFalse(messages.contains { $0.text.contains(ScreenRequestDefaults.current.look.alongsideInstruction) })
                return Reply(text: "Обычный чат.")
            },
            { messages, tools in
                XCTAssertTrue(messages.allSatisfy { $0.images.isEmpty })
                XCTAssertFalse(tools.contains { ScreenRequestControl.reserved($0.name) })
                return Reply(text: "Без снимка.")
            }
        ])
        let f = try await ScreenFixture([], engine: engine)
        defer { f.close() }
        let app = f.controller()
        f.viewing.update { $0.enabled = true; $0.requestScope = .window }
        try select("Побыть рядом", in: app.companionMenu())
        XCTAssertEqual(app.statusMenu().item(withTitle: "Побыть рядом")?.state, .on)
        XCTAssertNil(ScreenViewing(defaults: f.data.defaults, environment: f.capture.environment).alongside)
        XCTAssertTrue(f.capture.preparedScopes.isEmpty)
        f.voice.begin(in: f.workspace, activation: .shortcut)
        try await f.data.wait { f.mic.recording }
        f.mic.events.last?(.final("Ну и как тебе?"))
        XCTAssertEqual(f.capture.count, 0)
        f.voice.finishPhrase()
        try await f.data.wait { !f.voice.active }
        XCTAssertEqual(f.capture.captures.map(\.0), [.window])
        XCTAssertEqual(f.workspace.chat.items.last?.screenCapture?.alongside, true)
        XCTAssertTrue(f.workspace.chat.items.allSatisfy { $0.attachments.isEmpty })
        XCTAssertEqual(f.speaker.replies, ["Похоже, обещанные тесты пропустили."])
        f.workspace.chat.draft = "Ну и как тебе?"
        f.workspace.submit()
        try await f.data.wait { !f.workspace.chat.busy }
        XCTAssertEqual(f.workspace.chat.items.last?.text, "Обычный чат.")
        XCTAssertEqual(f.capture.preparedScopes, [.window])
        try await f.ask("Не смотри на экран, ответь по памяти")
        XCTAssertEqual(f.speaker.replies.last, "Без снимка.")
        XCTAssertEqual(f.capture.count, 1)
        let decisions = await engine.decisionInputs
        XCTAssertTrue(decisions.isEmpty)
        try select("Побыть рядом", in: app.statusMenu())
        XCTAssertNil(f.viewing.alongside)
        XCTAssertEqual(app.companionMenu().item(withTitle: "Побыть рядом")?.state, .off)
    }

    func testAlongsideLiveRefreshesEachPhraseAndStopsAtNewChat() async throws {
        let engine = ScriptedEngine([
            { messages, _ in
                XCTAssertEqual(messages.flatMap(\.images), [Data("first".utf8)])
                return Reply(text: "Первое мнение.")
            },
            { messages, _ in
                XCTAssertEqual(messages.flatMap(\.images), [Data("second".utf8)])
                XCTAssertTrue(messages.contains { $0.text == "Первое мнение." })
                return Reply(text: "Теперь понятно.")
            }
        ])
        let f = try await ScreenFixture([], engine: engine)
        defer { f.close() }
        let app = f.controller()
        f.enable()
        f.workspace.chat.toolsEnabled = false
        let staleMenu = app.statusMenu()
        try select("Побыть рядом", in: staleMenu)
        f.voice.begin(in: f.workspace, activation: .live)
        try await f.data.wait { f.mic.recording }
        f.mic.events.last?(.partial("Что"))
        XCTAssertTrue(f.capture.preparedScopes.isEmpty)
        f.capture.payload = Data("first".utf8)
        f.mic.events.last?(.final("Что скажешь?"))
        try await f.data.wait { f.mic.recording && f.mic.events.count == 2 }
        f.capture.payload = Data("second".utf8)
        f.mic.events.last?(.final("А теперь?"))
        try await f.data.wait { f.mic.recording && f.mic.events.count == 3 }
        XCTAssertEqual(f.capture.captures.map(\.0), [.display, .display])
        XCTAssertEqual(f.speaker.replies, ["Первое мнение.", "Теперь понятно."])
        let decisions = await engine.decisionInputs
        XCTAssertTrue(decisions.isEmpty)
        f.voice.end()
        XCTAssertNotNil(f.viewing.alongside)
        await f.workspace.newChat()
        XCTAssertNil(f.viewing.alongside)
        try select("Побыть рядом", in: staleMenu)
        XCTAssertNil(f.viewing.alongside)
    }

    func testAlongsideMissingWindowKeepsVoiceConversationWithoutTryingDisplay() async throws {
        let f = try await ScreenFixture([
            { messages, tools in
                XCTAssertFalse(tools.contains { ScreenRequestControl.reserved($0.name) })
                XCTAssertTrue(messages.allSatisfy { $0.images.isEmpty })
                XCTAssertTrue(messages.contains { $0.text.contains(ScreenRequestControl.unavailableInstruction) })
                return Reply(text: "Привет!")
            }
        ])
        defer { f.close() }
        let app = f.controller()
        f.viewing.update { $0.enabled = true; $0.requestScope = .window }
        try select("Побыть рядом", in: app.statusMenu())
        f.capture.targetAvailable = false
        try await f.ask("Привет!")
        XCTAssertEqual(f.speaker.replies, ["Привет!"])
        XCTAssertEqual(f.capture.preparedScopes, [.window])
        XCTAssertTrue(f.capture.captures.isEmpty)
        XCTAssertNil(f.workspace.chat.items.last?.screenCapture)
        XCTAssertTrue(ScreenRequestControl.excludesCapture("Давай без скриншота"))
    }

    func testAlongsideCannotTransferToAnotherScopeProviderOrGPTLive() async throws {
        let f = try await ScreenFixture([])
        defer { f.close() }
        let app = f.controller()
        f.enable()
        let initial = app.companionMenu()
        try select("Побыть рядом", in: initial)
        XCTAssertNotNil(f.viewing.alongside)
        f.viewing.update { $0.requestScope = .window }
        XCTAssertNil(f.viewing.alongside)
        try select("Побыть рядом", in: initial)
        XCTAssertNil(f.viewing.alongside)
        try select("Побыть рядом", in: app.statusMenu())
        f.voice.usesGPTLive = true
        XCTAssertNil(f.viewing.alongside)
        XCTAssertNil(app.statusMenu().item(withTitle: "Побыть рядом"))
        XCTAssertFalse(f.voice.liveScreen.enabled)
        f.voice.usesGPTLive = false
        let local = app.statusMenu()
        try select("Побыть рядом", in: local)
        var profile = CloudDiscovery.inferred(base: "https://fixture.invalid/v1", model: "fixture")
        profile.vision = true
        _ = try f.data.models.saveProvider(profile, newKey: nil, name: "Fixture", editing: nil)
        try f.data.models.selectRemote(profile)
        XCTAssertNil(f.viewing.alongside)
        try select("Побыть рядом", in: local)
        XCTAssertNil(f.viewing.alongside)
        XCTAssertNil(app.statusMenu().item(withTitle: "Побыть рядом")?.subtitle)
        try select("Комментарии к экрану", in: app.statusMenu())
        XCTAssertNotNil(f.viewing.comments)
        XCTAssertNil(f.viewing.alongside)
        try select("Комментарии к экрану", in: app.companionMenu())
        XCTAssertNil(f.viewing.comments)
        XCTAssertTrue(f.capture.preparedScopes.isEmpty)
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
        XCTAssertEqual(decisions.count, 2)
        XCTAssertEqual(decisions.first?.last?.text, "Ты видишь мой экран?")
        XCTAssertTrue(decisions.last?.last?.text.contains("Посмотри ещё раз") == true)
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
            XCTAssertTrue(checks.isEmpty, "A thank-you needs no screen decision — " + reason)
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
        let context = try XCTUnwrap(verification.last?.text)
        XCTAssertTrue(context.contains("Какой выход на экране?"))
        XCTAssertTrue(context.contains(#"Ассистент: "9""#))
        XCTAssertTrue(context.hasSuffix(#"Пользователь: "Посмотри ещё раз""#))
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

    func testBareAcceptanceWithoutAnOfferCannotInitiateScreenSharing() {
        for answer in ["Конечно.", "Да.", "Давай", "Go ahead."] {
            XCTAssertTrue(ScreenRequestControl.verificationPrompt(answer).isEmpty)
        }
        let unrelated = [Turn(role: "assistant", text: "Ты упомянул монитор. Хочешь узнать время?")]
        XCTAssertTrue(ScreenRequestControl.verificationPrompt("Да.", preceding: unrelated).isEmpty)
        let changedTopic = [Turn(role: "assistant", text: "Я вижу экран. Хочешь, я поищу погоду?")]
        XCTAssertTrue(ScreenRequestControl.verificationPrompt("Да.", preceding: changedTopic).isEmpty)
        let forecast = [Turn(role: "assistant", text: "Хочешь, я посмотрю прогноз погоды?")]
        XCTAssertFalse(ScreenRequestControl.needsConsentCheck("Ну, посмотри.", after: forecast))
        XCTAssertTrue(ScreenRequestControl.verificationPrompt("Ну, посмотри.", preceding: forecast).isEmpty)
        let offer = [Turn(role: "assistant", text: "Могу посмотреть экран. Хочешь?")]
        XCTAssertTrue(ScreenRequestControl.needsConsentCheck("Если можешь, то да.", after: offer))
        XCTAssertFalse(ScreenRequestControl.verificationPrompt("Да.", preceding: offer).isEmpty)
        XCTAssertFalse(ScreenRequestControl.verificationPrompt("Посмотри экран.").isEmpty)
        XCTAssertFalse(ScreenRequestControl.verificationPrompt("Глянь ещё раз.", followUp: true).isEmpty)
    }

    func testScreenApprovalUnderstandsShortConsentOnlyInTheCurrentConversation() async throws {
        for allowTools in [true, false] {
            let offer = "Могу посмотреть на экран. Хочешь, я помогу?"
            var steps: [ScriptedEngine.Step] = [
                { _, _ in Reply(text: offer) }
            ]
            steps.append { messages, tools in
                XCTAssertTrue(tools.isEmpty)
                XCTAssertEqual(messages.flatMap(\.images).count, 1)
                return Reply(text: "Вижу открытый документ.")
            }
            steps.append { messages, tools in
                XCTAssertFalse(tools.contains { $0.name == "look_at_screen" })
                XCTAssertTrue(messages.flatMap(\.images).isEmpty)
                return Reply(text: "Открою документ из папки.")
            }
            let engine = ScriptedEngine(steps, decisions: ["LOOK", "NONE"])
            let f = try await ScreenFixture([], engine: engine)
            defer { f.close() }
            f.workspace.chat.toolsEnabled = allowTools
            f.enable()
            let chat = f.workspace.chat
            chat.draft = "Не могу разобраться в том, что вижу."
            f.workspace.submit()
            try await f.data.wait { !chat.busy }
            try await f.ask("Ну, посмотри.")
            XCTAssertEqual(f.capture.count, 1)
            XCTAssertTrue(chat.items.last?.screenInspection == true)
            try await f.ask("Посмотри договор в папке.")
            let checks = await engine.decisionInputs
            XCTAssertEqual(checks.count, 1, "An unrelated folder request does not need another visual decision")
            let prompt = try XCTUnwrap(checks.first)
            XCTAssertEqual(prompt.map(\.role), ["system", "user"])
            let quoted = try XCTUnwrap(prompt.last?.text)
            XCTAssertTrue(quoted.contains("Не могу разобраться в том, что вижу."))
            XCTAssertTrue(quoted.contains("Ассистент: \"\(offer)\""))
            XCTAssertTrue(quoted.hasSuffix(#"Пользователь: "Ну, посмотри.""#))
            XCTAssertTrue(checks.flatMap { $0 }.allSatisfy { $0.images.isEmpty && $0.calls.isEmpty && $0.reasoning.isEmpty })
            XCTAssertEqual(f.capture.count, 1)
        }
    }

    func testFreshScreenFollowUpReadsTheVisibleDocument() async throws {
        let first = Data("document header".utf8)
        let second = Data("current document".utf8)
        let engine = ScriptedEngine([
            { messages, _ in
                XCTAssertEqual(messages.flatMap(\.images), [first])
                return Reply(text: "На экране открыт договор.")
            },
            { messages, _ in
                XCTAssertEqual(messages.flatMap(\.images), [second])
                return Reply(text: "Вот полный текст договора.")
            }
        ], decisions: ["LOOK", "LOOK"])
        let f = try await ScreenFixture([], engine: engine)
        defer { f.close() }
        f.workspace.chat.toolsEnabled = false
        f.enable()
        f.capture.payload = first
        try await f.ask("Какой документ открыт на экране?")
        f.capture.payload = second
        try await f.ask("Прочитай весь документ.")

        let checks = await engine.decisionInputs
        XCTAssertEqual(checks.count, 2)
        XCTAssertTrue(checks.last?.last?.text.contains("На экране открыт договор.") == true)
        XCTAssertEqual(f.capture.count, 2)
        XCTAssertEqual(f.speaker.replies.last, "Вот полный текст договора.")

        let preceding = [Turn(role: "assistant", text: "На экране открыт договор.")]
        XCTAssertFalse(ScreenRequestControl.verificationPrompt("Прочитай весь текст.", followUp: true, preceding: preceding).isEmpty)
        for request in ["Открой следующий файл.", "Открой файл и прочитай его.", "Прочитай документ в папке."] {
            XCTAssertTrue(ScreenRequestControl.verificationPrompt(request, followUp: true, preceding: preceding).isEmpty, request)
        }
    }

    func testConsentToNewSpokenFileOfferDoesNotUseTheRecentScreenFrame() async throws {
        let engine = ScriptedEngine([
            { messages, _ in
                XCTAssertEqual(messages.flatMap(\.images).count, 1)
                return Reply(text: "Вижу открытый документ.")
            },
            { messages, tools in
                XCTAssertTrue(messages.flatMap(\.images).isEmpty)
                XCTAssertFalse(tools.contains { ScreenRequestControl.reserved($0.name) })
                return Reply(text: "Уточни, какой файл открыть.")
            }
        ], decisions: ["LOOK", "LOOK"])
        let f = try await ScreenFixture([], engine: engine)
        defer { f.close() }
        f.workspace.chat.toolsEnabled = false
        f.enable()
        try await f.ask("Что на экране?")
        XCTAssertNotNil(f.workspace.chat.recentScreenFrame)
        f.workspace.chat.rememberSpokenComment("Могу открыть файл.")
        try await f.ask("Да.")

        let checks = await engine.decisionInputs
        XCTAssertEqual(checks.count, 1)
        XCTAssertEqual(f.capture.count, 1)
        XCTAssertEqual(f.speaker.replies.last, "Уточни, какой файл открыть.")
    }

    func testShortAnswerRefersToLatestSpokenCommentRatherThanPriorChatOffer() async throws {
        for offeredScreen in [true, false] {
            var steps: [ScriptedEngine.Step] = [
                { _, _ in Reply(text: offeredScreen ? "Прочесть файл?" : "Посмотреть на экран?") }
            ]
            if !offeredScreen {
                steps.append { _, _ in Reply(text: "", calls: [.init(name: "look_at_screen", arguments: [:])]) }
            }
            steps.append { messages, _ in
                XCTAssertEqual(messages.flatMap(\.images).count, offeredScreen ? 1 : 0)
                return Reply(text: offeredScreen ? "Вижу окно." : "Нужен файл.")
            }
            let engine = ScriptedEngine(steps, decisions: ["LOOK"])
            let f = try await ScreenFixture([], engine: engine)
            defer { f.close() }
            f.enable()
            let chat = f.workspace.chat
            chat.draft = "С чего начнём?"
            f.workspace.submit()
            try await f.data.wait { !chat.busy }
            let comment = offeredScreen ? "Могу посмотреть на экран." : "Могу открыть файл."
            chat.rememberSpokenComment(comment)
            try await f.ask("Давай.")
            let checks = await engine.decisionInputs
            XCTAssertEqual(f.capture.count, offeredScreen ? 1 : 0)
            XCTAssertEqual(checks.count, offeredScreen ? 1 : 0)
            if offeredScreen {
                let input = try XCTUnwrap(checks.first?.last?.text)
                XCTAssertTrue(input.contains(comment))
                XCTAssertFalse(input.contains("Прочесть файл?"))
                XCTAssertTrue(input.hasSuffix(#"Пользователь: "Давай.""#))
            }
        }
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

    func testAlongsideStopsInFlightWithoutDisablingManualViewing() async throws {
        let engine = SuspendedVisionEngine()
        let f = try await ScreenFixture([], engine: engine)
        defer { f.close() }
        let app = f.controller()
        f.enable()
        try select("Побыть рядом", in: app.companionMenu())
        try await startInspection(in: f, engine: engine)
        try select("Побыть рядом", in: app.statusMenu())
        try await f.data.wait { !f.voice.active && !f.workspace.blocked }
        let cancelled = await engine.cancellationSeen
        XCTAssertTrue(cancelled)
        XCTAssertNil(f.viewing.alongside)
        XCTAssertTrue(f.viewing.enabled)
        XCTAssertFalse(f.workspace.chat.items.contains { $0.text.contains("старого окна") })
        XCTAssertFalse(f.speaker.replies.contains { $0.contains("старого окна") })
    }

    func testSkillRevocationCancelsInFlightInspectionWithoutPublishingStaleResults() async throws {
        let engine = SuspendedVisionEngine()
        let f = try await ScreenFixture([], engine: engine)
        defer { f.close() }
        let app = f.controller()
        f.enable()
        try await startInspection(in: f, engine: engine)
        f.viewing.enabled = false
        XCTAssertNil(app.statusMenu().item(withTitle: "Побыть рядом"))
        f.enable()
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

extension ScreenViewingTests {
    func testDictationPausesSharingButSessionLockEndsBothModes() async throws {
        let f = try await ScreenFixture([])
        defer { f.close() }
        let app = f.controller()
        f.enable()
        try select("Побыть рядом", in: app.statusMenu())
        try select("Комментарии к экрану", in: app.statusMenu())
        let session = try XCTUnwrap(f.viewing.comments)
        f.viewing.dictating = true
        XCTAssertNil(session.check())
        XCTAssertFalse(f.viewing.canInspect)
        XCTAssertTrue(f.capture.preparedScopes.isEmpty)
        f.viewing.dictating = false
        XCTAssertTrue(f.viewing.canInspect)
        XCTAssertTrue(f.viewing.comments === session)
        XCTAssertNotNil(f.viewing.alongside)
        f.viewing.sessionAvailable = false
        f.viewing.sessionAvailable = true
        XCTAssertNil(f.viewing.comments)
        XCTAssertNil(f.viewing.alongside)
        XCTAssertNil(session.check())
    }

    func testAdjustableCheckIntervalReschedulesTheSameSessionAndSurvivesRestart() async throws {
        let f = try await ScreenFixture([{ _, _ in Reply(text: "[SKIP]") }])
        defer { f.close() }
        let app = f.controller()
        f.enable()
        f.capture.automaticChecks = 1
        try f.capture.changeFrame(0.5)
        try select("Комментарии к экрану", in: app.statusMenu())
        let session = try XCTUnwrap(f.viewing.comments)
        try await f.data.wait { f.capture.delays.count == 2 && f.capture.count == 1 }
        XCTAssertTrue(f.capture.delays.allSatisfy { (30...60).contains($0) })
        f.viewing.commentInterval = 5...5
        try await f.data.wait { f.capture.delays.last == 5 }
        f.viewing.commentInterval = 120...600
        try await f.data.wait { f.capture.delays.count == 4 }
        XCTAssertTrue((120...600).contains(try XCTUnwrap(f.capture.delays.last)))
        XCTAssertTrue(f.viewing.comments === session)
        let restored = ScreenViewing(defaults: f.data.defaults, environment: f.capture.environment)
        XCTAssertEqual(restored.commentInterval, 120...600)
        XCTAssertNil(restored.comments)
        XCTAssertEqual(CommentIntervalSlider.move(.lower, to: 999, in: 30...60), 60...60)
        XCTAssertEqual(CommentIntervalSlider.move(.upper, to: -1, in: 30...60), 30...30)
        XCTAssertEqual(CommentIntervalSlider.move(.lower, to: 0, in: 60...60), 5...60)
        XCTAssertEqual(CommentIntervalSlider.move(.upper, to: 999, in: 60...60), 60...600)
        XCTAssertEqual(CommentIntervalSlider.label(75), "1 мин 15 с")
    }

    func testPendingCommentsFollowTheirSavedChatAndAreConsumedOnce() async throws {
        let f = try await ScreenFixture([
            { _, _ in Reply(text: "Готово.") },
            { messages, _ in
                XCTAssertTrue(messages.last?.text.contains("Реплика 4") == true)
                XCTAssertFalse(messages.last?.text.contains("Реплика 1") == true)
                return Reply(text: "Объясняю.")
            }
        ])
        defer { f.close() }
        let w = f.workspace
        let old = w.tab.id
        w.chat.draft = "Начало"
        w.submit()
        try await f.data.wait { !w.chat.busy }
        f.viewing.commentContextLimit = 3
        for i in 1...4 { w.chat.rememberSpokenComment("Реплика \(i)") }
        let visible = w.chat.messages.map(\.id)
        await w.newChat()
        XCTAssertTrue(w.chat.pendingCommentLines.isEmpty)
        await w.select(old)
        let expected = ["Реплика 2", "Реплика 3", "Реплика 4"]
        XCTAssertEqual(w.chat.pendingCommentLines, expected)
        w.chat.draft = "Поясни"
        w.submit()
        try await f.data.wait { !w.chat.busy }
        await w.newChat()
        await w.select(old)
        XCTAssertTrue(w.chat.pendingCommentLines.isEmpty)
        XCTAssertEqual(w.chat.items.dropFirst(2).first?.spokenContext, expected)
        XCTAssertEqual(Array(w.chat.messages.prefix(visible.count).map(\.id)), visible)
        XCTAssertEqual(w.chat.messages.filter { $0.screenComment == true }.count, 4)
    }

    func testNewChatOnEmptyDraftClearsScreenSessionAndSpokenComments() async throws {
        let f = try await ScreenFixture([])
        defer { f.close() }
        let app = f.controller()
        f.enable()
        try select("Побыть рядом", in: app.statusMenu())
        try select("Комментарии к экрану", in: app.statusMenu())
        f.workspace.chat.rememberSpokenComment("Вижу ошибку.")
        await f.workspace.newChat()
        XCTAssertNil(f.viewing.alongside)
        XCTAssertNil(f.viewing.comments)
        XCTAssertTrue(f.workspace.chat.pendingCommentLines.isEmpty)
    }

    func testSpokenCommentsReachTheNextMessageOnceWithoutSendingAPhoto() async throws {
        let line = "Слишком рано радуются."
        let f = try await ScreenFixture([
            { _, _ in Reply(text: line) },
            { messages, _ in
                XCTAssertTrue(messages.allSatisfy { $0.images.isEmpty })
                XCTAssertTrue(messages.last?.text.contains(line) == true)
                XCTAssertTrue(messages.last?.text.hasSuffix("Почему ты так сказала?") == true)
                return Reply(text: "Проверка ещё идёт.")
            },
            { messages, _ in
                XCTAssertEqual(messages.filter { $0.text.contains(line) }.count, 1)
                XCTAssertFalse(messages.last?.text.contains(line) == true)
                return Reply(text: "Хорошо.")
            }
        ])
        defer { f.close() }
        let app = f.controller()
        f.enable()
        try select("Комментарии к экрану", in: app.statusMenu())
        try f.capture.changeFrame(0.35)
        await f.viewing.comments?.check()?.value
        try await f.data.wait { !f.voice.speakingScreenComment }
        XCTAssertEqual(f.speaker.replies, [line])
        XCTAssertTrue(f.workspace.chat.items.isEmpty)
        f.viewing.endComments()
        let chat = f.workspace.chat
        chat.draft = "Почему ты так сказала?"
        f.workspace.submit()
        try await f.data.wait { !chat.busy }
        let item = try XCTUnwrap(chat.items.first)
        XCTAssertEqual(item.text, "Почему ты так сказала?")
        XCTAssertEqual(item.spokenContext, [line])
        let saved = try JSONEncoder().encode(item)
        let reopened = try JSONDecoder().decode(ChatItem.self, from: saved)
        XCTAssertTrue(reopened.turn(vision: true).text.contains(line))
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains(f.capture.payload.base64EncodedString()))
        chat.draft = "Договорились."
        f.workspace.submit()
        try await f.data.wait { !chat.busy }
        XCTAssertEqual(chat.items.count, 4)
        XCTAssertTrue(chat.items[2].spokenContext.isEmpty)
        XCTAssertEqual(f.capture.count, 1)
    }

    func testBrowsingHistorySuspendsCommentsAndKeepsFiveReplyLimitWhenReturning() async throws {
        var steps: [ScriptedEngine.Step] = [
            { _, _ in Reply(text: "Старый ответ.") },
            { _, _ in Reply(text: "Текущий ответ.") }
        ]
        for n in 1...5 {
            steps.append { messages, _ in
                XCTAssertFalse(messages.contains { $0.text.contains("Старый ответ.") })
                return Reply(text: "Мнение \(n).")
            }
        }
        steps.append { _, _ in Reply(text: "Продолжаем.") }
        let f = try await ScreenFixture(steps)
        defer { f.close() }
        let app = f.controller()
        f.enable()
        let w = f.workspace
        let archive = w.tab.id
        w.chat.draft = "Старое обсуждение"
        w.submit()
        try await f.data.wait { !w.blocked }
        await w.newChat()
        let active = w.tab.id
        w.chat.draft = "Текущий вопрос"
        w.submit()
        try await f.data.wait { !w.blocked }
        try select("Побыть рядом", in: app.statusMenu())
        try select("Комментарии к экрану", in: app.statusMenu())
        let comments = try XCTUnwrap(f.viewing.comments)
        for i in 1...5 {
            try f.capture.changeFrame(i.isMultiple(of: 2) ? 0.1 : 0.8)
            let check = try XCTUnwrap(comments.check())
            await check.value
            try await f.data.wait { !f.voice.speakingScreenComment }
            if i == 2 || i == 5 {
                await w.select(archive)
                XCTAssertEqual(w.tab.id, archive)
                XCTAssertEqual(comments.pause, .browsingHistory)
                XCTAssertNil(f.viewing.alongside)
                XCTAssertNil(comments.check())
                XCTAssertEqual(f.capture.count, i)
                XCTAssertEqual(app.statusMenu().item(withTitle: "Комментарии к экрану")?.state, .on)
                XCTAssertTrue(w.chat.pendingCommentLines.isEmpty)
                await w.select(active)
                try await f.data.wait { comments.pause != .browsingHistory }
                XCTAssertTrue(f.viewing.comments === comments)
                XCTAssertEqual(w.chat.pendingCommentLines.count, i)
                XCTAssertEqual(comments.pause, i == 5 ? .waitingForReply : nil)
            }
        }
        XCTAssertNil(comments.check())
        w.chat.draft = "Да, давай."
        w.submit()
        try await f.data.wait { !w.blocked }
        XCTAssertNil(comments.pause)
        await w.select(archive)
        XCTAssertEqual(comments.pause, .browsingHistory)
        await w.remove(active)
        XCTAssertNil(f.viewing.comments)
        XCTAssertEqual(f.capture.count, 5)
    }

    func testBrowsingBeforeFirstSpokenCommentKeepsOnlyATemporaryDraftAndSkipCount() async throws {
        let f = try await ScreenFixture([{ _, _ in Reply(text: "Старый ответ.") }] +
            Array(repeating: { _, _ in Reply(text: "[SKIP]") } as ScriptedEngine.Step, count: 5))
        defer { f.close() }
        let app = f.controller()
        f.enable()
        let w = f.workspace
        let archive = w.tab.id
        w.chat.draft = "Старый вопрос"
        w.submit()
        try await f.data.wait { !w.blocked }
        await w.newChat()
        let original = w.tab.id
        try select("Комментарии к экрану", in: app.statusMenu())
        let session = try XCTUnwrap(f.viewing.comments)
        for i in 1...4 {
            try f.capture.changeFrame(CGFloat(i) / 10)
            await session.check()?.value
        }
        XCTAssertTrue(w.chat.messages.isEmpty)
        await w.select(archive)
        XCTAssertTrue(f.viewing.comments === session)
        XCTAssertEqual(session.pause, .browsingHistory)
        XCTAssertTrue(w.conversations.contains { $0.id == original })
        XCTAssertNotNil(app.statusMenu().item(withTitle: "Вернуться в исходный чат"))
        await w.select(original)
        try await f.data.wait { session.pause != .browsingHistory }
        XCTAssertNil(session.pause)
        try f.capture.changeFrame(0.7)
        await session.check()?.value
        XCTAssertEqual(session.pause, .skipLimit)
        await w.select(archive)
        try select("Комментарии к экрану", in: app.statusMenu())
        XCTAssertNil(f.viewing.comments)
        XCTAssertEqual(w.conversations.map(\.id), [archive])
    }

    func testFiveUnansweredCommentsPauseWithoutDisablingAndResumeOnTextOrVoice() async throws {
        for voice in [false, true] {
            var steps: [ScriptedEngine.Step] = [{ _, _ in Reply(text: "[SKIP]") }]
            for i in 1...5 { steps.append { _, _ in Reply(text: "Мнение \(i). Как тебе?") } }
            steps.append { messages, _ in
                XCTAssertTrue(messages.last?.text.contains("Мнение 5. Как тебе?") == true)
                return Reply(text: "Попробуем.")
            }
            steps.append { _, _ in Reply(text: "А это уже интересно.") }
            let f = try await ScreenFixture(steps)
            defer { f.close() }
            let app = f.controller()
            f.enable()
            f.speaker.betweenPhrases = {}
            try select("Комментарии к экрану", in: app.statusMenu())
            let session = try XCTUnwrap(f.viewing.comments)
            for i in 0...5 {
                try f.capture.changeFrame(i.isMultiple(of: 2) ? 0.1 : 0.8)
                f.speaker.hold = i == 5
                let check = try XCTUnwrap(session.check())
                await check.value
                if i < 5 {
                    try await f.data.wait { !f.voice.speakingScreenComment }
                    XCTAssertNil(session.pause)
                }
            }
            try await f.data.wait { session.pause == .waitingForReply }
            XCTAssertTrue(f.voice.speakingScreenComment)
            f.speaker.hold = false
            try await f.data.wait { !f.voice.speakingScreenComment }
            XCTAssertTrue(f.viewing.comments === session)
            let item = try XCTUnwrap(app.statusMenu().item(withTitle: "Комментарии к экрану"))
            XCTAssertEqual(item.state, .on)
            XCTAssertEqual(item.subtitle, "Пауза до вашего сообщения")
            XCTAssertEqual(f.workspace.chat.pendingCommentLines.count, 5)
            XCTAssertEqual(f.workspace.chat.messages.count, 5)
            XCTAssertEqual(f.speaker.replies.count, 5)
            f.viewing.commentInterval = 5...5
            f.workspace.chat.draft = "Черновик"
            session.retry()
            XCTAssertNil(session.check())
            XCTAssertEqual(f.capture.count, 6)
            if voice { try await f.ask("Давай.") }
            else {
                f.workspace.chat.draft = "Давай."
                f.workspace.submit()
                try await f.data.wait { !f.workspace.chat.busy }
            }
            try await f.data.wait { f.capture.delays.last == 5 }
            XCTAssertNil(session.pause)
            XCTAssertTrue(f.viewing.comments === session)
            try f.capture.changeFrame(0.1)
            let resumed = try XCTUnwrap(session.check())
            await resumed.value
            try await f.data.wait { !f.voice.speakingScreenComment }
            XCTAssertEqual(f.speaker.replies.last, "А это уже интересно.")
            XCTAssertNil(session.pause)
        }
    }

    func testFiveSkipsPauseSeparatelyFromSpeechAndResumeOnUserMessage() async throws {
        for voice in [false, true] {
            let first = "Дирижёр снова опередил весь оркестр."
            let second = "Зато у скрипача отличный свитер."
            let replies = ["[SKIP]", first, "Опять весь оркестр опередил дирижёр!", "[SKIP]",
                           second, "[SKIP]", "[SKIP]", "Да, продолжим.", "[SKIP]", "А теперь соло на трубе."]
            let steps: [ScriptedEngine.Step] = replies.map { line in
                { _, _ in Reply(text: line) }
            }
            let f = try await ScreenFixture(steps)
            defer { f.close() }
            let app = f.controller()
            f.enable()
            try select("Комментарии к экрану", in: app.statusMenu())
            let session = try XCTUnwrap(f.viewing.comments)
            for i in 0..<7 {
                try f.capture.changeFrame(i.isMultiple(of: 2) ? 0.1 : 0.8)
                let check = try XCTUnwrap(session.check())
                await check.value
                try await f.data.wait { !f.voice.speakingScreenComment }
                if i < 6 {
                    XCTAssertNil(session.pause)
                    // Checking the same frame has no model result to count.
                    await session.check()?.value
                    XCTAssertNil(session.pause)
                }
            }
            XCTAssertEqual(session.pause, .skipLimit)
            XCTAssertTrue(f.viewing.comments === session)
            XCTAssertEqual(f.speaker.replies, [first, second])
            XCTAssertEqual(f.workspace.chat.messages.map(\.text), [first, second])
            XCTAssertEqual(f.capture.count, 13)
            XCTAssertTrue(f.capture.retries.isEmpty)
            let item = try XCTUnwrap(app.statusMenu().item(withTitle: "Комментарии к экрану"))
            XCTAssertEqual(item.state, .on)
            XCTAssertEqual(item.subtitle, ScreenCommentary.Pause.skipLimit.title)
            f.viewing.commentInterval = 5...5
            session.retry()
            XCTAssertNil(session.check())
            XCTAssertEqual(f.capture.count, 13)
            if voice { try await f.ask("Дальше.") }
            else {
                f.workspace.chat.draft = "Дальше."
                f.workspace.submit()
                try await f.data.wait { !f.workspace.chat.busy }
            }
            XCTAssertNil(session.pause)
            try f.capture.changeFrame(0.5)
            await session.check()?.value
            XCTAssertNil(session.pause)
            try f.capture.changeFrame(0.7)
            await session.check()?.value
            try await f.data.wait { !f.voice.speakingScreenComment }
            XCTAssertEqual(f.speaker.replies.last, "А теперь соло на трубе.")
        }
    }

    func testCommentComparisonAllowsNewInformationAboutTheSameTopic() {
        let recent = ["Первый поезд проехал мимо станции.", "В отчёте пропустили три важных раздела."]
        XCTAssertTrue(ScreenCommentComparison.repeats("Первый поезд опять проехал мимо станции!", recent: recent))
        XCTAssertTrue(ScreenCommentComparison.repeats("Три важных раздела пропустили в отчёте.", recent: recent))
        XCTAssertFalse(ScreenCommentComparison.repeats("На станции заснул единственный пассажир.", recent: recent))
        XCTAssertFalse(ScreenCommentComparison.repeats("Первый поезд не проехал мимо станции.", recent: recent))
        XCTAssertFalse(ScreenCommentComparison.repeats("Первый поезд задержали на 40 минут.",
                                                        recent: ["Первый поезд задержали на 15 минут."]))
        XCTAssertFalse(ScreenCommentComparison.repeats("Это ещё почему?", recent: []))
    }

    func testReplyBeforeFifthCommentStartsANewCount() async throws {
        var steps: [ScriptedEngine.Step] = []
        for i in 1...10 { steps.append { _, _ in Reply(text: "Мысль \(i).") } }
        let f = try await ScreenFixture(steps)
        defer { f.close() }
        let app = f.controller()
        f.enable()
        try select("Комментарии к экрану", in: app.statusMenu())
        let session = try XCTUnwrap(f.viewing.comments)
        for i in 1...9 {
            if i == 5 {
                f.workspace.chat.draft = "Согласен"
                f.workspace.submit()
                try await f.data.wait { !f.workspace.chat.busy }
            }
            try f.capture.changeFrame(i.isMultiple(of: 2) ? 0.1 : 0.8)
            let check = try XCTUnwrap(session.check())
            await check.value
            try await f.data.wait { !f.voice.speakingScreenComment }
            XCTAssertEqual(session.pause, i == 9 ? .waitingForReply : nil)
        }
        XCTAssertEqual(f.speaker.replies.count, 9)
    }

    func testCommentTimeoutBacksOffAndRecoversWithoutDiscardingTheFrame() async throws {
        let engine = SuspendedVisionEngine()
        let f = try await ScreenFixture([], engine: engine)
        defer { f.close() }
        let app = f.controller()
        f.enable()
        f.viewing.commentInterval = 5...5
        try select("Комментарии к экрану", in: app.statusMenu())
        let comments = try XCTUnwrap(f.viewing.comments)
        try f.capture.changeFrame(0.7)
        let work = try XCTUnwrap(comments.check())
        for _ in 0..<100 {
            if await engine.inspecting { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        f.capture.holdRetry = true
        f.capture.expireRequest = true
        try await f.data.wait { !f.capture.retries.isEmpty }
        let cancelled = await engine.cancellationSeen
        XCTAssertTrue(cancelled)
        XCTAssertNil(comments.failure)
        XCTAssertTrue(f.speaker.replies.isEmpty)
        f.capture.expireRequest = false
        await engine.release()
        XCTAssertNil(comments.check())
        XCTAssertEqual(f.capture.count, 1)
        f.capture.holdRetry = false
        await work.value
        try await f.data.wait { !f.voice.speakingScreenComment }
        XCTAssertEqual(f.capture.retries, [10])
        XCTAssertEqual(f.capture.count, 2)
        XCTAssertNil(comments.failure)
        XCTAssertEqual(f.speaker.replies.count, 1)
    }

    func testThreeAttemptsThenErrorAndExplicitRecoveryFromMenu() async throws {
        let f = try await ScreenFixture([
            { _, _ in throw NoikosError("Unavailable") },
            { _, _ in throw NoikosError("Unavailable") },
            { _, _ in throw URLError(.notConnectedToInternet) },
            { _, _ in Reply(text: "[SKIP]") }
        ])
        defer { f.close() }
        let app = f.controller()
        f.enable()
        try f.capture.changeFrame(0.7)
        try select("Комментарии к экрану", in: app.statusMenu())
        let comments = try XCTUnwrap(f.viewing.comments)
        await comments.check()?.value
        XCTAssertEqual(comments.failure, "Нет подключения к интернету")
        XCTAssertEqual(f.capture.retries, [10, 10])
        XCTAssertEqual(f.capture.count, 3)
        f.viewing.commentInterval = 5...5
        XCTAssertNil(comments.check())
        XCTAssertTrue(f.workspace.chat.pendingCommentLines.isEmpty)
        XCTAssertEqual(app.statusMenu().item(withTitle: "Комментарии к экрану")?.subtitle, comments.failure)
        try select("Повторить проверку", in: app.statusMenu())
        try await f.data.wait { f.capture.count == 4 }
        XCTAssertNil(comments.failure)
        XCTAssertNil(app.statusMenu().item(withTitle: "Повторить проверку"))
        XCTAssertEqual(f.capture.retries, [10, 10])
        XCTAssertTrue(f.speaker.replies.isEmpty)
    }

    func testChangedFocusOrCancellationWhileWaitingPreventsAnotherAttempt() async throws {
        for cancel in [true, false] {
            let f = try await ScreenFixture([{ _, _ in throw NoikosError("Unavailable") }])
            defer { f.close() }
            let app = f.controller()
            f.enable()
            try f.capture.changeFrame(0.7)
            f.capture.holdRetry = true
            try select("Комментарии к экрану", in: app.statusMenu())
            let comments = try XCTUnwrap(f.viewing.comments)
            let work = try XCTUnwrap(comments.check())
            try await f.data.wait { !f.capture.retries.isEmpty }
            XCTAssertNil(comments.check())
            if cancel { f.viewing.endComments() }
            else { f.capture.sessionActive = false }
            f.capture.holdRetry = false
            await work.value
            XCTAssertEqual(f.capture.count, 1)
            XCTAssertEqual(f.capture.retries, [10])
            XCTAssertNil(comments.failure)
        }
    }

    func testSilentCommentIsSuccessWithoutRetries() async throws {
        let f = try await ScreenFixture([{ _, _ in Reply(text: "[SKIP]") }])
        defer { f.close() }
        let app = f.controller()
        f.enable()
        try f.capture.changeFrame(0.7)
        try select("Комментарии к экрану", in: app.statusMenu())
        let comments = try XCTUnwrap(f.viewing.comments)
        await comments.check()?.value
        XCTAssertEqual(f.capture.count, 1)
        XCTAssertTrue(f.capture.retries.isEmpty)
        XCTAssertNil(comments.failure)
        XCTAssertTrue(f.speaker.replies.isEmpty)
    }

    func testOnlyStartedPhrasesJoinOneCommentWhenFocusChangesBetweenSentences() async throws {
        let line = "Кажется, тесты забыли. Давай проверим?"
        for switchFocus in [true, false] {
            let f = try await ScreenFixture([
                { _, _ in Reply(text: line) },
                { messages, _ in
                    let context = messages.last?.text ?? ""
                    XCTAssertTrue(context.contains("Кажется, тесты забыли."))
                    XCTAssertEqual(context.contains("Давай проверим?"), !switchFocus)
                    return Reply(text: "Появился новый результат.")
                }
            ])
            defer { f.close() }
            let app = f.controller()
            f.enable()
            try select("Комментарии к экрану", in: app.statusMenu())
            try f.capture.changeFrame(0.8)
            f.speaker.betweenPhrases = { [capture = f.capture] in capture.sessionActive = !switchFocus }
            await f.viewing.comments?.check()?.value
            try await f.data.wait { !f.voice.speakingScreenComment }
            XCTAssertEqual(f.workspace.chat.pendingCommentLines, [switchFocus ? "Кажется, тесты забыли." : line])
            f.capture.sessionActive = true
            try f.capture.changeFrame(0.1)
            let check = try XCTUnwrap(f.viewing.comments?.check())
            await check.value
            try await f.data.wait { !f.voice.speakingScreenComment }
            XCTAssertEqual(f.speaker.replies, [line, "Появился новый результат."])
        }
    }

    func testChangedFocusDuringSynthesisDoesNotConsumeComment() async throws {
        let line = "Кажется, упущен важный пункт."
        let f = try await ScreenFixture([
            { _, _ in Reply(text: line) },
            { messages, _ in
                XCTAssertFalse(messages.contains { $0.text.contains(line) })
                return Reply(text: line)
            },
            { messages, _ in
                XCTAssertTrue(messages.last?.text.contains(line) == true)
                XCTAssertEqual(messages.flatMap(\.images).count, 1)
                return Reply(text: "Пропущен третий пункт.")
            }
        ])
        defer { f.close() }
        let app = f.controller()
        f.enable()
        try select("Комментарии к экрану", in: app.statusMenu())
        try f.capture.changeFrame(0.8)
        f.speaker.beforePlay = { [capture = f.capture] in capture.sessionActive = false }
        await f.viewing.comments?.check()?.value
        try await f.data.wait { !f.voice.speakingScreenComment }
        XCTAssertTrue(f.speaker.replies.isEmpty)
        f.capture.sessionActive = true
        f.speaker.beforePlay = nil
        await f.viewing.comments?.check()?.value
        try await f.data.wait { !f.voice.speakingScreenComment }
        XCTAssertEqual(f.speaker.replies, [line])
        try select("Побыть рядом", in: app.statusMenu())
        try await f.ask("Какой именно?")
        XCTAssertEqual(f.workspace.chat.items.first?.spokenContext, [line])
        XCTAssertEqual(f.speaker.replies.last, "Пропущен третий пункт.")
    }

    func testAlongsideSkipsRequestsNotToSendAScreenshot() async throws {
        let requests = ["Не отправляй мой экран", "Не надо отправлять скриншот",
                        "Please don't send a screenshot", "Do not share my screen"]
        let f = try await ScreenFixture(requests.map { _ in
            { messages, tools in
                XCTAssertTrue(messages.allSatisfy { $0.images.isEmpty })
                XCTAssertFalse(tools.contains { $0.name == "look_at_screen" })
                return Reply(text: "Без снимка.")
            }
        })
        defer { f.close() }
        let app = f.controller()
        f.enable()
        try select("Побыть рядом", in: app.statusMenu())
        for request in requests { try await f.ask(request) }
        XCTAssertEqual(f.capture.count, 0)
        XCTAssertEqual(f.speaker.replies.count, requests.count)
    }

    func testSpontaneousCommentsSkipUnchangedFramesAndNeverCreateChatTurns() async throws {
        let prompt = "Делись мнением о спорных решениях."
        let comment = "Победу они, кажется, отпраздновали рано."
        let engine = ScriptedEngine([
            { messages, tools in
                XCTAssertTrue(tools.isEmpty)
                XCTAssertEqual(messages.map(\.role), ["system", "user"])
                XCTAssertTrue(messages[0].text.contains(prompt))
                XCTAssertEqual(messages.flatMap(\.images).count, 1)
                return Reply(text: "[SKIP]")
            },
            { _, _ in Reply(text: comment) },
            { messages, _ in
                XCTAssertTrue(messages[1].text.contains(comment))
                return Reply(text: comment.uppercased())
            }
        ])
        let f = try await ScreenFixture([], engine: engine)
        defer { f.close() }
        let app = f.controller()
        f.enable()
        f.viewing.setCommentPrompt(prompt)
        try select("Комментарии к экрану", in: app.companionMenu())
        let comments = try XCTUnwrap(f.viewing.comments)
        XCTAssertNil(f.viewing.alongside)
        XCTAssertEqual(app.statusMenu().item(withTitle: "Комментарии к экрану")?.state, .on)
        XCTAssertTrue(f.capture.preparedScopes.isEmpty)
        let restored = ScreenViewing(defaults: f.data.defaults, environment: f.capture.environment)
        XCTAssertNil(restored.comments)
        XCTAssertEqual(restored.commentPrompt, prompt)
        f.capture.idle = 350
        XCTAssertNil(comments.check())
        XCTAssertTrue(f.capture.preparedScopes.isEmpty)
        f.capture.idle = 0
        try f.capture.changeFrame(0.1)
        await comments.check()?.value
        await comments.check()?.value
        XCTAssertEqual(f.capture.count, 2)
        XCTAssertTrue(f.speaker.replies.isEmpty)
        XCTAssertTrue(comments.lastCheck?.contains("Кадр без изменений") == true)
        try f.capture.changeFrame(0.75)
        await comments.check()?.value
        try await f.data.wait { !f.voice.speakingScreenComment }
        XCTAssertEqual(f.speaker.replies, [comment])
        XCTAssertTrue(f.capture.captures.allSatisfy { $0.1 == .comment })
        try f.capture.changeFrame(0.3)
        // A new frame on the next scheduled check must not hit a second hidden timer.
        await comments.check()?.value
        XCTAssertEqual(f.capture.count, 4)
        let remaining = await engine.steps.count
        XCTAssertEqual(remaining, 0)
        XCTAssertEqual(f.speaker.replies, [comment])
        XCTAssertTrue(f.workspace.chat.items.isEmpty)
        XCTAssertEqual(f.workspace.chat.messages.map(\.text), [comment])
        XCTAssertTrue(app.statusMenu().item(withTitle: "Комментарии к экрану")?.subtitle?.contains("Без комментария") == true)
        XCTAssertEqual(f.workspace.conversations.map(\.id), [f.workspace.tab.id])
        XCTAssertTrue(f.mic.events.isEmpty)
        XCTAssertNil(f.workspace.chat.recentScreenFrame)
        try select("Побыть рядом", in: app.statusMenu())
        XCTAssertTrue(f.viewing.comments === comments)
        try select("Комментарии к экрану", in: app.statusMenu())
        XCTAssertNil(f.viewing.comments)
        XCTAssertNotNil(f.viewing.alongside)
        XCTAssertNil(comments.check())
        f.viewing.setCommentPrompt("")
        XCTAssertEqual(f.viewing.commentPrompt, ScreenRequestDefaults.current.comments.prompt)
    }

    func testScheduledCommentsContinueAfterPlaybackNeverFinishes() async throws {
        let first = "Открылось второе окно."
        let second = "Появился новый результат."
        let f = try await ScreenFixture([
            { _, _ in Reply(text: first) },
            { _, _ in Reply(text: second) }
        ], timing: .init(screenSpeechLimit: .milliseconds(200)))
        defer { f.close() }
        let app = f.controller()
        f.enable()
        f.viewing.commentInterval = 5...5
        f.capture.controlAutomaticChecks = true
        f.speaker.hold = true
        try f.capture.changeFrame(0.1)
        f.capture.automaticChecks = 1
        let stops = f.speaker.stops
        try select("Комментарии к экрану", in: app.statusMenu())
        let comments = try XCTUnwrap(f.viewing.comments)
        try await f.data.wait { f.speaker.replies == [first] }
        try await f.data.wait { !f.voice.speakingScreenComment }
        XCTAssertEqual(f.speaker.stops, stops + 1)
        XCTAssertNil(f.voice.speechLevels.value)
        XCTAssertTrue(f.voice.caption.text.isEmpty)
        XCTAssertEqual(comments.warning, "Не удалось озвучить комментарий")

        f.speaker.hold = false
        try f.capture.changeFrame(0.8)
        f.capture.automaticChecks = 1
        try await f.data.wait { f.speaker.replies == [first, second] && !f.voice.speakingScreenComment }
        XCTAssertEqual(f.capture.delays, [5, 5, 5])
        XCTAssertEqual(f.capture.count, 2)
        XCTAssertEqual(f.workspace.chat.pendingCommentLines, [first, second])
        XCTAssertTrue(f.viewing.comments === comments)
        XCTAssertNil(comments.pause)
        XCTAssertNil(comments.warning)
    }

    func testScreenCommentStopsBeforeManualVoiceAndOnAccessRevocation() async throws {
        let engine = SuspendedVisionEngine()
        let f = try await ScreenFixture([], engine: engine)
        defer { f.close() }
        let app = f.controller()
        f.enable()
        try select("Комментарии к экрану", in: app.statusMenu())
        let comments = try XCTUnwrap(f.viewing.comments)
        try f.capture.changeFrame(0.5)
        let work = try XCTUnwrap(comments.check())
        for _ in 0..<100 {
            if await engine.inspecting { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let inspecting = await engine.inspecting
        XCTAssertTrue(inspecting)
        f.voice.begin(in: f.workspace, activation: .shortcut)
        await work.value
        let cancelled = await engine.cancellationSeen
        XCTAssertTrue(cancelled)
        XCTAssertNil(comments.check())
        f.voice.end()
        XCTAssertTrue(f.speaker.replies.isEmpty && f.workspace.chat.items.isEmpty)
        f.capture.access = false
        XCTAssertNil(comments.check())
        XCTAssertNil(f.viewing.comments)
        f.capture.access = true
        f.viewing.refreshAccess()
        XCTAssertNil(f.viewing.comments)
    }

    func testCommentUsesCurrentDialogueAcrossWindowsAndKeepsOnlyTheActiveChat() async throws {
        let engine = ScriptedEngine([
            { _, _ in Reply(text: "Встретимся у беседки.") },
            { _, _ in Reply(text: "Возьмём лодку.") },
            { _, _ in Reply(text: "К двум часам.") },
            { messages, _ in
                XCTAssertTrue(messages.last?.text.contains(ScreenRequestDefaults.current.comments.dialogueRequest) == true)
                return Reply(text: "Во сколько!")
            },
            { messages, tools in
                XCTAssertTrue(tools.isEmpty)
                XCTAssertEqual(messages.map(\.role), ["system", "user", "assistant", "user", "assistant", "user", "assistant", "user"])
                XCTAssertTrue(messages[1].text.contains("Ольха"))
                XCTAssertTrue(messages[6].text.contains("двум часам"))
                XCTAssertEqual(messages.flatMap(\.images).count, 1)
                return Reply(text: "Похоже, на воду лучше выйти пораньше.")
            },
            { messages, tools in
                XCTAssertTrue(tools.isEmpty)
                XCTAssertEqual(messages.map(\.role), ["system", "user"])
                XCTAssertFalse(messages.contains { $0.text.contains("Ольха") })
                XCTAssertTrue(messages.last?.text.contains(ScreenRequestDefaults.current.comments.request) == true)
                return Reply(text: "[SKIP]")
            }
        ])
        let f = try await ScreenFixture([], engine: engine)
        defer { f.close() }
        let workspace = f.workspace
        f.enable()
        workspace.chat.settings.contextLimit = 16_384
        for question in ["Едем на пристань Ольха", "А потом?", "Во сколько?"] {
            workspace.chat.draft = question
            workspace.submit()
            try await f.data.wait { !workspace.chat.busy }
        }
        let first = workspace.tab.id
        workspace.chat.settings.contextLimit = 4_096
        XCTAssertEqual(workspace.chat.contextLimit, 16_384)
        let echo = try await workspace.chat.screenComment(jpeg: Data([1]), prompt: "Присмотрись", language: "ru", recognizedText: [])
        XCTAssertNil(echo, "Do not voice the user's last sentence as a new thought")
        let app = f.controller()
        try select("Комментарии к экрану", in: app.companionMenu())
        try f.capture.changeFrame(0.65)
        await f.viewing.comments?.check()?.value
        try await f.data.wait { !f.voice.speakingScreenComment }
        XCTAssertEqual(workspace.chat.messages.last?.text, "Похоже, на воду лучше выйти пораньше.")
        await workspace.newChat()
        XCTAssertNil(f.viewing.comments)
        workspace.chat.settings.contextLimit = 4_096
        XCTAssertEqual(workspace.chat.contextLimit, 4_096)
        try select("Комментарии к экрану", in: app.companionMenu())
        try f.capture.changeFrame(0.72)
        await f.viewing.comments?.check()?.value
        XCTAssertTrue(workspace.chat.messages.isEmpty)
        await workspace.select(first)
        XCTAssertEqual(workspace.chat.contextLimit, 16_384)
        XCTAssertEqual(workspace.chat.messages.last?.text, "Похоже, на воду лучше выйти пораньше.")
        let remaining = await engine.steps.count
        XCTAssertEqual(remaining, 0)
    }

    func testCommentReusesRecapAndBoundsLargeTurnsEvenWithASmallWindow() {
        let config = ScreenRequestDefaults.current.comments
        let question = ChatItem(user: true, text: "Старт " + String(repeating: "текст ", count: 3000) + " финиш")
        let answer = ChatItem(user: false, text: "Последний ответ")
        let rows = Array(repeating: [question, answer], count: 8).flatMap { $0 }
        for window in [3072, 4096, 8192, 32_768, 65_536] {
            let prompt = ScreenCommentPrompt(items: rows[...], jpeg: Data([1]), role: "Собеседница", prompt: config.prompt,
                language: "ru", recent: [], recognizedText: [], summary: "Контакт — Артём", contextLimit: window)
            let combined = prompt.turns.map(\.text).joined(separator: "\n")
            XCTAssertTrue(combined.contains("Контакт — Артём"), "\(window)")
            XCTAssertTrue(combined.contains("Старт") && combined.contains("финиш"), "\(window)")
            XCTAssertTrue(combined.contains("Последний ответ"), "\(window)")
            XCTAssertLessThanOrEqual(ContextMemory.estimatedTokens(prompt.turns) + config.outputLimit, window)
        }
    }

    func testLongRoleOCRAndCommentInstructionsShareOneWindowWithHistory() throws {
        let config = ScreenRequestDefaults.current
        let image = Data([1, 2, 3])
        let old = [ChatItem(user: true, text: "Проект называется Зефир."), ChatItem(user: false, text: "Запомнила.")]
        let long = String(repeating: "абвгд 🚣‍♀️ ", count: 800)
        for limit in [3072, 4096, 8192, 65_536] {
            let comment = ScreenCommentPrompt(items: old[...], jpeg: image, role: long, prompt: "Спорь. " + long,
                language: "ru", recent: Array(repeating: long, count: 5), recognizedText: [long],
                summary: long, contextLimit: limit)
            let request = ScreenRequestPrompt(items: old[...], jpeg: image, role: long, language: "ru",
                question: "С чего начать?" + long + "А сейчас?", recognizedText: [long],
                windowContext: long, alongside: true, summary: long, contextLimit: limit)
            for (list, output) in [(comment.turns, config.comments.outputLimit), (request.turns, config.look.outputLimit)] {
                XCTAssertEqual(list.flatMap(\.images), [image])
                XCTAssertLessThanOrEqual(ContextMemory.estimatedTokens(list) + output, limit, "window \(limit)")
                XCTAssertTrue(list.contains { $0.text.contains("Зефир") }, "window \(limit)")
                XCTAssertFalse(list.contains { $0.text.contains("�") })
            }
            XCTAssertTrue(comment.turns.first?.text.contains("Спорь") == true)
            XCTAssertTrue(comment.turns.last?.text.contains(config.comments.dialogueRequest) == true)
            let input = try XCTUnwrap(request.turns.last?.text)
            XCTAssertTrue(input.contains("С чего начать?") && input.contains("А сейчас?"))
        }
        for limit in 0...64 {
            XCTAssertLessThanOrEqual(ScreenDialogueHistory.fit(long, bytes: limit).utf8.count, limit)
        }
    }

    func testCommentContextFiltersToolsFailuresAndOldImages() {
        let pixels = Data("only new pixels".utf8)
        var prior = ChatItem(user: false, text: "Ответ второй")
        prior.toolTurns = [Turn(role: "tool", text: "tool secret")]
        let items = [
            ChatItem(user: true, text: "Вопрос первый"), ChatItem(user: false, text: "Ответ первый"),
            ChatItem(user: true, text: "Вопрос второй"), prior,
            ChatItem(user: true, text: "Удалено", removed: true), ChatItem(user: false, text: "Старая реплика", screenComment: true)
        ]
        let prompt = ScreenCommentPrompt(items: items[...], jpeg: pixels, role: "Собеседница", prompt: "Своя мысль",
                                         language: "ru", recent: [], recognizedText: ["Проверка"], contextLimit: 4_096)
        XCTAssertEqual(prompt.turns.flatMap(\.images), [pixels])
        let content = prompt.turns.map(\.text).joined(separator: "\n")
        for wanted in ["Вопрос первый", "Ответ первый", "Вопрос второй", "Ответ второй", "Проверка"] {
            XCTAssertTrue(content.contains(wanted))
        }
        for unwanted in ["Удалено", "Старая реплика", "tool secret"] {
            XCTAssertFalse(content.contains(unwanted))
        }
        XCTAssertTrue(prompt.turns.first?.text.contains("Своя мысль") == true)
        for muted in ["[skip]", "SKIP", "Нечего комментировать.", "Без комментариев!", "", "<think>test</think>", "{\"speak\":false}",
                      String(repeating: "текст ", count: 21)] {
            XCTAssertNil(ScreenCommentPrompt.spokenText(Reply(text: muted), recent: []))
        }
    }
}
