import Foundation
import XCTest
@testable import SuperGemDesktop

final class CloudOutputLimitTests: XCTestCase {
    func testChatCompletionsOutputLimitPreservesStreamedTextAndRejectsPartialCall() throws {
        let text = #"{"choices":[{"delta":{"content":"Начало"}}]}"#
        let call = #"{"choices":[{"delta":{"tool_calls":[{"id":"call_1","function":{"name":"lookup","arguments":"{"}}]}}]}"#
        let length = #"{"choices":[{"delta":{"content":" ответа"},"finish_reason":"length"}]}"#
        var stream = RemoteStream()
        var partial = ""
        for event in [text, call, length] {
            try stream.accept(Data(event.utf8)) { partial += $0 }
        }
        stream.flush(options: .init()) { partial += $0 }
        XCTAssertTrue(stream.finished)
        XCTAssertThrowsError(try stream.reply()) { verifyOutputLimit($0) }
        XCTAssertEqual(partial, "Начало ответа")
    }

    func testChatCompletionsJSONPreservesTextAndDistinguishesOutputLimitFromContentFilter() throws {
        for reason in ["length", "content_filter"] {
            let frame = """
            {"choices":[{"message":{"content":"Начало ответа","tool_calls":[
            {"id":"call_1","function":{"name":"lookup","arguments":"{"}}]},"finish_reason":"\(reason)"}]}
            """
            var stream = RemoteStream()
            var partial = ""
            try stream.accept(Data(frame.utf8)) { partial += $0 }
            stream.flush(options: .init()) { partial += $0 }
            XCTAssertThrowsError(try stream.reply()) { error in
                if reason == "length" {
                    verifyOutputLimit(error)
                } else {
                    XCTAssertEqual((error as? SuperGemError)?.message, "Провайдер ограничил ответ.")
                }
            }
            XCTAssertEqual(partial, "Начало ответа")
        }
    }

    func testResponsesOutputLimitPreservesTerminalTextWithoutReturningCalls() throws {
        let response = """
        {"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[
        {"type":"message","content":[{"type":"output_text","text":"Начало ответа"}]},
        {"type":"function_call","call_id":"call_1","name":"lookup","arguments":"{"}]}
        """
        let delta = #"{"type":"response.output_text.delta","delta":"Начало"}"#
        let terminal = #"{"type":"response.incomplete","response":\#(response)}"#
        for prefix in [[], [delta]] {
            var stream = OpenAIResponses.Stream()
            var partial = ""
            for event in prefix {
                XCTAssertNil(try stream.accept(Data(event.utf8)) { partial += $0 })
            }
            XCTAssertThrowsError(try stream.accept(Data(terminal.utf8)) { partial += $0 }) { verifyOutputLimit($0) }
            XCTAssertEqual(partial, "Начало ответа")
        }
        var partial = ""
        XCTAssertThrowsError(try OpenAIResponses.complete(Data(response.utf8)) { partial += $0 }) { verifyOutputLimit($0) }
        XCTAssertEqual(partial, "Начало ответа")

        let filtered = response.replacingOccurrences(of: "max_output_tokens", with: "content_filter")
        XCTAssertThrowsError(try OpenAIResponses.complete(Data(filtered.utf8)) { _ in }) {
            XCTAssertEqual(($0 as? SuperGemError)?.message, "OpenAI вернул неполный ответ.")
        }
    }

    private func verifyOutputLimit(_ error: Error, file: StaticString = #filePath, line: UInt = #line) {
        guard case LocalEngineError.outputLimitReached = error else {
            return XCTFail("Expected the output limit error, got \(error)", file: file, line: line)
        }
    }
}
