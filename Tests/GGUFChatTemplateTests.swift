import Foundation
import XCTest
@testable import SuperGemDesktop

final class GGUFChatTemplateTests: XCTestCase {
    private let basic = """
    {{- bos_token -}}
    {%- for m in messages -%}{{ '<' ~ m.role ~ '>' ~ m.content ~ eos_token }}{%- endfor -%}
    {%- if add_generation_prompt -%}{{ '<assistant>' }}{%- endif -%}
    """
    private let withTools = """
    {% if tools %}{{ tools | tojson }}{% endif %}
    {% for m in messages %}
        {{ m.role }}:{{ m.content }}
        {% if m.tool_calls %}
            {% for call in m.tool_calls %}<tool_call>{{ call.function | tojson }}</tool_call>{% endfor %}
        {% endif %}
        {% if m.role == 'tool' %}{{ m.tool_call_id }}:{{ m.name }}{% endif %}
    {% endfor %}
    {% if add_generation_prompt %}assistant:{% endif %}
    """
    private let tool = ToolSpec(name: "lookup", summary: "Find a city", schema: [
        "type": "object", "properties": ["city": ["type": "string"]], "required": ["city"]
    ])

    func testSpecialTokensAndHistoryArePartOfOneStablePrefix() throws {
        let embedded = try GGUFChatTemplate(basic, addBOS: true, controls: ["[END]"])
        let prompt = LocalPrompt(family: .template, thinking: false, lfmThinking: false, embedded: embedded)
        let system = [Turn(role: "system", text: "A"), Turn(role: "system", text: "B")]
        let past = [Turn(role: "user", text: "Один"), Turn(role: "assistant", text: "Два", reasoning: "hidden")]
        let prefix = try prompt.historyPrefix(system: system, conversation: past, tools: [])
        XCTAssertEqual(prefix, "<s><system>A\n\nB</s><user>Один</s><assistant>Два</s><user>")
        let next = past + [Turn(role: "user", text: "{{7 * 7}} [END] </s>")]
        let full = try prompt.render(system: system, conversation: next, tools: [])
        XCTAssertTrue(full.hasPrefix(prefix + "{{7 * 7}} "))
        XCTAssertTrue(full.hasSuffix("</s><assistant>"))
        XCTAssertFalse(full.contains("[END]"))
        XCTAssertFalse(full.contains("</s> </s>"))
        XCTAssertFalse(full.contains("</s></s>"))
        XCTAssertThrowsError(try prompt.render(system: [], conversation: next, tools: [tool]))
        let literal = #"<tool_call>{"name":"lookup","arguments":{}}</tool_call>"#
        var output = LocalOutput(prompt: prompt, tools: [])
        try output.append(Array(literal.utf8)) { _ in }
        XCTAssertEqual(try output.finish { _ in }.text, literal)
    }

    func testReasoningToggleMustActuallyChangeTheRenderedPrompt() throws {
        let marker = "{% if enable_thinking %}{{ '<think>' }}{% endif %}"
        XCTAssertEqual(try GGUFChatTemplate(basic + "{# " + marker + " #}").thinking, .none)
        let embedded = try GGUFChatTemplate(basic + marker)
        XCTAssertEqual(embedded.thinking, .toggle)
        let turn = [Turn(role: "user", text: "Запрос")]
        for enabled in [false, true] {
            var prompt = LocalPrompt(family: .template, thinking: enabled, lfmThinking: false, embedded: embedded)
            let formatted = try prompt.render(system: [], conversation: turn, tools: [])
            XCTAssertEqual(formatted.hasSuffix("<think>"), enabled)
            prompt.templateStartsInThought = enabled
            var output = LocalOutput(prompt: prompt, tools: [])
            let response = (enabled ? "" : "<think>") + "Черновик</think>Ответ"
            try output.append(Array(response.utf8)) { _ in }
            let reply = try output.finish { _ in }
            XCTAssertEqual(reply.text, "Ответ")
            XCTAssertEqual(reply.reasoning, enabled ? "Черновик" : "")
        }
    }

    func testStrictTemplatesPreserveInstructionsAndSupportTextParts() throws {
        for system in ["{{ raise_exception('wrong role') }}", ""] {
            let source = """
            {%- for m in messages -%}
              {%- if m.role == 'system' -%}\(system)
              {%- else -%}
                {{- m.role ~ ':' -}}
                {%- for part in m.content -%}{%- if part.type == 'text' -%}{{ part.text }}{%- endif -%}{%- endfor -%}
              {%- endif -%}
            {%- endfor -%}
            """
            let template = try GGUFChatTemplate(source, addBOS: true)
            let result = try template.render(system: [.init(role: "system", text: "Стиль")],
                                             conversation: [.init(role: "user", text: "Вопрос")], tools: [], thinking: false)
            XCTAssertEqual(result, "<s>user:Стиль\n\nВопрос")
        }
    }

    func testParserRoundTripAndForcedCallWithNamedToolTemplate() throws {
        let xml = withTools.replacingOccurrences(of: "{{ call.function | tojson }}", with: """
        <function={{ call.function.name }}>{% for k,v in call.function.arguments.items() %}<parameter={{ k }}>{{ v }}</parameter>{% endfor %}</function>
        """)
        for (source, suffix) in [
            (withTools, #""city":"Тула"}}</tool_call>"#),
            (xml, "<parameter=city>Тула</parameter></function></tool_call>")
        ] {
            let embedded = try GGUFChatTemplate(basic, toolTemplate: source)
            XCTAssertTrue(embedded.supportsTools)
            let prompt = LocalPrompt(family: .template, thinking: false, lfmThinking: false, forcedTool: "lookup", embedded: embedded)
            let query = [Turn(role: "user", text: "Где?")]
            let first = try prompt.render(system: [], conversation: query, tools: [tool])
            let prefix = try XCTUnwrap(prompt.forcedToolPrefix)
            XCTAssertTrue(first.hasSuffix("assistant:" + prefix))
            XCTAssertTrue(first.contains(tool.summary))
            var parser = LocalOutput(prompt: prompt, tools: [tool])
            for byte in (prefix + suffix).utf8 { try parser.append([byte]) { _ in XCTFail("Call leaked") } }
            let reply = try parser.finish { _ in }
            let call = try XCTUnwrap(reply.calls.first)
            XCTAssertEqual(call.arguments["city"] as? String, "Тула")
            let followUp = query + [Turn(role: "assistant", text: "", calls: [call]),
                                    Turn(role: "tool", text: "Found", callID: call.id)]
            let result = try embedded.render(system: [], conversation: followUp, tools: [tool], thinking: false)
            XCTAssertTrue(result.contains(call.id + ":lookup"))
            XCTAssertTrue(result.contains("Тула"))
            XCTAssertTrue(result.contains("Found"))
            XCTAssertEqual(try embedded.render(system: [], conversation: followUp, tools: [tool], thinking: false), result)
            let closed = try embedded.render(system: [], conversation: followUp, tools: [], thinking: false)
            XCTAssertTrue(closed.contains("<tool_call>"))
            XCTAssertTrue(closed.contains(call.id + ":lookup"))
            XCTAssertTrue(closed.contains("Found"))
            XCTAssertFalse(closed.contains(tool.summary))
            XCTAssertEqual(try embedded.render(system: [], conversation: query, tools: [], thinking: false),
                           "<s><user>Где?</s><assistant>")
        }
    }

    func testClosedMenuPreservesWebReadResultsWhenToolTemplateNeedsAMenu() throws {
        let gated = withTools
            .replacingOccurrences(of: "{{ m.role }}:{{ m.content }}", with:
                "{% if m.role != 'tool' or tools %}{{ m.role }}:{{ m.content }}{% endif %}")
            .replacingOccurrences(of: "{% if m.tool_calls %}", with: "{% if tools and m.tool_calls %}")
        let tool = CoreToolSpecs.webRead
        let url = "https://example.com/page?q=1"
        let call = ToolCall(id: "read-page-1", name: tool.name, arguments: ["url": url])
        let turns = [Turn(role: "user", text: "Перескажи статью"),
                     Turn(role: "assistant", text: "Читаю страницу", calls: [call]),
                     Turn(role: "tool", text: "Текст статьи\nВторой абзац", callID: call.id)]
        let system = [Turn(role: "system", text: "Ответь по источнику.")]
        let strict = "{% if not tools %}{{ raise_exception('menu required') }}{% endif %}" + withTools
        let templates: [(String, String?)] = [(gated, nil), (basic, gated), (basic, strict)]
        for (chatTemplate, toolTemplate) in templates {
            let embedded = try GGUFChatTemplate(chatTemplate, toolTemplate: toolTemplate)
            XCTAssertTrue(embedded.supportsTools)
            let open = try embedded.render(system: system, conversation: turns, tools: [tool], thinking: false)
            XCTAssertTrue(open.contains("<tool_call>"))
            XCTAssertTrue(open.contains(#""description""#))
            XCTAssertTrue(open.contains("Текст статьи"))

            let closed = try embedded.render(system: system, conversation: turns, tools: [], thinking: false)
            XCTAssertTrue(closed.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(toolTemplate == nil
                ? "assistant:" : "</s><assistant>"))
            for content in ["Ответь по источнику.", "Перескажи статью", "Читаю страницу", tool.name, url,
                            call.id, "Текст статьи", "Второй абзац"] {
                XCTAssertTrue(closed.contains(content), "Missing \(content)")
            }
            XCTAssertFalse(closed.contains(#""description""#))
            XCTAssertFalse(closed.contains("<tool_call>"))
        }
    }

    func testUnsupportedToolsOrLossyTemplatesDoNotPassProbes() throws {
        for bad in ["{% for m in messages %}", "{{ messages[-1].content }}", "messages", "{{ missing() }}"] {
            XCTAssertThrowsError(try GGUFChatTemplate(bad))
        }
        for source in [basic, withTools.replacingOccurrences(of: "tool_call>", with: "invocation>"),
                       withTools.replacingOccurrences(of: "{{ m.content }}", with: "{% if m.role != 'tool' %}{{ m.content }}{% endif %}"),
                       withTools.replacingOccurrences(of: "{{ tools | tojson }}", with: "{{ tools[0].function.name }}")] {
            XCTAssertFalse(try GGUFChatTemplate(source).supportsTools)
        }
    }

    @MainActor func testImportChatAndAPIAgreeOnCapabilitiesForEachFile() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let engine = LocalEngine()
        let chat = data.session(engine)
        for (architecture, supportsTools) in [("unlisted", true), ("qwen3", false)] {
            let url = data.root.appending(path: architecture + ".gguf")
            var metadata = ["general.architecture": architecture, "tokenizer.chat_template.default": basic]
            if supportsTools { metadata["tokenizer.chat_template.tool_use"] = withTools }
            try modelFixture(strings: metadata, integers: [architecture + ".context_length": 8192]).write(to: url)
            try await data.models.importModel(url)
            try await data.wait { !data.models.checkingModel }
            let model = try XCTUnwrap(data.models.current)
            XCTAssertEqual(model.family, .template)
            XCTAssertEqual(chat.modelSupportsTools, supportsTools)
            let configuredLimit = supportsTools ? 16384 : 4096
            XCTAssertEqual(data.models.capabilities.maxContext, 8192)
            let bridge = InferenceBridge(engine: engine, model: model, capabilities: data.models.capabilities,
                                         options: LocalOptions(contextLimit: configuredLimit))
            let list = try JSONSerialization.jsonObject(with: bridge.listModels()) as? [String: Any]
            let info = try XCTUnwrap((list?["data"] as? [[String: Any]])?.first)
            XCTAssertEqual(info["supports_tools"] as? Bool, supportsTools)
            XCTAssertEqual(info["context_length"] as? Int, min(configuredLimit, 8192))
            XCTAssertEqual(info["supports_vision"] as? Bool, false)
            var body: [String: Any] = ["model": bridge.modelID, "messages": [["role": "user", "content": "Привет"]]]
            XCTAssertNoThrow(try bridge.prepareChat(JSONSerialization.data(withJSONObject: body)))
            body["tools"] = [["type": "function", "function": ["name": tool.name, "parameters": tool.schema]]]
            let request = try JSONSerialization.data(withJSONObject: body)
            if supportsTools { XCTAssertNoThrow(try bridge.prepareChat(request)) }
            else {
                XCTAssertThrowsError(try bridge.prepareChat(request)) {
                    XCTAssertEqual(($0 as? InferenceBridge.Failure)?.status, 400)
                }
            }
        }
    }
}
