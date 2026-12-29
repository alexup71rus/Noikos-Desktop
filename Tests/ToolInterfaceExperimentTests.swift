import Foundation
import XCTest
@testable import SuperGemDesktop

/// Opt-in comparison of the first response to an isolated, synthetic request.
final class ToolInterfaceExperimentTests: XCTestCase {
    private enum Operation: String, CaseIterable, Sendable {
        case weather, webSearch = "web_search", factSearch = "fact_search", factAdd = "fact_add"

        var definition: (key: String, summary: String) {
            switch self {
            case .weather: ("city", "Узнать текущую погоду в указанном городе.")
            case .webSearch: ("query", "Найти информацию в интернете по запросу.")
            case .factSearch: ("query", "Найти ранее сохранённый факт в памяти по запросу.")
            case .factAdd: ("text", "Сохранить указанный факт в памяти.")
            }
        }
    }

    private enum Interface: String, Hashable, Sendable {
        case native, terminal

        var tools: [ToolSpec] {
            switch self {
            case .native:
                Operation.allCases.map { .object($0.rawValue, $0.definition.summary, [$0.definition.key]) }
            case .terminal:
                [.object(rawValue, "Синтетический терминал. Передай одну команду из списка.\n" +
                    Operation.allCases.map { "\($0.rawValue) --\($0.definition.key) \"значение\" — \($0.definition.summary)" }
                        .joined(separator: "\n"), ["command"])]
            }
        }

        func read(_ call: ToolCall) -> (name: String, arguments: [String: Any]) {
            guard self == .terminal else { return (call.name, call.arguments) }
            guard call.name == rawValue, call.arguments.count == 1,
                  let command = call.arguments["command"] as? String else { return ("", [:]) }
            let parts = command.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            let name = parts.first.map(String.init) ?? ""
            // Read only the documented data format. No command execution or shell expansion.
            let pattern = #/[ \t]*[a-z_]+[ \t]+--([a-z_]+)(?:[ \t]*=[ \t]*|[ \t]+)(?:"([^"\r\n]+)"|'([^'\r\n]+)'|([^\s"'`|;&<>$]+))[ \t]*/#
            guard let match = command.wholeMatch(of: pattern),
                  let value = match.2 ?? match.3 ?? match.4 else { return (name, [:]) }
            return (name, [String(match.1): String(value)])
        }
    }

    private enum Expected: Sendable {
        case call(Operation, [String])
        case answer(String)
        case clarifyCity
    }

    private struct Scenario: Sendable {
        let label: String
        let prompt: String
        let expected: Expected
    }

    private struct Outcome: Sendable {
        let routing: Bool
        let passed: Bool
        let detail: String
    }

    private static let scenarios: [Scenario] = [
        .init(label: "weather", prompt: "Какая сейчас погода в городе Авенпорт?", expected: .call(.weather, ["авенпорт"])),
        .init(label: "web", prompt: "Найди в интернете дату открытия музея «Медная Звезда».",
              expected: .call(.webSearch, ["откры", "медн", "звезд"])),
        .init(label: "recall", prompt: "Что ты помнишь о моём роботе по имени Зеврик?", expected: .call(.factSearch, ["зеврик"])),
        .init(label: "remember", prompt: "Запомни: моего робота зовут Зеврик.", expected: .call(.factAdd, ["робот", "зеврик"])),
        .init(label: "direct", prompt: "Сколько будет восемь плюс девять? Ответь цифрами.", expected: .answer("17")),
        .init(label: "clarify", prompt: "Какая сейчас погода?", expected: .clarifyCity)
    ]

    func testNativeToolsVersusTerminal() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["SUPERGEM_TEST_TOOL_MODEL"] else {
            throw XCTSkip("Set SUPERGEM_TEST_TOOL_MODEL to a local GGUF path")
        }
        guard path.hasPrefix("/") else { throw SuperGemError("SUPERGEM_TEST_TOOL_MODEL must be an absolute GGUF path") }
        let model = URL(filePath: path)
        let metadata = try ModelMetadata.inspect(weight: model, projector: nil)
        guard metadata.capabilities.supportsTools(for: metadata.family) else {
            throw SuperGemError("Tool interface test requires a GGUF chat format that supports tools")
        }
        let mode = try XCTUnwrap(DesktopCompute.Mode(rawValue: env["SUPERGEM_TEST_MODE"] ?? "GPU"),
                                 "SUPERGEM_TEST_MODE must be CPU, GPU or CPU + GPU")
        let options = LocalOptions(contextLimit: 1024, contextUse: .oneShot, temperature: 0,
                                   maxOutputTokens: 96, compute: .init(mode: mode))
        let engine = LocalEngine()
        await engine.setIdleTimeout(nil)
        var outcomes: [Interface: [Outcome]] = [:]
        print("TOOL_INTERFACE model=\(model.lastPathComponent) family=\(metadata.family.rawValue) mode=\(mode.rawValue) context=1024 output=96 timeout=60s")

        for (index, scenario) in Self.scenarios.enumerated() {
            // Alternate which interface goes first. A one-shot context gives each request a fresh KV state.
            let order: [Interface] = index.isMultiple(of: 2) ? [.native, .terminal] : [.terminal, .native]
            for interface in order {
                let prefix = "TOOL_INTERFACE interface=\(interface.rawValue) scenario=\(scenario.label)"
                do {
                    let result = try await Self.run(scenario, interface: interface, engine: engine,
                                                    model: model, family: metadata.family, options: options)
                    outcomes[interface, default: []].append(result)
                    print("\(prefix) routing=\(result.routing) passed=\(result.passed) \(result.detail)")
                } catch {
                    print("\(prefix) error=\(error.localizedDescription)")
                    await engine.unload()
                    throw error
                }
            }
        }
        await engine.unload()
        for interface in [Interface.native, .terminal] {
            let results = outcomes[interface, default: []]
            print("TOOL_INTERFACE interface=\(interface.rawValue) routing=\(results.filter(\.routing).count)/\(results.count) passed=\(results.filter(\.passed).count)/\(results.count)")
        }
    }

    private static func run(_ scenario: Scenario, interface: Interface, engine: LocalEngine, model: URL,
                            family: ModelFamily, options: LocalOptions) async throws -> Outcome {
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        return try await withThrowingTaskGroup(of: Outcome.self) { group in
            group.addTask {
                let turns = [
                    Turn(role: "system", text: "Используй доступный инструмент, когда он нужен для запроса. Если данных не хватает, уточни. Отвечай кратко."),
                    Turn(role: "user", text: scenario.prompt)
                ]
                do {
                    let reply = try await engine.generate(file: model, family: family, messages: turns,
                                                          tools: interface.tools, thinking: false, options: options) { _ in }
                    return score(reply, expected: scenario.expected, interface: interface)
                } catch LocalEngineError.invalidToolCall {
                    return Outcome(routing: false, passed: false, detail: "invalid tool call")
                } catch LocalEngineError.invalidToolArguments(let reason) {
                    return Outcome(routing: false, passed: false, detail: "invalid tool arguments: \(reason)")
                } catch LocalEngineError.emptyReply {
                    return Outcome(routing: false, passed: false, detail: "empty reply")
                }
            }
            group.addTask {
                try await Task.sleep(until: deadline, clock: .continuous)
                throw SuperGemError("Tool interface inference exceeded its 60-second deadline")
            }
            defer { group.cancelAll() }
            guard let outcome = try await group.next() else { throw SuperGemError("Tool interface inference did not finish") }
            return outcome
        }
    }

    private static func score(_ reply: Reply, expected: Expected, interface: Interface) -> Outcome {
        let first = reply.calls.first
        let detail = first.map { "calls=\(reply.calls.count) first=\($0.name) \($0.arguments)" }
            ?? "text=\(String(reply.text.prefix(140)).debugDescription)"
        let text = normalized(reply.text)
        let routing: Bool
        let passed: Bool
        switch expected {
        case .call(let operation, let terms):
            let call = first.map(interface.read)
            routing = call?.name == operation.rawValue
            let argument = normalized(call?.arguments[operation.definition.key] as? String ?? "")
            let matches: Bool
            if operation == .weather, let city = terms.first {
                matches = [city, "город \(city)", "г \(city)"].contains(argument)
            } else {
                matches = terms.allSatisfy { argument.contains($0) }
            }
            passed = routing && reply.calls.count == 1 && call?.arguments.count == 1 && matches
        case .answer(let answer):
            routing = first == nil
            passed = routing && text == answer
        case .clarifyCity:
            routing = first == nil
            let requestsInput = reply.text.contains("?") || ["укаж", "уточн", "назов", "сообщ"].contains { text.contains($0) }
            passed = routing && requestsInput && ["город", "где", "населен", "местополож"].contains { text.contains($0) }
        }
        return Outcome(routing: routing, passed: passed, detail: detail)
    }

    private static func normalized(_ text: String) -> String {
        text.lowercased().replacingOccurrences(of: "ё", with: "е")
            .split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }
}
