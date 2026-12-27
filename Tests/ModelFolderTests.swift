import Foundation
import XCTest
@testable import SuperGemDesktop

final class ModelFolderTests: XCTestCase {
    private func folder(_ name: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func managed(_ digit: Character) -> ModelFile {
        ModelFile(title: "Synthetic \(digit)", repo: "fixture/models", file: "qwen.gguf",
                  size: 32, sha256: String(repeating: String(digit), count: 64), family: .auto)
    }

    private var bytes: Data { Data("GGUF".utf8) + Data(repeating: 0, count: 28) }

    @MainActor func testMovedLibraryAndPausedDownloadsSurviveChangingFoldersAndReopening() throws {
        let data = try ChatFixture()
        defer { data.close() }
        let files = FileManager.default
        let original = data.models.directory
        let first = data.root.appendingPathComponent("Внешний диск", isDirectory: true)
        let second = try folder("Other", in: data.root)
        let adapters = try folder("LoRA", in: data.root)
        var model = managed("a")
        model.projector = ModelProjector(file: "mmproj.gguf", size: 32, sha256: String(repeating: "b", count: 64))
        model.installedDirectory = original
        try bytes.write(to: model.localURL)
        try bytes.write(to: XCTUnwrap(model.projection).localURL(in: original))
        data.defaults.set(try JSONEncoder().encode([model]), forKey: "modelIndex")
        data.defaults.set(model.id, forKey: "selectedModel")
        let staging = ModelDownloadStaging(modelDirectory: original)
        let pending = managed("c")
        try staging.prepare(pending)
        try bytes.prefix(6).write(to: staging.partialURL(for: pending, sha256: pending.id))
        try files.moveItem(at: original, to: first)
        let catalog = ModelCatalog(defaults: data.defaults, directory: original)
        try catalog.chooseDirectory(try ModelFolders.parse("'\(first.path)'"), for: .models)
        try catalog.chooseDirectory(adapters, for: .adapters)
        XCTAssertEqual(catalog.current?.localURL.path, model.weight.localURL(in: first).path)
        XCTAssertEqual(catalog.current?.projectorURL?.path, model.projection?.localURL(in: first).path)
        XCTAssertEqual(catalog.paused.first?.bytes, 6)
        XCTAssertEqual(data.defaults.string(forKey: "modelDirectory"), first.path)
        let moved = try XCTUnwrap(catalog.current)
        try catalog.chooseDirectory(second, for: .models)
        XCTAssertTrue(catalog.installed.isEmpty)
        XCTAssertTrue(catalog.paused.isEmpty)
        try bytes.write(to: model.weight.localURL(in: second))
        catalog.refreshDirectories()
        catalog.remove(moved)
        XCTAssertTrue(files.fileExists(atPath: model.weight.localURL(in: second).path))
        catalog.removeAllModels()
        XCTAssertTrue(files.fileExists(atPath: moved.localURL.path))
        try catalog.chooseDirectory(first, for: .models)
        let reopened = ModelCatalog(defaults: data.defaults, directory: original)
        XCTAssertEqual(reopened.directory.path, first.path)
        XCTAssertEqual(reopened.adapterDirectory.path, adapters.path)
        XCTAssertEqual(reopened.installed.first?.localURL.path, moved.localURL.path)
        XCTAssertEqual(reopened.paused.map(\.id), [pending.id])
        try reopened.chooseDirectory(nil, for: .models)
        XCTAssertEqual(reopened.directory, original)
        XCTAssertNil(data.defaults.string(forKey: "modelDirectory"))
        XCTAssertFalse(files.fileExists(atPath: original.path))
    }

    @MainActor func testDisconnectedDiskNeverCreatesReplacementOrForgetsSelection() throws {
        let data = try ChatFixture()
        defer { data.close() }
        let model = managed("a")
        let drive = try folder("drive", in: data.root)
        let offline = data.root.appendingPathComponent("offline")
        let files = FileManager.default
        try bytes.write(to: model.weight.localURL(in: drive))
        data.defaults.set(try JSONEncoder().encode([model]), forKey: "modelIndex")
        let catalog = data.models
        try catalog.chooseDirectory(drive, for: .models)
        let index = data.defaults.data(forKey: "modelIndex")
        try files.moveItem(at: drive, to: offline)
        catalog.refreshDirectories()
        XCTAssertTrue(catalog.directoryOffline)
        XCTAssertTrue(catalog.installed.isEmpty)
        catalog.download(model)
        XCTAssertNil(catalog.downloading)
        XCTAssertNotNil(catalog.error)
        catalog.removeAllModels()
        XCTAssertEqual(data.defaults.data(forKey: "modelIndex"), index)
        XCTAssertFalse(files.fileExists(atPath: drive.path))
        try files.moveItem(at: offline, to: drive)
        catalog.refreshDirectories()
        XCTAssertEqual(catalog.current?.localURL.path, model.weight.localURL(in: drive).path)
        XCTAssertThrowsError(try catalog.chooseDirectory(model.weight.localURL(in: drive), for: .models))
        XCTAssertThrowsError(try ModelFolders.parse("relative"))
        XCTAssertEqual(catalog.directory.path, drive.path)
    }

    @MainActor func testAdapterMonitorDoesNotRecreateAnOfflineDirectory() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let folder = try folder("LoRA", in: data.root)
        try data.models.chooseDirectory(folder, for: .adapters)
        let session = ChatSession(catalog: data.models, skills: data.skills, hub: data.hub, defaults: data.defaults)
        try FileManager.default.moveItem(at: folder, to: data.root.appendingPathComponent("off"))
        data.models.refreshDirectories()
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertTrue(session.studioAdapters.isEmpty)
        XCTAssertEqual(data.models.adapterDirectory.path, folder.path)
    }

    @MainActor func testBlobIsReferencedAndProtectedFromTrashWhenChangingFolders() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let file = data.root.appendingPathComponent("sha256-" + String(repeating: "a", count: 64))
        try Data(repeating: 0, count: 32).write(to: file)
        XCTAssertThrowsError(try ReferencedGGUF(file))
        try modelFixture(strings: ["general.architecture": "qwen35moe"], integers: [:]).write(to: file)
        try await data.models.importModel(file)
        let current = try XCTUnwrap(data.models.current)
        try data.models.chooseDirectory(try folder("moved", in: data.root), for: .models)
        XCTAssertEqual(data.models.current?.localURL, current.localURL)
        data.models.trashReference(current) { _ in XCTFail("Ollama owns the blob") }
        XCTAssertTrue(current.isAvailable)
        data.models.remove(current)
        XCTAssertTrue(current.isAvailable)
        XCTAssertTrue(data.models.installed.isEmpty)
    }

    @MainActor func testChangesAreBlockedDuringTransfersAndForeignFilesArePreserved() throws {
        let data = try ChatFixture()
        defer { data.close() }
        let catalog = data.models
        let other = try folder("other", in: data.root)
        let entry = managed("f")
        let unrelated = entry.weight.localURL(in: other)
        let original = Data(repeating: 1, count: 32)
        try original.write(to: unrelated)
        data.defaults.set(try JSONEncoder().encode([entry]), forKey: "modelIndex")
        try catalog.chooseDirectory(other, for: .models)
        data.defaults.set(try JSONEncoder().encode([entry]), forKey: "modelIndex")
        catalog.removeAllModels()
        XCTAssertEqual(try Data(contentsOf: unrelated), original)
        catalog.download(entry)
        XCTAssertNil(catalog.downloading)
        XCTAssertNotNil(catalog.error)
        catalog.download(managed("c"))
        catalog.pause()
        XCTAssertThrowsError(try catalog.chooseDirectory(nil, for: .models))
        XCTAssertEqual(catalog.directory.path, other.path)
    }
}
