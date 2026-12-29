import Foundation
import XCTest
@testable import SuperGemDesktop

final class LiveEventPlaybackTests: XCTestCase {
    @MainActor
    func testIdleExpressionYieldsToGazeButExplicitGestureKeepsItsPose() throws {
        let character = try fixture()
        let expression = try XCTUnwrap(character.expressionLibrary.first)
        try character.configureAnimations([expression.bindingID: [.idle, .dragging]])
        var animation = LiveCharacterAnimation(character: character)
        func advance(_ event: CompanionEvent, frames: Int = 40) -> [String: Float] {
            var pose = [String: Float]()
            for _ in 0..<frames {
                pose = animation.parameters(delta: 1 / 30, phase: .idle, level: 0, cursor: SIMD2(0, -0.5),
                                            reduceMotion: false, physicsStrength: 0, event: event)
            }
            return pose
        }
        let down = advance(.idle)
        XCTAssertLessThan(try XCTUnwrap(down["ParamAngleY"]), 0)
        XCTAssertLessThan(try XCTUnwrap(down["ParamEyeBallY"]), 0)
        let first = advance(.dragging, frames: 1)
        XCTAssertLessThan(try XCTUnwrap(first["ParamEyeBallY"]), 0)
        let gesture = advance(.dragging)
        XCTAssertEqual(try XCTUnwrap(gesture["ParamAngleY"]), 14, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(gesture["ParamEyeBallY"]), 0.7, accuracy: 0.001)
        XCTAssertGreaterThan(try XCTUnwrap(advance(.idle, frames: 1)["ParamEyeBallY"]), 0)
        XCTAssertLessThan(try XCTUnwrap(advance(.idle)["ParamEyeBallY"]), 0)
    }

    @MainActor
    func testClickUsesDeclaredFadeForAnAssignedMotion() async throws {
        let character = try fixture(fade: 0.25)
        let entry = try XCTUnwrap(character.motionLibrary.first { $0.name == "lift" })
        try character.configureAnimations([entry.bindingID: [.click]])
        var animation = LiveCharacterAnimation(character: character)
        func step(_ count: Int) -> Float {
            advance(&animation, .click, frames: count)["ParamAngleX", default: 0]
        }
        XCTAssertEqual(step(10), 16 * poseEase(0.4), accuracy: 0.001)
        XCTAssertEqual(step(15), 16, accuracy: 0.001)
        XCTAssertEqual(step(25), 16 * poseEase(0.4), accuracy: 0.001)
        XCTAssertEqual(step(10), 0, accuracy: 0.001)
    }

    @MainActor
    func testManualClipsCanPlayTogetherForMultipleEventsAndLeaveDefaultSpeechIntact() async throws {
        let character = try fixture()
        let motion = try XCTUnwrap(character.motionLibrary.first { $0.name == "lift" })
        let expression = try XCTUnwrap(character.expressionLibrary.first)
        XCTAssertNil(motion.clip)
        XCTAssertNil(expression.phase)
        XCTAssertNil(character.motionChoices(for: .click))
        XCTAssertNil(character.expressionChoices(for: .speaking))
        try character.configureAnimations([
            motion.bindingID: [.click, .dragging, .speaking],
            expression.bindingID: [.dragging, .speaking]
        ])
        XCTAssertEqual(character.reactionDuration(for: .click), 0.6)
        XCTAssertEqual(character.reactionDuration(for: .dragging), 3)
        XCTAssertEqual(character.reactionDuration(for: .attention), 0)

        var animation = LiveCharacterAnimation(character: character)
        let clicked = advance(&animation, .click, frames: 28)
        XCTAssertEqual(clicked["ParamAngleX", default: 0], 16, accuracy: 0.001)
        XCTAssertEqual(clicked["ParamAngleY"], character.rig.defaults["ParamAngleY"])

        let dragged = advance(&animation, .dragging, frames: 28)
        XCTAssertEqual(dragged["ParamAngleX", default: 0], 16, accuracy: 0.001)
        XCTAssertEqual(dragged["ParamAngleY", default: 0], 14, accuracy: 0.001)

        let speaking = advance(&animation, .speaking, frames: 28, level: 1)
        XCTAssertEqual(speaking["ParamAngleX", default: 0], 16, accuracy: 0.001)
        XCTAssertEqual(speaking["ParamAngleY", default: 0], 14, accuracy: 0.001)
        let mouth = try XCTUnwrap(character.lipSyncIDs.first)
        XCTAssertGreaterThan(speaking[mouth, default: 0], character.rig.defaults[mouth, default: 0] + 0.25)
    }

    @MainActor
    func testClickPicksAnotherVariantOnlyOnNextActivation() async throws {
        let character = try fixture()
        let options = character.motionLibrary.filter { $0.name != "invalid" }
        try character.configureAnimations(Dictionary(uniqueKeysWithValues: options.map { ($0.bindingID, [.click]) }))
        var animation = LiveCharacterAnimation(character: character)
        func angle(_ frames: Int, activation: UInt64) -> Float {
            advance(&animation, .click, frames: frames, activation: activation)["ParamAngleX", default: 0]
        }

        let first = angle(28, activation: 0)
        XCTAssertTrue(first == 16 || first == -18)
        XCTAssertEqual(angle(5, activation: 0), first, accuracy: 0.001)
        XCTAssertEqual(angle(85, activation: 0), character.rig.defaults["ParamAngleX", default: 0], accuracy: 0.001)
        let second = angle(28, activation: 1)
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(angle(28, activation: 2), first, accuracy: 0.001)
    }

    @MainActor
    func testActiveTrackRefreshesSmoothlyAndFailedConfigurationLeavesItRunning() async throws {
        let character = try fixture()
        let lift = try XCTUnwrap(character.motionLibrary.first { $0.name == "lift" })
        let lower = try XCTUnwrap(character.motionLibrary.first { $0.name == "lower" })
        let invalid = try XCTUnwrap(character.motionLibrary.first { $0.name == "invalid" })
        try character.configureAnimations([lift.bindingID: [.dragging], lower.bindingID: [.dragging]])
        var animation = LiveCharacterAnimation(character: character)
        let first = advance(&animation, .dragging, frames: 28)["ParamAngleX", default: 0]
        let replacement = first > 0 ? lower : lift
        let expected: Float = first > 0 ? -18 : 16
        let revision = character.animationRevision

        XCTAssertThrowsError(try character.configureAnimations([invalid.bindingID: [.dragging]]))
        XCTAssertEqual(character.animationRevision, revision)
        XCTAssertEqual(advance(&animation, .dragging, frames: 1)["ParamAngleX", default: 0], first, accuracy: 0.001)

        try character.configureAnimations([replacement.bindingID: [.dragging]])
        XCTAssertNotEqual(character.animationRevision, revision)
        let transition = advance(&animation, .dragging, frames: 1)["ParamAngleX", default: 0]
        XCTAssertLessThan(abs(transition - first), 1)
        XCTAssertEqual(advance(&animation, .dragging, frames: 27)["ParamAngleX", default: 0], expected, accuracy: 0.001)
        try character.configureAnimations([:])
        let neutral = advance(&animation, .dragging, frames: 28)["ParamAngleX"]
        XCTAssertEqual(neutral, character.rig.defaults["ParamAngleX"])
    }

    @MainActor
    private func advance(_ animation: inout LiveCharacterAnimation, _ event: CompanionEvent,
                         frames: Int, activation: UInt64 = 0, level: Double = 0) -> [String: Float] {
        var pose = [String: Float]()
        for _ in 0..<frames {
            pose = animation.parameters(delta: 0.01, phase: .ready, level: level, cursor: .zero,
                                        reduceMotion: false, animateIdle: false, physicsStrength: 0,
                                        eventRevision: activation, event: event)
        }
        return pose
    }

    @MainActor
    private func fixture(fade: Double? = nil) throws -> LiveCharacter {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.copyItem(at: LiveCharacter.bundledURL, to: root)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let manifestURL = try LiveCharacter.manifest(at: root)
        var manifest = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        var files = try XCTUnwrap(manifest["FileReferences"] as? [String: Any])
        files["Motions"] = ["Custom": ["lift", "lower", "invalid"].map { name -> [String: Any] in
            var entry: [String: Any] = ["File": "\(name).motion3.json"]
            if let fade { entry["FadeInTime"] = fade; entry["FadeOutTime"] = fade }
            return entry
        }]
        files["Expressions"] = [["File": "look.exp3.json"]]
        manifest["FileReferences"] = files
        try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL)
        try Data(#"{"Parameters":[{"Id":"ParamAngleY","Value":14,"Blend":"Overwrite"},{"Id":"ParamEyeBallY","Value":0.7,"Blend":"Overwrite"}]}"#.utf8)
            .write(to: root.appendingPathComponent("look.exp3.json"))
        for (name, value) in [("lift", 16), ("lower", -18)] {
            let payload = """
            {"Meta":{"Duration":0.6,"Loop":true},"Curves":[{"Target":"Parameter","Id":"ParamAngleX","Segments":[0,\(value)]}]}
            """
            try Data(payload.utf8).write(to: root.appendingPathComponent("\(name).motion3.json"))
        }
        try Data("{}".utf8).write(to: root.appendingPathComponent("invalid.motion3.json"))
        return try LiveCharacter(url: root)
    }
}
