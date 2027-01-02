import XCTest
@testable import NoikosDesktop

@MainActor
final class GPTLiveReminderTests: XCTestCase {
    func testRegistrationUsesSharedSchemaAndDeviceTimeOnlyInConversation() throws {
        let session = try session(reminder: true)
        let delegation = try XCTUnwrap(session["delegation"] as? [String: Any])
        let responses = try XCTUnwrap(delegation["responses"] as? [String: Any])
        let tools = try XCTUnwrap(responses["tools"] as? [[String: Any]])
        let spec = ReminderSkillTools.addDefinition.spec
        XCTAssertEqual(tools.compactMap { $0["name"] as? String }, ["inspect_current_screen", spec.name])
        XCTAssertEqual(tools.first?["type"] as? String, "web_search")
        let reminder = try XCTUnwrap(tools.last)
        XCTAssertEqual(reminder["description"] as? String, spec.summary)
        XCTAssertEqual(reminder["strict"] as? Bool, false)
        XCTAssertEqual(try JSONSerialization.data(withJSONObject: XCTUnwrap(reminder["parameters"]), options: .sortedKeys),
                       try JSONSerialization.data(withJSONObject: spec.schema, options: .sortedKeys))
        let instructions = try XCTUnwrap(session["instructions"] as? String)
        let backend = try XCTUnwrap(responses["instructions"] as? String)
        for text in [instructions, backend] {
            XCTAssertTrue(text.contains("1970-01-01T03:00:00+03:00"))
            XCTAssertTrue(text.contains("Europe/Moscow"))
        }
        XCTAssertTrue(instructions.contains("Noikos or Apple Reminders"))
        XCTAssertTrue(backend.contains(GPTLiveScreenInstructions.shared.backend))
        XCTAssertEqual(responses["parallel_tool_calls"] as? Bool, false)
        XCTAssertEqual(session["store"] as? Bool, false)

        let disabled = try self.session(reminder: false)
        let disabledDelegation = try XCTUnwrap(disabled["delegation"] as? [String: Any])
        let disabledResponses = try XCTUnwrap(disabledDelegation["responses"] as? [String: Any])
        let disabledTools = try XCTUnwrap(disabledResponses["tools"] as? [[String: Any]])
        XCTAssertEqual(disabledTools.compactMap { $0["name"] as? String }, ["inspect_current_screen"])

        let preview = try self.session(reminder: true, purpose: .voicePreview)
        XCTAssertEqual(preview["instructions"] as? String, "Voice")
        XCTAssertEqual(preview["delegation"] as? [String: String], ["type": "client"])
    }

    func testCorrelatedCompletionReturnsTheUnmodifiedCallAndUsesTheActualWriteResult() throws {
        var stream = Stream()
        try stream.request()
        try stream.call()
        try stream.call() // Replay of the same output item.
        let round = try stream.complete()
        XCTAssertTrue(stream.progress.permitsReminder(for: round))
        XCTAssertEqual(round.reminder?.id, "call1")
        XCTAssertEqual(round.reminder?.arguments, Stream.arguments)
        XCTAssertNil(round.target)
        let receipt = #"{"id":"fixture","target":"apple","title":"Позвонить"}"#
        let commands = round.commands(reminderResult: receipt)
        XCTAssertEqual(commands.compactMap { $0["type"] as? String }, ["response.item.create", "response.create"])
        let item = try XCTUnwrap(commands.first?["item"] as? [String: String])
        XCTAssertEqual(item, ["type": "function_call_output", "call_id": "call1", "output": receipt])

        guard case .hold = try stream.event("response.completed") else { return XCTFail("Repeated completion") }
        stream.progress.sentResult(for: round)
        XCTAssertFalse(stream.progress.permitsReminder(for: round))
        try stream.event("response.created", response: "r2")
        try stream.call(id: "another", response: "r2")
        let continuation = try stream.complete(response: "r2")
        XCTAssertNil(continuation.reminder)
        stream.progress.sentResult(for: continuation)
        try stream.event("response.created", response: "r3")
        try stream.event("response.completed", response: "r3")

        try stream.request(delegation: "d2", response: "next", start: 5_000)
        try stream.call(delegation: "d2", response: "next")
        XCTAssertNil(try stream.complete(delegation: "d2", response: "next").reminder)
    }

    func testMixedWebOrScreenOutputCannotCauseAWrite() throws {
        for contaminatingEvent in [
            #"{"type":"response.web_search_call.searching","response_id":"r1"}"#,
            #"{"type":"response.output_item.added","response_id":"r1","item":{"type":"function_call","name":"inspect_current_screen"}}"#,
            #"{"type":"response.output_item.done","response_id":"r1","item":{"type":"function_call","name":"inspect_current_screen","call_id":"screen","status":"completed","arguments":"{}"}}"#,
        ] {
            var stream = Stream(screenEnabled: true)
            try stream.request()
            try stream.wrapped(contaminatingEvent)
            try stream.call()
            let denied = try stream.complete()
            XCTAssertNil(denied.reminder)
            XCTAssertFalse(stream.progress.permitsReminder(for: denied))
            XCTAssertFalse(stream.progress.permitsFrame(for: denied))
        }

        var stream = Stream()
        try stream.request()
        try stream.call()
        guard case .run(let denied) = try stream.wrapped(
            #"{"type":"response.completed","response":{"id":"r1","output":[{"type":"web_search_call"}]}}"#
        ) else { return XCTFail("Expected an unavailable tool result") }
        XCTAssertNil(denied.reminder)
    }

    func testRequiresCurrentInputAndRejectsLateOrCancelledDelegation() throws {
        var noSpeech = Stream()
        try noSpeech.request(speech: false)
        try noSpeech.call()
        XCTAssertNil(try noSpeech.complete().reminder)

        var late = Stream()
        try late.request()
        try late.call(response: "wrong")
        guard case .pass = try late.event("response.completed") else { return XCTFail("Mismatched call") }

        for interruption in [
            #"{"type":"session.input_transcript.delta","delta":"Нет, отмени.","start_ms":1200,"end_ms":1600}"#,
            #"{"type":"session.delegation.cancelled","delegation_id":"d1"}"#,
            #"{"type":"response.event","delegation_id":"d1","event":{"type":"response.cancelled","response":{"id":"r1"}}}"#,
            #"{"type":"session.delegation.created","offset_ms":1200,"delegation":{"id":"unrelated","target":"responses","response_id":"unrelated"}}"#,
        ] {
            var stream = Stream()
            try stream.request()
            try stream.call()
            let round = try stream.complete()
            XCTAssertTrue(stream.progress.permitsReminder(for: round))
            try stream.receive(interruption)
            XCTAssertFalse(stream.progress.permitsReminder(for: round))
        }
    }

    func testUnadvertisedProgramAndMalformedCallsAreUnavailable() throws {
        var disabled = Stream(reminderEnabled: false)
        try disabled.request()
        try disabled.call()
        XCTAssertNil(try disabled.complete().reminder)

        for event in [
            #"{"type":"response.output_item.done","item":{"type":"function_call","name":"reminder_add","call_id":"call1","status":"incomplete","arguments":"{}"}}"#,
            #"{"type":"response.output_item.done","item":{"type":"function_call","name":"reminder_add","call_id":"call1","status":"completed","arguments":"[]"}} "#,
            #"{"type":"response.output_item.done","item":{"type":"function_call","name":"reminder_add","call_id":"call1","status":"completed","arguments":"{}","caller":{"type":"program"}}}"#,
        ] {
            var stream = Stream()
            try stream.request()
            try stream.wrapped(event)
            let denied = try stream.complete()
            XCTAssertNil(denied.reminder)
            let item = try XCTUnwrap(denied.commands().first?["item"] as? [String: String])
            XCTAssertEqual(item["output"], #"{"status":"unavailable"}"#)
        }
    }

    private func session(reminder: Bool, purpose: GPTLiveSocket.Purpose = .conversation) throws -> [String: Any] {
        let start = GPTLiveSocket.sessionStart(voice: "marin", instructions: "Voice", purpose: purpose,
                                               screenEnabled: true, reminderEnabled: reminder,
                                               now: Date(timeIntervalSince1970: 0),
                                               timeZone: try XCTUnwrap(TimeZone(identifier: "Europe/Moscow")))
        return try XCTUnwrap(start["session"] as? [String: Any])
    }

    private struct Stream {
        static let arguments = #"{"title":"Позвонить","after_minutes":20}"#
        var progress: GPTLiveToolProgress

        init(screenEnabled: Bool = false, reminderEnabled: Bool = true) {
            progress = GPTLiveToolProgress(screenEnabled: screenEnabled, reminderEnabled: reminderEnabled)
        }

        @discardableResult
        mutating func receive(_ json: String) throws -> GPTLiveToolProgress.Action {
            let event = try JSONDecoder().decode(GPTLiveServerEvent.self, from: Data(json.utf8))
            return progress.receive(event, now: 10)
        }

        @discardableResult
        mutating func wrapped(_ event: String, delegation: String = "d1") throws -> GPTLiveToolProgress.Action {
            try receive("""
            {"type":"response.event","delegation_id":"\(delegation)","event":\(event)}
            """)
        }

        @discardableResult
        mutating func event(_ type: String, delegation: String = "d1", response: String = "r1") throws -> GPTLiveToolProgress.Action {
            try wrapped(#"{"type":"\#(type)","response":{"id":"\#(response)"}}"#, delegation: delegation)
        }

        mutating func request(delegation: String = "d1", response: String = "r1", start: Int = 0, speech: Bool = true) throws {
            if speech {
                try receive(#"{"type":"session.input_transcript.delta","delta":"Напомни позвонить через 20 минут","start_ms":\#(start),"end_ms":\#(start + 500)}"#)
            }
            try receive(#"{"type":"session.delegation.created","offset_ms":\#(start + 750),"delegation":{"id":"\#(delegation)","target":"responses","response_id":"\#(response)"}}"#)
            try event("response.created", delegation: delegation, response: response)
        }

        mutating func call(id: String = "call1", delegation: String = "d1", response: String = "r1") throws {
            let payload: [String: Any] = [
                "type": "response.output_item.done", "response_id": response,
                "item": ["type": "function_call", "name": "reminder_add", "call_id": id,
                         "status": "completed", "arguments": Self.arguments],
            ]
            let event = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
            try wrapped(event, delegation: delegation)
        }

        mutating func complete(delegation: String = "d1", response: String = "r1") throws -> GPTLiveToolProgress.Round {
            guard case .run(let round) = try event("response.completed", delegation: delegation, response: response) else {
                throw NSError(domain: "Expected a function result", code: 1)
            }
            return round
        }
    }
}
