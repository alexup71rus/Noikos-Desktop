import Foundation

/// A format is accepted by exercising it, without loading weights or generating a reply.
struct GGUFChatTemplate {
    private typealias Object = [String: Any]
    enum ToolFormat { case json, xml }
    private struct Layout {
        let foldSystem: Bool
        let textParts: Bool

        func content(_ text: String) -> Any {
            if textParts { return [["type": "text", "text": text]] }
            return text
        }
    }

    private let source: String
    private let layout: Layout
    let thinking: ThinkingSupport
    private var toolSource: String?
    private var preservesClosedToolHistory = false
    private(set) var toolFormat: ToolFormat?
    private let tokens: [String: String]
    private let controls: NSRegularExpression?
    private let addBOS: Bool
    var supportsTools: Bool { toolFormat != nil }

    init(_ source: String, toolTemplate: String? = nil,
         tokens: [String: String] = ["bos_token": "<s>", "eos_token": "</s>"],
         addBOS: Bool = false, controls: Set<String> = []) throws {
        self.source = source
        self.tokens = tokens
        self.addBOS = addBOS
        let reserved = controls.union(tokens.values).filter { !$0.isEmpty }
        guard reserved.count <= 4096, reserved.reduce(0, { $0 + $1.utf8.count }) <= 256_000 else { throw LocalEngineError.chatTemplate }
        let pattern = reserved.sorted { $0.count > $1.count }.map(NSRegularExpression.escapedPattern).joined(separator: "|")
        self.controls = pattern.isEmpty ? nil : try NSRegularExpression(pattern: pattern)

        // Some templates throw on system, others silently omit it. In either
        // case preserve the instructions at the start of the first user turn.
        let system = "context48291", first = "question48291", answer = "answer48291", last = "followup48291"
        let chat = [Turn(role: "user", text: first), Turn(role: "assistant", text: answer), Turn(role: "user", text: last)]
        let layouts = [false, true].flatMap { parts in
            [false, true].map { Layout(foldSystem: $0, textParts: parts) }
        }
        let probeThinking = source.contains("enable_thinking") && source.contains("<think>")
        let probes = (probeThinking ? [false, true] : [false]).flatMap { enabled in
            layouts.map {
                Self.context(system: system, conversation: chat, tools: [], tokens: tokens, layout: $0, thinking: enabled)
            }
        }
        let outputs = try TemplateRenderer.run(source: source, contexts: probes)
        guard let index = outputs.prefix(layouts.count).firstIndex(where: { value in
            guard var suffix = value?[...] else { return false }
            for word in [system, first, answer, last] {
                guard let range = suffix.range(of: word) else { return false }
                suffix = suffix[range.upperBound...]
            }
            return true
        }) else { throw LocalEngineError.chatTemplate }
        layout = layouts[index]
        if probeThinking, let enabled = outputs[index + layouts.count], enabled != outputs[index],
           enabled.contains("<think>") || outputs[index]?.contains("<think>") == true {
            thinking = .toggle
        } else {
            thinking = .none
        }
        if let toolTemplate, toolTemplate != source { try probeTools(toolTemplate) }
        if !supportsTools { try probeTools(source) }
    }

    private mutating func probeTools(_ candidate: String) throws {
        guard candidate.contains("tools") else { return }
        let tool = ToolSpec(name: "check_48291", summary: "describe48291", schema: [
            "type": "object", "properties": ["field48291": ["type": "string"]], "required": ["field48291"]
        ])
        let call = ToolCall(id: "call48291", name: tool.name, arguments: ["field48291": "value48291"])
        let query = [Turn(role: "user", text: "question48291")]
        let followUp = query + [Turn(role: "assistant", text: "", calls: [call]),
                                Turn(role: "tool", text: "result48291", callID: call.id)]
        let probes = [(query, [tool]), (followUp, [tool]), (followUp, [])].map { turns, menu in
            Self.context(system: "context48291", conversation: turns, tools: menu, tokens: tokens, layout: layout, thinking: false)
        }
        // Run the template's historical call through the same parser as a live answer.
        let outputs: [String?]
        do { outputs = try TemplateRenderer.run(source: candidate, contexts: probes) }
        catch is CancellationError { throw CancellationError() }
        catch { return }
        guard let menu = outputs[0], let result = outputs[1],
              [tool.name, tool.summary, "field48291", "context48291", "question48291"].allSatisfy(menu.contains),
              let start = result.range(of: "<tool_call>", options: .backwards),
              let end = result[start.upperBound...].range(of: "</tool_call>"),
              result[..<start.lowerBound].contains("context48291"), result[..<start.lowerBound].contains("question48291"),
              result[end.upperBound...].contains("result48291") else { return }
        let body = result[start.upperBound..<end.lowerBound].drop(while: \.isWhitespace)
        toolFormat = body.hasPrefix("<function=") ? .xml : .json
        let prompt = LocalPrompt(family: .template, thinking: false, lfmThinking: false, embedded: self)
        var parser = LocalOutput(prompt: prompt, tools: [tool])
        do {
            try parser.append(Array(result[start.lowerBound..<end.upperBound].utf8)) { _ in }
            let reply = try parser.finish { _ in }
            if reply.calls.count == 1, reply.calls.first?.arguments["field48291"] as? String == "value48291" {
                toolSource = candidate
                if let closed = outputs[2], let call = closed.range(of: "<tool_call>", options: .backwards),
                   let end = closed[call.upperBound...].range(of: "</tool_call>") {
                    preservesClosedToolHistory = closed[..<call.lowerBound].contains("context48291") &&
                        closed[..<call.lowerBound].contains("question48291") &&
                        closed[call.upperBound..<end.lowerBound].contains("value48291") &&
                        closed[end.upperBound...].contains("result48291")
                }
                return
            }
        } catch { /* An unsupported call syntax still permits ordinary chat. */ }
        toolFormat = nil
    }

    func render(system: [Turn], conversation: [Turn], tools: [ToolSpec], thinking: Bool) throws -> String {
        guard !conversation.contains(where: { !$0.images.isEmpty }) else { throw LocalEngineError.invalidImage }
        let hasToolHistory = conversation.contains { !$0.calls.isEmpty || $0.role == "tool" }
        guard supportsTools || (tools.isEmpty && !hasToolHistory) else { throw LocalEngineError.invalidToolCall }
        let instruction = system.map(\.text).joined(separator: "\n\n")
        func render(_ template: String, _ turns: [Turn]) throws -> String? {
            var context = Self.context(system: instruction, conversation: turns, tools: tools, tokens: tokens,
                                       layout: layout, thinking: thinking)
            // Escape payloads (including nested tool arguments), never the template's own tokens.
            context["messages"] = context["messages"].map(escapedPayload)
            context["tools"] = context["tools"].map(escapedPayload)
            return try TemplateRenderer.run(source: template, contexts: [context])[0]
        }
        let rendered: String?
        if tools.isEmpty && hasToolHistory {
            // A closed menu must stay closed even for templates that need a live
            // menu to render tool roles. Feed those templates the evidence as text.
            let native = preservesClosedToolHistory ? try render(toolSource ?? source, conversation) : nil
            if let native, !native.isEmpty {
                rendered = native
            } else {
                rendered = try render(source, Self.textToolHistory(conversation))
            }
        } else {
            rendered = try render(tools.isEmpty ? source : toolSource ?? source, conversation)
        }
        guard var result = rendered, !result.isEmpty else { throw LocalEngineError.chatTemplate }
        if addBOS, let bos = tokens["bos_token"], !bos.isEmpty, !result.hasPrefix(bos) { result = bos + result }
        return result
    }

    private static func textToolHistory(_ conversation: [Turn]) throws -> [Turn] {
        var turns = [Turn]()
        var entries = [Object]()
        func appendHistory() throws {
            guard !entries.isEmpty else { return }
            let data = try JSONSerialization.data(withJSONObject: entries, options: [.sortedKeys, .withoutEscapingSlashes])
            let evidence = ChatDefaults.current.guidance.closedHistory + "\n" + String(decoding: data, as: UTF8.self)
            if let index = turns.indices.last, turns[index].role == "user" {
                turns[index].text += "\n\n" + evidence
            } else {
                turns.append(Turn(role: "user", text: evidence))
            }
            entries.removeAll()
        }
        for turn in conversation {
            if !turn.calls.isEmpty {
                let calls = turn.calls.map { call -> Object in
                    ["id": call.id, "name": call.name, "arguments": call.arguments]
                }
                entries.append(["assistant": turn.text, "calls": calls])
            } else if turn.role == "tool" {
                var entry: Object = ["result": turn.text]
                entry["call_id"] = turn.callID
                entries.append(entry)
            } else {
                try appendHistory()
                turns.append(turn)
            }
        }
        try appendHistory()
        return turns
    }

    private func escapedPayload(_ value: Any) -> Any {
        if let list = value as? [Any] { return list.map(escapedPayload) }
        if let object = value as? Object { return object.mapValues(escapedPayload) }
        guard let text = value as? String else { return value }
        var result = text.contains("<") ? LocalPrompt.escape(text) : text
        guard let controls else { return result }
        let matches = controls.matches(in: result, range: NSRange(result.startIndex..., in: result))
        for match in matches.reversed() {
            if let range = Range(match.range, in: result) {
                if result[range].count == 1 {
                    result.replaceSubrange(range, with: "\u{FFFD}")
                } else {
                    result.insert("\u{200B}", at: result.index(after: range.lowerBound))
                }
            }
        }
        return result
    }

    private static func context(system: String, conversation: [Turn], tools: [ToolSpec],
                                tokens: [String: String], layout: Layout, thinking: Bool) -> Object {
        var messages = [Object]()
        var names = [String: String]()
        var pending = layout.foldSystem ? system : ""
        if !layout.foldSystem && !system.isEmpty { messages.append(["role": "system", "content": layout.content(system)]) }
        for turn in conversation {
            var content = turn.text
            if !pending.isEmpty && turn.role == "user" {
                content = pending + "\n\n" + content
                pending = ""
            }
            var message: Object = ["role": turn.role, "content": layout.content(content)]
            if !turn.calls.isEmpty {
                message["tool_calls"] = turn.calls.map { call -> Object in
                    names[call.id] = call.name
                    return ["id": call.id, "type": "function", "function": ["name": call.name, "arguments": call.arguments]]
                }
            }
            if let id = turn.callID {
                message["tool_call_id"] = id
                message["name"] = names[id]
            }
            messages.append(message)
        }
        var context: Object = tokens
        context["messages"] = messages
        context["add_generation_prompt"] = true
        context["enable_thinking"] = thinking
        if !tools.isEmpty {
            context["tools"] = tools.map { tool -> Object in
                ["type": "function", "function": ["name": tool.name, "description": tool.summary, "parameters": tool.schema]]
            }
        }
        return context
    }
}

private enum TemplateRenderer {
    private final class Anchor {}
    private struct ServeResponse: Decodable {
        let outputs: [String?]?
        let error: String?
    }

    private final class Worker {
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        private var buffer = Data()
        private var closed = false

        var isRunning: Bool { !closed && process.isRunning }

        init(executable: URL) throws {
            process.executableURL = executable
            process.arguments = ["--serve"]
            process.environment = ["SWIFT_BACKTRACE": "enable=no"]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        }

        func request(_ payload: Data) throws -> ServeResponse {
            let writerFD = input.fileHandleForWriting.fileDescriptor
            var line = payload
            line.append(0x0A)
            try line.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let n = write(writerFD, base.advanced(by: written), raw.count - written)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw POSIXError(.EPIPE)
                    }
                    written += n
                }
            }
            let responseLine = try readLine(timeoutMs: 4000, maxBytes: 8_388_608)
            return try JSONDecoder().decode(ServeResponse.self, from: responseLine)
        }

        private func readLine(timeoutMs: Int32, maxBytes: Int) throws -> Data {
            let fd = output.fileHandleForReading.fileDescriptor
            let deadline = ContinuousClock.now + .milliseconds(Int(timeoutMs))
            var chunk = [UInt8](repeating: 0, count: 16_384)
            while true {
                if let nl = buffer.firstIndex(of: 0x0A) {
                    let line = buffer.prefix(upTo: nl)
                    buffer.removeSubrange(buffer.startIndex...nl)
                    return Data(line)
                }
                if buffer.count > maxBytes { throw LocalEngineError.promptTooLong }
                let remaining = ContinuousClock.now.duration(to: deadline)
                let ms = Int32(max(0, remaining.components.seconds * 1000 + remaining.components.attoseconds / 1_000_000_000_000_000))
                if ms <= 0 { throw LocalEngineError.chatTemplate }
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = poll(&pfd, 1, ms)
                if ready < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(.EIO)
                }
                if ready == 0 { throw LocalEngineError.chatTemplate }
                let count = read(fd, &chunk, chunk.count)
                if count <= 0 {
                    if count < 0 && errno == EINTR { continue }
                    throw POSIXError(.EPIPE)
                }
                buffer.append(contentsOf: chunk[0..<count])
            }
        }

        func terminate() {
            guard !closed else { return }
            closed = true
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
        }

        deinit { terminate() }
    }

    private static let lock = NSLock()
    private static var worker: Worker?

    private static var executable: URL? {
        let bundle = Bundle(for: Anchor.self)
        let directory = bundle.bundleURL.pathExtension == "xctest"
            ? bundle.bundleURL.deletingLastPathComponent()
            : bundle.executableURL?.deletingLastPathComponent()
        return directory?.appending(path: "ChatTemplateRenderer")
    }

    static func run(source: String, contexts: [[String: Any]]) throws -> [String?] {
        try Task.checkCancellation()
        guard let executable, source.utf8.count <= 256_000, !source.utf8.contains(0),
              JSONSerialization.isValidJSONObject(contexts) else { throw LocalEngineError.chatTemplate }
        let request = try JSONSerialization.data(withJSONObject: ["source": source, "contexts": contexts])
        guard request.count <= 8_388_608 else { throw LocalEngineError.promptTooLong }
        // Keep prompts out of argv, logs and files, even when a template fails.
        lock.lock()
        defer { lock.unlock() }
        for attempt in 0..<2 {
            let active: Worker
            let reused = worker?.isRunning == true
            if reused, let existing = worker {
                active = existing
            } else {
                worker?.terminate()
                worker = nil
                do {
                    active = try Worker(executable: executable)
                    worker = active
                } catch {
                    throw LocalEngineError.chatTemplate
                }
            }
            do {
                let response = try active.request(request)
                try Task.checkCancellation()
                if let error = response.error {
                    if error == "too_long" { throw LocalEngineError.promptTooLong }
                    throw LocalEngineError.chatTemplate
                }
                guard let results = response.outputs, results.count == contexts.count else {
                    throw LocalEngineError.chatTemplate
                }
                return results
            } catch is CancellationError {
                active.terminate()
                worker = nil
                throw CancellationError()
            } catch let error as LocalEngineError {
                if case .chatTemplate = error {
                    active.terminate()
                    worker = nil
                }
                throw error
            } catch {
                let status = active.process.isRunning ? 0 : active.process.terminationStatus
                active.terminate()
                worker = nil
                if status == 2 { throw LocalEngineError.promptTooLong }
                if reused && attempt == 0 { continue }
                throw LocalEngineError.chatTemplate
            }
        }
        throw LocalEngineError.chatTemplate
    }
}
