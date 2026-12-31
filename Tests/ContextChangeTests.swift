import XCTest
@testable import NoikosDesktop

@MainActor
final class ContextChangeTests: XCTestCase {
    func testWindowAndComputePreferencesOnlyChangeNewConversations() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let chat = try await conversation(in: data)
        let model = try XCTUnwrap(data.models.current)
        let original = chat.contextLimit
        let oldMode = chat.computeMode(for: model)
        let nextMode: DesktopCompute.Mode = oldMode == .cpu ? .gpu : .cpu
        chat.settings.contextLimit = 32_768
        chat.setComputeMode(nextMode, for: model)
        XCTAssertEqual(chat.contextLimit, original)
        XCTAssertEqual(chat.conversationCompute(for: model).mode, oldMode)
        let next = data.session(ScriptedEngine([]), history: "empty")
        XCTAssertEqual(next.contextLimit, 32_768)
        XCTAssertEqual(next.conversationCompute(for: model).mode, nextMode)
    }

    func testRoleEditAndDeletionLeaveCapturedInstructionsIntact() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let chat = data.session(ScriptedEngine([{ _, _ in Reply(text: "Ответ") }]))
        var role = AssistantRole(id: "test", name: "Тест", instructions: "Отвечай кратко.")
        try chat.roles.save(role)
        chat.roles.select(role.id)
        chat.draft = "Вопрос"
        chat.send()
        try await data.wait { !chat.busy }
        let original = role
        role.instructions = "Ответь подробно."
        try chat.roles.save(role)
        chat.roles.setDefault(role.id)
        XCTAssertEqual(chat.conversationRole, original)
        XCTAssertEqual(data.session(ScriptedEngine([]), history: "another").conversationRole, role)
        try chat.roles.remove(role.id)
        XCTAssertEqual(chat.conversationRole, original)
    }

    func testChangingDefaultProviderKeepsLocalHistoryOnDevice() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let original = try XCTUnwrap(data.models.current)
        let chat = try await conversation(in: data)
        let profile = CloudDiscovery.inferred(base: "https://fixture.invalid/v1", model: "synthetic")
        let id = try data.models.saveProvider(profile, newKey: nil, name: "Fixture", editing: nil)
        let selection = ChatModelSelection(chat: chat) { XCTFail($0) }
        selection.remote(profile, provider: id)
        XCTAssertTrue(data.models.isRemote)
        XCTAssertTrue(chat.hasRetainedContext)
        XCTAssertEqual(chat.currentScope, "local")
        XCTAssertNil(chat.conversationRemote)
        XCTAssertEqual(chat.conversationModel?.id, original.id)
        let next = data.session(ScriptedEngine([]), history: "another")
        XCTAssertEqual(next.conversationRemote?.providerID, id)
        XCTAssertNil(next.conversationModel)
        XCTAssertTrue(next.items.isEmpty)
    }

    func testMissingProviderShowsErrorInTheOriginatingWindow() throws {
        let data = try ChatFixture()
        defer { data.close() }
        let chat = data.session(ScriptedEngine([]))
        let profile = CloudDiscovery.inferred(base: "https://fixture.invalid/v1", model: "synthetic")
        let selection = ChatModelSelection(chat: chat) { data.models.error = $0 }
        selection.remote(profile, provider: UUID())
        XCTAssertNotNil(data.models.error)
        XCTAssertNil(chat.error)
        XCTAssertFalse(data.models.isRemote)
    }

    private func conversation(in data: ChatFixture) async throws -> ChatSession {
        let chat = data.session(ScriptedEngine([{ _, _ in Reply(text: "Ответ") }]))
        chat.draft = "Вопрос"
        chat.send()
        try await data.wait { !chat.busy }
        XCTAssertTrue(chat.hasRetainedContext)
        return chat
    }
}
