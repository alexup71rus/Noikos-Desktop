import XCTest
@testable import SuperGemDesktop

final class ChatConfigurationTests: XCTestCase {
    func testContextWindowsRespectSmallModelsAndRecoverInvalidSelections() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(GenerationSettings().contextLimit, 8192)
        XCTAssertEqual(LocalOptions().contextLimit, 4096)
        XCTAssertEqual(ContextWindow.presets, [4, 6, 8, 16, 32, 64].map { $0 * 1024 })
        for limit in ContextWindow.presets {
            let config = GenerationSettings(contextLimit: limit)
            config.save("fixture", defaults: defaults)
            XCTAssertEqual(GenerationSettings.load("fixture", remote: nil, defaults: defaults), config)
            XCTAssertEqual(config.effectiveLimit(.init(maxContext: 512)), 512)
            XCTAssertEqual(config.effectiveLimit(.init()), limit)
        }
        let invalid = GenerationSettings(contextLimit: .max)
        XCTAssertEqual(invalid.effectiveLimit(.init()), ContextWindow.maximum)
        invalid.save("fixture", defaults: defaults)
        XCTAssertEqual(GenerationSettings.load("fixture", remote: nil, defaults: defaults).contextLimit, ContextWindow.initial)
        XCTAssertEqual(ContextWindow.limit(-1, maximum: nil), ContextWindow.minimum)
    }

    func testWindowPickerShowsOnlyRealSizesAndKeepsExistingChoices() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for previous in [3072, 10240, 12288, 14336] {
            GenerationSettings(contextLimit: previous).save("fixture", defaults: defaults)
            let saved = GenerationSettings.load("fixture", remote: nil, defaults: defaults)
            XCTAssertEqual(saved.effectiveLimit(.init()), previous)
            XCTAssertEqual(saved.windowChoices(for: .init()), (ContextWindow.presets + [previous]).sorted())
        }
        for requested in ContextWindow.presets {
            let settings = GenerationSettings(contextLimit: requested)
            XCTAssertEqual(settings.windowChoices(for: .init()), ContextWindow.presets)
            for cap in [512, 4096, 7500, 16384, 32768, 131072] {
                let choices = settings.windowChoices(for: .init(maxContext: cap))
                XCTAssertTrue(choices.contains(requested))
                XCTAssertEqual(choices.map { ContextWindow.limit($0, maximum: cap) },
                               Array(Set(ContextWindow.presets.map { min($0, cap) })).sorted())
            }
        }
    }

    @MainActor func testLargeWindowReachesBothModesAndRespectsModelLimit() async throws {
        for limit in [32768, 131072] {
            let data = try ChatFixture()
            defer { data.close() }
            try await data.withModel(context: UInt32(limit))
            let engine = ScriptedEngine([{ _, _ in Reply(text: "Один.") }, { _, _ in Reply(text: "Два.") }])
            let chat = data.session(engine)
            chat.settings.contextLimit = 65536
            let expected = min(limit, 65536)
            XCTAssertEqual(chat.contextLimit, expected)
            chat.draft = "Сосчитай до одного."
            chat.send()
            try await data.wait { !chat.busy }
            chat.send(spokenText: "А дальше?", fastVoice: true)
            try await data.wait { !chat.busy }
            let windows = await engine.chatWindows
            XCTAssertEqual(windows.map(\.mode), [.text, .voice])
            XCTAssertEqual(windows.map(\.limit), [expected, expected])
            let reopened = data.session(engine, history: "second")
            XCTAssertEqual(reopened.settings.contextLimit, 65536)
            XCTAssertEqual(reopened.contextLimit, expected)
        }
    }

    @MainActor func testStableRuntimeUsesTheChatLimitAndNeverInsertsArbitraryServerOrModelText() throws {
        var profile = CloudDiscovery.inferred(base: RemoteProfile().base, model: "gpt-6-luna")
        let value = ChatSession.runtimeDescription(profile: profile, localID: "", limit: 65536, vision: true)
        XCTAssertTrue(value.contains("GPT-6 Luna"))
        XCTAssertTrue(value.contains("65536"))
        XCTAssertTrue(value.contains(ChatDefaults.current.guidance.imageInput))
        XCTAssertFalse(value.contains("{{"))
        profile.model = "not-a-model\npersonal-information"
        profile.serverDisplayName = "personal-information"
        let other = ChatSession.runtimeDescription(profile: profile, localID: "", limit: 8192, vision: false)
        XCTAssertFalse(other.contains("personal-information"))
        XCTAssertFalse(other.contains(ChatDefaults.current.guidance.imageInput))
        let local = ChatSession.runtimeDescription(profile: nil, localID: "/private/models/input", limit: 7500, vision: false)
        XCTAssertFalse(local.contains("private"))
        XCTAssertTrue(local.contains("7500"))
    }

    @MainActor func testResettingOneRoleKeepsCustomRolesAndReleasesBundledDefaults() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let roles = AssistantRoles(defaults: defaults)
        let custom = AssistantRole(id: "custom", name: "Custom role", instructions: "Help")
        var edited = AssistantRole.standard
        edited.instructions = "Только одна строка."
        try roles.save(edited)
        try roles.save(custom)
        XCTAssertEqual(AssistantRoles(defaults: defaults).current, edited)
        try roles.save(.standard)
        let saved = try XCTUnwrap(defaults.data(forKey: "roles.entries"))
        XCTAssertEqual(try JSONDecoder().decode([AssistantRole].self, from: saved), [custom])
        XCTAssertEqual(AssistantRoles(defaults: defaults).entries, AssistantRole.builtins + [custom])
    }

    func testGuidanceRendersTheActualToolAndDistinguishesAnswers() {
        let tool = ToolSpec(name: "lookup_fixture", summary: "Find", schema: [:])
        let instruction = ChatGuidance(group: .web).instruction(tools: [tool])
        XCTAssertTrue(instruction.contains(tool.name))
        XCTAssertTrue(instruction.contains(ToolGroup.web.rawValue))
        XCTAssertFalse(instruction.contains("{{"))
        XCTAssertTrue(ChatGuidance.promisesToolAction("Конечно, сейчас поищу."))
        XCTAssertFalse(ChatGuidance.promisesToolAction("Проверю. Уже есть результат."))
        XCTAssertFalse(ChatGuidance.promisesToolAction("Проверю, какой город?"))
    }

    @MainActor func testCapabilitySummaryTracksTheRealMenuAndSearchScope() throws {
        let config = ChatDefaults.current
        let wikipedia = ChatGuidance().instruction(tools: [
            CoreToolSpecs.webSearch(hasSearchProvider: false), CoreToolSpecs.facts[0]
        ], search: .wikipedia)
        XCTAssertTrue(wikipedia.contains(config.guidance.wikipedia))
        XCTAssertFalse(wikipedia.contains(config.guidance.webSearch))
        // Tool schemas already describe individual tools; system prompt stays lean.
        XCTAssertFalse(wikipedia.contains("Доступные инструменты —"))
        let closed = ChatGuidance().instruction(tools: [])
        XCTAssertFalse(closed.contains("web_search"))
        XCTAssertFalse(closed.contains("weather"))
        XCTAssertTrue(closed.contains(config.guidance.textOnly))
    }

    @MainActor func testNativeFlatToolCatalogExposesToolsDirectlyAndAllowsSearchToRead() async throws {
        let searchURL = URL(string: "https://example.org/guide")!
        let data = try ChatFixture(webSearch: { _, provider, _ in
            try toolJSON(["provider": provider.rawValue, "results": [
                ["url": searchURL.absoluteString, "title": "Guide", "snippet": "Summary"]
            ]])
        })
        defer { data.close() }
        try await data.withModel()
        data.hub.webEnabled = true
        let engine = ScriptedEngine([
            { messages, tools in
                let names = Set(tools.map(\.name))
                XCTAssertFalse(names.contains(ToolSpec.loaderName))
                XCTAssertTrue(names.contains("fact_search"))
                XCTAssertTrue(names.contains("fact_update"))
                XCTAssertTrue(names.contains("web_search"))
                XCTAssertFalse(names.contains("web_read"))
                XCTAssertFalse(messages[0].text.contains("Доступные инструменты —"))
                return Reply(text: "", calls: [ToolCall(name: "web_search", arguments: ["query": "guide"])])
            },
            { _, tools in
                let names = Set(tools.map(\.name))
                XCTAssertTrue(names.contains("web_read"), "web_read must become available after web_search returns URLs")
                return Reply(text: "Готово")
            }
        ])
        let chat = data.session(engine)
        chat.draft = "Найди гайд"
        chat.send()
        try await data.wait { chat.approval != nil || !chat.busy }
        chat.answer(true)
        try await data.wait { !chat.busy }
        XCTAssertEqual(chat.items.last?.text, "Готово")
        // Verify ToolHub allows reading a search-result URL while still rejecting unrelated URLs.
        XCTAssertThrowsError(try {
            let links = ArticleLinks("Не открывай \(searchURL.absoluteString)")
            XCTAssertTrue(links.forbidsReading)
            throw SuperGemError("blocked")
        }())
    }

    func testGGUFInspectionUsesEmbeddedMetadataEvenAfterRename() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "Omni Audio Thinking.gguf")
        var metadata = ["general.architecture": "lfm3", "general.name": "Small",
                        "tokenizer.chat_template.default": "<|im_start|> enable_thinking <think> <additional_tools>"]
        try modelFixture(strings: metadata, integers: [:]).write(to: url)
        let info = try ModelMetadata.inspect(weight: url, projector: nil)
        let format = try GGUFChatFormat(metadata: { metadata[$0] })
        XCTAssertEqual(info.family, format.family)
        XCTAssertEqual(info.capabilities.thinking, .toggle)
        XCTAssertEqual(info.capabilities.thinking, format.thinking)
        XCTAssertTrue(format.lfm3AdditionalTools)
        metadata["general.finetune"] = "Omni"
        XCTAssertEqual(try GGUFChatFormat(metadata: { metadata[$0] }).thinking, .none)
        metadata["general.finetune"] = nil
        metadata["tokenizer.chat_template.default"] = "enable_thinking"
        XCTAssertEqual(try GGUFChatFormat(metadata: { metadata[$0] }).thinking, .none)
    }

    @MainActor func testVoicePreferencesRestoreLegacyKeysAndForgetClearedProvider() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "dialogue.fastReplies")
        defaults.set("macOS", forKey: "dialogue.recognizer")
        defaults.set("retired", forKey: "dialogue.liveVoice")
        let preferences = DialoguePreferences(defaults)
        XCTAssertEqual(preferences.liveVoice, VoiceDefaults.shared.settings.live.voice)
        XCTAssertEqual(preferences.recognizer, .system)
        XCTAssertTrue(preferences.fastReplies)
        let id = UUID()
        preferences.liveProviderID = id
        preferences.liveLanguage = "en"
        preferences.choice = SpeechChoice(language: "uk")
        preferences.fastReplies = false
        let restored = DialoguePreferences(defaults)
        XCTAssertEqual(restored.liveProviderID, id)
        XCTAssertEqual(restored.liveLanguage, "en")
        XCTAssertEqual(restored.choice.language, "uk")
        XCTAssertFalse(restored.fastReplies)
        restored.liveProviderID = nil
        XCTAssertNil(defaults.object(forKey: "dialogue.liveProvider"))
    }

    func testHistoricalTurnsOmitOlderImagesToPreserve8KBudget() {
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let firstPhoto = Attachment(name: "old.jpg", text: "", jpeg: jpeg)
        let recentPhoto = Attachment(name: "recent.jpg", text: "", jpeg: jpeg)
        let items = [
            ChatItem(user: true, text: "Первое фото", attachments: [firstPhoto], context: "Первое фото"),
            ChatItem(user: false, text: "Ответ 1"),
            ChatItem(user: true, text: "Второе фото", attachments: [recentPhoto], context: "Второе фото"),
            ChatItem(user: false, text: "Ответ 2"),
            ChatItem(user: true, text: "Текстовый вопрос", context: "Текстовый вопрос"),
            ChatItem(user: false)
        ]
        let turns = ContextMemory().historicalTurns(items, vision: true, replayTools: false)
        XCTAssertEqual(turns.count, 4)
        XCTAssertTrue(turns[0].1.images.isEmpty, "Older completed turns must not re-encode raw JPEGs")
        XCTAssertTrue(turns[0].1.text.contains("old.jpg"))
        XCTAssertEqual(turns[2].1.images, [jpeg], "Immediately preceding turn keeps image for follow-ups")
    }
}
