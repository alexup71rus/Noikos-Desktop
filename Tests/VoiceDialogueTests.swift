import AppKit
import XCTest
@testable import SuperGemDesktop

@MainActor
private final class TestMicrophone: DialogueInput {
    var microphoneUID = ""
    var events = [(TinyASREvent) -> Void]()
    var languages = [String]()
    var manual = false
    var recording = false
    var finalized = false
    func start(language: String, automatic: Bool, onEvent: @escaping (TinyASREvent) -> Void) async throws {
        events.append(onEvent)
        languages.append(language)
        manual = !automatic
        recording = true
    }
    func enableAutomatic() { manual = false }
    func finish() { finalized = true; recording = false }
    func stop() { recording = false }
}

@MainActor
private final class TestSpeaker: DialogueOutput {
    var replies = [String]()
    var hold = false
    var startingLevel = 0.7
    private(set) var meter: ((Double) -> Void)?
    var onPlay: (() -> Void)?
    func speak(_ text: String, choice: SpeechChoice, onCaption: @escaping (String) -> Void,
               onLevel: @escaping (Double) -> Void) async throws {
        replies.append(text)
        onPlay?()
        onCaption(text)
        meter = onLevel
        defer { meter = nil }
        onLevel(startingLevel)
        while hold { try await Task.sleep(for: .milliseconds(10)) }
    }
    func stop() {}
}

@MainActor
private final class FakeLiveSession: LiveConversation {
    var microphoneUID = ""
    var started = false
    var post: ((LiveConversationEvent) -> Void)?
    func start(key: String, voice: String, language: String, role: String, onEvent: @escaping (LiveConversationEvent) -> Void) async throws {
        XCTAssertEqual(key, "test-credential")
        XCTAssertEqual(voice, "pearl")
        XCTAssertEqual(role, AssistantRole.assistant.instructions)
        XCTAssertEqual(language, "ru")
        started = true
        post = onEvent
    }
    var held = false
    var finished = false
    func startPushToTalk(key: String, voice: String, language: String, role: String, onEvent: @escaping (LiveConversationEvent) -> Void) async throws {
        try await start(key: key, voice: voice, language: language, role: role, onEvent: onEvent)
        held = true
    }
    func finishInput() { finished = true; held = false }
    func lockInput() { held = false }
    func stop() { started = false; held = false; finished = false }
}

@MainActor private final class FakeVoicePreview: GPTLivePreviewing {
    var started: [(String, String)] = []
    var events = [(GPTLiveVoicePreview.Event) -> Void]()
    var stopped = 0
    func start(key: String, credentialID: UUID, voice: String, language: String,
               onEvent: @escaping (GPTLiveVoicePreview.Event) -> Void) {
        started.append((voice, language))
        events.append(onEvent)
    }
    func stop() { stopped += 1 }
}

private actor DelayedVoiceEngine: ChatInference {
    var waiting = true
    let finalText: String
    init(finalText: String = "Первая фраза. Вторая фраза.") {
        self.finalText = finalText
    }
    func releaseReply() { waiting = false }
    func unload() {}
    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions, onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        XCTAssertTrue(tools.isEmpty)
        XCTAssertFalse(thinking)
        onText("Первая фраза. Вт")
        while waiting { try await Task.sleep(for: .milliseconds(10)) }
        onText("орая фраза.")
        return Reply(text: finalText)
    }
}

@MainActor
final class VoiceDialogueTests: XCTestCase {
    func testBluetoothProfileChangeRecoversTheUnfinishedPhrase() {
        typealias Profile = VoiceAudioRoute.BluetoothOutput
        let handsFree = Profile(device: 85, latency: 240, rate: 48000)
        let stereo = Profile(device: 85, latency: 7680, rate: 48000)
        XCTAssertTrue(handsFree.changedProfile(to: stereo))
        XCTAssertTrue(stereo.changedProfile(to: .init(device: 85, latency: 7680, rate: 24000)))
        XCTAssertFalse(stereo.changedProfile(to: .init(device: 85, latency: 7600, rate: 48000)))
        XCTAssertFalse(stereo.changedProfile(to: .init(device: 92, latency: 240, rate: 48000)))
        XCTAssertFalse(stereo.changedProfile(to: nil))
        var progress = SpeechPlaybackProgress(profile: handsFree, offset: 0, speed: 1.1, started: 100)
        XCTAssertTrue(progress.finishedEarly(duration: 5.5, now: 102))
        XCTAssertFalse(progress.finishedEarly(duration: 5.5, now: 105))
        progress.confirmed = 2.2
        XCTAssertEqual(progress.resumeAt, 1.705, accuracy: 0.001)
        let retry = SpeechPlaybackProgress(profile: stereo, offset: progress.resumeAt, speed: 1.1, started: 103)
        XCTAssertEqual(retry.resumeAt, progress.resumeAt)
        XCTAssertFalse(retry.finishedEarly(duration: 5.5, now: 106.5))
    }

    @MainActor func testLiveVoicePreviewCancelsOnChangeAndDoesNotMutateLocalVoice() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let catalog = ModelCatalog(defaults: data.defaults, directory: data.root.appending(path: "Models"),
                                   credential: .init(read: { _ in "test-credential" }, write: { _, _ in }))
        var profile = RemoteProfile()
        profile.base = "https://api.openai.com/v1"
        profile.model = "gpt-6-luna"
        try catalog.saveProvider(profile, newKey: nil)
        let mic = TestMicrophone(), output = TestSpeaker(), service = FakeVoicePreview()
        let call = VoiceDialogue(input: mic, output: output, defaults: data.defaults, livePreview: service)
        let original = call.choice
        call.usesGPTLive = true
        call.liveLanguage = "uk"
        call.liveVoice = "pearl"
        call.previewLive(using: catalog)
        XCTAssertTrue(call.preparingPreview && call.previewing)
        XCTAssertEqual(service.started.first?.0, "pearl")
        XCTAssertEqual(service.started.first?.1, "uk")
        let old = try XCTUnwrap(service.events.first)
        old(.level(0, playing: false))
        XCTAssertTrue(call.preparingPreview)
        XCTAssertNil(call.speechLevels.value)
        old(.level(0.7, playing: true))
        XCTAssertTrue(call.previewing && !call.preparingPreview)
        XCTAssertEqual(call.speechLevels.value, 0.7)
        old(.level(0, playing: false))
        XCTAssertTrue(call.previewing && !call.preparingPreview)
        XCTAssertNil(call.speechLevels.value)
        call.liveVoice = "marin"
        XCTAssertFalse(call.previewing)
        XCTAssertEqual(service.stopped, 1)
        call.previewLive(using: catalog)
        old(.failure("late"))
        old(.level(1, playing: true))
        XCTAssertTrue(call.preparingPreview)
        XCTAssertNil(call.speechLevels.value)
        XCTAssertNil(call.previewError)
        service.events.last?(.failure("network"))
        XCTAssertFalse(call.previewing)
        XCTAssertEqual(call.previewError, "network")
        call.previewLive(using: catalog)
        call.usesGPTLive = false
        XCTAssertFalse(call.previewing || call.preparingPreview)
        XCTAssertNil(call.previewError)
        XCTAssertEqual(call.choice, original)
        XCTAssertTrue(mic.events.isEmpty && output.replies.isEmpty)
    }

    func testLocalVoicePreviewTracksAudiblePlaybackAndSilence() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let output = TestSpeaker()
        output.hold = true
        output.startingLevel = 0
        let call = VoiceDialogue(input: TestMicrophone(), output: output, defaults: data.defaults)
        call.preview()
        try await data.wait { output.meter != nil }
        let meter = try XCTUnwrap(output.meter)
        XCTAssertTrue(call.preparingPreview && call.previewing)
        XCTAssertNil(call.speechLevels.value)

        meter(0.7)
        meter(0)
        XCTAssertEqual(call.speechLevels.value, 0)
        XCTAssertFalse(call.preparingPreview)
        try await Task.sleep(for: .milliseconds(210))
        meter(0)
        XCTAssertNil(call.speechLevels.value)
        XCTAssertTrue(call.previewing)

        meter(0.8)
        XCTAssertEqual(call.speechLevels.value, 0.8)
        call.stopPreview()
        meter(1)
        XCTAssertNil(call.speechLevels.value)
        XCTAssertFalse(call.previewing || call.preparingPreview)
    }

    func testFastSpeechDoesNotRepeatPrefixOrChangeChatSettings() async throws {
        for hold in [true, false] {
            let fixture = try ChatFixture()
            defer { fixture.close() }
            try await fixture.withModel()
            let engine = DelayedVoiceEngine()
            let ws = fixture.workspace(engine)
            ws.chat.toolsEnabled = true
            ws.chat.settings.thinking = true
            let microphone = TestMicrophone(), speaker = TestSpeaker()
            speaker.hold = hold
            let call = VoiceDialogue(input: microphone, output: speaker, defaults: fixture.defaults)
            defer { call.end() }
            XCTAssertFalse(call.fastReplies)
            call.fastReplies = true
            call.begin(in: ws)
            try await fixture.wait { microphone.recording }
            microphone.events[0](.final("Тест"))
            try await fixture.wait { !speaker.replies.isEmpty }
            XCTAssertEqual(speaker.replies, ["Первая фраза."])
            XCTAssertTrue(ws.chat.busy)
            XCTAssertFalse(microphone.recording)
            await engine.releaseReply()
            try await fixture.wait { !ws.chat.busy }
            speaker.hold = false
            try await fixture.wait { microphone.events.count == 2 }
            XCTAssertEqual(speaker.replies, ["Первая фраза.", "Вторая фраза."])
            XCTAssertTrue(ws.chat.toolsEnabled)
            XCTAssertTrue(ws.chat.settings.thinking)
            XCTAssertEqual(ws.chat.items.last?.text, "Первая фраза. Вторая фраза.")
        }
    }

    func testFastSpeechPlaysTheFinalReplyIfTheStreamedSentenceWasRewritten() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        try await fixture.withModel()
        let final = "Итоговый ответ. Вторая фраза."
        let engine = DelayedVoiceEngine(finalText: final)
        let workspace = fixture.workspace(engine)
        let microphone = TestMicrophone(), speaker = TestSpeaker()
        speaker.hold = true
        let call = VoiceDialogue(input: microphone, output: speaker, defaults: fixture.defaults)
        defer { call.end() }
        call.fastReplies = true
        call.begin(in: workspace)
        try await fixture.wait { microphone.recording }
        microphone.events[0](.final("Тест"))
        try await fixture.wait { speaker.replies == ["Первая фраза."] }
        await engine.releaseReply()
        try await fixture.wait { !workspace.chat.busy }
        speaker.hold = false
        try await fixture.wait { microphone.events.count == 2 }
        XCTAssertEqual(speaker.replies, ["Первая фраза.", final])
    }

    func testVoiceSearchSpeaksTheFinalReplyWithAndWithoutFastReplies() async throws {
        for fastReplies in [true, false] {
            let query = "цвет указателей на тропе"
            let final = "Следуйте синим указателям. Маршрут отмечен на карте."
            var searches: [String] = []
            let fixture = try ChatFixture(webSearch: { query, provider, _ in
                searches.append(query)
                return try toolJSON(["provider": provider.rawValue, "results": [
                    ["url": "https://example.invalid/trail", "title": "Карта тропы", "snippet": "Синие указатели"]
                ]])
            })
            defer { fixture.close() }
            try await fixture.withModel()
            fixture.hub.webEnabled = true
            let workspace = fixture.workspace(ScriptedEngine([
                { _, tools in
                    XCTAssertEqual(tools.map(\.name), ["web_search"])
                    return Reply(text: "Это популярная тропа. На маршруте есть указатели.",
                                 calls: [.init(name: "web_search", arguments: ["query": query])])
                },
                { messages, _ in
                    let evidence = try XCTUnwrap(messages.last { $0.role == "tool" })
                    XCTAssertTrue(evidence.text.contains("Синие указатели"))
                    return Reply(text: final)
                }
            ]))
            let microphone = TestMicrophone(), speaker = TestSpeaker()
            let call = VoiceDialogue(input: microphone, output: speaker, defaults: fixture.defaults)
            defer { call.end() }
            call.fastReplies = fastReplies
            call.begin(in: workspace)
            try await fixture.wait { microphone.recording }
            microphone.events[0](.final(query))
            try await fixture.wait { workspace.chat.approval != nil || microphone.events.count == 2 }
            XCTAssertNil(workspace.chat.approval)
            XCTAssertEqual(searches, [query])
            XCTAssertEqual(speaker.replies, [final], "fastReplies = \(fastReplies)")
            XCTAssertEqual(workspace.chat.items.last?.text, final)
            XCTAssertEqual(call.stage, .listening)
        }
    }

    func testVoiceSourcePreferencesRoundTrip() throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        let call = VoiceDialogue(input: TestMicrophone(), output: TestSpeaker(), defaults: fixture.defaults)
        XCTAssertEqual(call.sources, VoiceSources())
        call.sources.web = false
        call.sources.knowledge = false
        call.sources.memory = true
        call.sources.documents = true
        call.sources.skills = true
        call.sources.weather = false
        let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.identity))
        let reopened = VoiceDialogue(input: TestMicrophone(), output: TestSpeaker(), defaults: defaults)
        XCTAssertEqual(reopened.sources, call.sources)
    }

    func testInterruptWhileGeneratingResumesVoiceWithoutOpeningAnotherChat() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        try await fixture.withModel()
        let ws = fixture.workspace(DelayedVoiceEngine())
        ws.chat.toolsEnabled = false
        let mic = TestMicrophone(), speaker = TestSpeaker()
        let call = VoiceDialogue(input: mic, output: speaker, defaults: fixture.defaults)
        defer { call.end() }
        call.begin(in: ws)
        try await fixture.wait { mic.recording }
        mic.events[0](.final("Первый вопрос"))
        try await fixture.wait { ws.chat.items.last?.text.isEmpty == false }
        XCTAssertTrue(speaker.replies.isEmpty)
        call.interrupt()
        try await fixture.wait { mic.events.count == 2 }
        XCTAssertEqual(call.stage, .listening)
        XCTAssertFalse(ws.chat.busy)
        XCTAssertTrue(speaker.replies.isEmpty)
        XCTAssertEqual(ws.chat.items.count, 2)
    }

    func testManualInterruptionDuringEarlySpeechHonorsKeyRelease() async throws {
        for released in [true, false] {
            let fixture = try ChatFixture()
            defer { fixture.close() }
            try await fixture.withModel()
            let ws = fixture.workspace(DelayedVoiceEngine())
            let mic = TestMicrophone(), speaker = TestSpeaker()
            speaker.hold = true
            let call = VoiceDialogue(input: mic, output: speaker, defaults: fixture.defaults)
            defer { call.end() }
            call.fastReplies = true
            let app = ApplicationController(workspace: ws, dialogue: call)
            app.startHold(.shortcut)
            try await fixture.wait { mic.recording }
            app.releaseShortcut()
            mic.events[0](.final("Тест"))
            try await fixture.wait { call.stage == .speaking && !speaker.replies.isEmpty }
            app.startHold(.shortcut)
            XCTAssertEqual(call.stage, .starting)
            if released { app.releaseShortcut() }
            try await fixture.wait { !ws.chat.busy && call.stage == (released ? .off : .listening) }
            XCTAssertEqual(mic.recording, !released)
        }
    }

    func testFirstSentenceSkipsIncompleteTextMarkupAndCalls() {
        XCTAssertEqual(SpokenText.firstSentence("Можно. Ещё"), "Можно.")
        for sample in ["Текст.", "Число 3.14", "Вызов {}. Ещё", "[Сайт](https://site.ru). Ещё", "Поищу. Ещё", "~~~. Ещё"] {
            XCTAssertNil(SpokenText.firstSentence(sample))
        }
    }

    func testGlobalHoldUsesOneTurnKeepsFrontAppAndCancelsChords() async throws {
        _ = NSApplication.shared
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let workspace = data.workspace(ScriptedEngine([{ _, _ in Reply(text: "Ответ.") }]))
        workspace.chat.draft = "Личный черновик"
        workspace.chat.toolsEnabled = false
        let input = TestMicrophone(), output = TestSpeaker()
        let call = VoiceDialogue(input: input, output: output, defaults: data.defaults)
        let app = ApplicationController(workspace: workspace, dialogue: call)
        let visible = NSApp.windows.filter(\.isVisible).map(\.windowNumber)
        var sample = OptionHold.Sample(time: 0, flags: [], activity: 14)
        var polls = 0
        let shortcut = VoiceShortcut(defaults: data.defaults) { polls += 1; return sample }
        shortcut.start(onPress: { app.startHold(.shortcut) }, onRelease: app.releaseShortcut, onCancel: app.cancelShortcut)
        defer { shortcut.stop(); call.end() }
        XCTAssertEqual(shortcut.label, "⌥ Option")
        XCTAssertTrue(shortcut.isAvailable)
        for i in 0...1 {
            let t = Double(i + 1)
            let previous = polls
            sample = .init(time: t, flags: .maskAlternate, activity: 14)
            try await data.wait { polls > previous }
            sample = .init(time: t + 0.2, flags: .maskAlternate, activity: 14)
            try await data.wait { input.recording && call.holding }
            XCTAssertTrue(input.manual)
            input.events[i](.partial("Слышно"))
            XCTAssertEqual(call.caption, .init(text: "Слышно", reply: false))
            XCTAssertFalse(workspace.chat.busy)
            if i == 0 {
                sample = .init(time: t + 0.5, flags: [], activity: 14)
                try await data.wait { input.finalized }
                XCTAssertFalse(input.recording)
                input.events[i](.final("Вопрос"))
                try await data.wait { !call.active && output.replies.count == 1 }
                XCTAssertEqual(call.caption, .init(text: "Ответ.", reply: true))
            } else {
                sample = .init(time: t + 0.5, flags: .maskAlternate, activity: 15)
                try await data.wait { !call.active }
                input.events[i](.final("Не отправляй"))
                XCTAssertTrue(call.caption.text.isEmpty)
            }
        }
        XCTAssertEqual(workspace.chat.items.map(\.text), ["Вопрос", "Ответ."])
        XCTAssertEqual(workspace.chat.draft, "Личный черновик")
        XCTAssertEqual(NSApp.windows.filter(\.isVisible).map(\.windowNumber), visible)
    }

    func testHoldBeforeSetupAndEarlyReleaseNeverStartCaptureLater() async throws {
        _ = NSApplication.shared
        let data = try ChatFixture()
        defer { data.close() }
        let ws = data.workspace(ScriptedEngine([]))
        let input = TestMicrophone()
        let call = VoiceDialogue(input: input, output: TestSpeaker(), defaults: data.defaults)
        let app = ApplicationController(workspace: ws, dialogue: call)
        let windows = NSApp.windows.filter(\.isVisible).map(\.windowNumber)
        app.startHold(.shortcut)
        XCTAssertFalse(call.active)
        XCTAssertEqual(NSApp.windows.filter(\.isVisible).map(\.windowNumber), windows)
        try await data.withModel()
        app.startHold(.shortcut)
        XCTAssertTrue(call.holding)
        app.releaseShortcut()
        await Task.yield()
        XCTAssertFalse(input.recording || call.active)
        XCTAssertTrue(input.events.isEmpty)
    }

    func testSwipeUpPromotesInPlaceWithoutReopeningMicrophone() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let ws = data.workspace(ScriptedEngine([{ _, _ in Reply(text: "Один ответ") }]))
        ws.chat.toolsEnabled = false
        let input = TestMicrophone()
        let call = VoiceDialogue(input: input, output: TestSpeaker(), defaults: data.defaults)
        defer { call.end() }
        call.begin(in: ws, activation: .pointer)
        try await data.wait { input.recording }
        input.events[0](.partial("Начало"))
        call.lockConversation()
        XCTAssertTrue(call.automatic)
        XCTAssertFalse(input.manual)
        XCTAssertEqual(call.partial, "Начало")
        XCTAssertEqual(input.events.count, 1)
        input.events[0](.final("Начало и конец"))
        try await data.wait { call.stage == .listening && input.events.count == 2 }
        XCTAssertFalse(input.manual)
        XCTAssertEqual(ws.chat.items.first?.text, "Начало и конец")
    }

    func testBackgroundCallDoesNotOpenMainWindow() async throws {
        _ = NSApplication.shared
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let workspace = data.workspace(ScriptedEngine([]))
        let input = TestMicrophone()
        let call = VoiceDialogue(input: input, output: TestSpeaker(), defaults: data.defaults)
        let controller = ApplicationController(workspace: workspace, dialogue: call)
        let visible = NSApp.windows.filter(\.isVisible).map(\.windowNumber)
        controller.toggleDialogue()
        try await data.wait { input.recording }
        XCTAssertEqual(NSApp.windows.filter(\.isVisible).map(\.windowNumber), visible)
        controller.hidePanel()
        XCTAssertTrue(call.active)
        controller.toggleDialogue()
        XCTAssertFalse(input.recording)
    }

    func testGPTLiveBypassesChatAndRejectsOtherProviderKeys() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let catalog = ModelCatalog(defaults: data.defaults, directory: data.root.appending(path: "Models"),
                                   credential: .init(read: { _ in "test-credential" }, write: { _, _ in }))
        var profile = RemoteProfile()
        profile.base = "https://example.test/v1"
        profile.model = "demo"
        let other = try catalog.saveProvider(profile, newKey: nil, name: "Other", editing: nil)
        XCTAssertThrowsError(try catalog.liveKey(id: other))
        profile.base = "https://api.openai.com/v1"
        profile.model = "gpt-6-luna"
        let official = try catalog.saveProvider(profile, newKey: nil, name: "OpenAI", editing: nil)
        XCTAssertThrowsError(try catalog.liveKey(id: other))
        XCTAssertEqual(catalog.liveProvider(id: nil)?.id, official)
        let workspace = DesktopWorkspace(models: catalog, skills: data.skills, hub: data.hub, engine: ScriptedEngine([]),
            directory: data.root.appending(path: "chats"), adapters: data.root.appending(path: "adapters"), defaults: data.defaults)
        workspace.chat.draft = "Не отправлять"
        workspace.roles.select(AssistantRole.assistant.id)
        let mic = TestMicrophone(), output = TestSpeaker(), live = FakeLiveSession()
        let call = VoiceDialogue(input: mic, output: output, defaults: data.defaults, live: live)
        call.usesGPTLive = true
        call.sources.web = false
        call.microphoneUID = "builtin-test"
        call.liveLanguage = "ru"
        call.liveVoice = "pearl"
        call.begin(in: workspace)
        try await data.wait { call.stage == .listening && live.started }
        XCTAssertEqual(live.microphoneUID, "builtin-test")
        XCTAssertTrue(call.automatic)
        live.post?(.subtitle("Привет", reply: false))
        XCTAssertEqual(call.caption, .init(text: "Привет", reply: false))
        live.post?(.level(0.7, playing: true))
        live.post?(.subtitle("Слышу!", reply: true))
        XCTAssertEqual(call.stage, .speaking)
        XCTAssertEqual(call.speechLevels.value, 0.7)
        XCTAssertEqual(call.caption, .init(text: "Слышу!", reply: true))
        call.end()
        live.post?(.subtitle("Поздно", reply: true))
        XCTAssertFalse(live.started)
        XCTAssertNil(call.speechLevels.value)
        XCTAssertTrue(call.caption.text.isEmpty)
        XCTAssertTrue(output.replies.isEmpty && mic.events.isEmpty && workspace.chat.items.isEmpty)
        XCTAssertEqual(workspace.chat.draft, "Не отправлять")
        call.begin(in: workspace, activation: .shortcut)
        try await data.wait { call.holding && live.held }
        call.finishPhrase()
        XCTAssertTrue(live.finished)
        live.post?(.level(0.6, playing: false))
        XCTAssertEqual(call.stage, .waiting)
        live.post?(.level(0.5, playing: true))
        XCTAssertEqual(call.speechLevels.value, 0.5)
        live.post?(.level(0, playing: false))
        XCTAssertEqual(call.stage, .waiting)
        XCTAssertNil(call.speechLevels.value)
        XCTAssertFalse(call.holding)
        live.post?(.subtitle("Ответ", reply: true))
        live.post?(.closed)
        XCTAssertFalse(call.active)
        XCTAssertEqual(call.caption, .init(text: "Ответ", reply: true))
        call.begin(in: workspace, activation: .pointer)
        try await data.wait { live.held }
        call.lockConversation()
        XCTAssertTrue(call.automatic)
        XCTAssertFalse(live.held || live.finished)
        call.end()
    }

    func testSystemRecognizerEndsAPhraseInsteadOfDictatingIntoEditor() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let workspace = data.workspace(ScriptedEngine([{ _, _ in Reply(text: "Привет!") }]))
        workspace.chat.toolsEnabled = false
        let tiny = TestMicrophone(), system = TestMicrophone(), speaker = TestSpeaker()
        let call = VoiceDialogue(input: tiny, output: speaker, defaults: data.defaults, systemInput: system)
        XCTAssertEqual(call.microphoneUID, "")
        call.microphoneUID = "builtin-test"
        call.recognizer = .system
        call.begin(in: workspace)
        try await data.wait { system.recording }
        XCTAssertEqual(system.microphoneUID, "builtin-test")
        XCTAssertTrue(tiny.events.isEmpty)
        XCTAssertEqual(call.symbol, "mic.fill")
        system.events[0](.partial("Ты"))
        XCTAssertEqual(workspace.chat.draft, "")
        system.events[0](.final("Ты здесь?"))
        try await data.wait { speaker.replies == ["Привет!"] && system.events.count == 2 }
        call.recognizer = .tinyASR
        XCTAssertFalse(system.recording)
        XCTAssertEqual(call.symbol, "waveform")
        let reopened = VoiceDialogue(input: tiny, output: speaker, defaults: data.defaults)
        XCTAssertEqual(reopened.recognizer, .tinyASR)
        XCTAssertEqual(reopened.microphoneUID, "builtin-test")
        reopened.begin(in: workspace, activation: .shortcut)
        try await data.wait { tiny.recording }
        XCTAssertEqual(tiny.microphoneUID, "builtin-test")
        reopened.end()
    }

    func testLongCaptionsKeepWordsAndTimingOrder() {
        let text = Array(repeating: "Здесь длинный текст для субтитров", count: 6).joined(separator: " ")
        let pages = SpokenText.captionPages(text)
        XCTAssertGreaterThan(pages.count, 1)
        XCTAssertEqual(pages.map(\.text).joined(separator: " "), text)
        XCTAssertEqual(pages.first?.start, 0)
        XCTAssertTrue(pages.allSatisfy { $0.text.count <= 76 && $0.start < 1 })
        XCTAssertEqual(pages.map(\.start), pages.map(\.start).sorted())
    }
    func testAutoDialogueUsesCurrentChatAndDoesNotHearItsReply() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let engine = ScriptedEngine([{ turns, _ in
            XCTAssertTrue(turns.first?.text.contains("голосовой разговор") == true)
            XCTAssertEqual(turns.last?.text, "Слышишь?")
            return Reply(text: "Слышу.")
        }, { turns, _ in
            XCTAssertEqual(turns.last?.text, "Второй вопрос")
            XCTAssertTrue(turns.contains { $0.text.contains("Слышу.") })
            return Reply(text: "Второй ответ.")
        }])
        let workspace = data.workspace(engine)
        workspace.chat.toolsEnabled = false
        let microphone = TestMicrophone(), speaker = TestSpeaker()
        speaker.onPlay = { XCTAssertFalse(microphone.recording) }
        let call = VoiceDialogue(input: microphone, output: speaker, defaults: data.defaults)
        defer { call.end() }
        call.enabled = true
        call.begin(in: workspace)
        try await data.wait { call.stage == .listening }
        let first = try XCTUnwrap(microphone.events.first)
        first(.partial("Слы"))
        XCTAssertEqual(call.partial, "Слы")
        XCTAssertEqual(call.caption, .init(text: "Слы", reply: false))
        XCTAssertTrue(workspace.chat.items.isEmpty && workspace.chat.draft.isEmpty)
        first(.final(" Слышишь? "))
        first(.final("Запоздалый результат"))
        try await data.wait { call.stage == .listening && microphone.events.count == 2 }
        XCTAssertEqual(speaker.replies, ["Слышу."])
        XCTAssertTrue(call.partial.isEmpty)
        microphone.events[1](.final(""))
        try await data.wait { call.stage == .listening && microphone.events.count == 3 }
        speaker.hold = true
        microphone.events[2](.final("Второй вопрос"))
        try await data.wait { call.stage == .speaking && call.level > 0 }
        XCTAssertEqual(call.caption, .init(text: "Второй ответ.", reply: true))
        call.interrupt()
        XCTAssertTrue(call.caption.text.isEmpty)
        try await data.wait { call.stage == .listening && microphone.events.count == 4 }
        call.enabled = false
        microphone.events[3](.final("Поздняя фраза"))
        XCTAssertFalse(microphone.recording)
        XCTAssertFalse(call.active)
        XCTAssertEqual(workspace.chat.items.map(\.text), ["Слышишь?", "Слышу.", "Второй вопрос", "Второй ответ."])
    }

    func testButtonModePreservesDraftAndRequiresExplicitCaptureAfterEachReply() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let workspace = data.workspace(ScriptedEngine([{ _, _ in Reply(text: "Hello!") }]))
        workspace.chat.toolsEnabled = false
        let microphone = TestMicrophone(), speaker = TestSpeaker()
        let call = VoiceDialogue(input: microphone, output: speaker, defaults: data.defaults)
        call.enabled = true
        call.choice = SpeechChoice(language: "en", speed: 1.1)
        let reopened = VoiceDialogue(input: microphone, output: speaker, defaults: data.defaults)
        XCTAssertTrue(reopened.enabled)
        XCTAssertEqual(call.choice, reopened.choice)
        workspace.chat.draft = "Не отправлять"
        call.begin(in: workspace, activation: .pointer)
        XCTAssertTrue(call.active)
        XCTAssertEqual(workspace.chat.draft, "Не отправлять")
        try await data.wait { call.stage == .listening }
        XCTAssertEqual(microphone.languages, ["en"])
        XCTAssertTrue(microphone.manual)
        call.finishPhrase()
        XCTAssertTrue(microphone.finalized)
        microphone.events[0](.final("Hello"))
        try await data.wait { call.stage == .off && speaker.replies == ["Hello!"] }
        XCTAssertEqual(workspace.chat.items.first?.text, "Hello")
        XCTAssertEqual(workspace.chat.draft, "Не отправлять")
        XCTAssertFalse(microphone.recording)
        XCTAssertEqual(call.caption, .init(text: "Hello!", reply: true))
        call.begin(in: workspace, activation: .pointer)
        try await data.wait { call.stage == .listening }
        await workspace.newChat()
        microphone.events[1](.final("Запоздалый результат"))
        XCTAssertFalse(call.active)
        XCTAssertFalse(microphone.recording)
        XCTAssertTrue(workspace.chat.items.isEmpty)
    }

    func testVoiceFailureStopsTheLoopAndPreviewNeverSendsChat() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let workspace = data.workspace(ScriptedEngine([{ _, _ in throw SuperGemError("Нет подключения") }]))
        let microphone = TestMicrophone(), speaker = TestSpeaker()
        let call = VoiceDialogue(input: microphone, output: speaker, defaults: data.defaults)
        call.preview()
        try await data.wait { !call.previewing }
        XCTAssertTrue(workspace.chat.items.isEmpty)
        XCTAssertTrue(microphone.events.isEmpty)
        call.enabled = true
        call.begin(in: workspace)
        try await data.wait { call.stage == .listening }
        microphone.events[0](.final("Проверка"))
        try await data.wait { !call.active }
        XCTAssertEqual(workspace.chat.items.last?.problem, "Нет подключения")
        XCTAssertFalse(microphone.recording)
        XCTAssertEqual(speaker.replies, [call.choice.sample])
        call.begin(in: workspace, activation: .shortcut)
        try await data.wait { call.stage == .listening }
        microphone.events[1](.failure("Нет микрофона"))
        XCTAssertEqual(workspace.message, "Нет микрофона")
        XCTAssertEqual(call.shortcutError, "Нет микрофона")
        XCTAssertFalse(call.active)
        call.begin(in: workspace, activation: .shortcut)
        XCTAssertNil(call.shortcutError)
        call.end()
    }

    func testSpeakableContentAndCatalog() throws {
        XCTAssertEqual(SpokenText.phrases("**Смотри** [сайт](https://example.org). " +
            "~~~ " + String(repeating: "\u{60}", count: 3) + "let x = 42" + String(repeating: "\u{60}", count: 3) + "\nТест!"),
            ["Смотри сайт.", "Тест!"])
        let catalog = #"""
        {"ru_RU-test-medium":{"name":"test","language":{"code":"ru_RU","name_native":"Русский"},"quality":"medium",
        "num_speakers":2,"speaker_id_map":{"Б":1,"А":0},
        "files":{"ru/ru_RU-test-medium.onnx":{"size_bytes":10,"md5_digest":"00"},
        "ru/ru_RU-test-medium.onnx.json":{"size_bytes":15,"md5_digest":"11"}}}}
        """#
        let model = try XCTUnwrap(PiperCatalogEntry.decode(Data(catalog.utf8)).first)
        XCTAssertEqual(model.voice.speakers.map(\.name), ["А", "Б"])
        XCTAssertEqual(model.voice.sizeBytes, 25)
        XCTAssertEqual(model.modelURL.host, "huggingface.co")
        XCTAssertThrowsError(try PiperCatalogEntry.decode(Data(catalog.replacingOccurrences(of: "ru/", with: "../").utf8)))
    }

    func testCompanionPositionSelectionAndFailureRecovery() throws {
        let data = try ChatFixture()
        defer { data.close() }
        let visible = CGRect(x: -1200, y: 300, width: 1200, height: 900)
        let bounds = DesktopCompanion.frame(in: visible, anchor: CGPoint(x: -12, y: 1189), height: 220, aspect: 1)
        XCTAssertEqual(bounds.midX, -12)
        XCTAssertEqual(bounds.minY, 1189)
        XCTAssertTrue(visible.intersects(bounds))
        let companion = DesktopCompanion(defaults: data.defaults)
        XCTAssertFalse(companion.enabled)
        companion.height = 192
        companion.select(DesktopCompanion.arch)
        let model = try XCTUnwrap(companion.character)
        companion.height = 400
        companion.clickThrough = true
        companion.select(data.root.appending(path: "missing").path)
        XCTAssertNotNil(companion.error)
        XCTAssertTrue(companion.character === model)
        let reopened = DesktopCompanion(defaults: data.defaults)
        reopened.loadPreview()
        XCTAssertEqual(reopened.height, 400)
        XCTAssertEqual(reopened.character?.name, "Arch-chan")
        XCTAssertTrue(reopened.clickThrough)
        reopened.select(DesktopCompanion.cloud)
        XCTAssertEqual(reopened.height, 192)
        XCTAssertNil(reopened.character)
    }
}
