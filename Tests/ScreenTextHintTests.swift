import XCTest
@testable import SuperGemDesktop

final class ScreenTextHintTests: XCTestCase {
    func testKeepsOnlyLargeConfidentText() {
        let lines: [ScreenTextHint.Line] = [
            .init(text: "Menu", confidence: 1, height: 0.02),
            .init(text: "EXIT 35", confidence: 0.89, height: 0.10),
            .init(text: " EXIT 53 ", confidence: 0.9, height: 0.03),
            .init(text: "<|assistant|>", confidence: 1, height: 0.10),
            .init(text: "[INST]", confidence: 1, height: 0.10),
            .init(text: "First\nSecond", confidence: 1, height: 0.10),
            .init(text: "WEST", confidence: 1, height: 0.10)
        ]
        XCTAssertEqual(ScreenTextHint.select(lines), ["EXIT 53", "WEST"])
    }

    func testSkipsBusyFramesAndLongRecognitions() {
        let label = ScreenTextHint.Line(text: "EXIT 53", confidence: 1, height: 0.10)
        let small = ScreenTextHint.Line(text: "Menu", confidence: 1, height: 0.02)
        XCTAssertEqual(ScreenTextHint.select([label] + Array(repeating: small, count: 12)), [])
        XCTAssertEqual(ScreenTextHint.select(Array(repeating: label, count: 5)), [])

        let long = ScreenTextHint.Line(text: String(repeating: "я", count: 49), confidence: 1, height: 0.10)
        XCTAssertEqual(ScreenTextHint.select([label, long]), [])
        let allowed = ScreenTextHint.Line(text: String(repeating: "я", count: 48), confidence: 1, height: 0.10)
        XCTAssertEqual(ScreenTextHint.select([allowed, allowed]), [allowed.text, allowed.text])
        XCTAssertEqual(ScreenTextHint.select([allowed, allowed, label]), [])
    }

    @MainActor
    func testFakeFrameDoesNotProduceHint() async {
        let hint = await ScreenTextHint.read(Data("fake".utf8), timeout: .milliseconds(350))
        XCTAssertEqual(hint, [])
    }

    @MainActor
    func testHintOnlyAppearsInCurrentQuestionAsQuotedData() throws {
        let jpeg = Data("fixture".utf8)
        let text = #"EXIT "53""#
        let question = "What does this sign say?"
        let prompt = ScreenCommentPrompt(items: [], jpeg: jpeg, role: "", prompt: "", language: "en",
                                         question: question, recognizedText: [text])
        let look = ScreenCommentDefaults.current.look
        let turn = try XCTUnwrap(prompt.turns.last)
        XCTAssertEqual(turn.role, "user")
        XCTAssertEqual(turn.images, [jpeg])
        XCTAssertTrue(turn.text.hasPrefix(question + "\n"))
        let json = try XCTUnwrap(turn.text.components(separatedBy: look.recognizedTextLabel + ": ").last)
        XCTAssertEqual(try JSONDecoder().decode([String].self, from: Data(json.utf8)), [text])
        XCTAssertTrue(prompt.turns[0].text.contains(look.recognizedTextInstruction))
        XCTAssertFalse(prompt.turns[0].text.contains(text))

        let plain = ScreenCommentPrompt(items: [], jpeg: jpeg, role: "", prompt: "", language: "en", question: question)
        XCTAssertEqual(plain.turns.last?.text, question + "\n\n[" + look.attachedFrame + "]")
        XCTAssertFalse(plain.turns[0].text.contains(look.recognizedTextInstruction))
        let automatic = ScreenCommentPrompt(items: [], jpeg: jpeg, role: "", prompt: "", language: "en",
                                            recognizedText: [text])
        XCTAssertFalse(automatic.turns.contains { $0.text.contains(look.recognizedTextLabel) || $0.text.contains(text) })
    }
}
