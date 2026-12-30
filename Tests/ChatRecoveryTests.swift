import Combine
import XCTest
@testable import NoikosDesktop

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

    func testDamagedAnswerNeverRecoversFromAnotherScope() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let manager = FileManager.default
        defer { try? manager.removeItem(at: directory) }
        let store = ChatStore(directory: directory)
        var chat = sample()
        chat.generating = true
        let position = chat.items.count - 1
        try await save(chat, to: store)
        let index = directory.appending(path: "Index.plist")
        var data = try XCTUnwrap(try PropertyListSerialization.propertyList(
            from: Data(contentsOf: index), format: nil) as? [String: Any])
        var rows = try XCTUnwrap(data["rows"] as? [String])
        rows[position] = UUID().uuidString
        data["rows"] = rows
        data["currentScope"] = "remote.other"
        try PropertyListSerialization.data(fromPropertyList: data, format: .binary, options: 0).write(to: index)
        let restored = try XCTUnwrap(ChatStore(directory: directory).load())
        XCTAssertEqual(restored.items[position].unavailable, true)
        XCTAssertTrue(restored.items[position].text.isEmpty)
    }

    func testDamagedInterruptedAnswerRecoversReadableCheckpointFromOlderMirror() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let manager = FileManager.default
        defer { try? manager.removeItem(at: directory) }
        let store = ChatStore(directory: directory)
        var chat = sample()
        let position = chat.items.count - 1
        chat.generating = true
        chat.items[position].reasoning = "Old hidden reasoning"
        chat.items[position].toolTurns = [Turn(role: "tool", text: "Old result")]
        chat.items[position].text = "Начало длинного ответа. "
        try await save(chat, to: store)
        let savedAnswer = chat.items[position]
        let backup = directory.appending(path: "Index.backup.plist")
        let previousIndex = try Data(contentsOf: backup)
        try manager.removeItem(at: backup)
        try manager.createDirectory(at: backup, withIntermediateDirectories: false)
        try Data([1]).write(to: backup.appending(path: "keep"))

        chat.items[position].text += "Продолжение того же ответа."
        do {
            try await save(chat, to: store, from: position)
            XCTFail("The backup write should have failed")
        } catch {}
        let latestRows = try rows(in: directory)
        try Data([1, 2, 3]).write(to: latestRows[position])
        try manager.removeItem(at: backup)
        try previousIndex.write(to: backup)

        let recoveryStore = ChatStore(directory: directory)
        let recovered = try XCTUnwrap(recoveryStore.load())
        XCTAssertNotNil(recovered.recoveryNotice)
        XCTAssertEqual(recovered.items.map(\.id), chat.items.map(\.id))
        XCTAssertEqual(recovered.items[position].text, savedAnswer.text)
        XCTAssertTrue(recovered.items[position].toolTurns.isEmpty)
        XCTAssertTrue(recovered.items[position].reasoning.isEmpty)
        XCTAssertEqual(recovered.items[position].interruption, .closed)
        XCTAssertEqual(recovered.items[position].unavailable, true)

        var edited = recovered
        let pair = try edited.changeMessage(recovered.items[3], to: "Reviewed")
        let primary = directory.appending(path: "Index.plist")
        do {
            try manager.setAttributes([.immutable: true], ofItemAtPath: primary.path)
            defer { try? manager.setAttributes([.immutable: false], ofItemAtPath: primary.path) }
            do {
                _ = try await recoveryStore.saveChange(edited, pair: pair, previousCount: recovered.items.count,
                                                       removedAttachments: [])
                XCTFail("The primary index write should have failed")
            } catch {}
            XCTAssertEqual(try Data(contentsOf: backup), previousIndex)
        }
        let retry = ChatStore(directory: directory)
        let reopened = try XCTUnwrap(retry.load())
        XCTAssertEqual(reopened.items[3].text, recovered.items[3].text)
        XCTAssertEqual(reopened.items[position].id, savedAnswer.id)
        XCTAssertEqual(reopened.items[position].text, savedAnswer.text)
        try await retry.finishWrites(recovering: reopened)
        let settled = try XCTUnwrap(ChatStore(directory: directory).load())
        XCTAssertEqual(settled.items[position].text, savedAnswer.text)
        XCTAssertEqual(settled.items[position].interruption, .closed)
        XCTAssertEqual(settled.items[position].unavailable, true)
        XCTAssertNotNil(settled.recoveryNotice)
        let history = settled.memory.historicalTurns(settled.items, vision: false, includingLatest: true)
        XCTAssertFalse(history.isEmpty)
        XCTAssertFalse(history.contains { (position - 1...position).contains($0.0) })
        let original = directory.appending(path: "Recovery").appending(path: latestRows[position].lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: original), Data([1, 2, 3]))
    }

    func testLargeChatPublishesRecentPairsBeforeMakingHistoryWritable() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let engine = ScriptedEngine([])
        let id = data.workspace(engine).tab.id
        let folder = data.root.appending(path: "conversations/\(id)")
        var history = sample()
        for i in 0..<ChatStore.previewCount {
            history.items.append(ChatItem(user: true, text: "Question \(i)", context: "Question \(i)"))
            history.items.append(ChatItem(user: false, text: "Reply \(i)"))
        }
        try await save(history, to: ChatStore(directory: folder))
        let app = data.workspace(engine)
        let chat = app.chat
        XCTAssertTrue(chat.loadingHistory)
        XCTAssertFalse(app.navigationBlocked)
        XCTAssertTrue(app.blocked)
        var previews = [[UUID]]()
        let observation = chat.$historyPreview.compactMap { $0 }.filter { !$0.isEmpty }.sink { preview in
            previews.append(preview.map(\.id))
            XCTAssertTrue(chat.items.isEmpty)
            XCTAssertFalse(chat.historyAvailable)
            chat.draft = "Draft while reading"
            chat.send()
            XCTAssertFalse(chat.busy)
        }
        await chat.waitForHistory()
        observation.cancel()
        XCTAssertEqual(previews, [history.items.suffix(ChatStore.previewCount).map(\.id)])
        XCTAssertEqual(chat.draft, "Draft while reading")
        XCTAssertEqual(chat.messages.map(\.id), history.items.map(\.id))
        XCTAssertEqual(chat.contextStart, history.contextStart)
        XCTAssertEqual(chat.memory, history.memory)
        XCTAssertTrue(chat.historyAvailable)
        XCTAssertFalse(app.blocked)

        let openedAgain = data.workspace(engine)
        await openedAgain.newChat()
        XCTAssertNotEqual(openedAgain.tab.id, id)
        XCTAssertTrue(openedAgain.chat.items.isEmpty)
        await openedAgain.select(id)
        XCTAssertEqual(openedAgain.chat.items.map(\.id), history.items.map(\.id))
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
        await app.chat.waitForHistory()
        try await app.editMessage(original.items[5], text: "Edited")
        try await app.deleteMessage(original.items[2])
        let photo = original.items[2].attachments[0]
        XCTAssertFalse(files.fileExists(atPath: folder.appending(path: "\(photo.id).jpeg").path))
        let primary = folder.appending(path: "Index.plist")
        let backup = folder.appending(path: "Index.backup.plist")
        try files.removeItem(at: primary)
        try files.removeItem(at: folder.appending(path: "Title.plist"))

        let reopened = data.workspace(engine)
        await reopened.chat.waitForHistory()
        XCTAssertEqual(reopened.conversations.map(\.id), [id])
        XCTAssertEqual(reopened.chat.messages.map(\.text), ["Old provider", "Private", "Description", "Last question", "Edited"])
        XCTAssertTrue(reopened.chat.items[2].removed == true)
        XCTAssertEqual(reopened.chat.contextStart, 2)
        XCTAssertEqual(try Data(contentsOf: primary), try Data(contentsOf: backup))
        XCTAssertNotNil(reopened.chat.error)
        let verified = data.workspace(engine)
        await verified.chat.waitForHistory()
        XCTAssertNil(verified.chat.error)
    }

    func testMissingIndexesPreserveLooseFilesAndBlockOnlyTheAffectedChat() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let engine = ScriptedEngine([])
        let id = data.workspace(engine).tab.id
        let folder = data.root.appending(path: "conversations/\(id)")
        try await save(sample(), to: ChatStore(directory: folder))
        let app = data.workspace(engine)
        await app.chat.waitForHistory()
        app.rename(id, to: "Damaged")
        for file in ["Index.plist", "Index.backup.plist"] { try files.removeItem(at: folder.appending(path: file)) }
        let entries = try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let contents = try entries.map { try Data(contentsOf: $0) }
        XCTAssertEqual(entries.count(where: { $0.pathExtension == "jpeg" }), 1)
        let reopened = data.workspace(engine)
        await reopened.chat.waitForHistory()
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

    func testCleanupRetryAfterSecondRowWriteFailureCannotRestoreFirstPhotoOnEdit() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let folder = data.root.appending(path: "ChatHistory")
        var history = sample()
        let first = history.items[2].attachments[0]
        let second = Attachment(name: "Another", text: "Other OCR", jpeg: Data([3, 4]))
        history.items[4].attachments = [second]
        let store = ChatStore(directory: folder)
        try await save(history, to: store)
        let session = data.session(ScriptedEngine([]), history: "ChatHistory")
        let paths = try rows(in: folder)
        let photos = [first, second].map { folder.appending(path: "\($0.id).jpeg") }
        for photo in photos { try files.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: photo.path) }
        let original = try Data(contentsOf: paths[2])
        do {
            try files.setAttributes([.immutable: true], ofItemAtPath: paths[4].path)
            defer { try? files.setAttributes([.immutable: false], ofItemAtPath: paths[4].path) }
            let failed = try await session.cleanOldAttachments(in: data.root)
            XCTAssertTrue(failed.incomplete)
            XCTAssertEqual(failed.reclaimed, 0)
            XCTAssertEqual(try Data(contentsOf: paths[2]), original)
            XCTAssertTrue(photos.allSatisfy { files.fileExists(atPath: $0.path) })
        }

        // Simulate an interrupted pass in which the first reference had
        // already been removed, but the file and in-memory copy survived.
        try store.detachPhotos([first.id])
        let retried = try await session.cleanOldAttachments(in: data.root)
        XCTAssertFalse(retried.incomplete)
        XCTAssertEqual(retried.reclaimed, 4)
        try await session.changeMessage(session.items[3], to: "Edited")
        let reopened = try XCTUnwrap(ChatStore(directory: folder).load())
        XCTAssertTrue(reopened.items.flatMap(\.attachments).compactMap(\.jpeg).isEmpty)
        XCTAssertEqual(reopened.items[2].attachments[0].text, first.text)
        XCTAssertFalse(photos.contains { files.fileExists(atPath: $0.path) })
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
