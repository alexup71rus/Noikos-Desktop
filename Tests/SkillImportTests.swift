import Foundation
import XCTest
@testable import SuperGemDesktop

final class SkillImportTests: XCTestCase {
    @MainActor func testImportRejectsAuthoredIDClaimedSincePreview() async throws {
        let files = FileManager.default
        let scratch = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let intake = scratch.appending(path: "Intake", directoryHint: .isDirectory)
        try files.createDirectory(at: intake, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: scratch) }

        let suite = "SkillImportTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let root = scratch.appending(path: "Skills", directoryHint: .isDirectory)
        let library = SkillLibrary(directory: root, bundledDirectory: nil, defaults: defaults)
        let draftID = try library.save(SkillDraft(title: "Draft", summary: "Fixture", instructions: "Procedure"))
        try library.export(draftID, to: intake)

        func writeFolderSkill(_ name: String, in directory: URL) throws {
            let folder = directory.appending(path: name, directoryHint: .isDirectory)
            try files.createDirectory(at: folder, withIntermediateDirectories: false)
            let manifest = #"{"title":"Folder skill","description":"Fixture"}"#
            try manifest.write(to: folder.appending(path: "manifest.json"), atomically: true, encoding: .utf8)
            try "Procedure".write(to: folder.appending(path: "skill.md"), atomically: true, encoding: .utf8)
        }

        try writeFolderSkill("companion", in: intake)
        let preview = try library.previewImport(from: intake)
        let importedID = try XCTUnwrap(preview.skills.first(where: \.isAuthored)?.id)
        try writeFolderSkill(importedID, in: root)

        XCTAssertThrowsError(try library.install(preview)) { error in
            XCTAssertEqual(error.localizedDescription, "Навык с идентификатором «\(importedID)» уже существует.")
        }
        XCTAssertEqual(library.skills.first(where: { $0.id == importedID })?.isAuthored, false)
        XCTAssertTrue(library.isEnabled(importedID))
        XCTAssertFalse(files.fileExists(atPath: root.appending(path: ".authored/\(importedID).json").path))
        XCTAssertFalse(files.fileExists(atPath: root.appending(path: "companion").path))
    }
}
