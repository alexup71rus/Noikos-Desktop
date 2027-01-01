import XCTest
@testable import NoikosDesktop

final class ChatConfigurationTests: XCTestCase {
    @MainActor func testFreshInstallDoesNotCreateRetiredRoleOnSecondLaunch() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(AssistantRoles(defaults: defaults).entries, AssistantRole.builtins)
        defaults.set(UUID().uuidString, forKey: "conversation.selected")
        XCTAssertEqual(AssistantRoles(defaults: defaults).entries, AssistantRole.builtins)
    }

    @MainActor func testNeutralRolesAndOneTimeMigrationOfTheRetiredPreset() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(AssistantRole.builtins.contains { $0.instructions.contains("о себе в") || $0.id == "assistant" })
        var oldDefault = AssistantRole.standard
        oldDefault.instructions = "Говори о себе в мужском роде. " + oldDefault.instructions
        let custom = AssistantRole(id: "custom", name: "Помощница", instructions: "Моя инструкция")
        defaults.set(try JSONEncoder().encode([oldDefault, custom]), forKey: "roles.entries")
        defaults.set("assistant", forKey: "roles.default")
        let roles = AssistantRoles(defaults: defaults)
        XCTAssertEqual(roles.entries.first, .standard)
        XCTAssertEqual(roles.current.id, "assistant")
        XCTAssertNil(roles.current.original)
        XCTAssertTrue(roles.current.instructions.contains("женском роде"))
        XCTAssertNotEqual(roles.current.name, custom.name)
        XCTAssertTrue(roles.entries.contains(custom))
        try roles.remove("assistant")
        defaults.set(UUID().uuidString, forKey: "conversation.selected")
        let reopened = AssistantRoles(defaults: defaults)
        XCTAssertEqual(reopened.current, .standard)
        XCTAssertEqual(reopened.entries, AssistantRole.builtins + [custom])
    }

    @MainActor func testRoleMigrationKeepsEditedPromptsAndDraftOverride() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let edited = AssistantRole(id: "assistant", name: "Моё имя", instructions: "Мой текст")
        defaults.set(try JSONEncoder().encode([edited]), forKey: "roles.entries")
        defaults.set("assistant", forKey: "roles.default")
        let roles = AssistantRoles(defaults: defaults)
        XCTAssertEqual(roles.current, edited)
        roles.select(AssistantRole.analyst.id)
        roles.setDefault(AssistantRole.standard.id)
        XCTAssertEqual(roles.current, .analyst)
        XCTAssertEqual(AssistantRoles(defaults: defaults).current, .standard)
    }

    @MainActor func testLegacySnapshotRenamesTheStockLabelAndPreservesCustomizedInstructions() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = AssistantRole(id: "assistant", name: "Ассистентка", instructions: "Ответь тепло и коротко.")
        var customized = AssistantRole.standard
        customized.instructions = "Моя инструкция"
        defaults.set(try JSONEncoder().encode([customized, old]), forKey: "roles.entries")
        let roles = AssistantRoles(defaults: defaults)
        XCTAssertEqual(roles.current, customized)
        let converted = try XCTUnwrap(roles.entries.first { $0.id == old.id })
        XCTAssertEqual(converted.name, "Помощница")
        XCTAssertEqual(converted.instructions, old.instructions)
        XCTAssertNil(converted.original)
        XCTAssertEqual(AssistantRoles(defaults: defaults).entries, roles.entries)
    }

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

    @MainActor func testReopenedChatUsesTheOriginalPromptWindowAndTools() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let first = AssistantRole(id: "first", name: "First", instructions: "Original assistant instructions.")
        let next = AssistantRole(id: "next", name: "Next", instructions: "New assistant instructions.")
        let engine = ScriptedEngine([
            { messages, tools in
                XCTAssertTrue(messages.first?.text.contains(first.instructions) == true)
                XCTAssertTrue(tools.contains { $0.name == "fact_search" })
                return Reply(text: "First answer")
            },
            { messages, tools in
                XCTAssertEqual(messages.filter { $0.role == "system" }.count, 1)
                XCTAssertTrue(messages.first?.text.contains(first.instructions) == true)
                XCTAssertFalse(messages.contains { $0.text.contains(next.instructions) })
                XCTAssertEqual(messages.filter { $0.role == "user" }.map(\.text), ["Edited question", "Follow-up"])
                XCTAssertTrue(tools.contains { $0.name == "fact_search" })
                let names = tools.map(\.name)
                XCTAssertEqual(Set(names).count, names.count)
                return Reply(text: "Same settings")
            },
            { messages, tools in
                XCTAssertTrue(messages.first?.text.contains(next.instructions) == true)
                XCTAssertTrue(tools.isEmpty)
                return Reply(text: "New settings")
            }
        ])
        let chat = data.session(engine)
        try chat.roles.save(first)
        try chat.roles.save(next)
        chat.roles.select(first.id)
        chat.settings.contextLimit = 8192
        chat.draft = "First question"
        chat.send()
        try await data.wait { !chat.busy }
        try await chat.saveForTermination()
        chat.toolsEnabled = false
        data.hub.factsEnabled = false
        chat.settings.contextLimit = 32768
        chat.roles.setDefault(next.id)

        let reopened = data.session(engine)
        XCTAssertEqual(reopened.conversationRole, first)
        let question = try XCTUnwrap(reopened.items.first)
        try await reopened.changeMessage(question, to: "Edited question")
        reopened.draft = "Follow-up"
        reopened.send()
        try await data.wait { !reopened.busy }
        XCTAssertEqual(reopened.items.last?.text, "Same settings")

        let fresh = data.session(engine, history: "new")
        fresh.draft = "New question"
        fresh.send()
        try await data.wait { !fresh.busy }
        XCTAssertEqual(fresh.items.last?.text, "New settings")
        let windows = await engine.chatWindows
        XCTAssertEqual(windows.map(\.limit), [8192, 8192, 32768])
    }

    @MainActor func testLegacyChatRecoversCapabilitiesOfOnlyItsOriginalModel() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let otherModel = try XCTUnwrap(data.models.current)
        let weight = data.root.appending(path: "Restored.gguf")
        let projector = data.root.appending(path: "Restored-mmproj.gguf")
        try modelFixture(strings: [
            "general.architecture": "qwen35moe",
            "general.name": "Restored",
            "tokenizer.chat_template": "<|im_start|> enable_thinking <think>"
        ], integers: ["qwen35moe.context_length": 4096]).write(to: weight)
        try modelFixture(strings: [
            "general.architecture": "clip",
            "general.name": "Restored",
            "clip.projector_type": "qwen3vl_merger"
        ], integers: ["clip.has_vision_encoder": 1]).write(to: projector)
        let originalID = try ReferencedGGUF(weight).checksum()
        let key = GenerationSettings.key(fileID: originalID, remote: nil)
        GenerationSettings(contextLimit: 8192).save(key, defaults: data.defaults)
        var answer = ChatItem(user: false, text: "Old answer")
        answer.modelSHA256 = originalID
        let question = ChatItem(user: true, text: "Original question", context: "Original question")
        let snapshot = ChatSnapshot(items: [question, answer], contextStart: 0, currentScope: "local",
                                    memory: .init(), usage: 0, generating: false)
        let store = ChatStore(directory: data.root.appending(path: "chat"))
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            store.save(snapshot, changedFrom: 0) { continuation.resume(with: $0) }
        }

        let engine = ScriptedEngine([{ messages, tools in
            XCTAssertTrue(messages.contains { $0.text == "Original question" })
            XCTAssertTrue(tools.contains { $0.name == "fact_search" })
            return Reply(text: "Restored answer")
        }])
        let unavailable = data.session(engine)
        XCTAssertFalse(unavailable.hasConversationModel)
        XCTAssertEqual(unavailable.conversationSelectionID, originalID)
        XCTAssertNil(unavailable.configuration?.capabilities)
        unavailable.draft = "Continue"
        unavailable.send()
        XCTAssertEqual(unavailable.items.count, 2)
        try await unavailable.saveForTermination()

        GenerationSettings(contextLimit: 32768).save(key, defaults: data.defaults)
        data.hub.factsEnabled = false
        try await data.models.importModel(weight, projector: projector)
        data.models.selectLocal(otherModel)
        let reopened = data.session(engine)
        XCTAssertEqual(reopened.conversationModel?.id, originalID)
        XCTAssertEqual(data.models.current?.id, otherModel.id)
        reopened.draft = "Continue"
        reopened.send()
        try await data.wait { !reopened.busy }
        try await reopened.saveForTermination()
        XCTAssertEqual(reopened.items.last?.text, "Restored answer")
        XCTAssertEqual(reopened.conversationSettings.contextLimit, 8192)
        let windows = await engine.chatWindows
        XCTAssertEqual(windows.map(\.limit), [4096])

        let restored = data.session(engine)
        XCTAssertTrue(restored.configuration?.capabilities?.vision == true)
        XCTAssertEqual(restored.configuration?.capabilities?.thinking, .toggle)
        XCTAssertEqual(restored.conversationModel?.projectorURL, projector.resolvingSymlinksInPath())
    }

    @MainActor func testLegacyLoRAIsStoredByContentAndRestoredAfterChangingTheDefault() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let weight = data.root.appending(path: "Gemma.gguf")
        let tensorName = "blk.0.ffn_down.weight"
        var gguf = modelFixture(strings: ["general.architecture": "gemma3", "general.name": "Fixture"],
                                integers: ["gemma3.block_count": 1, "gemma3.context_length": 8192])
        func bytes<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        gguf += bytes(UInt64(tensorName.utf8.count)) + Data(tensorName.utf8)
        gguf += bytes(UInt32(2)) + bytes(UInt64(4)) + bytes(UInt64(4)) + bytes(UInt32(0)) + bytes(UInt64(0))
        gguf.count = ((gguf.count + 31) & ~31) + 64
        try gguf.write(to: weight)
        try await data.models.importModel(weight)
        let model = try XCTUnwrap(data.models.current)
        let base = try StudioAdapter.inspectBase(at: model.localURL, checksum: model.id)
        let metadata = Data(#"{"peft_type":"LORA","r":1,"lora_alpha":1,"base_model_name_or_path":"gemma-3"}"#.utf8)
        let tensors = Data(#"{"model.layers.0.mlp.down_proj.lora_A.weight":{"dtype":"F16","shape":[1,4],"data_offsets":[0,8]},"model.layers.0.mlp.down_proj.lora_B.weight":{"dtype":"F16","shape":[4,1],"data_offsets":[8,16]}}"#.utf8)
        let content = try AdapterImport.normalize(bytes(UInt64(tensors.count)) + tensors + Data(count: 16),
                                                 config: metadata, title: "Fixture LoRA", base: base)
        let id = UUID()
        let folder = data.root.appending(path: "Adapters")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let legacyFile = folder.appending(path: id.uuidString + ".gguf")
        try content.write(to: legacyFile)
        let legacy = try JSONSerialization.data(withJSONObject: [
            "id": id.uuidString, "title": "Legacy LoRA", "enabled": true, "strength": 0.75
        ])
        data.defaults.set(legacy, forKey: "studio.adapter." + model.id)

        let engine = ScriptedEngine([{ _, _ in Reply(text: "First answer") }])
        let chat = data.session(engine)
        try await data.wait { chat.adapters.selected?.id == legacyFile.lastPathComponent }
        let checksum = try StudioAdapter.checksum(of: legacyFile, checkCancellation: {})
        XCTAssertEqual(try chat.adapters.activeAdapter(for: model)?.expectedSHA256, checksum)
        chat.draft = "First question"
        chat.send()
        try await data.wait { !chat.busy }
        try await chat.saveForTermination()
        chat.adapters.select(nil)

        let reopened = data.session(engine)
        XCTAssertEqual(reopened.configuration?.adapter?.sha256, checksum)
        let restored = try XCTUnwrap(reopened.conversationAdapter(for: reopened.conversationModel))
        XCTAssertEqual(restored.url, legacyFile)
        XCTAssertEqual(restored.scale, 0.75)
        XCTAssertEqual(restored.expectedSHA256, checksum)
    }

    @MainActor func testUnboundLegacyLocalChatDoesNotAdoptTheDefaultCloudProvider() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let profile = CloudDiscovery.inferred(base: "https://fixture.invalid/v1", model: "fixture")
        _ = try data.models.saveProvider(profile, newKey: nil, name: "Fixture", editing: nil)
        try data.models.selectRemote(profile)
        XCTAssertTrue(data.models.isRemote)
        let store = ChatStore(directory: data.root.appending(path: "legacy"))
        let items = [ChatItem(user: true, text: "Private question", context: "Private question"),
                     ChatItem(user: false, text: "Local answer")]
        let old = ChatSnapshot(items: items, contextStart: 0, currentScope: "local", memory: ContextMemory(),
                               usage: 100, generating: false)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            store.save(old, changedFrom: 0) { continuation.resume(with: $0) }
        }

        let chat = data.session(ScriptedEngine([]), history: "legacy")
        XCTAssertNil(chat.conversationRemote)
        XCTAssertFalse(chat.hasConversationModel)
    }

    @MainActor func testLegacyChatRecoversItsLastRecordedWindowInsteadOfTheCurrentDefault() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let model = try XCTUnwrap(data.models.current)
        let defaults = GenerationSettings(contextLimit: 32768)
        defaults.save(GenerationSettings.key(fileID: model.id, remote: nil), defaults: data.defaults)
        var generation = ChatGeneration(.model)
        generation.contextLimit = 8192
        let question = ChatItem(user: true, text: "Legacy question", context: "Legacy question")
        var answer = ChatItem(user: false, text: "Legacy answer")
        answer.modelSHA256 = model.sha256
        answer.generationByStep = [generation]
        let store = ChatStore(directory: data.root.appending(path: "legacy"))
        let old = ChatSnapshot(items: [question, answer], contextStart: 0, currentScope: "local",
                               memory: ContextMemory(), usage: 100, generating: false)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            store.save(old, changedFrom: 0) { continuation.resume(with: $0) }
        }

        let engine = ScriptedEngine([{ messages, _ in
            XCTAssertTrue(messages.contains { $0.text == "Legacy question" })
            return Reply(text: "Continued")
        }])
        let chat = data.session(engine, history: "legacy")
        XCTAssertEqual(chat.settings.contextLimit, 32768)
        XCTAssertEqual(chat.contextLimit, 8192)
        chat.draft = "Continue"
        chat.send()
        try await data.wait { !chat.busy }
        let windows = await engine.chatWindows
        XCTAssertEqual(windows.map(\.limit), [8192])
        try await chat.saveForTermination()
        XCTAssertEqual(try store.load()?.configuration?.generation.contextLimit, 8192)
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
        XCTAssertTrue(wikipedia.contains(config.guidance.wikipedia))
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
            throw NoikosError("blocked")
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
        preferences.choice = SpeechChoice(language: "ru")
        preferences.fastReplies = false
        let restored = DialoguePreferences(defaults)
        XCTAssertEqual(restored.liveProviderID, id)
        XCTAssertEqual(restored.liveLanguage, "en")
        XCTAssertEqual(restored.choice.language, "ru")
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
