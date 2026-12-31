import AppKit
import Metal
import SwiftUI
import XCTest
@testable import NoikosDesktop

final class CompanionMotionTests: XCTestCase {
    @MainActor func testAnimationAndSpacePreferencesSurviveRelaunch() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        let model = DesktopCompanion(defaults: fixture.defaults)
        XCTAssertFalse(model.enabled)
        XCTAssertEqual(model.frameRate.rawValue, 30)
        XCTAssertTrue(model.followsPointer && model.animateIdle)
        XCTAssertTrue(model.spaceBehavior.contains(.fullScreenAuxiliary))
        model.animateIdle = false
        model.opacity = 0.65
        model.followsPointer = false
        model.showInFullScreen = false
        for rate in CompanionFrameRate.allCases {
            model.frameRate = rate
            let restored = DesktopCompanion(defaults: fixture.defaults)
            XCTAssertEqual(restored.frameRate, rate)
            XCTAssertEqual(restored.opacity, 0.65)
            XCTAssertEqual(1 / restored.frameRate.interval, Double(rate.rawValue), accuracy: 0.0001)
            XCTAssertFalse(restored.followsPointer || restored.animateIdle || restored.showInFullScreen)
            XCTAssertTrue(restored.spaceBehavior.contains(.fullScreenNone))
            XCTAssertFalse(restored.spaceBehavior.contains(.fullScreenAuxiliary))
        }
        fixture.defaults.set(-1, forKey: "companion.fps")
        XCTAssertEqual(DesktopCompanion(defaults: fixture.defaults).frameRate, .normal)
    }

    func testPhaseRetargetingKeepsBothPosesContinuous() {
        let motion = CatMotion()
        let interval = 1.0 / 24
        var last = motion.advance(time: 0, phase: .idle, level: 0, pointer: .neutral)
        for frame in 1...30 {
            let phase: CompanionPhase = frame <= 10 ? .attention : .ready
            let pose = motion.advance(time: Double(frame) * interval, phase: phase, level: 0, pointer: .neutral)
            XCTAssertLessThan(abs(pose.attention - last.attention), 0.16)
            XCTAssertLessThan(abs(pose.ready - last.ready), 0.16)
            if frame == 1 { XCTAssertGreaterThan(pose.attention, 0) }
            if frame == 11 {
                XCTAssertGreaterThan(pose.ready, 0)
                XCTAssertGreaterThan(pose.attention, 0.5)
            }
            last = pose
        }
        XCTAssertGreaterThan(last.ready, 0.99)
        XCTAssertLessThan(last.attention, 0.01)
    }

    func testPointerApproachAndReleaseOnSecondaryDisplay() {
        let frame = CGRect(x: -720, y: 40, width: 144, height: 144)
        let nearby = CompanionPointer(location: CGPoint(x: -510, y: 146), frame: frame)
        let close = CompanionPointer(location: CGPoint(x: -606, y: 144), frame: frame)
        let distant = CompanionPointer(location: CGPoint(x: -200, y: 144), frame: frame)
        XCTAssertGreaterThan(nearby.x, 0.25)
        XCTAssertGreaterThan(close.x, nearby.x)
        XCTAssertLessThan(close.y, 0)
        XCTAssertGreaterThan(close.hover, 0.6)
        XCTAssertEqual(distant.x, 0)
        XCTAssertEqual(distant.hover, 0)

        let motion = CatMotion()
        _ = motion.advance(time: 0, phase: .idle, level: 0, pointer: close)
        var pose = CatPose()
        for step in 1...18 {
            pose = motion.advance(time: Double(step) / 24, phase: .idle, level: 0, pointer: close)
        }
        let leaving = motion.advance(time: 19.0 / 24, phase: .idle, level: 0, pointer: distant)
        XCTAssertGreaterThan(leaving.pointer.x, pose.pointer.x * 0.75)
        XCTAssertLessThan(leaving.pointer.x, pose.pointer.x)
        let resumed = motion.advance(time: 300, phase: .idle, level: 0, pointer: distant)
        XCTAssertLessThanOrEqual(resumed.elapsed - leaving.elapsed, 0.067)
    }

    @MainActor
    func testCroppedCompanionRestoresOnNegativeDisplayWithCaptionsFullyVisible() throws {
        let screen = CGRect(x: -1280, y: -80, width: 1280, height: 720)
        let anchorBeyondEdge = CGPoint(x: -1310, y: -112)
        let frame = DesktopCompanion.frame(in: screen, anchor: anchorBeyondEdge, height: 144, aspect: 1)
        XCTAssertEqual(frame.midX, anchorBeyondEdge.x)
        XCTAssertEqual(frame.minY, anchorBeyondEdge.y)
        let placement = try XCTUnwrap(DesktopCompanion.placement(of: frame, on: screen))
        XCTAssertTrue(screen.contains(placement.anchor))
        XCTAssertEqual(DesktopCompanion.frame(in: screen, anchor: placement.anchor, height: 144,
                                               aspect: 1, offset: placement.offset), frame)
        let captions = CompanionSubtitles.Placement.fit(companion: frame, visible: screen, requiredHeight: 112)
        XCTAssertTrue(captions.above)
        XCTAssertTrue(screen.contains(captions.frame))
        XCTAssertEqual(captions.frame.minX + captions.anchorX, frame.intersection(screen).midX)
    }

    @MainActor func testTallCharacterCanLeaveOnlyHeadVisibleAndResize() throws {
        let screen = CGRect(x: 0, y: 0, width: 900, height: 620)
        let original = CGRect(x: 130, y: -680, width: 400, height: 800)
        let placement = try XCTUnwrap(DesktopCompanion.placement(of: original, on: screen))
        XCTAssertTrue(screen.contains(placement.anchor))
        for height in [800.0, 560, 330, 98] {
            let frame = DesktopCompanion.frame(in: screen, anchor: placement.anchor, height: height,
                                              aspect: 0.5, offset: placement.offset)
            XCTAssertTrue(frame.intersects(screen))
            if height == 800 { XCTAssertEqual(frame, original) }
            let caption = CompanionSubtitles.Placement.fit(companion: frame, visible: screen, requiredHeight: 120)
            XCTAssertTrue(screen.contains(caption.frame))
            XCTAssertGreaterThanOrEqual(caption.frame.minY, frame.maxY)
        }
        XCTAssertNil(DesktopCompanion.placement(of: original, on: screen.offsetBy(dx: 1000, dy: 0)))
    }

    @MainActor func testPanelKeepsDraggedPositionThroughHidingRelaunchAndReset() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main)
        let data = try ChatFixture()
        defer { data.close() }
        func panel() throws -> NSPanel {
            try XCTUnwrap(NSApp.windows.compactMap { $0 as? NSPanel }.first {
                $0.isVisible && $0.accessibilityLabel() == "Персонаж Noikos"
            })
        }
        let origin = CGPoint(x: screen.frame.midX.rounded() - 210, y: screen.frame.minY - 190)
        let first = DesktopCompanion(defaults: data.defaults)
        first.height = 420
        first.opacity = 0
        first.enabled = true
        defer { first.dismiss() }
        first.drag(to: origin)
        first.moved()
        XCTAssertEqual(try panel().frame.origin, origin)
        first.dismiss()

        let restored = DesktopCompanion(defaults: data.defaults)
        restored.opacity = 0
        restored.restore()
        defer { restored.dismiss() }
        XCTAssertEqual(try panel().frame.origin, origin)
        try panel().orderOut(nil)
        restored.resetPosition()
        XCTAssertTrue(screen.visibleFrame.contains(try panel().frame))
        XCTAssertNil(data.defaults.object(forKey: "companion.positionOffset"))
    }

    @MainActor func testCatCoatAndTransparentCornersAtBothDisplayScales() throws {
        let coat = try XCTUnwrap(NoikosCat.coat)
        XCTAssertEqual(coat.width, 1254)
        XCTAssertEqual(coat.height, 1254)
        for side in [64.0, 98.0, 800.0] {
            for scale in [1.0, 2.0] {
                let region = CompanionHitRegion()
                let view = NoikosCat(phase: .idle, animateIdle: false, hitRegion: region)
                    .frame(width: side, height: side)
                let renderer = ImageRenderer(content: view)
                renderer.scale = scale
                let bitmap = try XCTUnwrap(renderer.cgImage)
                XCTAssertEqual(bitmap.width, Int(side * scale))
                XCTAssertEqual(bitmap.height, Int(side * scale))
                XCTAssertTrue(region.contains(CGPoint(x: 0.5, y: 0.5)))
                XCTAssertFalse(region.contains(CGPoint(x: 0.22, y: 0.18)))
                XCTAssertFalse(region.contains(CGPoint(x: 0.04, y: 0.04)))
                XCTAssertFalse(region.contains(CGPoint(x: 0.96, y: 0.96)))
            }
        }
    }

    @MainActor func testCatPupilsStayLargeAndMatchedThroughReactions() throws {
        let cat = NoikosCat(phase: .idle)
        func diameter(_ response: Double) throws -> Int {
            var pose = CatPose()
            pose.gesture.pupil = response
            let frame = cat.portrait(pose: pose).frame(width: 640, height: 640)
            let pixels = NSBitmapImageRep(cgImage: try XCTUnwrap(ImageRenderer(content: frame).cgImage))
            // Count dark pixels through the middle of each open eye, inside the sclera.
            let diameters = try [266, 366].map { center in
                try (center - 30...center + 30).filter { x in
                    let color = try XCTUnwrap(pixels.colorAt(x: x, y: 351)?.usingColorSpace(.sRGB))
                    return color.redComponent < 0.5
                }.count
            }
            XCTAssertEqual(diameters[0], diameters[1], accuracy: 1)
            return diameters[0]
        }
        let widths = try [-0.1, 0, 0.33, 0.8].map(diameter)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(widths.min()), 47)
        XCTAssertLessThanOrEqual(try XCTUnwrap(widths.max()), 51)
        XCTAssertEqual(try diameter(-1), 41, accuracy: 1)
    }

    @MainActor func testMovingTuftChangesHitMaskWithoutMovingFace() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal unavailable") }
        let region = CompanionHitRegion()
        let cat = NoikosCat(phase: .idle, hitRegion: region)
        func tip(_ breeze: CGPoint) throws -> CGFloat {
            var pose = CatPose()
            pose.gesture.breeze = breeze
            let frame = cat.portrait(pose: pose).frame(width: 400, height: 400)
            XCTAssertNotNil(ImageRenderer(content: frame).cgImage)
            XCTAssertTrue(region.contains(CGPoint(x: 0.5, y: 0.55)))
            XCTAssertFalse(region.contains(CGPoint(x: 0.04, y: 0.04)))
            // Only the tallest lock crosses this row.
            let hair = (180...235).filter { region.contains(CGPoint(x: Double($0) / 400, y: 0.063)) }
            return CGFloat(try XCTUnwrap(hair.first) + XCTUnwrap(hair.last)) / 2
        }
        let motion = CatMotion()
        let breeze = (0...60).map { frame in
            motion.advance(time: Double(frame) / 30, phase: .idle, level: 0, pointer: .neutral).gesture.breeze
        }
        let left = try tip(XCTUnwrap(breeze.min { $0.x < $1.x }))
        let right = try tip(XCTUnwrap(breeze.max { $0.x < $1.x }))
        // The lock alone should travel at least five points at the default 98 pt size.
        XCTAssertGreaterThan((right - left) * 98 / 400, 5)
    }

    @MainActor func testCatHitMaskMovesWithRenderedPose() throws {
        let size = 184.0
        let region = CompanionHitRegion()
        let cloud = NoikosCat(phase: .idle, hitRegion: region)
        func render(_ pose: CatPose) throws -> Set<Int> {
            let frame = cloud.portrait(pose: pose).frame(width: size, height: size)
            XCTAssertNotNil(ImageRenderer(content: frame).cgImage)
            let points = stride(from: 4, to: Int(size), by: 4).flatMap { x in
                stride(from: 4, to: Int(size), by: 4).map { y in (x, y) }
            }
            return Set(points.compactMap { x, y in
                region.contains(CGPoint(x: Double(x) / size, y: Double(y) / size)) ? x * Int(size) + y : nil
            })
        }
        let resting = try render(CatPose(phase: .idle))
        let motion = CatMotion()
        var dancing = CatPose()
        for frame in 0...16 {
            dancing = motion.advance(time: Double(frame) / 30, phase: .dance, level: 0, pointer: .neutral)
        }
        let moving = try render(dancing)
        XCTAssertTrue(resting.contains(92 * Int(size) + 92))
        XCTAssertTrue(moving.contains(92 * Int(size) + 92))
        XCTAssertFalse(resting.subtracting(moving).isEmpty)
        XCTAssertFalse(moving.subtracting(resting).isEmpty)
    }

    func testRepeatedCatClicksCrouchJumpAndLandAtEveryFrameRate() {
        for rate in CompanionFrameRate.allCases {
            let motion = CatMotion()
            var time = 0.0
            var tilts = [Double]()
            for revision: UInt64 in [1, 2] {
                var samples = [CatGesture]()
                var pointer = CompanionPointer()
                pointer.hover = revision == 2 ? 1 : 0
                for _ in 0..<rate.rawValue {
                    let pose = motion.advance(time: time, phase: .happy, level: 0, pointer: pointer,
                                              animateIdle: false, clicked: true, revision: revision)
                    samples.append(pose.gesture)
                    time += rate.interval
                }
                let peak = samples.indices.max { samples[$0].lift < samples[$1].lift }!
                XCTAssertGreaterThan(samples[peak].lift, 35)
                XCTAssertLessThan(samples[peak].compression, 0)
                XCTAssertLessThan(samples[peak].pupil, -0.7)
                XCTAssertGreaterThan(samples[Int(0.55 * Double(rate.rawValue))].pupil, -0.1)
                XCTAssertTrue(samples.contains { abs($0.followThrough.y) > 5 })
                XCTAssertGreaterThan(samples[..<peak].map(\.compression).max() ?? 0, 0.08)
                XCTAssertGreaterThan(samples[peak...].map(\.compression).max() ?? 0, 0.06)
                XCTAssertLessThan(abs(samples.last!.lift), 1)
                tilts.append(samples.last!.tilt)
            }
            XCTAssertLessThan(tilts[0] * tilts[1], 0)
        }
    }

    func testCatRepeatsShortGesturesAndKeepsDancingBetweenCycles() {
        for phase in [CompanionPhase.happy, .dance] {
            let motion = CatMotion()
            let poses = (0...460).map { frame in
                motion.advance(time: Double(frame) / 60, phase: phase, level: 0, pointer: .neutral,
                               animateIdle: false, loopDuration: 3)
            }
            for start in [0, 180, 360] {
                let cycle = poses[start..<(start + 90)]
                XCTAssertGreaterThan(cycle.map(\.gesture.lift).max() ?? 0, 15)
                if phase == .dance {
                    XCTAssertGreaterThan(cycle.map(\.gesture.lean).max() ?? 0, 20)
                    XCTAssertLessThan(cycle.map(\.gesture.lean).min() ?? 0, -20)
                }
            }
        }
    }

    func testCatOnlyFidgetsWhenEnabledAndStillFollowsThePointer() {
        let motion = CatMotion()
        var flick = 0.0, breeze = 0.0
        for frame in 0...60 {
            let pose = motion.advance(time: Double(frame) / 30, phase: .idle, level: 0, pointer: .neutral)
            flick = max(flick, abs(pose.gesture.ear))
            breeze = max(breeze, abs(pose.gesture.breeze.x))
        }
        XCTAssertGreaterThan(flick, 10)
        XCTAssertGreaterThan(breeze, 10)
        motion.reset()
        for frame in 0...180 {
            let pose = motion.advance(time: Double(frame) / 30, phase: .idle, level: 0,
                                      pointer: .neutral, animateIdle: false)
            XCTAssertEqual(pose.gesture.ear, 0)
            XCTAssertEqual(pose.gesture.compression, 0)
            XCTAssertEqual(pose.gesture.breeze, .zero)
            XCTAssertEqual(pose.gesture.followThrough, .zero)
            XCTAssertEqual(pose.eyeOpening, 1)
        }
        var pointer = CompanionPointer()
        pointer.hover = 1
        pointer.x = 0.6
        var pose = CatPose()
        for frame in 181...204 {
            pose = motion.advance(time: Double(frame) / 30, phase: .idle, level: 0,
                                  pointer: pointer, animateIdle: false)
        }
        XCTAssertGreaterThan(pose.gesture.lean, 20)
        XCTAssertGreaterThan(pose.gesture.pupil, 0.25)
        XCTAssertGreaterThan(pose.gesture.tilt, 5)
    }

    func testCatSettlesAfterDropAndKeepsReactingToSpeech() {
        let motion = CatMotion()
        var landing = 0.0
        var pose = CatPose()
        for frame in 0...60 {
            pose = motion.advance(time: Double(frame) / 30, phase: .idle, level: 0, pointer: .neutral,
                                  animateIdle: false, dragging: frame < 24)
            if frame >= 24 { landing = max(landing, pose.gesture.compression) }
        }
        XCTAssertGreaterThan(landing, 0.08)
        XCTAssertEqual(pose.gesture.compression, 0, accuracy: 0.001)
        for frame in 61...90 {
            pose = motion.advance(time: Double(frame) / 30, phase: .sad, level: 0.85,
                                  pointer: .neutral, speechActive: true)
        }
        XCTAssertGreaterThan(pose.gesture.lift, 15)
        XCTAssertGreaterThan(pose.gesture.compression, 0.06)
    }

    func testCatBlinkClosesHoldsAndReleasesWithoutSquashingTheEye() {
        XCTAssertEqual(NoikosBlink.opening(0), 1)
        XCTAssertEqual(NoikosBlink.opening(0.044), 0.5, accuracy: 1e-8)
        XCTAssertEqual(NoikosBlink.opening(0.088), 0, accuracy: 1e-8)
        XCTAssertEqual(NoikosBlink.opening(0.105), 0)
        XCTAssertEqual(NoikosBlink.opening(0.120), 0, accuracy: 1e-8)
        XCTAssertEqual(NoikosBlink.opening(0.192), 0.6875, accuracy: 1e-8)
        XCTAssertEqual(NoikosBlink.opening(0.264), 1, accuracy: 1e-8)
    }

    func testCatGazeCentersOnEyesInAppKitCoordinates() {
        let frame = CGRect(x: -512, y: 190, width: 64, height: 64)
        let eyes = CGPoint(x: frame.minX + frame.width * 0.493, y: frame.maxY - frame.height * 0.553)
        let neutral = CompanionPointer(location: eyes, frame: frame)
        XCTAssertEqual(neutral.x, 0, accuracy: 1e-8)
        XCTAssertEqual(neutral.y, 0, accuracy: 1e-8)
        let other = CompanionPointer(location: CGPoint(x: eyes.x + 12, y: eyes.y + 16), frame: frame)
        let travel = tanh(20 / (frame.width * 0.46 + 12))
        XCTAssertEqual(other.x, 0.6 * travel, accuracy: 1e-8)
        XCTAssertEqual(other.y, -0.8 * travel, accuracy: 1e-8)
    }

    @MainActor func testSpriteAlphaRespectsTransparentPixelsAndImageOrigin() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 10, height: 10, bitsPerComponent: 8, bytesPerRow: 40,
                                               space: CGColorSpaceCreateDeviceRGB(),
                                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.fill(CGRect(x: 0, y: 5, width: 5, height: 5))
        let image = try XCTUnwrap(context.makeImage())
        let frame = CGRect(x: 20, y: 10, width: 100, height: 100)
        XCTAssertTrue(CompanionHitRegion.covers(CGPoint(x: 30, y: 20), in: frame, image: image))
        for point in [CGPoint(x: 40, y: 100), CGPoint(x: 90, y: 25), CGPoint(x: 10, y: 20)] {
            XCTAssertFalse(CompanionHitRegion.covers(point, in: frame, image: image))
        }
    }

    func testSubtitleKeepsRequestedHeightAndDoesNotFlipNearThreshold() {
        let shortScreen = CGRect(x: 0, y: 0, width: 440, height: 360)
        let tallCompanion = CGRect(x: 100, y: 28, width: 240, height: 300)
        let constrained = CompanionSubtitles.Placement.fit(companion: tallCompanion, visible: shortScreen, requiredHeight: 112)
        XCTAssertTrue(shortScreen.contains(constrained.frame))
        XCTAssertEqual(constrained.frame.height, 112)

        let screen = CGRect(x: 0, y: 0, width: 600, height: 520)
        let topThreshold = CGRect(x: 100, y: 252, width: 144, height: 144)
        XCTAssertTrue(CompanionSubtitles.Placement.fit(companion: topThreshold, visible: screen, requiredHeight: 112).above)
        XCTAssertFalse(CompanionSubtitles.Placement.fit(companion: topThreshold, visible: screen, requiredHeight: 112, wasAbove: false).above)
        let movedDown = topThreshold.offsetBy(dx: 0, dy: -16)
        XCTAssertTrue(CompanionSubtitles.Placement.fit(companion: movedDown, visible: screen, requiredHeight: 112, wasAbove: false).above)
    }

    @MainActor
    func testMeasuredMultilineCaptionFitsNarrowDisplayWithLargeCompanion() async {
        let screen = CGRect(x: -380, y: 120, width: 380, height: 620)
        let model = CGRect(x: screen.minX, y: screen.minY + 60, width: 320, height: 560)
        let content = CompanionSubtitleView()
        content.setText(String(repeating: "Длинная фраза для проверки субтитров. ", count: 14), reply: true)
        let width = CompanionSubtitles.Placement.captionWidth(in: screen)
        let height = content.requiredHeight(for: width)
        XCTAssertGreaterThan(height, 112)
        XCTAssertLessThan(height, screen.height - 12)
        let placement = CompanionSubtitles.Placement.fit(companion: model, visible: screen, requiredHeight: height)
        XCTAssertEqual(placement.frame.height, height)
        XCTAssertTrue(screen.contains(placement.frame))
    }

    func testCaptionMovesBesideLargeCompanionWhenNeitherVerticalEdgeHasRoom() {
        let screen = CGRect(x: -1200, y: -200, width: 1200, height: 620)
        let model = CGRect(x: -1050, y: -170, width: 300, height: 560)
        let caption = CompanionSubtitles.Placement.fit(companion: model, visible: screen, requiredHeight: 160)
        XCTAssertTrue(screen.contains(caption.frame))
        XCTAssertFalse(model.intersects(caption.frame))
        XCTAssertGreaterThan(caption.frame.minX, model.maxX)
    }
}

#if NOIKOS_INTEGRATION
final class CompanionPanelTests: XCTestCase {
    override func setUpWithError() throws {
        guard ProcessInfo.processInfo.environment["NOIKOS_TEST_PANEL"] == "1" else {
            throw NoikosError("Set NOIKOS_TEST_PANEL=1 to check mouse routing and capture the test panel.")
        }
    }

    @MainActor func testPanelRoutesTransparentAreasAndKeepsPressAcrossPoseChanges() async throws {
        _ = NSApplication.shared
        let data = try ChatFixture()
        defer { data.close() }
        let model = DesktopCompanion(defaults: data.defaults)
        defer { model.dismiss() }
        model.opacity = 0.02
        model.animateIdle = false
        model.followsPointer = false
        model.enabled = true
        let panel = try XCTUnwrap(NSApp.windows.compactMap { $0 as? CompanionPanel }.first(where: \.isVisible))
        let host = try XCTUnwrap(panel.contentView)
        func check(_ unit: CGPoint, hits: Bool) async throws {
            let point = CGPoint(x: panel.frame.minX + unit.x * panel.frame.width,
                                y: panel.frame.maxY - unit.y * panel.frame.height)
            try await data.wait(seconds: 2) {
                panel.routeMouse(at: point)
                let target = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
                return panel.ignoresMouseEvents != hits && (target == panel.windowNumber) == hits
            }
        }
        func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: host.bounds.midX, y: host.bounds.midY),
                                            modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                                            context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        let corner = CGPoint(x: 0.05, y: 0.05), center = CGPoint(x: 0.5, y: 0.45)
        for id in [DesktopCompanion.cloud, DesktopCompanion.arch] {
            if model.selection != id { model.select(id) }
            XCTAssertEqual(model.selection, id)
            try await check(corner, hits: false)
            try await check(center, hits: true)
            host.mouseDown(with: try mouse(.leftMouseDown))
            panel.routeMouse(at: panel.frame.origin)
            XCTAssertFalse(panel.ignoresMouseEvents)
            host.mouseUp(with: try mouse(.leftMouseUp))
            XCTAssertEqual(model.event, .click)
            model.clickThrough = true
            try await check(center, hits: false)
            model.clickThrough = false
            try await check(corner, hits: false)
            try await check(center, hits: true)
        }

        // Change renderer in the same window. A late Metal frame must not
        // fill a transparent hole in the middle of a sprite.
        let manifest = data.root.appending(path: "pet.json")
        let spec = #"{"petManifestVersion":2,"renderer":"frames2d","frames2d":{"phases":{"idle":"idle"},"tracks":{"idle":{}}}}"#
        try Data(spec.utf8).write(to: manifest)
        try FileManager.default.createDirectory(at: data.root.appending(path: "idle"), withIntermediateDirectories: false)
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 100, height: 100, bitsPerComponent: 8, bytesPerRow: 400,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        canvas.fill(CGRect(x: 10, y: 10, width: 80, height: 80))
        canvas.clear(CGRect(x: 30, y: 30, width: 40, height: 40))
        let frame = NSBitmapImageRep(cgImage: try XCTUnwrap(canvas.makeImage()))
        try XCTUnwrap(frame.representation(using: .png, properties: [:])).write(to: data.root.appending(path: "idle/a.png"))
        model.select(manifest.path)
        XCTAssertNotNil(model.sprite)
        try await check(center, hits: false)
        try await check(CGPoint(x: 0.25, y: 0.5), hits: true)
        try await check(corner, hits: false)
    }

    @MainActor func testLivePanelPresentsPixelsOnRestoreAndReshow() async throws {
        _ = NSApplication.shared
        let data = try ChatFixture()
        defer { data.close() }
        data.defaults.set(DesktopCompanion.arch, forKey: "companion.selection")
        data.defaults.set(800, forKey: "companion.height.live")
        data.defaults.set(true, forKey: "companion.enabled")
        let model = DesktopCompanion(defaults: data.defaults)
        defer { model.dismiss() }
        model.clickThrough = true
        model.frameRate = .film
        model.opacity = 0.005 // Leave one alpha step for the compositor without flashing the window.

        // A visible panel and successful Metal commands alone can still produce a blank window.
        func checkImage() async throws {
            try await Task.sleep(for: .milliseconds(500))
            let panel = try XCTUnwrap(NSApp.windows.first {
                $0.isVisible && $0.accessibilityLabel() == "Персонаж Noikos"
            })
            XCTAssertEqual(panel.frame.height, 800)
            XCTAssertNotNil(model.character)
            let file = data.root.appending(path: UUID().uuidString + ".png")
            let capture = Process()
            capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            capture.arguments = ["-x", "-o", "-l\(panel.windowNumber)", file.path]
            try capture.run()
            capture.waitUntilExit()
            XCTAssertEqual(capture.terminationStatus, 0)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: file)))
            var visible = 0
            for y in 0..<100 {
                for x in 0..<40 {
                    let color = bitmap.colorAt(x: x * bitmap.pixelsWide / 40, y: y * bitmap.pixelsHigh / 100)
                    if let color, color.alphaComponent > 0 { visible += 1 }
                }
            }
            XCTAssertGreaterThan(visible, 400)
            XCTAssertLessThan(visible, 3000)
        }
        model.restore()
        try await checkImage()
        model.enabled = false
        model.enabled = true
        try await checkImage()
        model.resetPosition()
        try await checkImage()
    }
}
#endif
