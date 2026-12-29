import XCTest
@testable import SuperGemDesktop

@MainActor
final class FirstScreenRequestTests: XCTestCase {
    func testFirstScreenRequestKeepsPreviousProviderHistoryOutOfThePrompt() async throws {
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
        let question = "Посмотри на экран. Что написано на табличке?"
        let jpeg = Data([1, 2, 3])
        let engine = ScriptedEngine([
            { turns, tools in
                XCTAssertEqual(turns.map(\.role), ["system", "user"])
                XCTAssertFalse(turns.contains { $0.text.localizedCaseInsensitiveContains("provider") })
                XCTAssertTrue(turns.last?.text.hasPrefix(question) == true)
                XCTAssertEqual(turns.last?.images, [jpeg])
                XCTAssertTrue(tools.isEmpty)
                return Reply(text: "Выход во двор.")
            }
        ], decisions: ["LOOK"])
        let chat = data.session(engine)
        XCTAssertEqual(chat.currentScope, remoteScope)
        chat.toolsEnabled = false
        var control = ScreenRequestControl()
        control.inspect = { .init(jpeg: jpeg, accessValid: { true }) }
        chat.send(spokenText: question, fastVoice: true, screenControl: control)
        try await data.wait { !chat.busy }
        XCTAssertEqual(chat.items.last?.screenInspection, true)
        XCTAssertEqual(chat.items.last?.text, "Выход во двор.")
        let decisions = await engine.decisionInputs
        XCTAssertEqual(decisions.count, 1)
        XCTAssertEqual(decisions.first?.last?.text, question)

        await chat.saveForBackground()
        let updated = try XCTUnwrap(ChatStore(directory: directory).load())
        XCTAssertEqual(updated.currentScope, "local")
        XCTAssertEqual(updated.contextStart, snapshot.items.count)
        XCTAssertEqual(updated.memory, ContextMemory(start: snapshot.items.count))
        XCTAssertEqual(updated.usage, 0)
        XCTAssertEqual(updated.items.prefix(snapshot.items.count).map(\.id), snapshot.items.map(\.id))
        XCTAssertEqual(updated.items.last?.screenInspection, true)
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
