import CryptoKit
import Foundation
import SwiftUI
import WebKit

enum ArtifactStateScope: Hashable {
    case chat(UUID)
    case standalone(String)

    func key(for artifactID: UUID) -> ArtifactStateStore.Key {
        switch self {
        case .chat(let chatID): return .card(chatID, artifactID)
        case .standalone(let skillID): return .standalone(skillID)
        }
    }
}

private struct ArtifactStateScopeKey: EnvironmentKey {
    static let defaultValue: ArtifactStateScope? = nil
}

private struct ArtifactStateStoreKey: EnvironmentKey {
    static let defaultValue = ArtifactStateStore.shared
}

extension EnvironmentValues {
    var artifactStateScope: ArtifactStateScope? {
        get { self[ArtifactStateScopeKey.self] }
        set { self[ArtifactStateScopeKey.self] = newValue }
    }

    var artifactStateStore: ArtifactStateStore {
        get { self[ArtifactStateStoreKey.self] }
        set { self[ArtifactStateStoreKey.self] = newValue }
    }
}

/// Presentation state stays separate from the transcript and from model requests.
final class ArtifactStateStore: @unchecked Sendable {
    enum Key: Hashable, Sendable {
        case card(UUID, UUID)
        case standalone(String)
    }

    private struct Entry: Codable {
        let version: Int
        let revision: String
        let state: String
    }

    #if os(macOS)
    static let shared = ArtifactStateStore(root: DesktopPaths.root.appending(path: "ArtifactState", directoryHint: .isDirectory))
    #else
    static let shared = ArtifactStateStore(root: URL.applicationSupportDirectory.appending(path: "ArtifactState", directoryHint: .isDirectory))
    #endif

    static let maximumBytes = 128 * 1024
    static let didRemoveChatState = Notification.Name("Noikos.didRemoveChatArtifactState")
    private let root: URL
    private let queue = DispatchQueue(label: "Noikos.artifact-state", qos: .utility)
    // Keep windows that were still open during deletion from re-creating deleted state.
    private var removedChats = Set<UUID>()
    private var removedCards = Set<Key>()
    #if os(iOS)
    private var backupExcluded = false
    #endif

    init(root: URL) { self.root = root }

    static func revision(of text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func read(_ key: Key, revision: String) -> String? {
        queue.sync {
            guard !isRemoved(key) else { return nil }
            let url = file(key)
            guard let file = try? FileHandle(forReadingFrom: url),
                  let data = try? file.read(upToCount: Self.maximumBytes * 2 + 4096),
                  let entry = try? PropertyListDecoder().decode(Entry.self, from: data),
                  entry.version == 1, entry.revision == revision,
                  entry.state.utf8.count <= Self.maximumBytes else { return nil }
            return entry.state
        }
    }

    func save(_ state: String, for key: Key, revision: String) {
        guard state.utf8.count <= Self.maximumBytes else { return }
        queue.async {
            guard !self.isRemoved(key) else { return }
            let url = self.file(key)
            let directory = url.deletingLastPathComponent()
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                let data = try encoder.encode(Entry(version: 1, revision: revision, state: state))
                #if os(iOS)
                if !self.backupExcluded {
                    var protectedRoot = self.root
                    var values = URLResourceValues()
                    values.isExcludedFromBackup = true
                    try protectedRoot.setResourceValues(values)
                    self.backupExcluded = true
                }
                try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                #else
                try data.write(to: url, options: .atomic)
                #endif
            } catch {
                // A failed sidecar write must not interrupt the chat or replace its history.
            }
        }
    }

    func removeStandalone(_ id: String) {
        queue.sync { try? FileManager.default.removeItem(at: file(.standalone(id))) }
    }

    func removeChat(_ id: UUID) {
        queue.sync {
            removedChats.insert(id)
            try? FileManager.default.removeItem(at: chatDirectory(id))
        }
        NotificationCenter.default.post(name: Self.didRemoveChatState, object: self)
    }

    func removeChats(keeping ids: Set<UUID>) {
        queue.sync {
            let folders = (try? FileManager.default.contentsOfDirectory(
                at: root.appending(path: "Chats", directoryHint: .isDirectory), includingPropertiesForKeys: nil
            )) ?? []
            for folder in folders {
                guard let id = UUID(uuidString: folder.lastPathComponent), !ids.contains(id) else { continue }
                removedChats.insert(id)
                try? FileManager.default.removeItem(at: folder)
            }
        }
        NotificationCenter.default.post(name: Self.didRemoveChatState, object: self)
    }

    func removeCards(_ ids: Set<UUID>, in chatID: UUID) {
        guard !ids.isEmpty else { return }
        queue.sync {
            for id in ids {
                let key = Key.card(chatID, id)
                removedCards.insert(key)
                try? FileManager.default.removeItem(at: file(key))
            }
            let directory = chatDirectory(chatID)
            if let remaining = try? FileManager.default.contentsOfDirectory(atPath: directory.path), remaining.isEmpty {
                try? FileManager.default.removeItem(at: directory)
            }
        }
        NotificationCenter.default.post(name: Self.didRemoveChatState, object: self)
    }

    func isDeleted(_ key: Key) -> Bool { queue.sync { isRemoved(key) } }

    private func isRemoved(_ key: Key) -> Bool {
        guard case .card(let chatID, _) = key else { return false }
        return removedChats.contains(chatID) || removedCards.contains(key)
    }

    private func chatDirectory(_ id: UUID) -> URL {
        root.appending(path: "Chats", directoryHint: .isDirectory).appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    private func file(_ key: Key) -> URL {
        switch key {
        case .card(let chatID, let artifactID): return chatDirectory(chatID).appending(path: artifactID.uuidString + ".plist")
        case .standalone(let skillID):
            return root.appending(path: "Standalone", directoryHint: .isDirectory)
                .appending(path: Self.revision(of: skillID) + ".plist")
        }
    }
}

/// Scanner results, passwords and transient UI controls never enter this value.
@MainActor
final class QRCardEditingState: ObservableObject {
    private struct Snapshot: Codable {
        let kind: String
        let fields: [String: String]
        let phone: String
        let email: String
        let open: Bool
    }

    private let key: ArtifactStateStore.Key?
    private let store: ArtifactStateStore
    private static let revision = "qr-v1"
    @Published var mode: QRSeed.Kind { didSet { save() } }
    @Published var fields: [QRSeed.Kind: String] { didSet { save() } }
    @Published var phone: String { didSet { save() } }
    @Published var email: String { didSet { save() } }
    @Published var open: Bool { didSet { save() } }

    init(seed: QRSeed, mode: QRSeed.Kind, key: ArtifactStateStore.Key?, store: ArtifactStateStore = .shared) {
        self.key = key
        self.store = store
        let saved = key.flatMap { store.read($0, revision: Self.revision) }
            .flatMap { try? JSONDecoder().decode(Snapshot.self, from: Data($0.utf8)) }
        self.mode = saved.flatMap { QRSeed.Kind(rawValue: $0.kind) } ?? mode
        var fields = [seed.kind: seed.value]
        for (kind, value) in saved?.fields ?? [:] {
            if let mode = QRSeed.Kind(rawValue: kind) { fields[mode] = value }
        }
        self.fields = fields
        phone = saved?.phone ?? ""
        email = saved?.email ?? ""
        open = saved?.open ?? false
    }

    private func save() {
        guard let key else { return }
        let fields = Dictionary(uniqueKeysWithValues: fields.compactMap { kind, value in
            kind != .scan && value.utf8.count <= 8_000 ? (kind.rawValue, value) : nil
        })
        let snapshot = Snapshot(kind: mode.rawValue, fields: fields, phone: String(phone.prefix(128)),
                                email: String(email.prefix(512)), open: open)
        guard let data = try? JSONEncoder().encode(snapshot), let state = String(data: data, encoding: .utf8) else { return }
        store.save(state, for: key, revision: Self.revision)
    }
}

@MainActor
final class ArtifactWebState: NSObject, WKScriptMessageHandler {
    static let world = WKContentWorld.world(name: "NoikosArtifactState")
    private static let handler = "cardState"
    private let save: (String) -> Void
    private var previous: String?

    init(save: @escaping (String) -> Void) { self.save = save }

    func install(in controller: WKUserContentController) {
        controller.add(self, contentWorld: Self.world, name: Self.handler)
        controller.addUserScript(WKUserScript(
            source: Self.script, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: Self.world
        ))
    }

    static func uninstall(from controller: WKUserContentController) {
        controller.removeScriptMessageHandler(forName: handler, contentWorld: world)
    }

    func restore(_ snapshot: String?, in view: WKWebView) async {
        previous = snapshot
        _ = try? await view.callAsyncJavaScript(
            "globalThis.noikosRestoreCardState(snapshot);", arguments: ["snapshot": snapshot ?? ""],
            in: nil, contentWorld: Self.world
        )
    }

    static func capture(in view: WKWebView) async {
        _ = try? await view.callAsyncJavaScript(
            "globalThis.noikosCaptureCardState();", arguments: [:], in: nil, contentWorld: world
        )
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let snapshot = message.body as? String,
              snapshot.utf8.count <= ArtifactStateStore.maximumBytes, snapshot != previous else { return }
        previous = snapshot
        save(snapshot)
    }

    private static let script = #"""
    (() => {
        const controls = 'input, textarea, select, details, output, [contenteditable="true"], [contenteditable="plaintext-only"], [data-noikos-persist="text"]';
        const privateField = [
            'input[type=password]', 'input[type=file]', 'input[type=hidden]',
            '[data-noikos-private]', '[autocomplete~="current-password"]', '[autocomplete~="new-password"]',
            '[autocomplete~="one-time-code"]', '[autocomplete^="cc-"]'
        ].join(',');
        const secret = /password|passwd|passcode|secret|token|api[_ -]?key|cvv|cvc|one[_ -]?time|парол/i;
        const attribute = 'data-noikos-card-state';
        const encode = new TextEncoder();
        const fieldLimit = 16000;
        const countLimit = 256;
        const byteLimit = 131072;
        let baseline = new Map();
        let ready = false;
        let captureTimer;

        function isPrivate(element) {
            return element.closest(privateField) !== null ||
                [element.id, element.getAttribute('name'), element.getAttribute('aria-label')]
                    .some(value => value && secret.test(value));
        }

        function locator(element) {
            if (element.id && document.getElementById(element.id) === element) return element.id;
            const path = [];
            while (element && element !== document.body && path.length < 48) {
                const parent = element.parentElement;
                if (!parent) return null;
                path.unshift(Array.prototype.indexOf.call(parent.children, element));
                element = parent;
            }
            return element === document.body ? path : null;
        }

        function signature(element) {
            return [element.localName, element.type || '', element.getAttribute('name') || ''].join(':');
        }

        function valueFor(element) {
            if (element.matches('input[type=checkbox], input[type=radio]'))
                return [element.checked, element.indeterminate];
            if (element.matches('select'))
                return [...element.selectedOptions].map(option => [option.index, option.value]);
            if (element.matches('details')) return element.open;
            if (element.matches('input, textarea')) return element.value;
            return element.textContent;
        }

        function fields() {
            const result = [];
            const hasPrivateControls = [...document.querySelectorAll('input, textarea, select')].some(element =>
                !element.matches('input[type=hidden]') && isPrivate(element));
            for (const element of document.querySelectorAll(controls)) {
                if (result.length >= countLimit) break;
                if (isPrivate(element) || element.matches('input[type=button], input[type=submit], input[type=reset], [readonly]')) continue;
                if (hasPrivateControls && element.matches('output, [data-noikos-persist="text"]')) continue;
                const route = locator(element);
                if (route === null) continue;
                const value = valueFor(element);
                if (JSON.stringify(value).length <= fieldLimit + 4096) result.push([route, signature(element), value]);
            }
            return result;
        }

        function setValue(element, value) {
            if (element.matches('input[type=checkbox], input[type=radio]')) {
                if (!Array.isArray(value)) return;
                element.checked = value[0] === true;
                element.indeterminate = value[1] === true;
            } else if (element.matches('select')) {
                if (!Array.isArray(value)) return;
                for (const option of element.options)
                    option.selected = value.some(entry => Array.isArray(entry) && entry[0] === option.index && entry[1] === option.value);
            } else if (element.matches('details')) {
                element.open = value === true;
            } else if (typeof value === 'string') {
                if (element.matches('input, textarea')) element.value = value;
                else element.textContent = value;
            }
        }

        function customState() {
            const root = document.documentElement;
            root.removeAttribute(attribute);
            document.dispatchEvent(new Event('noikos-card-capture'));
            const custom = root.getAttribute(attribute);
            root.removeAttribute(attribute);
            return custom;
        }

        globalThis.noikosCaptureCardState = () => {
            if (!ready) return;
            const custom = customState();
            const snapshot = custom === null ? {
                fields: fields().filter(entry => baseline.get(JSON.stringify(entry.slice(0, 2))) !== JSON.stringify(entry[2]))
            } : {custom};
            const data = JSON.stringify(snapshot);
            if (encode.encode(data).length <= byteLimit) window.webkit.messageHandlers.cardState.postMessage(data);
        };

        globalThis.noikosRestoreCardState = data => {
            let snapshot;
            try { snapshot = JSON.parse(data) || {}; } catch { snapshot = {}; }
            baseline = new Map(fields().map(entry => [JSON.stringify(entry.slice(0, 2)), JSON.stringify(entry[2])]));
            if (typeof snapshot.custom === 'string') {
                const root = document.documentElement;
                root.setAttribute(attribute, snapshot.custom);
                document.dispatchEvent(new Event('noikos-card-restore'));
                root.removeAttribute(attribute);
            } else {
                // A custom card can render calculated text in any HTML element.
                // Restore every field first so each calculation sees one consistent form.
                const changed = new Set();
                for (const entry of Array.isArray(snapshot.fields) ? snapshot.fields : []) {
                    if (!Array.isArray(entry) || entry.length !== 3) continue;
                    const [route, type, value] = entry;
                    const target = Array.isArray(route) ?
                        route.reduce((parent, index) => parent?.children[index], document.body) :
                        document.getElementById(route);
                    if (!target?.matches(controls) || isPrivate(target) || signature(target) !== type) continue;
                    const before = JSON.stringify(valueFor(target));
                    setValue(target, value);
                    if (target.matches('input, textarea, select, [contenteditable]') &&
                        !target.matches('input[type=button], input[type=submit], input[type=reset], [readonly]') &&
                        JSON.stringify(valueFor(target)) !== before) changed.add(target);
                }
                // Signal value changes only. Never replay a click or a submission.
                for (const target of changed) {
                    if (!target.isConnected || isPrivate(target) || target.matches('input[type=radio]:not(:checked)')) continue;
                    target.dispatchEvent(new Event('input', {bubbles: true}));
                    if (target.isConnected && target.matches('input, textarea, select'))
                        target.dispatchEvent(new Event('change', {bubbles: true}));
                }
            }
            ready = true;
        };

        function scheduleCapture() {
            if (!ready || captureTimer !== undefined) return;
            // Run after the page's own handlers and the browser's default action.
            captureTimer = setTimeout(() => {
                captureTimer = undefined;
                globalThis.noikosCaptureCardState();
            }, 0);
        }

        for (const type of ['input', 'change', 'click', 'submit', 'pointerup', 'keyup', 'toggle']) {
            document.addEventListener(type, event => {
                if (!event.isTrusted || (event.target instanceof Element && isPrivate(event.target))) return;
                scheduleCapture();
            }, true);
        }
        // A card can use this to checkpoint after an asynchronous update.
        document.addEventListener('noikos-card-state-changed', scheduleCapture);
        document.addEventListener('visibilitychange', () => {
            if (document.visibilityState === 'hidden' && captureTimer !== undefined) {
                clearTimeout(captureTimer);
                captureTimer = undefined;
                globalThis.noikosCaptureCardState();
            }
        });
    })();
    """#
}

/// Supply state hooks for the built-in scripts already embedded in conversations.
/// Only known source revisions receive code that refers to their private variables.
enum ArtifactStateAdapters {
    static func revision(of html: String, in scope: ArtifactStateScope?) -> String {
        if case .standalone = scope,
           let dataScript = html.range(of: #"<script id="artifact-data" type="application/octet-stream">"#),
           let end = html.range(of: "</script>", range: dataScript.upperBound..<html.endIndex) {
            // Standalone cards are rendered again with new defaults, for example a fresh draw.
            return ArtifactStateStore.revision(of: String(html[end.upperBound...]))
        }
        return ArtifactStateStore.revision(of: html)
    }

    static func prepare(_ html: String) -> String {
        guard let end = html.range(of: "</script>", options: .backwards),
              let start = html.range(of: "<script>", options: .backwards, range: html.startIndex..<end.lowerBound) else { return html }
        let script = html[start.upperBound..<end.lowerBound]
        let revision = ArtifactStateStore.revision(of: String(script))
        let adapter: String
        switch revision {
        case "e409c5dc63449af25b6a9f7256d1e30fd2dfc9fb38a72eac5f426b3993313f9a": adapter = expenses
        case "c0b295d8b37af042a5136408d2598797cbbe423c5e77f46f688c99fb6fba1a32": adapter = randomizer
        case "2d98d5bf4ffc7c48b4a6593251269625a13e4e0b7ee38a6417a66046f34aeda7": adapter = chart
        case "c353289060b7285bb5185ea11ced24931b3e2efb9f4a15d8ab65baa8c1316858": adapter = converter
        case "750ece55edf8d964aa11ea6b697ae3cde4b51d583715f033511b990d7c66659f": adapter = diagram
        case "ae7d153edf412303daaa11e03c36bc2d36235aab4e2b0c8cf01722cae404087d": adapter = recipes
        default: return html
        }

        let insertion = adapter == recipes ? end.lowerBound :
            (script.range(of: "})();", options: .backwards)?.lowerBound ?? end.lowerBound)
        var result = html
        result.insert(contentsOf: "\n" + hooks + "\n" + adapter + "\n", at: insertion)
        return result
    }

    private static let hooks = """
    function noikosPersistCard(capture, restore) {
        const attribute = 'data-noikos-card-state';
        document.addEventListener('noikos-card-capture', () => {
            document.documentElement.setAttribute(attribute, JSON.stringify(capture()));
        });
        document.addEventListener('noikos-card-restore', () => {
            const value = document.documentElement.getAttribute(attribute);
            if (value) restore(JSON.parse(value));
        });
    }
    """

    private static let expenses = """
    noikosPersistCard(() => ({
        mode, showNames, tip: !byID('tip-row').hidden,
        inputs: ['amount', 'people', 'tipPercent'].map(id => byID(id).value),
        payments: [...payments.querySelectorAll('.payment')].map(row => [...row.querySelectorAll('input')].map(input => input.value))
    }), state => {
        if (!modes.has(state.mode)) return;
        showNames = state.showNames === true;
        ['amount', 'people', 'tipPercent'].forEach((id, i) => { byID(id).value = state.inputs[i]; });
        showTip(state.tip === true);
        payments.replaceChildren();
        for (const [name, amount] of state.payments) addPayment(name, amount);
        updateRows();
        selectMode(state.mode);
    });
    """

    private static let randomizer = """
    noikosPersistCard(() => ({
        mode, unique, counts, inputs: ['items', 'min', 'max'].map(id => byID(id).value),
        result: ['caption', 'result', 'note'].map(id => byID(id).textContent),
        lines: [...byID('lines').children].map(item => ({
            heading: item.querySelector('b')?.textContent,
            text: [...item.childNodes].filter(node => node.nodeType === Node.TEXT_NODE).map(node => node.textContent).join('')
        }))
    }), state => {
        if (!Object.hasOwn(actions, state.mode)) return;
        Object.assign(counts, state.counts);
        ['items', 'min', 'max'].forEach((id, i) => { byID(id).value = state.inputs[i]; });
        unique = state.unique === true;
        byID('unique').setAttribute('aria-pressed', String(unique));
        selectMode(state.mode);
        show(...state.result, state.lines);
    });
    """

    private static let chart = """
    noikosPersistCard(() => ({
        current, editing: !editor.hidden, position: byID('position').value,
        inputs: ['numbers', 'name', 'unit'].map(id => byID(id).value),
        names: ['name', 'unit'].map(id => !byID(id).parentElement.hidden)
    }), state => {
        stopRendering?.();
        current = state.current;
        if (state.editing || !current) {
            showEditor();
            ['numbers', 'name', 'unit'].forEach((id, i) => { byID(id).value = state.inputs[i]; });
            ['name', 'unit'].forEach((id, i) => setField(id, state.names[i] === true));
        } else {
            showChart(current);
            const range = byID('position');
            range.value = state.position;
            range.dispatchEvent(new Event('input'));
        }
    });
    """

    private static let converter = """
    noikosPersistCard(() => {
        remember();
        return {mode, categoryState, remembered: [...remembered], ingredient: byID('ingredient').value};
    }, state => {
        if (!Object.hasOwn(categories, state.mode)) return;
        for (const [mode, category] of Object.entries(state.categoryState)) {
            if (Object.hasOwn(categories, mode) && Object.hasOwn(categories[mode], category))
                categoryState[mode] = category;
        }
        for (const [key, value] of state.remembered) remembered.set(key, value);
        byID('ingredient').value = state.ingredient;
        selectMode(state.mode);
    });
    """

    private static let diagram = """
    noikosPersistCard(() => ({
        heading, kind, source, fitMode, pan, priorSize, editing: !editor.hidden,
        draft: [byID('edit-title').value, kindField.value, sourceField.value],
        titleField: !byID('edit-title').parentElement.hidden
    }), state => {
        if (!Object.hasOwn(kinds, state.kind)) return;
        heading = state.heading;
        kind = state.kind;
        source = state.source;
        draw();
        if (!state.fitMode && active() && state.priorSize &&
            [state.pan.x, state.pan.y, state.pan.scale].every(Number.isFinite)) {
            const view = size();
            const previous = center(state.priorSize);
            const next = center(view);
            pan = {x: state.pan.x + next.x - previous.x, y: state.pan.y + next.y - previous.y, scale: state.pan.scale};
            fitMode = false;
            applyPan(view);
        }
        if (state.editing) {
            editor.hidden = false;
            viewport.hidden = byID('dock').hidden = byID('edit').hidden = true;
            byID('edit-title').value = state.draft[0];
            kindField.value = state.draft[1];
            sourceField.value = state.draft[2];
            showTitleField(state.titleField === true);
        }
    });
    """

    private static let recipes = """
    noikosPersistCard(() => ({
        active, portions, checked: [...checked], explicitDish, explicitIngredients, listOffset,
        ingredient: $('ingredients').value, offset: scrollPane.scrollTop,
        recipe: $('detail').hidden ? null : selected?.id, pantryRoots
    }), state => {
        if (!order.includes(state.active)) return;
        active = state.active;
        portions = state.portions;
        checked.clear();
        for (const key of state.checked) checked.add(key);
        explicitDish = state.explicitDish === true;
        explicitIngredients = state.explicitIngredients === true;
        $('ingredients').value = state.ingredient;
        filterCatalog();
        const recipe = recipesByID.get(state.recipe);
        if (recipe) {
            openRecipe(recipe, undefined, state.pantryRoots);
            document.activeElement?.blur();
        } else {
            $('catalog').hidden = false;
            $('detail').hidden = true;
        }
        listOffset = state.listOffset;
        scrollPane.scrollTop = state.offset;
    });
    """
}
