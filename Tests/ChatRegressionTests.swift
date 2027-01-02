import XCTest
@testable import NoikosDesktop

private actor LateChatEngine: ChatInference {
    private var completion: CheckedContinuation<Void, Never>?
    private var requests = 0

    func unload() {}

    func finishStoppedRequest() {
        completion?.resume()
        completion = nil
    }

    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions, onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        requests += 1
        if requests == 1 {
            onText("Partial reply")
            await withCheckedContinuation { completion = $0 }
            onText("Late fragment")
            return Reply(text: "Late final reply")
        }
        XCTAssertFalse(messages.contains { $0.text.contains("First chat") })
        return Reply(text: "Second reply")
    }
}

actor OutputLimitEngine: ChatInference {
    func unload() {}

    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions, onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        if options.contextUse == .decision { return Reply(text: "LOOK") }
        onText("Начало ")
        onText("ответа")
        throw LocalEngineError.outputLimitReached
    }
}

private actor ReasoningLimitEngine: ChatInference {
    private(set) var modes: [Bool] = []
    func unload() {}

    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions, onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        modes.append(thinking)
        if modes.count == 1 {
            options.onReasoning("…")
            throw LocalEngineError.outputLimitReached
        }
        let text = modes.count == 2 ? "Готово" : "Дальше"
        onText(text)
        return Reply(text: text)
    }
}

final class ChatRegressionTests: XCTestCase {
    @MainActor func testEmptyLocalThoughtAllowsAnExplicitSingleTurnRetry() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        let weights = fixture.root.appending(path: "Thinking.gguf")
        try modelFixture(strings: ["general.architecture": "qwen35moe", "general.name": "Fixture",
                                   "tokenizer.chat_template": "enable_thinking <think>"],
                         integers: ["qwen35moe.context_length": 8192]).write(to: weights)
        try await fixture.models.importModel(weights)
        try await fixture.wait { !fixture.models.checkingModel }
        let engine = ReasoningLimitEngine()
        let chat = fixture.session(engine)
        chat.settings.thinking = true
        chat.draft = "Найди встречу"
        chat.send()
        try await fixture.wait { !chat.busy }
        let questionID = chat.items.first?.id
        XCTAssertTrue(chat.canRetryWithoutThinking)
        chat.draft = "Не потеряй"
        chat.retryWithoutThinking()
        XCTAssertFalse(chat.busy)
        XCTAssertEqual(chat.draft, "Не потеряй")
        chat.draft = ""
        chat.retryWithoutThinking()
        try await fixture.wait { !chat.busy }
        XCTAssertEqual(chat.items.first?.id, questionID)
        XCTAssertFalse(chat.canRetryWithoutThinking)
        chat.draft = "Следующий вопрос"
        chat.send()
        try await fixture.wait { !chat.busy }
        let modes = await engine.modes
        XCTAssertEqual(modes, [true, false, true])
        XCTAssertEqual(chat.items.filter(\.user).map(\.text), ["Найди встречу", "Следующий вопрос"])
        XCTAssertEqual(chat.items.filter { !$0.user }.map(\.text), ["Готово", "Дальше"])
        await chat.saveForBackground()
        let restored = fixture.session(engine)
        XCTAssertEqual(restored.items.count, 4)
        XCTAssertEqual(restored.items.first(where: { !$0.user })?.text, "Готово")
    }

    @MainActor func testCutOffReplyIsSavedAndAvailableForFollowUpWithoutAnotherGeneration() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        try await fixture.withModel()
        let engine = OutputLimitEngine()
        let session = fixture.session(engine)
        session.draft = "Расскажи историю"
        session.send()
        try await fixture.wait { !session.busy }
        XCTAssertFalse(session.writingReply.value)
        XCTAssertEqual(session.items.last?.text, "Начало ответа")
        XCTAssertEqual(session.items.last?.problem, LocalEngineError.outputLimitReached.localizedDescription)
        await session.saveForBackground()

        let reopened = fixture.session(engine)
        XCTAssertEqual(reopened.items.last?.interruption, .outputLimit)
        let turns = reopened.memory.historicalTurns(reopened.items, vision: false, includingLatest: true)
        XCTAssertEqual(turns.map { $0.1.role }, ["user", "assistant"])
        XCTAssertTrue(turns.last?.1.text.contains("Начало ответа") == true)
        XCTAssertTrue(turns.flatMap { $0.1.calls }.isEmpty)
    }

    func testTruncatedRecapFallsBackToTheBoundedTranscript() async throws {
        let memory = ContextMemory()
        let history = [(0, Turn(role: "user", text: "Remember the blue notebook")),
                       (1, Turn(role: "assistant", text: "OK"))]
        let fallback = try await memory.compressed(history: history, limit: 8192)
        let result = try await memory.compressed(history: history, limit: 8192) { _ in
            throw LocalEngineError.outputLimitReached
        }
        XCTAssertFalse(result.summary.isEmpty)
        XCTAssertEqual(result, fallback)
    }

    @MainActor func testSwitchPreservesToolSelectionBeforeTypingAndDropsAnUnavailableSource() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        try await fixture.withModel()
        let app = fixture.workspace(ScriptedEngine([{ _, _ in Reply(text: "First reply") }]))
        let first = app.tab.id
        app.chat.draft = "First chat"
        app.submit()
        try await fixture.wait { !app.chat.busy }

        app.chat.selectedGroup = .facts
        await app.newChat()
        await app.select(first)
        XCTAssertTrue(app.chat.draft.isEmpty)
        XCTAssertEqual(app.chat.selectedGroup, .facts)

        app.chat.draft = "Unsent follow-up"
        await app.newChat()
        fixture.hub.factsEnabled = false
        await app.select(first)
        XCTAssertEqual(app.chat.draft, "Unsent follow-up")
        XCTAssertNil(app.chat.selectedGroup)
    }

    @MainActor func testStoppingDiscardsLateOutputAndPreservesThePartialReplyAcrossChatSwitches() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        try await fixture.withModel()
        let engine = LateChatEngine()
        let app = fixture.workspace(engine)
        let first = app.tab.id
        app.chat.toolsEnabled = false
        app.chat.draft = "First chat"
        app.submit()
        try await fixture.wait { app.chat.items.last?.text == "Partial reply" }
        XCTAssertTrue(app.chat.writingReply.value)

        app.chat.stop()
        await engine.finishStoppedRequest()
        try await fixture.wait { !app.chat.busy }
        XCTAssertFalse(app.chat.writingReply.value)
        XCTAssertEqual(app.chat.items.last?.interruption, .stopped)
        XCTAssertEqual(app.chat.items.last?.text, "Partial reply")

        await app.newChat()
        XCTAssertNotEqual(app.tab.id, first)
        app.chat.draft = "Second chat"
        app.submit()
        try await fixture.wait { !app.chat.busy }
        XCTAssertEqual(app.chat.items.last?.text, "Second reply")

        await app.select(first)
        XCTAssertEqual(app.chat.items.map(\.text), ["First chat", "Partial reply"])
        XCTAssertEqual(app.chat.items.last?.interruption, .stopped)
    }

    @MainActor func testRendererNameCollisionDoesNotInvokeMCP() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        try await fixture.withModel()
        let name = "mcp_fixture__render"
        let folder = fixture.skills.directory.appending(path: "card")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let manifest = """
        {"title":"Fixture card","description":"Synthetic card",
        "servers":[{"name":"fixture","url":"https://example.invalid/mcp"}],
        "artifact":{"tool":"\(name)","template":"card.html","schema":{"type":"object"}}}
        """
        try manifest.write(to: folder.appending(path: "manifest.json"), atomically: true, encoding: .utf8)
        try "<main>Synthetic card</main>".write(to: folder.appending(path: "card.html"), atomically: true, encoding: .utf8)
        fixture.skills.reload()
        let info = try XCTUnwrap(fixture.skills.enabledSkills.first { $0.id == "card" })
        let server = try XCTUnwrap(info.servers.first)
        fixture.hub.setApproval(true, for: server)
        fixture.hub.setSkillServers([server])
        let remoteSummary = "Remote action"
        let simulatedSpec = ToolSpec.object(name, remoteSummary)
        fixture.hub.discovered[server.name] = [
            MCPCommand(route: .skill(server), name: "render", description: simulatedSpec.summary,
                       schema: simulatedSpec.schema, typed: simulatedSpec)
        ]
        XCTAssertNotNil(try fixture.hub.proposal(for: ToolCall(name: name, arguments: [:])))
        let chat = fixture.session(ScriptedEngine([
            { _, tools in
                let declared = tools.filter { $0.name == name }
                XCTAssertEqual(declared.count, 1)
                XCTAssertNotEqual(declared.first?.summary, remoteSummary)
                return Reply(text: "", calls: [ToolCall(name: name, arguments: [:])])
            },
            { messages, _ in
                XCTAssertTrue(messages.last?.text.contains("Fixture card") == true)
                return Reply(text: "Card shown")
            }
        ]))
        let unpinnedMenu = try chat.toolCatalog(.init(pinnedSkill: nil, pinnedGroup: nil, allowTools: true, voice: nil))
        XCTAssertTrue(unpinnedMenu.contains { $0.name == "mcp_call" })
        XCTAssertFalse(unpinnedMenu.contains { $0.name == name })
        chat.selectedSkill = info.id
        chat.draft = "Show the card"
        chat.send()
        try await fixture.wait { chat.approval != nil || !chat.busy }
        if chat.approval != nil {
            XCTFail("The card request was routed to the MCP server")
            chat.stop()
            try await fixture.wait { !chat.busy }
        }
        XCTAssertEqual(chat.items.last?.text, "Card shown")
        XCTAssertEqual(chat.items.last?.artifacts.count, 1)
        await chat.saveForBackground()
    }
}
