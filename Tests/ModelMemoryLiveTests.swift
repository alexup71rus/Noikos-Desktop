import Metal
import XCTest
@testable import SuperGemDesktop

final class ModelMemoryLiveTests: XCTestCase {
    @MainActor func testPreloadReuseAndReleaseSelectedGGUF() async throws {
        guard let path = ProcessInfo.processInfo.environment["SUPERGEM_TEST_METAL"], path.hasPrefix("/") else {
            throw XCTSkip("Set SUPERGEM_TEST_METAL to test model memory with a local GGUF")
        }
        let directory = URL(filePath: path, directoryHint: .isDirectory)
        let model = try XCTUnwrap(ModelFile.knownModels
            .filter { !$0.isLiteRT && $0.weight.isInstalled(in: directory) }
            .min { $0.size < $1.size })
        let assets = [model.weight.localURL(in: directory), model.projectorURL(in: directory)].compactMap { $0 }
        let fixture = try ChatFixture(weights: assets)
        defer { fixture.close() }
        fixture.models.selectLocal(model)
        try await fixture.wait { !fixture.models.checkingModel }
        XCTAssertEqual(fixture.models.current?.id, model.id)
        DesktopCompute.setMode(.cpu, for: model.id, defaults: fixture.defaults)

        let engine = LocalEngine()
        let workspace = fixture.workspace(engine)
        let memory = workspace.modelMemory
        let chat = workspace.chat
        XCTAssertTrue(memory.preloadEnabled)
        XCTAssertEqual(memory.idleMinutes, 10)
        try await fixture.wait(seconds: 60) { memory.isLoaded && !memory.isLoading }
        let startupLoads = await engine.weightLoadCount
        XCTAssertEqual(startupLoads, 1)
        XCTAssertTrue(chat.items.isEmpty)
        XCTAssertFalse(chat.busy)
        #if DEBUG
        let startupThreadCounts = await engine.textThreadCounts
        XCTAssertTrue(startupThreadCounts.isEmpty, "Preload must leave the decode context uninitialized")
        #endif

        let shortIdle: Duration = .seconds(2)
        await engine.setIdleTimeout(shortIdle)
        chat.syncModel()
        chat.settings.temperature = 0
        chat.settings.thinking = false
        chat.toolsEnabled = false
        chat.draft = "What is 2 + 1? Reply with one digit."
        chat.send()
        defer { if chat.busy { chat.stop() } }
        try await fixture.wait(seconds: 140) { !chat.busy }
        let reply = try XCTUnwrap(chat.items.last)
        XCTAssertEqual(chat.items.count, 2)
        XCTAssertFalse(reply.user)
        XCTAssertFalse(reply.text.isEmpty)
        XCTAssertNil(chat.error)
        XCTAssertNil(reply.problem)
        let firstReplyLoads = await engine.weightLoadCount
        XCTAssertEqual(firstReplyLoads, 1)
        XCTAssertTrue(memory.isLoaded)
        try await fixture.wait { !memory.isLoaded && !memory.isLoading }

        await engine.setIdleTimeout(nil)
        memory.load()
        try await fixture.wait(seconds: 60) { memory.isLoaded && !memory.isLoading }
        await engine.setIdleTimeout(shortIdle)
        memory.idleMinutes = 0
        try await Task.sleep(for: shortIdle + .milliseconds(300))
        XCTAssertTrue(memory.isLoaded, "Setting Never must cancel a pending idle unload")
        let retainedLoads = await engine.weightLoadCount
        XCTAssertEqual(retainedLoads, 2)

        memory.unload()
        try await fixture.wait { !memory.isLoaded && !memory.isLoading }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(memory.isLoaded)
        XCTAssertFalse(memory.isLoading)
        let manualUnloadLoads = await engine.weightLoadCount
        XCTAssertEqual(manualUnloadLoads, 2)

        memory.load()
        try await fixture.wait(seconds: 60) { memory.isLoaded && !memory.isLoading }
        let manualReloadLoads = await engine.weightLoadCount
        XCTAssertEqual(manualReloadLoads, 3)

        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let cpuAllocatedBytes = device.currentAllocatedSize
        chat.setComputeMode(.gpu, for: model)
        let computeDeadline = ContinuousClock.now.advanced(by: .seconds(60))
        while await engine.weightLoadCount < 4, ContinuousClock.now < computeDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try await fixture.wait { memory.isLoaded && !memory.isLoading }
        let computeChangeLoads = await engine.weightLoadCount
        XCTAssertEqual(computeChangeLoads, 4)
        XCTAssertGreaterThan(device.currentAllocatedSize, cpuAllocatedBytes)
        XCTAssertEqual(chat.items.count, 2)
        let target = try XCTUnwrap(memory.target)
        await chat.saveForBackground()
        await workspace.engine.shutdown()
        try await fixture.wait { !memory.isLoaded && !memory.isLoading }

        await engine.preload(target)
        let shutdownLoads = await engine.weightLoadCount
        XCTAssertEqual(shutdownLoads, computeChangeLoads)
    }
}
