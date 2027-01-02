import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import NoikosDesktop

final class ArtifactCardTests: XCTestCase {
    @MainActor func testRestoredFieldsRefreshDependentTextWithoutReplayingActions() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        var snapshot: String?
        let state = ArtifactWebState { snapshot = $0 }
        state.install(in: config.userContentController)
        defer { ArtifactWebState.uninstall(from: config.userContentController) }

        func page() async throws -> WKWebView {
            let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 300, height: 240), configuration: config)
            web.loadHTMLString("""
                <input type="number" id="km" value="8" oninput="refresh()">
                <select id="speed" onchange="refresh()"><option>4</option><option>2</option></select>
                <input id="unchanged" oninput="window.actions++">
                <input type="password" id="secret" oninput="window.actions++">
                <button onclick="window.actions++">Draw</button><b id="duration"></b>
                <script>
                window.actions = 0;
                function refresh() {
                    const hours = document.getElementById('km').value / document.getElementById('speed').value;
                    document.getElementById('duration').textContent = hours + ' ч';
                    window.updates.push(hours);
                }
                window.updates = [];
                refresh();
                </script>
                """, baseURL: nil)
            try await waitForPage(web, ready: "window.updates?.length === 1")
            return web
        }

        let first = try await page()
        await state.restore(nil, in: first)
        _ = try await first.evaluateJavaScript("""
            document.getElementById('km').value = '14';
            document.getElementById('speed').value = '2';
            document.getElementById('secret').value = 'unsaved';
            refresh();
            """)
        await ArtifactWebState.capture(in: first)
        let saved = try XCTUnwrap(snapshot)
        XCTAssertFalse(saved.contains("unsaved"))

        let second = try await page()
        await state.restore(saved, in: second)
        let text = try await second.evaluateJavaScript("document.getElementById('duration').textContent") as? String
        let updates = try await second.evaluateJavaScript("window.updates") as? [Int]
        let actions = try await second.evaluateJavaScript("window.actions") as? Int
        XCTAssertEqual(text, "7 ч")
        XCTAssertEqual(updates, [2, 7, 7], "Both handlers must see the final pair of restored values.")
        XCTAssertEqual(actions, 0)
    }

    func testCardStatePersistsAndDeletionStopsLateWrites() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ArtifactStateStore(root: directory)
        let chatID = UUID()
        let cardID = UUID()
        let key = ArtifactStateScope.chat(chatID).key(for: cardID)
        let standalone = ArtifactStateScope.standalone("expenses").key(for: UUID())
        store.save("chat card", for: key, revision: "v1")
        store.save("standalone card", for: standalone, revision: "v1")
        XCTAssertEqual(store.read(key, revision: "v1"), "chat card")

        let reopened = ArtifactStateStore(root: directory)
        XCTAssertEqual(reopened.read(key, revision: "v1"), "chat card")
        XCTAssertNil(reopened.read(key, revision: "v2"))
        XCTAssertEqual(reopened.read(ArtifactStateScope.standalone("expenses").key(for: UUID()), revision: "v1"),
                       "standalone card")
        store.removeCards([cardID], in: chatID)
        store.save("late update", for: key, revision: "v1")
        XCTAssertNil(store.read(key, revision: "v1"))
        XCTAssertNil(reopened.read(key, revision: "v1"))

        let anotherCard = ArtifactStateScope.chat(chatID).key(for: UUID())
        store.save("another card", for: anotherCard, revision: "v1")
        store.removeChat(chatID)
        store.save("late update", for: anotherCard, revision: "v1")
        XCTAssertNil(store.read(anotherCard, revision: "v1"))
        XCTAssertEqual(store.read(standalone, revision: "v1"), "standalone card")
    }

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

    @MainActor func testChatCardHasOneWindowAcrossChatSwitchesAndClosesOnDeletion() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ArtifactStateStore(root: directory)
        let cards = ChatArtifactCards(stateStore: store)
        let artifact = Artifact(title: "Форма", height: 300, html: "<textarea></textarea>")
        let chatID = UUID()
        let originalDock = NSView(frame: .zero)
        var inlineCard: ChatArtifactCards.Placement? = cards.placement(for: artifact, in: chatID)
        inlineCard?.attach(to: originalDock)
        weak let placement = inlineCard
        let first = cardWindow()
        cards.open(artifact, in: chatID, present: { content in
            first.contentView = content
            return first
        }, focus: { _ in XCTFail("No card window has opened yet") })
        XCTAssertTrue(first.contentView === inlineCard?.content)
        inlineCard?.detach(from: originalDock)
        inlineCard = nil

        let otherChat = UUID()
        let other = cards.placement(for: artifact, in: otherChat)
        let reopened = cards.placement(for: artifact, in: chatID)
        XCTAssertTrue(reopened === placement)
        XCTAssertFalse(reopened === other)
        let returningDock = NSView(frame: .zero)
        reopened.attach(to: returningDock)
        XCTAssertTrue(first.contentView === reopened.content)
        var focused = false
        cards.open(artifact, in: chatID, present: { _ in
            XCTFail("Returning to the chat opened a duplicate card")
            return first
        }, focus: { window in
            XCTAssertTrue(window === first)
            focused = true
        })
        XCTAssertTrue(focused)
        first.close()
        XCTAssertTrue(reopened.content.superview === returningDock)

        let second = cardWindow()
        cards.open(artifact, in: chatID, present: { content in
            second.contentView = content
            return second
        }, focus: { _ in XCTFail("The first window closed") })
        let otherWindow = cardWindow()
        cards.open(artifact, in: otherChat, present: { content in
            otherWindow.contentView = content
            return otherWindow
        }, focus: { _ in XCTFail("Another chat must open its own card") })

        store.removeCards([artifact.id], in: chatID)
        XCTAssertNil(reopened.window)
        XCTAssertNil(reopened.content.superview)
        XCTAssertTrue(other.window === otherWindow)
        var openedDeleted = false
        cards.open(artifact, in: chatID, present: { _ in
            openedDeleted = true
            return second
        },
                   focus: { _ in openedDeleted = true })
        XCTAssertFalse(openedDeleted)
        store.removeChat(otherChat)
        XCTAssertNil(other.window)
    }

    @MainActor func testCardOpenedWithoutTranscriptSavesAndRestoresInTheOriginalChat() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ArtifactStateStore(root: directory)
        let cards = ChatArtifactCards(stateStore: store)
        let artifact = Artifact(title: "Форма", height: 300, html: "<textarea id='answer'></textarea>")
        let chatID = UUID()
        let scope = ArtifactStateScope.chat(chatID)
        let revision = ArtifactStateAdapters.revision(of: artifact.presentationHTML, in: scope)
        let first = cardWindow()
        defer { first.close() }
        cards.open(artifact, in: chatID, present: { content in
            first.contentView = content
            return first
        }, focus: { _ in XCTFail("No existing window") })
        let web = try await cardPage(in: first)
        try await waitForPage(web, ready: "document.getElementById('answer') !== null")
        _ = try await web.evaluateJavaScript("document.getElementById('answer').value = 'Введённые данные'")
        let deadline = ContinuousClock.now + .seconds(10)
        while store.read(scope.key(for: artifact.id), revision: revision) == nil && ContinuousClock.now < deadline {
            await ArtifactWebState.capture(in: web)
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertTrue(store.read(scope.key(for: artifact.id), revision: revision)?.contains("Введённые данные") == true)
        XCTAssertNil(store.read(ArtifactStateScope.chat(UUID()).key(for: artifact.id), revision: revision))
        first.close()

        let second = cardWindow()
        defer { second.close() }
        cards.open(artifact, in: chatID, present: { content in
            second.contentView = content
            return second
        }, focus: { _ in XCTFail("Closing the quick window must release it") })
        let reopened = try await cardPage(in: second)
        XCTAssertFalse(reopened === web)
        try await waitForPage(reopened, ready: "document.getElementById('answer')?.value === 'Введённые данные'")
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

    @MainActor private func cardWindow() -> NSWindow {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    @MainActor private func cardPage(in window: NSWindow) async throws -> WKWebView {
        func search(_ view: NSView) -> WKWebView? {
            (view as? WKWebView) ?? view.subviews.lazy.compactMap(search).first
        }

        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if let content = window.contentView {
                content.layoutSubtreeIfNeeded()
                if let web = search(content) { return web }
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        throw NoikosError("The card window did not mount its page.")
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
