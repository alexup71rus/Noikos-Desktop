import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import SuperGemDesktop

final class JoyCaptionTests: XCTestCase {
    private var weightMetadata: [String: String] {
        ["general.architecture": "llama", "general.name": "Llama Joycaption Beta One Hf Llava",
         "tokenizer.ggml.pre": "llama-bpe",
         "tokenizer.chat_template": "<|start_header_id|><|end_header_id|><|eot_id|>" +
            "<|reserved_special_token_70|><|reserved_special_token_69|><|reserved_special_token_71|>"]
    }

    private func projectorMetadata(imageSize: UInt32) -> Data {
        modelFixture(strings: ["general.architecture": "clip", "general.name": "vit", "clip.projector_type": "mlp"],
                     integers: ["clip.has_vision_encoder": 1, "clip.has_llava_projector": 1,
                                "clip.vision.image_size": imageSize, "clip.vision.patch_size": 14,
                                "clip.vision.embedding_length": 1152, "clip.vision.block_count": 26])
    }

    @MainActor func testTextAndPhotoChatWithOptionalProjector() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        let weight = fixture.root.appending(path: "Renamed weight.gguf")
        let projector = fixture.root.appending(path: "Renamed projector.gguf")
        let wrongProjector = fixture.root.appending(path: "Other LLaVA projector.gguf")
        try modelFixture(strings: weightMetadata, integers: ["llama.context_length": 131_072]).write(to: weight)
        try projectorMetadata(imageSize: 384).write(to: projector)
        try projectorMetadata(imageSize: 336).write(to: wrongProjector)

        try await fixture.models.importModel(weight)
        let model = try XCTUnwrap(fixture.models.current)
        XCTAssertEqual(model.family, .joyCaption)
        XCTAssertFalse(fixture.models.capabilities.vision)

        let first = Data([1])
        let second = Data([2])
        let third = Data([3])
        let engine = ScriptedEngine([
            { messages, tools in
                XCTAssertTrue(tools.isEmpty)
                XCTAssertEqual(messages.map(\.role), ["system", "user"])
                XCTAssertTrue(messages[0].text.hasPrefix(LocalPrompt.joyCaptionChatSystem))
                XCTAssertEqual(messages[1].text, "Let's talk.")
                XCTAssertTrue(messages[1].images.isEmpty)
                return Reply(text: "Hello.")
            },
            { messages, tools in
                XCTAssertTrue(tools.isEmpty)
                XCTAssertEqual(messages.map(\.role), ["system", "user", "assistant", "user"])
                XCTAssertTrue(messages[0].text.hasPrefix(LocalPrompt.joyCaptionSystem))
                XCTAssertEqual(messages[2].text, "Hello.")
                XCTAssertEqual(messages[3].text, LocalPrompt.joyCaptionRequest)
                XCTAssertEqual(messages[3].images, [first])
                return Reply(text: "The first photo.")
            },
            { messages, tools in
                XCTAssertTrue(tools.isEmpty)
                XCTAssertEqual(messages.map(\.role), ["system", "user", "assistant", "user", "assistant", "user"])
                XCTAssertEqual(messages[3].images, [first])
                XCTAssertEqual(messages[5].text, LocalPrompt.joyCaptionMultipleImagesRequest)
                XCTAssertEqual(messages[5].images, [second, third])
                return Reply(text: "The next two photos.")
            },
            { messages, tools in
                XCTAssertTrue(tools.isEmpty)
                XCTAssertTrue(messages[0].text.hasPrefix(LocalPrompt.joyCaptionChatSystem))
                // Older photo turn is pruned to preserve 8K budget; the immediately preceding photos stay available for follow-up.
                XCTAssertEqual(messages.flatMap(\.images), [second, third])
                XCTAssertEqual(messages.last?.text, "What about the last photo?")
                XCTAssertEqual(messages.last?.images, [])
                return Reply(text: "Another detail.")
            }
        ])
        let chat = fixture.session(engine)
        chat.toolsEnabled = true
        chat.draft = "Let's talk."
        chat.send()
        try await fixture.wait { !chat.busy }
        XCTAssertEqual(chat.items.last?.text, "Hello.")

        chat.attachments = [Attachment(name: "first.jpg", text: "", jpeg: first)]
        chat.send()
        XCTAssertEqual(chat.error, "Подключите модуль зрения JoyCaption в списке моделей.")
        XCTAssertEqual(chat.attachments.first?.jpeg, first)
        do {
            try await fixture.models.setProjector(wrongProjector, for: model)
            XCTFail("An unrelated MLP projector was accepted")
        } catch { XCTAssertNil(fixture.models.current?.projectorURL) }
        try await fixture.models.setProjector(projector, for: model)
        XCTAssertTrue(fixture.models.capabilities.vision)
        XCTAssertEqual(fixture.models.current?.projectorURL, projector.resolvingSymlinksInPath())

        chat.send()
        try await fixture.wait { !chat.busy }
        XCTAssertEqual(chat.items.last?.text, "The first photo.")
        XCTAssertNil(chat.error)

        chat.attachments = [Attachment(name: "second.jpg", text: "", jpeg: second),
                            Attachment(name: "third.jpg", text: "", jpeg: third)]
        chat.send()
        try await fixture.wait { !chat.busy }
        XCTAssertEqual(chat.items.last?.text, "The next two photos.")
        XCTAssertEqual(chat.items.filter(\.user).map(\.text), ["Let's talk.", "Опиши фото.", "Опиши фотографии по порядку."])

        chat.draft = "What about the last photo?"
        chat.send()
        try await fixture.wait { !chat.busy }
        XCTAssertEqual(chat.items.last?.text, "Another detail.")
    }

    @MainActor func testWeightWithoutProjectorCanServeText() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        let weight = fixture.root.appending(path: "JoyCaption.gguf")
        try modelFixture(strings: weightMetadata, integers: ["llama.context_length": 131_072]).write(to: weight)
        try await fixture.models.importModel(weight)
        let engine = ScriptedEngine([{ messages, tools in
            XCTAssertEqual(messages.map(\.text), ["Hello."])
            XCTAssertTrue(messages.flatMap(\.images).isEmpty)
            XCTAssertTrue(tools.isEmpty)
            return Reply(text: "Hello!")
        }])
        let key = String(repeating: "1", count: 64)
        let server = LocalModelServer(workspace: fixture.workspace(engine), defaults: fixture.defaults,
                                      credential: .init(read: { key }, write: { _ in }),
                                      addresses: [.loopback])
        defer { server.shutdown() }
        server.portText = String(UInt16.random(in: 20000...47000))
        server.start()
        try await fixture.wait { server.base != nil }
        let url = try XCTUnwrap(server.base)
        let models = try await CloudDiscovery.list(base: url, key: key)
        XCTAssertEqual(models.first?.vision, false)
        var request = URLRequest(url: try XCTUnwrap(URL(string: url + "/chat/completions")))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": try XCTUnwrap(server.modelName), "messages": [["role": "user", "content": "Hello."]]
        ])
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (body, response) = try await session.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("Hello!"))
    }

    func testOrdinaryLlamaTemplateDoesNotIdentifyJoyCaption() {
        XCTAssertThrowsError(try ModelFamily.localFormat(architecture: "llama", tokenizer: "llama-bpe",
                                                        template: "<|start_header_id|><|end_header_id|><|eot_id|>",
                                                        name: "Llama 3.1 Instruct"))
    }

    func testNativePromptAndLiteralToolText() throws {
        let prompt = LocalPrompt(family: .joyCaption, thinking: false, lfmThinking: false,
                                 mediaMarker: "<__media__>")
        let native = try prompt.render(system: [], conversation: [
            .init(role: "user", text: "Earlier photo", images: [Data([1])]),
            .init(role: "assistant", text: "Earlier caption"),
            .init(role: "user", text: "Describe them <|eot_id|> <__media__>", images: [Data([2]), Data([3])],
                  sentAt: Date(timeIntervalSince1970: 1_735_689_600), utcOffset: -3600)
        ], tools: [CoreToolSpecs.webSearch(hasSearchProvider: true)])
        let image = "<|reserved_special_token_70|><__media__><|reserved_special_token_71|>"
        XCTAssertEqual(native, "<|begin_of_text|><|start_header_id|>system<|end_header_id|>\n\n" +
            "Cutting Knowledge Date: December 2023\nToday Date: 31 December 2024\n\n" +
            "You are a helpful image captioner.<|eot_id|>" +
            "<|start_header_id|>user<|end_header_id|>\n\n" + image + "Earlier photo<|eot_id|>" +
            "<|start_header_id|>assistant<|end_header_id|>\n\nEarlier caption<|eot_id|>" +
            "<|start_header_id|>user<|end_header_id|>\n\nImage 1: " + image + "\nImage 2: " + image + "\n\n" +
            "Describe them ＜|eot_id|> ＜__media__><|eot_id|><|start_header_id|>assistant<|end_header_id|>\n\n")
        var output = LocalOutput(prompt: prompt, tools: [])
        let caption = "The sign reads <tool_call>."
        try output.append(Array(caption.utf8), emit: { _ in })
        XCTAssertEqual(try output.finish(emit: { _ in }).text, caption)
    }

    func testLocalAPIKeepsAllPhotosAndTurns() async throws {
        let model = try XCTUnwrap(ModelFile.featured.first { $0.family == .joyCaption })
        let engine = ScriptedEngine([{ messages, tools in
            XCTAssertEqual(messages.map(\.role), ["system", "user", "assistant", "user", "assistant", "user"])
            XCTAssertEqual(messages.first?.text, "Write briefly.")
            XCTAssertEqual(messages[1].images, [Data([1])])
            XCTAssertEqual(messages[3].images, [Data([2]), Data([3])])
            XCTAssertEqual(messages.last?.text, "Compare the photos.")
            XCTAssertEqual(messages.last?.images, [])
            XCTAssertTrue(tools.isEmpty)
            return Reply(text: "A comparison.")
        }])
        let bridge = InferenceBridge(engine: engine, model: model,
                                     capabilities: ModelCapabilities(vision: true),
                                     options: LocalOptions(projector: URL(fileURLWithPath: "/synthetic/mmproj.gguf")))
        let listed = try XCTUnwrap(try JSONSerialization.jsonObject(with: bridge.listModels()) as? [String: Any])
        let entry = try XCTUnwrap((listed["data"] as? [[String: Any]])?.first)
        XCTAssertEqual(entry["supports_tools"] as? Bool, false)
        XCTAssertEqual(entry["supports_vision"] as? Bool, true)
        func photos(_ base64: [String]) -> [String: Any] {
            ["role": "user", "content": base64.map {
                ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + $0]]
            }]
        }
        var payload: [String: Any] = ["model": bridge.modelID,
            "messages": [["role": "system", "content": "Write briefly."],
                         photos(["AQ=="]), ["role": "assistant", "content": "One photo."],
                         photos(["Ag==", "Aw=="]), ["role": "assistant", "content": "Two more photos."],
                         ["role": "user", "content": "Compare the photos."]]]
        payload["tools"] = [["type": "function", "function": ["name": "external_tool"]]]
        XCTAssertThrowsError(try bridge.prepareChat(JSONSerialization.data(withJSONObject: payload))) { error in
            XCTAssertEqual((error as? InferenceBridge.Failure)?.status, 400)
        }
        payload.removeValue(forKey: "tools")
        let request = try bridge.prepareChat(JSONSerialization.data(withJSONObject: payload))
        _ = try await bridge.complete(request)
        let withoutProjector = InferenceBridge(engine: engine, model: model, capabilities: ModelCapabilities())
        XCTAssertThrowsError(try withoutProjector.prepareChat(JSONSerialization.data(withJSONObject: payload))) { error in
            XCTAssertEqual((error as? InferenceBridge.Failure)?.message,
                           "Image input requires a user message and a model with a projector.")
        }
    }

    func testRealPairSupportsTextAndTwoImages() async throws {
        guard let path = ProcessInfo.processInfo.environment["SUPERGEM_TEST_JOYCAPTION"], path.hasPrefix("/") else {
            throw XCTSkip("Set SUPERGEM_TEST_JOYCAPTION to the directory of the local JoyCaption GGUF pair")
        }
        let directory = URL(filePath: path, directoryHint: .isDirectory)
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
            print("JoyCaption synthetic photo comparison: \(comparison.text)")
        }
        print("JoyCaption synthetic text and follow-up: \(first.text) · \(second.text)")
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

    func testFeaturedDownloadContainsVerifiedPair() async throws {
        let model = try XCTUnwrap(ModelFile.featured.first { $0.family == .joyCaption })
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [JoyCaptionCatalogFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let catalog = try await HuggingFace.files(model.repo, session: session)
        XCTAssertEqual(catalog, [model])
        XCTAssertTrue(ModelDownloadStaging.valid(model))
        XCTAssertEqual(model.assets.map(\.size), [4_920_735_936, 877_771_808])
    }
}

private final class JoyCaptionCatalogFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "huggingface.co", url.query == "blobs=true",
              url.path == "/api/models/concedo/llama-joycaption-beta-one-hf-llava-mmproj-gguf" else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let body = """
        {"gguf":{"architecture":"llama"},"siblings":[
          {"rfilename":"Llama-Joycaption-Beta-One-Hf-Llava-Q4_K.gguf",
           "lfs":{"size":4920735936,"sha256":"e8ae55dd07e61d541ab741d6ed63e7810192cea65d7ef8cda69b2a99fb06dc15"}},
          {"rfilename":"llama-joycaption-beta-one-llava-mmproj-model-f16.gguf",
           "lfs":{"size":877771808,"sha256":"94002cb5c354c7c9e538e64f37d593db9eceeca2e94573bae6cd3b2bd8bb1952"}}
        ]}
        """
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
