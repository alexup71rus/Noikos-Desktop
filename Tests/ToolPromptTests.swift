import XCTest
@testable import NoikosDesktop

final class ToolPromptTests: XCTestCase {
    func testNativeToolSchemaOccursOnceRegardlessOfHistoryAndCompaction() throws {
        let marker = "schema_marker_351"
        let tool = ToolSpec(name: "check_fixture", summary: marker, schema: ["type": "object", "properties": [:]])
        let prompt = LocalPrompt(family: .qwen35, thinking: false, lfmThinking: false)
        for pairs in [1, 20, 60] {
            var history: [(Int, Turn)] = []
            for index in 0..<pairs {
                history.append((2 * index, Turn(role: "user", text: "Question \(index)")))
                history.append((2 * index + 1, Turn(role: "assistant", text: "Answer \(index)")))
            }
            for compacted in [false, true] {
                var memory = ContextMemory()
                if compacted {
                    memory.summary = "Previous conversation"
                    memory.compressions = 3
                }
                let current = [Turn(role: "user", text: "Continue")]
                let turns = memory.prompt(system: "Instructions", history: history, current: current, remindTools: true)
                XCTAssertEqual(turns.count, 2 * pairs + 2)
                XCTAssertEqual(turns.first?.text.components(separatedBy: "После сжатия истории").count, compacted ? 2 : 1)
                XCTAssertFalse(memory.prompt(system: "Instructions", history: [], current: current, remindTools: false)
                    .contains { $0.text.contains("После сжатия истории") })
                let local = try prompt.render(system: [turns[0]], conversation: Array(turns.dropFirst()), tools: [tool])
                XCTAssertEqual(local.components(separatedBy: marker).count, 2)
                for responses in [false, true] {
                    var profile = RemoteProfile()
                    profile.model = responses ? "gpt-6-luna" : "fixture"
                    profile.responsesAPI = responses
                    let request = try RemoteEngine.request(profile: profile, key: nil, messages: turns, tools: [tool])
                    let body = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
                    XCTAssertEqual(body.components(separatedBy: marker).count, 2)
                }
            }
        }
    }

    func testInitialDrawIsAlsoTheResultReturnedToTheModel() throws {
        var numbers: [String: Any] = ["mode": "numbers", "min": -9, "max": 10, "count": 20, "unique": true]
        let reply = try XCTUnwrap(RandomSelection.prepare(&numbers))
        let roll = try XCTUnwrap(numbers["initialRoll"] as? [Int])
        XCTAssertEqual(roll.sorted(), Array(-9...10))
        XCTAssertTrue(reply.contains(roll.map(String.init).joined(separator: ", ")))
        XCTAssertTrue(reply.contains("Сумма 10."))
        var members: [String: Any] = ["mode": "teams", "items": "A\nB\nC\nD\nE", "count": 2]
        let teams = try XCTUnwrap(RandomSelection.prepare(&members))
        let groups = try XCTUnwrap(members["initialGroups"] as? [[String]])
        XCTAssertEqual(groups.map(\.count), [3, 2])
        XCTAssertEqual(groups.flatMap { $0 }.sorted(), ["A", "B", "C", "D", "E"])
        XCTAssertTrue(groups.allSatisfy { teams.contains($0.joined(separator: ", ")) })
        var impossible: [String: Any] = ["mode": "numbers", "min": 1, "max": 2, "count": 3, "unique": true]
        XCTAssertThrowsError(try RandomSelection.prepare(&impossible))
    }
}
