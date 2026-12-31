import Foundation
import XCTest
@testable import NoikosDesktop

final class ChatSkillScopeTests: XCTestCase {
    @MainActor func testAuthoredSettingsCannotChangeDuringActivationFromAnExistingChat() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appending(path: suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }

        let library = SkillLibrary(directory: directory, bundledDirectory: nil, defaults: defaults)
        let id = try library.save(SkillDraft(title: "Fixture", summary: "Fixture", instructions: "Original instructions.",
                                             source: .facts))
        let scope = library.chatSkills()
        let call = ToolCall(name: SkillLibrary.activationName, arguments: ["name": id])
        let file = try XCTUnwrap(library.fileLocation(for: id))
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])

        func edit(_ key: String, _ value: Any) throws {
            var record = original
            record[key] = value
            try JSONSerialization.data(withJSONObject: record).write(to: file, options: .atomic)
        }

        try edit("instructions", "Updated instructions.")
        let unchanged = try library.withConversationSkills(scope) { try library.activate(call) }
        XCTAssertEqual(unchanged.instructions, "Original instructions.")
        XCTAssertEqual(unchanged.source, .facts)
        XCTAssertEqual(try library.activate(call).instructions, "Updated instructions.")

        let changes: [(String, Any)] = [
            ("source", ToolGroup.files.rawValue),
            ("uses", ["library_read"]),
            ("cardSkillID", "another_card")
        ]
        for (key, value) in changes {
            try edit(key, value)
            XCTAssertNoThrow(try library.activate(call))
            try library.withConversationSkills(scope) {
                // The in-memory catalog still agrees with the starting scope.
                XCTAssertTrue(library.isEnabled(id))
                XCTAssertThrowsError(try library.activate(call))
                XCTAssertThrowsError(try library.activateTextOnly(id))
            }
        }
        try edit("source", ToolGroup.files.rawValue)
        library.reload()
        XCTAssertThrowsError(try library.withConversationSkills(scope) { try library.activate(call) })
        let updatedScope = library.chatSkills()
        let updated = try library.withConversationSkills(updatedScope) { try library.activate(call) }
        XCTAssertEqual(updated.source, .files)
    }

    @MainActor func testFolderEditsRequireANewChatEvenBeforeReload() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appending(path: suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let folder = directory.appending(path: "fixture")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let manifest = folder.appending(path: "manifest.json")
        let html = folder.appending(path: "card.html")
        let original = """
        {"title":"Fixture","description":"Example","artifact":{"tool":"render_fixture","template":"card.html","schema":{"type":"object"}}}
        """
        try original.write(to: manifest, atomically: true, encoding: .utf8)
        try "<p>Original</p>".write(to: html, atomically: true, encoding: .utf8)
        try "Instructions".write(to: folder.appending(path: "skill.md"), atomically: true, encoding: .utf8)
        let library = SkillLibrary(directory: directory, bundledDirectory: nil, defaults: defaults)
        let id = try library.save(SkillDraft(title: "Workflow", summary: "Use fixture", instructions: "Show the card.",
                                             cardSkillID: "fixture"))
        let scope = try JSONDecoder().decode([String: SkillLibrary.ChatSkill].self, from: JSONEncoder().encode(library.chatSkills()))
        let calls = ["fixture", id].map { ToolCall(name: SkillLibrary.activationName, arguments: ["name": $0]) }
        try library.withConversationSkills(scope) {
            for call in calls {
                let active = try library.activate(call)
                XCTAssertTrue(try active.render([:]).html.contains("Original"))
            }
            try "<p>Edited</p>".write(to: html, atomically: true, encoding: .utf8)
            for call in calls { XCTAssertThrowsError(try library.activate(call)) }
            try "<p>Original</p>".write(to: html, atomically: true, encoding: .utf8)
            try FileManager.default.removeItem(at: manifest)
            for call in calls { XCTAssertThrowsError(try library.activate(call)) }
        }
    }
}
