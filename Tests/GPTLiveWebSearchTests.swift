import XCTest
@testable import SuperGemDesktop

@MainActor
final class GPTLiveWebSearchTests: XCTestCase {
    func testOnlyConversationAdvertisesOpenAIWebSearch() throws {
        let body = GPTLiveSocket.sessionStart(voice: "marin", instructions: "Search", purpose: .conversation)
        let session = try XCTUnwrap(body["session"] as? [String: Any])
        let delegation = try XCTUnwrap(session["delegation"] as? [String: Any])
        let responses = try XCTUnwrap(delegation["responses"] as? [String: Any])
        XCTAssertEqual(body["type"] as? String, "session.start")
        XCTAssertEqual(session["model"] as? String, "gpt-live-1.2")
        XCTAssertEqual(session["store"] as? Bool, false)
        XCTAssertEqual(delegation["type"] as? String, "responses")
        XCTAssertEqual(responses["model"] as? String, "gpt-6-luna")
        XCTAssertEqual(responses["tools"] as? [[String: String]], [["type": "web_search"]])
        XCTAssertEqual(responses["tool_choice"] as? String, "auto")

        let disabled = GPTLiveSocket.sessionStart(voice: "marin", instructions: "Preview", purpose: .voicePreview)
        let disabledSession = try XCTUnwrap(disabled["session"] as? [String: Any])
        XCTAssertEqual(disabledSession["delegation"] as? [String: String], ["type": "client"])
    }

    func testResponsesProgressWaitsForCorrelatedTerminalEvents() throws {
        var progress = GPTLiveResponsesProgress()
        func receive(_ json: String) throws -> GPTLiveEvent? {
            progress.receive(try JSONDecoder().decode(GPTLiveServerEvent.self, from: Data(json.utf8)))
        }

        XCTAssertNil(try receive(#"{"type":"session.delegation.created","delegation":{"id":"ignored","target":"client"}}"#))
        guard case .webSearchStarted? = try receive(
            #"{"type":"session.delegation.created","delegation":{"id":"one","target":"responses","response_id":"resp_1"}}"#
        ) else { return XCTFail("Hosted delegation did not start") }
        XCTAssertNil(try receive(#"{"type":"session.delegation.created","delegation":{"id":"two","target":"responses"}}"#))
        XCTAssertNil(try receive(#"{"type":"response.event","delegation_id":"one","event":{"type":"response.web_search_call.completed"}}"#))
        XCTAssertNil(try receive(#"{"type":"response.event","delegation_id":"unrelated","event":{"type":"response.completed"}}"#))
        XCTAssertNil(try receive(#"{"type":"response.event","delegation_id":"two","event":{"type":"response.failed"}}"#))
        guard case .webSearchFinished(failed: true)? = try receive(
            #"{"type":"response.event","delegation_id":"one","event":{"type":"response.completed"}}"#
        ) else { return XCTFail("Expected terminal progress to preserve the failure") }
    }

    func testHeldReplyWaitsForSearchAndSubsequentPlayback() {
        var reply = GPTLiveHeldReply(duration: 1)
        reply.beginWebSearch(at: 3)
        reply.heardAudio(at: 4) // Provider can acknowledge aloud while searching.
        XCTAssertFalse(reply.finished(at: 30, audiblePlayback: false))
        XCTAssertNil(reply.timeoutMessage(at: 30, startedAt: 0, audiblePlayback: false))
        XCTAssertNotNil(reply.timeoutMessage(at: 48, startedAt: 0, audiblePlayback: false))

        reply.finishWebSearch(at: 31, failed: false)
        XCTAssertFalse(reply.finished(at: 32, audiblePlayback: false))
        XCTAssertNil(reply.timeoutMessage(at: 32, startedAt: 0, audiblePlayback: false))
        reply.heardAudio(at: 33)
        XCTAssertFalse(reply.finished(at: 35, audiblePlayback: true))
        XCTAssertTrue(reply.finished(at: 35, audiblePlayback: false))
    }
}
