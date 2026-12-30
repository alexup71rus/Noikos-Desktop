import XCTest
@testable import NoikosDesktop

@MainActor
final class ChatFixture {
    let identity = "DesktopTests." + UUID().uuidString
    let root: URL
    let defaults: UserDefaults
    let skills: SkillLibrary
    let hub: ToolHub
    let models: ModelCatalog

    init(weights: [URL] = [], bundle: URL? = nil, mcp: MCPManager? = nil, kiwixArchives: [KiwixArchive] = [],
         weather: @escaping NativeSkillTools.Operation = { _ in throw NoikosError("No external HTTP during tests") },
         webRead: @escaping ToolHub.WebRead = { _ in throw NoikosError("No external HTTP during tests") },
         webSearch: @escaping ToolHub.WebSearch = { _, _, _ in throw NoikosError("No external HTTP during tests") }) throws {
        root = FileManager.default.temporaryDirectory.appending(path: identity, directoryHint: .isDirectory)
        defaults = try XCTUnwrap(UserDefaults(suiteName: identity))
        let directory = root.appending(path: "Models", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for file in weights {
            let copy = directory.appending(path: file.lastPathComponent)
            try FileManager.default.linkItem(at: file, to: copy)
        }
        skills = SkillLibrary(directory: root.appending(path: "Skills"), bundledDirectory: bundle, defaults: defaults)
        let kiwixDirectory = root.appending(path: "Kiwix", directoryHint: .isDirectory)
        if !kiwixArchives.isEmpty {
            try FileManager.default.createDirectory(at: kiwixDirectory, withIntermediateDirectories: false)
            for archive in kiwixArchives {
                try Data(repeating: 0, count: Int(archive.size)).write(to: kiwixDirectory.appending(path: archive.id.uuidString + ".zim"))
            }
            defaults.set(try JSONEncoder().encode(kiwixArchives), forKey: "kiwix.archives")
        }
        let kiwix = KiwixStore(directory: kiwixDirectory, defaults: defaults)
        hub = ToolHub(defaults: defaults, kiwix: kiwix, mcp: mcp, documentDirectory: root.appending(path: "Library"),
                      searchDatabase: root.appending(path: "Search/index.sqlite3"), hasSecret: { _ in false },
                      webSearch: webSearch,
                      webRead: webRead,
                      nativeSkills: NativeSkillTools(defaults: defaults, weather: weather))
        models = ModelCatalog(defaults: defaults, directory: directory)
    }

    func withModel(context: UInt32 = 32768) async throws {
        let path = root.appending(path: "Synthetic.gguf")
        try modelFixture(strings: ["general.architecture": "qwen35moe", "general.name": "Fixture"],
                         integers: ["qwen35moe.context_length": context]).write(to: path)
        try await models.importModel(path)
        try await wait { !self.models.checkingModel }
        XCTAssertNotNil(models.current)
    }

    func workspace(_ engine: any ChatInference) -> DesktopWorkspace {
        DesktopWorkspace(models: models, skills: skills, hub: hub, engine: engine,
                         directory: root.appending(path: "conversations"), adapters: root.appending(path: "adapters"),
                         defaults: defaults)
    }

    func close() {
        hub.mcp.shutdown()
        defaults.removePersistentDomain(forName: identity)
        try? FileManager.default.removeItem(at: root)
    }

    func session(_ engine: any ChatInference, history: String = "chat") -> ChatSession {
        ChatSession(catalog: models, skills: skills, hub: hub, engine: engine, defaults: defaults,
                    store: ChatStore(directory: root.appending(path: history)),
                    studioAdapterDirectory: root.appending(path: "Adapters"))
    }

    func wait(seconds: Int = 6, for condition: () -> Bool) async throws {
        let until = ContinuousClock.now.advanced(by: .seconds(seconds))
        while !condition() {
            if ContinuousClock.now >= until { throw NoikosError("Test timed out after \(seconds) seconds") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

extension AssistantRole {
    static var assistant: Self { builtins.first { $0.id == "assistant" }! }
}
