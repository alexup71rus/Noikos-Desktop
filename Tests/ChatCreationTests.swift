import Foundation
import XCTest
@testable import NoikosDesktop

final class ChatCreationTests: XCTestCase {
    @MainActor
    func testChatCanReviseCardWithoutResendingSourceToLaterTurns() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        try await fixture.withModel()
        let html = "<output>План А</output>"
        let engine = ScriptedEngine([
            { _, tools in
                XCTAssertTrue(tools.contains { $0.name == "create_chat_creation" })
                XCTAssertFalse(tools.contains { $0.name == "read_chat_creation" })
                return Reply(text: "", calls: [.init(name: "create_chat_creation",
                    arguments: ["title": "Список", "kind": "html", "content": html])])
            },
            { _, _ in Reply(text: "Готово.") },
            { messages, tools in
                XCTAssertTrue(tools.contains { $0.name == "read_chat_creation" })
                XCTAssertTrue(messages.contains { $0.text.contains("Список") })
                XCTAssertFalse(messages.contains { $0.text.contains(html) || !$0.calls.isEmpty })
                return Reply(text: "", calls: [.init(name: "read_chat_creation", arguments: [:])])
            },
            { messages, _ in
                XCTAssertTrue(messages.last?.text.contains(html) == true)
                return Reply(text: "", calls: [.init(name: "edit_chat_creation",
                    arguments: ["find": "План А", "replace": "План Б"])])
            },
            { _, _ in Reply(text: "Исправлено.") }
        ])
        let chat = fixture.session(engine)
        defer { chat.stop() }
        chat.toolsEnabled = true
        for question in ["Сделай карточку", "Измени план"] {
            chat.draft = question
            chat.send()
            try await fixture.wait { !chat.busy }
        }
        let original = try XCTUnwrap(chat.items[1].creations?.first)
        let updated = try XCTUnwrap(chat.latestCreation)
        XCTAssertEqual(updated.id, original.id)
        XCTAssertNotEqual(updated.revision, original.revision)
        XCTAssertEqual(original.content, html)
        XCTAssertEqual(updated.content, "<output>План Б</output>")
        XCTAssertTrue(fixture.skills.savedCards.cards.isEmpty)
        try fixture.skills.savedCards.save(updated)
        XCTAssertEqual(try fixture.skills.savedCards.open(original.id), updated)
        chat.prepareContext(for: RemoteProfile())
        XCTAssertNil(chat.latestCreation)
        XCTAssertEqual(chat.creationTools.map(\.name), ["create_chat_creation"])
        chat.prepareContext(for: nil)
        XCTAssertNil(chat.latestCreation)
        XCTAssertEqual(chat.items[1].creations?.first?.content, html)
    }

    @MainActor func testLFMSeesOnlyTheLastCreationReceiptUntilItReadsTheSource() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        let path = fixture.root.appending(path: "Local.gguf")
        try modelFixture(strings: ["general.architecture": "lfm3", "general.name": "LFM3"],
                         integers: ["lfm3.context_length": 8192]).write(to: path)
        try await fixture.models.importModel(path)
        try await fixture.wait { !fixture.models.checkingModel }
        XCTAssertEqual(fixture.models.current?.family, .lfm3)
        let engine = ScriptedEngine([
            { _, _ in Reply(text: "", calls: [.init(name: "create_chat_creation", arguments: [
                "kind": "html", "title": "Расписание", "content": "<output>10:30</output>"
            ])]) },
            { _, _ in Reply(text: "Готово.") },
            { messages, tools in
                XCTAssertFalse(tools.contains { $0.name == "edit_chat_creation" })
                XCTAssertEqual(messages.flatMap(\.calls).map(\.name), ["create_chat_creation"])
                XCTAssertFalse(messages.contains { $0.text.contains("10:30") })
                XCTAssertNil(messages.flatMap(\.calls).first?.arguments["content"])
                return Reply(text: "", calls: [.init(name: "read_chat_creation", arguments: [:])])
            },
            { messages, tools in
                XCTAssertTrue(tools.contains { $0.name == "edit_chat_creation" })
                XCTAssertTrue(messages.last?.text.contains("<output>10:30</output>") == true)
                return Reply(text: "", calls: [.init(name: "edit_chat_creation", arguments: ["find": "10:30", "replace": "11:30"])])
            },
            { _, _ in Reply(text: "Первое изменение.") },
            { messages, tools in
                let names = Set(tools.map(\.name))
                XCTAssertTrue(names.contains("read_chat_creation"))
                XCTAssertFalse(names.contains("edit_chat_creation"))
                let calls = messages.flatMap(\.calls)
                XCTAssertEqual(calls.count, 1)
                XCTAssertTrue(calls.allSatisfy { names.contains($0.name) })
                XCTAssertEqual(Set(try XCTUnwrap(calls.first).arguments.keys), ["kind", "title"])
                XCTAssertFalse(messages.contains { $0.text.contains("<output>") })
                return Reply(text: "", calls: [.init(name: "read_chat_creation", arguments: [:])])
            },
            { messages, _ in
                XCTAssertTrue(messages.last?.text.contains("<output>11:30</output>") == true)
                return Reply(text: "", calls: [.init(name: "edit_chat_creation", arguments: ["find": "11:30", "replace": "12:30"])])
            },
            { _, _ in Reply(text: "Второе изменение.") }
        ])
        let chat = fixture.session(engine)
        defer { chat.stop() }
        chat.toolsEnabled = true
        for question in ["Сделай расписание.", "На час позже.", "Ещё на час."] {
            chat.draft = question
            chat.send()
            try await fixture.wait { !chat.busy }
        }
        XCTAssertEqual(chat.latestCreation?.content, "<output>12:30</output>")
        XCTAssertEqual(chat.items.last?.toolTurns.flatMap(\.calls).map(\.name), ["read_chat_creation", "edit_chat_creation"])
    }

    private let create = "create_chat_creation"
    private let read = "read_chat_creation"
    private let edit = "edit_chat_creation"

    func testToolsStayScopedAndReadDoesNotCreateAnotherResult() throws {
        XCTAssertEqual(ChatCreation.tools(hasPrevious: false).map(\.name), [create])
        let tools = ChatCreation.tools(hasPrevious: true)
        XCTAssertEqual(tools.map(\.name), [create, read, edit])
        for tool in tools {
            XCTAssertTrue(ChatCreation.handles(tool.name))
            XCTAssertNoThrow(try SkillSchema.check(tool.schema))
        }
        XCTAssertFalse(ChatCreation.handles("save_chat_creation"))
        XCTAssertThrowsError(try ChatCreation.perform(ToolCall(name: read, arguments: [:]), previous: nil))
        XCTAssertThrowsError(try ChatCreation.perform(ToolCall(name: edit, arguments: ["find": "a", "replace": "b"]), previous: nil))

        let source = "# Маршрут\nМесто сбора: Ольха"
        let rendered = try ChatCreation.perform(ToolCall(name: create, arguments: [
            "kind": "markdown", "title": " Маршрут ", "content": source
        ]), previous: nil)
        let document = try XCTUnwrap(rendered.creation)
        XCTAssertEqual(document.title, "Маршрут")
        XCTAssertNil(document.artifact)
        XCTAssertFalse(rendered.result.contains(source))

        let retrieval = try ChatCreation.perform(ToolCall(name: read, arguments: [:]), previous: document)
        XCTAssertNil(retrieval.creation)
        XCTAssertTrue(retrieval.result.hasSuffix(source))
        let duplicate = try ChatCreation.perform(ToolCall(name: create, arguments: [
            "kind": "markdown", "title": "Маршрут", "content": source
        ]), previous: document)
        XCTAssertNil(duplicate.creation)
    }

    func testFullReplacementKeepsTheSameCardOnlyForTheSameKindAndTitle() throws {
        let original = try make(.html, content: "<output>План А</output>")
        func createNext(_ title: String, kind: String = "html") throws -> ChatCreation {
            let call = ToolCall(name: create, arguments: [
                "kind": kind, "title": title, "content": "<output>План Б</output>"
            ])
            return try XCTUnwrap(ChatCreation.perform(call, previous: original).creation)
        }
        let updated = try createNext(original.title)
        XCTAssertEqual(updated.id, original.id)
        XCTAssertNotEqual(updated.revision, original.revision)
        XCTAssertEqual(updated.standaloneID, original.standaloneID)
        XCTAssertEqual(original.content, "<output>План А</output>")
        XCTAssertNotEqual(try createNext(original.title, kind: "markdown").id, original.id)
        XCTAssertNotEqual(try createNext(original.title + " 2").id, original.id)
    }

    func testEditReusesLogicalIdentityAndRequiresOneExactMatch() throws {
        let before = try make(.markdown, content: "Лодки 4800 ₽\nПироги 2400 ₽\nЗалог 2400 ₽")
        XCTAssertThrowsError(try change(before, find: "2400", replace: "2500"))
        XCTAssertThrowsError(try change(before, find: "5000", replace: "0"))
        let overlapping = try make(.markdown, content: "aaaa")
        XCTAssertThrowsError(try change(overlapping, find: "aaa", replace: "b"))

        let updated = try XCTUnwrap(change(before, find: "Пироги 2400", replace: "Пироги 2500", title: "Новая смета"))
        XCTAssertEqual(updated.id, before.id)
        XCTAssertNotEqual(updated.revision, before.revision)
        XCTAssertEqual(updated.title, "Новая смета")
        XCTAssertEqual(updated.kind, .markdown)
        XCTAssertEqual(updated.content, "Лодки 4800 ₽\nПироги 2500 ₽\nЗалог 2400 ₽")
        XCTAssertNil(try change(updated, find: "Пироги 2500", replace: "Пироги 2500"))
    }

    func testHTMLGetsPolicyBeforeUserMarkupAndStableArtifactIdentity() throws {
        let markup = #"<button onclick="this.textContent='Готово'">Кнопка</button>"#
        let first = try make(.html, content: markup)
        let artifact = try XCTUnwrap(first.artifact)
        XCTAssertEqual(artifact.id, first.revision)
        let policy = try XCTUnwrap(artifact.html.range(of: "Content-Security-Policy"))
        let suppliedMarkup = try XCTUnwrap(artifact.html.range(of: markup))
        XCTAssertLessThan(policy.lowerBound, suppliedMarkup.lowerBound)
        XCTAssertTrue(artifact.html.contains("connect-src 'none'; form-action 'none'; base-uri 'none'; frame-src 'none'"))

        let decoded = try JSONDecoder().decode(ChatCreation.self, from: JSONEncoder().encode(first))
        XCTAssertEqual(decoded, first)
        XCTAssertEqual(decoded.artifact?.id, artifact.id)
        let revised = try XCTUnwrap(change(first, find: ">Кнопка<", replace: ">Нажать<"))
        XCTAssertEqual(revised.id, first.id)
        XCTAssertNotEqual(revised.artifact?.id, artifact.id)
        let oversized = ToolCall(name: create, arguments: [
            "kind": "html", "title": "Карточка", "content": String(repeating: "я", count: 8_000)
        ])
        XCTAssertThrowsError(try ChatCreation.perform(oversized, previous: nil))
    }

    @MainActor
    func testLibraryPersistsExplicitSavesUpdatesAndDeletes() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = ChatCreationLibrary(root: root)
        let card = try make(.html, content: "<p>Кварц</p>")
        let document = try make(.markdown, content: "# Заметка")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        XCTAssertTrue(library.cards.isEmpty)
        XCTAssertThrowsError(try library.save(document))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))

        try library.save(card)
        XCTAssertEqual(library.cards, [card])
        let reopened = ChatCreationLibrary(root: root)
        XCTAssertEqual(reopened.cards, [card])
        XCTAssertEqual(try reopened.open(card.id), card)

        let updated = try XCTUnwrap(change(card, find: "Кварц", replace: "Ольха"))
        try library.save(updated)
        try reopened.reload()
        XCTAssertEqual(reopened.cards, [updated])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 1)
        XCTAssertEqual(try reopened.open(card.id).artifact?.id, updated.revision)

        try reopened.delete(card.id)
        XCTAssertTrue(reopened.cards.isEmpty)
        XCTAssertTrue(ChatCreationLibrary(root: root).cards.isEmpty)
        XCTAssertThrowsError(try reopened.open(card.id))
    }

    private func make(_ kind: ChatCreation.Kind, content: String) throws -> ChatCreation {
        let tool = ToolCall(name: create, arguments: ["kind": kind.rawValue, "title": "Черновик", "content": content])
        return try XCTUnwrap(ChatCreation.perform(tool, previous: nil).creation)
    }

    private func change(_ previous: ChatCreation, find: String, replace: String, title: String? = nil) throws -> ChatCreation? {
        var arguments = ["find": find, "replace": replace]
        arguments["title"] = title
        return try ChatCreation.perform(ToolCall(name: edit, arguments: arguments), previous: previous).creation
    }
}
