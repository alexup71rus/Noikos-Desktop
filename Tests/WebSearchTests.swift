import XCTest
#if canImport(NoikosSearchKit)
import NoikosSearchKit
#endif
@testable import NoikosDesktop

final class WebSearchTests: XCTestCase {
    @MainActor func testProjectFolderAndLinkFailureMatchTheRecordedMenu() async throws {
        let address = "https://github.com/alexup71rus/Noikos"
        let data = try ChatFixture(webRead: { url in
            XCTAssertEqual(url.absoluteString, address)
            throw WebArticle.AddressError.synthetic
        })
        defer { data.close() }
        try await data.withModel()
        data.hub.webEnabled = true
        let folder = data.root.appending(path: "DemoProject")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "Shared fixture".write(to: folder.appending(path: "README.md"), atomically: true, encoding: .utf8)
        try await data.hub.documents.add([folder], kind: .folder)
        let id = try XCTUnwrap(data.hub.documents.sources.first { !$0.isLocal }?.id)
        let engine = ScriptedEngine([
            { turns, tools in
                let prompt = try XCTUnwrap(turns.first?.text)
                XCTAssertTrue(prompt.contains("Noikos для macOS"))
                XCTAssertTrue(prompt.contains("на этом Mac"))
                XCTAssertTrue(prompt.contains(ChatDefaults.current.guidance.linkReader))
                XCTAssertTrue(prompt.contains(ChatDefaults.current.guidance.sharedProjects))
                XCTAssertFalse(tools.contains { $0.name == "web_read" })
                XCTAssertTrue(tools.contains { $0.name == "library_list" })
                return Reply(text: "", calls: [ToolCall(name: "library_list", arguments: [:])])
            },
            { turns, _ in
                XCTAssertTrue(turns.last?.text.contains("DemoProject") == true)
                return Reply(text: "", calls: [ToolCall(name: "library_list", arguments: ["path": id])])
            },
            { turns, _ in
                XCTAssertTrue(turns.last?.text.contains("README.md") == true)
                return Reply(text: "", calls: [ToolCall(name: "library_read", arguments: ["path": id + "/README.md"])])
            },
            { turns, _ in
                XCTAssertTrue(turns.last?.text.contains("Shared fixture") == true)
                return Reply(text: "Готово.")
            },
            { turns, tools in
                XCTAssertFalse(turns[0].text.contains(ChatDefaults.current.guidance.linkReader))
                XCTAssertTrue(tools.contains { $0.name == "web_read" })
                return Reply(text: "", calls: [ToolCall(name: "web_read", arguments: ["url": address])])
            },
            { turns, _ in
                XCTAssertTrue(turns.last?.text.contains("VPN") == true)
                XCTAssertTrue(turns.last?.text.contains("next_step") == true)
                return Reply(text: "Сбой чтения.")
            }
        ])
        let chat = data.session(engine)
        chat.draft = "Проверь проект DemoProject в общей папке."
        chat.send()
        try await data.wait { !chat.busy }
        XCTAssertEqual(chat.items.last?.text, "Готово.")
        XCTAssertEqual(chat.items.last?.guidanceByStep?.first?.awaitsLink, true)
        chat.draft = "Изучи \(address)"
        chat.send()
        try await data.wait { chat.approval != nil || !chat.busy }
        XCTAssertNotNil(chat.approval)
        chat.answer(true)
        try await data.wait { !chat.busy }
        let answer = try XCTUnwrap(chat.items.last)
        XCTAssertEqual(answer.activities.last?.result, WebArticle.AddressError.synthetic.localizedDescription)
        XCTAssertEqual(answer.activities.last?.failed, true)
        XCTAssertTrue(answer.toolNamesByStep?.first?.contains("web_read") == true)
        XCTAssertTrue(answer.sources.isEmpty)
        XCTAssertEqual(answer.text, "Сбой чтения.")
    }

#if canImport(NoikosSearchKit)
    @MainActor func testLocalModelSearchReturnsOfflineSourcesWithoutOutboundApproval() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        data.hub.webEnabled = true
        data.hub.webSearchProvider = .noikos
        let url = "https://example.org/stars"
        _ = try await PublicTools.localSearch(data.hub.searchDatabase, request: [
            "op": "add", "url": url, "title": "Небо", "text": "Полярная звезда входит в Малую Медведицу.",
            "updated_at": 946684800
        ])
        let chat = data.session(ScriptedEngine([
            { _, _ in Reply(text: "", calls: [ToolCall(name: "web_search", arguments: ["query": "полярная звезда"])]) },
            { turns, _ in
                XCTAssertTrue(turns.contains { $0.role == "tool" && $0.text.contains("Малую Медведицу") &&
                    $0.text.contains("Копия от 2000-01-01") })
                return Reply(text: "Готово.")
            }
        ]))
        chat.selectedGroup = .web
        chat.draft = "Найди сведения о Полярной звезде"
        chat.send()
        try await data.wait { chat.approval != nil || !chat.busy }
        XCTAssertNil(chat.approval)
        XCTAssertEqual(chat.items.last?.sources.first?.url.absoluteString, url)
        XCTAssertEqual(chat.items.last?.sources.first?.savedDate, "2000-01-01")
        XCTAssertNil(chat.items.last?.sources.first?.published)
        XCTAssertEqual(chat.items.last?.activities.first?.search?.provider, "Noikos Search")
    }

    @MainActor func testStoppedRefreshSurvivesReopeningAndPreservesOfflineCopy() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let database = folder.appendingPathComponent("search.sqlite3")
        defer { try? FileManager.default.removeItem(at: folder) }
        // Reserved domain. No network request can leave this test.
        let url = "https://archive.test/article"
        _ = try await PublicTools.localSearch(database, request: [
            "op": "add", "url": url, "title": "Справка", "text": "Сохранённая копия"
        ])
        let stop = Progress(totalUnitCount: 1)
        stop.cancel()
        let paused = try await NoikosSearchCore.run(database, ["op": "refresh"], progress: stop)
        XCTAssertEqual(paused["cancelled"] as? Bool, true)
        let status = try await PublicTools.localSearch(database, request: ["op": "refresh_status"])
        XCTAssertEqual(status["pending"] as? Int, 1)
        let resumed = try await PublicTools.localSearch(database, request: ["op": "refresh", "limit": 1])
        XCTAssertEqual(resumed["resumed"] as? Bool, true)
        XCTAssertEqual(resumed["failures"] as? Int, 1)
        XCTAssertEqual(resumed["pending"] as? Int, 0)
        let saved = try await PublicTools.localSearch(database, request: ["op": "get", "url": url])
        XCTAssertEqual(saved["text"] as? String, "Сохранённая копия")
    }

    @MainActor func testOfflineSearchAndReadNeverUseTheNetwork() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let database = folder.appendingPathComponent("search.sqlite3")
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: folder)
            store.removePersistentDomain(forName: suite)
        }
        let hub = ToolHub(defaults: store, searchDatabase: database, hasSecret: { _ in false },
                          webSearch: { _, _, _ in XCTFail("Unexpected online search"); return "" },
                          webRead: { _ in XCTFail("Unexpected page download"); throw NoikosError("Test") })
        hub.webEnabled = true
        hub.webSearchProvider = .noikos
        XCTAssertEqual(ToolHub(defaults: store, searchDatabase: database).webSearchProvider, .noikos)
        XCTAssertTrue(hub.specs().first { $0.name == "web_search" }?.summary.contains("локальным") == true)
        let url = "https://example.org/help"
        _ = try await PublicTools.localSearch(database, request: [
            "op": "add", "url": url, "title": "Справка", "text": "Создайте резервную копию чатов.",
            "updated_at": 946684800
        ])
        let result = try await hub.execute(ToolCall(name: "web_search", arguments: ["query": "резервные копии чата"]))
        XCTAssertTrue(result.contains(url) && result.contains("Создайте") && result.contains("Noikos Search"))
        let question = "Прочитай без интернета \(url)"
        XCTAssertTrue(ArticleLinks(question).forbidsReading)
        XCTAssertEqual(ArticleLinks(question, offline: true).direct?.absoluteString, url)
        XCTAssertTrue(ArticleLinks("Без интернета, не открывай \(url)", offline: true).forbidsReading)
        let read = try await hub.execute(ToolCall(name: "web_read", arguments: ["url": url]), question: question)
        XCTAssertTrue(read.contains("Создайте") && read.contains("Noikos Search"))
        XCTAssertEqual(try SearchEvidence.web(read).pages.first?.savedDate, "2000-01-01")
        let missing = "https://example.org/missing"
        do {
            _ = try await hub.execute(ToolCall(name: "web_read", arguments: ["url": missing]), question: missing)
            XCTFail("Missing offline page should fail")
        } catch { XCTAssertTrue(error.localizedDescription.contains("индексе")) }
    }
#endif

    @MainActor func testSearchSurvivesOutputLimitAndReopeningWithoutRepeatingTheLookup() async throws {
        let data = try ChatFixture(webSearch: { _, provider, _ in
            try toolJSON(["provider": provider.rawValue, "results": [
                ["url": "https://example.org/hours", "title": "Музей", "snippet": "Вход в 17 часов"]
            ]])
        })
        defer { data.close() }
        try await data.withModel()
        data.hub.webEnabled = true
        let engine = ScriptedEngine([
            { _, _ in Reply(text: "", calls: [ToolCall(id: "hours", name: "web_search", arguments: ["query": "музей"])]) },
            { _, _ in throw LocalEngineError.outputLimitReached },
            { turns, _ in
                XCTAssertEqual(turns.flatMap(\.calls).map(\.id), ["hours"])
                XCTAssertEqual(turns.compactMap(\.callID), ["hours"])
                XCTAssertTrue(turns.contains { $0.role == "tool" && $0.text.contains("Вход в 17 часов") })
                return Reply(text: "В 17 часов.")
            }
        ])
        let chat = data.session(engine)
        chat.selectedGroup = .web
        chat.draft = "Найди расписание музея"
        chat.send()
        try await data.wait { chat.approval != nil || !chat.busy }
        XCTAssertNotNil(chat.approval)
        chat.answer(true)
        try await data.wait { !chat.busy }
        await chat.saveForBackground()
        let reopened = data.session(engine)
        XCTAssertEqual(reopened.items.last?.interruption, .outputLimit)
        var cancelled = reopened.items
        cancelled[1].interruption = .stopped
        XCTAssertFalse(reopened.memory.historicalTurns(cancelled, vision: false, includingLatest: true)
            .contains { $0.1.role == "tool" })
        reopened.draft = "Во сколько вход?"
        reopened.send()
        try await data.wait { !reopened.busy }
        XCTAssertEqual(reopened.items.last?.text, "В 17 часов.")
    }

    func testOrganicResultsKeepSnippetsAndUnwrapOnlySearchRedirects() throws {
        let html = """
        <div class="result result--ad"><a class="result__a" href="https://ads.example.org/">Ad</a></div>
        <div class="result"><a class="result__a" href="javascript:void()">Bad link</a></div>
        <div class="result"><a class="result__a" href="https://127.0.0.1/">Local</a></div>
        <div class="result web-result"><h2>
        <a class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.org%2Fa%3Fx%3D1%26y%3D2&amp;rut=ignored">Один &amp; два</a></h2>
        <a class="result__snippet">Текст <b>сайта</b></a></div>
        <div class="result"><a class="result__a" href="https://example.net/?uddg=other">Second</a></div>
        """
        let pages = try DuckDuckGoSearch.parse(Data(html.utf8))
        XCTAssertEqual(pages.map(\.url.absoluteString), ["https://example.org/a?x=1&y=2", "https://example.net/?uddg=other"])
        XCTAssertEqual(pages.first?.title, "Один & два")
        XCTAssertEqual(pages.first?.snippet, "Текст сайта")
        XCTAssertNil(pages.last?.snippet)
        XCTAssertThrowsError(try DuckDuckGoSearch.parse(Data("<form>Challenge</form>".utf8)))
        XCTAssertTrue(try DuckDuckGoSearch.parse(Data("<div class='no-results'>None</div>".utf8)).isEmpty)
        let url = try DuckDuckGoSearch.url("C++ & Swift", russian: true)
        XCTAssertTrue(url.absoluteString.contains("C%2B%2B%20%26%20Swift"))
        XCTAssertTrue(url.absoluteString.contains("kl=ru-ru"))
    }

    @MainActor func testProviderSelectionAndToolDescription() throws {
        let data = try ChatFixture()
        defer { data.close() }
        data.hub.webEnabled = true
        let hub = data.hub
        XCTAssertEqual(hub.webSearchProvider, .duckDuckGo)
#if canImport(NoikosSearchKit)
        XCTAssertEqual(hub.searchProviders, [.noikos, .duckDuckGo, .wikipedia, .langSearch, .brave])
#else
        XCTAssertEqual(hub.searchProviders, [.duckDuckGo, .wikipedia, .langSearch, .brave])
#endif
        XCTAssertTrue(try XCTUnwrap(hub.specs().first { $0.name == "web_search" }).summary.contains("интернету"))
        hub.webSearchProvider = .wikipedia
        XCTAssertTrue(try XCTUnwrap(hub.specs().first { $0.name == "web_search" }).summary.contains("Википедии"))
        let reopened = ToolHub(defaults: data.defaults, kiwix: hub.kiwix, mcp: hub.mcp,
                               documentDirectory: data.root, hasSecret: { _ in false })
        XCTAssertEqual(reopened.webSearchProvider, .wikipedia)
        reopened.webEnabled = false
        XCTAssertFalse(reopened.specs().contains(where: ToolGroup.web.includes))
    }

    @MainActor func testMissingKeyPreservesSelectionAndBlocksNetworkUntilExplicitCopy() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        data.hub.webEnabled = true
        let call = ToolCall(name: "web_search", arguments: ["query": "запрос"])
        for provider in [SearchProvider.langSearch, .brave] {
            let other: SearchProvider = provider == .langSearch ? .brave : .langSearch
            data.hub.webSearchProvider = provider
            var requests = [SearchProvider]()
            let hub = ToolHub(defaults: data.defaults, kiwix: data.hub.kiwix, mcp: data.hub.mcp,
                              documentDirectory: data.root, hasSecret: { $0 == other.keyAccount },
                              webSearch: { _, selected, _ in requests.append(selected); return "ok" })
            XCTAssertEqual(hub.webSearchProvider, provider)
            XCTAssertTrue(hub.needsSearchKey(provider))
            do {
                _ = try await hub.execute(call)
                XCTFail("Missing key must stop the search")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(provider.rawValue))
                XCTAssertFalse(error is ToolHub.WebUnavailable)
            }
            XCTAssertTrue(requests.isEmpty)
            XCTAssertThrowsError(try hub.copySuperGemKey(provider) { _ in throw NoikosError("Denied") })
            XCTAssertTrue(hub.needsSearchKey(provider))
            var copies = [SearchProvider]()
            try hub.copySuperGemKey(provider) { copies.append($0) }
            try hub.copySuperGemKey(provider) { copies.append($0) }
            try hub.copySuperGemKey(.noikos) { copies.append($0) }
            XCTAssertEqual(copies, [provider])
            XCTAssertFalse(hub.needsSearchKey(provider))
            _ = try await hub.execute(call)
            XCTAssertEqual(requests, [provider])
        }
    }

    @MainActor func testOnlySearchAccountsCanOfferAKeyCopy() {
        XCTAssertEqual(SearchProvider.langSearch.keyAccount, "langsearch")
        XCTAssertEqual(SearchProvider.brave.keyAccount, "brave")
        for provider in [SearchProvider.duckDuckGo, .wikipedia, .noikos] {
            XCTAssertNil(provider.keyAccount)
        }
    }

    @MainActor func testChangingProviderInvalidatesPendingApproval() async throws {
        let data = try ChatFixture(webSearch: { _, _, _ in
            XCTFail("Search sent to a different provider")
            return ""
        })
        defer { data.close() }
        try await data.withModel()
        data.hub.webEnabled = true
        let chat = data.session(ScriptedEngine([
            { _, _ in Reply(text: "", calls: [ToolCall(name: "web_search", arguments: ["query": "Swift"])]) },
            { _, _ in Reply(text: "Поиск отменён.") }
        ]))
        chat.toolsEnabled = true
        chat.selectedGroup = .web
        chat.draft = "Swift"
        chat.send()
        try await data.wait { chat.approval != nil || !chat.busy }
        XCTAssertNotNil(chat.approval)
        data.hub.webSearchProvider = .wikipedia
        chat.answer(true)
        try await data.wait { !chat.busy }
        XCTAssertTrue(chat.items.last?.activities.first?.failed == true)
    }

    @MainActor func testApprovedSearchProvidesEvidenceAndClickableSources() async throws {
        let live = ProcessInfo.processInfo.environment["NOIKOS_TEST_SEARCH"] == "1"
        let query = "как включить режим энергосбережения на макбуке"
        let data = try ChatFixture(webSearch: { input, provider, russian in
            XCTAssertEqual(input, query)
            XCTAssertEqual(provider, .duckDuckGo)
            XCTAssertTrue(russian)
            if live { return try await PublicTools.search(input, provider: provider, preferRussianDomains: russian) }
            return try toolJSON(["provider": provider.rawValue, "results": [
                ["url": "https://support.apple.com/example", "title": "Mac", "snippet": "Режим питания"]
            ]])
        })
        defer { data.close() }
        try await data.withModel()
        data.hub.webEnabled = true
        let chat = data.session(ScriptedEngine([
            { _, tools in
                XCTAssertEqual(tools.map(\.name), ["web_search"])
                return Reply(text: "", calls: [ToolCall(name: "web_search", arguments: ["query": query])])
            },
            { messages, _ in
                let evidence = try XCTUnwrap(messages.last { $0.role == "tool" })
                XCTAssertTrue(evidence.text.contains("DuckDuckGo"), String(evidence.text.prefix(130)))
                XCTAssertTrue(evidence.text.contains("[1]"))
                return Reply(text: "Готово")
            }
        ]))
        chat.toolsEnabled = true
        chat.selectedGroup = .web
        chat.draft = query
        chat.send()
        try await data.wait { chat.approval != nil || !chat.busy }
        XCTAssertTrue(try XCTUnwrap(chat.approval).detail.contains("DuckDuckGo"))
        chat.answer(true)
        try await data.wait(seconds: 30) { !chat.busy }
        let answer = try XCTUnwrap(chat.items.last)
        XCTAssertEqual(answer.text, "Готово")
        XCTAssertFalse(answer.sources.isEmpty)
        XCTAssertTrue(answer.sources.contains { $0.snippet?.isEmpty == false })
        XCTAssertEqual(answer.activities.first?.search?.provider, "DuckDuckGo")
        if live { print("Search hosts", answer.sources.compactMap(\.url.host)) }
    }
}
