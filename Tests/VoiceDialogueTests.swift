import AppKit
import SwiftUI
import XCTest
@testable import NoikosDesktop

@MainActor
final class TestMicrophone: DialogueInput {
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
final class TestSpeaker: DialogueOutput {
    var replies = [String]()
    var languages = [String]()
    private(set) var choices = [SpeechChoice]()
    var hold = false
    var startingLevel = 0.7
    private(set) var stops = 0
    private(set) var meter: ((Double) -> Void)?
    var onPlay: (() -> Void)?
    var betweenPhrases: (() -> Void)?
    var beforePlay: (() async throws -> Void)?
    var lastCaption: ((String) -> Void)?
    func speak(_ text: String, choice: SpeechChoice, shouldPlay: () -> Bool, onCaption: @escaping (String) -> Void,
               onLevel: @escaping (Double) -> Void) async throws {
        try await beforePlay?()
        guard shouldPlay() else { return }
        replies.append(text)
        languages.append(choice.language)
        choices.append(choice)
        onPlay?()
        lastCaption = onCaption
        if let betweenPhrases {
            for (index, phrase) in SpokenText.phrases(text).enumerated() {
                if index > 0 {
                    betweenPhrases()
                    guard shouldPlay() else { return }
                }
                onCaption(phrase)
            }
        } else { onCaption(text) }
        meter = onLevel
        defer { meter = nil }
        onLevel(startingLevel)
        while hold { try await Task.sleep(for: .milliseconds(10)) }
    }
    func stop() { stops += 1 }
}

@MainActor
private final class VoiceSearchFixture {
    let mic = TestMicrophone()
    let speaker = TestSpeaker()
    let data: ChatFixture
    let workspace: DesktopWorkspace
    let dialogue: VoiceDialogue
    let final = "Синие указатели."
    let question = "Какой цвет у указателей?"
    private let gate: Gate
    var requests: Int { gate.calls }
    func release() { gate.open = true }

    @MainActor private final class Gate {
        var open = false
        var calls = 0
    }

    init(timing: VoiceDialogue.FeedbackTiming = .init(lookup: .milliseconds(50)),
         secondSearch: Bool = false, failAfterSearch: Bool = false) async throws {
        let gate = Gate()
        self.gate = gate
        data = try ChatFixture(webSearch: { _, provider, _ in
            gate.calls += 1
            while !gate.open { try await Task.sleep(for: .milliseconds(10)) }
            return try toolJSON(["provider": provider.rawValue, "results": [
                ["url": "https://example.invalid", "title": "Указатели", "snippet": "Синие"]
            ]])
        })
        try await data.withModel()
        data.hub.webEnabled = true
        var steps: [ScriptedEngine.Step] = [{ _, _ in
            Reply(text: "Не озвучивать.", calls: [.init(name: "web_search", arguments: ["query": "private-keywords"])])
        }]
        if secondSearch {
            steps.append { _, _ in Reply(text: "", calls: [.init(name: "web_search", arguments: ["query": "trail"])]) }
        }
        steps.append { [final] _, _ in
            if failAfterSearch { throw NoikosError("Internal diagnostic for the chat only") }
            return Reply(text: final)
        }
        workspace = data.workspace(ScriptedEngine(steps))
        dialogue = VoiceDialogue(input: mic, output: speaker, defaults: data.defaults, timing: timing)
        speaker.onPlay = { [weak mic] in XCTAssertEqual(mic?.recording, false) }
    }

    func start(_ mode: VoiceDialogue.Activation = .live) async throws {
        dialogue.begin(in: workspace, activation: mode)
        try await data.wait { self.mic.recording }
        if mode != .live { dialogue.finishPhrase() }
        mic.events[0](.final(question))
        try await data.wait { self.requests == 1 }
    }

    func close() { dialogue.end(); data.close() }
}

@MainActor
private final class FakeLiveSession: LiveConversation {
    var microphoneUID = ""
    var started = false
    var post: ((LiveConversationEvent) -> Void)?
    func start(key: String, voice: String, language: String, role: String, onEvent: @escaping (LiveConversationEvent) -> Void) async throws {
        XCTAssertEqual(key, "test-credential")
        XCTAssertEqual(voice, "pearl")
        XCTAssertEqual(role, AssistantRole.analyst.instructions)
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
    let streamedText: String
    let reachesOutputLimit: Bool
    init(finalText: String = "Первая фраза. Вторая фраза.", streamedText: String = "Первая фраза. Вт",
         reachesOutputLimit: Bool = false) {
        self.finalText = finalText
        self.streamedText = streamedText
        self.reachesOutputLimit = reachesOutputLimit
    }
    func releaseReply() { waiting = false }
    func holdReply() { waiting = true }
    func unload() {}
    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions, onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        XCTAssertTrue(tools.isEmpty)
        XCTAssertFalse(thinking)
        if !streamedText.isEmpty { onText(streamedText) }
        while waiting { try await Task.sleep(for: .milliseconds(10)) }
        if reachesOutputLimit { throw LocalEngineError.outputLimitReached }
        onText("орая фраза.")
        return Reply(text: finalText)
    }
}

@MainActor
final class VoiceDialogueTests: XCTestCase {
    func testReminderUsesSelectedOutputWithoutStartingMicrophoneOrVoiceMode() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let mic = TestMicrophone(), speaker = TestSpeaker()
        let call = VoiceDialogue(input: mic, output: speaker, defaults: data.defaults)
        defer { call.end() }
        call.enabled = false
        let choice = SpeechChoice(language: "ru", voiceID: "test-voice", speakerID: 1, speed: 1)
        call.choice = choice
        speaker.hold = true
        call.speakReminder("Как насчёт прогулки?")
        call.speakReminder("Не перебивать")
        try await data.wait { call.speechLevels.value != nil }
        XCTAssertEqual(speaker.replies, ["Как насчёт прогулки?"])
        XCTAssertEqual(speaker.choices, [choice])
        XCTAssertFalse(call.active)
        XCTAssertFalse(call.enabled)
        speaker.hold = false
        try await data.wait { !call.speakingScreenComment }
        XCTAssertNil(call.speechLevels.value)
    }

    func testScreenCommentSpeaksWithSelectedVoiceAndKeepsDialogueIdle() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let mic = TestMicrophone(), speaker = TestSpeaker()
        let call = VoiceDialogue(input: mic, output: speaker, defaults: data.defaults)
        defer { call.end() }
        call.enabled = true
        let choice = SpeechChoice(language: "en", voiceID: "test-voice", speakerID: 2, speed: 1.1)
        call.choice = choice
        speaker.hold = true

        XCTAssertFalse(call.speakScreenComment(" "))
        XCTAssertTrue(call.speakScreenComment("A second window opened."))
        XCTAssertFalse(call.speakScreenComment("Do not interrupt."))
        try await data.wait { call.speechLevels.value != nil }
        XCTAssertEqual(speaker.replies, ["A second window opened."])
        XCTAssertEqual(speaker.choices, [choice])
        XCTAssertEqual(call.caption, .init(text: "A second window opened.", reply: true))
        XCTAssertTrue(call.speakingScreenComment)
        XCTAssertFalse(call.active)

        speaker.hold = false
        try await data.wait { !call.speakingScreenComment }
        XCTAssertNil(call.speechLevels.value)
        XCTAssertEqual(call.stage, .off)
        XCTAssertTrue(mic.events.isEmpty)
    }

    func testPushToTalkCancelsScreenCommentAndRejectsLateCaption() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let workspace = data.workspace(ScriptedEngine([]))
        let mic = TestMicrophone(), speaker = TestSpeaker()
        let call = VoiceDialogue(input: mic, output: speaker, defaults: data.defaults)
        defer { call.end() }
        call.enabled = true
        speaker.hold = true

        XCTAssertTrue(call.speakScreenComment("Открылось второе окно."))
        try await data.wait { speaker.lastCaption != nil }
        let lateCaption = try XCTUnwrap(speaker.lastCaption)
        call.begin(in: workspace, activation: .shortcut)
        XCTAssertFalse(call.speakingScreenComment)
        XCTAssertFalse(call.speakScreenComment("Не прерывать запись."))
        lateCaption("Запоздалый комментарий.")
        XCTAssertTrue(call.caption.text.isEmpty)
        try await data.wait { mic.recording }
        XCTAssertTrue(call.holding && mic.manual)
        XCTAssertTrue(workspace.chat.items.isEmpty && workspace.chat.draft.isEmpty)
        XCTAssertEqual(speaker.replies, ["Открылось второе окно."])
    }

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
        call.setLiveLanguage("en")
        call.liveVoice = "pearl"
        call.previewLive(using: catalog)
        XCTAssertTrue(call.preparingPreview && call.previewing)
        XCTAssertEqual(service.started.first?.0, "pearl")
        XCTAssertEqual(service.started.first?.1, "en")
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

    func testEarlySpeechUsesTheChatPreferenceAfterChangingTheDefault() async throws {
        for capturedFastReplies in [true, false] {
            let fixture = try ChatFixture()
            defer { fixture.close() }
            try await fixture.withModel()
            let engine = DelayedVoiceEngine()
            let workspace = fixture.workspace(engine)
            workspace.chat.toolsEnabled = false
            let microphone = TestMicrophone(), speaker = TestSpeaker()
            let call = VoiceDialogue(input: microphone, output: speaker, defaults: fixture.defaults)
            defer { call.end() }
            call.fastReplies = capturedFastReplies
            await engine.releaseReply()
            workspace.chat.draft = "Начало чата"
            workspace.submit()
            try await fixture.wait { !workspace.chat.busy }
            XCTAssertEqual(workspace.chat.conversationFastVoice, capturedFastReplies)

            call.fastReplies = !capturedFastReplies
            await engine.holdReply()
            call.begin(in: workspace)
            try await fixture.wait { microphone.recording }
            microphone.events[0](.final("Ответь голосом"))
            try await fixture.wait { workspace.chat.items.last?.text.hasPrefix("Первая фраза.") == true }
            XCTAssertTrue(workspace.chat.busy)
            XCTAssertEqual(speaker.replies, capturedFastReplies ? ["Первая фраза."] : [])
            await engine.releaseReply()
            try await fixture.wait { !workspace.chat.busy }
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

    func testOutputLimitSpeaksAvailableTextAndContinuesLiveDialogue() async throws {
        let partial = "Первая фраза. Продолжение"
        let earlySentence = "  Первая фраза."
        let fastPartial = earlySentence + " Продолжение"
        for (fast, text) in [(true, fastPartial), (false, partial), (true, "")] {
            let fixture = try ChatFixture()
            defer { fixture.close() }
            try await fixture.withModel()
            let engine = DelayedVoiceEngine(streamedText: text, reachesOutputLimit: true)
            let workspace = fixture.workspace(engine)
            workspace.chat.toolsEnabled = false
            workspace.chat.settings.thinking = false
            let mic = TestMicrophone(), speaker = TestSpeaker()
            let call = VoiceDialogue(input: mic, output: speaker, defaults: fixture.defaults)
            call.fastReplies = fast
            call.cues.enabled = false
            defer { call.end() }
            call.begin(in: workspace)
            try await fixture.wait { mic.recording }
            mic.events[0](.final("Продолжай"))
            if fast && !text.isEmpty {
                speaker.hold = true
                try await fixture.wait { speaker.replies == [earlySentence] }
            }
            await engine.releaseReply()
            try await fixture.wait { !workspace.chat.busy }
            speaker.hold = false
            try await fixture.wait { mic.recording && mic.events.count == 2 }

            let expected = text.isEmpty ? [VoiceCue.failure.text(call.choice.language)] :
                fast ? [earlySentence, "Продолжение"] : [partial]
            XCTAssertEqual(speaker.replies, expected)
            XCTAssertEqual(workspace.chat.items.last?.text, text)
            XCTAssertEqual(workspace.chat.items.last?.interruption, .outputLimit)
        }
    }

    func testStoppingChatDuringFastSpeechCancelsOutputAndMicrophoneRestart() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        try await fixture.withModel()
        let workspace = fixture.workspace(DelayedVoiceEngine(reachesOutputLimit: true))
        let mic = TestMicrophone(), speaker = TestSpeaker()
        speaker.hold = true
        let call = VoiceDialogue(input: mic, output: speaker, defaults: fixture.defaults)
        call.fastReplies = true
        defer { call.end() }
        call.begin(in: workspace)
        try await fixture.wait { mic.recording }
        mic.events[0](.final("Продолжай"))
        try await fixture.wait { speaker.replies == ["Первая фраза."] }
        workspace.chat.stop()
        try await fixture.wait { !workspace.chat.busy && !call.active }
        speaker.hold = false
        XCTAssertEqual(workspace.chat.items.last?.interruption, .stopped)
        XCTAssertEqual(speaker.replies, ["Первая фраза."])
        XCTAssertEqual(mic.events.count, 1)
        XCTAssertFalse(mic.recording)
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
        workspace.roles.select(AssistantRole.analyst.id)
        let mic = TestMicrophone(), output = TestSpeaker(), live = FakeLiveSession()
        let duck = TestDuckingOutput()
        let call = VoiceDialogue(input: mic, output: output, defaults: data.defaults, live: live,
                                 ducking: VoiceDucking(backend: duck.backend))
        call.usesGPTLive = true
        call.sources.web = false
        call.microphoneUID = "builtin-test"
        call.setLiveLanguage("ru")
        call.liveVoice = "pearl"
        call.begin(in: workspace)
        try await data.wait { call.stage == .listening && live.started }
        XCTAssertEqual(live.microphoneUID, "builtin-test")
        XCTAssertTrue(call.automatic)
        live.post?(.subtitle("Привет", reply: false))
        XCTAssertEqual(call.caption, .init(text: "Привет", reply: false))
        live.post?(.lookup(.screen))
        XCTAssertEqual(call.progressText, VoiceCue.screen.status("ru"))
        live.post?(.lookup(nil))
        XCTAssertNil(call.progressText)
        live.post?(.lookup(.web))
        live.post?(.level(0, playing: false))
        XCTAssertEqual(call.stage, .waiting)
        XCTAssertEqual(call.caption, .init(text: VoiceCue.web.status("ru"), reply: true))
        XCTAssertEqual(call.progressText, VoiceCue.web.status("ru"))
        XCTAssertTrue(duck.changes.isEmpty)
        live.post?(.level(0.7, playing: true))
        live.post?(.level(0, playing: false))
        live.post?(.level(0.7, playing: true))
        XCTAssertEqual(duck.changes, [.duck(10)])
        live.post?(.subtitle("Уточню в интернете.", reply: true))
        live.post?(.lookup(nil))
        XCTAssertNil(call.progressText)
        XCTAssertEqual(call.caption.text, "Уточню в интернете.")
        live.post?(.subtitle("Слышу!", reply: true))
        XCTAssertEqual(call.stage, .speaking)
        XCTAssertEqual(call.speechLevels.value, 0.7)
        XCTAssertEqual(call.caption, .init(text: "Слышу!", reply: true))
        call.end()
        XCTAssertEqual(duck.changes, [.duck(10), .restore(10)])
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
        try await data.wait { duck.changes.count == 4 }
        XCTAssertEqual(duck.changes.last, .restore(10))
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

    func testSavedGigaAMRoutesTheHeldPhraseThroughTheSelectedMicrophone() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let workspace = data.workspace(ScriptedEngine([{ _, _ in Reply(text: "Привет!") }]))
        workspace.chat.toolsEnabled = false
        let tiny = TestMicrophone(), system = TestMicrophone(), gigaAM = TestMicrophone(), speaker = TestSpeaker()
        let preferences = DialoguePreferences(data.defaults)
        preferences.recognizer = .gigaAM
        preferences.microphoneUID = "gigaam-test-mic"
        preferences.choice = SpeechChoice(language: "ru", voiceID: "")
        let call = VoiceDialogue(input: tiny, output: speaker, defaults: data.defaults, systemInput: system,
                                 gigaAMInput: gigaAM, gigaAMAvailable: { true })
        XCTAssertEqual(call.recognizer, .gigaAM)
        XCTAssertTrue(VoiceRecognizer.gigaAM.supports(language: "ru-RU"))
        XCTAssertFalse(VoiceRecognizer.gigaAM.supports(language: "en"))
        call.begin(in: workspace, activation: .shortcut)
        try await data.wait { gigaAM.recording }
        XCTAssertEqual(gigaAM.microphoneUID, "gigaam-test-mic")
        XCTAssertTrue(tiny.events.isEmpty && system.events.isEmpty)
        call.finishPhrase()
        gigaAM.events[0](.final("Ты здесь?"))
        try await data.wait { speaker.replies == ["Привет!"] }
        call.end()
    }

    func testMissingGigaAMTemporarilyUsesTheBuiltInRecognizer() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let workspace = data.workspace(ScriptedEngine([]))
        let preferences = DialoguePreferences(data.defaults)
        preferences.recognizer = .gigaAM
        preferences.choice = SpeechChoice(language: "ru")
        let tiny = TestMicrophone(), gigaAM = TestMicrophone()
        var available = false
        let call = VoiceDialogue(input: tiny, output: TestSpeaker(), defaults: data.defaults,
                                 gigaAMInput: gigaAM, gigaAMAvailable: { available })
        XCTAssertEqual(call.recognizer, .tinyASR)
        XCTAssertEqual(preferences.recognizer, .gigaAM)
        available = true
        call.refreshRecognizerAvailability()
        XCTAssertEqual(call.recognizer, .gigaAM)
        available = false
        call.begin(in: workspace, activation: .shortcut)
        try await data.wait { tiny.recording }
        XCTAssertTrue(gigaAM.events.isEmpty)
        XCTAssertEqual(preferences.recognizer, .gigaAM)
        call.end()
    }

    func testInputLanguageMigrationKeepsSpeechAndGPTLivePreferencesIndependent() throws {
        let data = try ChatFixture()
        defer { data.close() }
        let preferences = DialoguePreferences(data.defaults)
        preferences.choice = SpeechChoice(language: "en")
        data.defaults.set("uk", forKey: "dialogue.liveLanguage")
        let input = TestMicrophone(), output = TestSpeaker()
        let call = VoiceDialogue(input: input, output: output, defaults: data.defaults)
        XCTAssertEqual(call.recognitionLanguage, "en")
        XCTAssertEqual(call.liveLanguage, "en")
        call.setLiveLanguage("auto")
        XCTAssertEqual(call.liveLanguage, "en")
        call.choice = SpeechChoice(language: "ru")
        let reopened = VoiceDialogue(input: input, output: output, defaults: data.defaults)
        XCTAssertEqual(reopened.recognitionLanguage, "en")
        XCTAssertEqual(reopened.choice.language, "ru")
    }

    func testAutoInputUsesTinyASRAndKeepsTheSpeechLanguage() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let workspace = data.workspace(ScriptedEngine([{ _, _ in Reply(text: "Hello!") }]))
        workspace.chat.toolsEnabled = false
        let preferences = DialoguePreferences(data.defaults)
        preferences.recognitionLanguage = "ru"
        preferences.recognizer = .gigaAM
        preferences.choice = SpeechChoice(language: "en")
        let tiny = TestMicrophone(), system = TestMicrophone(), gigaAM = TestMicrophone(), speaker = TestSpeaker()
        let call = VoiceDialogue(input: tiny, output: speaker, defaults: data.defaults, systemInput: system,
                                 gigaAMInput: gigaAM, gigaAMAvailable: { true })
        XCTAssertEqual(call.recognizer, .gigaAM)
        call.setRecognitionLanguage("en")
        XCTAssertEqual(call.recognizer, .tinyASR)
        call.recognizer = .system
        call.setRecognitionLanguage("auto")
        call.setRecognitionLanguage("uk")
        XCTAssertEqual(call.recognizer, .tinyASR)
        XCTAssertEqual(preferences.recognitionLanguage, "auto")
        XCTAssertEqual(preferences.recognizer, .tinyASR)
        call.begin(in: workspace, activation: .shortcut)
        try await data.wait { tiny.recording }
        XCTAssertEqual(tiny.languages, ["auto"])
        XCTAssertTrue(system.events.isEmpty && gigaAM.events.isEmpty)
        call.finishPhrase()
        tiny.events[0](.final("Hello"))
        try await data.wait { speaker.replies == ["Hello!"] }
        XCTAssertEqual(speaker.languages, ["en"])
        call.end()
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
            XCTAssertTrue(turns.first?.text.contains(VoiceDefaults.shared.settings.chatInstruction) == true)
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
        call.setRecognitionLanguage("en")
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
        let workspace = data.workspace(ScriptedEngine([{ _, _ in throw NoikosError("Нет подключения") }]))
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
        XCTAssertEqual(speaker.replies, [call.choice.sample, "Не удалось получить ответ."])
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

extension VoiceDialogueTests {
    func testLookupSpeaksOnceAcrossSearchesAndSerializesFinalReply() async throws {
        for hold in [false, true] {
            let f = try await VoiceSearchFixture(secondSearch: true)
            defer { f.close() }
            let call = f.dialogue
            let intro = "Проверю указатели."
            call.cues.set([intro], for: .web, language: "ru")
            call.fastReplies = hold
            f.speaker.hold = hold
            try await f.start(hold ? .shortcut : .live)
            try await f.data.wait { f.speaker.replies.count == 1 }
            XCTAssertEqual(f.requests, 1)
            XCTAssertTrue(f.workspace.chat.busy)
            let status = VoiceCue.web.status("ru")
            XCTAssertEqual(call.caption, .init(text: hold ? intro : status, reply: true))
            XCTAssertEqual(call.progressText, status)
            XCTAssertEqual(call.stage, hold ? .speaking : .waiting)
            XCTAssertFalse(f.mic.recording)
            f.release()
            try await f.data.wait { !f.workspace.chat.busy && call.progressText == nil }
            if hold {
                XCTAssertEqual(f.speaker.replies, [intro])
                XCTAssertTrue(call.active)
                XCTAssertEqual(call.speechLevels.value, 0.7)
                f.speaker.hold = false
            }
            try await f.data.wait { hold ? !call.active : f.mic.events.count == 2 }
            XCTAssertEqual(f.requests, 2)
            XCTAssertEqual(f.speaker.replies, [intro, f.final])
            XCTAssertEqual(f.workspace.chat.items.map(\.text), [f.question, f.final])
            XCTAssertEqual(f.mic.recording, !hold)
            XCTAssertNil(call.progressText)
        }
    }

    func testFinalAnswerWinsOverUnplayedOrBrokenProgressSpeech() async throws {
        for broken in [true, false] {
            let f = try await VoiceSearchFixture()
            defer { f.close() }
            var preparing = false, proceed = false
            f.speaker.beforePlay = {
                if preparing { return }
                preparing = true
                if broken { throw NoikosError("No audio") }
                while !proceed { try await Task.sleep(for: .milliseconds(5)) }
            }
            try await f.start(.pointer)
            try await f.data.wait { preparing }
            XCTAssertTrue(f.workspace.chat.busy)
            f.release()
            try await f.data.wait { !f.workspace.chat.busy && f.dialogue.progressText == nil }
            proceed = true
            try await f.data.wait { !f.dialogue.active }
            XCTAssertEqual(f.speaker.replies, [f.final])
            XCTAssertEqual(f.dialogue.caption.text, f.final)
            XCTAssertNil(f.workspace.message)
        }
    }

    func testProgressTimeoutRecoversAndOldCallbacksCannotOverwriteAnswer() async throws {
        let f = try await VoiceSearchFixture(timing: .init(lookup: .milliseconds(10), speechLimit: .milliseconds(300)))
        defer { f.close() }
        f.speaker.hold = true
        try await f.start(.shortcut)
        try await f.data.wait { f.speaker.meter != nil }
        let stale = try XCTUnwrap(f.speaker.lastCaption)
        let meter = try XCTUnwrap(f.speaker.meter)
        f.release()
        try await f.data.wait { f.speaker.replies.count == 2 }
        stale("Старое сообщение")
        meter(0.1)
        XCTAssertEqual(f.dialogue.level, 0.7)
        XCTAssertEqual(f.dialogue.caption.text, f.final)
        f.speaker.hold = false
        try await f.data.wait { !f.dialogue.active }
        XCTAssertEqual(f.speaker.replies.last, f.final)
    }

    func testLongLookupHasOnlyOneFollowUpAndCanBeInterrupted() async throws {
        let f = try await VoiceSearchFixture(timing: .init(lookup: .milliseconds(20), followUp: .milliseconds(60)))
        defer { f.close() }
        f.dialogue.choice = SpeechChoice(language: "uk")
        f.dialogue.cues.setEnabled(true, for: .stillWorking, language: "uk")
        f.dialogue.cues.set(["Триває перевірка."], for: .stillWorking, language: "uk")
        try await f.start()
        try await f.data.wait { f.speaker.replies.count == 2 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(f.dialogue.cues.phrases(for: .web, language: "uk").contains(f.speaker.replies[0]))
        XCTAssertEqual(f.speaker.replies[1], "Триває перевірка.")
        f.dialogue.interrupt()
        try await f.data.wait { f.mic.events.count == 2 }
        XCTAssertFalse(f.workspace.chat.busy)
        XCTAssertNil(f.dialogue.progressText)
        XCTAssertTrue(f.dialogue.caption.text.isEmpty)
        XCTAssertEqual(f.workspace.chat.items.last?.interruption, .stopped)
        XCTAssertEqual(f.speaker.replies.count, 2)
    }

    func testAbortingDuringSearchSpeechDoesNotResumeOrSayLateResult() async throws {
        let f = try await VoiceSearchFixture()
        defer { f.close() }
        f.speaker.hold = true
        try await f.start(.shortcut)
        try await f.data.wait { f.speaker.meter != nil }
        let stale = try XCTUnwrap(f.speaker.lastCaption)
        f.dialogue.end()
        stale("Не показывать")
        f.release()
        f.speaker.hold = false
        try await f.data.wait { !f.workspace.chat.busy }
        XCTAssertEqual(f.speaker.replies.count, 1)
        XCTAssertTrue(f.dialogue.cues.phrases(for: .web, language: "ru").contains(try XCTUnwrap(f.speaker.replies.first)))
        XCTAssertNil(f.dialogue.progressText)
        XCTAssertTrue(f.dialogue.caption.text.isEmpty)
        XCTAssertFalse(f.mic.recording || f.dialogue.active)
    }

    func testFailureAfterSearchIsSpokenOnceWithoutReadingDiagnostics() async throws {
        let f = try await VoiceSearchFixture(failAfterSearch: true)
        defer { f.close() }
        f.dialogue.choice = SpeechChoice(language: "en")
        f.speaker.hold = true
        try await f.start(.shortcut)
        try await f.data.wait { f.speaker.meter != nil }
        f.release()
        try await f.data.wait { !f.workspace.chat.busy }
        f.speaker.hold = false
        try await f.data.wait { !f.dialogue.active }
        XCTAssertEqual(f.speaker.replies.count, 2)
        XCTAssertTrue(f.dialogue.cues.phrases(for: .web, language: "en").contains(try XCTUnwrap(f.speaker.replies.first)))
        XCTAssertEqual(f.speaker.replies.last, VoiceCue.failure.text("en"))
        XCTAssertEqual(f.workspace.chat.items.last?.problem, "Internal diagnostic for the chat only")
        XCTAssertFalse(f.mic.recording)
    }

    func testOrdinaryWaitIsSilentUnlessExplicitlyEnabled() async throws {
        for (activation, optedIn) in [(VoiceDialogue.Activation.shortcut, false), (.live, false), (.live, true)] {
            let data = try ChatFixture()
            defer { data.close() }
            try await data.withModel()
            let engine = DelayedVoiceEngine()
            let ws = data.workspace(engine)
            ws.chat.toolsEnabled = false
            ws.chat.settings.thinking = false
            let mic = TestMicrophone(), speaker = TestSpeaker()
            let call = VoiceDialogue(input: mic, output: speaker, defaults: data.defaults, timing: .init(thinking: .milliseconds(40)))
            defer { call.end() }
            if optedIn {
                call.cues.set(["Готовлю ответ."], for: .thinking, language: "ru")
                call.cues.setEnabled(true, for: .thinking, language: "ru")
            }
            call.begin(in: ws, activation: activation)
            try await data.wait { mic.recording }
            if activation == .shortcut { call.finishPhrase() }
            mic.events[0](.final("Ответь"))
            try await data.wait { ws.chat.busy }
            if optedIn { try await data.wait { !speaker.replies.isEmpty } }
            else { try await Task.sleep(for: .milliseconds(130)) }
            XCTAssertEqual(speaker.replies, optedIn ? ["Готовлю ответ."] : [])
            await engine.releaseReply()
            try await data.wait { activation == .shortcut ? !call.active : mic.events.count == 2 }
            XCTAssertEqual(speaker.replies, (optedIn ? ["Готовлю ответ."] : []) + ["Первая фраза. Вторая фраза."])
        }
    }

    func testMutedLookupKeepsTheStatusAndOnlySpeaksTheAnswer() async throws {
        let f = try await VoiceSearchFixture(timing: .init(lookup: .milliseconds(15), followUp: .milliseconds(40)))
        defer { f.close() }
        f.dialogue.cues.enabled = false
        try await f.start(.shortcut)
        try await Task.sleep(for: .milliseconds(130))
        XCTAssertTrue(f.speaker.replies.isEmpty)
        XCTAssertEqual(f.dialogue.progressText, VoiceCue.web.status("ru"))
        f.release()
        try await f.data.wait { !f.dialogue.active }
        XCTAssertEqual(f.speaker.replies, [f.final])
    }

}

extension VoiceDialogueTests {
    func testCompactVoiceControlsKeepTheirHeightThroughDictationAndSearch() async throws {
        _ = NSApplication.shared
        let f = try await VoiceSearchFixture(timing: .init(lookup: .milliseconds(300)))
        defer { f.close() }
        let app = ApplicationController(workspace: f.workspace, dialogue: f.dialogue)
        let width = QuickPanelLayout.width - 2 * QuickPanelLayout.side
        func height() -> CGFloat {
            let composer = Composer(workspace: f.workspace, chat: f.workspace.chat, models: f.workspace.models,
                                    voice: app.voice, dialogue: f.dialogue, quick: true)
                .environmentObject(app).frame(width: width)
            return NSHostingView(rootView: composer).fittingSize.height
        }

        f.speaker.hold = true
        f.dialogue.begin(in: f.workspace)
        try await f.data.wait { f.mic.recording }
        let singleLine = height()
        XCTAssertGreaterThanOrEqual(singleLine, 35)
        f.mic.events[0](.level(0.9))
        f.mic.events[0](.partial("Проверяю информацию в интернете."))
        XCTAssertEqual(height(), singleLine)
        f.mic.events[0](.partial(String(repeating: "Ещё несколько слов для проверки. ", count: 8)))
        XCTAssertEqual(height(), singleLine)
        f.mic.events[0](.final(f.question))
        try await f.data.wait { f.requests == 1 }
        XCTAssertEqual(height(), singleLine)
        try await f.data.wait { f.speaker.meter != nil }
        XCTAssertEqual(height(), singleLine)
        f.release()
        f.speaker.hold = false
        try await f.data.wait { f.mic.events.count == 2 }
    }
}

@MainActor
final class ComposerDictationTests: XCTestCase {
    func testCommitIncludesBufferedSpeechAndCancellationRejectsLateTranscript() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let workspace = data.workspace(ScriptedEngine([]))
        let microphone = TestMicrophone()
        var requested = [VoiceRecognizer]()
        let dictation = VoiceInput { engine in
            requested.append(engine)
            return microphone
        }
        workspace.chat.draft = "Черновик"
        dictation.toggle(in: workspace, recognizer: .tinyASR, language: "auto", microphoneUID: "external")
        try await data.wait { microphone.recording }
        XCTAssertEqual(microphone.microphoneUID, "external")
        XCTAssertTrue(microphone.manual)
        dictation.finish()
        XCTAssertTrue(microphone.finalized)
        microphone.events[0](.final("продолжение"))
        XCTAssertEqual(workspace.chat.draft, "Черновик продолжение")
        XCTAssertFalse(dictation.listening)
        dictation.toggle(in: workspace, recognizer: .gigaAM, language: "ru", microphoneUID: "")
        try await data.wait { microphone.recording }
        dictation.stop()
        microphone.events[1](.final("лишнее"))
        XCTAssertEqual(workspace.chat.draft, "Черновик продолжение")
        XCTAssertEqual(requested, [.tinyASR, .gigaAM])
        XCTAssertEqual(microphone.languages, ["auto", "ru"])
    }
}

extension VoiceDialogueTests {
    @MainActor func testReminderWaitsForUtteranceAndReplyThenReturnsToListening() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let workspace = data.workspace(ScriptedEngine([
            { messages, _ in
                XCTAssertTrue(messages.last?.text.contains("говорю") == true)
                return Reply(text: "Слушаю.")
            }
        ]))
        let mic = TestMicrophone(), speaker = TestSpeaker()
        let call = VoiceDialogue(input: mic, output: speaker, defaults: data.defaults)
        defer { call.end() }
        speaker.onPlay = { [weak mic] in XCTAssertEqual(mic?.recording, false) }
        call.begin(in: workspace)
        try await data.wait { mic.recording }
        mic.events[0](.partial("Ещё говорю"))
        call.speakReminder("Пора размяться.")
        mic.events[0](.level(0))
        XCTAssertTrue(mic.recording)
        XCTAssertTrue(speaker.replies.isEmpty)
        mic.events[0](.final("Ещё говорю."))
        try await data.wait { mic.events.count == 2 && mic.recording }
        XCTAssertEqual(speaker.replies, ["Слушаю.", "Пора размяться."])
        XCTAssertEqual(workspace.chat.items.count, 2)

        call.speakReminder("Можно пройтись.")
        mic.events[1](.level(0))
        try await Task.sleep(for: .milliseconds(700))
        mic.events[1](.level(0))
        XCTAssertTrue(mic.finalized)
        mic.events[1](.final(""))
        try await data.wait { mic.events.count == 3 && mic.recording }
        XCTAssertEqual(speaker.replies, ["Слушаю.", "Пора размяться.", "Можно пройтись."])
        XCTAssertEqual(workspace.chat.items.count, 2)
        XCTAssertTrue(call.active)
    }
}
