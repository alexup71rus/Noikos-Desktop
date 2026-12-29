import XCTest
@testable import SuperGemDesktop

@MainActor
final class ScreenFirstCommentTests: XCTestCase {
    func testStandaloneCommentIsIndexedReopenedAndReplayedUntilDeleted() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await addVision(to: data)
        let jpeg = Data([1, 2, 3])
        let comment = "Попробуй соседний вход."
        let observation = Reply(text: #"{"event":"action","detail":"Главные ворота закрыты","comment":"Попробуй соседний вход."}"#)
        let engine = ScriptedEngine([
            { turns, tools in
                XCTAssertEqual(turns.map(\.role), ["system", "user"])
                XCTAssertEqual(turns.last?.images, [jpeg])
                XCTAssertFalse(turns.last?.text.isEmpty ?? true)
                XCTAssertTrue(tools.isEmpty)
                return observation
            },
            { turns, _ in
                XCTAssertTrue(turns.last?.text.contains(comment) == true)
                return observation
            },
            { turns, _ in
                XCTAssertEqual(turns.filter { $0.role != "system" }.map(\.role), ["user", "assistant", "user"])
                XCTAssertTrue(turns.contains { $0.role == "assistant" && $0.text == comment })
                XCTAssertTrue(turns.allSatisfy { $0.images.isEmpty })
                return Reply(text: "Хорошо.")
            },
            { turns, _ in
                XCTAssertFalse(turns.contains { $0.text.contains(comment) || $0.text.contains("[Автоматический комментарий") })
                return Reply(text: "Понял.")
            }
        ])
        let workspace = data.workspace(engine)
        XCTAssertTrue(workspace.chat.items.isEmpty)
        XCTAssertTrue(workspace.conversations.isEmpty)
        XCTAssertTrue(workspace.chat.canCommentOnScreen)
        let first = try await workspace.chat.describeScreen(jpeg, prompt: "", language: "ru")
        XCTAssertEqual(first.comment, comment)
        XCTAssertTrue(workspace.conversations.isEmpty)
        let info = ScreenCaptureInfo(scope: .display, capturedAt: Date(timeIntervalSince1970: 123456))
        XCTAssertTrue(workspace.appendScreenComment(try XCTUnwrap(first.comment), capture: info))
        XCTAssertEqual(workspace.chat.items.map(\.user), [true, false])
        XCTAssertEqual(workspace.chat.items.first?.removed, true)
        XCTAssertEqual(workspace.chat.messages.map(\.text), [comment])
        XCTAssertEqual(workspace.conversations.first?.title, comment)
        await workspace.chat.saveForBackground()

        let reopened = data.workspace(engine)
        XCTAssertEqual(reopened.tab.id, workspace.tab.id)
        XCTAssertEqual(reopened.chat.messages.map(\.text), [comment])
        XCTAssertEqual(reopened.chat.messages.first?.screenComment, true)
        XCTAssertEqual(reopened.chat.messages.first?.screenCapture, info)
        XCTAssertNil(reopened.chat.lastScreenReply)
        let repeatResult = try await reopened.chat.describeScreen(jpeg, prompt: "", language: "ru")
        XCTAssertEqual(repeatResult.comment, comment, "History is supplied to the model, not used as a filter")
        XCTAssertEqual(reopened.chat.messages.map(\.text), [comment])

        reopened.chat.toolsEnabled = false
        reopened.chat.draft = "Как туда пройти?"
        reopened.submit()
        try await data.wait { !reopened.chat.busy }
        XCTAssertEqual(reopened.chat.messages.last?.text, "Хорошо.")
        XCTAssertEqual(reopened.conversations.first?.title, "Как туда пройти?")
        try await reopened.deleteMessage(try XCTUnwrap(reopened.chat.messages.first))
        XCTAssertEqual(reopened.chat.items.map(\.user), [true, false])

        reopened.chat.draft = "Спасибо"
        reopened.submit()
        try await data.wait { !reopened.chat.busy }
        XCTAssertEqual(reopened.chat.messages.last?.text, "Понял.")
        await reopened.chat.saveForBackground()
    }

    func testInspectionBeforeFirstSendDoesNotReadOrCommitAnotherProviderScope() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await addVision(to: data)
        let directory = data.root.appending(path: "chat")
        let store = ChatStore(directory: directory)
        let remoteScope = "remote." + GenerationSettings.key(fileID: "", remote: RemoteProfile())
        let snapshot = ChatSnapshot(
            items: [ChatItem(user: true, text: "Old provider user text"),
                    ChatItem(user: false, text: "Old provider answer")],
            contextStart: 0, currentScope: remoteScope,
            memory: ContextMemory(summary: "Original provider recap"),
            usage: 420, generating: false
        )
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            store.save(snapshot, changedFrom: 0) { continuation.resume(with: $0) }
        }
        let engine = ScriptedEngine([
            { turns, _ in
                XCTAssertFalse(turns.contains { $0.text.localizedCaseInsensitiveContains("provider") })
                return Reply(text: "[SKIP]")
            },
            { turns, _ in
                XCTAssertFalse(turns.contains { $0.text.localizedCaseInsensitiveContains("provider") })
                XCTAssertTrue(turns.last?.text.contains("Поднимись через двор.") == true)
                return Reply(text: #"{"event":"action","detail":"Лифт отключён","comment":"Остаётся лестница."}"#)
            }
        ])
        let chat = data.session(engine)
        XCTAssertTrue(chat.canCommentOnScreen)
        let skipped = try await chat.describeScreen(Data([1]), prompt: "", language: "ru")
        XCTAssertEqual(skipped.status, "Модель решила промолчать")
        await chat.saveForBackground()
        let unchanged = try XCTUnwrap(ChatStore(directory: directory).load())
        XCTAssertEqual(unchanged.currentScope, remoteScope)
        XCTAssertEqual(unchanged.contextStart, 0)
        XCTAssertEqual(unchanged.usage, 420)
        XCTAssertEqual(unchanged.memory.summary, "Original provider recap")

        XCTAssertTrue(chat.appendScreenComment("Поднимись через двор."))
        let next = try await chat.describeScreen(Data([2]), prompt: "", language: "ru")
        XCTAssertEqual(next.comment, "Остаётся лестница.")
        await chat.saveForBackground()
        let updated = try XCTUnwrap(ChatStore(directory: directory).load())
        XCTAssertEqual(updated.currentScope, "local")
        XCTAssertEqual(updated.contextStart, 2)
        XCTAssertTrue(updated.memory.summary.isEmpty)
        XCTAssertEqual(updated.items.prefix(2).map(\.id), snapshot.items.map(\.id))
    }

    private func addVision(to data: ChatFixture) async throws {
        try await data.withModel()
        let projector = data.root.appending(path: "Synthetic mmproj.gguf")
        try modelFixture(strings: ["general.architecture": "clip", "general.name": "Fixture",
                                   "clip.vision.projector_type": "qwen3vl_merger"],
                         integers: ["clip.has_vision_encoder": 1]).write(to: projector)
        try await data.models.setProjector(projector, for: XCTUnwrap(data.models.current))
        XCTAssertTrue(data.models.capabilities.vision)
    }
}
