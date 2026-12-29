import SwiftUI
import XCTest
@testable import SuperGemDesktop

@MainActor
final class ContextChangeTests: XCTestCase {
    func testWindowAndComputeWaitForConfirmationAndIgnoreTheSameEffectiveWindow() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let chat = try await conversation(in: data)
        let model = try XCTUnwrap(data.models.current)
        let oldMode = chat.computeMode(for: model)
        let nextMode: DesktopCompute.Mode = oldMode == .cpu ? .gpu : .cpu
        let oldWindow = chat.settings.contextLimit
        var pending: ContextChangeConfirmation?
        let confirmation = Binding(get: { pending }, set: { pending = $0 })

        chat.changeContextLimit(32_768, confirmIn: confirmation)
        XCTAssertEqual(chat.settings.contextLimit, oldWindow)
        XCTAssertNotNil(pending)
        pending = nil
        XCTAssertEqual(chat.settings.contextLimit, oldWindow)
        chat.changeContextLimit(32_768, confirmIn: confirmation)
        try XCTUnwrap(pending).apply()
        XCTAssertEqual(chat.contextLimit, 32_768)

        pending = nil
        chat.changeContextLimit(65_536, confirmIn: confirmation)
        XCTAssertNil(pending)
        XCTAssertEqual(chat.settings.contextLimit, 32_768)

        chat.changeComputeMode(nextMode, for: model, confirmIn: confirmation)
        XCTAssertEqual(chat.computeMode(for: model), oldMode)
        try XCTUnwrap(pending).apply()
        XCTAssertEqual(chat.computeMode(for: model), nextMode)
    }

    func testRoleAsksOnlyWhenInstructionsChangeForRetainedLocalHistory() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let chat = try await conversation(in: data)
        let original = chat.roles.current
        let sameInstructions = AssistantRole(id: "same", name: "Копия", instructions: original.instructions)
        let differentInstructions = AssistantRole(id: "different", name: "Другая", instructions: "Отвечай кратко.")
        try chat.roles.save(sameInstructions)
        try chat.roles.save(differentInstructions)
        var pending: ContextChangeConfirmation?
        let confirmation = Binding(get: { pending }, set: { pending = $0 })

        chat.selectRole(sameInstructions.id, confirmIn: confirmation)
        XCTAssertNil(pending)
        XCTAssertEqual(chat.roles.current.id, sameInstructions.id)
        chat.selectRole(differentInstructions.id, confirmIn: confirmation)
        XCTAssertEqual(chat.roles.current.id, sameInstructions.id)
        try XCTUnwrap(pending).apply()
        XCTAssertEqual(chat.roles.current.id, differentInstructions.id)
        pending = nil

        let emptyChat = data.session(ScriptedEngine([]), history: "empty")
        emptyChat.selectRole(original.id, confirmIn: confirmation)
        XCTAssertEqual(emptyChat.roles.selection, original.id)
        XCTAssertNil(pending)
        XCTAssertNil(emptyChat.modelChangeAdvice)
        XCTAssertNil(emptyChat.toolChangeAdvice)
    }

    func testSwitchingProviderOnlyChangesScopeAfterApprovalAndActualSend() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let original = try XCTUnwrap(data.models.current)
        let chat = try await conversation(in: data)
        let profile = CloudDiscovery.inferred(base: "https://fixture.invalid/v1", model: "synthetic")
        let id = try data.models.saveProvider(profile, newKey: nil, name: "Fixture", editing: nil)
        var pending: ContextChangeConfirmation?
        let selection = ChatModelSelection(chat: chat, pending: Binding(get: { pending }, set: { pending = $0 })) {
            XCTFail($0)
        }
        selection.local(original)
        XCTAssertNil(pending)
        selection.remote(profile, provider: id)
        XCTAssertTrue(try XCTUnwrap(pending).message.contains("не получит"))
        pending = nil
        XCTAssertFalse(data.models.isRemote)
        XCTAssertTrue(chat.hasLocalContext)
        selection.remote(profile, provider: id)
        try XCTUnwrap(pending).apply()
        pending = nil
        XCTAssertTrue(data.models.isRemote)
        XCTAssertFalse(chat.hasRetainedContext)
        XCTAssertEqual(chat.currentScope, "local")
        selection.remote(profile, provider: id)
        selection.local(original)
        XCTAssertNil(pending)
        XCTAssertTrue(chat.hasLocalContext)
        selection.remote(profile, provider: id)
        try XCTUnwrap(pending).apply()
        chat.prepareContext(for: chat.selectedRemote)
        XCTAssertEqual(chat.contextStart, 2)
        XCTAssertEqual(chat.items.count, 2)
    }

    func testMissingProviderShowsErrorInTheOriginatingWindow() throws {
        let data = try ChatFixture()
        defer { data.close() }
        let chat = data.session(ScriptedEngine([]))
        let profile = CloudDiscovery.inferred(base: "https://fixture.invalid/v1", model: "synthetic")
        let selection = ChatModelSelection(chat: chat, pending: .constant(nil)) { data.models.error = $0 }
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
        XCTAssertTrue(chat.hasLocalContext)
        return chat
    }
}
