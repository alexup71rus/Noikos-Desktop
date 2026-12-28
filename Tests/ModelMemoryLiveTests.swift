import Metal
import XCTest
@testable import SuperGemDesktop

final class ModelMemoryLiveTests: XCTestCase {
    @MainActor func testColdQwenHistoryReusesCompletedPairsOnTheFirstSpokenFollowUp() async throws {
        guard let path = ProcessInfo.processInfo.environment["SUPERGEM_TEST_METAL"], path.hasPrefix("/") else {
            throw XCTSkip("Set SUPERGEM_TEST_METAL to a local Qwen 3.5 GGUF directory")
        }
        let directory = URL(filePath: path, directoryHint: .isDirectory)
        guard let model = ModelFile.knownModels.first(where: {
            $0.family == .qwen35 && !$0.isLiteRT && $0.weight.isInstalled(in: directory)
        }) else { throw XCTSkip("No installed Qwen 3.5 GGUF") }
        let engine = LocalEngine()
        let file = model.weight.localURL(in: directory)
        let tool = ScreenCommentControl.look
        let options = LocalOptions(contextLimit: 4096, chatMode: .voice, temperature: 0)
        var turns = [Turn(role: "system", text: "Отвечай одним числом.")]
        for i in 1...12 {
            turns += [Turn(role: "user", text: "Запись \(i). Лечу в Рим, номер рейса 701. Запомни номер."),
                      Turn(role: "assistant", text: "Рейс 701.")]
        }
        func prepare(_ prefill: Bool) async throws -> ContextUsage {
            try await engine.prepareHistory(file: file, family: model.family, messages: turns, tools: [tool],
                                            thinking: false, options: options, prefill: prefill)
        }
        do {
            _ = try await prepare(true)
            XCTFail("Preparing history must not load a released model")
        } catch is CancellationError {}
        await engine.preload(WeightTarget(file: file, mode: options.compute.mode))
        let count = try await prepare(false)
        #if DEBUG
        let afterCounting = await engine.textThreadCounts
        XCTAssertTrue(afterCounting.isEmpty)
        #endif
        let primed = try await prepare(true)
        XCTAssertEqual(count.tokens, primed.tokens)
        XCTAssertGreaterThan(primed.tokens, 256)
        turns += [Turn(role: "user", text: ScreenCommentDefaults.current.history.marker),
                  Turn(role: "assistant", text: "У рейса 701 выход 9."),
                  Turn(role: "user", text: "Какой выход? Только число.")]
        var request = options
        request.maxOutputTokens = 12
        _ = try await engine.generate(file: file, family: model.family, messages: turns, tools: [tool],
                                      thinking: false, options: request, onText: { _ in })
        let reused = await engine.reusedTokenCount
        let loads = await engine.weightLoadCount
        XCTAssertGreaterThanOrEqual(reused, primed.tokens - 2)
        XCTAssertEqual(loads, 1)
        await engine.shutdown()
    }

    @MainActor func testGrowingQwenVoiceHistoryReusesLastUserTurnAfterAnObservation() async throws {
        guard let path = ProcessInfo.processInfo.environment["SUPERGEM_TEST_METAL"], path.hasPrefix("/") else {
            throw XCTSkip("Set SUPERGEM_TEST_METAL to a model directory with a Qwen 3.5 GGUF and its projector")
        }
        let directory = URL(filePath: path, directoryHint: .isDirectory)
        guard let model = ModelFile.knownModels.first(where: {
            $0.family == .qwen35 && !$0.isLiteRT && $0.weight.isInstalled(in: directory) && $0.projectorURL(in: directory) != nil
        }) else { throw XCTSkip("No installed Qwen 3.5 with vision") }
        let engine = LocalEngine()
        let file = model.weight.localURL(in: directory)
        var tool = ScreenCommentControl.look
        // Even when a tool is only offered on the first round, a new user turn
        // must advance the checkpoint. Replaying a fixed prompt cannot test that.
        tool.isTemporary = true
        var history = [Turn(role: "system", text: "Отвечай одним числом."),
                       Turn(role: "user", text: "Номер рейса 701. Назови его.")]
        func ask(_ mode: LocalOptions.ChatMode = .voice) async throws -> Int {
            let reply = try await engine.generate(file: file, family: model.family, messages: history,
                                                  tools: mode == .voice ? [tool] : [], thinking: false,
                                                  options: .init(chatMode: mode, temperature: 0, maxOutputTokens: 10), onText: { _ in })
            history.append(Turn(role: "assistant", text: reply.text))
            return await engine.reusedTokenCount
        }
        _ = try await ask()
        history.append(Turn(role: "user", text: String(repeating: "Альфа, бета, гамма, дельта. ", count: 48) + "Номер рейса?"))
        let beginning = try await ask()
        history.append(Turn(role: "user", text: "Напомни номер."))
        let before = try await ask()
        XCTAssertGreaterThan(before, beginning + 256)

        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 256, height: 128, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let jpeg = try await ScreenSnapshot.encode(XCTUnwrap(bitmap.makeImage()), purpose: .automatic)
        let request = ScreenCommentPrompt(items: [], jpeg: jpeg, role: "", prompt: "", language: "ru")
        let options = LocalOptions(contextUse: .oneShot, temperature: 0, projector: model.projectorURL(in: directory),
                                   maxOutputTokens: 8)
        _ = try await engine.generate(file: file, family: model.family, messages: request.turns, tools: [],
                                      thinking: false, options: options, onText: { _ in })
        history += [Turn(role: "user", text: ScreenCommentDefaults.current.history.marker),
                    Turn(role: "assistant", text: "Выход 9."), Turn(role: "user", text: "Какой выход?")]
        let after = try await ask()
        XCTAssertGreaterThan(after, before)

        let singleMode = await engine.savedModeBytes
        XCTAssertEqual(singleMode, 0)
        history.append(Turn(role: "user", text: "Теперь выход 34. Назови его."))
        let firstText = try await ask(.text)
        XCTAssertEqual(firstText, 0)
        history.append(Turn(role: "user", text: "Напомни новый выход."))
        let voice = try await ask()
        XCTAssertGreaterThan(voice, after)
        history.append(Turn(role: "user", text: "Какой номер рейса?"))
        let text = try await ask(.text)
        XCTAssertGreaterThan(text, 256)
        let dualMode = await engine.savedModeBytes
        XCTAssertGreaterThan(dualMode, 0)
        // A new system prefix must invalidate the archived voice state.
        history[0] = Turn(role: "system", text: "Отвечай кратко, одним числом.")
        history.append(Turn(role: "user", text: "Номер рейса?"))
        let changed = try await ask()
        XCTAssertEqual(changed, 0)
        await engine.setModeCacheEnabled(false)
        let released = await engine.savedModeBytes
        XCTAssertEqual(released, 0)
        history.append(Turn(role: "user", text: "Номер выхода?"))
        let unchangedMode = try await ask()
        XCTAssertGreaterThan(unchangedMode, 256, "Disabling must leave the active mode intact")
        await engine.setModeCacheEnabled(true)
        history.append(Turn(role: "user", text: "Выход?"))
        _ = try await ask(.text)
        await engine.resetConversation()
        let reset = await engine.savedModeBytes
        XCTAssertEqual(reset, 0)
        let loads = await engine.weightLoadCount
        XCTAssertEqual(loads, 1)
        await engine.shutdown()
    }

    @MainActor func testIsolatedDecisionsReuseWeightsAndPreserveQwenChatCache() async throws {
        guard let path = ProcessInfo.processInfo.environment["SUPERGEM_TEST_METAL"], path.hasPrefix("/") else {
            throw XCTSkip("Set SUPERGEM_TEST_METAL to a local model directory containing Qwen 3.5")
        }
        let directory = URL(filePath: path, directoryHint: .isDirectory)
        guard let model = ModelFile.knownModels.filter({ $0.family == .qwen35 && !$0.isLiteRT && $0.weight.isInstalled(in: directory) })
            .min(by: { $0.size < $1.size }) else { throw XCTSkip("No installed Qwen 3.5 GGUF") }
        let engine = LocalEngine()
        await engine.setIdleTimeout(nil)
        let chat = [Turn(role: "system", text: "Ответь одним словом."),
                    Turn(role: "user", text: String(repeating: "Альфа, бета, гамма, дельта. ", count: 40) + "Какое слово первое?")]
        func generate(_ messages: [Turn], use: LocalOptions.ContextUse) async throws -> Int {
            let options = LocalOptions(contextLimit: use == .decision ? 4096 : 8192, contextUse: use,
                                       temperature: 0, maxOutputTokens: 8)
            _ = try await engine.generate(file: model.weight.localURL(in: directory), family: model.family,
                                          messages: messages, tools: [], thinking: false, options: options, onText: { _ in })
            return await engine.reusedTokenCount
        }
        let cold = try await generate(chat, use: .chat)
        XCTAssertEqual(cold, 0)
        let control = ScreenCommentControl(isPaused: false) { _ in false }
        let first = try XCTUnwrap(control.pausePrompt(question: "Помолчи", history: []))
        let second = try XCTUnwrap(control.pausePrompt(question: "Где выход?", history: []))
        let firstReuse = try await generate(first, use: .decision)
        let secondReuse = try await generate(second, use: .decision)
        XCTAssertEqual(firstReuse, 0)
        XCTAssertGreaterThan(secondReuse, 0)
        let oneShot = try await generate(first, use: .oneShot)
        XCTAssertEqual(oneShot, 0)
        let chatReuse = try await generate(chat, use: .chat)
        XCTAssertGreaterThan(chatReuse, 256)
        await engine.resetConversation()
        let afterReset = try await generate(first, use: .decision)
        let loads = await engine.weightLoadCount
        XCTAssertEqual(afterReset, 0)
        XCTAssertEqual(loads, 1)
        await engine.shutdown()
    }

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
