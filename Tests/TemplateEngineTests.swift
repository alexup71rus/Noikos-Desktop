import Foundation
import XCTest
import os
@testable import SuperGemDesktop

final class TemplateEngineTests: XCTestCase {
    func testOutputLimitReleasesOnlyCompleteNonToolJSON() throws {
        let tool = ToolSpec(name: "lookup", summary: "Find a place", schema: [
            "properties": ["city": ["type": "string"]], "required": ["city"]
        ])
        for family: ModelFamily in [.gigachat, .lfm3] {
            let prompt = LocalPrompt(family: family, thinking: false, lfmThinking: false)
            let tools = family == .lfm3 ? [tool] : []
            let example = "```json\n{\"title\":\"Тула\"}\n```\nДальше поясню"
            let list = #"[{"title":"Тула"}]"#
            let call = #"{"name":"lookup","arguments":{"city":"Тула"}}"#
            for (raw, expected) in [(example, example), (list, list), (call, ""), (String(call.dropLast()), ""),
                                    ("```json\n\(call)\n```", ""), ("```json\n{\"city\":\"", "")] {
                var output = LocalOutput(prompt: prompt, tools: tools, latestUserText: "Покажи пример")
                var visible = ""
                for byte in raw.utf8 { try output.append([byte]) { visible += $0 } }
                XCTAssertThrowsError(try output.finish(reachedOutputLimit: true) { visible += $0 }) {
                    guard case LocalEngineError.outputLimitReached = $0 else { return XCTFail("Expected output limit") }
                }
                XCTAssertEqual(visible, expected, "\(family) \(raw)")
            }
        }
    }

    func testEmbeddedTemplateDrivesCPUGenerationAndHistoryPrefill() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).gguf")
        defer { try? FileManager.default.removeItem(at: file) }
        try syntheticTemplateGGUF().write(to: file)

        let metadata = try ModelMetadata.inspect(weight: file, projector: nil)
        XCTAssertEqual(metadata.family, .template)
        XCTAssertEqual(metadata.capabilities.maxContext, 512)
        XCTAssertEqual(metadata.capabilities.thinking, .none)
        XCTAssertFalse(metadata.capabilities.vision)
        XCTAssertFalse(metadata.family.supportsTools)

        let engine = LocalEngine()
        let options = LocalOptions(chatMode: .text, temperature: 0, maxOutputTokens: 3,
                                   compute: .init(mode: .cpu, threads: 1))
        let history: [Turn] = [
            .init(role: "system", text: "a"), .init(role: "user", text: "b"), .init(role: "assistant", text: "c")
        ]
        let request = history + [.init(role: "user", text: "ab")]

        let first = try await engine.generate(file: file, family: .auto, messages: request, tools: [], thinking: false,
                                              options: options, onText: { _ in })
        XCTAssertEqual(first.text, "!")
        #if DEBUG
        let inputTokens = await engine.lastInputTokens
        XCTAssertEqual(inputTokens, 15)
        #endif
        await engine.resetConversation()

        for prefill in [false, true] {
            let usage = try await engine.prepareHistory(file: file, family: .auto, messages: history, tools: [],
                                                        thinking: false, options: options, prefill: prefill)
            XCTAssertEqual(usage.limit, 512)
            // BOS + three complete turns + the next [USER] header. Never include <go> here.
            XCTAssertEqual(usage.tokens, 11)
        }

        let second = try await engine.generate(file: file, family: .auto, messages: request, tools: [], thinking: false,
                                               options: options, onText: { _ in })
        XCTAssertEqual(second.text, first.text)
        let reused = await engine.reusedTokenCount
        let loads = await engine.weightLoadCount
        // Prefill keeps the final token for the next decode.
        XCTAssertEqual(reused, 10)
        XCTAssertEqual(loads, 1)
        await engine.unload()
    }

    func testIncompleteByteFallbackIsReportedWithoutCrashing() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).gguf")
        defer { try? FileManager.default.removeItem(at: file) }
        try syntheticTemplateGGUF(byteFallback: false).write(to: file)
        let engine = LocalEngine()
        let options = LocalOptions(temperature: 0, maxOutputTokens: 2, compute: .init(mode: .cpu, threads: 1))
        do {
            _ = try await engine.generate(file: file, family: .template, messages: [.init(role: "user", text: "Ж")],
                                          tools: [], thinking: false, options: options, onText: { _ in })
            XCTFail("An incomplete vocabulary should fail")
        } catch LocalEngineError.tokenizer {}
        await engine.unload()
    }

    func testOutputLimitKeepsPartialTextAndAcceptsEOSOnFinalToken() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).gguf")
        defer { try? FileManager.default.removeItem(at: file) }
        try syntheticTemplateGGUF().write(to: file)
        let engine = LocalEngine()
        let messages = [Turn(role: "user", text: "a")]
        let streamed = OSAllocatedUnfairLock(initialState: "")
        let usage = OSAllocatedUnfairLock(initialState: [Int]())
        var options = LocalOptions(temperature: 0, onUsage: { count in usage.withLock { $0.append(count) } },
                                   maxOutputTokens: 1, compute: .init(mode: .cpu, threads: 1))
        do {
            _ = try await engine.generate(file: file, family: .template, messages: messages, tools: [],
                                          thinking: false, options: options,
                                          onText: { part in streamed.withLock { $0 += part } })
            XCTFail("Expected the budget to run out before EOS")
        } catch LocalEngineError.outputLimitReached {}
        XCTAssertEqual(streamed.withLock { $0 }, "!")
        let counts = usage.withLock { $0 }
        XCTAssertEqual(counts.last, try XCTUnwrap(counts.first) + 1)

        options.maxOutputTokens = 2
        let reply = try await engine.generate(file: file, family: .template, messages: messages, tools: [],
                                              thinking: false, options: options, onText: { _ in })
        XCTAssertEqual(reply.text, "!")
        await engine.unload()
    }

    func testNamedTemplatesGenerateCallAndReadToolResponseOnCPU() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).gguf")
        defer { try? FileManager.default.removeItem(at: file) }
        try syntheticTemplateGGUF(named: true).write(to: file)
        let metadata = try ModelMetadata.inspect(weight: file, projector: nil)
        XCTAssertEqual(metadata.capabilities.templateTools, true)
        let engine = LocalEngine()
        let options = LocalOptions(temperature: 0, maxOutputTokens: 6, compute: .init(mode: .cpu, threads: 1))
        let tools = [ToolSpec(name: "lookup", summary: "Find", schema: [
            "type": "object", "properties": ["city": ["type": "string"]], "required": ["city"]
        ])]
        var turns = [Turn(role: "user", text: "a")]
        let chat = try await engine.generate(file: file, family: metadata.family, messages: turns, tools: [], thinking: false,
                                             options: options, onText: { _ in })
        XCTAssertEqual(chat.text, "!")
        var cutOff = options
        cutOff.maxOutputTokens = 2
        do {
            _ = try await engine.generate(file: file, family: metadata.family, messages: turns, tools: tools,
                                          thinking: false, options: cutOff, onText: { _ in XCTFail("Protocol leaked into text") })
            XCTFail("Expected the budget to run out before the call's closing token")
        } catch LocalEngineError.outputLimitReached {}
        let reply = try await engine.generate(file: file, family: metadata.family, messages: turns, tools: tools, thinking: false,
                                              options: options, onText: { _ in XCTFail("Protocol leaked into text") })
        let call = try XCTUnwrap(reply.calls.first)
        XCTAssertEqual(call.name, "lookup")
        XCTAssertEqual(call.arguments["city"] as? String, "Тула")
        turns += [Turn(role: "assistant", text: "", calls: [call]), Turn(role: "tool", text: "b", callID: call.id)]
        let result = try await engine.generate(file: file, family: metadata.family, messages: turns, tools: tools, thinking: false,
                                               options: options, onText: { _ in })
        XCTAssertEqual(result.text, "!")
        let loads = await engine.weightLoadCount
        XCTAssertEqual(loads, 1)
        await engine.unload()
    }
}

// One zero-weight attention/FFN layer and a deterministic head: <go> produces !, which produces EOS.
private func syntheticTemplateGGUF(named: Bool = false, byteFallback: Bool = true) -> Data {
    var data = Data("GGUF".utf8)
    func integer<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
    func string(_ value: String) {
        integer(UInt64(value.utf8.count))
        data.append(contentsOf: value.utf8)
    }
    func key(_ name: String, _ type: UInt32) {
        string(name)
        integer(type)
    }

    var strings = [
        ("general.architecture", "llama"),
        ("tokenizer.ggml.model", "llama"),
        (named ? "tokenizer.chat_template.default" : "tokenizer.chat_template", """
        {{- bos_token -}}
        {%- for message in messages -%}
        {{- '[' ~ (message.role | upper) ~ ']' ~ message.content ~ eos_token -}}
        {%- endfor -%}
        {%- if add_generation_prompt -%}{{ '<go>' }}{%- endif -%}
        """)
    ]
    if named {
        strings.append(("tokenizer.chat_template.tool_use", """
        {{ tools | tojson }}
        {% for m in messages %}
            {{ m.role }}{{ m.content }}
            {% for call in m.tool_calls %}<tool_call>{{ call.function | tojson }}</tool_call>{% endfor %}
        {% endfor %}
        {%- if messages[-1].role == 'tool' and messages[-1].content == 'b' -%}<go>{%- else -%}<invoke>{%- endif -%}
        """))
    }
    let unsigned: [(String, UInt32)] = [
        ("llama.context_length", 512), ("llama.embedding_length", 8), ("llama.block_count", 1),
        ("llama.feed_forward_length", 8), ("llama.attention.head_count", 1), ("llama.rope.dimension_count", 8),
        ("tokenizer.ggml.unknown_token_id", 0), ("tokenizer.ggml.bos_token_id", 1), ("tokenizer.ggml.eos_token_id", 2)
    ]
    let flags = [("add_bos_token", true), ("add_eos_token", true), ("add_space_prefix", false)]
    let bytes = 0..<(byteFallback ? 256 : 0)
    let vocabulary = ["<unk>", "<begin>", "<end>", "[SYSTEM]", "[USER]", "[ASSISTANT]", "<go>", "a", "b", "c", "!",
                      "<invoke>", "<tool_call>", #"{"name":"lookup","arguments":{"city":"Тула"}}"#, "</tool_call>"]
        + bytes.map { String(format: "<0x%02X>", $0) }
    let vocabCount = UInt64(vocabulary.count)
    let tensors: [(String, [UInt64])] = [
        ("token_embd.weight", [8, vocabCount]), ("output_norm.weight", [8]), ("output.weight", [8, vocabCount]),
        ("blk.0.attn_norm.weight", [8]), ("blk.0.attn_q.weight", [8, 8]), ("blk.0.attn_k.weight", [8, 8]),
        ("blk.0.attn_v.weight", [8, 8]), ("blk.0.attn_output.weight", [8, 8]), ("blk.0.ffn_norm.weight", [8]),
        ("blk.0.ffn_gate.weight", [8, 8]), ("blk.0.ffn_down.weight", [8, 8]), ("blk.0.ffn_up.weight", [8, 8])
    ]
    integer(UInt32(3))
    integer(UInt64(tensors.count))
    integer(UInt64(strings.count + unsigned.count + flags.count + 4))
    for (name, value) in strings {
        key(name, 8)
        string(value)
    }
    for (name, value) in unsigned {
        key(name, 4)
        integer(value)
    }
    for (name, value) in flags {
        key("tokenizer.ggml." + name, 7)
        integer(UInt8(value ? 1 : 0))
    }
    key("llama.attention.layer_norm_rms_epsilon", 6)
    integer(Float(0.00001).bitPattern)
    key("tokenizer.ggml.tokens", 9)
    integer(UInt32(8))
    integer(vocabCount)
    for token in vocabulary { string(token) }
    key("tokenizer.ggml.scores", 9)
    integer(UInt32(6))
    integer(vocabCount)
    for _ in vocabulary { integer(Float(0).bitPattern) }
    key("tokenizer.ggml.token_type", 9)
    integer(UInt32(5))
    integer(vocabCount)
    for type in [2, 3, 3, 3, 3, 3, 3, 1, 1, 1, 1, 3, 3, 1, 3] { integer(Int32(type)) }

    for _ in bytes { integer(Int32(6)) } // SentencePiece byte fallback for tool descriptions and arguments.

    var offset: UInt64 = 0
    for (name, shape) in tensors {
        string(name)
        integer(UInt32(shape.count))
        for dimension in shape { integer(dimension) }
        integer(UInt32(0)) // F32
        integer(offset)
        offset += shape.reduce(1, *) * 4
    }
    data.append(Data(repeating: 0, count: (32 - data.count % 32) % 32))
    for (name, shape) in tensors {
        var weights = [Float](repeating: name == "output_norm.weight" ? 1 : 0, count: Int(shape.reduce(1, *)))
        if name == "token_embd.weight" {
            weights[6 * 8] = 1 // <go> embedding
            weights[10 * 8 + 1] = 1 // ! embedding
            for index in 0..<4 { weights[(11 + index) * 8 + 2 + index] = 1 }
        }
        if name == "output.weight" {
            weights[10 * 8] = 1 // Choose ! after <go>.
            weights[2 * 8 + 1] = 1 // Choose EOS after !.
            // <invoke> → <tool_call> → JSON → </tool_call> → EOS.
            for (index, token) in [12, 13, 14, 2].enumerated() { weights[token * 8 + 2 + index] = 1 }
        }
        for weight in weights { integer(weight.bitPattern) }
    }
    return data
}
