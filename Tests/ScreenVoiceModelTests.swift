import AppKit
import XCTest
@testable import SuperGemDesktop

/// Opt-in local regression check. All dialogue, images and settings are synthetic.
@MainActor
final class ScreenVoiceModelTests: XCTestCase {
    private func visionModel() throws -> (URL, ModelFile, URL) {
        guard let path = ProcessInfo.processInfo.environment["SUPERGEM_TEST_SCREEN_MODEL"], path.hasPrefix("/") else {
            throw XCTSkip("Set SUPERGEM_TEST_SCREEN_MODEL to the installed catalogued vision GGUF")
        }
        let url = URL(filePath: path)
        let model = try XCTUnwrap(ModelFile.knownModels.first { $0.id == url.deletingPathExtension().lastPathComponent })
        let projector = try XCTUnwrap(model.projectorURL(in: url.deletingLastPathComponent()))
        return (url, model, projector)
    }

    func testRequestOnlyDecisionWithoutHistory() async throws {
        let (url, model, _) = try visionModel()
        let engine = LocalEngine()
        let options = LocalOptions(contextLimit: ScreenCommentControl.decisionLimit, contextUse: .decision,
                                   temperature: 0, maxOutputTokens: ScreenCommentControl.decisionOutput)
        for (utterance, expected) in [
            ("Посмотри на экран. Какой сейчас номер выхода?", true),
            ("Переведи надпись с экрана.", true),
            ("Взгляни, что сейчас у меня на экране.", true),
            ("Как у тебя работает доступ к экрану?", false),
            ("Найди в интернете время вылета.", false),
            ("Переведи слово «выход» на английский.", false)
        ] {
            let response = try await engine.generate(file: url, family: model.family,
                messages: ScreenCommentControl.verificationPrompt(utterance), tools: [], thinking: false,
                options: options, onText: { _ in })
            print("Isolated intent · \(utterance) · \(response.text.prefix(40))")
            XCTAssertEqual(ScreenCommentControl.requestsLook(response.text), expected, utterance)
        }
        await engine.unload()
    }

    func testClarificationsAndControlIntentsAfterAScreenReply() async throws {
        let (url, model, _) = try visionModel()
        let engine = LocalEngine()
        let options = LocalOptions(contextLimit: ScreenCommentControl.decisionLimit, contextUse: .decision,
                                   temperature: 0, maxOutputTokens: ScreenCommentControl.decisionOutput)
        let scenarios: [(String, Set<String>)] = [
            ("В каком чате, а куда ты смотришь?", ["SAME", "LOOK"]),
            ("А что за окно у тебя там открыто?", ["SAME", "LOOK"]),
            ("А в какой программе это видно?", ["SAME", "LOOK"]),
            ("Нет, всю фразу переведи.", ["SAME", "LOOK"]),
            ("Не-не, чуть ниже.", ["LOOK"]),
            ("А сейчас?", ["LOOK"]),
            ("Проверь, уже закончилось?", ["LOOK"]),
            ("Спасибо, дальше я сам.", ["NONE"]),
            ("Я просто хочу посмотреть, как именно ты работаешь.", ["NONE"]),
            ("Что ты мне сказала минуту назад?", ["NONE"]),
            ("Как у тебя работает доступ к экрану?", ["NONE"]),
            ("Как перевести слово «выход»?", ["NONE"]),
            ("Сколько будет восемь плюс два?", ["NONE"]),
            ("Помолчи три минуты.", ["PAUSE 3"])
        ]
        for (utterance, expected) in scenarios {
            let reply = try await engine.generate(file: url, family: model.family,
                messages: ScreenCommentControl.verificationPrompt(utterance, followUp: true, includeControls: true),
                tools: [], thinking: false, options: options, onText: { _ in })
            let action = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
            print("Clarification intent · \(utterance) · \(action.prefix(36))")
            XCTAssertTrue(expected.contains(action), "\(utterance) -> \(action), expected one of \(expected.sorted())")
        }
        await engine.unload()
    }

    func testStandaloneScreenReading() async throws {
        let (url, model, projector) = try visionModel()
        let fixture = try ChatFixture(weights: [url, projector])
        defer { fixture.close() }
        fixture.models.selectLocal(model)
        try await fixture.wait { !fixture.models.checkingModel }
        let engine = LocalEngine()
        let chat = fixture.session(ObservedEngine(engine))
        let frame = try slide("EXIT 53")
        var control = ScreenCommentControl(isPaused: false) { _ in false }
        control.automatic = false
        control.imagePurpose = .localRequest
        control.inspect = { ScreenSnapshot.Result(jpeg: frame, accessValid: { true }) }
        chat.send(spokenText: "Посмотри на экран. Какой сейчас номер выхода?", fastVoice: true, screenControl: control)
        try await fixture.wait(seconds: 45) { !chat.busy }
        let answer = try XCTUnwrap(chat.items.last)
        print("Isolated visual question · \(answer.text.prefix(140))")
        XCTAssertEqual(answer.screenInspection, true)
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.numberStyle = .spellOut
        let words = try XCTUnwrap(formatter.string(from: 53))
        let expected = #"\b(?:53|"# + NSRegularExpression.escapedPattern(for: words) + #")\b"#
        if answer.text.range(of: expected, options: [.regularExpression, .caseInsensitive]) == nil {
            // Compare the same pixels with no chat history, tools or system message.
            let recognized = try Attachment(name: "synthetic.jpg", text: "", jpeg: frame).recognizingPhoto()
            var options = LocalOptions(contextLimit: 4096, contextUse: .oneShot, temperature: 0,
                                       projector: projector, maxOutputTokens: 96)
            options.imagePixelLimit = control.imagePurpose.profile.maximumPixelSize
            let raw = try await engine.generate(file: url, family: model.family,
                messages: [Turn(role: "user", text: chat.items[0].text, images: [frame])],
                tools: [], thinking: false, options: options, onText: { _ in })
            XCTFail("Expected 53. Reply: \(answer.text.prefix(100)). Vision OCR: \(recognized.text.prefix(40)). Raw model: \(raw.text.prefix(100))")
        }
        await engine.unload()
    }

    func testAutomaticObservationOnNewSign() async throws {
        let (url, model, projector) = try visionModel()
        let fixture = try ChatFixture(weights: [url, projector])
        defer { fixture.close() }
        fixture.models.selectLocal(model)
        try await fixture.wait { !fixture.models.checkingModel }
        let engine = LocalEngine()
        let chat = fixture.session(engine)
        let result = try await chat.describeScreen(try slide("EXIT 34"),
            prompt: "Я жду номер выхода. Сообщи его, когда он появится на табло.", language: "ru")
        print("Synthetic observation · \(result.comment ?? result.status)")
        XCTAssertTrue(result.comment?.contains("34") == true)
        XCTAssertTrue(chat.items.isEmpty)
        #if DEBUG
        // Vision projector remains resident under the model's idle lifecycle
        // instead of reloading on every frame.
        let projectorHeld = await engine.hasVisionProjector
        XCTAssertTrue(projectorHeld)
        #endif
        await engine.unload()
    }

    func testClarifyingAnAutomaticCommentUsesTheCurrentPicture() async throws {
        let (url, model, projector) = try visionModel()
        let fixture = try ChatFixture(weights: [url, projector])
        defer { fixture.close() }
        fixture.models.selectLocal(model)
        try await fixture.wait { !fixture.models.checkingModel }
        let engine = LocalEngine()
        let chat = fixture.session(ObservedEngine(engine))
        chat.settings.temperature = 0
        let frames = try [slide("CHAT 42"), slide("OPEN FILE")]
        var pictures = 0
        var control = ScreenCommentControl(isPaused: false) { _ in
            XCTFail("Unrelated speech must not change the pause")
            return false
        }
        control.imagePurpose = .localRequest
        control.inspect = {
            guard pictures < frames.count else { XCTFail("Unexpected extra capture"); throw CancellationError() }
            defer { pictures += 1 }
            return .init(jpeg: frames[pictures], accessValid: { true })
        }
        func ask(_ text: String) async throws -> ChatItem {
            let config = ScreenCommentDefaults.current.context
            let context = DefaultResources.render(config.available, ["scope": config.display]) + "\n"
                + DefaultResources.render(config.automatic, ["scope": config.display])
            chat.send(spokenText: text, fastVoice: true, screenControl: control, screenContext: context)
            try await fixture.wait(seconds: 45) { !chat.busy }
            let reply = try XCTUnwrap(chat.items.last)
            XCTAssertNil(reply.problem)
            print("Visual clarification · \(pictures) · \(reply.text.prefix(140))")
            return reply
        }
        XCTAssertTrue(chat.appendScreenComment("В чате появилось сообщение."))
        let chatName = try await ask("В каком чате, а куда ты смотришь?")
        XCTAssertEqual(chatName.screenInspection, true)
        XCTAssertEqual(pictures, 1)
        XCTAssertTrue(chatName.text.contains("42"))
        let translated = try await ask("Нет, всю фразу переведи.")
        XCTAssertEqual(translated.screenInspection, true)
        XCTAssertEqual(pictures, 2)
        let translation = translated.text.lowercased()
        XCTAssertTrue(translation.contains("откр") && translation.contains("файл"), translated.text)
        XCTAssertFalse(translation.contains("42"))
        _ = try await ask("Сейчас я просто хочу понять, как ты работаешь.")
        _ = try await ask("Переключу модель я сам, а пока хочу посмотреть, как именно ты работаешь.")
        XCTAssertEqual(pictures, 2)
        await engine.unload()
    }

    func testSpokenScreenTaskWithInstalledVisionModel() async throws {
        let (url, model, projector) = try visionModel()
        let bundle = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Vendor/SuperGem/Skills/Bundled")
        var requests = [String]()
        let fixture = try ChatFixture(weights: [url, projector], bundle: bundle, weather: { args in
            requests.append("weather")
            let data: [String: Any] = [
                "city": "Тула", "country": "Россия", "temperature_c": -7, "feels_like_c": -10,
                "condition": "Пасмурно", "weather_code": 3, "is_day": true,
                "humidity_pct": 80, "wind_kmh": 13, "timezone": "Europe/Moscow", "days": []
            ]
            return SkillToolOutput(text: try toolJSON(data), data: data, detail: "Тула")
        }, webSearch: { _, provider, _ in
            requests.append("web")
            return try toolJSON(["provider": provider.rawValue, "results": [
                ["url": "https://example.invalid", "title": "Светлячок", "snippet": "Музей Светлячок откроется 23 июня."]
            ]])
        })
        fixture.hub.webEnabled = true
        defer { fixture.close() }
        fixture.models.selectLocal(model)
        try await fixture.wait { !fixture.models.checkingModel }
        XCTAssertTrue(fixture.models.capabilities.vision)
        let engine = LocalEngine()
        let chat = fixture.session(ObservedEngine(engine))
        chat.settings.temperature = 0
        var paused = 0
        var captures = 0
        let images = try [slide("EXIT 42"), slide("EXIT 16"), slide("EXIT 79"), slide("EXIT 53")]
        func ask(_ text: String, automatic: Bool = true) async throws -> ChatItem {
            var control = ScreenCommentControl(isPaused: paused > 0) { paused = $0; return true }
            control.automatic = automatic
            control.imagePurpose = .localRequest
            control.inspect = {
                captures += 1
                return ScreenSnapshot.Result(jpeg: images[min(captures - 1, images.count - 1)], accessValid: { true })
            }
            let config = ScreenCommentDefaults.current.context
            let context = DefaultResources.render(config.available, ["scope": config.display])
                + (automatic ? "\n" + (paused > 0 ? config.paused : DefaultResources.render(config.automatic, ["scope": config.display])) : "")
            chat.send(spokenText: text, fastVoice: true, screenControl: control, screenContext: context)
            try await fixture.wait(seconds: 90) { !chat.busy }
            let row = try XCTUnwrap(chat.items.last)
            print("Synthetic voice test · \(text) · captures \(captures) · pause \(paused) · \(row.text.prefix(140))")
            XCTAssertNil(row.problem)
            return row
        }
        let capability = try await ask("Ты можешь видеть экран?")
        XCTAssertFalse(capability.text.isEmpty)
        XCTAssertFalse(capability.text.contains(ScreenCommentControl.look.name),
                       "A voice user should not need an internal tool name: \(capability.text)")
        XCTAssertNil(capability.screenInspection)
        XCTAssertNil(capability.screenCapture)
        XCTAssertEqual(captures, 0)
        _ = try await ask("Поставь комментарии на паузу.")
        XCTAssertEqual(paused, 5)
        _ = try await ask("Можно поменять время, вместо пяти минут поставить десять?")
        XCTAssertEqual(paused, 10)
        let recall = try await ask("Ты же только что поставила паузу на десять минут.")
        XCTAssertNil(recall.screenPauseMinutes, "A recollection must not restart the timer")
        XCTAssertEqual(paused, 10)
        _ = try await ask("Как перевести фразу «посмотри на экран» на английский?")
        XCTAssertEqual(captures, 0)
        _ = try await ask("Сколько будет два плюс три? Ответь цифрой.")
        #if DEBUG
        let warmPrefix = await engine.lastInputTokens + engine.reusedTokenCount
        #endif
        let first = try await ask("Посмотри на экран и переведи слайд на русский.")
        XCTAssertEqual(first.screenInspection, true)
        XCTAssertEqual(first.screenCapture?.scope, .display)
        XCTAssertEqual(captures, 1)
        XCTAssertTrue(first.text.lowercased().contains("выход") && first.text.contains("42"))
        let second = try await ask("Сделай новый снимок и переведи текст на нём.", automatic: false)
        XCTAssertEqual(second.screenInspection, true)
        XCTAssertEqual(captures, 2)
        XCTAssertTrue(second.text.lowercased().contains("выход") && second.text.contains("16"))
        let followUp = try await ask("А теперь? Переведи ещё раз.")
        XCTAssertTrue(followUp.text.lowercased().contains("выход") && followUp.text.contains("79"))
        XCTAssertEqual(paused, 10)
        XCTAssertEqual(captures, 3)
        #if DEBUG
        // Vision projector remains resident under the model's idle lifecycle
        // instead of reloading on every frame.
        let projectorHeld = await engine.hasVisionProjector
        XCTAssertTrue(projectorHeld)
        #endif
        _ = try await ask("А сколько будет четыре плюс пять? Ответь цифрой.")
        #if DEBUG
        let reused = await engine.reusedTokenCount
        print("Previous text input: \(warmPrefix) tokens, reused after screen: \(reused)")
        XCTAssertGreaterThanOrEqual(reused, warmPrefix - 10)
        #endif
        _ = try await ask("Не смотри на экран. Переведи «good morning».")
        XCTAssertEqual(captures, 3)
        XCTAssertTrue(requests.isEmpty)
        let weather = try await ask("Какая сейчас погода в Туле?")
        let temperature = weather.text.lowercased().replacingOccurrences(of: " ", with: "")
        XCTAssertTrue(["-7", "−7", "минус7", "минуссемь", "7градусовмороза"].contains { temperature.contains($0) },
                      "The synthetic weather tool returned minus seven")
        let search = try await ask("Поищи в интернете, когда откроется музей Светлячок.")
        XCTAssertTrue(search.text.contains("23"))
        XCTAssertEqual(requests, ["weather", "web"])
        XCTAssertEqual(captures, 3)
        let direct = try await ask("Посмотри на экран. Какой сейчас номер выхода?", automatic: false)
        XCTAssertEqual(direct.screenInspection, true)
        XCTAssertTrue(direct.text.contains("53"))
        XCTAssertEqual(captures, 4)
        await chat.saveForBackground()
        let dir = fixture.root.appending(path: "chat")
        let reopened = try XCTUnwrap(ChatStore(directory: dir).load())
        XCTAssertEqual(reopened.items.filter { $0.screenInspection == true }.count, 4)
        XCTAssertTrue(reopened.items.allSatisfy { $0.attachments.isEmpty && $0.toolTurns.allSatisfy { $0.images.isEmpty } })
        for file in try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            XCTAssertNotEqual(file.pathExtension, "jpeg")
            let bytes = try Data(contentsOf: file)
            XCTAssertTrue(images.allSatisfy { bytes.range(of: $0) == nil })
        }
        await engine.unload()
    }

    private func slide(_ title: String) throws -> Data {
        let size = NSSize(width: 960, height: 540)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.white.setFill()
            rect.fill()
            let origin = title.count > 7 ? 145 : 210
            (title as NSString).draw(at: .init(x: CGFloat(origin), y: 210),
                withAttributes: [.font: NSFont.boldSystemFont(ofSize: 110), .foregroundColor: NSColor.black])
            return true
        }
        let data = try XCTUnwrap(image.tiffRepresentation)
        return try XCTUnwrap(NSBitmapImageRep(data: data)?.representation(using: .jpeg, properties: [.compressionFactor: 0.95]))
    }
}

/// Diagnostic for the synthetic fixture only. Distinguish a routing mistake
/// from the classifier timing out or the main model ignoring a tool result.
private actor ObservedEngine: ChatInference {
    let model: LocalEngine
    init(_ model: LocalEngine) { self.model = model }
    func unload() async { await model.unload() }
    func resetConversation() async { await model.resetConversation() }

    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions, onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        let start = ContinuousClock.now
        do {
            let reply = try await model.generate(file: file, family: family, messages: messages,
                                                 tools: tools, thinking: thinking, forceTool: forceTool,
                                                 options: options, onText: onText)
            if options.contextUse == .decision {
                print("Decision · \(start.duration(to: .now)) · \(reply.text.prefix(48).debugDescription)")
            }
            return reply
        } catch {
            print("Synthetic inference · \(options.contextUse) · \(start.duration(to: .now)) · \(error)")
            throw error
        }
    }
}
