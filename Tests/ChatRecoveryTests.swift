import XCTest
@testable import SuperGemDesktop

@MainActor
final class ChatRecoveryTests: XCTestCase {
    private let files = FileManager.default

    private func sample() -> ChatSnapshot {
        ChatSnapshot(items: [
            ChatItem(user: true, text: "Old provider", context: "Old provider"),
            ChatItem(user: false, text: "Private"),
            ChatItem(user: true, text: "Photo", attachments: [Attachment(name: "Photo", text: "OCR", jpeg: Data([1, 2]))], context: "Photo"),
            ChatItem(user: false, text: "Description"),
            ChatItem(user: true, text: "Last question", context: "Last question"),
            ChatItem(user: false, text: "Last answer")
        ], contextStart: 2, currentScope: "local", memory: ContextMemory(start: 4, summary: "Description"),
           usage: 256, generating: false)
    }

    private func save(_ history: ChatSnapshot, to store: ChatStore, from row: Int = 0) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            store.save(history, changedFrom: row) { continuation.resume(with: $0) }
        }
    }

    private func rows(in folder: URL) throws -> [URL] {
        struct Order: Decodable { let rows: [UUID] }
        let data = try Data(contentsOf: folder.appending(path: "Index.plist"))
        return try PropertyListDecoder().decode(Order.self, from: data).rows.map { folder.appending(path: $0.uuidString + ".plist") }
    }

    func testMissingPrimaryAndTitleRestoreLatestEditsWithoutResurrectingDeletedPhoto() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let engine = ScriptedEngine([])
        let id = data.workspace(engine).tab.id
        let folder = data.root.appending(path: "conversations/\(id)")
        let original = sample()
        try await save(original, to: ChatStore(directory: folder))
        let app = data.workspace(engine)
        try await app.editMessage(original.items[5], text: "Edited")
        try await app.deleteMessage(original.items[2])
        let photo = original.items[2].attachments[0]
        XCTAssertFalse(files.fileExists(atPath: folder.appending(path: "\(photo.id).jpeg").path))
        let primary = folder.appending(path: "Index.plist")
        let backup = folder.appending(path: "Index.backup.plist")
        try files.removeItem(at: primary)
        try files.removeItem(at: folder.appending(path: "Title.plist"))

        let reopened = data.workspace(engine)
        XCTAssertEqual(reopened.conversations.map(\.id), [id])
        XCTAssertEqual(reopened.chat.messages.map(\.text), ["Old provider", "Private", "Description", "Last question", "Edited"])
        XCTAssertTrue(reopened.chat.items[2].removed == true)
        XCTAssertEqual(reopened.chat.contextStart, 2)
        XCTAssertEqual(try Data(contentsOf: primary), try Data(contentsOf: backup))
        XCTAssertNotNil(reopened.chat.error)
        XCTAssertNil(data.workspace(engine).chat.error)
    }

    func testMissingIndexesPreserveLooseFilesAndBlockOnlyTheAffectedChat() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let engine = ScriptedEngine([])
        let id = data.workspace(engine).tab.id
        let folder = data.root.appending(path: "conversations/\(id)")
        try await save(sample(), to: ChatStore(directory: folder))
        let app = data.workspace(engine)
        app.rename(id, to: "Damaged")
        for file in ["Index.plist", "Index.backup.plist"] { try files.removeItem(at: folder.appending(path: file)) }
        let entries = try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let contents = try entries.map { try Data(contentsOf: $0) }
        XCTAssertEqual(entries.count(where: { $0.pathExtension == "jpeg" }), 1)
        let reopened = data.workspace(engine)
        XCTAssertTrue(reopened.chat.hasUnavailableHistory)
        reopened.chat.draft = "Do not overwrite"
        reopened.chat.send()
        XCTAssertTrue(reopened.chat.items.isEmpty)
        await reopened.newChat()
        XCTAssertNotEqual(reopened.tab.id, id)
        XCTAssertFalse(reopened.chat.hasUnavailableHistory)
        XCTAssertEqual(try entries.map { try Data(contentsOf: $0) }, contents)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path).count, entries.count)
    }

    func testBrokenRowsKeepTheirSlotsButNeverReachTheModelOrLoseOriginalsOnEdit() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let folder = data.root.appending(path: "chat")
        let original = sample()
        try await save(original, to: ChatStore(directory: folder))
        let paths = try rows(in: folder)
        try files.removeItem(at: paths[0])
        let invalid = Data("invalid".utf8)
        try invalid.write(to: paths[3])
        let session = data.session(ScriptedEngine([]))
        XCTAssertFalse(session.hasUnavailableHistory)
        XCTAssertEqual(session.items.map(\.id), original.items.map(\.id))
        XCTAssertEqual(session.items.indices.filter { session.items[$0].unavailable == true }, [0, 3])
        XCTAssertTrue(session.memory.summary.isEmpty)
        XCTAssertEqual(session.memory.historicalTurns(session.items, vision: true, includingLatest: true).map { $0.1.text },
                       ["Last question", "Last answer"])
        try await session.changeMessage(original.items[2], to: "Updated question")
        let restored = data.session(ScriptedEngine([]))
        XCTAssertEqual(restored.items[2].text, "Updated question")
        XCTAssertEqual(restored.items[3].id, original.items[3].id)
        XCTAssertEqual(restored.items[3].unavailable, true)
        XCTAssertEqual(try Data(contentsOf: paths[3]), invalid)
        XCTAssertEqual(restored.items[2].attachments.first?.jpeg, Data([1, 2]))
        let photo = original.items[2].attachments[0]
        try await restored.changeMessage(restored.items[2], to: nil)
        XCTAssertFalse(files.fileExists(atPath: folder.appending(path: "\(photo.id).jpeg").path))
        XCTAssertEqual(try Data(contentsOf: paths[3]), invalid)
    }

    func testCleanupLeavesUnreadableHistoryUntouchedAndMissingPhotoCanReturnAfterAnEdit() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let folder = data.root.appending(path: "ChatHistory")
        let history = sample()
        try await save(history, to: ChatStore(directory: folder))
        let paths = try rows(in: folder)
        let photo = history.items[2].attachments[0]
        let url = folder.appending(path: "\(photo.id).jpeg")
        let original = try Data(contentsOf: paths[2])
        let savedAnswer = try Data(contentsOf: paths[5])
        try Data([1]).write(to: paths[5])
        try files.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: url.path)
        let cleanup = StorageMaintenance.cleanOldAttachments(in: data.root)
        XCTAssertTrue(cleanup.incomplete)
        XCTAssertEqual(cleanup.reclaimed, 0)
        XCTAssertEqual(try Data(contentsOf: url), photo.jpeg)
        XCTAssertEqual(try Data(contentsOf: paths[2]), original)

        try savedAnswer.write(to: paths[5])
        try files.removeItem(at: url)
        let session = data.session(ScriptedEngine([]), history: "ChatHistory")
        XCTAssertEqual(session.items[2].attachments.first?.photoUnavailable, true)
        try await session.changeMessage(session.items[3], to: "Reviewed")
        try XCTUnwrap(photo.jpeg).write(to: url)
        let restored = try XCTUnwrap(ChatStore(directory: folder).load())
        XCTAssertEqual(restored.items[2].attachments.first?.jpeg, photo.jpeg)
        XCTAssertNil(restored.items[2].attachments.first?.photoUnavailable)
    }

    func testUnknownProviderBoundaryIsDisplayedButExcludedFromFuturePrompts() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let folder = data.root.appending(path: "chat")
        let history = sample()
        try await save(history, to: ChatStore(directory: folder))
        let url = folder.appending(path: "Index.plist")
        var index = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
        index.removeValue(forKey: "currentScope")
        try PropertyListSerialization.data(fromPropertyList: index, format: .binary, options: 0).write(to: url)
        try files.removeItem(at: folder.appending(path: "Index.backup.plist"))
        let session = data.session(ScriptedEngine([]))
        XCTAssertEqual(session.items.map(\.id), history.items.map(\.id))
        session.prepareContext(for: nil)
        XCTAssertEqual(session.contextStart, history.items.count)
        XCTAssertTrue(session.memory.historicalTurns(session.items, vision: true, includingLatest: true).isEmpty)
        XCTAssertTrue(session.memory.summary.isEmpty)
    }

    func testFailedMirrorWritePreservesBothRevisionsAndNextOpenHealsTheMirror() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let folder = data.root.appending(path: "chat")
        let store = ChatStore(directory: folder)
        var history = sample()
        try await save(history, to: store)
        let first = try rows(in: folder)
        let backup = folder.appending(path: "Index.backup.plist")
        try files.removeItem(at: backup)
        try files.createDirectory(at: backup, withIntermediateDirectories: false)
        history.items[5].text = "Fresh answer"
        do {
            try await save(history, to: store, from: 5)
            XCTFail("Checkpoint must surface a failed mirror write")
        } catch { }
        let second = try rows(in: folder)
        XCTAssertNotEqual(first.last, second.last)
        XCTAssertTrue((first + second).allSatisfy { files.fileExists(atPath: $0.path) })
        try files.removeItem(at: backup)
        XCTAssertEqual(try ChatStore(directory: folder).load()?.items.last?.text, "Fresh answer")
        XCTAssertEqual(try Data(contentsOf: backup), try Data(contentsOf: folder.appending(path: "Index.plist")))
    }
}
