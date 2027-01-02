import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import NoikosDesktop

final class FolderChangesTests: XCTestCase {
    func testLibraryDisplayNameFollowsTheRootID() {
        let local = DocumentSource.local
        let external = DocumentSource(id: "source-picked", name: "Library", kind: .folder, enabled: true, bookmark: nil)
        XCTAssertEqual(ChatFolder(local, fromLibrary: true).name, "Документы Noikos")
        XCTAssertEqual(DocumentSource.displayName(for: "local/plan.txt", source: local.name), local.displayName)
        XCTAssertEqual(ChatFolder(external, fromLibrary: true).name, "Library")
        XCTAssertEqual(DocumentSource.displayName(for: "source-picked/plan.txt", source: external.name), "Library")
    }

    #if canImport(NoikosSearchKit) && NOIKOS_DOCUMENT_INDEX
    private static let samplePNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"

    @MainActor
    func testReadingAPictureInChatOnlyPersistsAReference() async throws {
        let fileName = "Эскиз.png"
        let fixture = try ChatFixture()
        defer { fixture.close() }
        try await fixture.withModel()
        let png = try XCTUnwrap(Data(base64Encoded: Self.samplePNG))
        let local = fixture.hub.documents.localURL
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try png.write(to: local.appending(path: fileName))
        let engine = ScriptedEngine([
            { _, tools in
                XCTAssertTrue(tools.contains { $0.name == "library_read" })
                return Reply(text: "", calls: [.init(name: "library_read", arguments: ["path": fileName])])
            },
            { messages, _ in
                let result = try XCTUnwrap(messages.last?.text)
                XCTAssertTrue(result.contains("image"))
                XCTAssertFalse(result.contains(local.path))
                XCTAssertFalse(result.contains("iVBOR"))
                return Reply(text: "Открываю.")
            }
        ])
        let chat = fixture.session(engine)
        defer { chat.stop() }
        chat.toolsEnabled = true
        chat.bindFolder(to: UUID(), defaults: fixture.defaults)
        chat.selectFolder(.local)
        chat.draft = "Покажи файл Эскиз.png"
        chat.send()
        try await fixture.wait { !chat.busy }
        let reply = try XCTUnwrap(chat.items.last)
        XCTAssertEqual(reply.text, "Открываю.")
        XCTAssertNil(reply.fileSearchNote)
        let stored = try JSONEncoder().encode(reply)
        XCTAssertFalse(String(decoding: stored, as: UTF8.self).contains("iVBOR"))
        let restored = try JSONDecoder().decode(ChatItem.self, from: stored)
        let photo = try XCTUnwrap(restored.fileEvidence?.first { $0.photo != nil })
        XCTAssertEqual(photo.name, fileName)
        XCTAssertTrue(chat.canShowPhoto(photo))
        let bytes = try await chat.photoData(for: photo)
        XCTAssertEqual(bytes, png)
        chat.updateFolder(nil)
        XCTAssertFalse(chat.canShowPhoto(photo))
        do {
            _ = try await chat.photoData(for: photo)
            XCTFail("Photo remained available after disconnecting its source")
        } catch { }
        chat.selectFolder(.local)
        try chat.hub.documents.setEnabled(false, id: DocumentSource.localID)
        XCTAssertFalse(chat.canShowPhoto(photo))
    }

    @MainActor
    func testPhotoSurvivesRelocationAndMetadataChangesButNotReplacement() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appending(path: "OldContainer")
        let updated = root.appending(path: "NewContainer")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: false)
        let png = try XCTUnwrap(Data(base64Encoded: Self.samplePNG))
        try png.write(to: library.appending(path: "old.png"))
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let documents = DocumentSources(defaults: defaults, localURL: library, indexURL: root.appending(path: "index.sqlite"))
        var evidence: FileEvidence?
        _ = try await documents.execute(name: "library_read", path: "local/old.png", query: "", offset: 0) { evidence = $0 }
        let reference = try XCTUnwrap(evidence)
        try FileManager.default.moveItem(at: library, to: updated)
        let file = updated.appending(path: "old.png")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        XCTAssertEqual(try ReadOnlyLibrary.photoData(for: reference, source: .local, localURL: updated), png)
        try png.write(to: file, options: .atomic)
        XCTAssertThrowsError(try ReadOnlyLibrary.photoData(for: reference, source: .local, localURL: updated))
    }

    @MainActor
    func testFolderPhotoSearchUsesTheNameAndNoPixelContent() async throws {
        let local = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: local) }
        let library = local.appending(path: "Photos")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: false)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let documents = DocumentSources(defaults: defaults, localURL: library, indexURL: local.appending(path: "photos.sqlite"))
        let file = library.appending(path: "Сиреневый двор.png")
        try XCTUnwrap(Data(base64Encoded: Self.samplePNG)).write(to: file)
        let hits = try await documents.searchDocuments("сиреневый двор", sources: [.local], limit: 6)
        XCTAssertFalse(hits.incomplete)
        XCTAssertEqual(hits.files.map(\.path), ["local/Сиреневый двор.png"])
        XCTAssertNil(hits.files.first?.line)
        let response = try await documents.executeInFolder(.local, name: "library_search", path: "",
            query: "сиреневый", offset: 0, cursor: "", resultBytes: 2_500)
        XCTAssertTrue(response.contains("Сиреневый двор.png"))
        XCTAssertFalse(response.contains("iVBOR"))
        try FileManager.default.removeItem(at: file)
        let removed = try await documents.searchDocuments("двор", sources: [.local], limit: 6)
        XCTAssertTrue(removed.files.isEmpty)
    }

    @MainActor
    func testLibraryImagesKeepOnlyScopedReferencesInTheChat() async throws {
        let root = try temporaryFolder()
        let suite = "LibraryImages." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let library = root.appending(path: "Library", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: false)
        let png = try XCTUnwrap(Data(base64Encoded: Self.samplePNG))
        let image = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil).flatMap {
            CGImageSourceCreateImageAtIndex($0, 0, nil)
        })
        let jpeg = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let first = library.appending(path: "a.png")
        let second = library.appending(path: "b.jpg")
        try png.write(to: first)
        try (jpeg as Data).write(to: second)
        try XCTUnwrap(Data(base64Encoded: "UklGRhwAAABXRUJQVlA4TA8AAAAvAAAAAAcQ/Y/+ByKi/wEA")).write(to: library.appending(path: "c.webp"))
        let outside = root.appending(path: "outside.png")
        try png.write(to: outside)
        try FileManager.default.createSymbolicLink(at: library.appending(path: "link.png"), withDestinationURL: outside)

        let documents = DocumentSources(defaults: defaults, localURL: library, indexURL: root.appending(path: "index.sqlite"))
        var gallery: [FileEvidence] = []
        let modelResult = try await documents.execute(name: "library_read", path: "local/a.png", query: "", offset: 0) {
            gallery.append($0)
        }
        let response = try decode(modelResult)
        XCTAssertEqual(Set(response.keys), ["kind", "text"])
        XCTAssertEqual(response["kind"] as? String, "image")
        XCTAssertTrue(FileEvidence.fromResult(modelResult, tool: "library_read").isEmpty)
        _ = try await documents.executeInFolder(.local, name: "library_read", path: "b.jpg", query: "",
                                                offset: 0, cursor: "", resultBytes: 500) { gallery.append($0) }
        _ = try await documents.executeInFolder(.local, name: "library_read", path: "c.webp", query: "",
                                                offset: 0, cursor: "", resultBytes: 500) { gallery.append($0) }
        XCTAssertEqual(gallery.map(\.path), ["local/a.png", "local/b.jpg", "local/c.webp"])
        XCTAssertEqual(gallery.map { $0.photo?.fromChatFolder }, [false, true, true])
        for photo in gallery {
            let bytes = try ReadOnlyLibrary.photoData(for: photo, source: .local, localURL: library)
            XCTAssertNotNil(CGImageSourceCreateWithData(bytes as CFData, nil))
        }

        var reply = ChatItem(user: false)
        let textFiles = (0..<16).map { FileEvidence(source: "Library", path: "local/\($0).md", line: nil, text: "excerpt", read: false) }
        reply.recordFiles(textFiles)
        reply.recordFiles(gallery)
        reply.recordFiles(gallery)
        XCTAssertEqual(reply.fileEvidence, textFiles + gallery)
        XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: library.path)), ["a.png", "b.jpg", "c.webp", "link.png"])

        await rejects { _ = try await documents.execute(name: "library_read", path: "local/link.png", query: "", offset: 0) }
        await rejects { _ = try await documents.execute(name: "library_read", path: "local/../outside.png", query: "", offset: 0) }
        try png.write(to: first, options: .atomic)
        let previous = try XCTUnwrap(gallery.first)
        await rejects { _ = try ReadOnlyLibrary.photoData(for: previous, source: .local, localURL: library) }
        try documents.setEnabled(false, id: DocumentSource.localID)
        await rejects { _ = try await documents.execute(name: "library_read", path: "local/a.png", query: "", offset: 0) }
    }
    #endif

    @MainActor
    func testUnavailableChatFolderKeepsTheChatUsableAndScoped() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        try await fixture.withModel()
        let folder = fixture.root.appending(path: "Рабочая")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let documents = fixture.hub.documents
        try await documents.add([folder], kind: .folder)
        let source = try XCTUnwrap(documents.sources.first(where: { !$0.isLocal }))
        let local = documents.localURL
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try "Данные из другой папки: ZX771".write(to: local.appending(path: "План.txt"), atomically: true, encoding: .utf8)

        let engine = ScriptedEngine([{ messages, tools in
            let prompt = messages.last?.text ?? ""
            XCTAssertTrue(prompt.contains("Папка чата недоступна"))
            XCTAssertTrue(prompt.contains("Данные из плана?"))
            XCTAssertFalse(prompt.contains("ZX771"))
            XCTAssertFalse(tools.contains { ToolGroup.files.includes($0) || FolderChanges.handles($0.name) })
            return Reply(text: "Ответ без файлов.")
        }])
        let chat = fixture.session(engine)
        defer { chat.stop() }
        let id = UUID()
        chat.toolsEnabled = true
        chat.bindFolder(to: id, defaults: fixture.defaults)
        chat.selectFolder(source)
        chat.setFolderEditing(true)
        try documents.setEnabled(false, id: source.id)

        chat.draft = "Данные из плана?"
        chat.send()
        try await fixture.wait { !chat.busy }
        XCTAssertEqual(chat.items.last?.text, "Ответ без файлов.")
        XCTAssertTrue(chat.items.last?.fileSearchNote?.contains("Папка чата недоступна") == true)
        XCTAssertTrue(chat.items.last?.fileEvidence?.isEmpty == true)
        XCTAssertEqual(ChatFolder.saved(for: id, in: fixture.defaults), chat.chatFolder)
        XCTAssertEqual(chat.chatFolder?.allowsEdits, true)

        let lookup = Task { try await chat.lookupFolder(question: "План?", limit: 8192, historyStart: 0) }
        lookup.cancel()
        do {
            _ = try await lookup.value
            XCTFail("Cancelled folder search unexpectedly returned")
        } catch is CancellationError {}

        try documents.setEnabled(true, id: source.id)
        XCTAssertEqual(chat.selectedFolder, source)
        XCTAssertTrue(chat.conversationToolSpecs().contains { FolderChanges.handles($0.name) })
    }

    @MainActor
    func testChatFolderReviewCanDeclineAndApproveAnActualBatch() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        try await fixture.withModel()
        let folder = fixture.root.appending(path: "Рабочая")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let id = UUID()
        let path = "Лодка/Сумма.txt"
        let file = folder.appending(path: path)
        let create = ToolCall(name: "write_files", arguments: ["files": [
            ["path": path, "text": "Стоимость 15"], ["path": "Лодка/Место.md", "text": "Север"]]])
        let engine = ScriptedEngine([
            { _, tools in
                XCTAssertTrue(tools.contains { $0.name == "write_files" })
                return Reply(text: "", calls: [create])
            },
            { messages, _ in
                XCTAssertTrue(messages.last?.text.contains("applied") == true)
                return Reply(text: "Записано.")
            },
            { messages, _ in
                XCTAssertTrue(messages.contains { $0.text.contains("Создан · " + path) })
                XCTAssertFalse(messages.contains { $0.calls.contains { $0.name == "write_files" } })
                return Reply(text: "", calls: [.init(name: "edit_file", arguments: [
                    "path": path, "old_text": "15", "new_text": "35"])])
            }
        ])
        let chat = fixture.session(engine)
        defer { chat.stop() }
        chat.toolsEnabled = true
        chat.bindFolder(to: id, defaults: fixture.defaults)
        try await chat.attachFolder(folder)
        XCTAssertFalse(chat.conversationToolSpecs().contains { FolderChanges.handles($0.name) })
        chat.setFolderEditing(true)
        XCTAssertEqual(ChatFolder.saved(for: id, in: fixture.defaults)?.allowsEdits, true)
        chat.draft = "Сделай файлы."
        chat.send()
        try await fixture.wait { chat.approval != nil || !chat.busy }
        XCTAssertEqual(chat.approval?.files.map(\.path), [path, "Лодка/Место.md"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        chat.answer(true)
        try await fixture.wait { !chat.busy }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "Стоимость 15")
        XCTAssertEqual(chat.items.last?.completedWriteIDs, [create.id])
        chat.draft = "Измени сумму."
        chat.send()
        try await fixture.wait { chat.approval != nil || !chat.busy }
        XCTAssertEqual(chat.approval?.files.first?.after, "Стоимость 35")
        chat.answer(false)
        try await fixture.wait { !chat.busy }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "Стоимость 15")
        XCTAssertEqual(chat.items.last?.activities.last?.writeState, .declined)
        chat.setFolderEditing(false)
        XCTAssertFalse(chat.conversationToolSpecs().contains { FolderChanges.handles($0.name) })
    }

    @MainActor
    func testPreviewCreatesNothingAndApprovedBatchCreatesSubfolders() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }

        let plan = try await prepareWrite(root, [("план/первый.txt", "Привет"), ("план/day/second.md", "")])
        XCTAssertEqual(plan.files.map(\.path), ["план/первый.txt", "план/day/second.md"])
        XCTAssertTrue(plan.files.allSatisfy { $0.before == nil })
        XCTAssertEqual(plan.files.map(\.after), ["Привет", ""])
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)

        let output = try await plan.apply()
        let result = try decode(output)
        XCTAssertEqual(result["status"] as? String, "applied")
        XCTAssertEqual(try String(contentsOf: root.appending(path: "план/первый.txt"), encoding: .utf8), "Привет")
        XCTAssertEqual(try Data(contentsOf: root.appending(path: "план/day/second.md")), Data())
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "план").path)
            .contains(where: { $0.hasPrefix(".noikos-change-") }))
    }

    @MainActor
    func testExactEditPreservesBOMLineEndingsAndMode() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "notes.txt")
        let bom = Data([0xef, 0xbb, 0xbf])
        let original = bom + Data("first\r\nThe exact note\r\nlast\r\n".utf8)
        try original.write(to: url)
        XCTAssertEqual(chmod(url.path, 0o640), 0)

        let plan = try await prepareEdit(root, path: "notes.txt", old: "exact note", new: "approved")
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(plan.files.first?.before, "\u{feff}first\r\nThe exact note\r\nlast\r\n")
        XCTAssertEqual(plan.files.first?.after, "\u{feff}first\r\nThe approved\r\nlast\r\n")

        let result = try decode(try await plan.apply())
        XCTAssertEqual(result["status"] as? String, "applied")
        XCTAssertEqual(try Data(contentsOf: url), bom + Data("first\r\nThe approved\r\nlast\r\n".utf8))
        var info = stat()
        XCTAssertEqual(lstat(url.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o640)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["notes.txt"])

        try Data("aaa".utf8).write(to: url)
        await rejects { _ = try await prepareEdit(root, path: "notes.txt", old: "aa", new: "x") }
        try Data("e\u{301}".utf8).write(to: url)
        await rejects { _ = try await prepareEdit(root, path: "notes.txt", old: "é", new: "x") }
        await rejects { _ = try await prepareEdit(root, path: "notes.txt", old: "", new: "x") }
        try Data([0xff, 0xfe, 0x00]).write(to: url)
        await rejects { _ = try await prepareEdit(root, path: "notes.txt", old: "x", new: "y") }
    }

    @MainActor
    func testConflictsAndCancellationPreserveOtherChanges() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "notes.txt")
        try Data("old".utf8).write(to: url)
        let edit = try await prepareEdit(root, path: "notes.txt", old: "old", new: "approved")
        try Data("someone saved this".utf8).write(to: url)
        await rejects { _ = try await edit.apply() }
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "someone saved this")

        let batch = try await prepareWrite(root, [("first.txt", "first"), ("second.txt", "second")])
        try Data("other new file".utf8).write(to: root.appending(path: "second.txt"))
        await rejects { _ = try await batch.apply() }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "first.txt").path))
        XCTAssertEqual(try String(contentsOf: root.appending(path: "second.txt"), encoding: .utf8), "other new file")

        let cancelled = try await prepareWrite(root, [("cancelled/new.txt", "no changes")])
        let task = Task { try await cancelled.apply() }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled write unexpectedly returned success")
        } catch is CancellationError { }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "cancelled").path))
    }

    @MainActor
    func testRejectsHiddenAliasesAndReplacedParentDirectories() async throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appending(path: "selected", directoryHint: .isDirectory)
        let outside = base.appending(path: "outside", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        let outsideFile = outside.appending(path: "private.txt")
        try Data("outside".utf8).write(to: outsideFile)
        try FileManager.default.createSymbolicLink(at: root.appending(path: "directory-link"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: root.appending(path: "file-link.txt"), withDestinationURL: outsideFile)
        try FileManager.default.linkItem(at: outsideFile, to: root.appending(path: "hard-link.txt"))
        let hidden = root.appending(path: "FinderHidden")
        try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: false)
        XCTAssertEqual(chflags(hidden.path, UInt32(UF_HIDDEN)), 0)

        for path in ["../outside/new.txt", "/absolute.txt", "a//b.txt", ".hidden.txt", "a/.hidden/b.txt",
                     "directory-link/new.txt", "FinderHidden/new.txt"] {
            await rejects { _ = try await prepareWrite(root, [(path, "rejected")]) }
        }
        for path in ["file-link.txt", "hard-link.txt", "directory-link/private.txt"] {
            await rejects { _ = try await prepareEdit(root, path: path, old: "outside", new: "rejected") }
        }
        await rejects { _ = try await prepareWrite(root, [("a.txt", "x"), ("A.TXT", "y")]) }
        await rejects { _ = try await prepareWrite(root, [("a", "x"), ("a/b", "y")]) }

        let missing = root.appending(path: "missing-library")
        await rejects { _ = try await prepareWrite(missing, [("safe.txt", "preview only")]) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))

        let subfolder = root.appending(path: "work", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: false)
        let prepared = try await prepareWrite(root, [("work/new.txt", "rejected")])
        try FileManager.default.moveItem(at: subfolder, to: root.appending(path: "former-work"))
        try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: false)
        await rejects { _ = try await prepared.apply() }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: subfolder.path).isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), ["private.txt"])
        XCTAssertEqual(try String(contentsOf: outsideFile, encoding: .utf8), "outside")
    }

    @MainActor
    func testLateFilesystemFailureReportsAppliedAndUntouchedFiles() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let blocked = root.appending(path: "blocked", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
        let plan = try await prepareWrite(root, [("first.txt", "applied"), ("blocked/second.txt", "blocked"),
                                                  ("third.txt", "not attempted")])

        XCTAssertEqual(chflags(blocked.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(blocked.path, 0) }
        let raw = try await plan.apply()
        let outcome = try decode(raw)
        XCTAssertEqual(outcome["status"] as? String, "partial")
        let files = try XCTUnwrap(outcome["files"] as? [[String: String]])
        XCTAssertEqual(files.compactMap { $0["status"] }, ["created", "failed", "not_applied"])
        XCTAssertEqual(try String(contentsOf: root.appending(path: "first.txt"), encoding: .utf8), "applied")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "blocked/second.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "third.txt").path))
    }

    @MainActor
    private func prepareWrite(_ root: URL, _ entries: [(String, String)]) async throws -> FolderChanges {
        let arguments = entries.map { ["path": $0.0, "text": $0.1] }
        return try await FolderChanges.prepare(ToolCall(name: "write_files", arguments: ["files": arguments]),
                                               folder: .local, localURL: root)
    }

    @MainActor
    private func prepareEdit(_ root: URL, path: String, old: String, new: String) async throws -> FolderChanges {
        try await FolderChanges.prepare(ToolCall(name: "edit_file", arguments: ["path": path, "old_text": old, "new_text": new]),
                                        folder: .local, localURL: root)
    }

    @MainActor
    private func rejects(_ operation: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await operation()
            XCTFail("Expected write to be rejected", file: (file), line: line)
        } catch { }
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    private func decode(_ source: String) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(source.utf8)) as? [String: Any])
    }
}
