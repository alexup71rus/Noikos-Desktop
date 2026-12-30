import AppKit
import SwiftUI
import XCTest
@testable import SuperGemDesktop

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
        let motion = GemCloudMotion()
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
        let nearby = CloudPointer(location: CGPoint(x: -510, y: 146), frame: frame)
        let close = CloudPointer(location: CGPoint(x: -606, y: 144), frame: frame)
        let distant = CloudPointer(location: CGPoint(x: -200, y: 144), frame: frame)
        XCTAssertGreaterThan(nearby.x, 0.25)
        XCTAssertGreaterThan(close.x, nearby.x)
        XCTAssertLessThan(close.y, 0)
        XCTAssertGreaterThan(close.hover, 0.6)
        XCTAssertEqual(distant.x, 0)
        XCTAssertEqual(distant.hover, 0)

        let motion = GemCloudMotion()
        _ = motion.advance(time: 0, phase: .idle, level: 0, pointer: close)
        var pose = CloudPose()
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
                $0.isVisible && $0.accessibilityLabel() == "Персонаж SuperGem"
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

    @MainActor func testCloudKeepsTransparentCornersClickThroughAndJewelClickable() throws {
        let coat = try XCTUnwrap(GemCloud.coat)
        let frame = CGRect(x: 0, y: 0, width: 184, height: 184)
        let jewel = CGPoint(x: 41, y: 33)
        XCTAssertFalse(CompanionHitRegion.covers(jewel, in: frame, image: coat))
        for side in [64.0, 98.0, 800.0] {
            let region = CompanionHitRegion()
            let view = GemCloud(phase: .idle, animateIdle: false, hitRegion: region)
                .frame(width: side, height: side)
            XCTAssertNotNil(ImageRenderer(content: view).cgImage)
            XCTAssertTrue(region.contains(CGPoint(x: 0.5, y: 0.5)))
            XCTAssertTrue(region.contains(CGPoint(x: jewel.x / frame.width, y: jewel.y / frame.height)))
            XCTAssertFalse(region.contains(CGPoint(x: 0.04, y: 0.04)))
            XCTAssertFalse(region.contains(CGPoint(x: 0.96, y: 0.96)))
        }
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

#if SUPERGEM_INTEGRATION
final class CompanionPanelTests: XCTestCase {
    override func setUpWithError() throws {
        guard ProcessInfo.processInfo.environment["SUPERGEM_TEST_PANEL"] == "1" else {
            throw SuperGemError("Set SUPERGEM_TEST_PANEL=1 to check mouse routing and capture the test panel.")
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
                $0.isVisible && $0.accessibilityLabel() == "Персонаж SuperGem"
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
