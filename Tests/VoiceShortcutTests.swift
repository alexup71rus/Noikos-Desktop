import XCTest
import AppKit
@testable import SuperGemDesktop

final class VoiceShortcutTests: XCTestCase {
    func testFreshOptionOnlyAndNoRepeatedStarts() {
        var hold = OptionHold()
        func input(_ time: Double, _ flags: CGEventFlags, activity: UInt32 = 0) -> OptionHold.Action? {
            hold.update(.init(time: time, flags: flags, activity: activity))
        }
        XCTAssertNil(input(0, .maskAlternate))
        XCTAssertNil(input(0.3, .maskAlternate))
        XCTAssertNil(input(0.4, []))
        XCTAssertNil(input(1, .maskAlternate))
        XCTAssertNil(input(1.13, []))
        XCTAssertNil(input(2, [.maskAlternate, .maskCommand]))
        XCTAssertNil(input(2.2, .maskAlternate))
        XCTAssertNil(input(2.5, []))
        XCTAssertNil(input(3, .maskAlternate))
        XCTAssertNil(input(3.1, .maskAlternate, activity: 1))
        XCTAssertNil(input(3.5, .maskAlternate, activity: 1))
        XCTAssertNil(input(4, [], activity: 1))
        XCTAssertNil(input(4.1, .maskAlternate, activity: 1))
        XCTAssertEqual(input(4.3, .maskAlternate, activity: 1), .start)
        XCTAssertNil(input(5, .maskAlternate, activity: 1))
        XCTAssertEqual(input(5.1, [], activity: 1), .send)
        XCTAssertNil(input(5.2, [], activity: 1))
    }

    func testActivityBeforeOrAtReleaseDiscardsAudio() {
        for sample in [
            OptionHold.Sample(time: 1.5, flags: [], activity: 1),
            .init(time: 1.5, flags: [.maskAlternate, .maskShift], activity: 0),
            .init(time: 1.5, flags: .maskAlternate, activity: 0, buttonDown: true)
        ] {
            var hold = OptionHold()
            XCTAssertNil(hold.update(.init(time: 0, flags: [], activity: 0)))
            XCTAssertNil(hold.update(.init(time: 1, flags: .maskAlternate, activity: 0)))
            XCTAssertEqual(hold.update(.init(time: 1.3, flags: .maskAlternate, activity: 0)), .start)
            XCTAssertEqual(hold.update(sample), .cancel)
            XCTAssertNil(hold.update(.init(time: 1.8, flags: [], activity: sample.activity)))
        }
    }

    func testOnlyAnUpwardDragLocks() {
        let drag = VoiceDrag(origin: .init(x: 15, y: 67))
        XCTAssertFalse(drag.locks(at: .init(x: 12, y: 63)))
        XCTAssertFalse(drag.locks(at: .init(x: 12, y: 89)))
        XCTAssertFalse(drag.locks(at: .init(x: -70, y: 120)))
        XCTAssertFalse(drag.locks(at: .init(x: 90, y: 120)))
        XCTAssertTrue(drag.locks(at: .init(x: 20, y: 125)))
    }

    @MainActor func testPreferencesPreserveDisabledAndCustomCombinations() throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        let defaults = fixture.defaults
        defaults.set([49, 2048], forKey: "voiceShortcut.combination")
        XCTAssertEqual(VoiceShortcut(defaults: defaults).label, "⌥Пробел")
        let changed = VoiceShortcut(defaults: defaults)
        changed.disable()
        XCTAssertFalse(VoiceShortcut(defaults: defaults).isEnabled)
        changed.restoreDefault()
        XCTAssertEqual(VoiceShortcut(defaults: defaults).label, "⌥ Option")
        XCTAssertNil(defaults.object(forKey: "voiceShortcut.combination"))
    }
}
