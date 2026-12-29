#if SUPERGEM_INTEGRATION
import ImageIO
import Metal
import UniformTypeIdentifiers
import XCTest
import os
@testable import SuperGemDesktop

/// Only explicitly provided local weights. No model downloads or saved conversations.
final class LiveModelsTests: XCTestCase {
    private func modelsDirectory() throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["SUPERGEM_TEST_MODELS"], path.hasPrefix("/") else {
            throw SuperGemError("Set SUPERGEM_TEST_MODELS to an isolated directory of test weights.")
        }
        return URL(filePath: path, directoryHint: .isDirectory)
    }

    private func boundedText(_ generate: (@escaping @Sendable (String) -> Void) async throws -> Reply) async throws -> String {
        let streamed = OSAllocatedUnfairLock(initialState: "")
        do {
            return try await generate { part in streamed.withLock { $0 += part } }.text
        } catch LocalEngineError.outputLimitReached {
            let text = streamed.withLock { $0 }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw LocalEngineError.emptyReply }
            return text
        }
    }

    @MainActor func testColdQwenHistoryReusesCompletedPairsOnTheFirstSpokenFollowUp() async throws {
        let directory = try modelsDirectory()
        guard let model = ModelFile.knownModels.first(where: {
            $0.family == .qwen35 && !$0.isLiteRT && $0.weight.isInstalled(in: directory)
        }) else { throw SuperGemError("No installed Qwen 3.5 GGUF") }
        let engine = LocalEngine()
        let file = model.weight.localURL(in: directory)
        let tool = ScreenRequestControl.look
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
        turns.append(Turn(role: "user", text: "Какой номер рейса? Только число."))
        var request = options
        request.maxOutputTokens = 12
        _ = try await boundedText { onText in
            try await engine.generate(file: file, family: model.family, messages: turns, tools: [tool],
                                      thinking: false, options: request, onText: onText)
        }
        let reused = await engine.reusedTokenCount
        let loads = await engine.weightLoadCount
        XCTAssertGreaterThanOrEqual(reused, primed.tokens - 2)
        XCTAssertEqual(loads, 1)
        await engine.shutdown()
    }

    @MainActor func testGrowingQwenVoiceHistoryReusesLastUserTurnAfterAScreenInspection() async throws {
        let directory = try modelsDirectory()
        guard let model = ModelFile.knownModels.first(where: {
            $0.family == .qwen35 && !$0.isLiteRT && $0.weight.isInstalled(in: directory) && $0.projectorURL(in: directory) != nil
        }) else { throw SuperGemError("No installed Qwen 3.5 with vision") }
        let engine = LocalEngine()
        let file = model.weight.localURL(in: directory)
        var tool = ScreenRequestControl.look
        // Even when a tool is only offered on the first round, a new user turn
        // must advance the checkpoint. Replaying a fixed prompt cannot test that.
        tool.isTemporary = true
        var history = [Turn(role: "system", text: "Отвечай одним числом."),
                       Turn(role: "user", text: "Номер рейса 701. Назови его.")]
        func ask(_ mode: LocalOptions.ChatMode = .voice) async throws -> Int {
            let text = try await boundedText { onText in
                try await engine.generate(file: file, family: model.family, messages: history,
                                          tools: mode == .voice ? [tool] : [], thinking: false,
                                          options: .init(chatMode: mode, temperature: 0, maxOutputTokens: 10), onText: onText)
            }
            history.append(Turn(role: "assistant", text: text))
            return await engine.reusedTokenCount
        }
        let cold = try await ask()
        XCTAssertEqual(cold, 0)
        history.append(Turn(role: "user", text: String(repeating: "Альфа, бета, гамма, дельта. ", count: 48) + "Номер рейса?"))
        let beginning = try await ask()
        history.append(Turn(role: "user", text: "Напомни номер."))
        let before = try await ask()
        XCTAssertGreaterThan(before, beginning + 256)

        // Screen decisions have a separate cache. Neither decision may evict the voice conversation.
        func decide(_ question: String) async throws -> Int {
            let options = LocalOptions(contextLimit: 4096, contextUse: .decision, temperature: 0, maxOutputTokens: 8)
            _ = try await boundedText { onText in
                try await engine.generate(file: file, family: model.family,
                                          messages: ScreenRequestControl.verificationPrompt(question), tools: [],
                                          thinking: false, options: options, onText: onText)
            }
            return await engine.reusedTokenCount
        }
        let first = try await decide("Какое окно открыто на экране?")
        let second = try await decide("Где выход?")
        XCTAssertEqual(first, 0)
        XCTAssertGreaterThan(second, 0)

        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 256, height: 128, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let jpeg = try await ScreenSnapshot.encode(XCTUnwrap(bitmap.makeImage()), purpose: .localRequest)
        let request = ScreenRequestPrompt(items: [], jpeg: jpeg, role: "", language: "ru",
                                          question: "Что сейчас видно на экране?")
        let options = LocalOptions(contextLimit: ScreenRequestDefaults.current.look.contextLimit,
                                   contextUse: .oneShot, temperature: 0, projector: model.projectorURL(in: directory),
                                   maxOutputTokens: 8)
        _ = try await boundedText { onText in
            try await engine.generate(file: file, family: model.family, messages: request.turns, tools: [],
                                      thinking: false, options: options, onText: onText)
        }
        let singleUse = await engine.reusedTokenCount
        XCTAssertEqual(singleUse, 0)
        #if DEBUG
        let projectorHeld = await engine.hasVisionProjector
        XCTAssertTrue(projectorHeld)
        #endif
        history.append(Turn(role: "user", text: "Напомни номер рейса."))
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
        let afterReset = try await decide("Где выход?")
        XCTAssertEqual(afterReset, 0)
        let loads = await engine.weightLoadCount
        XCTAssertEqual(loads, 1)
        await engine.shutdown()
    }

    @MainActor func testPreloadReuseAndReleaseSelectedGGUF() async throws {
        let directory = try modelsDirectory()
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
        func switchTo(_ mode: DesktopCompute.Mode, expectedLoads: Int) async throws {
            chat.setComputeMode(mode, for: model)
            let deadline = ContinuousClock.now.advanced(by: .seconds(60))
            while await engine.weightLoadCount < expectedLoads, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            try await fixture.wait { memory.isLoaded && !memory.isLoading }
            let loads = await engine.weightLoadCount
            XCTAssertEqual(loads, expectedLoads)
            XCTAssertEqual(chat.items.count, 2)
        }
        try await switchTo(.gpu, expectedLoads: 4)
        let gpuAllocatedBytes = device.currentAllocatedSize
        XCTAssertGreaterThan(gpuAllocatedBytes, cpuAllocatedBytes)
        try await switchTo(.cpu, expectedLoads: 5)
        XCTAssertLessThan(device.currentAllocatedSize, gpuAllocatedBytes)
        let target = try XCTUnwrap(memory.target)
        await chat.saveForBackground()
        await workspace.engine.shutdown()
        try await fixture.wait { !memory.isLoaded && !memory.isLoading }

        await engine.preload(target)
        let shutdownLoads = await engine.weightLoadCount
        XCTAssertEqual(shutdownLoads, 5)
    }

    #if DEBUG
    @MainActor func testThreadChangeOnLoadedCPUModel() async throws {
        let directory = try modelsDirectory()
        let file = try XCTUnwrap(ModelFile.knownModels.filter { !$0.isLiteRT && $0.weight.isInstalled(in: directory) }
            .min { $0.size < $1.size })
        let data = try ChatFixture(weights: [file.weight.localURL(in: directory), file.projectorURL(in: directory)].compactMap { $0 })
        defer { data.close() }
        data.models.selectLocal(file)
        try await data.wait { !data.models.checkingModel }
        let model = try XCTUnwrap(data.models.current)
        let engine = LocalEngine()
        let chat = data.session(engine)
        chat.setComputeMode(.cpu, for: model)
        chat.settings.temperature = 0
        chat.toolsEnabled = false
        let picker = CPUThreadPicker(chat: chat, model: model)
        for (index, count) in [DesktopCompute.defaultThreads, DesktopCompute.maximum, min(4, DesktopCompute.maximum)].enumerated() {
            picker.selection.wrappedValue = count
            chat.draft = "Сколько будет \(index + 2) + 2? Ответь только цифрой."
            chat.send()
            try await data.wait(seconds: 90) { !chat.busy }
            XCTAssertNil(chat.error)
            XCTAssertFalse(chat.items.last?.text.isEmpty ?? true)
            let actual = await engine.textThreadCounts
            let loads = await engine.weightLoadCount
            let reuse = await engine.reusedTokenCount
            XCTAssertEqual(actual, [Int32(count), Int32(count)])
            XCTAssertEqual(loads, 1)
            if index > 0 { XCTAssertGreaterThan(reuse, 0) }
        }
        await engine.unload()
    }
    #endif

    func testRealPairSupportsTextAndTwoImages() async throws {
        let directory = try modelsDirectory()
        let model = try XCTUnwrap(ModelFile.featured.first { $0.family == .joyCaption })
        XCTAssertTrue(model.assets.allSatisfy { $0.isInstalled(in: directory) })
        let weight = model.weight.localURL(in: directory)
        let projector = try XCTUnwrap(model.projectorURL(in: directory))
        let engine = LocalEngine()
        let initial = Turn(role: "user", text: "My test code is CEDAR. Reply only with OK.")
        let options = LocalOptions(contextLimit: 4096, temperature: 0, maxOutputTokens: 24)
        let first = try await engine.generate(file: weight, family: .joyCaption, messages: [initial], tools: [],
                                              thinking: false, options: options, onText: { _ in })
        XCTAssertTrue(first.text.uppercased().contains("OK"), first.text)
        let second = try await engine.generate(file: weight, family: .joyCaption, messages: [
            initial, Turn(role: "assistant", text: first.text),
            Turn(role: "user", text: "What is my test code? Reply only with the code.")
        ], tools: [], thinking: false, options: options, onText: { _ in })
        XCTAssertTrue(second.text.uppercased().contains("CEDAR"), second.text)

        let red = try solidImage(red: 1, blue: 0)
        let blue = try solidImage(red: 0, blue: 1)
        let question = "Identify the dominant color in each image. Answer first and second in order."
        var visual = options
        visual.projector = projector
        for (images, expected) in [([red, blue], ["red", "blue"]), ([blue, red], ["blue", "red"])] {
            let query = Turn(role: "user", text: question, images: images)
            let comparison = try await engine.generate(file: weight, family: .joyCaption, messages: [query], tools: [],
                                                       thinking: false, options: visual, onText: { _ in })
            let colors = comparison.text.lowercased()
            let firstColor = try XCTUnwrap(colors.range(of: "\\b" + expected[0] + "\\b", options: .regularExpression), comparison.text)
            let secondColor = try XCTUnwrap(colors.range(of: "\\b" + expected[1] + "\\b", options: .regularExpression), comparison.text)
            XCTAssertLessThan(firstColor.lowerBound, secondColor.lowerBound, comparison.text)
        }
        await engine.unload()
    }

    private func solidImage(red: CGFloat, blue: CGFloat) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 384, height: 384,
                                              bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: red, green: 0, blue: blue, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 384, height: 384))
        let png = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return png as Data
    }
}
#endif
