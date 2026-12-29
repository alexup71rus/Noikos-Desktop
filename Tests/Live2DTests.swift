import Foundation
import Metal
import XCTest
@testable import SuperGemDesktop

final class Live2DTests: XCTestCase {
    @MainActor
    func testBundledCharacterRendersWithTransparentBackground() async throws {
        let character = try LiveCharacter(url: LiveCharacter.bundledURL)
        let manifestChoice = try LiveCharacter(url: character.url)
        XCTAssertEqual(manifestChoice.url, character.url)
        XCTAssertEqual(character.name, "Arch-chan")
        XCTAssertGreaterThan(character.aspect, 0)
        XCTAssertNotNil(character.motions[.happy]?.first)
        XCTAssertTrue(character.hasPhysics)
        XCTAssertNotNil(character.makePhysics())
        XCTAssertFalse(character.blinkIDs.isEmpty)
        XCTAssertFalse(character.lipSyncIDs.isEmpty)

        let size = 160
        let pixels = try await render(character, size: size)
        XCTAssertEqual(pixels[3], 0)
        XCTAssertGreaterThan(stride(from: 3, to: pixels.count, by: 4).count(where: { pixels[$0] > 220 }), 1000)
    }

    @MainActor
    func testMouseExpressionRaisesOneArmAndRestoresItOnStop() async throws {
        let character = try LiveCharacter(url: LiveCharacter.bundledURL)
        let model = CompanionModel.live(character)
        let item = try XCTUnwrap(model.animationSections.flatMap { $0.rows }.first {
            if case .expression = $0 { return true }
            return false
        })
        XCTAssertEqual(item.trigger(idleEnabled: true), "Только вручную")
        let play = try item.play(on: model)
        var animator = LiveCharacterAnimation(character: character)
        let size = 610
        let idle = try await render(character, size: size)
        func advance(_ playback: CompanionPlayback?) {
            for _ in 0..<12 {
                let pose = animator.parameters(delta: 1.0 / 60, phase: .idle, level: 0, cursor: .zero,
                                               reduceMotion: false, animateIdle: false, physicsStrength: 0, preview: playback)
                // Never combine the two hands during a transition.
                XCTAssertTrue(pose["MouseToggle"] == 0 || pose["MouseToggle"] == 1)
                character.rig.update(pose)
            }
        }
        advance(play)
        let mouse = try await render(character, size: size)
        // Sample the hanging fingertips and the outside edge of the mouse in the bundled artwork.
        func opaque(_ pixels: [UInt8], x: Range<Int>, y: Range<Int>) -> Int {
            y.reduce(0) { count, row in count + x.count { pixels[4 * (row * size + $0) + 3] > 200 } }
        }
        XCTAssertGreaterThan(opaque(idle, x: 235..<249, y: 354..<365), 20)
        XCTAssertEqual(opaque(mouse, x: 235..<249, y: 354..<365), 0)
        XCTAssertEqual(opaque(idle, x: 224..<231, y: 220..<235), 0)
        XCTAssertGreaterThan(opaque(mouse, x: 224..<231, y: 220..<235), 10)
        // The entire lower sleeve disappears with the relaxed hand.
        XCTAssertGreaterThan(opaque(idle, x: 234..<243, y: 321..<331), 30)
        XCTAssertEqual(opaque(mouse, x: 234..<243, y: 321..<331), 0)
        advance(nil)
        let restored = try await render(character, size: size)
        XCTAssertTrue(restored == idle)
    }

    @MainActor
    private func render(_ character: LiveCharacter, size: Int) async throws -> [UInt8] {
        let scene = character.scene
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: size, height: size,
                                                                  mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .renderTarget
        let target = try XCTUnwrap(scene.painter.device.makeTexture(descriptor: descriptor))
        let mask = try XCTUnwrap(scene.makeMask(width: size, height: size))
        let command = try XCTUnwrap(scene.encode(to: target, mask: mask))
        await withCheckedContinuation { continuation in
            command.addCompletedHandler { _ in continuation.resume() }
            command.commit()
        }
        XCTAssertEqual(command.status, .completed)

        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        pixels.withUnsafeMutableBytes { buffer in
            target.getBytes(buffer.baseAddress!, bytesPerRow: size * 4,
                            from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)
        }
        return pixels
    }

    @MainActor
    func testAnimationUsesAudioAndKeepsPerViewState() async throws {
        let character = try LiveCharacter(url: LiveCharacter.bundledURL)
        let lip = try XCTUnwrap(character.lipSyncIDs.first)
        let eye = try XCTUnwrap(character.blinkIDs.first)
        let mouthDefault = try XCTUnwrap(character.rig.defaults[lip])
        let eyeDefault = try XCTUnwrap(character.rig.defaults[eye])
        var first = LiveCharacterAnimation(character: character)
        var second = LiveCharacterAnimation(character: character)
        let speech = first.parameters(delta: 0.05, phase: .speaking, level: 1, cursor: SIMD2(1, 0), reduceMotion: false)
        let idle = second.parameters(delta: 0.05, phase: .idle, level: 0, cursor: .zero, reduceMotion: false)
        XCTAssertGreaterThan(speech[lip, default: 0], mouthDefault + 0.25)
        XCTAssertEqual(idle[lip], mouthDefault)
        XCTAssertGreaterThan(speech["ParamEyeBallX", default: 0], idle["ParamEyeBallX", default: 0] + 0.1)

        var blinking = idle
        for _ in 1...47 {
            blinking = second.parameters(delta: 0.05, phase: .idle, level: 0, cursor: .zero, reduceMotion: false)
        }
        XCTAssertLessThan(blinking[eye, default: 1], eyeDefault * 0.2)
        let quietSpeech = first.parameters(delta: 0.05, phase: .speaking, level: .nan, cursor: .zero, reduceMotion: false)
        XCTAssertLessThan(quietSpeech[lip, default: 1], speech[lip, default: 0])
    }

    @MainActor
    func testHappyMotionFadesWhenInterruptedOrFinished() async throws {
        let character = try characterWithMotionFixture()
        var animation = LiveCharacterAnimation(character: character)
        func frame(_ phase: CompanionPhase) -> [String: Float] {
            animation.parameters(delta: 0.01, phase: phase, level: 0, cursor: .zero,
                                 reduceMotion: false, animateIdle: false, physicsStrength: 0)
        }

        let entering = frame(.happy)
        XCTAssertLessThan(entering["ParamAngleY", default: 25], 2)
        for _ in 0..<29 { _ = frame(.happy) }
        let happy = frame(.happy)
        XCTAssertGreaterThan(happy["ParamAngleY", default: 0], 24)
        XCTAssertGreaterThan(happy["ParamAngleX", default: 0], 8)

        let interrupted = frame(.idle)
        XCTAssertGreaterThan(interrupted["ParamAngleY", default: 0], 23)
        XCTAssertGreaterThan(interrupted["ParamAngleX", default: 0], 8)
        for _ in 0..<20 { _ = frame(.idle) }
        XCTAssertEqual(frame(.idle)["ParamAngleY"], character.rig.defaults["ParamAngleY"])

        for _ in 0..<83 { _ = frame(.happy) }
        let beforeEnd = frame(.happy)
        let atEnd = frame(.happy)
        XCTAssertLessThan(abs(atEnd["ParamAngleY", default: 0] - beforeEnd["ParamAngleY", default: 0]), 1)
        XCTAssertEqual(atEnd["ParamAngleY", default: -1], character.rig.defaults["ParamAngleY", default: 0],
                       accuracy: 0.001)
    }

    @MainActor
    func testIdleNodCannotKeepHeadDownWhileLookingAboveEyeLevel() throws {
        let character = try characterWithMotionFixture(variants: true)
        let nod = try XCTUnwrap(character.motionLibrary.first { $0.name == "nod" })
        try character.configureAnimations([nod.bindingID: [.idle]])
        var animation = LiveCharacterAnimation(character: character)
        func settle(_ aim: SIMD2<Float>?) -> [String: Float] {
            var pose = [String: Float]()
            for _ in 0..<45 {
                pose = animation.parameters(delta: 1 / 30, phase: .idle, level: 0, cursor: aim,
                                            reduceMotion: false, physicsStrength: 0)
            }
            return pose
        }
        XCTAssertLessThan(try XCTUnwrap(settle(nil)["ParamAngleY"]), -14)
        let near = settle(SIMD2(0, 0.15))
        XCTAssertGreaterThan(try XCTUnwrap(near["ParamAngleY"]), 0)
        XCTAssertGreaterThan(try XCTUnwrap(near["ParamEyeBallY"]), 0)
        let far = settle(SIMD2(-0.64, 0.74))
        XCTAssertGreaterThan(try XCTUnwrap(far["ParamAngleY"]), try XCTUnwrap(near["ParamAngleY"]))
        XCTAssertLessThan(try XCTUnwrap(settle(SIMD2(0, -0.15))["ParamAngleY"]), -14)
        XCTAssertLessThan(try XCTUnwrap(settle(nil)["ParamAngleY"]), -14)
    }

    @MainActor
    func testIdleMotionLoopsAndCanSettleWhenTurnedOff() async throws {
        let character = try characterWithMotionFixture()
        var animation = LiveCharacterAnimation(character: character)
        func angle(animateIdle: Bool = true) -> Float {
            animation.parameters(delta: 0.01, phase: .idle, level: 0, cursor: .zero,
                                 reduceMotion: false, animateIdle: animateIdle, physicsStrength: 0)["ParamAngleX", default: 0]
        }

        for _ in 0..<98 { _ = angle() }
        let beforeLoop = angle()
        _ = angle()
        let afterLoop = angle()
        XCTAssertLessThan(abs(afterLoop - beforeLoop), 1)
        XCTAssertGreaterThan(abs(afterLoop), 5)
        let disabling = angle(animateIdle: false)
        XCTAssertLessThan(abs(disabling - afterLoop), 1)
        for _ in 0..<20 { _ = angle(animateIdle: false) }
        XCTAssertEqual(angle(animateIdle: false), character.rig.defaults["ParamAngleX", default: 0])
        XCTAssertLessThan(abs(angle()), 1)
    }

    @MainActor
    func testSpeakingUsesAuthoredMotionAndAudioWithReduceMotion() async throws {
        let character = try characterWithMotionFixture()
        XCTAssertTrue(try XCTUnwrap(character.motions[.speaking]?.first).loops)
        let lip = try XCTUnwrap(character.lipSyncIDs.first)
        let neutral = try XCTUnwrap(character.rig.defaults[lip])
        let upperBound = try XCTUnwrap(character.rig.ranges[lip]).upperBound
        var animation = LiveCharacterAnimation(character: character)
        func frame(level: Double, reduceMotion: Bool = false) -> [String: Float] {
            animation.parameters(delta: 0.05, phase: .speaking, level: level, cursor: .zero,
                                 reduceMotion: reduceMotion, animateIdle: false, physicsStrength: 0)
        }

        for _ in 0..<18 { _ = frame(level: 0) }
        let silence = frame(level: 0)
        XCTAssertGreaterThan(silence["ParamAngleX", default: 0], 14)
        XCTAssertEqual(silence[lip, default: -1], neutral, accuracy: 0.001)
        let loud = frame(level: 1)
        XCTAssertGreaterThan(loud[lip, default: 0], neutral + 0.25)
        XCTAssertLessThanOrEqual(loud[lip, default: 1], upperBound)
        let reduced = frame(level: 1, reduceMotion: true)
        XCTAssertEqual(reduced["ParamAngleX"], character.rig.defaults["ParamAngleX"])
        XCTAssertGreaterThan(reduced[lip, default: 0], neutral + 0.25)
    }

    @MainActor
    func testAvailableGesturesAlternateAndBlendWithIdle() async throws {
        let character = try characterWithMotionFixture(variants: true)
        XCTAssertEqual(character.motions[.happy]?.count, 2)
        XCTAssertEqual(character.motions[.idle]?.count, 2)
        var animation = LiveCharacterAnimation(character: character)
        func advance(_ phase: CompanionPhase, _ frames: Int) -> [String: Float] {
            var pose = [String: Float]()
            for _ in 0..<frames {
                pose = animation.parameters(delta: 0.025, phase: phase, level: 0, cursor: .zero,
                                            reduceMotion: false, physicsStrength: 0)
            }
            return pose
        }
        let first = advance(.happy, 12)["ParamAngleY", default: 0]
        _ = advance(.idle, 12)
        let second = advance(.happy, 12)["ParamAngleY", default: 0]
        XCTAssertGreaterThan(max(first, second), 24)
        XCTAssertLessThan(min(first, second), -15)
        _ = advance(.idle, 20)
        let thinking = advance(.thinking, 12)
        // The idle clip under the thinking gesture can be either variant.
        let angle = try XCTUnwrap(thinking["ParamAngleX"])
        XCTAssertTrue((4...7).contains(angle) || (14...18).contains(angle), "Unexpected blended angle \(angle)")
        XCTAssertEqual(thinking["ParamAngleZ", default: 0], 17, accuracy: 0.001)
        XCTAssertEqual(advance(.listening, 12)["ParamAngleZ", default: 0], -16, accuracy: 0.001)
        XCTAssertEqual(advance(.attention, 12)["ParamAngleY", default: 0], -18, accuracy: 0.001)
    }

    @MainActor
    func testHeadDoesNotTrackSyllablesAsFastAsTheJaw() async throws {
        let character = try LiveCharacter(url: LiveCharacter.bundledURL)
        var animation = LiveCharacterAnimation(character: character)
        let lip = try XCTUnwrap(character.lipSyncIDs.first)
        var last: Float = 0, maxJump: Float = 0, minJaw: Float = 1, maxJaw: Float = 0
        for frame in 0..<150 {
            let pose = animation.parameters(delta: 1.0 / 30, phase: .speaking, level: (frame / 3).isMultiple(of: 2) ? 1 : 0,
                                            cursor: .zero, reduceMotion: false, animateIdle: false, physicsStrength: 0)
            let angle = try XCTUnwrap(pose["ParamAngleY"])
            let jaw = try XCTUnwrap(pose[lip])
            maxJump = max(maxJump, abs(angle - last))
            last = angle
            minJaw = min(minJaw, jaw)
            maxJaw = max(maxJaw, jaw)
        }
        XCTAssertLessThan(maxJump, 1.1)
        XCTAssertGreaterThan(maxJaw - minJaw, 0.5)
    }

    @MainActor
    private func characterWithMotionFixture(variants: Bool = false) throws -> LiveCharacter {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.copyItem(at: LiveCharacter.bundledURL, to: root)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let manifestURL = try LiveCharacter.manifest(at: root)
        var manifest = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        var files = try XCTUnwrap(manifest["FileReferences"] as? [String: Any])
        var motions = [
            "Idle": [["File": "idle.motion3.json"]],
            "Happy": [["File": "happy.motion3.json"]],
            "TaLkInG": [["File": "invalid.motion3.json"], ["File": "talk.motion3.json"]],
        ]
        if variants {
            motions["Idle"]?.append(["File": "second.motion3.json"])
            motions["Nod"] = [["File": "nod.motion3.json"]]
            motions["Think"] = [["File": "think.motion3.json"]]
            motions["HeadTilt"] = [["File": "tilt.motion3.json"]]
            motions["Surprised"] = [["File": "nod.motion3.json"]]
        }
        files["Motions"] = motions
        files["Expressions"] = [["Name": "smile", "File": "smile.exp3.json"]]
        manifest["FileReferences"] = files
        try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL)
        try Data(#"{"Parameters":[{"Id":"ParamAngleX","Value":10,"Blend":"Overwrite"}]}"#.utf8)
            .write(to: root.appendingPathComponent("smile.exp3.json"))
        try Data("{}".utf8).write(to: root.appendingPathComponent("invalid.motion3.json"))

        func writeMotion(_ name: String, duration: Double, loops: Bool, curves: [String: [Double]]) throws {
            let motion: [String: Any] = [
                "Meta": ["Duration": duration, "Loop": loops] as [String: Any],
                "Curves": curves.map { ["Target": "Parameter", "Id": $0.key, "Segments": $0.value] as [String: Any] },
            ]
            try JSONSerialization.data(withJSONObject: motion).write(to: root.appendingPathComponent(name))
        }
        try writeMotion("idle.motion3.json", duration: 1, loops: true, curves: ["ParamAngleX": [0, -8, 0, 1, 16]])
        try writeMotion("happy.motion3.json", duration: 0.85, loops: false, curves: ["ParamAngleY": [0, 25]])
        try writeMotion("talk.motion3.json", duration: 0.6, loops: true,
                        curves: ["ParamAngleX": [0, 15], "ParamMouthOpenY": [0, 0.8]])
        if variants {
            try writeMotion("second.motion3.json", duration: 1, loops: true, curves: ["ParamAngleX": [0, 20]])
            try writeMotion("nod.motion3.json", duration: 1, loops: false, curves: ["ParamAngleY": [0, -18]])
            try writeMotion("think.motion3.json", duration: 1, loops: false, curves: ["ParamAngleZ": [0, 17]])
            try writeMotion("tilt.motion3.json", duration: 1, loops: false, curves: ["ParamAngleZ": [0, -16]])
        }
        return try LiveCharacter(url: root)
    }

    func testLinkedPhysicsStaysContinuousDuringRhythmicSway() throws {
        let fixture = Data("""
        {"Version":3,"PhysicsSettings":[{
          "Input":[{"Source":{"Target":"Parameter","Id":"Drive"},"Weight":75,"Type":"X","Reflect":false}],
          "Output":[{"Destination":{"Target":"Parameter","Id":"Tip"},"VertexIndex":3,
                     "Scale":0.08,"Weight":100,"Type":"Angle","Reflect":false}],
          "Vertices":[
            {"Position":{"X":0,"Y":0},"Mobility":1,"Delay":1,"Acceleration":1,"Radius":0},
            {"Position":{"X":0,"Y":10},"Mobility":0.9,"Delay":0.33,"Acceleration":1.5,"Radius":10},
            {"Position":{"X":0,"Y":16},"Mobility":0.9,"Delay":0.3,"Acceleration":1.2,"Radius":6},
            {"Position":{"X":0,"Y":22},"Mobility":0.88,"Delay":0.28,"Acceleration":1,"Radius":6}
          ],
          "Normalization":{"Position":{"Minimum":-10,"Default":0,"Maximum":10},
                           "Angle":{"Minimum":-10,"Default":0,"Maximum":10}}
        }]}
        """.utf8)
        for fps in [15, 24, 30, 60] {
            let sim = try PuppetPhysics(data: fixture, defaults: ["Drive": 0, "Tip": 0])
            var last: Float = 0, peak: Float = 0, jump: Float = 0
            for frame in 0..<(4 * fps) {
                let time = Double(frame) / Double(fps)
                var pose: [String: Float] = ["Drive": Float(sin(2.5 * .pi * time)), "Tip": 0]
                sim.apply(delta: 1 / Double(fps), parameters: &pose, ranges: ["Drive": -1...1, "Tip": -1...1], strength: 1.1)
                let tip = try XCTUnwrap(pose["Tip"])
                peak = max(peak, abs(tip))
                jump = max(jump, abs(tip - last))
                last = tip
            }
            XCTAssertGreaterThan(peak, 0.01)
            XCTAssertLessThan(jump, 0.15, "Sudden reversal at \(fps) fps")
        }
    }

    func testPhysicsStrengthScalesTheSimulatedChangeAndClampsOutput() throws {
        let fixture = Data("""
        {
          "Version": 3,
          "PhysicsSettings": [{
            "Input": [{
              "Source": {"Target": "Parameter", "Id": "Drive"},
              "Weight": 100, "Type": "X", "Reflect": false
            }],
            "Output": [{
              "Destination": {"Target": "Parameter", "Id": "Result"},
              "VertexIndex": 1, "Scale": 1, "Weight": 100,
              "Type": "Angle", "Reflect": false
            }],
            "Vertices": [
              {"Position": {"X": 0, "Y": 0}, "Mobility": 1, "Delay": 1, "Acceleration": 1, "Radius": 0},
              {"Position": {"X": 0, "Y": 8}, "Mobility": 0.9, "Delay": 1, "Acceleration": 1, "Radius": 8}
            ],
            "Normalization": {
              "Position": {"Minimum": -10, "Default": 0, "Maximum": 10},
              "Angle": {"Minimum": -30, "Default": 0, "Maximum": 30}
            }
          }]
        }
        """.utf8)
        let physics = try PuppetPhysics(data: fixture, defaults: ["Drive": 0, "Result": 0])
        let start: Float = 0.25
        func result(at strength: Float, limits: ClosedRange<Float> = -4...4) throws -> Float {
            var pose: [String: Float] = ["Drive": 1, "Result": start]
            physics.copy().apply(delta: 1 / 60, parameters: &pose, ranges: ["Drive": -1...1, "Result": limits],
                                 strength: strength)
            return try XCTUnwrap(pose["Result"])
        }

        let normal = try result(at: 1)
        XCTAssertLessThan(normal, -0.05)
        XCTAssertEqual(try result(at: 0), start)
        XCTAssertEqual(try result(at: -1), start)
        XCTAssertEqual(try result(at: .nan), start)
        XCTAssertEqual(try result(at: 0.5), start + (normal - start) * 0.5, accuracy: 0.00001)
        let doubled = try result(at: 2)
        XCTAssertEqual(doubled, start + (normal - start) * 2, accuracy: 0.00001)
        XCTAssertEqual(try result(at: 3), doubled)
        XCTAssertEqual(try result(at: 2, limits: -0.3...1), -0.3, accuracy: 0.00001)
    }

    @MainActor
    func testAnimationDisablingPhysicsResetsOnlyItsOwnSimulation() async throws {
        let character = try LiveCharacter(url: LiveCharacter.bundledURL)
        var first = LiveCharacterAnimation(character: character)
        var second = LiveCharacterAnimation(character: character)
        var uninterrupted = LiveCharacterAnimation(character: character)

        func step(_ animation: inout LiveCharacterAnimation, strength: Float) -> [String: Float] {
            animation.parameters(delta: 1 / 30, phase: .idle, level: 0, cursor: SIMD2(1, 0.5),
                                 reduceMotion: false, physicsStrength: strength)
        }

        for _ in 0..<20 {
            XCTAssertEqual(step(&first, strength: 1), step(&uninterrupted, strength: 1))
            _ = step(&second, strength: 0)
        }

        let switchedOff = step(&first, strength: 0)
        XCTAssertEqual(switchedOff, step(&second, strength: 0))
        XCTAssertNotEqual(switchedOff, step(&uninterrupted, strength: 1))
        XCTAssertEqual(step(&first, strength: 0), step(&second, strength: 0))
        _ = step(&uninterrupted, strength: 1)

        let restarted = step(&first, strength: 1)
        XCTAssertEqual(restarted, step(&second, strength: 1))
        XCTAssertNotEqual(restarted, step(&uninterrupted, strength: 1))
    }

    @MainActor
    func testModelRejectsOutsideReferencesAndInvalidMoc() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let directory = root.appendingPathComponent("Model", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let external = root.appendingPathComponent("elsewhere.moc3")
        try Data(repeating: 0, count: 100).write(to: external)
        let link = directory.appendingPathComponent("model.moc3")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: external)
        XCTAssertThrowsError(try LiveCharacter.asset("model.moc3", in: directory))
        XCTAssertThrowsError(try LiveCharacter.asset("../elsewhere.moc3", in: directory))
        XCTAssertThrowsError(try LiveCharacter.asset("file://elsewhere.moc3", in: directory))

        let manifest = #"{"Version":3,"FileReferences":{"Moc":"damaged.moc3","Textures":["texture.png"]}}"#
        try Data(manifest.utf8).write(to: directory.appendingPathComponent("test.model3.json"))
        try Data(repeating: 0, count: 100).write(to: directory.appendingPathComponent("damaged.moc3"))
        try Data([0]).write(to: directory.appendingPathComponent("texture.png"))
        XCTAssertThrowsError(try LiveCharacter(url: directory)) { error in
            XCTAssertTrue(error.localizedDescription.contains("MOC3"))
        }
        try Data(manifest.utf8).write(to: directory.appendingPathComponent("other.model3.json"))
        XCTAssertThrowsError(try LiveCharacter.manifest(at: directory))
    }
}
