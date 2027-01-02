import XCTest
@testable import NoikosDesktop

final class DesktopExperienceTests: XCTestCase {
    @MainActor func testRolesMergePreservesEditsCustomNameAndDefault() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        var edited = AssistantRole.standard
        edited.instructions = "Будь краток."
        let custom = AssistantRole(id: "mine", name: "редактор", instructions: "Моя роль")
        fixture.defaults.set(try JSONEncoder().encode([edited, AssistantRole.analyst, custom]), forKey: "roles.entries")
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

    @MainActor func testMenuBarIconsRetainTheSameSizeAndDistinctStaticTemplates() throws {
        XCTAssertTrue(try XCTUnwrap(NoikosMark.image).isValid)
        let screenBadge = try XCTUnwrap(MenuBarIcon.badge(for: .idle, alongside: true))
        XCTAssertFalse(screenBadge.isTemplate)
        XCTAssertEqual(screenBadge.size, NSSize(width: 19, height: 19))
        let icons = MenuBarIcon.State.allCases.map { MenuBarIcon.icon($0) }
        XCTAssertTrue(icons.allSatisfy { $0.size == NSSize(width: 19, height: 19) && $0.isTemplate })
        let representations: [Data] = try icons.map { try XCTUnwrap($0.tiffRepresentation) }
        XCTAssertEqual(Set(representations).count, icons.count)
        for state in MenuBarIcon.State.allCases {
            let badge = MenuBarIcon.badge(for: state)
            if state == .approval || state == .muted {
                XCTAssertFalse(try XCTUnwrap(badge).isTemplate)
                XCTAssertEqual(badge?.size, icons.first?.size)
                let shared = try XCTUnwrap(MenuBarIcon.badge(for: state, alongside: true))
                XCTAssertNotEqual(shared.tiffRepresentation, badge?.tiffRepresentation)
            } else {
                XCTAssertNil(badge)
            }
        }
    }

    @MainActor func testMenuBarActivityFramesChangeWithoutAnimatingIdle() throws {
        for state in MenuBarIcon.State.allCases {
            let frames: [Data] = try (0..<12).map { try XCTUnwrap(MenuBarIcon.icon(state, frame: $0).tiffRepresentation) }
            if state.animates {
                XCTAssertGreaterThan(Set(frames).count, 2, String(describing: state))
            } else {
                XCTAssertEqual(Set(frames).count, 1, String(describing: state))
            }
        }
    }

    @MainActor func testExplicitMemorySearchKeepsRoleAndRunsNativeFactLookup() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        try await fixture.withModel()
        try fixture.hub.saveFact(id: nil, text: "Номер билета 716")
        let engine = ScriptedEngine([{ turns, tools in
            XCTAssertTrue(turns.first?.text.contains(AssistantRole.analyst.instructions) == true)
            XCTAssertTrue(tools.contains { $0.name == "fact_search" })
            return Reply(text: "", calls: [.init(name: "fact_search", arguments: ["query": "билета"])])
        }, { turns, _ in
            XCTAssertEqual(turns.last?.role, "tool")
            XCTAssertTrue(turns.last?.text.contains("716") == true)
            XCTAssertTrue(turns.first?.text.contains(AssistantRole.analyst.instructions) == true)
            return Reply(text: "Нашла билет 716.")
        }])
        let ws = fixture.workspace(engine)
        ws.roles.select(AssistantRole.analyst.id)
        ws.chat.selectedGroup = .facts
        ws.chat.draft = "Какой у меня номер билета?"
        ws.submit()
        try await fixture.wait { !ws.generating }
        XCTAssertEqual(ws.chat.items.last?.text, "Нашла билет 716.")
    }

    @MainActor func testFifthMemoryLookupWaitsAndApprovalResumesTheBatch() async throws {
        for accept in [true, false] {
            let fixture = try ChatFixture()
            defer { fixture.close() }
            try await fixture.withModel()
            let calls = (1...6).map { ToolCall(name: "fact_search", arguments: ["query": "Раздел \($0)"]) }
            let chat = fixture.session(ScriptedEngine([
                { _, _ in Reply(text: "", calls: Array(calls.prefix(2))) },
                { _, _ in Reply(text: "", calls: Array(calls.dropFirst(2))) },
                { messages, _ in
                    XCTAssertEqual(messages.compactMap(\.callID), calls.map(\.id))
                    return Reply(text: "Поиск завершён.")
                }
            ]))
            defer { chat.stop() }
            chat.selectedGroup = .facts
            chat.draft = "Найди разделы."
            chat.send()
            try await fixture.wait { chat.approval != nil || !chat.busy }
            XCTAssertTrue(try XCTUnwrap(chat.approval).detail.contains("Раздел 5"))
            XCTAssertEqual(chat.items.last?.toolTurns.flatMap(\.calls).map(\.id), Array(calls.prefix(4)).map(\.id))

            if accept { chat.answer(true) } else { chat.stop() }
            try await fixture.wait { chat.approval != nil || !chat.busy }
            XCTAssertNil(chat.approval)
            XCTAssertEqual(chat.items.last?.toolTurns.flatMap(\.calls).count, accept ? 6 : 4)
            if accept {
                XCTAssertEqual(chat.items.last?.text, "Поиск завершён.")
            } else {
                XCTAssertEqual(chat.items.last?.interruption, .approvalNotGranted)
                XCTAssertEqual(chat.items.last?.problem, ChatItem.Interruption.stopped.continuationNotice)
            }
        }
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
            XCTAssertTrue(turns.first?.text.contains(AssistantRole.analyst.instructions) == true)
            XCTAssertFalse(turns.first?.text.contains(custom.instructions) == true)
            return Reply(text: "Конечно.")
        }])
        let ws = fixture.workspace(engine)
        XCTAssertEqual(ws.roles.current, .standard)
        ws.chat.toolsEnabled = false
        try ws.roles.save(custom)
        ws.roles.setDefault(AssistantRole.analyst.id)
        ws.roles.select(custom.id)
        let first = ws.tab.id
        ws.chat.draft = "Приведи пример."
        ws.submit()
        try await fixture.wait { !ws.generating }
        await ws.newChat()
        XCTAssertEqual(ws.roles.current, .analyst)
        ws.chat.send(spokenText: "Привет")
        try await fixture.wait { !ws.generating }
        await ws.select(first)
        XCTAssertEqual(ws.roles.current, custom)
        XCTAssertEqual(fixture.workspace(engine).roles.current, custom)
        try ws.roles.remove(custom.id)
        XCTAssertEqual(ws.roles.current, .analyst)
        try ws.roles.remove(AssistantRole.standard.id)
        XCTAssertTrue(ws.roles.entries.contains(.standard))
        XCTAssertThrowsError(try ws.roles.save(.init(id: "a", name: "  ", instructions: "abc")))
        XCTAssertThrowsError(try ws.roles.save(.init(id: "b", name: "пОмощник", instructions: "abc")))
        XCTAssertThrowsError(try ws.roles.save(.init(id: "c", name: "Title", instructions: "")))
    }

    @MainActor func testFolderAloneSurvivesNavigationAsADraft() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        let chats = fixture.workspace(ScriptedEngine([]))
        let id = chats.tab.id
        chats.chat.selectFolder(.local)
        await chats.newChat()
        XCTAssertNil(chats.chat.chatFolder)
        XCTAssertTrue(chats.conversations.contains { $0.id == id && $0.title.contains(DocumentSource.local.displayName) })
        await chats.select(id)
        XCTAssertEqual(chats.chat.chatFolder?.id, DocumentSource.localID)
        chats.chat.updateFolder(nil)
        await chats.newChat()
        XCTAssertFalse(chats.conversations.contains { $0.id == id })
    }

    @MainActor func testDraftOnlySwitchingKeepsFilesAndRoleOffDiskAndReturnsToDefault() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        let ws = fixture.workspace(ScriptedEngine([]))
        let original = ws.tab.id
        ws.roles.select(AssistantRole.analyst.id)
        ws.chat.draft = "Пример"
        ws.chat.attachments = [Attachment(name: "note.txt", text: "заметка")]
        await ws.newChat()
        XCTAssertEqual(ws.roles.current, .standard)
        XCTAssertTrue(ws.conversations.contains { $0.id == original && $0.title.contains("Пример") })
        XCTAssertTrue(fixture.workspace(ScriptedEngine([])).conversations.isEmpty)
        await ws.select(original)
        XCTAssertEqual(ws.roles.current, .analyst)
        XCTAssertEqual(ws.chat.draft, "Пример")
        XCTAssertEqual(ws.chat.attachments.first?.text, "заметка")
        ws.chat.draft = ""
        ws.chat.attachments = []
        await ws.newChat()
        XCTAssertEqual(ws.roles.current, .standard)
        XCTAssertTrue(ws.conversations.isEmpty)
    }
}
