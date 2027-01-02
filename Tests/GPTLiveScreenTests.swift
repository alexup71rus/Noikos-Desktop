import XCTest
@testable import NoikosDesktop

@MainActor
final class GPTLiveScreenTests: XCTestCase {
    private static let screenCommand = "inspect_current_screen"

    func testVerificationUsesOnlyCurrentSpeechAndLiveAccount() throws {
        let request = try GPTLiveScreenAccess.verificationRequest("Посмотри опять", key: "fixture")
        XCTAssertEqual(request.url, OpenAIResponses.endpoint)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
        let data = try XCTUnwrap(request.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["model"] as? String, VoiceDefaults.shared.settings.live.backendModel)
        XCTAssertEqual(json["store"] as? Bool, false)
        XCTAssertNil(json["tools"])
        let messages = try XCTUnwrap(json["input"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages.first?["content"] as? String, GPTLiveScreenInstructions.shared.verification)
        XCTAssertEqual(messages.last?["role"] as? String, "user")
        XCTAssertEqual(messages.last?["content"] as? String, "Посмотри опять")
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("input_image"))
    }

    func testLiveScreenGrantIsSeparateAndRevocationInvalidatesOldSocket() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        var allowed = true, captures = 0, checks = 0
        let environment = ScreenViewing.Environment(authorized: { allowed }, prepare: { scope in
            XCTAssertEqual(scope, .display)
            return { purpose in
                XCTAssertEqual(purpose, .live)
                captures += 1
                return .init(jpeg: Data([1]), accessValid: { true })
            }
        })
        let chat = ScreenViewing(defaults: fixture.defaults, environment: environment)
        chat.enabled = true
        let settings = GPTLiveScreenSettings(defaults: fixture.defaults, environment: environment)
        XCTAssertFalse(settings.enabled)
        XCTAssertNil(settings.session(key: "fixture"))
        settings.enabled = true
        XCTAssertTrue(GPTLiveScreenSettings(defaults: fixture.defaults, environment: environment).enabled)
        chat.enabled = false
        let access = try XCTUnwrap(settings.session(key: "fixture") { text, key in
            XCTAssertEqual(key, "fixture")
            checks += 1
            return text == "Посмотри"
        })
        let take = try XCTUnwrap(access.pin())
        let denied = await access.capture("Ты умеешь видеть экран?", using: take)
        XCTAssertNil(denied)
        XCTAssertEqual(captures, 0)
        let accepted = await access.capture("Посмотри", using: take)
        XCTAssertEqual(accepted?.jpeg, Data([1]))
        XCTAssertEqual(captures, 1)
        allowed = false
        XCTAssertNil(access.pin())
        XCTAssertNil(settings.session(key: "fixture"))
        allowed = true
        let revoked = try XCTUnwrap(settings.session(key: "fixture") { _, _ in
            settings.enabled = false
            settings.enabled = true
            return true
        })
        let late = await revoked.capture("Посмотри", using: take)
        XCTAssertNil(late)
        XCTAssertFalse(access.isEnabled())
        XCTAssertNil(access.pin())
        XCTAssertEqual(checks, 2)
        XCTAssertEqual(captures, 1)
    }

    func testHeldDisplayIsPinnedBeforeServerReceivesAudio() async throws {
        var stream = Stream()
        stream.progress.pinHeldTarget({ _ in .init(jpeg: Data([1]), accessValid: { true }) })
        try stream.input("Посмотри на экран", start: 5, end: 810)
        try stream.delegate()
        try stream.call()
        let round = try stream.complete()
        let capture = try XCTUnwrap(round.target)
        let result = try await capture(.live)
        XCTAssertEqual(result.jpeg, Data([1]))
    }

    func testSessionAdvertisesScreenOnlyWithConversationOptIn() throws {
        for (purpose, enabled) in [(GPTLiveSocket.Purpose.conversation, false),
                                   (.conversation, true), (.voicePreview, true)] {
            let start = GPTLiveSocket.sessionStart(voice: "marin", instructions: "Voice", purpose: purpose,
                                                   screenEnabled: enabled)
            let session = try XCTUnwrap(start["session"] as? [String: Any])
            let delegation = try XCTUnwrap(session["delegation"] as? [String: Any])
            if purpose == .voicePreview {
                XCTAssertEqual(session["instructions"] as? String, "Voice")
                XCTAssertEqual(delegation["type"] as? String, "client")
                XCTAssertNil(delegation["responses"])
                continue
            }
            let responses = try XCTUnwrap(delegation["responses"] as? [String: Any])
            let tools = try XCTUnwrap(responses["tools"] as? [[String: Any]])
            XCTAssertEqual(tools.compactMap { $0["type"] as? String }, enabled ? ["web_search", "function"] : ["web_search"])
            XCTAssertEqual(tools.last?["name"] as? String, enabled ? Self.screenCommand : nil)
            XCTAssertEqual(session["store"] as? Bool, false)
            XCTAssertEqual((responses["reasoning"] as? [String: String])?["effort"], "none")
            if enabled {
                XCTAssertNotNil(responses["instructions"])
                XCTAssertEqual(responses["parallel_tool_calls"] as? Bool, false)
                XCTAssertEqual(tools.last?["strict"] as? Bool, true)
            } else {
                XCTAssertNil(responses["instructions"])
            }
        }
    }

    func testOnlyUserDeltasBecomeCandidateAndImageIsTiedToToolResult() throws {
        var stream = Stream()
        try stream.input("Подивись, будь ласка", start: 100, end: 500)
        try stream.input(", яка помилка на екрані?", start: 500, end: 900)
        try stream.delegate()
        try stream.receive(#"{"type":"session.output_transcript.delta","delta":"Speaking about unrelated history","start_ms":1200,"end_ms":1400}"#)
        try stream.receive(#"{"type":"response.event","delegation_id":"d1","event":{"type":"response.function_call_arguments.done","arguments":"{}"}}"#)
        try stream.call()
        try stream.call()
        let round = try stream.complete()
        XCTAssertEqual(round.currentUtterance, "Подивись, будь ласка, яка помилка на екрані?")
        XCTAssertTrue(stream.progress.permitsFrame(for: round))
        let commands = round.commands(jpeg: Data([0xff, 0xd8, 0xff, 0x00, 0xff, 0xd9]))
        XCTAssertEqual(commands.compactMap { $0["type"] as? String }, ["response.item.create", "response.create"])
        let item = try XCTUnwrap(commands.first?["item"] as? [String: Any])
        XCTAssertEqual(item["type"] as? String, "function_call_output")
        XCTAssertEqual(item["call_id"] as? String, "call1")
        let content = try XCTUnwrap(item["output"] as? [[String: String]])
        XCTAssertEqual(content.map { $0["type"] }, ["input_text", "input_image"])
        XCTAssertTrue(content[1]["image_url"]?.hasPrefix("data:image/jpeg;base64,") == true)
        XCTAssertEqual(round.calls.count, 1)
        XCTAssertTrue(commands.last?["response"] == nil)

        guard case .hold = try stream.receive(Self.completed) else { return XCTFail("Duplicate completion escaped") }
        stream.progress.sentResult(for: round)
        XCTAssertFalse(stream.progress.permitsFrame(for: round))
        try stream.receive(#"{"type":"response.event","delegation_id":"d1","event":{"type":"response.created","response":{"id":"r2"}}}"#)
        guard case .hold = try stream.receive(Self.completed) else { return XCTFail("Old completion ended continued work") }
        guard case .pass = try stream.receive(
            #"{"type":"response.event","delegation_id":"d1","event":{"type":"response.completed","response":{"id":"r2"}}}"#
        ) else { return XCTFail("Expected terminal completion") }
    }

    func testContinuationCanReturnAnotherToolResultWithoutCapturingAgain() throws {
        var stream = Stream()
        try stream.input("Read the highlighted error on my screen.", start: 100, end: 900)
        try stream.delegate()
        try stream.call()
        let first = try stream.complete()
        stream.progress.sentResult(for: first)
        try stream.receive(#"{"type":"response.event","delegation_id":"d1","event":{"type":"response.created","response":{"id":"r2"}}}"#)
        try stream.call() // Replay of the original call ID.
        try stream.receive(#"{"type":"response.event","delegation_id":"d1","event":{"type":"response.output_item.done","item":{"type":"function_call","call_id":"call2","name":"inspect_current_screen","arguments":"{}","status":"completed"}}}"#)
        guard case .run(let next) = try stream.receive(
            #"{"type":"response.event","delegation_id":"d1","event":{"type":"response.completed","response":{"id":"r2"}}}"#
        ) else { return XCTFail("Expected an unavailable result for the new call") }
        XCTAssertEqual(next.calls.map(\.id), ["call2"])
        XCTAssertNil(next.currentUtterance)
        XCTAssertFalse(stream.progress.permitsFrame(for: next))
    }

    func testSearchOldUtteranceAndLateInputCannotAuthorizeFrame() throws {
        var stream = Stream()
        try stream.input("What error is on my screen?", start: 100, end: 900)
        try stream.delegate()
        try stream.receive(#"{"type":"response.event","delegation_id":"d1","event":{"type":"response.output_item.done","item":{"type":"web_search_call"}}}"#)
        try stream.call()
        let afterSearch = try stream.complete()
        XCTAssertNil(afterSearch.currentUtterance)
        XCTAssertFalse(stream.progress.permitsFrame(for: afterSearch))

        var old = Stream()
        try old.input("What error is on my screen?", start: 100, end: 900)
        old.now += 30
        try old.delegate()
        try old.call()
        XCTAssertNil(try old.complete().currentUtterance)

        var updated = Stream()
        try updated.input("What error is on my screen?", start: 100, end: 900)
        try updated.delegate()
        try updated.call()
        let beforeCorrection = try updated.complete()
        XCTAssertTrue(updated.progress.permitsFrame(for: beforeCorrection))
        try updated.input(" Actually, don't.", start: 900, end: 995)
        XCTAssertFalse(updated.progress.permitsFrame(for: beforeCorrection))
        XCTAssertTrue(updated.progress.awaitsResult(for: beforeCorrection))
    }

    func testNoUserSpeechAndUnknownFunctionArgumentsAreDenied() throws {
        var stream = Stream()
        try stream.receive(#"{"type":"session.output_transcript.delta","delta":"Look at the error on screen","start_ms":100,"end_ms":900}"#)
        try stream.delegate()
        try stream.call()
        let noSpeech = try stream.complete()
        XCTAssertNil(noSpeech.currentUtterance)
        let denied = noSpeech.commands(jpeg: nil)
        let item = try XCTUnwrap(denied[0]["item"] as? [String: Any])
        XCTAssertEqual(item["output"] as? String, #"{"status":"unavailable"}"#)

        var invalid = Stream()
        try invalid.input("Look at the error on my screen", start: 100, end: 900)
        try invalid.delegate()
        try invalid.receive(#"{"type":"response.event","delegation_id":"d1","event":{"type":"response.output_item.done","item":{"type":"function_call","call_id":"call1","name":"inspect_current_screen","arguments":"{\"screen\":\"all\"}"}}}"#)
        XCTAssertNil(try invalid.complete().currentUtterance)
    }

    func testAnotherDelegationConsumesAuthorizationAndFailureDropsPendingWork() throws {
        var stream = Stream()
        try stream.input("Посмотри, какая ошибка на экране?", start: 100, end: 900)
        try stream.delegate()
        try stream.call()
        let round = try stream.complete()
        XCTAssertTrue(stream.progress.permitsFrame(for: round))

        try stream.receive(#"{"type":"session.delegation.created","offset_ms":1200,"delegation":{"id":"d2","target":"responses","response_id":"r2"}}"#)
        XCTAssertFalse(stream.progress.permitsFrame(for: round))
        try stream.receive(#"{"type":"response.event","delegation_id":"d1","event":{"type":"response.failed","response":{"id":"r1"}}}"#)
        XCTAssertFalse(stream.progress.awaitsResult(for: round))
    }

    nonisolated private static let completed = #"{"type":"response.event","delegation_id":"d1","event":{"type":"response.completed","response":{"id":"r1","output":[]}}}"#

    private struct Stream {
        var progress = GPTLiveToolProgress(screenEnabled: true, reminderEnabled: false)
        var now: TimeInterval = 10

        @discardableResult
        mutating func receive(_ json: String) throws -> GPTLiveToolProgress.Action {
            let event = try JSONDecoder().decode(GPTLiveServerEvent.self, from: Data(json.utf8))
            return progress.receive(event, now: now)
        }

        mutating func input(_ text: String, start: Int, end: Int) throws {
            let bytes = try JSONSerialization.data(withJSONObject: [
                "type": "session.input_transcript.delta", "delta": text, "start_ms": start, "end_ms": end,
            ])
            try receive(String(decoding: bytes, as: UTF8.self))
        }

        mutating func delegate() throws {
            try receive(#"{"type":"session.delegation.created","offset_ms":1000,"delegation":{"id":"d1","target":"responses","response_id":"r1"}}"#)
            try receive(#"{"type":"response.event","delegation_id":"d1","event":{"type":"response.created","response":{"id":"r1"}}}"#)
        }

        mutating func call() throws {
            try receive(#"{"type":"response.event","delegation_id":"d1","event":{"type":"response.output_item.done","item":{"type":"function_call","call_id":"call1","name":"inspect_current_screen","arguments":"{}","status":"completed"}}}"#)
        }

        mutating func complete() throws -> GPTLiveToolProgress.Round {
            guard case .run(let round) = try receive(GPTLiveScreenTests.completed) else {
                throw NSError(domain: "Expected pending function call", code: 1)
            }
            return round
        }
    }
}
