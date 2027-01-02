import XCTest
#if canImport(NoikosSearchKit)
import NoikosSearchKit
#endif
@testable import NoikosDesktop

final class WebSearchTests: XCTestCase {
    @MainActor func testOfflineRequestDisablesOnlineSearchAndReadInNewChat() async throws {
        let url = "https://example.org/article"
        let question = "Без интернета. Изучи \(url)"
        let search = ToolCall(name: "web_search", arguments: ["query": "справка"])
        let read = ToolCall(name: "web_read", arguments: ["url": url])
        let data = try ChatFixture(webRead: { _ in
            XCTFail("Unexpected page download"); throw NoikosError("Test")
        }, webSearch: { _, _, _ in
            XCTFail("Unexpected online search"); return ""
        })
        defer { data.close() }
        try await data.withModel()
        data.hub.webEnabled = true
        data.hub.webSearchProvider = .duckDuckGo
        let chat = data.session(ScriptedEngine([
            { _, tools in
                XCTAssertTrue(tools.isEmpty)
                return Reply(text: "", calls: [search])
            },
            { _, tools in
                XCTAssertTrue(tools.isEmpty)
                return Reply(text: "Готово.")
            }
        ]))
        chat.selectedGroup = .web
        chat.draft = question
        chat.send()
        try await data.wait { chat.approval != nil || !chat.busy }
        XCTAssertNil(chat.approval)
        XCTAssertEqual(chat.items.last?.text, "Готово.")
        for restriction in ["Без интернета", "Не ходи в интернет", "Не лезь в сеть", "Не выходя в интернет",
                            "Без выхода в интернет", "Не ищи в интернете"] {
            let offlineQuestion = "\(restriction). Прочитай сохранённую страницу \(url)"
            XCTAssertFalse(ArticleLinks(offlineQuestion, offline: true).forbidsReading, restriction)
            for call in [search, read] {
                do {
                    _ = try await data.hub.execute(call, question: offlineQuestion)
                    XCTFail("\(restriction) must reject \(call.name) at execution")
                } catch { XCTAssertTrue(error.localizedDescription.contains("запрещ"), restriction) }
            }
        }
    }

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
        XCTAssertNil(chat.approval)
        let answer = try XCTUnwrap(chat.items.last)
        XCTAssertEqual(answer.activities.last?.result, WebArticle.AddressError.synthetic.localizedDescription)
        XCTAssertEqual(answer.activities.last?.failed, true)
        XCTAssertTrue(answer.toolNamesByStep?.first?.contains("web_read") == true)
        XCTAssertTrue(answer.sources.isEmpty)
        XCTAssertEqual(answer.text, "Сбой чтения.")
    }

#if canImport(NoikosSearchKit)
    @MainActor func testDecliningFreshReadKeepsTheSavedPageInTheAnswer() async throws {
        let data = try ChatFixture(webRead: { _ in
            XCTFail("Declined original was downloaded"); throw NoikosError("Test")
        })
        defer { data.close() }
        try await data.withModel()
        data.hub.webEnabled = true
        data.hub.webSearchProvider = .noikos
        data.hub.noikosAllowsFreshRead = true
        let url = "https://example.org/help"
        let evidence = "Создайте резервную копию чатов."
        _ = try await PublicTools.localSearch(data.hub.searchDatabase, request: [
            "op": "add", "url": url, "title": "Справка", "text": evidence
        ])
        let answer = "В сохранённой справке рекомендуют сделать резервную копию."
        let chat = data.session(ScriptedEngine([
            { _, _ in Reply(text: "", calls: [ToolCall(name: "web_read", arguments: ["url": url])]) },
            { turns, _ in
                XCTAssertTrue(turns.last?.text.contains(evidence) == true)
                return Reply(text: "", calls: [ToolCall(name: "web_read", arguments: ["url": url, "fresh": true])])
            },
            { turns, tools in
                XCTAssertTrue(turns.contains { $0.role == "tool" && $0.text.contains(evidence) })
                XCTAssertTrue(turns.last?.text.contains("Загрузка оригинала отменена") == true)
                XCTAssertTrue(tools.isEmpty)
                return Reply(text: answer)
            }
        ]))
        chat.selectedGroup = .web
        chat.draft = "Прочитай \(url)"
        chat.send()
        try await data.wait { chat.approval != nil || !chat.busy }
        XCTAssertNotNil(chat.approval)
        chat.answer(false)
        try await data.wait { !chat.busy }
        XCTAssertEqual(chat.items.last?.text, answer)
        XCTAssertNil(chat.items.last?.interruption)
        XCTAssertEqual(chat.items.last?.sources.first?.url.absoluteString, url)
    }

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
        let reference = WebArticle.reference(try XCTUnwrap(URL(string: url)))
        let chat = data.session(ScriptedEngine([
            { _, _ in Reply(text: "", calls: [ToolCall(name: "web_search", arguments: ["query": "полярная звезда"])]) },
            { turns, tools in
                XCTAssertTrue(tools.contains { $0.name == "web_read" })
                XCTAssertEqual(turns[0].text.components(separatedBy: "вызови web_read отдельно").count, 2)
                XCTAssertTrue(turns.contains { $0.role == "tool" && $0.text.contains(reference) && !$0.text.contains(url) })
                XCTAssertTrue(turns.contains { $0.role == "tool" && $0.text.contains("Малую Медведицу") &&
                    $0.text.contains("Копия от 2000-01-01") })
                return Reply(text: "", calls: [ToolCall(name: "web_read", arguments: ["url": reference])])
            },
            { turns, tools in
                XCTAssertEqual(tools.map(\.name), ["web_read"])
                XCTAssertTrue(turns.last?.text.contains("Малую Медведицу") == true)
                XCTAssertTrue(turns[0].text.contains("следующий результат"))
                return Reply(text: "Готово.")
            },
            { _, _ in Reply(text: "", calls: [ToolCall(name: "web_search", arguments: ["query": "полярная звезда"])]) },
            { turns, _ in
                XCTAssertTrue(turns[0].text.contains("Если нужны только ссылки"))
                return Reply(text: "Нашёл «Небо».")
            }
        ]))
        chat.selectedGroup = .web
        chat.draft = "В какое созвездие входит Полярная звезда?"
        chat.send()
        try await data.wait { chat.approval != nil || !chat.busy }
        XCTAssertNil(chat.approval)
        XCTAssertEqual(chat.items.last?.sources.first?.url.absoluteString, url)
        XCTAssertEqual(chat.items.last?.sources.first?.savedDate, "2000-01-01")
        XCTAssertNil(chat.items.last?.sources.first?.published)
        XCTAssertEqual(chat.items.last?.activities.first?.search?.provider, "Noikos Search")
        chat.draft = "Дай только ссылки на источники о Полярной звезде."
        chat.send()
        try await data.wait { chat.approval != nil || !chat.busy }
        XCTAssertNil(chat.approval)
        XCTAssertEqual(chat.items.last?.sources.first?.url.absoluteString, url)
        XCTAssertEqual(chat.items.last?.toolTurns.flatMap(\.calls).map(\.name), ["web_search"])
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

    func testCompactedSavedReadResumesAtTheFirstUnseenCharacter() throws {
        let url = try XCTUnwrap(URL(string: "https://example.org/manual"))
        let text = String(repeating: "Шаг 👩🏽‍💻 е\u{301} 1 | 2\n\n", count: 420)
        let article = WebArticle(url: url, title: "Таблица", text: text)
        for limit in [4096, 8192] {
            let call = ToolCall(name: "web_read", arguments: ["url": url.absoluteString, "offset": 9])
            let json = try article.focusedEvidence(bytes: WebArticle.savedBudget(limit), question: "", section: nil, offset: 9)
            let evidence = try SearchEvidence.web(json)
            let original = ContextMemory.searchResult(evidence, limit: limit, readingPage: true)
            var turns = [Turn(role: "assistant", text: "", calls: [call]), Turn(role: "tool", text: original, callID: call.id)]
            ContextMemory.compactActiveToolResults(&turns, limit: limit, includingLatest: true)
            let compact = turns[1].text
            XCTAssertLessThanOrEqual(compact.utf8.count, limit / 8)
            let line = try XCTUnwrap(compact.split(separator: "\n").first { $0.hasPrefix("next_offset: ") })
            let offset = try XCTUnwrap(Int(line.dropFirst("next_offset: ".count)))
            XCTAssertLessThan(offset, try XCTUnwrap(evidence.pages.first?.nextOffset))
            let shown = String(text.dropFirst(9).prefix(offset - 9))
            XCTAssertTrue(compact.hasSuffix("\n" + shown))
            let more = try article.focusedEvidence(bytes: 1200, question: "", section: nil, offset: offset)
            let next = try XCTUnwrap(SearchEvidence.web(more).pages.first)
            XCTAssertTrue(text.dropFirst(9).hasPrefix(shown + (next.snippet ?? "")))
            let prior = ToolActivity(name: "web_read", detail: "", privateRead: false, search: evidence)
            XCTAssertNoThrow(try next.checkContinuation(after: [prior]))
            let revision = WebArticle(url: url, title: "Таблица", text: "Новая версия " + text)
            let changed = try revision.focusedEvidence(bytes: 1200, question: "", section: nil, offset: offset)
            let replaced = try XCTUnwrap(SearchEvidence.web(changed).pages.first)
            XCTAssertThrowsError(try replaced.checkContinuation(after: [prior]))
        }
    }

    func testReadingAShortSavedPageKeepsTheWholeTextEvenWhenTheMatchIsLast() throws {
        let url = try XCTUnwrap(URL(string: "https://example.org/guide"))
        let article = WebArticle(url: url, title: "Памятка", text: "Сначала выключите питание.\nЗатем замените датчик.")
        let result = try article.focusedEvidence(bytes: 1200, question: "Как заменить датчик?", section: "датчик", offset: nil)
        let page = try XCTUnwrap(SearchEvidence.web(result).pages.first)
        XCTAssertEqual(page.snippet, article.text)
        XCTAssertNil(page.nextOffset)
        let modelText = ContextMemory.searchResult(try SearchEvidence.web(result), limit: 8192, readingPage: true)
        XCTAssertTrue(modelText.contains(article.text))
    }

#if canImport(NoikosSearchKit) && NOIKOS_DOCUMENT_INDEX
    func testMixedSearchAndGallerySurviveHistoryWithoutUsingModelContext() async throws {
        let address = try XCTUnwrap(URL(string: "https://example.org/stories/series"))
        let html = """
        <meta property="og:image" content="/images/cover.jpg">
        <article><p>Телепрограмма и сведения о сериале.</p>
        <img src="photo-2.png" width=800 height=600>
        <img src="https://127.0.0.1/local.jpg"></article>
        """
        let links = try XCTUnwrap(NoikosSearchCore.articleImages(html: html, origin: address))
        XCTAssertEqual(links, ["https://example.org/images/cover.jpg", "https://example.org/stories/photo-2.png"])
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = folder.appending(path: "index.sqlite3")
        _ = try await PublicTools.localSearch(db, request: [
            "op": "add", "url": address.absoluteString, "title": "Телепрограмма",
            "text": "В выходные покажут «Счастливы вместе» и другие сериалы.", "images": links
        ])
        let query = "Счастливы вместе"
        let found = try await PublicTools.search(query, provider: .noikos, preferRussianDomains: false, database: db)
        let web = try SearchEvidence.web(found)
        XCTAssertEqual(web.pages.first?.images, links)
        let combined = SearchEvidence(provider: "Noikos Search + Kiwix", pages: web.pages, articles: [
            .init(archive: "Словарь", title: "Смайлик", text: "Счастливого дня!"),
            .init(archive: "Энциклопедия", title: "Счастливы вместе (телесериал)", text: "Российский телесериал.")
        ])
        let text = ContextMemory.searchResult(combined, limit: 4096, query: "«СЧАСТЛИВЫ  вместе»")
        XCTAssertTrue(text.components(separatedBy: "\n\n").dropFirst().first?.contains("Статья: Счастливы вместе") == true)
        XCTAssertFalse(text.contains("cover.jpg"))
        var ranked = combined
        ranked.rankLocalResults(query: query)
        XCTAssertEqual(ranked.articles.first?.title, "Счастливы вместе (телесериал)")
        let activity = ToolActivity(name: ToolActivity.label("web_search"), detail: "", privateRead: false,
                                    search: ranked, result: text)
        let displayed = ChatPageSections(sources: ranked.pages, activities: [activity])
        XCTAssertTrue(displayed.articlesFirst)
        XCTAssertTrue(displayed.pictures.isEmpty, "A TV guide must not illustrate the more relevant archive entry")
        ranked.rankLocalResults(query: "Телепрограмма")
        XCTAssertEqual(ranked.articlesFirst, false)
        let page = try await PublicTools.savedPage(address, database: db)
        let saved = try page.focusedEvidence(bytes: 650, question: query, section: nil, offset: nil)
        let live = try page.evidence(bytes: 1000)
        for response in [saved, live] {
            let read = try SearchEvidence.web(response)
            XCTAssertEqual(read.pages.first?.images, links)
            XCTAssertFalse(ContextMemory.searchResult(read, limit: 4096, readingPage: true).contains("photo-2.png"))
            var item = ChatItem(user: false)
            item.activities = [
                ToolActivity(name: ToolActivity.label("web_read"), detail: "", privateRead: false,
                             search: read, result: "done")
            ]
            item.sources = read.pages
            let restored = try JSONDecoder().decode(ChatItem.self, from: JSONEncoder().encode(item))
            let sections = ChatPageSections(sources: restored.sources, activities: restored.activities)
            XCTAssertEqual(sections.pictures.map(\.id), links)
        }
    }
#endif

    func testSavedSearchCardsKeepOneRelevantHintAndKiwixPassage() throws {
        let url = try XCTUnwrap(URL(string: "https://example.org/topics?" + String(repeating: "parameter=abcdef&", count: 25)))
        let reference = WebArticle.reference(url)
        let unrelated = String(repeating: "Правила обращения с упаковкой ", count: 9)
        let hint = "Нужна синхронизация сигналов перед началом измерений "
            + String(repeating: "проверка занимает несколько секунд ", count: 10)
        let archiveLead = "В архиве описана проверка частоты синхронизации"
        let archive = "Введение.\n" + archiveLead + " " + String(repeating: "сначала сверяют значения датчиков ", count: 60)
        let evidence = SearchEvidence(
            provider: "Noikos Search + Kiwix",
            pages: [.init(title: "Руководство", url: url, snippet: unrelated + "\n" + hint + "\nДругой раздел.")],
            articles: [.init(archive: "Справочник", title: "Синхронизация", text: archive)]
        )
        let text = ContextMemory.searchResult(evidence, limit: 900, query: "синхронизация сигналов")
        let card = try XCTUnwrap(text.components(separatedBy: "\n\n").first { $0.contains(reference) })
        let lines = card.split(separator: "\n")
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[1].contains("example.org"))
        XCTAssertTrue(lines.last?.contains("синхронизация сигналов") == true)
        XCTAssertLessThanOrEqual(try XCTUnwrap(lines.last).count, 130)
        XCTAssertFalse(text.contains(url.absoluteString))
        XCTAssertFalse(text.contains("Правила обращения"))
        XCTAssertFalse(text.contains("Другой раздел"))
        XCTAssertTrue(text.contains(archiveLead))
        let exact = ContextMemory.searchResult(evidence, limit: 900, query: "синхронизация")
        let blocks = exact.components(separatedBy: "\n\n")
        XCTAssertTrue(blocks.dropFirst().first?.contains("Статья: Синхронизация") == true)
        XCTAssertTrue(exact.contains(reference))
        XCTAssertTrue(ContextMemory.compactSearchResult(text, bytes: 420).contains(reference))
    }

    @MainActor func testSavedPageReferencePaginationAndFreshReadPermission() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let database = folder.appendingPathComponent("search.sqlite3")
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: folder)
            store.removePersistentDomain(forName: suite)
        }
        let url = try XCTUnwrap(URL(string: "https://example.org/help/" + String(repeating: "segment/", count: 40) + "article"))
        let reference = WebArticle.reference(url)
        let start = "Глава о приборах.\n" + String(repeating: "Проверка датчиков контроллера.\n", count: 250)
        let target = "Синхронизация сигналов\nНажмите кнопку А для запуска синхронизации.\n"
        let body = start + target + String(repeating: "Далее оцените стабильность сигнала.\n", count: 100) + "Заключение."
        _ = try await PublicTools.localSearch(database, request: [
            "op": "add", "url": url.absoluteString, "title": "Инструкция", "text": body
        ])
        actor FetchLog {
            var urls = [URL]()
            func append(_ url: URL) { urls.append(url) }
        }
        let fetched = FetchLog()
        let hub = ToolHub(defaults: store, searchDatabase: database, hasSecret: { _ in false }, webRead: { address in
            await fetched.append(address)
            return WebArticle(url: address, title: "Оригинал", text: "Обновлённая синхронизация.")
        })
        hub.webEnabled = true
        hub.webSearchProvider = .noikos
        XCTAssertFalse(hub.noikosAllowsFreshRead)
        let search = try await hub.execute(ToolCall(name: "web_search", arguments: ["query": "синхронизация сигналов"]))
        let sources = try SearchEvidence.web(search)
        let prompt = ContextMemory.searchResult(sources, limit: 4096)
        XCTAssertTrue(prompt.contains(reference))
        XCTAssertTrue(prompt.contains(" · фраза"))
        XCTAssertFalse(prompt.contains(url.absoluteString))
        XCTAssertEqual(sources.pages.first?.url, url)

        let read = ToolCall(name: "web_read", arguments: ["url": reference, "section": "Синхронизация сигналов"])
        let fresh = ToolCall(name: "web_read", arguments: ["url": reference, "fresh": true])
        let question = "Как выполнить синхронизацию сигналов?"
        for (call, allowed, approved) in [(read, Set<URL>(), false), (fresh, [url], true)] {
            do {
                _ = try await hub.execute(call, question: question, allowedReadURLs: allowed, freshReadApproved: approved)
                XCTFail("Unlisted source or disabled fresh read should be rejected")
            } catch {}
        }
        let first = try await hub.execute(read, question: question, allowedReadURLs: [url])
        let evidence = try SearchEvidence.web(first)
        let firstPage = try XCTUnwrap(evidence.pages.first)
        let offset = try XCTUnwrap(firstPage.nextOffset)
        XCTAssertTrue(try XCTUnwrap(firstPage.snippet).hasPrefix(target.trimmingCharacters(in: .newlines)))
        XCTAssertFalse(try XCTUnwrap(firstPage.snippet).contains("Глава о приборах"))
        XCTAssertTrue(ContextMemory.searchResult(evidence, limit: 4096, readingPage: true).contains("next_offset: \(offset)"))
        let more = ToolCall(name: "web_read", arguments: ["url": reference, "offset": offset])
        let second = try await hub.execute(more, question: question, allowedReadURLs: [url])
        let next = try XCTUnwrap(SearchEvidence.web(second).pages.first)
        XCTAssertEqual(next.url, url)
        XCTAssertFalse(try XCTUnwrap(next.snippet).contains("Нажмите кнопку А"))
        XCTAssertGreaterThan(try XCTUnwrap(next.nextOffset), offset)

        hub.noikosAllowsFreshRead = true
        XCTAssertTrue(ToolHub(defaults: store, searchDatabase: database).noikosAllowsFreshRead)
        for (message, approved) in [(question, false), ("Проверь без интернета", true), ("Посмотри офлайн", true)] {
            do {
                _ = try await hub.execute(fresh, question: message, allowedReadURLs: [url], freshReadApproved: approved)
                XCTFail("Online read without approval or under an offline request should fail")
            } catch {}
        }
        let beforeApproval = await fetched.urls
        XCTAssertEqual(beforeApproval, [])
        let original = try await hub.execute(fresh, question: question, allowedReadURLs: [url], freshReadApproved: true)
        XCTAssertEqual(try SearchEvidence.web(original).provider, "Оригинал из интернета")
        let afterApproval = await fetched.urls
        XCTAssertEqual(afterApproval, [url])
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
        let question = "Не переходи в интернет. Прочитай сохранённую страницу \(url)"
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
        XCTAssertNil(chat.approval)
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

    @MainActor func testSendingPrivateLookupEvidenceToSearchRequiresApproval() async throws {
        let data = try ChatFixture(webSearch: { _, _, _ in
            XCTFail("Unapproved private data reached the network search")
            return ""
        })
        defer { data.close() }
        try await data.withModel()
        data.hub.webEnabled = true
        try data.hub.saveFact(id: nil, text: "Номер билета 716")
        let chat = data.session(ScriptedEngine([
            { _, _ in Reply(text: "", calls: [ToolCall(name: "fact_search", arguments: ["query": "билет"])]) },
            { messages, _ in
                XCTAssertTrue(messages.last?.text.contains("716") == true)
                return Reply(text: "", calls: [ToolCall(name: "web_search", arguments: ["query": "Номер билета 716"])])
            }
        ]))
        defer { chat.stop() }
        chat.draft = "Проверь данные билета."
        chat.send()
        try await data.wait { chat.approval != nil || !chat.busy }
        XCTAssertTrue(try XCTUnwrap(chat.approval).detail.contains("Номер билета 716"))
        chat.answer(false)
        try await data.wait { !chat.busy }
        XCTAssertEqual(chat.items.last?.toolTurns.flatMap(\.calls).map(\.name), ["fact_search"])
    }

    @MainActor func testChangingDefaultProviderKeepsTheConversationDestination() async throws {
        let data = try ChatFixture(webSearch: { query, provider, _ in
            XCTAssertEqual(query, "Swift")
            XCTAssertEqual(provider, .duckDuckGo)
            return try toolJSON(["provider": provider.rawValue, "results": [["url": "https://swift.org", "title": "Swift"]]])
        })
        defer { data.close() }
        try await data.withModel()
        data.hub.webEnabled = true
        let chat = data.session(ScriptedEngine([
            { _, _ in Reply(text: "", calls: [ToolCall(name: "web_search", arguments: ["query": "Swift"])]) },
            { messages, _ in
                XCTAssertTrue(messages.last?.text.contains("DuckDuckGo") == true)
                return Reply(text: "Поиск завершён.")
            }
        ]))
        chat.toolsEnabled = true
        chat.selectedGroup = .web
        chat.draft = "Swift"
        chat.send()
        data.hub.webSearchProvider = .wikipedia
        try await data.wait { chat.approval != nil || !chat.busy }
        XCTAssertNil(chat.approval)
        XCTAssertEqual(chat.items.last?.activities.first?.search?.provider, "DuckDuckGo")
    }

    @MainActor func testEnabledSearchProvidesEvidenceAndClickableSources() async throws {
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
        try await data.wait(seconds: 30) { chat.approval != nil || !chat.busy }
        XCTAssertNil(chat.approval)
        let answer = try XCTUnwrap(chat.items.last)
        XCTAssertEqual(answer.text, "Готово")
        XCTAssertFalse(answer.sources.isEmpty)
        XCTAssertTrue(answer.sources.contains { $0.snippet?.isEmpty == false })
        XCTAssertEqual(answer.activities.first?.search?.provider, "DuckDuckGo")
        if live { print("Search hosts", answer.sources.compactMap(\.url.host)) }
    }
}
