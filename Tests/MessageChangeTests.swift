import XCTest
@testable import SuperGemDesktop

final class MessageChangeTests: XCTestCase {
    func testRevisionsDiscardCompressedTextAndReplayOnlyTheActiveScope() throws {
        let earlier = ChatItem(user: true, text: "Other provider", context: "Other provider")
        var question = ChatItem(user: true, text: "Describe", context: "Old photo prompt")
        question.automaticPhotoRequest = true
        question.attachments = [Attachment(name: "image", text: "", jpeg: Data([1, 2]))]
        var answer = ChatItem(user: false, text: "Result", context: "Old card")
        answer.toolTurns = [Turn(role: "tool", text: "Old result")]
        answer.recentCard = .init(skillID: "quiz", callID: "old")
        let latest = ChatItem(user: true, text: "Latest", context: "Latest")
        var snapshot = ChatSnapshot(
            items: [earlier, ChatItem(user: false, text: "Private"), question, answer,
                    latest, ChatItem(user: false, text: "OK")],
            contextStart: 2, currentScope: "local",
            memory: ContextMemory(start: 4, summary: "Old photo prompt", compressions: 1,
                                  earlierRequests: ["Old photo prompt"]), usage: 450, generating: false)
        XCTAssertThrowsError(try snapshot.changeMessage(question, to: " \n"))
        _ = try snapshot.changeMessage(question, to: "New question")
        XCTAssertEqual(snapshot.memory.start, 2)
        XCTAssertTrue(snapshot.memory.summary.isEmpty && snapshot.memory.earlierRequests.isEmpty)
        XCTAssertEqual(snapshot.usage, 0)
        XCTAssertNil(snapshot.items[3].recentCard)
        XCTAssertTrue(snapshot.items[3].toolTurns.isEmpty)
        let turns = snapshot.memory.historicalTurns(snapshot.items, vision: true).map(\.1)
        XCTAssertEqual(turns.map(\.text), ["New question", "Result"])
        XCTAssertEqual(turns.first?.images, [Data([1, 2])])
        _ = try snapshot.changeMessage(earlier, to: nil)
        _ = try snapshot.changeMessage(snapshot.items[1], to: nil)
        XCTAssertEqual(snapshot.contextStart, 0)
        XCTAssertEqual(snapshot.memory.start, 0)
        XCTAssertEqual(snapshot.items.map(\.text), ["New question", "Result", "Latest", "OK"])
    }

    @MainActor func testFailedSaveLeavesOriginalEditableAndPreservesLaterRows() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let engine = ScriptedEngine([{ _, _ in Reply(text: "First") }, { _, _ in Reply(text: "Second") }])
        let app = data.workspace(engine)
        app.chat.toolsEnabled = false
        for text in ["Question one", "Question two"] {
            app.chat.draft = text
            app.submit()
            try await data.wait { !app.chat.busy }
        }
        await app.chat.saveForBackground()
        let directory = data.root.appending(path: "conversations/\(app.tab.id.uuidString)")
        let index = directory.appending(path: "Index.plist")
        let backup = directory.appending(path: "Saved.plist")
        let files = FileManager.default
        let messages = app.chat.messages
        let question = try XCTUnwrap(messages.first)
        let answer = try XCTUnwrap(messages.dropFirst().first)
        try files.moveItem(at: index, to: backup)
        try files.createDirectory(at: index, withIntermediateDirectories: false)
        do {
            try await app.deleteMessage(question)
            XCTFail("Should reject a failed manifest write")
        } catch { }
        XCTAssertEqual(app.chat.messages.map(\.id), messages.map(\.id))
        XCTAssertEqual(app.conversations.first?.title, "Question one")
        try files.removeItem(at: index)
        try files.moveItem(at: backup, to: index)
        XCTAssertEqual(try ChatStore(directory: directory).load()?.items.map(\.id), messages.map(\.id))
        try await app.deleteMessage(question)
        try await app.deleteMessage(answer)
        let restored = data.workspace(engine)
        await restored.chat.waitForHistory()
        XCTAssertEqual(restored.chat.messages.map(\.id), messages.dropFirst(2).map(\.id))
        XCTAssertEqual(restored.conversations.first?.title, "Question two")
    }

    @MainActor func testEditsPersistAndChangeTheNextPromptWithoutSubmittingTheDraft() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let engine = ScriptedEngine([
            { _, _ in Reply(text: "Original answer") },
            { messages, _ in
                XCTAssertTrue(messages.contains { $0.role == "user" && $0.text.contains("Revised question") })
                XCTAssertTrue(messages.contains { $0.role == "assistant" && $0.text == "Revised answer" })
                XCTAssertFalse(messages.contains { $0.text.contains("Original question") || $0.text.contains("Original answer") })
                XCTAssertTrue(messages.last?.text.contains("Follow up") == true)
                return Reply(text: "Follow-up answer")
            }
        ])
        let app = data.workspace(engine)
        app.chat.toolsEnabled = false
        app.chat.draft = "Original question"
        app.submit()
        try await data.wait { !app.chat.busy }
        XCTAssertEqual(app.conversations.first?.title, "Original question")
        let original = app.chat.messages
        XCTAssertEqual(original.map(\.text), ["Original question", "Original answer"])
        let question = try XCTUnwrap(original.first)
        let reply = try XCTUnwrap(original.last)

        let attachment = Attachment(name: "draft.txt", text: "Unsent document")
        app.chat.draft = "Unsent draft"
        app.chat.attachments = [attachment]
        try await app.editMessage(question, text: "Revised question")
        try await app.editMessage(reply, text: "Revised answer")

        XCTAssertEqual(app.chat.messages.map(\.id), original.map(\.id))
        XCTAssertEqual(app.chat.messages.map(\.text), ["Revised question", "Revised answer"])
        XCTAssertTrue(app.chat.messages.allSatisfy { $0.editedAt != nil })
        XCTAssertEqual(app.conversations.first?.title, "Revised question")
        XCTAssertEqual(app.chat.draft, "Unsent draft")
        XCTAssertEqual(app.chat.attachments.map(\.id), [attachment.id])
        XCTAssertFalse(app.chat.busy)

        let reopened = data.workspace(engine)
        await reopened.chat.waitForHistory()
        XCTAssertEqual(reopened.tab.id, app.tab.id)
        XCTAssertEqual(reopened.chat.messages.map(\.text), ["Revised question", "Revised answer"])
        XCTAssertEqual(reopened.chat.messages.map(\.editedAt), app.chat.messages.map(\.editedAt))
        XCTAssertEqual(reopened.conversations.first?.title, "Revised question")
        reopened.chat.toolsEnabled = false
        reopened.chat.draft = "Follow up"
        reopened.submit()
        try await data.wait { !reopened.chat.busy }
        XCTAssertEqual(reopened.chat.messages.last?.text, "Follow-up answer")
        await reopened.chat.saveForBackground()
    }

    @MainActor func testDeletingEitherRoleKeepsItsPartnerAndPreservesAnExplicitTitle() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let engine = ScriptedEngine([
            { _, _ in Reply(text: "Keep the first answer") },
            { _, _ in Reply(text: "Remove the second answer") },
            { messages, _ in
                XCTAssertTrue(messages.contains { $0.role == "assistant" && $0.text == "Keep the first answer" })
                XCTAssertTrue(messages.contains { $0.role == "user" && $0.text.contains("Revised second question") })
                XCTAssertFalse(messages.contains {
                    $0.text.contains("Remove the first question") || $0.text.contains("Remove the second answer")
                })
                return Reply(text: "Follow-up answer")
            }
        ])
        let app = data.workspace(engine)
        app.chat.toolsEnabled = false
        for question in ["Remove the first question", "Keep the second question"] {
            app.chat.draft = question
            app.submit()
            try await data.wait { !app.chat.busy }
        }
        let original = app.chat.messages
        XCTAssertEqual(original.map(\.user), [true, false, true, false])
        let first = try XCTUnwrap(original.first)
        let second = try XCTUnwrap(original.dropFirst(2).first)
        let last = try XCTUnwrap(original.last)

        let attachment = Attachment(name: "draft.txt", text: "Unsent document")
        app.chat.draft = "Unsent draft"
        app.chat.attachments = [attachment]
        try await app.deleteMessage(first)
        XCTAssertEqual(app.chat.messages.map(\.id), original.dropFirst().map(\.id))
        XCTAssertEqual(app.conversations.first?.title, "Keep the second question")
        app.rename(app.tab.id, to: "My conversation")
        try await app.editMessage(second, text: "Revised second question")
        try await app.deleteMessage(last)
        XCTAssertEqual(app.chat.messages.map(\.text), ["Keep the first answer", "Revised second question"])
        XCTAssertEqual(app.conversations.first?.title, "My conversation")
        XCTAssertEqual(app.chat.draft, "Unsent draft")
        XCTAssertEqual(app.chat.attachments.map(\.id), [attachment.id])

        let reopened = data.workspace(engine)
        await reopened.chat.waitForHistory()
        XCTAssertEqual(reopened.tab.id, app.tab.id)
        XCTAssertEqual(reopened.conversations.first?.title, "My conversation")
        XCTAssertEqual(reopened.chat.messages.map(\.text), ["Keep the first answer", "Revised second question"])
        reopened.chat.toolsEnabled = false
        reopened.chat.draft = "Follow up"
        reopened.submit()
        try await data.wait { !reopened.chat.busy }
        XCTAssertEqual(reopened.chat.messages.last?.text, "Follow-up answer")
        XCTAssertEqual(reopened.conversations.first?.title, "My conversation")
        await reopened.chat.saveForBackground()
    }

    @MainActor func testDeletingPhotoMessagePrunesOnlyTheStoredCopyAndThenClearsHistory() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let engine = ScriptedEngine([])
        let id = data.workspace(engine).tab.id
        let originalURL = data.root.appending(path: "original.webp")
        let image = try XCTUnwrap(Data(base64Encoded:
            "UklGRjAAAABXRUJQVlA4ICQAAABwAQCdASoBAAEAAgA0JZgCdAF1AAD+771X9wfqD+IHoMONAAA="))
        try image.write(to: originalURL)
        let photo = try Attachment.read(originalURL)
        let question = ChatItem(user: true, text: "Photo message", attachments: [photo])
        let reply = ChatItem(user: false, text: "Photo reply")
        let directory = data.root.appending(path: "conversations/\(id.uuidString)")
        let storedURL = directory.appending(path: photo.id.uuidString + ".jpeg")
        let snapshot = ChatSnapshot(items: [question, reply], contextStart: 0, currentScope: "local",
                                    memory: ContextMemory(), usage: 0, generating: false)
        let store = ChatStore(directory: directory)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            store.save(snapshot, changedFrom: 0) { continuation.resume(with: $0) }
        }
        XCTAssertEqual(try Data(contentsOf: storedURL), try XCTUnwrap(photo.jpeg))

        let app = data.workspace(engine)
        await app.chat.waitForHistory()
        XCTAssertEqual(app.tab.id, id)
        XCTAssertEqual(app.conversations.map(\.id), [id])
        try await app.deleteMessage(try XCTUnwrap(app.chat.messages.first))
        XCTAssertEqual(app.chat.messages.map(\.id), [reply.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: storedURL.path))
        XCTAssertEqual(try Data(contentsOf: originalURL), image)

        app.chat.draft = "Unsent draft"
        try await app.deleteMessage(try XCTUnwrap(app.chat.messages.last))
        XCTAssertTrue(app.chat.messages.isEmpty)
        XCTAssertTrue(app.conversations.isEmpty)
        XCTAssertEqual(app.chat.draft, "Unsent draft")
        let reopened = data.workspace(engine)
        await reopened.chat.waitForHistory()
        XCTAssertTrue(reopened.chat.messages.isEmpty)
        XCTAssertTrue(reopened.conversations.isEmpty)
        XCTAssertEqual(try Data(contentsOf: originalURL), image)
    }

    @MainActor func testMessageChangesRejectBusyAndDeletedTargets() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let engine = ScriptedEngine([
            { _, _ in Reply(text: "First answer") },
            { _, _ in Reply(text: "", calls: [.init(name: "fact_add", arguments: ["text": "Requires approval"])]) },
            { _, _ in Reply(text: "Second answer") }
        ])
        let app = data.workspace(engine)
        app.chat.toolsEnabled = true
        app.chat.draft = "First question"
        app.submit()
        try await data.wait { !app.chat.busy }
        let question = try XCTUnwrap(app.chat.messages.first)
        app.chat.draft = "Save a fact"
        app.submit()
        try await data.wait { app.chat.approval != nil || !app.chat.busy }
        XCTAssertNotNil(app.chat.approval)

        do {
            try await app.editMessage(question, text: "Busy edit")
            XCTFail("Edited a message during generation")
        } catch { }
        do {
            try await app.deleteMessage(question)
            XCTFail("Deleted a message during generation")
        } catch { }
        XCTAssertEqual(app.chat.messages.first?.text, "First question")
        app.chat.answer(false)
        try await data.wait { !app.chat.busy }

        try await app.editMessage(question, text: "Revised first question")
        do {
            try await app.deleteMessage(question)
            XCTFail("Deleted an edited message using the old version")
        } catch { }
        XCTAssertEqual(app.chat.messages.first?.text, "Revised first question")
        try await app.deleteMessage(try XCTUnwrap(app.chat.messages.first))
        do {
            try await app.editMessage(question, text: "Stale edit")
            XCTFail("Edited a deleted message")
        } catch { }
        XCTAssertEqual(app.chat.messages.first?.text, "First answer")
    }
}
