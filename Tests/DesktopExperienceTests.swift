import XCTest
@testable import SuperGemDesktop

final class DesktopExperienceTests: XCTestCase {
    @MainActor func testRolesMergePreservesEditsCustomNameAndDefault() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        var edited = AssistantRole.standard
        edited.instructions = "Будь краток."
        let custom = AssistantRole(id: "mine", name: "редактор", instructions: "Моя роль")
        fixture.defaults.set(try JSONEncoder().encode([edited, AssistantRole.assistant, custom]), forKey: "roles.entries")
        fixture.defaults.set(custom.id, forKey: "roles.default")
        let roles = AssistantRoles(defaults: fixture.defaults)
        XCTAssertEqual(roles.entries.count, AssistantRole.builtins.count + 1)
        XCTAssertEqual(roles.current, custom)
        XCTAssertEqual(roles.entries.first, edited)
        XCTAssertEqual(Set(roles.entries.map { $0.name.lowercased() }).count, roles.entries.count)
        XCTAssertEqual(Set(roles.entries.map(\.id)), Set(AssistantRole.builtins.map(\.id) + [custom.id]))
        try roles.save(custom)
        XCTAssertEqual(AssistantRoles(defaults: fixture.defaults).entries, roles.entries)
    }

    @MainActor func testMenuBarGemRetainsTemplateAndChangesFacets() async throws {
        let idle = MenuBarGem.icon()
        let frames = (0..<6).map { MenuBarGem.icon(frame: $0) }
        XCTAssertTrue(frames.allSatisfy { $0.size == idle.size && $0.isTemplate })
        let representations = try (frames + [idle]).map { try XCTUnwrap($0.tiffRepresentation) }
        XCTAssertEqual(Set(representations).count, 7)
    }

    @MainActor func testExplicitMemorySearchRejectsUnsupportedAnswerAndUsesRoleForReply() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        try await fixture.withModel()
        try fixture.hub.saveFact(id: nil, text: "Номер билета 716")
        let engine = ScriptedEngine([{ turns, _ in
            XCTAssertFalse(turns.first?.text.contains(AssistantRole.assistant.instructions) == true)
            return Reply(text: "102")
        }, { turns, _ in
            XCTAssertTrue(turns.first?.text.contains("fact_search") == true)
            return Reply(text: "", calls: [.init(name: "fact_search", arguments: ["query": "билета"])])
        }, { turns, _ in
            XCTAssertEqual(turns.last?.role, "tool")
            XCTAssertTrue(turns.last?.text.contains("716") == true)
            XCTAssertFalse(turns.contains { $0.text == "102" })
            XCTAssertTrue(turns.first?.text.contains(AssistantRole.assistant.instructions) == true)
            return Reply(text: "Нашла билет 716.")
        }])
        let ws = fixture.workspace(engine)
        ws.roles.select(AssistantRole.assistant.id)
        ws.chat.selectedGroup = .facts
        ws.chat.draft = "Какой у меня номер билета?"
        ws.submit()
        try await fixture.wait { !ws.generating }
        XCTAssertEqual(ws.chat.items.last?.text, "Нашла билет 716.")
    }

    func testPrimaryActionNeverHidesSendOrStopForSelectedModel() {
        for direct in [false, true] {
            for selected in [false, true] {
                func action(_ draft: String = "", attachments: Bool = false, busy: Bool = false,
                            enabled: Bool = true) -> ComposerAction {
                    .resolve(busy: busy, draft: draft, attachments: attachments, voiceEnabled: enabled,
                             direct: direct, selected: selected)
                }
                XCTAssertEqual(action(busy: true), .stop)
                XCTAssertEqual(action("ещё", busy: true, enabled: false), .stop)
                XCTAssertEqual(action("Привет"), selected ? .send : .selectModel)
                XCTAssertEqual(action(attachments: true), selected ? .send : .selectModel)
                XCTAssertEqual(action(enabled: false), selected ? .send : .selectModel)
                XCTAssertEqual(action(), direct || selected ? .voice : .selectModel)
            }
        }
    }

    @MainActor func testRolePersistsPerChatDefaultAndExplicitMarkdownOnly() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        try await fixture.withModel()
        let file = fixture.root.appending(path: "AGENTS.md")
        try "Объясняй на примере путешествия.".write(to: file, atomically: true, encoding: .utf8)
        let custom = AssistantRole(id: "custom", name: "Проводник", instructions: try AssistantRole.readMarkdown(file))
        let engine = ScriptedEngine([{ turns, _ in
            XCTAssertTrue(turns.first?.text.contains(custom.instructions) == true)
            XCTAssertFalse(turns.first?.text.contains(AssistantRole.standard.instructions) == true)
            return Reply(text: "Условимся, что мы идём в поход.")
        }, { turns, _ in
            XCTAssertTrue(turns.first?.text.contains(AssistantRole.assistant.instructions) == true)
            XCTAssertFalse(turns.first?.text.contains(custom.instructions) == true)
            return Reply(text: "Конечно.")
        }])
        let ws = fixture.workspace(engine)
        XCTAssertEqual(ws.roles.current, .standard)
        ws.chat.toolsEnabled = false
        try ws.roles.save(custom)
        ws.roles.setDefault(AssistantRole.assistant.id)
        ws.roles.select(custom.id)
        let first = ws.tab.id
        ws.chat.draft = "Приведи пример."
        ws.submit()
        try await fixture.wait { !ws.generating }
        await ws.newChat()
        XCTAssertEqual(ws.roles.current, .assistant)
        ws.chat.send(spokenText: "Привет")
        try await fixture.wait { !ws.generating }
        await ws.select(first)
        XCTAssertEqual(ws.roles.current, custom)
        XCTAssertEqual(fixture.workspace(engine).roles.current, custom)
        try ws.roles.remove(custom.id)
        XCTAssertEqual(ws.roles.current, .assistant)
        try ws.roles.remove(AssistantRole.standard.id)
        XCTAssertTrue(ws.roles.entries.contains(.standard))
        XCTAssertThrowsError(try ws.roles.save(.init(id: "a", name: "  ", instructions: "abc")))
        XCTAssertThrowsError(try ws.roles.save(.init(id: "b", name: "пОмощник", instructions: "abc")))
        XCTAssertThrowsError(try ws.roles.save(.init(id: "c", name: "Title", instructions: "")))
    }

    @MainActor func testDraftOnlySwitchingKeepsFilesAndRoleOffDiskAndReturnsToDefault() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        let ws = fixture.workspace(ScriptedEngine([]))
        let original = ws.tab.id
        ws.roles.select(AssistantRole.assistant.id)
        ws.chat.draft = "Пример"
        ws.chat.attachments = [Attachment(name: "note.txt", text: "заметка")]
        await ws.newChat()
        XCTAssertEqual(ws.roles.current, .standard)
        XCTAssertTrue(ws.conversations.contains { $0.id == original && $0.title.contains("Пример") })
        XCTAssertTrue(fixture.workspace(ScriptedEngine([])).conversations.isEmpty)
        await ws.select(original)
        XCTAssertEqual(ws.roles.current, .assistant)
        XCTAssertEqual(ws.chat.draft, "Пример")
        XCTAssertEqual(ws.chat.attachments.first?.text, "заметка")
        ws.chat.draft = ""
        ws.chat.attachments = []
        await ws.newChat()
        XCTAssertEqual(ws.roles.current, .standard)
        XCTAssertTrue(ws.conversations.isEmpty)
    }
}
