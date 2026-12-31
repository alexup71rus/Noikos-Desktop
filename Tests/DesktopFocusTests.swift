import AppKit
import SwiftUI
import XCTest
@testable import NoikosDesktop

@MainActor
final class DesktopFocusTests: XCTestCase {
    private final class TestWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }

    // The test runner may have system-wide keyboard navigation switched off.
    private final class TestButton: NSButton {
        override var acceptsFirstResponder: Bool { true }
    }

    private struct FocusProbe: NSViewRepresentable {
        let button: NSButton
        func makeNSView(context: Context) -> NSButton { button }
        func updateNSView(_ view: NSButton, context: Context) {
            view.focusRingType = context.environment.isFocusEffectEnabled ? .exterior : .none
        }
    }

    func testPaletteSuppressesRingsWithoutDisablingControls() {
        let button = TestButton(title: "Выбрать", target: nil, action: nil)
        button.focusRingType = .exterior
        let host = NSHostingView(rootView: FocusProbe(button: button).desktopPalette())
        let window = TestWindow(contentRect: NSRect(x: 0, y: 0, width: 250, height: 100),
                                styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(button.isEnabled)
        XCTAssertEqual(button.focusRingType, .none)
        XCTAssertTrue(window.makeFirstResponder(button))
        XCTAssertTrue(window.firstResponder === button)
        window.contentView = nil
    }

    func testTabMovesHighlightAndMouseClearsItWithoutTakingFocus() async throws {
        let window = TestWindow(contentRect: NSRect(x: 0, y: 0, width: 250, height: 100),
                                styleMask: [.titled], backing: .buffered, defer: false)
        let first = TestButton(title: "Один", target: nil, action: nil)
        let second = TestButton(title: "Два", target: nil, action: nil)
        for button in [first, second] {
            button.sizeToFit()
            window.contentView?.addSubview(button)
        }
        let focus = DesktopKeyboardFocus()
        XCTAssertTrue(window.makeFirstResponder(first))
        let initialCount = first.subviews.count
        let tab = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))
        focus.handle(tab)
        XCTAssertTrue(window.makeFirstResponder(second))
        for _ in 0..<40 where second.subviews.count == initialCount {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(first.subviews.count, initialCount)
        XCTAssertEqual(second.subviews.count, initialCount + 1)
        XCTAssertNil(second.subviews.last?.hitTest(NSPoint(x: 2, y: 2)))
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [],
                                                     timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                     eventNumber: 1, clickCount: 1, pressure: 1))
        focus.handle(click)
        XCTAssertEqual(second.subviews.count, initialCount)
        XCTAssertTrue(window.firstResponder === second)
    }
}
