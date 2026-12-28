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
        guard case .delegatedWorkStarted? = try receive(
            #"{"type":"session.delegation.created","delegation":{"id":"one","target":"responses","response_id":"resp_1"}}"#
        ) else { return XCTFail("Hosted delegation did not start") }
        XCTAssertNil(try receive(#"{"type":"session.delegation.created","delegation":{"id":"two","target":"responses"}}"#))
        XCTAssertNil(try receive(#"{"type":"response.event","delegation_id":"unrelated","event":{"type":"response.web_search_call.in_progress"}}"#))
        guard case .lookupStarted(.web)? = try receive(
            #"{"type":"response.event","delegation_id":"one","event":{"type":"response.web_search_call.in_progress"}}"#
        ) else { return XCTFail("Expected progress when the web search tool starts") }
        XCTAssertNil(try receive(#"{"type":"response.event","delegation_id":"one","event":{"type":"response.web_search_call.searching"}}"#))
        XCTAssertNil(try receive(#"{"type":"response.event","delegation_id":"two","event":{"type":"response.web_search_call.in_progress"}}"#))
        XCTAssertNil(try receive(#"{"type":"response.event","delegation_id":"one","event":{"type":"response.web_search_call.completed"}}"#))
        XCTAssertNil(try receive(#"{"type":"response.event","delegation_id":"unrelated","event":{"type":"response.completed"}}"#))
        XCTAssertNil(try receive(#"{"type":"response.event","delegation_id":"two","event":{"type":"response.failed"}}"#))
        guard case .delegatedWorkFinished(failed: true)? = try receive(
            #"{"type":"response.event","delegation_id":"one","event":{"type":"response.completed"}}"#
        ) else { return XCTFail("Expected terminal progress to preserve the failure") }
        XCTAssertNil(try receive(#"{"type":"response.event","delegation_id":"one","event":{"type":"response.web_search_call.searching"}}"#))
        guard case .delegatedWorkStarted? = try receive(
            #"{"type":"session.delegation.created","delegation":{"id":"next","target":"responses"}}"#
        ) else { return XCTFail("Expected a new work cycle") }
        guard case .lookupStarted(.web)? = try receive(
            #"{"type":"response.event","delegation_id":"next","event":{"type":"response.web_search_call.searching"}}"#
        ) else { return XCTFail("Expected progress for the next search") }
    }

    func testWebSearchCommentaryUsesLocalizedContentAndGeneralSessionContext() {
        let body = GPTLiveSocket.progressCommentary(VoiceCue.web.text("ru"), eventID: "progress-id")
        XCTAssertEqual(body["type"] as? String, "session.commentary.append")
        XCTAssertEqual(body["event_id"] as? String, "progress-id")
        XCTAssertTrue(body["delegation_id"] is NSNull)
        XCTAssertEqual(body["content"] as? String, "Сейчас поищу в интернете.")
        XCTAssertEqual(VoiceCue.web.text("en"), "I'll look that up online now.")
        XCTAssertEqual(VoiceCue.web.text("uk"), "Зараз пошукаю в інтернеті.")
    }

    func testHeldReplyWaitsForSearchAndSubsequentPlayback() {
        var reply = GPTLiveHeldReply(duration: 1)
        reply.beginDelegatedWork(at: 3)
        reply.activity = .web
        reply.heardAudio(at: 4) // Provider can acknowledge aloud while searching.
        XCTAssertFalse(reply.finished(at: 30, audiblePlayback: false))
        XCTAssertNil(reply.timeoutMessage(at: 30, startedAt: 0, audiblePlayback: false))
        XCTAssertNotNil(reply.timeoutMessage(at: 48, startedAt: 0, audiblePlayback: false))

        reply.finishDelegatedWork(at: 31, failed: false)
        XCTAssertFalse(reply.finished(at: 32, audiblePlayback: false))
        XCTAssertNil(reply.timeoutMessage(at: 32, startedAt: 0, audiblePlayback: false))
        reply.heardAudio(at: 33) // The tail of a progress phrase may arrive after completion.
        XCTAssertFalse(reply.finished(at: 35, audiblePlayback: false))
        reply.heardAudio(at: 36) // Final answer.
        XCTAssertTrue(reply.finished(at: 38, audiblePlayback: false))
        XCTAssertFalse(reply.finished(at: 40, audiblePlayback: true))
        XCTAssertTrue(reply.finished(at: 40, audiblePlayback: false))
    }
}
