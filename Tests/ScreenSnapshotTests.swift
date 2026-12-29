import CoreGraphics
import XCTest
@testable import SuperGemDesktop

@MainActor
final class ScreenSnapshotTests: XCTestCase {
    private let app: pid_t = 42
    private let display = CGRect(x: 0, y: 0, width: 1440, height: 900)

    func testDisplayFollowsPointerAcrossMixedLayoutsWithoutFallingBackToPrimary() {
        let screens: [(CGDirectDisplayID, CGRect)] = [
            (1, display), (2, CGRect(x: -1600, y: -300, width: 1600, height: 900)),
            (3, CGRect(x: 0, y: 900, width: 1200, height: 800))
        ]
        XCTAssertEqual(ScreenSnapshot.displayID(at: CGPoint(x: -1, y: 0), screens: screens), 2)
        XCTAssertEqual(ScreenSnapshot.displayID(at: CGPoint(x: 0, y: 0), screens: screens), 1)
        XCTAssertEqual(ScreenSnapshot.displayID(at: CGPoint(x: 20, y: 900), screens: screens), 3)
        XCTAssertNil(ScreenSnapshot.displayID(at: CGPoint(x: -200, y: 800), screens: screens))
        XCTAssertEqual(ScreenSnapshot.displayID(at: CGPoint(x: 12, y: 900), screens: [(1, display)]), 1)
        XCTAssertEqual(ScreenSnapshot.displayID(at: CGPoint(x: 1440, y: 250), screens: screens), 1)
        XCTAssertNil(ScreenSnapshot.displayID(at: CGPoint(x: 1440.1, y: 250), screens: screens))
    }

    func testUsesFirstVisibleNormalWindowOwnedByForegroundApplication() {
        let windows = [window(1, owner: 23), window(2, layer: 3), window(3, alpha: 0), window(4), window(5)]

        XCTAssertEqual(ScreenSnapshot.frontWindowID(windows, processID: app, awakeDisplays: [display]), 4)
        XCTAssertNil(ScreenSnapshot.frontWindowID(windows, processID: 99, awakeDisplays: [display]))
    }

    func testProtectedForegroundWindowDoesNotFallBackToAnotherWindow() {
        let windows = [window(1, sharing: .none), window(2)]

        XCTAssertNil(ScreenSnapshot.frontWindowID(windows, processID: app, awakeDisplays: [display]))
    }

    func testForegroundWindowMustIntersectAnAwakeDisplay() {
        let bounds = CGRect(x: 1600, y: 100, width: 300, height: 200)
        let windows = [window(1, bounds: bounds), window(2)]
        let secondDisplay = CGRect(x: 1440, y: 0, width: 1440, height: 900)

        XCTAssertNil(ScreenSnapshot.frontWindowID(windows, processID: app, awakeDisplays: []))
        XCTAssertNil(ScreenSnapshot.frontWindowID(windows, processID: app, awakeDisplays: [display]))
        XCTAssertEqual(ScreenSnapshot.frontWindowID(windows, processID: app, awakeDisplays: [display, secondDisplay]), 1)
    }

    func testDisplayMetadataUsesOnlyWindowsIncludedInTheCapturedDisplay() {
        let secondDisplay = CGRect(x: -1280, y: -300, width: 1280, height: 800)
        let secondWindow = CGRect(x: -1280, y: -250, width: 350, height: 200)
        let seam = CGRect(x: 0, y: -200, width: 300, height: 200)
        let windows = [window(1), window(2, bounds: seam), window(3, layer: 3, bounds: secondWindow),
                       window(4, bounds: secondWindow, sharing: .none), window(5, bounds: secondWindow),
                       window(6, owner: 23, bounds: secondWindow), window(7, bounds: secondWindow)]
        let captured: Set<CGWindowID> = [1, 2, 3, 4, 6, 7]

        XCTAssertEqual(ScreenSnapshot.displayWindowID(windows, display: display, captureWindowIDs: captured), 1)
        XCTAssertEqual(ScreenSnapshot.displayWindowID(windows, display: secondDisplay, captureWindowIDs: captured), 6)
        XCTAssertNil(ScreenSnapshot.displayWindowID(windows, display: secondDisplay, captureWindowIDs: [1, 2, 3, 4]))
    }

    func testRequiresAnUnlockedLoggedInConsoleSession() {
        let session = ["kCGSSessionOnConsoleKey": true, "kCGSessionLoginDoneKey": true]

        XCTAssertTrue(ScreenSnapshot.sessionAllowsCapture(session))
        XCTAssertFalse(ScreenSnapshot.sessionAllowsCapture(nil))
        var changed = session
        changed["CGSSessionScreenIsLocked"] = true
        XCTAssertFalse(ScreenSnapshot.sessionAllowsCapture(changed))
        changed["CGSSessionScreenIsLocked"] = false
        XCTAssertTrue(ScreenSnapshot.sessionAllowsCapture(changed))
        changed = session
        changed["kCGSSessionOnConsoleKey"] = false
        XCTAssertFalse(ScreenSnapshot.sessionAllowsCapture(changed))
        changed = session
        changed["kCGSessionLoginDoneKey"] = false
        XCTAssertFalse(ScreenSnapshot.sessionAllowsCapture(changed))
    }

    func testRejectsMissingLoginAndUnrecognizedLockState() {
        XCTAssertFalse(ScreenSnapshot.sessionAllowsCapture([
            "kCGSSessionOnConsoleKey": true, "kCGSSessionLoginDoneKey": true
        ]))
        XCTAssertFalse(ScreenSnapshot.sessionAllowsCapture([
            "kCGSSessionOnConsoleKey": true, "kCGSessionLoginDoneKey": true,
            "CGSSessionScreenIsLocked": "unknown"
        ]))
    }

    func testLimitsPixelSizeWithoutChangingAspectRatioOrUpscaling() throws {
        let wide = try XCTUnwrap(ScreenSnapshot.pixelSize(points: CGSize(width: 1280, height: 800), scale: 2, purpose: .localRequest))
        XCTAssertEqual(wide.width, 1440)
        XCTAssertEqual(wide.height, 900)
        let tall = try XCTUnwrap(ScreenSnapshot.pixelSize(points: CGSize(width: 500, height: 1000), scale: 2, purpose: .localRequest))
        XCTAssertEqual(tall.width, 720)
        XCTAssertEqual(tall.height, 1440)
        let small = try XCTUnwrap(ScreenSnapshot.pixelSize(points: CGSize(width: 200, height: 100), scale: 2, purpose: .localRequest))
        XCTAssertEqual(small.width, 400)
        XCTAssertEqual(small.height, 200)
        XCTAssertNil(ScreenSnapshot.pixelSize(points: .zero, scale: 2, purpose: .localRequest))
    }

    func testCancelledCaptureStopsBeforeCheckingSystemAccess() async {
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ScreenSnapshot.prepare(.display)(.request).jpeg
        }

        do {
            _ = try await task.value
            XCTFail("Cancelled capture returned an image")
        } catch is CancellationError {
        } catch {
            XCTFail("Expected cancellation, received \(error)")
        }
    }

    private func window(_ id: CGWindowID, owner: pid_t = 42, layer: Int = 0, alpha: Double = 1,
                        bounds: CGRect = CGRect(x: 20, y: 20, width: 300, height: 200),
                        sharing: CGWindowSharingType = .readOnly) -> [String: Any] {
        [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: owner, kCGWindowLayer as String: layer,
         kCGWindowAlpha as String: alpha, kCGWindowBounds as String: bounds.dictionaryRepresentation,
         kCGWindowSharingState as String: sharing.rawValue]
    }
}
