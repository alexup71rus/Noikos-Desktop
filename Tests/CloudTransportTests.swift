import Foundation
import XCTest
@testable import SuperGemDesktop

final class CloudTransportTests: XCTestCase {
    private let endpoints = [OpenAIResponses.endpoint, URL(string: "https://supergem.invalid/v1/chat/completions")!]

    func testReaderRejectsOversizedLineAndMultilineDataBeforeReadingMore() async throws {
        let limit = 32
        let unterminatedLine = "data: " + String(repeating: " ", count: limit - 5)
        let multiline = "data: " + String(repeating: "a", count: limit - 6) + "\ndata: bbbbbb\n"
        for input in [unterminatedLine, multiline] {
            var reader = RemoteEventReader(limit: limit)
            var source = CloudByteLimitFixture(bytes: Array(input.utf8))
            do {
                _ = try await reader.next(&source)
                XCTFail("Expected rejection before reading past the size limit")
            } catch let error as SuperGemError {
                XCTAssertEqual(error.message, "Слишком большой ответ.")
                XCTAssertEqual(source.offset, input.utf8.count)
            }
        }
    }

    func testBothTransportsPreserveMultilineUTF8AndCancelBeforeReply() async throws {
        for endpoint in endpoints {
            let request = fixtureRequest(endpoint, scenario: "utf8")
            let configuration = fixtureConfiguration()
            let (updates, receiver) = AsyncStream<String>.makeStream()
            let reply = try await RemoteEngine.send(request, configuration: configuration) { receiver.yield($0) }
            receiver.finish()
            var streamed = ""
            for await text in updates { streamed += text }
            XCTAssertEqual(streamed, "Ответ 🐿️")
            XCTAssertEqual(reply.text, streamed)

            let adjacent = try await RemoteEngine.send(fixtureRequest(endpoint, scenario: "adjacent"),
                                                        configuration: configuration) { _ in }
            XCTAssertEqual(adjacent.text, streamed)

            let task = Task {
                try await RemoteEngine.send(request, configuration: configuration) { _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
            do {
                _ = try await task.value
                XCTFail("Expected cancellation before the terminal reply")
            } catch is CancellationError {
                // Cancellation raised by the bounded event reader.
            } catch let error as URLError where error.code == .cancelled {
                // URLSession can observe cancellation first.
            }
        }
    }

    func testBothTransportsDistinguishProviderErrorsWithoutEchoingTheBody() async throws {
        let scenarios = [
            ("quota", "баланс"), ("rate", "частоту"), ("plain429", "частоту"),
            ("unavailable", "Повторите запрос позже"), ("auth", "ключ API"),
            ("streamRate", "частоту"), ("context", nil)
        ]
        let configuration = fixtureConfiguration()
        for endpoint in endpoints {
            for (scenario, expected) in scenarios {
                do {
                    _ = try await RemoteEngine.send(fixtureRequest(endpoint, scenario: scenario),
                                                    configuration: configuration) { _ in
                        XCTFail("An error response must not publish text")
                    }
                    XCTFail("Expected failure for \(scenario)")
                } catch {
                    if let expected {
                        XCTAssertTrue(error.localizedDescription.contains(expected), error.localizedDescription)
                        XCTAssertFalse(error.localizedDescription.contains("private-fixture-detail"))
                    } else if case LocalEngineError.promptTooLong = error {
                        continue
                    } else {
                        XCTFail("Expected the typed context overflow error")
                    }
                }
            }
        }
    }

    private func fixtureRequest(_ endpoint: URL, scenario: String) -> URLRequest {
        var request = URLRequest(url: endpoint)
        request.setValue(scenario, forHTTPHeaderField: "X-Cloud-Fixture")
        return request
    }

    private func fixtureConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CloudTransportProtocol.self]
        return configuration
    }
}

private struct CloudByteLimitFixture: AsyncIteratorProtocol {
    struct ReadPastLimit: Error {}

    let bytes: [UInt8]
    private(set) var offset = 0

    mutating func next() async throws -> UInt8? {
        guard offset < bytes.count else { throw ReadPastLimit() }
        defer { offset += 1 }
        return bytes[offset]
    }
}

private final class CloudTransportProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool {
        request.value(forHTTPHeaderField: "X-Cloud-Fixture") != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let responses = request.url == OpenAIResponses.endpoint
        let scenario = request.value(forHTTPHeaderField: "X-Cloud-Fixture")
        let status: Int
        let body: String
        switch scenario {
        case "utf8", "adjacent":
            status = 200
            let delta = responses ? #"{"type":"response.output_text.delta","# : #"{"choices":[{"delta":{"#
            let text = responses ? #""delta":"Ответ 🐿️"}"# : #""content":"Ответ 🐿️"},"finish_reason":"stop"}]}"#
            let terminal = responses
                ? #"{"type":"response.completed","response":{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"Ответ 🐿️"}]}]}}"#
                : "[DONE]"
            body = scenario == "adjacent"
                ? "data: \(delta)\(text)\ndata: \(terminal)"
                : "\u{FEFF}: ping\r\n\r\ndata: \(delta)\r\ndata: \(text)\r\n\r\ndata: \(terminal)"
        case "streamRate":
            status = 200
            body = "data: " + (responses ? #"{"type":"error","code":"rate_limit_exceeded"}"#
                                          : #"{"error":{"code":"rate_limit_exceeded"}}"#) + "\n\n"
        case "quota":
            status = 429
            body = #"{"error":{"type":"insufficient_quota","message":"private-fixture-detail"}}"#
        case "rate":
            status = 429
            body = #"{"error":{"code":"rate_limit_exceeded","message":"private-fixture-detail"}}"#
        case "plain429":
            status = 429
            body = "<html>private-fixture-detail</html>"
        case "unavailable":
            status = 503
            body = #"{"error":{"code":"invalid_api_key","message":"private-fixture-detail"}}"#
        case "auth":
            status = 401
            body = #"{"error":{"message":"private-fixture-detail"}}"#
        default:
            status = 400
            body = #"{"error":{"code":"context_length_exceeded","message":"private-fixture-detail"}}"#
        }
        let type = status == 200 ? "text/event-stream; charset=utf-8" : "application/json"
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": type])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let bytes = Data(body.utf8)
        if scenario == "utf8", let firstCyrillic = bytes.firstIndex(of: 0xD0) {
            let split = bytes.index(after: firstCyrillic)
            client?.urlProtocol(self, didLoad: Data(bytes[..<split]))
            client?.urlProtocol(self, didLoad: Data(bytes[split...]))
        } else {
            client?.urlProtocol(self, didLoad: bytes)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
