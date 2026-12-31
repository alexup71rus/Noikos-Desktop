import XCTest
@testable import NoikosDesktop

@MainActor
final class VoiceSourcesTests: XCTestCase {
    func testFastVoiceSearchRunsAndTheNextTypedSearchRequiresApproval() async throws {
        let voiceQuery = "local trail markers"
        let typedQuery = "opening hours"
        var searches: [String] = []
        let fixture = try ChatFixture(webSearch: { query, provider, _ in
            searches.append(query)
            return try toolJSON(["provider": provider.rawValue, "results": [
                ["url": "https://example.invalid/trail", "title": "Trail guide", "snippet": "Blue markers"]
            ]])
        })
        defer { fixture.close() }
        try await fixture.withModel()
        fixture.hub.webEnabled = true
        let chat = fixture.session(ScriptedEngine([
            { _, tools in
                XCTAssertEqual(tools.map(\.name), ["web_search"])
                return Reply(text: "", calls: [.init(name: "web_search", arguments: ["query": voiceQuery])])
            },
            { messages, _ in
                let evidence = try XCTUnwrap(messages.last { $0.role == "tool" })
                XCTAssertTrue(evidence.text.contains("Blue markers"))
                return Reply(text: "Follow the blue markers.")
            },
            { _, tools in
                XCTAssertEqual(tools.map(\.name), ["web_search"])
                return Reply(text: "", calls: [.init(name: "web_search", arguments: ["query": typedQuery])])
            },
            { _, _ in Reply(text: "The search is complete.") }
        ]))
        defer { chat.stop() }
        chat.selectedGroup = .web
        chat.draft = typedQuery

        chat.send(spokenText: voiceQuery, fastVoice: true, voiceSources: VoiceSources())
        try await fixture.wait { chat.approval != nil || !chat.busy }
        guard chat.approval == nil else { return XCTFail("Fast voice search requested approval") }
        XCTAssertEqual(searches, [voiceQuery])
        XCTAssertEqual(chat.items.last?.text, "Follow the blue markers.")
        XCTAssertEqual(chat.items.last?.sources.first?.url.absoluteString, "https://example.invalid/trail")
        XCTAssertEqual(chat.draft, typedQuery)
        XCTAssertEqual(chat.selectedGroup, .web)

        chat.send()
        try await fixture.wait { chat.approval != nil || !chat.busy }
        XCTAssertTrue(try XCTUnwrap(chat.approval).detail.contains(typedQuery))
        XCTAssertEqual(searches, [voiceQuery])
        chat.answer(true)
        try await fixture.wait { !chat.busy }
        XCTAssertEqual(searches, [voiceQuery, typedQuery])
        XCTAssertEqual(chat.items.last?.text, "The search is complete.")
    }

    func testVoiceRejectsUnlistedWritesWithoutWaitingForApproval() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        try await fixture.withModel()
        let chat = fixture.session(ScriptedEngine([
            { _, tools in
                XCTAssertFalse(tools.contains { $0.name == "fact_add" || $0.name == "mcp_call" })
                return Reply(text: "", calls: [.init(name: "fact_add", arguments: ["text": "Forbidden"])])
            },
            { _, _ in Reply(text: "Запись недоступна.") }
        ]))
        defer { chat.stop() }
        var sources = VoiceSources()
        sources.memory = true
        sources.skills = true
        chat.send(spokenText: "Запиши в память", voiceSources: sources)
        try await fixture.wait { chat.approval != nil || !chat.busy }
        XCTAssertNil(chat.approval)
        XCTAssertFalse(chat.busy)
        XCTAssertTrue(fixture.hub.facts.isEmpty)
    }

    func testVoiceToolMenuRespectsSourceOptionsAndMasterSwitch() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        try await fixture.withModel()
        _ = try fixture.skills.save(SkillDraft(title: "Fixture skill", summary: "Test only", instructions: "Be brief."))
        let mcp = fixture.hub.mcp
        try mcp.update(id: nil, name: "Fixture server", address: "http://127.0.0.1:1/mcp", token: nil)
        mcp.setEnabled(true, id: try XCTUnwrap(mcp.servers.first?.id))

        // Only the archive catalog is needed to exercise source selection.
        let archive = KiwixArchive(id: UUID(), book: nil, title: "Fixture archive", size: 1, indexed: true, enabled: true)
        let kiwixDirectory = fixture.root.appending(path: "Kiwix", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: kiwixDirectory, withIntermediateDirectories: false)
        try Data([0]).write(to: kiwixDirectory.appending(path: archive.id.uuidString + ".zim"))
        fixture.defaults.set(try JSONEncoder().encode([archive]), forKey: "kiwix.archives")
        let kiwix = KiwixStore(directory: kiwixDirectory, defaults: fixture.defaults)
        let hub = ToolHub(defaults: fixture.defaults, kiwix: kiwix, mcp: mcp,
                          documentDirectory: fixture.root.appending(path: "Library"), hasSecret: { _ in false },
                          webSearch: { _, _, _ in throw NoikosError("Unexpected web search") },
                          webRead: { _ in throw NoikosError("Unexpected web read") })
        hub.webEnabled = true
        XCTAssertTrue(hub.specs().contains { $0.name == "mcp_list" })
        let engine = ScriptedEngine([
            { _, tools in
                XCTAssertEqual(Set(tools.map(\.name)), ["web_search", "kiwix_search"])
                return Reply(text: "Default sources")
            },
            { _, tools in
                XCTAssertEqual(Set(tools.map(\.name)), ["web_search", "kiwix_search"])
                return Reply(text: "Original sources")
            },
            { _, tools in
                XCTAssertEqual(Set(tools.map(\.name)), ["fact_search", "library_list", "library_read", "library_search",
                                                        SkillLibrary.activationName, SkillLibrary.listingName])
                return Reply(text: "Selected sources")
            },
            { _, tools in
                XCTAssertEqual(tools.map(\.name), ["web_search"])
                return Reply(text: "Typed with web")
            },
            { _, tools in
                XCTAssertTrue(tools.isEmpty)
                return Reply(text: "Tools off")
            }
        ])
        func session() -> ChatSession {
            ChatSession(catalog: fixture.models, skills: fixture.skills, hub: hub, engine: engine,
                        defaults: fixture.defaults)
        }
        let chat = session()
        defer { chat.stop() }

        chat.send(spokenText: "Hello", voiceSources: VoiceSources())
        try await fixture.wait { !chat.busy }
        XCTAssertEqual(chat.items.last?.text, "Default sources")

        hub.webEnabled = false
        chat.send(spokenText: "Hello again", voiceSources: VoiceSources())
        try await fixture.wait { !chat.busy }
        XCTAssertEqual(chat.items.last?.text, "Original sources")

        hub.webEnabled = true
        var sources = VoiceSources()
        sources.web = false
        sources.knowledge = false
        sources.memory = true
        sources.documents = true
        sources.skills = true
        let selected = session()
        selected.send(spokenText: "Use selected sources", voiceSources: sources)
        try await fixture.wait { !selected.busy }
        XCTAssertEqual(selected.items.last?.text, "Selected sources")

        let typed = session()
        typed.selectedGroup = .web
        typed.draft = "Use the typed web source"
        typed.send()
        try await fixture.wait { !typed.busy }
        XCTAssertEqual(typed.items.last?.text, "Typed with web")

        typed.toolsEnabled = false
        let disabled = session()
        disabled.send(spokenText: "Answer from model knowledge", voiceSources: sources)
        try await fixture.wait { !disabled.busy }
        XCTAssertEqual(disabled.items.last?.text, "Tools off")
    }

    func testOptedInVoiceCanReadAFactAndAnImportedDocument() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        try await fixture.withModel()
        let fact = "Train ticket 716"
        let passage = "Board at platform four."
        try fixture.hub.saveFact(id: nil, text: fact)
        let file = fixture.root.appending(path: "departure.txt")
        try passage.write(to: file, atomically: true, encoding: .utf8)
        try await fixture.hub.documents.add([file], kind: .file)
        let chat = fixture.session(ScriptedEngine([
            { _, tools in
                XCTAssertEqual(Set(tools.filter(ToolGroup.facts.includes).map(\.name)), ["fact_search"])
                XCTAssertTrue(tools.contains { $0.name == "library_search" })
                return Reply(text: "", calls: [
                    .init(name: "fact_search", arguments: ["query": "Train ticket"]),
                    .init(name: "library_search", arguments: ["query": "platform"])
                ])
            },
            { messages, _ in
                let evidence = messages.suffix(2)
                XCTAssertEqual(evidence.map(\.role), ["tool", "tool"])
                XCTAssertTrue(evidence.first?.text.contains(fact) == true)
                XCTAssertTrue(evidence.last?.text.contains(passage) == true)
                return Reply(text: "Ticket 716, platform four.")
            }
        ]))
        defer { chat.stop() }
        var sources = VoiceSources()
        sources.memory = true
        sources.documents = true
        var seen: [VoiceCue] = []
        let observation = chat.voiceLookup.sink { notice in
            if case .started(let cue) = notice.event { seen.append(cue) }
        }
        defer { observation.cancel() }

        chat.send(spokenText: "Where do I board the train?", voiceSources: sources)
        try await fixture.wait { chat.approval != nil || !chat.busy }
        XCTAssertNil(chat.approval)
        XCTAssertEqual(chat.items.last?.text, "Ticket 716, platform four.")
        XCTAssertEqual(seen, [.memory, .documents])
        XCTAssertEqual(fixture.hub.facts.map(\.text), [fact])
    }
}

extension VoiceSourcesTests {
    func testInvalidWebLookupNeverSignalsProgress() async throws {
        let data = try ChatFixture(webSearch: { _, _, _ in
            XCTFail("Unexpected web search")
            return ""
        })
        defer { data.close() }
        data.hub.webEnabled = true
        for call in [ToolCall(name: "web_search", arguments: ["query": "https://example.invalid/path"]),
                     ToolCall(name: "web_read", arguments: ["url": "https://other.invalid"])] {
            do {
                _ = try await data.hub.execute(call, question: "https://example.invalid") {
                    XCTFail("An invalid lookup shouldn't start")
                }
                XCTFail("Expected invalid request to be rejected")
            } catch { }
        }
        for name in ["activate_skill", "list_skills", "mcp_call", "fact_add", "tool_search"] {
            XCTAssertNil(VoiceCue(tool: name))
        }
    }
}
