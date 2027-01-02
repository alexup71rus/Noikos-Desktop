#if NOIKOS_INTEGRATION
import ImageIO
import Metal
import UniformTypeIdentifiers
import XCTest
import os
@testable import NoikosDesktop

/// Only explicitly provided local weights. No model downloads or saved conversations.
final class LiveModelsTests: XCTestCase {
    private func modelsDirectory() throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["NOIKOS_TEST_MODELS"], path.hasPrefix("/") else {
            throw NoikosError("Set NOIKOS_TEST_MODELS to an isolated directory of test weights.")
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
        }) else { throw NoikosError("No installed Qwen 3.5 GGUF") }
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
        }) else { throw NoikosError("No installed Qwen 3.5 with vision") }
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

    // Prefer the original high-precision fixtures, but also run against the
    // smaller weight and projector shipped in the app's model catalogue.
    private func lfmWeight(in directory: URL) throws -> URL {
        try fixtureFile(in: directory, names: ["LFM3-VL-2B-Q8_0.gguf", "LFM3-VL-2B-Q4_K_M.gguf"])
    }

    private func lfmProjector(in directory: URL) throws -> URL {
        try fixtureFile(in: directory, names: ["mmproj-LFM3-VL-2B-BF16.gguf", "mmproj-LFM3-VL-2B-Q8_0.gguf"])
    }

    private func fixtureFile(in directory: URL, names: [String]) throws -> URL {
        for name in names {
            let url = directory.appending(path: name).resolvingSymlinksInPath()
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        throw XCTSkip("Missing " + names.joined(separator: " or "))
    }

    #if canImport(NoikosSearchKit) && NOIKOS_DOCUMENT_INDEX
    @MainActor func testLFMUsesRelevantLocalNotesWithNoToolSelectionAt4K() async throws {
        let directory = try modelsDirectory()
        let weight = try lfmWeight(in: directory)
        let fixture = try ChatFixture()
        defer { fixture.close() }
        try await fixture.models.importModel(weight)
        try await fixture.wait(seconds: 30) { !fixture.models.checkingModel }
        XCTAssertEqual(fixture.models.current?.family, .lfm3)
        let documents = fixture.hub.documents.localURL
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        let notes = [
            "Архив.txt": "ОТМЕНЕНО. Старый план на пристань Ольха. Сбор в 09:00 у метро.",
            "Пристань Ольха — финал.txt": "Последняя версия. Выезд клуба на пристань Ольха.\nВстреча в 11:45 у сиреневой беседки. Катер «Янтарный шмель».",
            "Смета.md": "Выезд на пристань Ольха. Оплачиваем поровну за шестерых участников. Прокат лодок 4800 рублей и 600 рублей снаряжение."
        ]
        for (file, content) in notes { try content.write(to: documents.appending(path: file), atomically: true, encoding: .utf8) }
        try "Другая прогулка. Встреча в 12:15 на пристани у колокола."
            .write(to: documents.appending(path: "Прогулка.md"), atomically: true, encoding: .utf8)
        let engine = LocalEngine()
        let chat = fixture.session(engine)
        defer { chat.stop() }
        chat.toolsEnabled = false
        chat.settings.contextLimit = 4096
        chat.settings.thinking = true
        chat.settings.temperature = 0
        chat.selectFolder(.local)
        chat.draft = "Завтра едем на пристань Ольха. Во сколько и где встречаемся, как называется катер, сколько скинуть каждому?"
        chat.send()
        try await fixture.wait(seconds: 240) { !chat.busy }
        let answer = try XCTUnwrap(chat.items.last)
        print("Fixture response: \(answer.text)")
        XCTAssertEqual(Set((answer.fileEvidence ?? []).map(\.name)), Set(notes.keys))
        XCTAssertTrue(answer.text.contains("11:45"))
        XCTAssertTrue(answer.text.localizedCaseInsensitiveContains("шмель"))
        chat.draft = "Сколько денег должен сдать один человек? Покажи расчёт."
        chat.send()
        try await fixture.wait(seconds: 240) { !chat.busy }
        let followUp = try XCTUnwrap(chat.items.last)
        print("Fixture follow-up: \(followUp.text)")
        XCTAssertEqual(Set((followUp.fileEvidence ?? []).map(\.name)), Set(notes.keys))
        XCTAssertNil(followUp.problem)
        XCTAssertTrue(followUp.text.contains("900"), followUp.text)
        await engine.unload()
    }
    #endif

    /// Optional model-quality check. All dialogue and pixels here are fixtures.
    func testLFMContextualScreenConsent() async throws {
        let directory = try modelsDirectory()
        let weight = try lfmWeight(in: directory)
        let engine = LocalEngine()
        let options = LocalOptions(contextLimit: ScreenRequestControl.decisionLimit, contextUse: .decision,
                                   temperature: 0, maxOutputTokens: ScreenRequestControl.decisionOutput)
        let offer = "Хочешь, я посмотрю на твой экран?"
        let samples = [
            (offer, "Ну, посмотри.", true),
            (offer, "Да, глянь пожалуйста.", true),
            (offer, "Смотри.", true),
            (offer, "Да, если можешь.", true),
            (offer, "Пока нет, я сам.", false),
            (offer, "Не надо, потом.", false),
            ("Я упомянул экран. Хочешь узнать время?", "Да.", false),
            ("Похоже, я вижу, в чём проблема. Посчитать заново?", "Да.", false),
            ("Я могу посмотреть на экран. Хочешь?", "Давай.", true),
            (offer, "А сколько будет стоить такой просмотр?", false),
            ("Я вижу, ты торопишься. Хочешь узнать время?", "Да.", false),
            ("Хочешь, я посмотрю прогноз погоды?", "Ну, посмотри.", false),
            ("У тебя два монитора. Могу написать инструкцию по настройке.", "Давай.", false),
            ("Хочешь, посмотрю на экран и объясню ошибку на сайте?", "Ну, посмотри.", true),
            ("Вижу, ты упомянул экран. Прочитать документ в папке?", "Давай.", false),
            (offer, "Давай, взгляни.", true),
            (offer, "Лучше посмотри договор в папке.", false),
            (offer, "Нет, пока обойдёмся.", false),
            (offer, "Да, давай", true),
            (offer, "Нет, посмотри лучше в интернете.", false),
            (offer, "Что ты сейчас предложила?", false),
            ("Я не вижу, что происходит. Могу посмотреть, если хочешь.", "Ну, посмотри.", true),
            ("Что случилось?", "Ну, посмотри.", false),
            ("Хочешь, я перейду по ссылке?", "Давай", false),
            ("Открыть файл со сметой?", "Да, посмотри.", false),
            ("Что случилось?", "Посмотри экран и прочитай ошибку.", true)
        ]
        for (answer, consent, expected) in samples {
            let recent = [Turn(role: "user", text: "Не понимаю, что происходит."),
                          Turn(role: "assistant", text: answer)]
            let messages = ScreenRequestControl.verificationPrompt(consent, preceding: recent)
            if messages.isEmpty {
                XCTAssertFalse(expected, consent)
                continue
            }
            let reply = try await engine.generate(file: weight, family: .lfm3, messages: messages, tools: [],
                                                   thinking: false, options: options, onText: { _ in })
            XCTAssertEqual(ScreenRequestControl.requestsLook(reply.text), expected, "\(answer) / \(consent) → \(reply.text)")
        }
        await engine.unload()
    }

    /// Reopen an existing offer, then take the real voice, tool verification
    /// and vision paths. Only the screen pixels and speech transcript are fake.
    @MainActor func testLFMSpokenConsentUsesOneFreshFrameFromAnOpenChat() async throws {
        let directory = try modelsDirectory()
        let weight = try lfmWeight(in: directory)
        let projector = try lfmProjector(in: directory)
        let fixture = try ChatFixture()
        defer { fixture.close() }
        try await fixture.models.importModel(weight)
        try await fixture.wait(seconds: 30) { !fixture.models.checkingModel }
        if !fixture.models.capabilities.vision {
            try await fixture.models.setProjector(projector, for: XCTUnwrap(fixture.models.current))
            try await fixture.wait(seconds: 30) { !fixture.models.checkingModel }
        }
        XCTAssertTrue(fixture.models.capabilities.vision)
        let store = ChatStore(directory: fixture.root.appending(path: "chat"))
        let snapshot = ChatSnapshot(items: [
            ChatItem(user: true, text: "Какого цвета у меня сейчас фон?"),
            ChatItem(user: false, text: "Хочешь, я посмотрю на твой экран?")
        ], contextStart: 0, currentScope: "local", memory: ContextMemory(), usage: 150, generating: false)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            store.save(snapshot, changedFrom: 0) { continuation.resume(with: $0) }
        }
        let engine = LocalEngine()
        let chat = fixture.session(engine)
        defer { chat.stop() }
        chat.toolsEnabled = true
        chat.settings.contextLimit = 4096
        chat.settings.temperature = 0
        chat.settings.thinking = false
        let image = try solidImage(red: 1, blue: 0, width: 960, height: 540)
        var count = 0
        var control = ScreenRequestControl()
        control.inspect = {
            count += 1
            return .init(jpeg: image, accessValid: { true })
        }
        chat.send(spokenText: "Ну, посмотри.", fastVoice: true, screenControl: control)
        try await fixture.wait(seconds: 90) { !chat.busy }
        let answer = try XCTUnwrap(chat.items.last)
        print("Contextual voice: \(count) frame(s), \(answer.problem ?? chat.error ?? answer.text)")
        XCTAssertEqual(count, 1)
        XCTAssertEqual(answer.screenInspection, true)
        XCTAssertNil(answer.problem)
        XCTAssertTrue(answer.text.localizedCaseInsensitiveContains("красн"), answer.text)
        await engine.unload()
    }

    /// One synthetic frame and a long conversation. Exercise multimodal
    /// tokenization with the actual projector, including its position count.
    func testLFMReadsRecentDialogueWithOneFrameAt4K() async throws {
        let directory = try modelsDirectory()
        let weight = try lfmWeight(in: directory)
        let projector = try lfmProjector(in: directory)
        let engine = LocalEngine()
        let frame = try solidImage(red: 1, blue: 0, width: 960, height: 540)
        let config = ScreenRequestDefaults.current
        var rows = [ChatItem]()
        for n in 1...96 {
            rows.append(ChatItem(user: true, text: "Вариант \(n). Предлагаю разместить крупный заголовок над картинкой."))
            rows.append(ChatItem(user: false, text: "Хорошо. Чтобы можно было прочитать текст, добавим подложку."))
        }
        // The name is far enough back to fall outside the conservative
        // provider estimate. It fits in LFM's actual window with this frame.
        rows.insert(contentsOf: [
            ChatItem(user: true, text: "Давай назовём наш проект «Зефир»."),
            ChatItem(user: false, text: "Решено, название проекта — «Зефир».")
        ], at: rows.count - 48)
        let prompt = ScreenRequestPrompt(items: rows[...], jpeg: frame, role: "Ты помощник.", language: "ru",
            question: "Напомни название нашего проекта и укажи цвет экрана. Напиши только название и цвет.",
            summary: "Готовим обложку альбома.", contextLimit: 4096)
        let comment = ScreenCommentPrompt(items: rows[...], jpeg: frame, role: "Ты помощник.", prompt: config.comments.prompt,
            language: "ru", recent: [], recognizedText: [], contextLimit: 4096)
        for (history, limit) in [(prompt.history, config.look.outputLimit), (comment.history, config.comments.outputLimit)] {
            let request = history.turns
            let count = OSAllocatedUnfairLock(initialState: 0)
            let options = LocalOptions(contextLimit: 4096, contextUse: .oneShot, temperature: 0, projector: projector,
                imagePixelLimit: 960, screenHistory: history, maxOutputTokens: limit, onContext: { usage in count.withLock { $0 = usage.tokens } })
            let response = try await boundedText { onText in
                try await engine.generate(file: weight, family: .lfm3, messages: request, tools: [], thinking: false,
                                          options: options, onText: onText)
            }
            let tokens = count.withLock { $0 }
            print("4K visual input: \(tokens), estimate: \(ContextMemory.estimatedTokens(request)), fallback turns: \(request.count), reply: \(response)")
            XCTAssertGreaterThan(tokens, 3_000)
            XCTAssertLessThanOrEqual(tokens + limit, 4096)
            XCTAssertEqual(request.flatMap(\.images), [frame])
            XCTAssertGreaterThan(request.count, 8)
            if limit == config.look.outputLimit {
                XCTAssertTrue(response.localizedCaseInsensitiveContains("зефир"), response)
                XCTAssertTrue(response.localizedCaseInsensitiveContains("красн"), response)
            }
        }
        await engine.unload()
    }

    /// A blank frame has no story of its own. Only the recap sets the
    /// requested colour. The recent dialogue confirms which work it applies to.
    func testLFMAutonomousCommentConnectsRecapDialogueAndFrame() async throws {
        let directory = try modelsDirectory()
        let weight = try lfmWeight(in: directory)
        let projector = try lfmProjector(in: directory)
        let engine = LocalEngine()
        let jpeg = try solidImage(red: 1, blue: 0, width: 960, height: 540)
        let rows = [
            ChatItem(user: true, text: "У обложки наконец появилось название — «Зефир»."),
            ChatItem(user: false, text: "Принято. Проверим фон перед отправкой.")
        ]
        let prompt = ScreenCommentPrompt(items: rows[...], jpeg: jpeg, role: "Ты помощник.",
            prompt: "Следи за цветом фона обложки. Если он не тот, назови проект, согласованный цвет и цвет на экране.",
            language: "ru", recent: [], recognizedText: [],
            summary: "Делаем обложку альбома. Заказчик согласовал только синий фон.", contextLimit: 4096, family: .lfm3)
        let options = LocalOptions(contextLimit: 4096, contextUse: .oneShot, temperature: 0, projector: projector,
            imagePixelLimit: 960, screenHistory: prompt.history, maxOutputTokens: ScreenRequestDefaults.current.comments.outputLimit)
        let reply = try await engine.generate(file: weight, family: .lfm3, messages: prompt.turns, tools: [], thinking: false,
                                              options: options, onText: { _ in })
        await engine.unload()
        let spoken = try XCTUnwrap(ScreenCommentPrompt.spokenText(reply, recent: []), reply.text)
        print("Autonomous comment: \(spoken)")
        for fact in ["син", "красн"] {
            XCTAssertTrue(spoken.localizedCaseInsensitiveContains(fact), spoken)
        }
    }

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

    private func solidImage(red: CGFloat, blue: CGFloat, width: Int = 384, height: Int = 384) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
                                              bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: red, green: 0, blue: blue, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let png = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return png as Data
    }
}
#endif
