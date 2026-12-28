import XCTest
@testable import SuperGemDesktop

final class CompanionEventTests: XCTestCase {
    func testVariationAvoidsConsecutiveRepeatsAndSurvivesResizing() {
        var choice = CompanionVariation()
        var last: Int?
        for count in [1, 2, 8, 3, 1, 4] {
            for _ in 0..<120 {
                let index = choice.next(count: count)
                XCTAssertTrue((0..<count).contains(index))
                if count > 1 { XCTAssertNotEqual(index, last) }
                last = index
            }
        }
    }

    @MainActor
    func testUserChoicesStayWithTheirModelAndResetPerModel() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let app = DesktopCompanion(defaults: data.defaults)
        let cloud = DesktopCompanion.cloud
        let arch = DesktopCompanion.arch
        let smile = CompanionAnimation.reaction(.happy)
        let think = CompanionAnimation.reaction(.thinking)
        var bindings = app.bindings(for: cloud)
        XCTAssertEqual(bindings[smile], [.happy, .click, .joy])
        bindings[smile] = [.happy]
        bindings[think] = [.click, .listening]
        try app.setBindings(bindings, for: cloud, model: .cloud)
        app.react()
        XCTAssertEqual(app.visualPhase, .thinking)
        XCTAssertEqual(app.event, .click)
        let revision = app.eventRevision
        app.react()
        XCTAssertGreaterThan(app.eventRevision, revision)
        app.react(to: .happy)
        XCTAssertEqual(app.visualPhase, .happy)
        let model = try app.previewModel(arch)
        let items = model.animationSections.flatMap(\.rows)
        let expression = try XCTUnwrap(items.first { if case .expression = $0 { return true }; return false })
        let motion = try XCTUnwrap(items.first { if case .motion = $0 { return true }; return false })
        var other = app.bindings(for: arch)
        other[expression] = [.speaking, .click]
        other[motion] = []
        try app.setBindings(other, for: arch, model: model)
        XCTAssertEqual(app.selection, cloud)
        XCTAssertEqual(app.event, .happy)
        app.select(arch)
        XCTAssertNotNil(app.character?.expressionChoices(for: .speaking))
        XCTAssertNil(app.character?.motionChoices(for: .click))
        app.select(cloud)
        app.react()
        XCTAssertEqual(app.visualPhase, .thinking)
        XCTAssertEqual(app.bindings(for: arch), other)
        let reopened = DesktopCompanion(defaults: data.defaults)
        XCTAssertEqual(reopened.bindings(for: cloud), bindings)
        reopened.react()
        XCTAssertEqual(reopened.visualPhase, .thinking)
        reopened.select(arch)
        let character = try XCTUnwrap(reopened.character)
        XCTAssertNotNil(character.expressionChoices(for: .speaking))
        XCTAssertNotNil(character.expressionChoices(for: .click))
        XCTAssertNil(character.motionChoices(for: .click))
        XCTAssertEqual(reopened.bindings(for: arch)[motion], [])
        try reopened.setBindings(CompanionBindings(), for: arch, model: .live(character))
        XCTAssertNil(character.expressionChoices(for: .speaking))
        XCTAssertNotNil(character.motionChoices(for: .click))
        XCTAssertEqual(reopened.bindings(for: cloud), bindings)
        XCTAssertTrue(reopened.bindings(for: arch).changes.isEmpty)
    }

    @MainActor
    func testClickIsIndependentOfAudioLevelAndRandomizesOncePerActivation() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let companion = DesktopCompanion(defaults: data.defaults)
        var bindings = CompanionBindings()
        bindings[.reaction(.thinking)] = [.click]
        try companion.setBindings(bindings, for: companion.selection, model: .cloud)
        companion.update(.speaking, level: 0.3)
        companion.react()
        let first = companion.visualPhase
        let revision = companion.eventRevision
        for level in [0.2, 0.1, 0.9] {
            companion.update(.speaking, level: level)
            XCTAssertEqual(companion.visualPhase, first)
            XCTAssertEqual(companion.eventRevision, revision)
            XCTAssertEqual(companion.level, level)
        }
        companion.react()
        XCTAssertNotEqual(companion.visualPhase, first)
        XCTAssertEqual(companion.phase, .speaking)
        companion.update(.listening)
        XCTAssertEqual(companion.event, .listening)
        XCTAssertEqual(companion.visualPhase, .listening)
    }
}
