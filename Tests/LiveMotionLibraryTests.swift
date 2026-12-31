import AppKit
import XCTest
@testable import NoikosDesktop

final class LiveMotionLibraryTests: XCTestCase {
    @MainActor
    func testActionMenusOnlyShowModelClipsAndKeepDuplicateNamesDistinct() async throws {
        let root = try fixture(motions: [
            "Manual": [["File": "hipsway.motion3.json"], ["File": "step.motion3.json"],
                       ["File": "first.motion3.json", "Name": "Dance"],
                       ["File": "second.motion3.json", "Name": "Dance"]]
        ], expressions: [["Name": "Smile", "File": "smile.exp3.json"]])
        for file in ["hipsway", "step", "first", "second"] {
            try motion(value: 2).write(to: root.appending(path: "\(file).motion3.json"))
        }
        try expression(value: 3).write(to: root.appending(path: "smile.exp3.json"))
        _ = NSApplication.shared
        let data = try ChatFixture()
        defer { data.close() }
        data.defaults.set(true, forKey: "companion.enabled")
        let companion = DesktopCompanion(defaults: data.defaults)
        defer { companion.dismiss() }
        companion.select(root.path)
        let voice = VoiceDialogue(input: TestMicrophone(), output: TestSpeaker(), defaults: data.defaults)
        let app = ApplicationController(workspace: data.workspace(ScriptedEngine([])), dialogue: voice, companion: companion)
        for menu in [app.companionMenu(), app.statusMenu()] {
            let actions = try XCTUnwrap(menu.item(withTitle: "Действия")?.submenu)
            actions.update()
            let names = actions.items.map(\.title)
            for name in ["hipsway", "step", "Smile"] { XCTAssertTrue(names.contains(name), name) }
            XCTAssertFalse(names.contains("Танец"))
            XCTAssertFalse(names.contains("Реакции Нойкоса"))
            let dances = actions.items.filter { $0.title == "Dance" }
            XCTAssertEqual(dances.count, 2)
            let ids = try dances.map { item -> String in
                actions.performActionForItem(at: actions.index(of: item))
                let current = try XCTUnwrap(companion.repeatingAction?.item)
                XCTAssertEqual(current.name, "Dance")
                return current.bindingID
            }
            XCTAssertNotEqual(ids[0], ids[1])
            try companion.setRepeatingAction(nil)
        }
    }

    @MainActor
    func testAutomaticReactionsStillWorkWithoutManualActions() async throws {
        _ = NSApplication.shared
        let data = try ChatFixture()
        defer { data.close() }
        data.defaults.set(true, forKey: "companion.enabled")
        let companion = DesktopCompanion(defaults: data.defaults)
        defer { companion.dismiss() }
        companion.select(try fixture().path)
        let character = try XCTUnwrap(companion.character)
        XCTAssertTrue(character.canAnimate(.dance))
        let voice = VoiceDialogue(input: TestMicrophone(), output: TestSpeaker(), defaults: data.defaults)
        let app = ApplicationController(workspace: data.workspace(ScriptedEngine([])), dialogue: voice, companion: companion)
        for menu in [app.companionMenu(), app.statusMenu()] {
            XCTAssertNil(menu.item(withTitle: "Действия"))
            XCTAssertNotNil(menu.item(withTitle: "Пропускать клики"))
        }
        companion.update(.speaking, level: 0.6)
        XCTAssertEqual(companion.visualPhase, .speaking)
    }

    @MainActor
    func testLegacyReactionLoopIsRemovedOnlyForOtherCharacterAndKeepsAutomaticBindings() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let dance = CompanionAnimation.reaction(.dance)
        let model = DesktopCompanion.arch
        var bindings = CompanionBindings()
        bindings[.reaction(.happy)] = [.happy, .joy]
        bindings[dance] = [.click]
        bindings.save(modelID: model, defaults: data.defaults)
        data.defaults.set(model, forKey: "companion.selection")
        let key = "companion.repeatingActions"
        data.defaults.set([DesktopCompanion.cloud: dance.bindingID, model: dance.bindingID], forKey: key)
        let companion = DesktopCompanion(defaults: data.defaults)
        defer { companion.dismiss() }
        companion.loadPreview()
        XCTAssertEqual(companion.selection, model)
        XCTAssertNil(companion.error)
        XCTAssertNil(companion.repeatingAction)
        XCTAssertNil(data.defaults.dictionary(forKey: key)?[model])
        XCTAssertThrowsError(try companion.setRepeatingAction(dance.bindingID))
        XCTAssertEqual(companion.bindings(for: model), bindings)
        companion.react()
        XCTAssertEqual(companion.visualPhase, .dance)
        companion.select(DesktopCompanion.cloud)
        XCTAssertEqual(companion.repeatingAction?.phase, .dance)
    }

    @MainActor
    func testManualMotionRepeatsWithoutIdleAnimationAndKeepsLipSync() async throws {
        let root = try fixture(motions: ["Dance": [["File": "dance.motion3.json"]]])
        try Data("""
        {"Meta":{"Duration":1,"Loop":false},"Curves":[
          {"Target":"Parameter","Id":"ParamAngleX","Segments":[0,0,0,1,20]},
          {"Target":"Parameter","Id":"ParamMouthOpenY","Segments":[0,0]}
        ]}
        """.utf8).write(to: root.appending(path: "dance.motion3.json"))
        let character = try LiveCharacter(url: root)
        let item = CompanionAnimation.motion(try XCTUnwrap(character.motionLibrary.first))
        let action = try item.play(on: .live(character), loops: true)
        XCTAssertFalse(try item.play(on: .live(character)).loops)
        var renderer = LiveCharacterAnimation(character: character)
        func frame(_ playback: CompanionPlayback?, speaking: Bool = false) -> [String: Float] {
            renderer.parameters(delta: 0.05, phase: .idle, level: speaking ? 0.8 : 0, cursor: nil,
                                reduceMotion: false, animateIdle: false, physicsStrength: 0,
                                playback: playback, speechActive: speaking)
        }
        for _ in 0..<3 {
            for _ in 0..<9 { _ = frame(action) }
            XCTAssertEqual(try XCTUnwrap(frame(action)["ParamAngleX"]), 10, accuracy: 0.001)
            for _ in 0..<9 { _ = frame(action, speaking: true) }
            let end = frame(action, speaking: true)
            XCTAssertEqual(try XCTUnwrap(end["ParamAngleX"]), 0, accuracy: 0.001)
            XCTAssertGreaterThan(try XCTUnwrap(end["ParamMouthOpenY"]), 0.5)
        }
        for _ in 0..<10 { _ = frame(action) }
        for _ in 0..<6 { _ = frame(nil) }
        XCTAssertEqual(frame(nil)["ParamAngleX"], character.rig.defaults["ParamAngleX"])
    }

    @MainActor
    func testActionIsModelSpecificAndSurvivesReloadUntilItsClipBreaks() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let root = try fixture(motions: ["Manual": [["File": "step.motion3.json"], ["File": "bad.motion3.json"]]])
        let file = root.appending(path: "step.motion3.json")
        try motion(value: 12).write(to: file)
        try Data("{}".utf8).write(to: root.appending(path: "bad.motion3.json"))
        let companion = DesktopCompanion(defaults: data.defaults)
        try companion.setRepeatingAction(CompanionAnimation.reaction(.dance).bindingID)
        companion.select(root.path)
        XCTAssertNil(companion.repeatingAction)
        let rows = companion.actionSections.flatMap(\.rows)
        let step = try XCTUnwrap(rows.first { $0.name == "step" })
        let bad = try XCTUnwrap(rows.first { $0.name == "bad" })
        try companion.setRepeatingAction(step.bindingID)
        XCTAssertThrowsError(try companion.setRepeatingAction(bad.bindingID))
        XCTAssertEqual(companion.repeatingAction?.item.bindingID, step.bindingID)
        XCTAssertTrue(companion.bindings(for: companion.selection).changes.isEmpty)
        let reopened = DesktopCompanion(defaults: data.defaults)
        reopened.loadPreview()
        XCTAssertEqual(reopened.repeatingAction?.item.bindingID, step.bindingID)
        try Data("{}".utf8).write(to: file)
        reopened.select(reopened.selection)
        XCTAssertNotNil(reopened.character)
        XCTAssertNil(reopened.repeatingAction)
        XCTAssertNotNil(reopened.error)
        reopened.select(DesktopCompanion.cloud)
        XCTAssertEqual(reopened.repeatingAction?.phase, .dance)
        reopened.select(root.path)
        XCTAssertNil(reopened.error)
        XCTAssertNil(reopened.repeatingAction)
    }

    @MainActor
    func testIndexesEveryMotionAndOnlyLabelsLoadedVariationsAutomatic() async throws {
        let motions = [
            "": [["File": "standalone.motion3.json"]],
            "Custom": [["Name": "Gesture", "File": "small.motion3.json"],
                       ["Name": "Gesture", "File": "large.motion3.json"]],
            "Idle": [["File": "corrupt.motion3.json"], ["File": "foreign.motion3.json"]]
                + (1...5).map { ["File": "idle\($0).motion3.json"] }
        ]
        let root = try fixture(motions: motions)
        try Data("{}".utf8).write(to: root.appendingPathComponent("corrupt.motion3.json"))
        try motion(value: 2, parameter: "MissingParameter")
            .write(to: root.appendingPathComponent("foreign.motion3.json"))
        for index in 1...5 {
            try motion(value: index).write(to: root.appendingPathComponent("idle\(index).motion3.json"))
        }
        try motion(value: 9).write(to: root.appendingPathComponent("standalone.motion3.json"))
        try motion(value: 3).write(to: root.appendingPathComponent("small.motion3.json"))
        try motion(value: 12).write(to: root.appendingPathComponent("large.motion3.json"))

        let character = try LiveCharacter(url: root)
        let entries = character.motionLibrary
        XCTAssertEqual(entries.count, 10)
        XCTAssertEqual(Set(entries.map(\.id)).count, entries.count)
        XCTAssertEqual(character.motions[.idle]?.count, 4)
        XCTAssertEqual(entries.filter { $0.phase == .idle }.map(\.name), ["idle1", "idle2", "idle3", "idle4"])
        XCTAssertEqual(entries.compactMap(\.clip).count, 4)
        let extra = try XCTUnwrap(entries.first { $0.name == "idle5" })
        XCTAssertNil(extra.phase)
        XCTAssertEqual(angle(try character.loadMotion(extra)), 5)

        let standalone = try XCTUnwrap(entries.first { $0.group.isEmpty })
        XCTAssertEqual(standalone.name, "standalone")
        XCTAssertNil(standalone.phase)
        XCTAssertEqual(angle(try character.loadMotion(standalone)), 9)

        let duplicates = entries.filter { $0.group == "Custom" && $0.name == "Gesture" }
        XCTAssertEqual(try duplicates.map { angle(try character.loadMotion($0)) }, [3, 12])
        for name in ["corrupt", "foreign"] {
            let entry = try XCTUnwrap(entries.first { $0.name == name })
            XCTAssertNotNil(entry.unavailableReason)
            XCTAssertNil(entry.phase)
            XCTAssertThrowsError(try character.loadMotion(entry))
        }
    }

    @MainActor
    func testPreviewDoesNotSelectAnotherModelOrInterruptSpeech() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let companion = DesktopCompanion(defaults: data.defaults)
        companion.update(.speaking, level: 0.6)
        let model = try companion.previewModel(DesktopCompanion.arch)
        let rows = model.animationSections.flatMap(\.rows)
        let greeting = try XCTUnwrap(rows.first { $0.id == "motion-0" })
        XCTAssertEqual(greeting.name, "Приветствие")
        XCTAssertTrue(greeting.trigger(idleEnabled: true).contains("нажатии"))
        XCTAssertEqual(try greeting.play(on: model).duration, 2.4, accuracy: 0.001)
        XCTAssertTrue(rows.contains { $0.name == "Речь" })
        XCTAssertEqual(companion.selection, DesktopCompanion.cloud)
        XCTAssertNil(companion.character)
        XCTAssertEqual(companion.recent, [])
        XCTAssertEqual(companion.phase, .speaking)
        XCTAssertEqual(companion.level, 0.6)
        XCTAssertFalse(companion.enabled)
    }

    @MainActor
    func testLazyReadsHonorPathAndFileLimitsAfterAutomaticBudgetRunsOut() async throws {
        let root = try fixture(motions: [
            "Idle": (1...3).map { ["File": "idle\($0).motion3.json"] },
            "Happy": [["File": "later.motion3.json"]],
            "Manual": [["File": "oversized.motion3.json"]],
        ])
        let maxFileSize = 4 * 1024 * 1024
        let data = try motion(value: 1)
        let padded = data + Data(repeating: 32, count: maxFileSize - data.count)
        for index in 1...3 {
            try padded.write(to: root.appendingPathComponent("idle\(index).motion3.json"))
        }
        let laterURL = root.appendingPathComponent("later.motion3.json")
        try motion(value: 8).write(to: laterURL)
        try (padded + Data([32])).write(to: root.appendingPathComponent("oversized.motion3.json"))

        let character = try LiveCharacter(url: root)
        XCTAssertEqual(character.motions[.idle]?.count, 3)
        XCTAssertEqual(character.motions[.happy]?.count, 0)
        let later = try XCTUnwrap(character.motionLibrary.first { $0.name == "later" })
        XCTAssertNil(later.phase)
        XCTAssertNil(later.clip)
        XCTAssertEqual(angle(try character.loadMotion(later)), 8)
        let oversized = try XCTUnwrap(character.motionLibrary.first { $0.name == "oversized" })
        XCTAssertThrowsError(try character.loadMotion(oversized))

        let outside = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try motion(value: 14).write(to: outside)
        addTeardownBlock { try FileManager.default.removeItem(at: outside) }
        try FileManager.default.removeItem(at: laterURL)
        try FileManager.default.createSymbolicLink(at: laterURL, withDestinationURL: outside)
        XCTAssertThrowsError(try character.loadMotion(later))
    }

    @MainActor
    func testExpressionsAreIndexedAndOnlyTheSelectedSmileIsAutomatic() async throws {
        let root = try fixture(expressions: [
            ["Name": "Happy", "File": "happy.exp3.json"],
            ["Name": " manual.exp3.json ", "File": "manual.EXP3.JSON"],
            ["Name": "Smile", "File": "smile.exp3.json"],
            ["File": "foreign.exp3.json"],
            ["File": "corrupt.exp3.json"],
        ])
        try expression(value: 5).write(to: root.appendingPathComponent("happy.exp3.json"))
        try expression(value: -6).write(to: root.appendingPathComponent("manual.EXP3.JSON"))
        try expression(value: 9).write(to: root.appendingPathComponent("smile.exp3.json"))
        try expression(value: 1, parameter: "MissingParameter")
            .write(to: root.appendingPathComponent("foreign.exp3.json"))
        try Data("{}".utf8).write(to: root.appendingPathComponent("corrupt.exp3.json"))
        let character = try LiveCharacter(url: root)
        let entries = character.expressionLibrary
        XCTAssertEqual(entries.map(\.name), ["Happy", "manual", "Smile", "foreign", "corrupt"])
        XCTAssertEqual(entries.filter { $0.phase == .happy }.map(\.name), ["Smile"])
        XCTAssertEqual(angle(try XCTUnwrap(character.happyExpression)), 9)
        XCTAssertEqual(angle(try character.loadExpression(entries[0])), 5)
        XCTAssertEqual(angle(try character.loadExpression(entries[1])), -6)
        XCTAssertThrowsError(try character.loadExpression(entries[3]))
        XCTAssertThrowsError(try character.loadExpression(entries[4]))
    }

    @MainActor
    private func fixture(motions: [String: [[String: String]]] = [:],
                         expressions: [[String: String]] = []) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.copyItem(at: LiveCharacter.bundledURL, to: root)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let manifestURL = try LiveCharacter.manifest(at: root)
        var manifest = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        var files = try XCTUnwrap(manifest["FileReferences"] as? [String: Any])
        files["Motions"] = motions
        files["Expressions"] = expressions
        manifest["FileReferences"] = files
        try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL)
        return root
    }

    private func motion(value: Int, parameter: String = "ParamAngleX") throws -> Data {
        let payload: [String: Any] = [
            "Meta": ["Duration": 1],
            "Curves": [["Target": "Parameter", "Id": parameter, "Segments": [0, value]] as [String: Any]],
        ]
        return try JSONSerialization.data(withJSONObject: payload)
    }

    private func expression(value: Int, parameter: String = "ParamAngleX") throws -> Data {
        let payload = ["Parameters": [["Id": parameter, "Value": value, "Blend": "Overwrite"] as [String: Any]]]
        return try JSONSerialization.data(withJSONObject: payload)
    }

    private func angle(_ motion: MotionClip) -> Float {
        var parameters: [String: Float] = ["ParamAngleX": 0]
        motion.apply(at: 0.5, weight: 1, to: &parameters)
        return parameters["ParamAngleX", default: 0]
    }

    private func angle(_ expression: ExpressionClip) -> Float {
        var parameters: [String: Float] = ["ParamAngleX": 0]
        expression.apply(to: &parameters)
        return parameters["ParamAngleX", default: 0]
    }
}
