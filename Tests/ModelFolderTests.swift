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

    private func weight(_ name: String, _ arch: String = "lfm3") -> Data {
        modelFixture(strings: ["general.architecture": arch, "general.name": name], integers: [:])
    }

    private func vision(_ name: String) -> Data {
        modelFixture(strings: ["general.architecture": "clip", "general.name": name,
                               "clip.vision.projector_type": "lfm3vl"], integers: ["clip.has_vision_encoder": 1])
    }

    @MainActor func testMixedLibraryShowsFiveModelsFromNineFilesAndKeepsTheirOrigins() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let library = try folder("Мои модели", in: data.root)
        let catalog = data.models
        let pairs = try zip("abc", "def").map { id, projector -> ModelFile in
            var model = managed(id)
            model.projector = .init(file: "mmproj.gguf", size: 32, sha256: String(repeating: String(projector), count: 64))
            for asset in model.assets { try bytes.write(to: asset.localURL(in: library)) }
            return model
        }
        data.defaults.set(try JSONEncoder().encode(pairs), forKey: "modelIndex")
        let lfm = library.appending(path: "LFM3-VL-2B-Q8_0.gguf")
        let mmproj = library.appending(path: "mmproj-LFM3-VL-2B-BF16.gguf")
        let qwen = library.appending(path: "Qwen3-VL-4B-Instruct-Uncensored-Q8_0.gguf")
        try weight("LFM3-VL-2B").write(to: lfm)
        try vision("LFM3-VL-2B").write(to: mmproj)
        try weight("Qwen3-VL-4B-Instruct-Uncensored", "qwen3vl").write(to: qwen)
        try catalog.chooseDirectory(library, for: .models)
        catalog.selectLocal(try XCTUnwrap(catalog.installed.first))
        let selection = catalog.selection
        try await data.wait { !catalog.scanningFolder }
        XCTAssertEqual(catalog.installed.count, 5)
        XCTAssertTrue(catalog.folderIssues.isEmpty)
        XCTAssertEqual(catalog.selection, selection)
        XCTAssertEqual(catalog.installed.filter(\.isDiscovered).count, 2)
        let model = try XCTUnwrap(catalog.installed.first { $0.localURL == lfm })
        XCTAssertEqual(model.id, try ReferencedGGUF(lfm).checksum())
        XCTAssertEqual(model.projectorURL, mmproj)
        let text = try XCTUnwrap(catalog.installed.first { $0.localURL == qwen })
        XCTAssertNil(text.projectorURL)
        XCTAssertEqual(text.family, .qwen3vl)
        catalog.selectLocal(model)
        try await data.wait { !catalog.checkingModel }
        XCTAssertTrue(catalog.capabilities.vision)
        let shared = try JSONDecoder().decode([ModelFile].self, from: XCTUnwrap(data.defaults.data(forKey: "referencedModelIndex")))
        XCTAssertEqual(Set(shared.map(\.localURL)), Set([lfm, qwen]))
        let reopened = ModelCatalog(defaults: data.defaults, directory: data.root.appending(path: "Models"))
        XCTAssertEqual(reopened.current?.localURL, lfm)
        try await data.wait { !reopened.scanningFolder && !reopened.checkingModel }
        XCTAssertEqual(reopened.installed.count, 5)
        XCTAssertTrue(reopened.capabilities.vision)
        try await reopened.setProjector(nil, for: XCTUnwrap(reopened.current))
        reopened.refreshDirectories()
        try await data.wait { !reopened.scanningFolder }
        XCTAssertNil(reopened.current?.projectorURL)
        reopened.trashReference(model) { _ in XCTFail("Scanned files are not owned by SuperGem") }
        reopened.removeAllModels()
        XCTAssertEqual(Set(reopened.installed.map(\.localURL)), Set([lfm, qwen]))
        XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: library.path)),
                       Set([lfm, mmproj, qwen].map(\.lastPathComponent)))
    }

    @MainActor func testFolderScanRefreshSwitchDisconnectAndManualReferences() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let catalog = data.models
        let files = FileManager.default
        let library = try folder("USB", in: data.root)
        let imported = try folder("Imported", in: library)
        let other = try folder("other", in: data.root)
        let original = imported.appending(path: "local.GGUF")
        let duplicate = imported.appending(path: "same.gguf")
        let alias = imported.appending(path: "alias.gguf")
        let outside = data.root.appending(path: "outside.gguf")
        let blob = other.appending(path: "sha256-" + String(repeating: "a", count: 64))
        try weight("Original").write(to: original)
        try files.copyItem(at: original, to: duplicate)
        try weight("Outside").write(to: outside)
        try files.createSymbolicLink(at: alias, withDestinationURL: outside)
        try files.createSymbolicLink(at: library.appending(path: "linked"), withDestinationURL: other)
        try weight("Blob", "qwen3").write(to: blob)
        try weight("Hidden").write(to: folder(".staging", in: library).appending(path: "hidden.gguf"))
        try modelFixture(strings: ["general.architecture": "lfm3", "general.type": "adapter"],
                         integers: [:]).write(to: imported.appending(path: "adapter.gguf"))
        try catalog.chooseDirectory(other, for: .models)
        try catalog.chooseDirectory(library, for: .models)
        try await data.wait { !catalog.scanningFolder }
        XCTAssertEqual(catalog.installed.map(\.localURL), [original])
        XCTAssertTrue(catalog.folderIssues.isEmpty)
        let first = try XCTUnwrap(catalog.current)
        try files.removeItem(at: duplicate)
        let offline = data.root.appending(path: "offline")
        try files.moveItem(at: library, to: offline)
        catalog.refreshDirectories()
        XCTAssertTrue(catalog.installed.isEmpty)
        XCTAssertTrue(catalog.directoryOffline)
        try files.moveItem(at: offline, to: library)
        catalog.refreshDirectories()
        try await data.wait { !catalog.scanningFolder }
        XCTAssertEqual(catalog.current?.id, first.id)
        try await catalog.importModel(outside)
        try catalog.chooseDirectory(other, for: .models)
        try await data.wait { !catalog.scanningFolder }
        XCTAssertEqual(Set(catalog.installed.map(\.localURL)), Set([outside, blob]))
        XCTAssertEqual(catalog.current?.localURL, outside)
        try weight("Changed").write(to: original, options: .atomic)
        try catalog.chooseDirectory(library, for: .models)
        try await data.wait { !catalog.scanningFolder }
        XCTAssertEqual(Set(catalog.installed.map(\.localURL)), Set([outside, original]))
        XCTAssertFalse(catalog.installed.contains { $0.id == first.id })
        try files.removeItem(at: original)
        catalog.refreshDirectories()
        try await data.wait { !catalog.scanningFolder }
        XCTAssertEqual(catalog.installed.map(\.localURL), [outside])
    }

    @MainActor func testRenamedWeightsRemainSelectedAndCompleteCopyWins() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let library = try folder("models on disk", in: data.root)
        let bundle = try folder("pair", in: library)
        let plain = library.appending(path: "a.gguf")
        let full = bundle.appending(path: "z.gguf")
        let module = bundle.appending(path: "mmproj.gguf")
        try weight("Example").write(to: plain)
        try weight("Example").write(to: full)
        try vision("Example").write(to: module)
        try weight("Different", "qwen3vl").write(to: library.appending(path: "another.gguf"))
        try data.models.chooseDirectory(library, for: .models)
        try await data.wait { !data.models.scanningFolder }
        XCTAssertEqual(data.models.installed.count, 2)
        let selected = try XCTUnwrap(data.models.installed.first { $0.localURL == full })
        XCTAssertEqual(selected.projectorURL, module)
        data.models.selectLocal(selected)
        let renamed = bundle.appending(path: "renamed.gguf")
        try FileManager.default.moveItem(at: full, to: renamed)
        let reopened = ModelCatalog(defaults: data.defaults, directory: data.root.appending(path: "Models"))
        try await data.wait { !reopened.scanningFolder && !reopened.checkingModel }
        XCTAssertEqual(reopened.current?.id, selected.id)
        XCTAssertEqual(reopened.current?.localURL, renamed)
        XCTAssertTrue(reopened.capabilities.vision)
    }

    @MainActor func testAmbiguousVisionRequiresManualChoiceAndBadFilesDoNotBlockDiscovery() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let catalog = data.models
        let library = try folder("drive", in: data.root)
        let first = library.appending(path: "one.gguf")
        let second = library.appending(path: "two.gguf")
        try weight("Example").write(to: library.appending(path: "text.gguf"))
        try vision("Example").write(to: first)
        try vision("Example").write(to: second)
        try bytes.write(to: library.appending(path: "broken.gguf"))
        try weight("Unsupported", "unknown").write(to: library.appending(path: "unknown.gguf"))
        try catalog.chooseDirectory(library, for: .models)
        try await data.wait { !catalog.scanningFolder }
        XCTAssertEqual(catalog.installed.count, 1)
        XCTAssertEqual(catalog.folderIssues.count, 3)
        let model = try XCTUnwrap(catalog.current)
        XCTAssertNil(model.projectorURL)
        try await catalog.setProjector(second, for: model)
        try catalog.chooseDirectory(nil, for: .models)
        try catalog.chooseDirectory(library, for: .models)
        try await data.wait { !catalog.scanningFolder && !catalog.checkingModel }
        XCTAssertEqual(catalog.current?.projectorURL, second)
        XCTAssertTrue(catalog.capabilities.vision)
        XCTAssertEqual(catalog.folderIssues.count, 2)
    }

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
        XCTAssertTrue(session.adapters.available.isEmpty)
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
