import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import NoikosDesktop

final class ArtifactCardTests: XCTestCase {
    @MainActor func testDetachedCardReturnsTheSameLiveWebView() async throws {
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 300, height: 240))
        _ = web.loadHTMLString("<textarea id='answer'></textarea>", baseURL: nil)
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            if (try? await web.evaluateJavaScript("document.getElementById('answer') !== null")) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        _ = try await web.evaluateJavaScript("document.getElementById('answer').value = 'Введённые данные'")

        let dock = NSView(frame: web.frame)
        let host = NSHostingView(rootView: LiveCard(web: web))
        host.sizingOptions = []
        let placement = ArtifactCardPlacement(content: host)
        placement.attach(to: dock)
        let window = NSWindow(contentRect: dock.bounds, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        placement.show { content in
            window.contentView = content
            return window
        }
        XCTAssertTrue(window.contentView === host)
        XCTAssertTrue(placement.detached)
        let expanded = try await web.evaluateJavaScript("document.getElementById('answer').value") as? String
        XCTAssertEqual(expanded, "Введённые данные")

        window.close()
        XCTAssertTrue(host.superview === dock)
        XCTAssertFalse(placement.detached)
        let restored = try await web.evaluateJavaScript("document.getElementById('answer').value") as? String
        XCTAssertEqual(restored, "Введённые данные")
    }

    @MainActor func testNativeDiagramZoomIsMarkedAndRespectsEditor() async throws {
        let web = ArtifactWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        let marked = """
        <!doctype html><meta name="noikos-diagram" content="1">
        <script>
        window.loadedWithNativeZoom = window.noikosNativeZoom === true;
        window.zoomCalls = [];
        window.noikosDiagramZoom = (...args) => {
            if (window.editing) return false;
            zoomCalls.push(args);
            return true;
        };
        </script>
        """
        web.prepare(for: marked)
        web.loadHTMLString(marked, baseURL: nil)
        try await waitForPage(web, ready: "typeof window.noikosDiagramZoom === 'function'")
        let injected = try await web.evaluateJavaScript("window.loadedWithNativeZoom") as? Bool
        XCTAssertEqual(injected, true)
        let handled = await zoom(web, factor: 1.25, anchor: CGPoint(x: 0.25, y: 0.75))
        XCTAssertTrue(handled)
        let fit = await zoom(web, factor: 0)
        XCTAssertTrue(fit)
        let calls = try await web.evaluateJavaScript("JSON.stringify(window.zoomCalls)") as? String
        XCTAssertEqual(calls, "[[1.25,0.25,0.75],[0,null,null]]")
        _ = try await web.evaluateJavaScript("window.editing = true")
        let rejected = await zoom(web, factor: 0.8)
        XCTAssertFalse(rejected)

        let plain = "<!doctype html><script>window.plain = true;</script>"
        web.prepare(for: plain)
        web.loadHTMLString(plain, baseURL: nil)
        try await waitForPage(web, ready: "window.plain === true")
        let removed = try await web.evaluateJavaScript("window.noikosNativeZoom === undefined") as? Bool
        XCTAssertEqual(removed, true)
        let ignored = await zoom(web, factor: 1.25)
        XCTAssertFalse(ignored)
    }

    @MainActor func testDiagramZoomShortcutsAndTargetScope() throws {
        func event(_ key: String, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                          windowNumber: 0, context: nil, characters: key, charactersIgnoringModifiers: key,
                                          isARepeat: false, keyCode: 0))
        }
        XCTAssertEqual(ArtifactWebView.shortcutFactor(for: try event("+", [.command, .shift])), 1.25)
        XCTAssertEqual(ArtifactWebView.shortcutFactor(for: try event("=", [.control])), 1.25)
        XCTAssertEqual(ArtifactWebView.shortcutFactor(for: try event("-", [.control])), 0.8)
        XCTAssertEqual(ArtifactWebView.shortcutFactor(for: try event("0", [.command, .numericPad])), 0)
        XCTAssertNil(ArtifactWebView.shortcutFactor(for: try event("-", [])))
        XCTAssertNil(ArtifactWebView.shortcutFactor(for: try event("-", [.command, .option])))
        XCTAssertNil(ArtifactWebView.shortcutFactor(for: try event("0", [.command, .control])))
        XCTAssertNil(ArtifactWebView.shortcutFactor(for: try event("w", [.command])))

        let root = NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        let diagram = ArtifactWebView(frame: root.bounds)
        diagram.prepare(for: #"<meta name="noikos-diagram" content="1">"#)
        root.addSubview(diagram)
        let child = NSView(frame: diagram.bounds)
        diagram.addSubview(child)
        XCTAssertTrue(ArtifactWebView.diagram(containing: child) === diagram)
        XCTAssertNil(ArtifactWebView.diagram(containing: root))
        XCTAssertNil(ArtifactWebView.diagram(containing: ArtifactWebView(frame: .zero)))
        let top = diagram.isFlipped ? 75.0 : 225.0
        XCTAssertEqual(diagram.diagramAnchor(at: CGPoint(x: 100, y: top)), CGPoint(x: 0.25, y: 0.25))
        XCTAssertNil(diagram.diagramAnchor(at: CGPoint(x: -1, y: 0)))
    }

    @MainActor private func waitForPage(_ web: WKWebView, ready: String) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            if !web.isLoading, (try? await web.evaluateJavaScript(ready)) as? Bool == true { return }
            try await Task.sleep(for: .milliseconds(40))
        }
        throw NoikosError("The card did not finish loading.")
    }

    @MainActor private func zoom(_ web: ArtifactWebView, factor: Double, anchor: NSPoint? = nil) async -> Bool {
        await withCheckedContinuation { continuation in
            web.zoomDiagram(factor, anchor: anchor) { continuation.resume(returning: $0) }
        }
    }

    private struct LiveCard: NSViewRepresentable {
        let web: WKWebView

        func makeNSView(context: Context) -> WKWebView { web }
        func updateNSView(_ view: WKWebView, context: Context) {}
    }
}
