#if canImport(NoikosSearchKit) && NOIKOS_DOCUMENT_INDEX
import AppKit
import XCTest
import ZIPFoundation
@testable import NoikosDesktop

final class DocumentIndexIntegrationTests: XCTestCase {
    @MainActor func testScopedFolderRetrievalShowsTheFilesReadAndDoesNotContaminateHistory() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        try await fixture.withModel()
        let root = fixture.root.appending(path: "Trip")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let local = fixture.hub.documents.localURL
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try "План поездки в порт. Чужой файл.".write(to: local.appending(path: "План.txt"), atomically: true, encoding: .utf8)
        try "План поездки в порт. Автобус номер М6728.".write(to: root.appending(path: "План.txt"), atomically: true, encoding: .utf8)
        let engine = ScriptedEngine([
            { messages, tools in
                let prompt = messages.last?.text ?? ""
                XCTAssertTrue(prompt.contains("М6728"), prompt)
                XCTAssertFalse(prompt.contains("Чужой"))
                XCTAssertEqual(tools.filter { $0.name == "library_read" }.count, 1)
                XCTAssertFalse(tools.contains { $0.name == "write_files" })
                return Reply(text: "", calls: [.init(name: "library_read", arguments: ["path": "План.txt"])])
            },
            { messages, _ in
                XCTAssertTrue(messages.last?.text.contains("М6728") == true)
                return Reply(text: "Едем на автобусе.")
            },
            { messages, _ in
                XCTAssertFalse(messages.filter { $0.role == "user" }.contains { $0.text.contains("М6728") })
                return Reply(text: "Пожалуйста.")
            }
        ])
        let chat = fixture.session(engine)
        defer { chat.stop() }
        let id = UUID()
        chat.bindFolder(to: id, defaults: fixture.defaults)
        chat.toolsEnabled = true
        try await chat.attachFolder(root)
        XCTAssertEqual(ChatFolder.saved(for: id, in: fixture.defaults), chat.chatFolder)
        XCTAssertNil(ChatFolder.saved(for: UUID(), in: fixture.defaults))
        chat.draft = "План поездки в порт. На чём едем?"
        chat.send()
        try await fixture.wait { !chat.busy }
        let answer = try XCTUnwrap(chat.items.last)
        XCTAssertEqual(answer.text, "Едем на автобусе.")
        XCTAssertEqual(answer.fileEvidence?.count, 1)
        XCTAssertEqual(answer.fileEvidence?.first?.read, true)
        XCTAssertEqual(answer.fileEvidence?.first?.relativePath, "План.txt")
        XCTAssertEqual(chat.items.first?.text, "План поездки в порт. На чём едем?")
        chat.draft = "Спасибо"
        chat.send()
        try await fixture.wait { !chat.busy }
        XCTAssertEqual(chat.items.last?.text, "Пожалуйста.")
        chat.updateFolder(nil)
        XCTAssertNil(ChatFolder.saved(for: id, in: fixture.defaults))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appending(path: "План.txt").path))
    }

    @MainActor func testLFMSeesTheAutomaticLookupAsOneTransientToolResult() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        let path = fixture.root.appending(path: "Local.gguf")
        try modelFixture(strings: ["general.architecture": "lfm3", "general.name": "LFM3"],
                         integers: ["lfm3.context_length": 4096]).write(to: path)
        try await fixture.models.importModel(path)
        try await fixture.wait { !fixture.models.checkingModel }
        XCTAssertEqual(fixture.models.current?.family, .lfm3)
        let root = fixture.hub.documents.localURL
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "Время проверки терминала 17:32.".write(to: root.appending(path: "Маяк.txt"), atomically: true, encoding: .utf8)
        let question = "Когда проверка терминала?"
        let engine = ScriptedEngine([
            { turns, tools in
                XCTAssertTrue(tools.contains { $0.name == "library_search" })
                XCTAssertEqual(turns.map(\.role), ["system", "user", "assistant", "tool"])
                XCTAssertFalse(turns.first { $0.role == "user" }?.text.contains("17:32") == true)
                let search = try XCTUnwrap(turns.flatMap(\.calls).first)
                XCTAssertEqual(search.name, "library_search")
                XCTAssertEqual(search.arguments["query"] as? String, question)
                XCTAssertEqual(turns.last?.callID, search.id)
                XCTAssertTrue(turns.last?.text.contains("17:32") == true)
                return Reply(text: "Вечером.")
            },
            { turns, _ in
                XCTAssertFalse(turns.contains { $0.text.contains("17:32") })
                XCTAssertFalse(turns.contains { $0.role == "tool" })
                return Reply(text: "Хорошо.")
            },
            { turns, _ in
                XCTAssertEqual(turns.flatMap(\.calls).first?.arguments["query"] as? String, question)
                return Reply(text: "Утром.")
            },
            { turns, _ in
                let calls = turns.flatMap(\.calls)
                XCTAssertEqual(calls.map(\.name), ["library_search"])
                XCTAssertEqual(calls.first?.arguments["query"] as? String, question)
                XCTAssertTrue(turns.last?.text.contains("17:32") == true)
                XCTAssertTrue(turns.last?.text.contains("источники прошлого ответа") == true)
                return Reply(text: "В 17:32.")
            }
        ])
        let chat = fixture.session(engine)
        defer { chat.stop() }
        chat.toolsEnabled = true
        chat.selectFolder(.local)
        chat.draft = question
        chat.send()
        try await fixture.wait { !chat.busy }
        XCTAssertEqual(chat.items.last?.text, "Вечером.")
        XCTAssertTrue(chat.items.last?.toolTurns.isEmpty == true)
        XCTAssertEqual(chat.items.last?.fileEvidence?.first?.name, "Маяк.txt")
        chat.draft = "Сочини хокку о лесе."
        chat.send()
        try await fixture.wait { !chat.busy }
        XCTAssertEqual(chat.items.last?.text, "Хорошо.")
        for text in [question, "Перепроверь, пожалуйста."] {
            chat.draft = text
            chat.send()
            try await fixture.wait { !chat.busy }
        }
        XCTAssertEqual(chat.items.last?.text, "В 17:32.")
        XCTAssertTrue(chat.items.allSatisfy { $0.toolTurns.isEmpty })
    }

    @MainActor func testFolderFollowUpRechecksOnlyThePreviousSourcesOnce() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        try await fixture.withModel()
        let root = fixture.hub.documents.localURL
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let prices = root.appending(path: "Синий берег.md")
        try "Прокат 2400, участников 3.".write(to: prices, atomically: true, encoding: .utf8)
        try "Чужой берег. Код 8537.".write(to: root.appending(path: "Постороннее.txt"), atomically: true, encoding: .utf8)
        let manual = try await fixture.hub.documents.searchDocuments("Синий берег", sources: [.local])
        XCTAssertEqual(manual.files.count, 2, "People can browse additional, less specific results")
        let engine = ScriptedEngine([
            { messages, _ in
                let prompt = messages.last?.text ?? ""
                XCTAssertTrue(prompt.contains("2400"), prompt)
                XCTAssertFalse(prompt.contains("8537"), prompt)
                return Reply(text: "Смету нашёл.")
            },
            { messages, _ in
                let prompt = messages.last?.text ?? ""
                XCTAssertTrue(prompt.contains("3900"), prompt)
                XCTAssertFalse(prompt.contains("2400") || prompt.contains("8537") || prompt.contains("9990"))
                return Reply(text: "Получилось 1300.")
            },
            { messages, _ in
                XCTAssertFalse(messages.contains { $0.text.contains("3900") || $0.text.contains("2400") })
                return Reply(text: "Готово.")
            }
        ])
        let chat = fixture.session(engine)
        defer { chat.stop() }
        chat.toolsEnabled = false
        chat.selectFolder(.local)
        chat.draft = "Синий берег"
        chat.send()
        try await fixture.wait { !chat.busy }
        XCTAssertEqual(chat.items.last?.fileEvidence?.map(\.name), [prices.lastPathComponent])
        try "Прокат 3900, участников 3.".write(to: prices, atomically: true, encoding: .utf8)
        try "Синий берег 9990".write(to: root.appending(path: "Новый.md"), atomically: true, encoding: .utf8)
        chat.draft = "Покажи расчёт."
        chat.send()
        try await fixture.wait { !chat.busy }
        XCTAssertEqual(chat.items.last?.fileEvidence?.map(\.name), [prices.lastPathComponent])
        chat.draft = "Что такое фотосинтез?"
        chat.send()
        try await fixture.wait { !chat.busy }
        XCTAssertEqual(chat.items.last?.text, "Готово.")
        XCTAssertTrue(chat.items.last?.fileEvidence?.isEmpty == true)
        XCTAssertEqual(chat.items[2].text, "Покажи расчёт.")
    }

    @MainActor func testRemovedReferenceIsNotReplayedFromChat() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        let root = fixture.hub.documents.localURL
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appending(path: "Синий берег.md")
        try "Билет 7286".write(to: url, atomically: true, encoding: .utf8)
        let documents = fixture.hub.documents
        let first = try await documents.searchDocuments("Синий берег", sources: [.local])
        let paths = Set(first.files.map(\.path))
        XCTAssertEqual(paths.count, 1)
        try FileManager.default.removeItem(at: url)
        let later = try await documents.searchDocuments("Сколько?", sources: [.local],
            followUp: DocumentFollowUp(query: "Синий берег", paths: paths))
        XCTAssertTrue(later.files.isEmpty)
    }

    @MainActor
    func testScopedSearchUpdatesFilesAndPreservesRankedContinuation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let local = root.appending(path: "Library")
        let folder = root.appending(path: "Чат")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let documents = DocumentSources(defaults: defaults, localURL: local, indexURL: root.appending(path: "index.sqlite"))
        let final = local.appending(path: "Пристань Ольха — финал.txt")
        let draft = local.appending(path: "Черновик.txt")
        try (String(repeating: "а", count: 15_000) + "\r\nПрелюдия\r\n" + String(repeating: "б", count: 7_000)
             + " Последняя версия · выезд клуба на пристань Ольха.\r\nСбор в девять.")
            .write(to: final, atomically: true, encoding: .utf8)
        try "План выезда на пристань Ольха. Черновик отменён.".write(to: draft, atomically: true, encoding: .utf8)
        try "План выезда на пристань Ольха.".write(to: local.appending(path: ".hidden.txt"), atomically: true, encoding: .utf8)
        try Data([0]).write(to: local.appending(path: "unreadable.jpg"))

        let query = "план выезда на пристань Ольха"
        let initial = try await documents.searchDocuments(query, sources: [.local])
        XCTAssertEqual(Set(initial.files.map(\.path)), ["local/Пристань Ольха — финал.txt", "local/Черновик.txt"])
        XCTAssertTrue(initial.incomplete)
        let hit = try XCTUnwrap(initial.files.first { $0.path.hasSuffix("финал.txt") })
        XCTAssertTrue(hit.text.contains("Последняя версия"))
        let rawRead = try await documents.execute(name: "library_read", path: hit.path, query: hit.text, offset: 0,
                                                  aroundLine: hit.line)
        let reading = try decode(rawRead)
        XCTAssertGreaterThan(try XCTUnwrap(reading["offset"] as? Int), 15_000)
        XCTAssertTrue((reading["text"] as? String)?.contains("Последняя версия") == true)

        for index in 0..<27 {
            try "маяк".write(to: local.appending(path: "маяк-\(index).txt"), atomically: true, encoding: .utf8)
        }
        var cursor = ""
        var reachedEnd = false
        var paths = Set<String>()
        for _ in 0..<27 {
            let raw = try await documents.execute(name: "library_search", path: "", query: "маяки",
                                                  offset: 0, cursor: cursor, resultBytes: 800)
            XCTAssertLessThanOrEqual(raw.utf8.count, 800)
            let json = try decode(raw)
            for entry in try XCTUnwrap(json["matches"] as? [[String: Any]]) {
                XCTAssertTrue(paths.insert(try XCTUnwrap(entry["path"] as? String)).inserted)
            }
            guard let next = json["next_cursor"] as? String else { reachedEnd = true; break }
            XCTAssertNotEqual(cursor, next)
            cursor = next
        }
        XCTAssertEqual(paths.count, 27)
        XCTAssertTrue(reachedEnd)

        try FileManager.default.removeItem(at: draft)
        try "Обновление.".write(to: final, atomically: true, encoding: .utf8)
        let changed = try await documents.searchDocuments(query, sources: [.local])
        XCTAssertEqual(changed.files.map(\.path), ["local/" + final.lastPathComponent])
        XCTAssertEqual(changed.files.map(\.text), ["Обновление."])
        let byName = try await documents.execute(name: "library_search", path: "", query: query, offset: 0)
        let found = try XCTUnwrap(try decode(byName)["matches"] as? [[String: Any]])
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?["kind"] as? String, "name")
        XCTAssertEqual(found.first?["text"] as? String, final.lastPathComponent)
        let updated = try await documents.searchDocuments("обновления", sources: [.local])
        XCTAssertEqual(updated.files.map(\.text), ["Обновление."])

        try "Кварц и ольха.".write(to: folder.appending(path: "чат.txt"), atomically: true, encoding: .utf8)
        let transient = try ReadOnlyLibrary.bookmark(folder, kind: .folder).source
        XCTAssertTrue(documents.canSearchInFolder(transient))
        let scoped = try await documents.executeInFolder(transient, name: "library_read", path: "чат.txt", query: "",
                                                          offset: 0, cursor: "", resultBytes: 800)
        XCTAssertTrue(scoped.contains("Кварц и ольха"))
        let adhoc = try await documents.searchDocuments("кварца", sources: [transient])
        XCTAssertEqual(adhoc.files.map(\.path), [transient.id + "/чат.txt"])
        documents.forgetIndex(transient.id)
        XCTAssertFalse(documents.canSearchInFolder(transient))
        let removed = try await documents.searchDocuments("кварца", sources: [transient])
        XCTAssertTrue(removed.files.isEmpty)

        try await documents.add([folder], kind: .folder)
        let configured = try XCTUnwrap(documents.sources.first { !$0.isLocal })
        XCTAssertFalse(documents.canSearchInFolder(configured))
        let configuredRead = try await documents.executeInFolder(configured, name: "library_read", path: "чат.txt",
                                                                  query: "", offset: 0, cursor: "", resultBytes: 800)
        XCTAssertTrue(configuredRead.contains("Кварц и ольха"))
        try documents.setEnabled(false, id: configured.id)
        do {
            _ = try await documents.executeInFolder(configured, name: "library_read", path: "чат.txt",
                                                     query: "", offset: 0, cursor: "", resultBytes: 800)
            XCTFail("Disabled global source was reopened through its old chat reference")
        } catch { }
    }


    @MainActor
    func testLibraryExtractsLargePDFAndXLSXAndSkipsScans() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let local = root.appending(path: "Library")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let documents = DocumentSources(defaults: defaults, localURL: local, indexURL: root.appending(path: "index.sqlite"))
        let pdf = local.appending(path: "Доклад.pdf")
        let scan = local.appending(path: "архивныйскан.pdf")
        let workbook = local.appending(path: "Таблица.xlsx")
        try makePDF(pdf, textPages: 75)
        try makePDF(scan, textPages: 0)
        try makeWorkbook(workbook)

        let extractedPDF = try Attachment.libraryText(pdf, recognizeScannedPDF: false)
        XCTAssertGreaterThan(extractedPDF.contents.utf8.count, 400_000)
        XCTAssertTrue(extractedPDF.contents.contains("reserve lantern"))
        XCTAssertEqual(extractedPDF.omittedPDFPages, 1)
        XCTAssertFalse(extractedPDF.truncated)
        XCTAssertThrowsError(try Attachment.read(pdf, recognizeScannedPDF: false))

        let extractedSheet = try Attachment.libraryText(workbook, recognizeScannedPDF: false)
        XCTAssertGreaterThan(extractedSheet.contents.utf8.count, 400_000)
        XCTAssertLessThanOrEqual(extractedSheet.contents.utf8.count, 2 * 1_024 * 1_024)
        XCTAssertTrue(extractedSheet.contents.hasPrefix("[Budget]\n"))
        XCTAssertTrue(extractedSheet.contents.contains("harbor budget"))
        XCTAssertFalse(extractedSheet.contents.contains("discarded marker"))
        XCTAssertTrue(extractedSheet.truncated)
        XCTAssertThrowsError(try Attachment.read(workbook, recognizeScannedPDF: false))

        let pdfMatches = try await documents.searchDocuments("reserving lanterns", sources: [.local])
        XCTAssertTrue(pdfMatches.incomplete)
        XCTAssertEqual(pdfMatches.skippedScans, 2)
        XCTAssertEqual(pdfMatches.files.map(\.path), ["local/Доклад.pdf"])
        let hit = try XCTUnwrap(pdfMatches.files.first)
        let page = try await documents.execute(name: "library_read", path: hit.path, query: hit.text, offset: 0, aroundLine: hit.line)
        XCTAssertTrue((try decode(page)["text"] as? String)?.contains("reserve lantern") == true)

        let sheetMatches = try await documents.searchDocuments("harbor budgets", sources: [.local])
        XCTAssertEqual(sheetMatches.files.map(\.path), ["local/Таблица.xlsx"])
        XCTAssertTrue(sheetMatches.incomplete)
        let scanMatches = try await documents.searchDocuments("архивныйскан", sources: [.local])
        XCTAssertTrue(scanMatches.files.isEmpty)
        XCTAssertEqual(scanMatches.skippedScans, 2)
    }

    @MainActor
    private func makePDF(_ url: URL, textPages: Int) throws {
        var media = CGRect(x: 0, y: 0, width: 850, height: 900)
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &media, nil))
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 8, weight: .regular)]
        for page in 0..<textPages {
            context.beginPDFPage(nil)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            for row in 0..<82 {
                let text = page == textPages - 1 && row == 77
                    ? "The reserve lantern is at the dock."
                    : "Reference entries identical neutral placeholder content for testing lengthy printed correspondence."
                text.draw(at: CGPoint(x: 20, y: 870 - 10 * row), withAttributes: attributes)
            }
            NSGraphicsContext.restoreGraphicsState()
            context.endPDFPage()
        }
        context.beginPDFPage(nil)
        context.fill(CGRect(x: 23, y: 40, width: 50, height: 50))
        context.endPDFPage()
        context.closePDF()
    }

    private func makeWorkbook(_ url: URL) throws {
        let archive = try Archive(url: url, accessMode: .create)
        let rows = (1...24_000).map { row in
            let cell = switch row {
            case 8_000: "harbor budget"
            case 24_000: "discarded marker"
            default: "Reference identical neutral placeholder content for testing lengthy spreadsheet rows in this workbook."
            }
            return "<row r=\"\(row)\"><c r=\"A\(row)\" t=\"inlineStr\"><is><t>\(cell)</t></is></c></row>"
        }.joined()
        let files = [
            "[Content_Types].xml": """
                <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
                <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
                <Default Extension="xml" ContentType="application/xml"/>
                <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>
                <Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
                </Types>
                """,
            "_rels/.rels": """
                <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
                <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>
                </Relationships>
                """,
            "xl/workbook.xml": """
                <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
                <sheets><sheet name="Budget" sheetId="1" r:id="rId1"/></sheets>
                </workbook>
                """,
            "xl/_rels/workbook.xml.rels": """
                <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
                <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>
                </Relationships>
                """,
            "xl/worksheets/sheet1.xml": """
                <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>\(rows)</sheetData></worksheet>
                """
        ]
        for (path, xml) in files {
            let bytes = Data(xml.utf8)
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(bytes.count), compressionMethod: .deflate) { position, size in
                let start = Int(position)
                return bytes.subdata(in: start..<(start + size))
            }
        }
    }

    private func decode(_ value: String) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any])
    }
}
#endif
