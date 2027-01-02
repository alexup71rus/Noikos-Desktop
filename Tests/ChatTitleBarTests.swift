import AppKit
import XCTest
@testable import NoikosDesktop

final class ChatTitleBarTests: XCTestCase {
    #if canImport(NoikosSearchKit) && NOIKOS_DOCUMENT_INDEX
    @MainActor func testSearchShortcutOpensFromConversation() async throws {
        _ = NSApplication.shared
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let workspace = data.workspace(ScriptedEngine([]))
        let draft = "Сколько скинуть каждому?"
        workspace.chat.draft = draft
        let app = ApplicationController(workspace: workspace, dialogue: VoiceDialogue(
            input: TestMicrophone(), output: TestSpeaker(), defaults: data.defaults
        ))
        let window = DesktopChat.makeWindow(workspace: workspace, app: app)
        defer { window.orderOut(nil); window.contentViewController = nil }
        window.setFrameOrigin(NSPoint(x: -6000, y: -6000))
        window.alphaValue = 0
        window.orderFront(nil)
        func composer(in view: NSView) -> MessageEditor.Editor? {
            if let editor = view as? MessageEditor.Editor { return editor }
            for child in view.subviews {
                if let editor = composer(in: child) { return editor }
            }
            return nil
        }
        let root = try XCTUnwrap(window.contentView)
        try await data.wait { composer(in: root) != nil }
        let editor = try XCTUnwrap(composer(in: root))
        XCTAssertTrue(window.makeFirstResponder(editor))
        XCTAssertEqual(editor.string, draft)
        let commandK = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "k", charactersIgnoringModifiers: "k",
            isARepeat: false, keyCode: 40))
        XCTAssertTrue(window.performKeyEquivalent(with: commandK))
        try await data.wait { window.attachedSheet != nil }
        let sheet = try XCTUnwrap(window.attachedSheet)
        defer { if window.attachedSheet != nil { window.endSheet(sheet) } }
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: sheet.windowNumber, context: nil,
            characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53))
        XCTAssertTrue(sheet.performKeyEquivalent(with: escape))
        try await data.wait { window.attachedSheet == nil }
        XCTAssertEqual(editor.string, draft)
        XCTAssertEqual(workspace.chat.draft, draft)
    }
    #endif

    @MainActor func testSystemToolbarKeepsChatOutsideWindowDragRegions() async throws {
        _ = NSApplication.shared
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let workspace = data.workspace(ScriptedEngine([]))
        let app = ApplicationController()
        let window = DesktopChat.makeWindow(workspace: workspace, app: app)
        defer { window.contentViewController = nil }
        let content = try XCTUnwrap(window.contentView)
        let frame = try XCTUnwrap(content.superview)
        XCTAssertFalse(window.styleMask.contains(.fullSizeContentView))
        XCTAssertFalse(window.titlebarAppearsTransparent)
        XCTAssertTrue(window.isMovable)
        XCTAssertFalse(window.isMovableByWindowBackground)

        for (sidebar, width) in [(true, 1060), (false, 740), (true, 740), (true, 1440)] {
            workspace.sidebarVisible = sidebar
            window.setFrame(NSRect(x: 0, y: 0, width: width, height: 610), display: false)
            try await data.wait {
                frame.layoutSubtreeIfNeeded()
                let controls = window.toolbar?.visibleItems?.compactMap(\.view) ?? []
                // Search and cards now live in the composer. The title bar
                // holds sidebar, model, role, new chat and optional clear.
                return controls.count == (sidebar ? 5 : 4) &&
                    controls.allSatisfy { $0.window === window && !$0.isHiddenOrHasHiddenAncestor }
            }
            XCTAssertFalse(window.isVisible)
            let toolbar = try XCTUnwrap(window.toolbar)
            XCTAssertTrue(toolbar.isVisible)
            let buttons = toolbar.items.compactMap(\.view)
            let zoom = try XCTUnwrap(window.standardWindowButton(.zoomButton))
            let zoomEdge = zoom.convert(zoom.bounds, to: frame).maxX
            let firstButton = try XCTUnwrap(buttons.first)
            let leftGap = (zoomEdge + firstButton.convert(firstButton.bounds, to: frame).minX) / 2
            let gap = try XCTUnwrap(toolbar.items.firstIndex { $0.itemIdentifier == .flexibleSpace })
            let model = try XCTUnwrap(toolbar.items.prefix(gap).last?.view)
            let action = try XCTUnwrap(toolbar.items.dropFirst(gap + 1).first?.view)
            let rightGap = (model.convert(model.bounds, to: frame).maxX + action.convert(action.bounds, to: frame).minX) / 2
            let top = frame.bounds.maxY
            let barHeight = top - content.frame.maxY
            XCTAssertGreaterThan(barHeight, 0)
            for x in [leftGap, rightGap] {
                for fraction: CGFloat in [0.2, 0.5, 0.8] {
                    let point = NSPoint(x: x, y: top - barHeight * fraction)
                    let target = try XCTUnwrap(frame.hitTest(frame.convert(point, to: frame.superview)))
                    XCTAssertFalse(target.isDescendant(of: content))
                    XCTAssertFalse(buttons.contains { target.isDescendant(of: $0) })
                    XCTAssertTrue(target.mouseDownCanMoveWindow)
                }
            }
        }
    }
}
