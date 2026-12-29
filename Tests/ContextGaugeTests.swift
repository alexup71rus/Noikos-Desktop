import XCTest
@testable import SuperGemDesktop

final class ContextGaugeTests: XCTestCase {
    func testPercentageRoundingAndEstimate() {
        func label(_ tokens: Int, estimated: Bool = false) -> String {
            ContextUsage(tokens: tokens, limit: 8192).percentage(estimated: estimated)
        }

        XCTAssertEqual(label(4670), "57%")
        XCTAssertEqual(label(2700, estimated: true), "≈33%")
        XCTAssertEqual(label(0), "0%")
        XCTAssertEqual(label(1), "<1%")
        XCTAssertEqual(label(8191), "99%")
        XCTAssertEqual(label(8192), "100%")
        XCTAssertEqual(label(8193), "100%")
        XCTAssertEqual(ContextUsage(tokens: 1, limit: 0).fraction, 0)
    }

    @MainActor func testUsageBelongsToTheCurrentScope() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        try await fixture.withModel()
        let engine = ScriptedEngine([{ _, _ in Reply(text: "Ответ") }])
        let chat = fixture.session(engine)
        XCTAssertNil(chat.contextUsage)

        chat.toolsEnabled = false
        chat.draft = "Вопрос"
        chat.send()
        try await fixture.wait { !chat.busy }
        chat.recordUsage(4670)
        XCTAssertEqual(chat.contextUsage?.tokens, 4670)
        XCTAssertEqual(chat.contextUsage?.limit, 8192)
        await chat.saveForBackground()
        XCTAssertEqual(fixture.session(engine).contextUsage?.tokens, 4670)

        let remoteHistory = ChatSnapshot(items: chat.items, contextStart: 0,
                                         currentScope: ChatSession.historyScope(for: RemoteProfile()),
                                         memory: ContextMemory(), usage: 4670, generating: false)
        let store = ChatStore(directory: fixture.root.appending(path: "remote-chat"))
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            store.save(remoteHistory, changedFrom: 0) { continuation.resume(with: $0) }
        }
        let reopened = fixture.session(engine, history: "remote-chat")
        XCTAssertEqual(reopened.usage, 4670)
        XCTAssertNil(reopened.contextUsage)
    }
}
