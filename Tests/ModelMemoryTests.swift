import XCTest
@testable import SuperGemDesktop

private actor MemoryEngine: ModelWeightManaging {
    private nonisolated let events = AsyncStream<WeightState>.makeStream()
    nonisolated var weightStates: AsyncStream<WeightState> { events.stream }
    private(set) var timeout: Duration?
    private(set) var starts: [WeightTarget] = []

    func setIdleTimeout(_ timeout: Duration?) {
        if !Task.isCancelled { self.timeout = timeout }
    }

    func preload(_ target: WeightTarget) async {
        starts.append(target)
        events.continuation.yield(.loading(target))
        do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
        events.continuation.yield(.ready(target))
    }

    func unload() {
        if !Task.isCancelled { events.continuation.yield(.empty) }
    }
    func unloadIfMissing(from files: Set<URL>) {}
    func resetConversation() {}
    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions, onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        XCTFail("Preloading must not submit a chat turn")
        throw CancellationError()
    }
}

@MainActor final class ModelMemoryTests: XCTestCase {
    func testLatestSelectionWinsAndCloudReleasesEvenWithNoTimeout() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let first = try XCTUnwrap(data.models.current)
        let path = data.root.appending(path: "Other.gguf")
        try modelFixture(strings: ["general.architecture": "qwen35", "general.name": "Other"],
                         integers: ["qwen35.context_length": 32768]).write(to: path)
        try await data.models.importModel(path)
        let other = try XCTUnwrap(data.models.current)
        DesktopCompute.setMode(.cpu, for: first.id, defaults: data.defaults)
        let engine = MemoryEngine()
        let ws = data.workspace(engine)
        let memory = ws.modelMemory
        memory.idleMinutes = 0
        try await data.wait { memory.isLoaded }
        data.models.selectLocal(first)
        try await data.wait { memory.isLoading }
        data.models.selectLocal(other)
        data.models.selectLocal(first)
        try await data.wait { memory.isLoaded }
        XCTAssertEqual(memory.target, WeightTarget(file: first.localURL.standardizedFileURL, mode: .cpu))
        let count = await engine.starts.count
        memory.unload()
        try await data.wait { memory.state == .empty }
        ws.chat.draft = "Черновик"
        await ws.newChat()
        data.models.selectLocal(first)
        data.models.refreshDirectories()
        try await data.wait { !data.models.checkingModel }
        try await Task.sleep(for: .milliseconds(100))
        let afterRefresh = await engine.starts.count
        XCTAssertEqual(count, afterRefresh)
        XCTAssertEqual(memory.state, .empty)

        data.models.selectLocal(other)
        try await data.wait { memory.isLoaded }
        data.models.selection = ModelCatalog.remote
        try await data.wait { memory.state == .empty }
        XCTAssertNil(memory.target)
        XCTAssertTrue(ws.chat.items.isEmpty)
    }

    func testDisabledPreloadAndTimeoutSurviveReopening() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let first = data.workspace(MemoryEngine())
        first.modelMemory.preloadEnabled = false
        first.modelMemory.idleMinutes = 30
        first.modelMemory.stop()

        let engine = MemoryEngine()
        let reopened = data.workspace(engine)
        let memory = reopened.modelMemory
        XCTAssertFalse(memory.preloadEnabled)
        XCTAssertEqual(memory.idleMinutes, 30)
        try await Task.sleep(for: .milliseconds(100))
        let initialLoads = await engine.starts.count
        let restored = await engine.timeout
        XCTAssertEqual(initialLoads, 0)
        XCTAssertEqual(restored, .seconds(1800))
        memory.preloadEnabled = true
        try await data.wait { memory.isLoaded }
        memory.preloadEnabled = false
        XCTAssertTrue(memory.isLoaded)
        memory.idleMinutes = 0
        let again = data.workspace(MemoryEngine())
        XCTAssertEqual(again.modelMemory.idleMinutes, 0)
        let current = try XCTUnwrap(data.models.current)
        data.models.remove(current)
        try await data.wait { memory.state == .empty }
        XCTAssertNil(memory.target)
    }
}
