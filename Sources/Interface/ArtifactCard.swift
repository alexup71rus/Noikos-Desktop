import SwiftUI
import WebKit

struct ChatArtifactCard: View {
    @EnvironmentObject private var app: ApplicationController
    let card: Artifact
    let chatID: UUID
    var photo: Data? = nil
    let quick: Bool

    var body: some View {
        if quick {
            Button { app.openChatCard(card, in: chatID, photo: photo) } label: {
                Label(card.title, systemImage: "arrow.up.right.square")
            }
        } else {
            InlineArtifactCard(card: card, chatID: chatID, photo: photo, cards: app.chatArtifactCards)
                .id(ArtifactStateScope.chat(chatID).key(for: card.id))
        }
    }
}

private struct InlineArtifactCard: View {
    @EnvironmentObject private var app: ApplicationController
    @StateObject private var placement: ChatArtifactCards.Placement
    let card: Artifact
    let chatID: UUID
    let photo: Data?
    let cards: ChatArtifactCards

    init(card: Artifact, chatID: UUID, photo: Data?, cards: ChatArtifactCards) {
        self.card = card
        self.chatID = chatID
        self.photo = photo
        self.cards = cards
        _placement = StateObject(wrappedValue: cards.placement(for: card, in: chatID, photo: photo))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(card.title).font(.headline)
                Spacer()
                RoundButton("arrow.up.left.and.arrow.down.right", "Открыть в отдельном окне") {
                    app.openChatCard(card, in: chatID, photo: photo)
                }
            }.padding(.horizontal, 12).padding(.vertical, 4)
            Divider()
            ArtifactCardDock(placement: placement, card: card, chatID: chatID, photo: photo, cards: cards)
                .frame(height: min(510, max(180, card.height)))
                .overlay {
                    if placement.detached {
                        Button("Перейти к открытому окну") { app.openChatCard(card, in: chatID, photo: photo) }
                    }
                }
        }
        .desktopPalette()
        .clipShape(RoundedRectangle(cornerRadius: 17))
        .overlay { RoundedRectangle(cornerRadius: 17).strokeBorder(.primary.opacity(0.10)) }
    }
}

struct ArtifactCardContents: View {
    let card: Artifact
    let photo: Data?
    let scope: ArtifactStateScope?
    let stateStore: ArtifactStateStore
    @State private var unavailable = false

    var body: some View {
        if let seed = card.qr {
            QRForm(seed: seed, photo: photo, stateKey: scope?.key(for: card.id), stateStore: stateStore)
        } else if unavailable {
            ContentUnavailableView("Не удалось открыть карточку", systemImage: "doc")
        } else {
            LocalArtifactPage(artifact: card, scope: scope, stateStore: stateStore) { unavailable = true }
        }
    }
}

private struct ArtifactCardDock: NSViewRepresentable {
    let placement: ChatArtifactCards.Placement
    let card: Artifact
    let chatID: UUID
    let photo: Data?
    let cards: ChatArtifactCards

    func makeCoordinator() -> ChatArtifactCards.Placement { placement }
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ dock: NSView, context: Context) {
        cards.updatePhoto(photo, for: card, in: chatID)
        placement.attach(to: dock)
    }

    static func dismantleNSView(_ dock: NSView, coordinator: ChatArtifactCards.Placement) {
        coordinator.detach(from: dock)
    }
}

/// One live card per conversation and revision. An open window keeps that card
/// alive when SwiftUI releases the old chat's transcript.
@MainActor
final class ChatArtifactCards {
    typealias Placement = ArtifactCardPlacement<NSHostingView<AnyView>>

    private struct Entry {
        weak var placement: Placement?
        var photo: Data?
    }

    private let stateStore: ArtifactStateStore
    private var entries: [ArtifactStateStore.Key: Entry] = [:]
    private var opened: [ArtifactStateStore.Key: Placement] = [:]
    private var removalObserver: NSObjectProtocol?

    init(stateStore: ArtifactStateStore) {
        self.stateStore = stateStore
        removalObserver = NotificationCenter.default.addObserver(
            forName: ArtifactStateStore.didRemoveChatState, object: stateStore, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.discardRemovedCards() }
        }
    }

    deinit {
        if let removalObserver { NotificationCenter.default.removeObserver(removalObserver) }
    }

    func placement(for card: Artifact, in chatID: UUID, photo: Data? = nil) -> Placement {
        let scope = ArtifactStateScope.chat(chatID)
        let key = scope.key(for: card.id)
        if let existing = entries[key]?.placement { return existing }
        entries = entries.filter { $0.value.placement != nil }
        let host = NSHostingView(rootView: contents(card, photo: photo, scope: scope))
        host.sizingOptions = []
        let placement = Placement(content: host)
        entries[key] = Entry(placement: placement, photo: photo)
        return placement
    }

    func updatePhoto(_ photo: Data?, for card: Artifact, in chatID: UUID) {
        let scope = ArtifactStateScope.chat(chatID)
        let key = scope.key(for: card.id)
        guard var entry = entries[key], let placement = entry.placement, entry.photo != photo else { return }
        entry.photo = photo
        entries[key] = entry
        placement.content.rootView = contents(card, photo: photo, scope: scope)
    }

    func open(_ card: Artifact, in chatID: UUID, photo: Data? = nil,
              present: (NSView) -> NSWindow, focus: (NSWindow) -> Void) {
        let key = ArtifactStateScope.chat(chatID).key(for: card.id)
        guard !stateStore.isDeleted(key) else { return }
        let placement = placement(for: card, in: chatID, photo: photo)
        updatePhoto(photo, for: card, in: chatID)
        if let window = placement.window {
            focus(window)
            return
        }
        opened[key] = placement
        placement.show(onClose: { [weak self] in self?.opened[key] = nil }) { present($0) }
    }

    private func contents(_ card: Artifact, photo: Data?, scope: ArtifactStateScope) -> AnyView {
        AnyView(ArtifactCardContents(card: card, photo: photo, scope: scope, stateStore: stateStore)
            .id(scope.key(for: card.id)).desktopPalette())
    }

    private func discardRemovedCards() {
        for key in entries.keys.filter(stateStore.isDeleted) {
            entries.removeValue(forKey: key)?.placement?.discard()
        }
    }
}

/// The same hosting view stays alive, including the WKWebView and its script state.
@MainActor
final class ArtifactCardPlacement<Content: NSView>: ObservableObject {
    let content: Content
    @Published private(set) var detached = false
    private weak var dock: NSView?
    private(set) weak var window: NSWindow?
    private var closeObserver: NSObjectProtocol?
    private var discarded = false

    init(content: Content) { self.content = content }

    deinit {
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
    }

    func attach(to dock: NSView) {
        guard !discarded else { return }
        self.dock = dock
        guard !detached, content.superview !== dock else { return }
        content.removeFromSuperview()
        content.frame = dock.bounds
        content.autoresizingMask = [.width, .height]
        dock.addSubview(content)
    }

    func detach(from dock: NSView) {
        guard self.dock === dock else { return }
        self.dock = nil
        if content.superview === dock { content.removeFromSuperview() }
    }

    func show(onClose: @escaping @MainActor @Sendable () -> Void = {}, _ open: (Content) -> NSWindow) {
        guard !discarded else { return }
        if detached { window?.makeKeyAndOrderFront(nil); return }
        detached = true
        content.removeFromSuperview()
        let window = open(content)
        self.window = window
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.restore()
                onClose()
            }
        }
    }

    func discard() {
        discarded = true
        dock = nil
        window?.close()
        content.removeFromSuperview()
    }

    private func restore() {
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        closeObserver = nil
        window?.contentView = nil
        window = nil
        detached = false
        if let dock { attach(to: dock) }
    }
}

private struct LocalArtifactPage: NSViewRepresentable {
    let artifact: Artifact
    let scope: ArtifactStateScope?
    let stateStore: ArtifactStateStore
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
        context.coordinator.load(artifact, scope: scope, stateStore: stateStore, in: webView, onError: onError)
    }

    static func dismantleNSView(_ webView: ArtifactWebView, coordinator: Coordinator) {
        coordinator.loading?.cancel()
        ArtifactWebState.uninstall(from: webView.configuration.userContentController)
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
        private var stateScope: ArtifactStateScope?
        private var state: ArtifactWebState?
        private var snapshot: String?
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

        func load(_ artifact: Artifact, scope: ArtifactStateScope?, stateStore: ArtifactStateStore,
                  in webView: ArtifactWebView, onError: @escaping () -> Void) {
            self.onError = onError
            guard artifactID != artifact.id || stateScope != scope else { return }
            artifactID = artifact.id
            stateScope = scope
            let originalHTML = artifact.presentationHTML
            let html = ArtifactStateAdapters.prepare(originalHTML)
            let revision = ArtifactStateAdapters.revision(of: originalHTML, in: scope)
            let key = scope?.key(for: artifact.id)
            snapshot = key.flatMap { stateStore.read($0, revision: revision) }
            let state = ArtifactWebState { snapshot in
                if let key { stateStore.save(snapshot, for: key, revision: revision) }
            }
            self.state = state
            if snapshot != nil { webView.alphaValue = 0 }
            loading?.cancel()
            loading = Task { [weak self, weak webView] in
                do {
                    let ruleList = try await Self.ruleList.value
                    guard !Task.isCancelled, let self, let webView else { return }
                    webView.configuration.userContentController.removeAllContentRuleLists()
                    webView.configuration.userContentController.add(ruleList)
                    webView.prepare(for: html)
                    let controller = webView.configuration.userContentController
                    ArtifactWebState.uninstall(from: controller)
                    state.install(in: controller)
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

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard navigation === authorizedLoad, let state else { return }
            let snapshot = self.snapshot
            loading = Task { [weak webView] in
                guard let webView, !Task.isCancelled else { return }
                await state.restore(snapshot, in: webView)
                if !Task.isCancelled { webView.alphaValue = 1 }
            }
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
        evaluateJavaScript("window.noikosDiagramZoom?.(\(factor), \(x), \(y)) === true") { [weak self] value, _ in
            let handled = value as? Bool == true
            if handled {
                Task { @MainActor [weak self] in
                    if let self { await ArtifactWebState.capture(in: self) }
                }
            }
            completion?(handled)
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
