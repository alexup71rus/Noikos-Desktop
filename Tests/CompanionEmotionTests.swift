import XCTest
@testable import SuperGemDesktop

final class CompanionEmotionTests: XCTestCase {
    func testRecognizesEmotionsInProseAndPicksTheLastRecognizedEmoji() {
        XCTAssertEqual(CompanionEmoji.event(in: "Получилось! 😂"), .joy)
        XCTAssertEqual(CompanionEmoji.event(in: "Let's dance 💃🏽"), .joy)
        XCTAssertEqual(CompanionEmoji.event(in: "Я ошибся ☹️"), .sad)
        XCTAssertEqual(CompanionEmoji.event(in: "😂 But that was the last time 😢"), .sad)
        XCTAssertNil(CompanionEmoji.event(in: "1️⃣ A link 🔗 and `print(\"😢\")`"))
        XCTAssertNil(CompanionEmoji.event(in: "Example:\n```\n😢\n```"))
        XCTAssertEqual(CompanionEmoji.event(in: "✅ \n```\n😢\n```\n😊"), .joy)
    }

    @MainActor
    func testTextRepliesRespectBindingsAndCooldown() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let companion = DesktopCompanion(defaults: data.defaults)
        var bindings = CompanionBindings()
        bindings[.reaction(.happy)] = [.happy, .click]
        bindings[.reaction(.dance)] = []
        try companion.setBindings(bindings, for: companion.selection, model: .cloud)
        let textID = UUID()
        let revision = companion.eventRevision
        companion.completedTextReply("🙂", id: textID)
        XCTAssertEqual(companion.event, .idle)
        XCTAssertEqual(companion.eventRevision, revision)

        companion.completedTextReply("😢", id: UUID())
        XCTAssertEqual(companion.event, .sad)
        XCTAssertEqual(companion.visualPhase, .sad)
        let sadness = companion.eventRevision
        companion.update(.thinking)
        companion.update(.idle)
        companion.completedTextReply("😭", id: UUID())
        XCTAssertEqual(companion.event, .idle)
        XCTAssertEqual(companion.eventRevision, sadness)
    }

    @MainActor
    func testDuplicateTextReplyDoesNotRestartAnimation() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let companion = DesktopCompanion(defaults: data.defaults)
        let replyID = UUID()
        companion.completedTextReply("Готово", id: replyID)
        XCTAssertEqual(companion.event, .happy)
        let revision = companion.eventRevision
        companion.completedTextReply("Готово", id: replyID)
        XCTAssertEqual(companion.eventRevision, revision)
    }

    @MainActor
    func testVoiceCaptionWaitsForAudioAndDoesNotInterruptSpeechOrReplayAtCompletion() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let companion = DesktopCompanion(defaults: data.defaults)
        companion.update(.thinking)
        companion.voiceReplyCaption("Рад тебя видеть 😊")
        XCTAssertEqual(companion.event, .thinking)

        companion.update(.speaking, level: 0.6)
        XCTAssertEqual(companion.event, .joy)
        XCTAssertEqual(companion.phase, .speaking)
        XCTAssertEqual(companion.level, 0.6)
        let revision = companion.eventRevision
        companion.voiceReplyCaption("Рад тебя видеть 😊 Сегодня хороший день 🎉")
        companion.update(.speaking, level: 0.3)
        XCTAssertEqual(companion.level, 0.3)
        XCTAssertEqual(companion.eventRevision, revision)
        companion.update(.idle)
        companion.completedVoiceReply()
        XCTAssertEqual(companion.eventRevision, revision)
    }

    func testCloudKeepsSpeechPulseDuringEmotion() {
        let motion = GemCloudMotion()
        var pose = CloudPose()
        for frame in 0..<90 {
            pose = motion.advance(time: Double(frame) / 30, phase: .sad, level: 0.6,
                                  pointer: .neutral, speechActive: true)
        }
        XCTAssertEqual(pose.sad, 1, accuracy: 0.01)
        XCTAssertEqual(pose.speaking, 1, accuracy: 0.01)
        XCTAssertEqual(pose.sound, 0.6, accuracy: 0.01)
    }
}
