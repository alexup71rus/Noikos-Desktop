import XCTest
@testable import NoikosDesktop

actor ScriptedEngine: ChatInference {
    typealias Step = ([Turn], [ToolSpec]) throws -> Reply
    var steps: [Step]
    private var decisions: [String]
    private(set) var decisionInputs = [[Turn]]()
    private(set) var chatWindows = [(mode: LocalOptions.ChatMode, limit: Int)]()
    private(set) var sessions = 0

    init(_ steps: [Step], decisions: [String] = []) {
        self.steps = steps
        self.decisions = decisions
    }
    func unload() {}
    func resetConversation() async { sessions += 1 }

    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions, onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        try Task.checkCancellation()
        if options.contextUse == .decision {
            XCTAssertTrue(tools.isEmpty)
            XCTAssertFalse(thinking)
            XCTAssertLessThanOrEqual(options.contextLimit, 4096)
            decisionInputs.append(messages)
            return Reply(text: decisions.isEmpty ? "NONE" : decisions.removeFirst())
        }
        if let mode = options.chatMode { chatWindows.append((mode, options.contextLimit)) }
        guard !steps.isEmpty else { throw NoikosError("Unexpected generation") }
        let reply = try steps.removeFirst()(messages, tools)
        if !reply.text.isEmpty { onText(reply.text) }
        return reply
    }
}

final class SessionTests: XCTestCase {
    @MainActor func testSwitchImmediatelyAfterInterruptedResponse() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let directory = data.root.appending(path: "chat")
        let completed = ToolCall(id: "completed", name: "fact_add", arguments: ["text": "First"])
        var partial = ChatItem(user: false, text: "Начало")
        partial.activities = [
            .init(name: "Запомнить факт", detail: "", privateRead: false, result: "First", writeState: .completed, callID: completed.id),
            .init(name: "Вызов MCP", detail: "", privateRead: true, writeState: .executing, callID: "dispatched")
        ]
        partial.toolTurns = [Turn(role: "assistant", text: "", calls: [completed]),
                             Turn(role: "tool", text: "First", callID: completed.id)]
        let snapshot = ChatSnapshot(items: [ChatItem(user: true, text: "Вопрос", context: "Вопрос"), partial],
                                    contextStart: 0, currentScope: "local", memory: ContextMemory(), usage: 5, generating: true)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            ChatStore(directory: directory).save(snapshot, changedFrom: 0) { continuation.resume(with: $0) }
        }
        let session = data.session(ScriptedEngine([]))
        XCTAssertEqual(session.items.last?.interruption, .closed)
        XCTAssertEqual(session.items.last?.activities.compactMap(\.writeState), [.completed, .unknown])
        XCTAssertEqual(session.items.last?.problem, ToolActivity.unknownResult)
        try await session.pauseHistory(discarding: false)
        let manifest = try Data(contentsOf: directory.appending(path: "Index.plist"))
        let state = try PropertyListSerialization.propertyList(from: manifest, format: nil) as? [String: Any]
        XCTAssertEqual(state?["generating"] as? Bool, false)
        let restored = try XCTUnwrap(ChatStore(directory: directory).load())
        XCTAssertEqual(restored.items.last?.interruption, .closed)
        XCTAssertEqual(restored.items.last?.activities.compactMap(\.writeState), [.completed, .unknown])
        let history = restored.memory.historicalTurns(restored.items, vision: false, includingLatest: true).map(\.1)
        XCTAssertEqual(history.flatMap(\.calls).map(\.id), [completed.id])
        XCTAssertEqual(history.compactMap(\.callID), [completed.id])
        XCTAssertTrue(history.last?.text.contains(ToolActivity.unknownResult) == true)
    }

    @MainActor func testClearAllKeepsModelsAndMemoryAndCannotRestoreAnOldChat() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let selected = try XCTUnwrap(data.models.current)
        try data.hub.saveFact(id: nil, text: "Отдельный факт")
        let engine = ScriptedEngine([{ _, _ in Reply(text: "Один") }, { _, _ in Reply(text: "Два") }])
        let app = data.workspace(engine)
        app.chat.toolsEnabled = false
        let first = app.chat
        first.draft = "Первый"
        app.submit()
        try await data.wait { !first.busy }
        await app.newChat()
        app.chat.draft = "Незавершённое"
        await app.newChat()
        let second = app.chat
        second.draft = "Второй"
        app.submit()
        await app.removeAllChats()
        XCTAssertTrue(app.chat === second)
        try await data.wait { !second.busy }
        XCTAssertEqual(app.conversations.count, 3)
        second.draft = "Остаток"
        let oldIDs = Set(app.conversations.map(\.id))
        let unrelated = data.root.appending(path: "conversations/README.txt")
        try Data([42]).write(to: unrelated)
        await app.removeAllChats()
        await first.saveForBackground()
        await second.saveForBackground()
        XCTAssertNil(app.message)
        XCTAssertFalse(oldIDs.contains(app.tab.id))
        XCTAssertTrue(app.conversations.isEmpty)
        XCTAssertTrue(app.chat.items.isEmpty && app.chat.draft.isEmpty)
        XCTAssertTrue(data.workspace(engine).conversations.isEmpty)
        XCTAssertEqual(try Data(contentsOf: unrelated), Data([42]))
        XCTAssertEqual(data.hub.facts.count, 1)
        XCTAssertEqual(app.models.current?.id, selected.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: selected.localURL.path))
    }

    @MainActor func testClearAllFindsUnlistedFoldersAndSkipsUnrelatedEntries() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let files = FileManager.default
        let root = data.root.appending(path: "conversations")
        let orphan = root.appending(path: UUID().uuidString)
        try files.createDirectory(at: orphan, withIntermediateDirectories: true)
        try Data([1]).write(to: orphan.appending(path: UUID().uuidString + ".jpeg"))
        let engine = ScriptedEngine([])
        let app = data.workspace(engine)
        XCTAssertTrue(app.conversations.isEmpty)
        XCTAssertTrue(app.hasUnlistedChats)

        let late = root.appending(path: UUID().uuidString)
        try files.createDirectory(at: late, withIntermediateDirectories: false)
        try Data([2]).write(to: late.appending(path: "Index.plist"))
        let unrelated = root.appending(path: "Other")
        try files.createDirectory(at: unrelated, withIntermediateDirectories: false)
        let link = root.appending(path: UUID().uuidString)
        try files.createSymbolicLink(at: link, withDestinationURL: unrelated)
        let file = root.appending(path: UUID().uuidString)
        try Data([3]).write(to: file)

        await app.removeAllChats()
        XCTAssertNil(app.message)
        XCTAssertFalse(app.hasUnlistedChats)
        XCTAssertFalse(files.fileExists(atPath: orphan.path))
        XCTAssertFalse(files.fileExists(atPath: late.path))
        XCTAssertTrue(files.fileExists(atPath: link.path))
        XCTAssertEqual(try Data(contentsOf: file), Data([3]))
        let restored = data.workspace(engine)
        XCTAssertTrue(restored.conversations.isEmpty)
        XCTAssertFalse(restored.hasUnlistedChats)
    }

    @MainActor func testClearAllRefusesLinkedHistoryRootAndCanRetry() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let files = FileManager.default
        let root = data.root.appending(path: "conversations")
        let outside = data.root.appending(path: "other")
        let entry = outside.appending(path: UUID().uuidString)
        try files.createDirectory(at: entry, withIntermediateDirectories: true)
        try files.createSymbolicLink(at: root, withDestinationURL: outside)
        let app = data.workspace(ScriptedEngine([]))
        app.chat.draft = "Черновик"
        await app.removeAllChats()
        XCTAssertNotNil(app.message)
        XCTAssertEqual(app.chat.draft, "Черновик")
        XCTAssertTrue(files.fileExists(atPath: entry.path))

        try files.removeItem(at: root)
        await app.removeAllChats()
        XCTAssertNil(app.message)
        XCTAssertTrue(app.chat.draft.isEmpty)
        XCTAssertFalse(app.hasUnlistedChats)
    }

    @MainActor func testSwitchPreservesHistoryAndDrafts() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let engine = ScriptedEngine([
            { messages, tools in
                XCTAssertTrue(tools.isEmpty)
                XCTAssertEqual(messages.last?.text, "First")
                return Reply(text: "One")
            },
            { messages, _ in
                XCTAssertFalse(messages.contains { $0.text.contains("First") })
                return Reply(text: "Two")
            }
        ])
        let app = data.workspace(engine)
        let first = app.tab.id
        app.chat.toolsEnabled = false
        app.chat.draft = "First"
        app.submit()
        try await data.wait { !app.chat.busy }
        XCTAssertEqual(app.chat.items.last?.text, "One")
        app.rename(first, to: "Retitled")
        app.chat.draft = "In progress"
        await app.newChat()
        let second = app.tab.id
        XCTAssertNotEqual(first, second)
        XCTAssertTrue(app.chat.draft.isEmpty)
        app.chat.draft = "Another"
        app.submit()
        try await data.wait { !app.chat.busy }
        XCTAssertEqual(app.chat.items.last?.text, "Two")
        await app.select(first)
        XCTAssertEqual(app.chat.items.map(\.text), ["First", "One"])
        XCTAssertEqual(app.chat.draft, "In progress")
        await app.chat.saveForBackground()
        let restored = data.workspace(engine)
        await restored.chat.waitForHistory()
        XCTAssertEqual(restored.tab.id, first)
        XCTAssertEqual(restored.conversations.count, 2)
        XCTAssertEqual(restored.conversations.first(where: { $0.id == first })?.title, "Retitled")
        XCTAssertTrue(restored.chat.draft.isEmpty)
        XCTAssertEqual(restored.chat.items.last?.text, "One")
        await restored.remove(first)
        XCTAssertEqual(restored.tab.id, second)
        XCTAssertEqual(restored.chat.items.last?.text, "Two")
        await restored.remove(second)
        XCTAssertTrue(restored.conversations.isEmpty)
        XCTAssertTrue(restored.chat.items.isEmpty)
        XCTAssertTrue(data.workspace(engine).conversations.isEmpty)
    }

    @MainActor func testCanSwitchWhenOnlyBackupIndexCannotBeWritten() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let engine = ScriptedEngine([{ _, _ in Reply(text: "First reply") },
                                     { _, _ in Reply(text: "Latest reply") }])
        let app = data.workspace(engine)
        app.chat.toolsEnabled = false
        let first = app.tab.id
        let folder = data.root.appending(path: "conversations/\(first)")
        let backup = folder.appending(path: "Index.backup.plist")
        app.chat.draft = "First question"
        app.submit()
        try await data.wait { !app.chat.busy }
        await app.chat.saveForBackground()
        try FileManager.default.removeItem(at: backup)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)

        app.chat.draft = "Latest question"
        app.submit()
        try await data.wait { !app.chat.busy }
        await app.chat.saveForBackground()
        let expected = ["First question", "First reply", "Latest question", "Latest reply"]
        XCTAssertEqual(app.chat.items.map(\.text), expected)
        try await app.chat.saveForTermination()

        await app.newChat()
        XCTAssertNotEqual(app.tab.id, first)
        XCTAssertTrue(app.chat.items.isEmpty)

        await app.select(first)
        XCTAssertEqual(app.chat.items.map(\.text), expected)
        let reopened = data.workspace(engine)
        await reopened.chat.waitForHistory()
        XCTAssertEqual(reopened.chat.items.map(\.text), expected)
    }

    @MainActor func testSwitchKeepsChatOpenUntilPrimaryIndexCanBeWritten() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let engine = ScriptedEngine([{ _, _ in Reply(text: "First reply") },
                                     { _, _ in Reply(text: "Latest reply") }])
        let app = data.workspace(engine)
        app.chat.toolsEnabled = false
        let first = app.tab.id
        let folder = data.root.appending(path: "conversations/\(first)")
        let primary = folder.appending(path: "Index.plist")
        app.chat.draft = "First question"
        app.submit()
        try await data.wait { !app.chat.busy }
        await app.chat.saveForBackground()
        try FileManager.default.removeItem(at: primary)
        try FileManager.default.createDirectory(at: primary, withIntermediateDirectories: false)

        app.chat.draft = "Latest question"
        app.submit()
        try await data.wait { !app.chat.busy }
        let expected = ["First question", "First reply", "Latest question", "Latest reply"]
        do {
            try await app.chat.saveForTermination()
            XCTFail("Quit must warn when the latest turn exists only in memory")
        } catch { }
        await app.newChat()
        XCTAssertEqual(app.tab.id, first)
        XCTAssertEqual(app.chat.items.map(\.text), expected)
        XCTAssertNotNil(app.message)

        try FileManager.default.removeItem(at: primary)
        try await app.chat.saveForTermination()
        let committed = try ChatStore(directory: folder).load()
        XCTAssertEqual(committed?.items.map(\.text), expected)
        await app.newChat()
        XCTAssertNotEqual(app.tab.id, first)
        await app.select(first)
        XCTAssertEqual(app.chat.items.map(\.text), expected)
    }

    @MainActor func testToolsStayOffAndInvalidCallsNeverExecute() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let engine = ScriptedEngine([
            { _, tools in
                XCTAssertFalse(tools.contains { ["shell", "exec", "terminal", "run_command"].contains($0.name) })
                return Reply(text: "", calls: [
                    ToolCall(name: "fact_add", arguments: ["text": "Uncommitted"]),
                    ToolCall(name: "unknown", arguments: [:])
                ])
            },
            { _, _ in Reply(text: "Unavailable") },
            { _, tools in XCTAssertTrue(tools.contains { $0.name == "fact_search" }); return Reply(text: "Still enabled") },
            { _, tools in XCTAssertTrue(tools.isEmpty); return Reply(text: "Offline") }
        ])
        let session = data.session(engine)
        session.draft = "Test invalid batch"
        session.send()
        try await data.wait { !session.busy || session.approval != nil }
        XCTAssertNil(session.approval)
        if session.busy { session.stop() }
        XCTAssertTrue(data.hub.facts.isEmpty)
        XCTAssertEqual(session.items.last?.text, "Unavailable")
        session.selectedGroup = .facts
        session.toolsEnabled = false
        XCTAssertNil(session.selectedGroup)
        session.draft = "Continue"
        session.send()
        try await data.wait { !session.busy }
        XCTAssertEqual(session.items.last?.text, "Still enabled")
        let next = data.session(engine, history: "new")
        next.draft = "No tools"
        next.send()
        try await data.wait { !next.busy }
        XCTAssertEqual(next.items.last?.text, "Offline")
        await next.saveForBackground()
    }

    @MainActor func testDecliningSecondCallPreservesOnlyTheFirstResult() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let engine = ScriptedEngine([
            { _, _ in Reply(text: "", calls: [
                ToolCall(id: "a", name: "fact_add", arguments: ["text": "Blue"]),
                ToolCall(id: "b", name: "fact_add", arguments: ["text": "Red"])
            ]) },
            { messages, _ in
                XCTAssertEqual(messages.flatMap(\.calls).map(\.id), ["a"])
                XCTAssertEqual(messages.compactMap(\.callID), ["a"])
                return Reply(text: "Blue")
            }
        ])
        let chat = data.session(engine)
        chat.draft = "Store two facts"
        chat.send()
        try await data.wait { chat.approval != nil || !chat.busy }
        let first = try XCTUnwrap(chat.approval)
        chat.answer(true)
        try await data.wait { chat.approval.map { $0.id != first.id } == true || !chat.busy }
        XCTAssertNotNil(chat.approval)
        await chat.saveForBackground()
        let snapshot = data.session(engine)
        let saved = try XCTUnwrap(snapshot.items.last)
        XCTAssertEqual(saved.toolTurns.flatMap(\.calls).map(\.id), ["a"])
        XCTAssertEqual(saved.toolTurns.compactMap(\.callID), ["a"])
        XCTAssertEqual(saved.activities.compactMap(\.writeState), [.completed, .declined])
        XCTAssertNil(snapshot.approval)
        chat.answer(false)
        try await data.wait { !chat.busy }
        chat.draft = "What did you store?"
        chat.send()
        try await data.wait { !chat.busy }
        XCTAssertEqual(chat.items.last?.text, "Blue")
        XCTAssertEqual(data.hub.facts.map(\.text), ["Blue"])
    }

    @MainActor func testCheckpointFailurePreventsApprovedWrite() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let engine = ScriptedEngine([{ _, _ in
            Reply(text: "", calls: [.init(name: "fact_add", arguments: ["text": "Uncommitted"])])
        }])
        let chat = data.session(engine)
        chat.draft = "Store a fact"
        chat.send()
        try await data.wait { chat.approval != nil || !chat.busy }
        _ = try XCTUnwrap(chat.approval)
        await chat.saveForBackground()
        let directory = data.root.appending(path: "chat")
        try FileManager.default.moveItem(at: directory, to: data.root.appending(path: "unwritable-chat"))
        try Data([1]).write(to: directory)
        chat.answer(true)
        try await data.wait { !chat.busy }
        XCTAssertTrue(data.hub.facts.isEmpty)
        XCTAssertEqual(chat.items.last?.activities.last?.writeState, .failed)
        XCTAssertTrue(chat.items.last?.toolTurns.isEmpty == true)
        XCTAssertTrue(chat.items.last?.problem?.contains("Действие не выполнялось") == true)
        await chat.saveForBackground()
    }

    @MainActor func testStoppingAfterWriteKeepsOnlyConfirmedReceiptInHistory() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let call = ToolCall(id: "first", name: "fact_add", arguments: ["text": "Confirmed"])
        let pending = ToolCall(id: "pending", name: "fact_add", arguments: ["text": "Pending"])
        let engine = ScriptedEngine([
            { _, _ in Reply(text: "", calls: [call, pending]) },
            { messages, _ in
                XCTAssertEqual(messages.flatMap(\.calls).map(\.id), [call.id])
                XCTAssertEqual(messages.compactMap(\.callID), [call.id])
                XCTAssertFalse(messages.contains { $0.text.contains("Store both entries") })
                return Reply(text: "Confirmed")
            }
        ])
        let chat = data.session(engine)
        chat.draft = "Store both entries"
        chat.send()
        try await data.wait { chat.approval != nil || !chat.busy }
        let first = try XCTUnwrap(chat.approval)
        chat.answer(true)
        try await data.wait { chat.approval.map { $0.id != first.id } == true || !chat.busy }
        XCTAssertNotNil(chat.approval)
        chat.stop()
        try await data.wait { !chat.busy }
        await chat.saveForBackground()
        let reopened = data.session(engine)
        XCTAssertEqual(reopened.items.last?.activities.compactMap(\.writeState), [.completed, .declined])
        XCTAssertEqual(reopened.items.last?.toolTurns.compactMap(\.callID), [call.id])
        reopened.draft = "Which entry was stored?"
        reopened.send()
        try await data.wait { !reopened.busy }
        XCTAssertEqual(reopened.items.last?.text, "Confirmed")
        XCTAssertEqual(data.hub.facts.map(\.text), ["Confirmed"])
    }

    @MainActor func testApprovalRequiredForFactAndRestoredHistoryNeverExecutes() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let engine = ScriptedEngine([
            { _, _ in Reply(text: "", calls: [.init(name: "fact_add", arguments: ["text": "Red"])]) },
            { messages, _ in
                XCTAssertEqual(messages.last?.role, "tool")
                return Reply(text: "Saved")
            }
        ])
        let session = data.session(engine)
        session.draft = "Remember"
        session.send()
        try await data.wait { session.approval != nil || !session.busy }
        XCTAssertNotNil(session.approval)
        XCTAssertTrue(data.hub.facts.isEmpty)
        await session.saveForBackground()
        let snapshot = data.session(engine)
        XCTAssertEqual(snapshot.items.last?.interruption, .approvalNotGranted)
        XCTAssertNil(snapshot.approval)
        XCTAssertTrue(data.hub.facts.isEmpty)
        session.answer(true)
        try await data.wait { !session.busy }
        XCTAssertEqual(data.hub.facts.map(\.text), ["Red"])
        await session.saveForBackground()
        let reopened = data.session(engine)
        XCTAssertEqual(reopened.items.last?.text, "Saved")
        XCTAssertEqual(data.hub.facts.count, 1)
    }

    func testSavedResultsFollowCallOrderAndExcludeAmbiguousIDs() {
        let first = ToolCall(id: "first", name: "fact_search", arguments: ["query": "one"])
        let second = ToolCall(id: "second", name: "fact_search", arguments: ["query": "two"])
        let ambiguous = ToolCall(id: "duplicate", name: "fact_search", arguments: ["query": "unsure"])
        var answer = ChatItem(user: false, text: "Got two results.")
        answer.toolTurns = [
            Turn(role: "assistant", text: "", calls: [first, ambiguous, second, ambiguous]),
            Turn(role: "tool", text: "two", callID: second.id),
            Turn(role: "tool", text: "unclear", callID: ambiguous.id),
            Turn(role: "tool", text: "one", callID: first.id)
        ]
        let items = [
            ChatItem(user: true, text: "Search", context: "Search"),
            answer,
            ChatItem(user: true, text: "Follow-up"),
            ChatItem(user: false)
        ]
        let history = ContextMemory().historicalTurns(items, vision: false).map { $0.1 }
        XCTAssertEqual(history.flatMap(\.calls).map(\.id), [first.id, second.id])
        XCTAssertEqual(history.filter { $0.role == "tool" }.map(\.text), ["one", "two"])
    }

    func testRemoteFragmentsAndToolRoundTrip() throws {
        var stream = RemoteStream()
        var received = ""
        for delta: [String: Any] in [
            ["content": "Проверяю "], ["content": "погоду"],
            ["tool_calls": [["index": 0, "id": "test-call", "function": ["name": "weather", "arguments": "{\"ci"]]]],
            ["tool_calls": [["index": 0, "function": ["arguments": "ty\":\"Тула\"}"]]]]
        ] {
            let frame = try JSONSerialization.data(withJSONObject: ["choices": [["delta": delta]]])
            try stream.accept(frame) { received += $0 }
        }
        let reply = try stream.reply()
        XCTAssertEqual(received, "Проверяю погоду")
        XCTAssertEqual(reply.text, received)
        let call = try XCTUnwrap(reply.calls.first)
        XCTAssertEqual(call.arguments["city"] as? String, "Тула")
        var profile = RemoteProfile()
        profile.model = "model"
        profile.reasoning = .high
        let request = try RemoteEngine.request(profile: profile, key: nil, messages: [
            Turn(role: "user", text: "Погода", images: [Data([1, 2, 3])]),
            Turn(role: "assistant", text: reply.text, calls: reply.calls), Turn(role: "tool", text: "5 °C", callID: call.id)
        ], tools: [])
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
        XCTAssertEqual(body["reasoning_effort"] as? String, "high")
        let turns = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(turns.first?["content"] as? String, "Погода")
        XCTAssertEqual(turns.last?["tool_call_id"] as? String, "test-call")
        XCTAssertTrue(request.url!.path.hasSuffix("/v1/chat/completions"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    func testRemoteRejectsMalformedArgumentsAndReassignedCallIDs() throws {
        let start = #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"first","function":{"name":"fact_search"}}]}}]}"#
        let invalidFrames = [
            #"{"choices":[{"delta":{"tool_calls":{"id":"first"}}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":{"query":"name"}}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"second","function":{"arguments":"{}"}}]}}]}"#
        ]
        for frame in invalidFrames {
            var stream = RemoteStream()
            try stream.accept(Data(start.utf8)) { _ in }
            XCTAssertThrowsError(try stream.accept(Data(frame.utf8)) { _ in }) {
                guard case LocalEngineError.invalidToolCall = $0 else { return XCTFail("Unexpected error \($0)") }
            }
        }
    }
}
