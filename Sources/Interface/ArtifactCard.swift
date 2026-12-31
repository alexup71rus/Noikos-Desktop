import SwiftUI
import WebKit

struct ArtifactCard: View {
    @EnvironmentObject private var app: ApplicationController
    @StateObject private var placement = ArtifactCardPlacement(
        content: NSHostingView(rootView: AnyView(EmptyView()))
    )
    let card: Artifact
    let expanded: Bool

    var body: some View {
        VStack(spacing: 0) {
            if expanded {
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack {
                    Text(card.title).font(.headline)
                    Spacer()
                    RoundButton("arrow.up.left.and.arrow.down.right", "Открыть в отдельном окне") {
                        placement.show { app.present(card, transferring: $0) }
                    }
                }.padding(.horizontal, 12).padding(.vertical, 4)
                Divider()
                ArtifactCardDock(placement: placement, card: card, photo: photo)
                    .frame(height: min(510, max(180, card.height)))
                    .overlay {
                        if placement.detached {
                            Button("Перейти к открытому окну") { placement.focus() }
                        }
                    }
            }
        }
        .desktopPalette()
        .clipShape(RoundedRectangle(cornerRadius: expanded ? 0 : 17))
        .overlay {
            if !expanded { RoundedRectangle(cornerRadius: 17).strokeBorder(.primary.opacity(0.10)) }
        }
    }

    private var content: some View { ArtifactCardContents(card: card, photo: photo) }

    private var photo: Data? {
        let items = app.workspace.chat.items
        guard let index = items.firstIndex(where: { $0.artifacts.contains(where: { $0.id == card.id }) }),
              index > 0, items[index - 1].localQR == true else { return nil }
        return items[index - 1].attachments.compactMap(\.jpeg).first
    }
}

private struct ArtifactCardContents: View {
    let card: Artifact
    let photo: Data?
    @State private var unavailable = false

    var body: some View {
        if let seed = card.qr {
            QRForm(seed: seed, photo: photo)
        } else if unavailable {
            ContentUnavailableView("Не удалось открыть карточку", systemImage: "doc")
        } else {
            LocalArtifactPage(artifact: card) { unavailable = true }
        }
    }
}

private struct ArtifactCardDock: NSViewRepresentable {
    let placement: ArtifactCardPlacement<NSHostingView<AnyView>>
    let card: Artifact
    let photo: Data?

    final class Coordinator {
        var cardID: UUID?
        var photo: Data?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ dock: NSView, context: Context) {
        let coordinator = context.coordinator
        if coordinator.cardID != card.id || coordinator.photo != photo {
            coordinator.cardID = card.id
            coordinator.photo = photo
            placement.content.rootView = AnyView(ArtifactCardContents(card: card, photo: photo).desktopPalette())
            placement.content.sizingOptions = []
        }
        placement.attach(to: dock)
    }
}

/// The same hosting view stays alive, including the WKWebView and its script state.
@MainActor
final class ArtifactCardPlacement<Content: NSView>: ObservableObject {
    let content: Content
    @Published private(set) var detached = false
    private weak var dock: NSView?
    private weak var detachedWindow: NSWindow?
    private var closeObserver: NSObjectProtocol?

    init(content: Content) { self.content = content }

    deinit {
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
    }

    func attach(to dock: NSView) {
        self.dock = dock
        guard !detached, content.superview !== dock else { return }
        content.removeFromSuperview()
        content.frame = dock.bounds
        content.autoresizingMask = [.width, .height]
        dock.addSubview(content)
    }

    func show(_ open: (Content) -> NSWindow) {
        if detached { focus(); return }
        detached = true
        content.removeFromSuperview()
        let window = open(content)
        detachedWindow = window
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.restore() }
        }
    }

    func focus() { detachedWindow?.makeKeyAndOrderFront(nil) }

    private func restore() {
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        closeObserver = nil
        detachedWindow?.contentView = nil
        detachedWindow = nil
        detached = false
        if let dock { attach(to: dock) }
    }
}

private struct LocalArtifactPage: NSViewRepresentable {
    let artifact: Artifact
    let onError: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ArtifactWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let webView = ArtifactWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.underPageBackgroundColor = .clear
        webView.allowsLinkPreview = false
        return webView
    }

    func updateNSView(_ webView: ArtifactWebView, context: Context) {
        context.coordinator.load(artifact, in: webView, onError: onError)
    }

    static func dismantleNSView(_ webView: ArtifactWebView, coordinator: Coordinator) {
        coordinator.loading?.cancel()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
            completionHandler(nil)
        }

        func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                     initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                     decisionHandler: @escaping (WKPermissionDecision) -> Void) {
            decisionHandler(.deny)
        }

        private var artifactID: UUID?
        private var authorizedLoad: WKNavigation?
        private var expectsDocument = false
        private var onError: (() -> Void)?
        var loading: Task<Void, Never>?

        private static let resourceRule = """
        [
                {"trigger":{"url-filter":".*"},"action":{"type":"block"}},
                {"trigger":{"url-filter":"^about:blank$"},"action":{"type":"ignore-previous-rules"}},
                {"trigger":{"url-filter":"^data:"},"action":{"type":"ignore-previous-rules"}}
            ]
        """

        private static let ruleList = Task<WKContentRuleList, Error> {
            guard let list = try await WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "noikos-desktop-local-artifact-v1", encodedContentRuleList: resourceRule
            ) else {
                throw NoikosError("Не удалось изолировать карточку.")
            }
            return list
        }

        func load(_ artifact: Artifact, in webView: ArtifactWebView, onError: @escaping () -> Void) {
            self.onError = onError
            guard artifactID != artifact.id else { return }
            artifactID = artifact.id
            let html = artifact.presentationHTML
            loading?.cancel()
            loading = Task { [weak self, weak webView] in
                do {
                    let ruleList = try await Self.ruleList.value
                    guard !Task.isCancelled, let self, let webView else { return }
                    webView.configuration.userContentController.removeAllContentRuleLists()
                    webView.configuration.userContentController.add(ruleList)
                    webView.prepare(for: html)
                    self.expectsDocument = true
                    self.authorizedLoad = webView.loadHTMLString(html, baseURL: nil)
                } catch {
                    if !Task.isCancelled { self?.onError?() }
                }
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard expectsDocument, action.targetFrame?.isMainFrame == true,
                  action.navigationType == .other, action.request.url?.absoluteString == "about:blank" else {
                return .cancel
            }
            expectsDocument = false
            return .allow
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
            if navigation === authorizedLoad { onError?() }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
            if navigation === authorizedLoad { onError?() }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            onError?()
        }
    }
}

@MainActor
final class ArtifactWebView: WKWebView {
    private static let diagramMarker = "<meta name=\"noikos-diagram\" content=\"1\">"
    private(set) var hasNativeDiagramZoom = false
    private var documentID = UUID()

    func prepare(for html: String) {
        documentID = UUID()
        hasNativeDiagramZoom = html.contains(Self.diagramMarker)
        // Peer connections can bypass the page's subresource loader.
        let disablePeerConnections = """
        for (const name of ['RTCPeerConnection', 'webkitRTCPeerConnection']) {
            Object.defineProperty(window, name, { value: undefined, configurable: false, writable: false });
        }
        """
        let controller = configuration.userContentController
        controller.removeAllUserScripts()
        controller.addUserScript(WKUserScript(
            source: disablePeerConnections, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page
        ))
        if hasNativeDiagramZoom {
            controller.addUserScript(WKUserScript(
                source: "window.noikosNativeZoom = true;", injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page
            ))
            _ = Self.eventMonitor
        }
    }

    static func shortcutFactor(for event: NSEvent) -> Double? {
        guard event.type == .keyDown else { return nil }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option])
        guard modifiers == .command || modifiers == .control else { return nil }
        switch event.charactersIgnoringModifiers {
        case "+", "=": return 1.25
        case "-", "−": return 0.8
        case "0": return 0
        default: return nil
        }
    }

    func diagramAnchor(at point: NSPoint) -> NSPoint? {
        guard bounds.contains(point), visibleRect.contains(point) else { return nil }
        let y = isFlipped ? point.y - bounds.minY : bounds.maxY - point.y
        return NSPoint(x: (point.x - bounds.minX) / bounds.width, y: y / bounds.height)
    }

    func zoomDiagram(_ factor: Double, anchor: NSPoint? = nil, completion: ((Bool) -> Void)? = nil) {
        guard hasNativeDiagramZoom, factor.isFinite, factor >= 0 else { completion?(false); return }
        let x = anchor.map { String(Double($0.x)) } ?? "null"
        let y = anchor.map { String(Double($0.y)) } ?? "null"
        evaluateJavaScript("window.noikosDiagramZoom?.(\(factor), \(x), \(y)) === true") { value, _ in
            completion?(value as? Bool == true)
        }
    }

    static func diagram(containing responder: NSResponder?) -> ArtifactWebView? {
        var view = responder as? NSView
        while let current = view {
            if let artifact = current as? ArtifactWebView { return artifact.hasNativeDiagramZoom ? artifact : nil }
            view = current.superview
        }
        return nil
    }

    // AppKit sends trackpad magnification to WebKit's private content view.
    // Route it before WebKit handles it, with a single monitor for all cards.
    private static let eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.magnify, .keyDown]) { event in
        guard let window = event.window, window.isKeyWindow, window.attachedSheet == nil else { return event }
        if event.type == .magnify {
            guard let content = window.contentView else { return event }
            let location = event.locationInWindow
            let hit = content.hitTest(content.superview?.convert(location, from: nil) ?? location)
            guard let diagram = diagram(containing: hit),
                  let anchor = diagram.diagramAnchor(at: diagram.convert(location, from: nil)) else { return event }
            let factor = 1 + Double(event.magnification)
            if factor > 0, factor != 1 { diagram.zoomDiagram(factor, anchor: anchor) }
            return nil
        }
        let responder = window.firstResponder
        guard let factor = shortcutFactor(for: event), let diagram = diagram(containing: responder) else { return event }
        let documentID = diagram.documentID
        diagram.zoomDiagram(factor) { [weak diagram, weak window, weak responder] handled in
            guard !handled, let diagram, let window, let responder,
                  window.isKeyWindow, window.firstResponder === responder, diagram.documentID == documentID else { return }
            // Send rejected shortcuts to the original responder without running this monitor again.
            window.sendEvent(event)
        }
        return nil
    }
}
