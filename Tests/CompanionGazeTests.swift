import XCTest
@testable import SuperGemDesktop

final class CompanionGazeTests: XCTestCase {
    // A tall character partly below the left-hand display.
    private let screen = CGRect(x: -1600, y: 180, width: 1600, height: 1000)
    private let frame = CGRect(x: -350, y: -100, width: 260, height: 800)
    private let eyes = CGPoint(x: -220, y: 550)

    func testMovingNearbyFollowsThenStationaryReturnsToIdleWithoutJump() {
        var gaze = CompanionGaze()
        func step(_ t: Double, _ point: CGPoint?) -> SIMD2<Float> {
            gaze.live(at: t, pointer: point, frame: frame, screen: screen, eyes: eyes, animateIdle: true)
        }
        let close = CGPoint(x: -60, y: 640)
        _ = step(0, .zero)
        let active = step(0.1, close)
        XCTAssertEqual(gaze.target, .cursor(close))
        XCTAssertGreaterThan(active.x, 0)
        XCTAssertGreaterThan(active.y, 0)
        XCTAssertEqual(step(1.9, close), active)
        let resting = step(2.2, close)
        guard case .screen = gaze.target else { return XCTFail("Stationary pointer still followed") }
        XCTAssertEqual(resting, active)
        let halfway = step(2.5, close)
        let settled = step(2.9, close)
        XCTAssertLessThan(halfway.x, active.x)
        XCTAssertGreaterThan(halfway.x, settled.x)
        XCTAssertLessThan(settled.x, 0)
        XCTAssertEqual(step(3.2, close), settled)
        XCTAssertEqual(step(3.3, eyes), .zero)
        XCTAssertEqual(gaze.target, .cursor(eyes))
        _ = step(3.4, CGPoint(x: -1500, y: 900))
        guard case .screen = gaze.target else { return XCTFail("Distant pointer still followed") }
    }

    func testIdleUsesThreeDisplayHeightsWithPausesAndNoImmediateRepeats() {
        let settings = CompanionGaze.Settings.current
        XCTAssertEqual(settings.targetHeightsFromTop, [0.4, 0.6, 0.8])
        XCTAssertGreaterThan(settings.transitionDuration, 0)
        XCTAssertGreaterThan(settings.minimumPause, settings.transitionDuration)
        XCTAssertGreaterThanOrEqual(settings.maximumPause, settings.minimumPause)
        var gaze = CompanionGaze()
        var previous: CGPoint?
        for i in 0..<18 {
            let t = (settings.maximumPause + settings.transitionDuration + 0.1) * Double(i)
            _ = gaze.live(at: t, pointer: CGPoint(x: -1400 + 2 * i, y: 450), frame: frame,
                          screen: screen, eyes: eyes, animateIdle: true)
            guard case .screen(let point) = gaze.target else { return XCTFail("Missing display target") }
            XCTAssertEqual(point.x, screen.midX)
            XCTAssertTrue([780, 580, 380].contains(point.y))
            XCTAssertNotEqual(previous, point)
            previous = point
            _ = gaze.live(at: t + settings.minimumPause, pointer: CGPoint(x: -1200, y: 200), frame: frame,
                          screen: screen, eyes: eyes, animateIdle: true)
            XCTAssertEqual(gaze.target, .screen(point))
        }
    }

    func testAnimationAndCursorSwitchesAreIndependentAndCloudNeverHoversAtScreenTargets() {
        let cloud = CGRect(x: -200, y: 400, width: 144, height: 144)
        let point = CGPoint(x: cloud.midX + 16, y: cloud.midY + 10)
        var gaze = CompanionGaze()
        _ = gaze.cloud(at: 0, pointer: .zero, frame: cloud, screen: screen, animateIdle: false)
        let close = gaze.cloud(at: 0.1, pointer: point, frame: cloud, screen: screen, animateIdle: false)
        XCTAssertGreaterThan(close.hover, 0.7)
        XCTAssertGreaterThan(close.x, 0)
        XCTAssertLessThan(close.y, 0)
        let still = gaze.cloud(at: 3, pointer: point, frame: cloud, screen: screen, animateIdle: false)
        XCTAssertEqual(still.hover, 0)
        XCTAssertEqual(gaze.target, .neutral)
        _ = gaze.cloud(at: 4, pointer: nil, frame: cloud, screen: screen, animateIdle: true)
        let idle = gaze.cloud(at: 5, pointer: nil, frame: cloud, screen: screen, animateIdle: true)
        XCTAssertLessThan(idle.x, 0)
        XCTAssertEqual(idle.hover, 0)
        guard case .screen(let target) = gaze.target else { return XCTFail("Missing cloud glance") }
        XCTAssertEqual(idle.y < 0, target.y > cloud.midY)
        let next = CGRect(x: 0, y: -100, width: 1200, height: 900)
        _ = gaze.cloud(at: 5.1, pointer: nil, frame: cloud.offsetBy(dx: 200, dy: 0), screen: next, animateIdle: true)
        guard case .screen(let moved) = gaze.target else { return XCTFail("Lost display") }
        XCTAssertEqual(moved.x, next.midX)
        XCTAssertEqual((screen.maxY - target.y) / screen.height, (next.maxY - moved.y) / next.height, accuracy: 1e-6)
    }

    func testCursorOverForeheadOfCroppedPortraitCanLiftTheEyes() {
        let frame = CGRect(x: -390, y: -184, width: 340, height: 616)
        let eyes = CGPoint(x: frame.midX, y: frame.maxY - 115)
        var gaze = CompanionGaze()
        func step(_ t: Double, dy: CGFloat) -> SIMD2<Float> {
            gaze.live(at: t, pointer: CGPoint(x: eyes.x, y: eyes.y + dy), frame: frame,
                      screen: screen, eyes: eyes, animateIdle: false)
        }
        _ = step(0, dy: 0)
        let above = step(0.1, dy: 90)
        XCTAssertGreaterThan(above.y, 0)
        XCTAssertEqual(above.x, 0)
        XCTAssertEqual(step(0.2, dy: 0), .zero)
        XCTAssertEqual(step(0.3, dy: -90).y, -above.y, accuracy: 0.001)
        XCTAssertEqual(step(2.4, dy: -90), .zero)
    }

    @MainActor func testLiveRigUsesActualEyePositionAndHoldsTheGaze() throws {
        let character = try LiveCharacter(url: LiveCharacter.bundledURL)
        let eye = character.scene.eyePosition(in: frame)
        XCTAssertTrue(frame.contains(eye))
        XCTAssertGreaterThan(eye.y, frame.midY + 0.15 * frame.height)
        var motion = LiveCharacterAnimation(character: character)
        let aim = SIMD2<Float>(-0.64, 0.31)
        for tick in 0..<150 {
            let pose = motion.parameters(delta: 1 / 30, phase: .idle, level: 0, cursor: aim, reduceMotion: false)
            if tick > 35 {
                XCTAssertEqual(try XCTUnwrap(pose["ParamEyeBallX"]), aim.x * 0.93, accuracy: 0.005)
                XCTAssertEqual(try XCTUnwrap(pose["ParamEyeBallY"]), aim.y * 0.93, accuracy: 0.005)
            }
        }
        var reduced = LiveCharacterAnimation(character: character)
        let still = reduced.parameters(delta: 1 / 30, phase: .idle, level: 0, cursor: aim, reduceMotion: true)
        XCTAssertEqual(still["ParamEyeBallX"], character.rig.defaults["ParamEyeBallX"])
        XCTAssertEqual(still["ParamEyeBallY"], character.rig.defaults["ParamEyeBallY"])
    }
}
