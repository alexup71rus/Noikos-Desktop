import XCTest
@testable import SuperGemDesktop

/// Deliberately separates a count, a native prefill and a generated answer.
/// A regression that sends a phantom turn or silently primes a cloud chat is observable.
private actor HistoryEngine: LocalHistoryPreparing {
    @MainActor final class Trace {
        var fills = [[Turn]]()
        var menus = [[String]]()
        var modes = [LocalOptions.ChatMode]()
        var replies = [[Turn]]()
        var summaries = 0
        var foregroundAutoCompact = [Bool]()
        var checks = 0
        var cancelled = 0
        var atLimit = false
        var pauseFill = false
        var pauseSummary = false
        var loads = 0
    }

    private let trace: Trace
    init(_ trace: Trace) { self.trace = trace }

    private nonisolated let events = AsyncStream<WeightState>.makeStream()
    nonisolated var weightStates: AsyncStream<WeightState> { events.stream }
    func preload(_ target: WeightTarget) async {
        await MainActor.run { trace.loads += 1 }
        events.continuation.yield(.ready(target))
    }
    func setIdleTimeout(_ timeout: Duration?) {}
    func setModeCacheEnabled(_ enabled: Bool) {}
    func unloadIfMissing(from files: Set<URL>) {}
    func unload() { events.continuation.yield(.empty) }
    func resetConversation() {}

    private func holdUntilCancelled() async throws {
        do { try await Task.sleep(for: .seconds(30)) }
        catch {
            await MainActor.run { trace.cancelled += 1 }
            throw error
        }
    }

    func prepareHistory(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                        options: LocalOptions, prefill: Bool) async throws -> ContextUsage {
        XCTAssertTrue(options.residentOnly)
        XCTAssertFalse(messages.contains { !$0.images.isEmpty })
        let (pause, high) = await MainActor.run {
            if prefill {
                trace.fills.append(messages)
                trace.modes.append(options.chatMode ?? .text)
                trace.menus.append(tools.map(\.name))
            } else { trace.checks += 1 }
            return (trace.pauseFill, trace.atLimit)
        }
        if prefill {
            options.onPrefill(20, 100)
            if pause { try await holdUntilCancelled() }
            options.onPrefill(100, 100)
        }
        let limit = options.contextLimit
        let full = high && messages.first?.text.contains("РАССКАЗ") != true
        return ContextUsage(tokens: full ? limit * 4 / 5 : 800, limit: limit)
    }

    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions, onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        if options.contextUse == .oneShot {
            XCTAssertTrue(tools.isEmpty)
            XCTAssertTrue(options.residentOnly)
            let pause = await MainActor.run { trace.summaries += 1; return trace.pauseSummary }
            if pause {
                do {
                    while await trace.pauseSummary { try await Task.sleep(for: .milliseconds(10)) }
                } catch {
                    await MainActor.run { trace.cancelled += 1 }
                    throw error
                }
            }
            return Reply(text: "РАССКАЗ о поездке")
        }
        XCTAssertFalse(options.residentOnly)
        let high = await MainActor.run {
            trace.foregroundAutoCompact.append(options.autoCompact)
            trace.replies.append(messages)
            return trace.atLimit
        }
        options.onUsage(high ? options.contextLimit * 4 / 5 : 640)
        return Reply(text: "Новый ответ")
    }
}

@MainActor
final class HistoryMaintenanceTests: XCTestCase {
    private func seed(_ data: ChatFixture, pairs: Int = 6, scope: String = "local",
                      voice: Bool = false) async throws -> (UUID, ChatStore) {
        let id = UUID()
        let store = ChatStore(directory: data.root.appending(path: "conversations").appending(path: id.uuidString))
        var items = [ChatItem]()
        for index in 1...pairs {
            let question = "Маршрут \(index)"
            var answer = ChatItem(user: false, text: "Ответ \(index)")
            answer.toolNamesByStep = [[voice ? ScreenCommentControl.look.name : SkillDraft.creationTool.name]]
            items += [ChatItem(user: true, text: question, context: question), answer]
        }
        let snapshot = ChatSnapshot(items: items, contextStart: 0, currentScope: scope, memory: ContextMemory(),
                                    usage: 700, generating: false)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            store.save(snapshot, changedFrom: 0) { continuation.resume(with: $0) }
        }
        data.defaults.set(id.uuidString, forKey: "conversation.selected")
        return (id, store)
    }

    func testOpeningAndSwitchingOnlyPrimeTheSelectedChatIncludingItsLastPair() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let (text, _) = try await seed(data, pairs: 3)
        let (voice, store) = try await seed(data, voice: true)
        let trace = HistoryEngine.Trace()
        let w = data.workspace(HistoryEngine(trace))
        defer { w.modelMemory.stop() }
        try await data.wait { trace.fills.count == 1 }
        XCTAssertEqual(w.tab.id, voice)
        XCTAssertEqual(trace.fills[0].last?.text, "Ответ 6")
        XCTAssertEqual(trace.fills[0].filter { $0.role == "user" }.count, 6)
        XCTAssertEqual(trace.modes, [.voice])
        XCTAssertFalse(w.blocked)
        XCTAssertEqual(try store.load()?.items.count, 12)
        await w.select(text)
        try await data.wait { trace.fills.count == 2 }
        XCTAssertEqual(trace.modes, [.voice, .text])
        XCTAssertEqual(trace.fills[1].last?.text, "Ответ 3")
        XCTAssertEqual(trace.loads, 1)
        XCTAssertTrue(trace.replies.isEmpty)
        XCTAssertEqual(trace.summaries, 0)
        w.modelMemory.preloadHistoryEnabled = false
        await w.select(voice)
        await Task.yield()
        XCTAssertEqual(trace.fills.count, 2)
        w.modelMemory.preloadHistoryEnabled = true
        try await data.wait { trace.fills.count == 3 }
        w.modelMemory.unload()
        try await data.wait { w.modelMemory.state == .empty }
        await w.select(text)
        await Task.yield()
        XCTAssertEqual(trace.loads, 1)
        XCTAssertEqual(trace.fills.count, 3)
    }

    func testRoleAndMenuChangesReplaceOldPrefillButSamplingDoesNot() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        _ = try await seed(data)
        let trace = HistoryEngine.Trace()
        trace.pauseFill = true
        let workspace = data.workspace(HistoryEngine(trace))
        defer { workspace.modelMemory.stop() }
        try await data.wait { trace.fills.count == 1 }
        workspace.chat.settings.temperature = 0.3
        var renamed = workspace.chat.roles.current
        renamed.name = "Другое название"
        try workspace.chat.roles.save(renamed)
        await Task.yield()
        XCTAssertEqual(trace.fills.count, 1)
        XCTAssertEqual(trace.cancelled, 0)
        workspace.chat.roles.select(AssistantRole.assistant.id)
        try await data.wait { trace.fills.count == 2 && trace.cancelled == 1 }
        XCTAssertTrue(trace.fills[1].first?.text.contains(AssistantRole.assistant.instructions) == true)
        trace.pauseFill = false
        workspace.chat.toolsEnabled = false
        try await data.wait { trace.fills.count == 3 && trace.cancelled == 2 }
        XCTAssertEqual(trace.menus[2], [])
        XCTAssertEqual(trace.loads, 1)
        XCTAssertTrue(trace.replies.isEmpty)
    }

    func testPreferenceChangesDuringVoiceCaptureWaitUntilRecordingEnds() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        _ = try await seed(data)
        let trace = HistoryEngine.Trace()
        trace.pauseFill = true
        let workspace = data.workspace(HistoryEngine(trace))
        defer { workspace.modelMemory.stop() }
        try await data.wait { trace.fills.count == 1 }
        let history = workspace.historyMaintenance
        history.voiceBegan()
        try await data.wait { trace.cancelled == 1 }
        trace.pauseFill = false
        workspace.chat.roles.select(AssistantRole.assistant.id)
        workspace.chat.toolsEnabled = false
        await history.waitBeforeAutomaticCapture()
        XCTAssertEqual(trace.fills.count, 1)
        history.voiceEnded()
        await history.waitBeforeAutomaticCapture()
        XCTAssertEqual(trace.fills.count, 2)
        XCTAssertTrue(trace.fills.last?.first?.text.contains(AssistantRole.assistant.instructions) == true)
        XCTAssertEqual(trace.menus.last, [])
        XCTAssertTrue(trace.replies.isEmpty)
    }

    func testThresholdIsInclusiveAndCompletedRecapIsSavedBeforeAnotherQuestion() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let (_, store) = try await seed(data)
        let trace = HistoryEngine.Trace()
        let w = data.workspace(HistoryEngine(trace))
        defer { w.modelMemory.stop() }
        try await data.wait { trace.fills.count == 1 }
        trace.atLimit = true
        trace.pauseFill = true
        w.chat.draft = "Последний вопрос"
        w.submit()
        try await data.wait { trace.fills.count == 2 && w.modelMemory.historyPreparationProgress != nil }
        XCTAssertFalse(w.blocked)
        XCTAssertFalse(w.chat.compactingHistory)
        XCTAssertEqual(trace.summaries, 1)
        XCTAssertEqual(trace.replies.count, 1)
        XCTAssertEqual(w.chat.memory.compressions, 1)
        XCTAssertGreaterThan(w.chat.memory.start, 0)
        XCTAssertLessThanOrEqual(w.chat.memory.start, 10)
        XCTAssertEqual(w.chat.usage, 800)
        XCTAssertEqual(w.chat.items.count, 14)
        XCTAssertEqual(trace.fills.last?.last?.text, "Новый ответ")
        XCTAssertTrue(trace.fills.last?.contains { $0.text == "Ответ 6" } == true)
        try await w.chat.pauseHistory(discarding: false)
        w.chat.resumeHistory()
        let reloaded = try XCTUnwrap(try store.load())
        XCTAssertFalse(reloaded.generating)
        XCTAssertEqual(reloaded.memory, w.chat.memory)
        XCTAssertEqual(reloaded.items.count, 14)
        trace.atLimit = false
        w.chat.draft = "Продолжай"
        w.submit()
        try await data.wait { !w.blocked && trace.cancelled == 1 }
        XCTAssertTrue(trace.replies.last?.first?.text.contains("РАССКАЗ") == true)
        XCTAssertTrue(trace.replies.last?.contains { $0.text == "Последний вопрос" } == true)
        XCTAssertNil(w.modelMemory.historyPreparationProgress)
        XCTAssertEqual(trace.summaries, 1)
    }

    func testAutoCompactionIsIndependentOfHistoryPreloadAndAbortedRecapIsNeverSaved() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let (id, store) = try await seed(data)
        let trace = HistoryEngine.Trace()
        trace.atLimit = true
        trace.pauseSummary = true
        data.defaults.set(false, forKey: "local.preloadHistory")
        let w = data.workspace(HistoryEngine(trace))
        defer { w.modelMemory.stop() }
        try await data.wait { w.modelMemory.isLoaded }
        w.chat.draft = "Первая попытка"
        w.submit()
        try await data.wait { w.chat.compactingHistory && trace.summaries == 1 }
        XCTAssertFalse(w.blocked)
        await w.newChat()
        try await data.wait { trace.cancelled == 1 }
        XCTAssertEqual(try store.load()?.memory.compressions, 0)
        XCTAssertTrue(w.chat.items.isEmpty)
        await w.select(id)
        trace.pauseSummary = false
        w.chat.draft = "Теперь заверши"
        w.submit()
        try await data.wait { w.chat.memory.compressions == 1 }
        XCTAssertEqual(trace.summaries, 2)
        XCTAssertTrue(trace.fills.isEmpty)
        XCTAssertEqual(trace.replies.count, 2)
        w.chat.settings.autoCompact = false
        w.chat.draft = "Без сжатия"
        w.submit()
        try await data.wait { !w.blocked && trace.replies.count == 3 }
        await Task.yield()
        XCTAssertEqual(trace.summaries, 2)
    }

    func testCommentAdvancesVoicePrefixWithCompactionOffAndCanItselfTriggerCompaction() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let projector = data.root.appending(path: "Synthetic mmproj.gguf")
        try modelFixture(strings: ["general.architecture": "clip", "general.name": "Fixture",
                                   "clip.vision.projector_type": "qwen3vl_merger"],
                         integers: ["clip.has_vision_encoder": 1]).write(to: projector)
        try await data.models.setProjector(projector, for: XCTUnwrap(data.models.current))
        _ = try await seed(data, voice: true)
        let trace = HistoryEngine.Trace()
        let w = data.workspace(HistoryEngine(trace))
        defer { w.modelMemory.stop() }
        w.chat.settings.autoCompact = false
        let voice = VoiceDialogue(input: TestMicrophone(), output: TestSpeaker(), defaults: data.defaults,
                                  screenEnvironment: .init(authorized: { true }, prepare: { _ in
            XCTFail("Preparing the menu cannot pin or take a screenshot")
            return { _ in throw ScreenSnapshot.Skip.interrupted }
        }))
        voice.screenComments.connect(to: w, dialogue: voice)
        voice.screenComments.update { $0.enabled = true }
        defer { voice.screenComments.stop() }
        try await data.wait { trace.fills.count == 1 }
        XCTAssertTrue(trace.menus[0].contains(ScreenCommentControl.look.name))
        XCTAssertTrue(w.appendScreenComment("Смотри на выход 9."))
        try await data.wait { trace.fills.count == 2 }
        XCTAssertEqual(trace.fills[1].last?.text, "Смотри на выход 9.")
        XCTAssertEqual(trace.modes, [.voice, .voice])
        XCTAssertEqual(trace.summaries, 0)
        w.chat.settings.autoCompact = true
        try await data.wait { trace.fills.count == 3 }
        trace.atLimit = true
        XCTAssertTrue(w.appendScreenComment("Теперь выход 23."))
        try await data.wait { w.chat.memory.compressions == 1 && trace.fills.count == 4 }
        XCTAssertEqual(trace.fills[3].last?.text, "Теперь выход 23.")
        XCTAssertEqual(trace.summaries, 1)
        XCTAssertTrue(trace.replies.isEmpty)
    }

    func testInputDuringRecapTakesPriorityAndCompactionRestartsAfterTheReply() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        _ = try await seed(data)
        let trace = HistoryEngine.Trace()
        let w = data.workspace(HistoryEngine(trace))
        defer { w.modelMemory.stop() }
        try await data.wait { trace.fills.count == 1 }
        trace.atLimit = true
        trace.pauseSummary = true
        w.chat.draft = "Первый вопрос"
        w.submit()
        try await data.wait { w.chat.compactingHistory && trace.summaries == 1 }
        w.historyMaintenance.voiceBegan()
        w.chat.send(spokenText: "Срочное уточнение")
        try await data.wait { trace.cancelled == 1 && trace.summaries == 2 }
        XCTAssertEqual(trace.foregroundAutoCompact, [true, false])
        XCTAssertEqual(trace.replies.last?.last?.text, "Срочное уточнение")
        XCTAssertEqual(w.chat.memory.compressions, 0)
        // The prefetch preference must not stop an independent compaction.
        w.modelMemory.preloadHistoryEnabled = false
        trace.pauseSummary = false
        try await data.wait { w.chat.memory.compressions == 1 }
        XCTAssertEqual(trace.fills.count, 1)
        XCTAssertEqual(trace.cancelled, 1)
    }

    func testSingleOversizedPairAndRestoredSummaryDoNotLoop() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let (id, _) = try await seed(data, pairs: 1)
        let trace = HistoryEngine.Trace()
        trace.atLimit = true
        let w = data.workspace(HistoryEngine(trace))
        defer { w.modelMemory.stop() }
        try await data.wait { trace.fills.count == 1 }
        XCTAssertEqual(w.chat.memory.start, 2)
        XCTAssertEqual(w.chat.items.count, 2)
        await w.newChat()
        await w.select(id)
        try await data.wait { trace.fills.count == 2 }
        XCTAssertEqual(w.chat.usage, 800)
        XCTAssertEqual(trace.summaries, 1)
        XCTAssertTrue(trace.fills[1].first?.text.contains("РАССКАЗ") == true)
    }

    func testProviderBoundaryAndEmptyChatAreNeverPrefilled() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let _ = try await seed(data, scope: "remote.other")
        let trace = HistoryEngine.Trace()
        let w = data.workspace(HistoryEngine(trace))
        defer { w.modelMemory.stop() }
        try await data.wait { w.modelMemory.isLoaded }
        await w.newChat()
        await Task.yield()
        XCTAssertTrue(trace.fills.isEmpty)
        XCTAssertEqual(trace.checks, 0)
        XCTAssertTrue(trace.replies.isEmpty)
    }

    func testHistoryRenderingIsARealPrefixForEveryLocalTemplate() throws {
        let turns = [Turn(role: "user", text: "Назови число", sentAt: Date(timeIntervalSince1970: 1_700_000_000)),
                     Turn(role: "assistant", text: "Пять", reasoning: "Черновик")]
        for family in ModelFamily.allCases where family != .auto && family != .template {
            let template = LocalPrompt(family: family, thinking: false, lfmThinking: false)
            let prefix = try template.historyPrefix(system: [], conversation: turns, tools: [])
            let next = try template.render(system: [], conversation: turns + [Turn(role: "user", text: "Следующий вопрос")], tools: [])
            XCTAssertTrue(next.hasPrefix(prefix), family.rawValue)
            XCTAssertTrue(prefix.contains("Пять"), family.rawValue)
            XCTAssertFalse(prefix.contains("Черновик"), family.rawValue)
            XCTAssertFalse(prefix.contains("Следующий вопрос"), family.rawValue)
        }
    }
}
