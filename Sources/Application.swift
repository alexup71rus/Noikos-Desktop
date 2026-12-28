import AppKit
import Combine
import SwiftUI

// Each open menu owns its observation, including the companion's context menu.
@MainActor
private final class ScreenCommentsMenuItem: NSMenuItem {
    var statusUpdates: AnyCancellable?
}

@main
@MainActor
enum SuperGemDesktopApplication {
    static func main() {
        // Packaging validates the signed resources using the same decoders as the app.
        if CommandLine.arguments.dropFirst().elementsEqual(["--validate-defaults"]) {
            _ = VoiceDefaults.shared
            _ = HistoryDefaults.current
            _ = ScreenCommentDefaults.current
            _ = ScreenCaptureDefaults.current
            _ = GPTLiveScreenInstructions.shared
            return
        }
        let application = NSApplication.shared
        let controller = ApplicationController()
        application.setActivationPolicy(.accessory)
        application.delegate = controller
        withExtendedLifetime(controller) { application.run() }
    }
}

enum QuickPanelLayout {
    static let width: CGFloat = 394
    static let top: CGFloat = 9
    static let bottom: CGFloat = 12
    static let side: CGFloat = 12
    static let header: CGFloat = 32
    static let gap: CGFloat = 6
    static let initialControls: CGFloat = 41

    static func size(available: CGSize, controls: CGFloat, transcript: CGFloat?) -> CGSize {
        let body = transcript.map { $0 + gap } ?? 0
        let height = top + header + gap + controls + bottom + body
        return CGSize(width: min(available.width - 16, width),
                      height: min(available.height - 16, 650, height))
    }
}

final class QuickPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    var dismiss: (() -> Void)?

    override func cancelOperation(_ sender: Any?) { dismiss?() }

    func position(below button: NSStatusBarButton) {
        guard let source = button.window, let screen = source.screen ?? NSScreen.main else { return }
        let anchor = source.convertToScreen(button.convert(button.bounds, to: nil))
        let visible = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        let x = min(max(visible.minX, anchor.midX - frame.width / 2), visible.maxX - frame.width)
        let top = min(visible.maxY, anchor.minY - 5)
        setFrameTopLeftPoint(NSPoint(x: x.rounded(), y: top.rounded()))
    }
}

@MainActor
final class ApplicationController: NSObject, NSApplicationDelegate, ObservableObject, NSWindowDelegate {
    private(set) lazy var workspace = DesktopWorkspace(models: ModelCatalog(), skills: SkillLibrary(), hub: ToolHub())
    private(set) lazy var localServer = LocalModelServer(workspace: workspace)
    private let menuGem = MenuBarGem()
    private var statusItem: NSStatusItem!
    private var chatWindow: NSWindow?
    private var panel: QuickPanel?
    private var settingsWindow: NSWindow?
    // Keep an explicit list: hidden/minimized windows still belong in the Dock.
    // Voice controls, the menu extra and the companion never enter this list.
    private var desktopWindows: [NSWindow] = []
    private var observations = Set<AnyCancellable>()
    private var panelObservers = Set<AnyCancellable>()
    private var closing = false
    private var eventMonitor: Any?
    private var transcriptHeight: CGFloat = 135
    private var quickControlsHeight = QuickPanelLayout.initialControls
    let voice = VoiceInput()
    let voiceShortcut = VoiceShortcut()
    private(set) lazy var companion = DesktopCompanion()
    let voices = VoiceLibrary()
    lazy var dialogue = VoiceDialogue(input: TinyASRInput(), output: VoiceOutput(library: voices), ducking: .shared)
    let voicePointer = VoicePointer()
    let generalSettings = GeneralSettings()
    @Published var preferences = PreferencesPage.general
    @Published var modelSource = ModelSource.recommended

    convenience init(workspace: DesktopWorkspace, dialogue: VoiceDialogue, companion: DesktopCompanion? = nil) {
        self.init()
        self.workspace = workspace
        self.dialogue = dialogue
        if let companion {
            self.companion = companion
            observeCompanion()
        }
    }

    private func observeCompanion() {
        companion.app = self
        companion.$enabled.removeDuplicates().sink { [weak self] visible in
            self?.dialogue.screenComments.companionVisible = visible
        }.store(in: &observations)
        dialogue.screenComments.connect(to: workspace, dialogue: dialogue)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let launchedAtLogin = GeneralSettings.launchedAtLogin(NSAppleEventManager.shared().currentAppleEvent)
        generalSettings.$appearance.removeDuplicates().sink { appearance in
            NSApp.appearance = appearance.appKitAppearance
        }.store(in: &observations)
        do {
            try FileManager.default.createDirectory(at: DesktopPaths.root, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { NSApp.presentError(error) }
        NSApp.mainMenu = makeMenu()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePanel)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.setAccessibilityLabel("SuperGem")
        }
        if workspace.models.isRemote { modelSource = .cloud }
        else if !workspace.models.installed.isEmpty { modelSource = .local }
        voice.$listening.combineLatest(ScreenSnapshot.sessionAvailable)
            .map { !$0 && $1 }.removeDuplicates()
            .sink { [weak self] in self?.dialogue.screenComments.canObserve = $0 }
            .store(in: &observations)
        dialogue.$stage.filter { $0 == .starting }.sink { [weak self] _ in
            self?.companion.resetVoiceReply()
        }.store(in: &observations)
        dialogue.replyProse.sink { [weak self] text in
            self?.companion.voiceReplyCaption(text)
        }.store(in: &observations)
        dialogue.$caption.removeDuplicates().sink { [weak self] value in
            guard let self else { return }
            self.companion.subtitle(value.text, reply: value.reply)
            guard self.dialogue.active, !value.text.isEmpty else { return }
            if !value.reply { self.companion.resetVoiceReply() }
            else if self.dialogue.usesGPTLive { self.companion.voiceReplyCaption(value.text) }
        }.store(in: &observations)
        dialogue.$enabled.removeDuplicates().sink { [weak self] enabled in
            guard let self else { return }
            if enabled {
                self.voiceShortcut.start(onPress: { [weak self] in self?.startHold(.shortcut) },
                                         onRelease: { [weak self] in self?.releaseShortcut() },
                                         onCancel: { [weak self] in self?.cancelShortcut() })
            } else {
                self.voiceShortcut.stop()
            }
        }.store(in: &observations)
        dialogue.$stage.filter { $0 == .off }.sink { [weak self] _ in
            self?.voicePointer.stop()
        }.store(in: &observations)
        workspace.$tab.sink { [weak self] tab in self?.watch(tab.chat) }.store(in: &observations)
        // The initial tab emission ends any previous dialogue, including its timer.
        observeCompanion()
        companion.restore()
        let volumes = NSWorkspace.shared.notificationCenter
        volumes.publisher(for: NSWorkspace.didMountNotification)
            .merge(with: volumes.publisher(for: NSWorkspace.didUnmountNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.workspace.models.refreshDirectories() }
            .store(in: &observations)
        volumes.publisher(for: NSWorkspace.willSleepNotification)
            .merge(with: volumes.publisher(for: NSWorkspace.sessionDidResignActiveNotification))
            .sink { [weak self] _ in self?.dialogue.end() }.store(in: &observations)
        localServer.launch()
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.resizePanel(); self?.companion.resize() }.store(in: &observations)
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            if self?.voiceShortcut.isRecording == true { return event }
            if self?.handleDialogueKey(event) == true { return nil }
            guard event.type == .keyDown else { return event }
            guard let self, event.window?.attachedSheet == nil, !event.isARepeat,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command else { return event }
            switch event.charactersIgnoringModifiers {
            case ",": self.openSettings(self.preferences)
            case "n": self.startChat()
            case "w": self.closeActiveWindow()
            case "q": NSApp.terminate(nil)
            default: return event
            }
            return nil
        }
        if !launchedAtLogin && !CommandLine.arguments.contains("--background") { showMain() }
    }

    private func watch(_ chat: ChatSession) {
        panelObservers.removeAll()
        dialogue.end()
        companion.resetVoiceReply()
        voice.stop()
        // Playback already publishes its own level. Only observe the other meter during input.
        let inputLevel = dialogue.levels.filter { [weak dialogue] _ in dialogue?.speechLevels.value == nil }
            .prepend(dialogue.level)
        let speech = dialogue.$stage.combineLatest(inputLevel, dialogue.speechLevels, dialogue.$preparingPreview)
        chat.$busy.combineLatest(voice.$listening, speech, chat.$approval)
            .sink { [weak self] busy, dictating, state, approval in
                guard let self else { return }
                let (stage, level, speechLevel, preparing) = state
                if approval != nil { self.companion.update(.attention) }
                else if let speechLevel { self.companion.update(.speaking, level: speechLevel) }
                else if preparing { self.companion.update(.thinking) }
                else if stage == .ready { self.companion.update(.ready) }
                else if dictating || stage == .listening || stage == .starting { self.companion.update(.listening, level: level) }
                else if busy || stage == .waiting || stage == .finishing || stage == .speaking { self.companion.update(.thinking) }
                else { self.companion.update(.idle) }
            }.store(in: &panelObservers)
        chat.$busy.removeDuplicates().dropFirst().filter { !$0 }.receive(on: DispatchQueue.main)
            .sink { [weak self, weak chat] _ in
                if self?.dialogue.active == false, let last = chat?.items.last, !last.user,
                   last.problem == nil, last.interruption == nil { self?.companion.completedTextReply(last.text, id: last.id) }
            }.store(in: &panelObservers)
        dialogue.replyCompleted.sink { [weak self] in self?.companion.completedVoiceReply() }
            .store(in: &panelObservers)
        let voiceStatus = dialogue.$stage.combineLatest(dialogue.$shortcutError, dialogue.$progressText,
                                                        dialogue.screenComments.$state.removeDuplicates())
        chat.$busy.combineLatest(chat.$approval, voiceStatus, voice.$listening)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] busy, approval, status, dictating in
                guard let self, let button = self.statusItem.button else { return }
                let (stage, shortcutError, progress, screen) = status
                let state: (String?, String)
                if approval != nil { state = ("questionmark.circle.fill", "SuperGem ждёт подтверждения") }
                else if dictating { state = ("mic.fill", "Диктовка") }
                else if let shortcutError, stage == .off, !busy { state = ("mic.slash.fill", shortcutError) }
                else if stage == .off && !busy && screen.active {
                    state = (screen == .checking ? "macwindow" : nil,
                             "Комментарии к экрану · " + screen.title)
                }
                else {
                    state = switch stage {
                    case .listening: (self.dialogue.symbol, self.dialogue.usesGPTLive ? "GPT Live · Слушаю" : "Слушаю")
                    case .speaking: ("speaker.wave.2.fill", progress ?? "Озвучиваю ответ")
                    case .waiting, .finishing: (nil, progress ?? "Готовлю ответ")
                    case .starting: ("waveform", "Включаю микрофон")
                    case .ready: ("pause.circle", "Разговор по кнопке")
                    case .off: (nil, busy ? "SuperGem отвечает…" : "SuperGem")
                    }
                }
                let waiting = busy || stage == .waiting || stage == .finishing
                self.menuGem.display(on: button, waiting: waiting, symbol: state.0, label: state.1,
                                     watching: screen.active && stage == .off)
                button.toolTip = state.1 + (stage == .off ? "" : " · Правая кнопка — меню разговора")
                self.resizePanel()
            }.store(in: &panelObservers)
        chat.$items.map(\.isEmpty).removeDuplicates().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.resizePanel() }.store(in: &panelObservers)
        chat.$skillDraft.compactMap { $0?.id }.receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.showMain() }.store(in: &panelObservers)
    }

    @objc func togglePanel() {
        if NSApp.currentEvent?.type == .rightMouseUp || NSApp.currentEvent?.modifierFlags.contains(.control) == true {
            guard let button = statusItem.button else { return }
            let menu = statusMenu()
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.maxY), in: button)
            return
        }
        if panel?.isVisible == true { hidePanel(); return }
        showPanel()
    }

    func statusMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(action("Открыть SuperGem", #selector(showMain), ""))
        menu.addItem(action("Новый чат", #selector(startChat), "n"))
        menu.addItem(.separator())
        let character = action("Показывать персонажа", #selector(setCompanionVisibility(_:)), "")
        character.state = companion.enabled ? .on : .off
        menu.addItem(character)
        addConversationControls(to: menu)
        menu.addItem(.separator())
        menu.addItem(action("Настройки…", #selector(showSettings), ","))
        menu.addItem(action("Завершить SuperGem", #selector(quit), "q"))
        return menu
    }

    @objc private func setCompanionVisibility(_ sender: NSMenuItem) {
        let desired = sender.state != .on
        if companion.enabled != desired { companion.enabled = desired }
    }

    @objc private func setCompanionClickThrough(_ sender: NSMenuItem) {
        guard companion.enabled else { return }
        companion.clickThrough = sender.state != .on
    }

    func addLiveControl(to menu: NSMenu) {
        guard dialogue.enabled else { return }
        if dialogue.active {
            menu.addItem(action("Завершить разговор", #selector(endLiveFromMenu), ""))
        } else if workspace.blocked || (!dialogue.usesGPTLive && workspace.models.checkingModel) {
            let item = menu.addItem(withTitle: "Начать Live", action: nil, keyEquivalent: "")
            item.subtitle = "Дождитесь завершения текущей операции"
        } else {
            menu.addItem(action("Начать Live", #selector(startLiveFromMenu), ""))
        }
    }

    func addConversationControls(to menu: NSMenu) {
        if companion.enabled {
            let clicks = action("Пропускать клики", #selector(setCompanionClickThrough(_:)), "")
            clicks.state = companion.clickThrough ? .on : .off
            clicks.toolTip = "Чтобы снова перемещать персонажа, снимите галочку в меню SuperGem."
            menu.addItem(clicks)
        }
        addLiveControl(to: menu)
        if dialogue.enabled && dialogue.usesGPTLive {
            // Always show the destination before opting in to sending a full display to OpenAI.
            let live = dialogue.liveScreen
            let item = action("Просмотр экрана в GPT Live…", #selector(openVoiceSettings), "")
            item.subtitle = !live.enabled ? "Выключен" : (live.hasAccess ? "По просьбе · OpenAI" : "Нет доступа к экрану")
            menu.addItem(item)
            return
        }
        let comments = dialogue.screenComments
        comments.refreshAccess()
        let item = ScreenCommentsMenuItem(title: "Комментарии к экрану", action: #selector(setScreenComments(_:)), keyEquivalent: "")
        item.target = self
        item.state = comments.enabled ? .on : .off
        item.subtitle = screenCommentSubtitle()
        item.statusUpdates = comments.objectWillChange
            .merge(with: dialogue.$stage.dropFirst().map { _ in () })
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] in
                guard let self, let item else { return }
                let subtitle = self.screenCommentSubtitle()
                if item.subtitle != subtitle { item.subtitle = subtitle }
            }
        menu.addItem(item)
        if comments.isPaused {
            menu.addItem(action("Возобновить комментарии", #selector(resumeScreenComments), ""))
        }
    }

    private func screenCommentSubtitle() -> String {
        let comments = dialogue.screenComments
        let availability = ScreenCommentsAvailability(comments: comments, dialogue: dialogue, companion: companion,
                                                      models: workspace.models, chat: workspace.chat)
        if availability.issue == nil, comments.state == .waiting,
           let last = comments.lastCheck, let next = comments.nextCheck {
            return last + "  →  " + next.formatted(date: .omitted, time: .standard)
        }
        return availability.summary
    }

    // Apply the action the user saw. The state may change while AppKit tracks a menu.
    @objc private func setScreenComments(_ sender: NSMenuItem) {
        dialogue.screenComments.enabled = sender.state != .on
    }

    @objc private func resumeScreenComments() {
        if dialogue.screenComments.isPaused { dialogue.screenComments.setPause(0) }
    }

    @objc private func startLiveFromMenu() {
        if !dialogue.active && dialogue.enabled { beginConversation(.live) }
    }

    @objc private func endLiveFromMenu() {
        if dialogue.active { dialogue.end() }
    }

    @objc func toggleDialogue() {
        if dialogue.active { dialogue.end(); return }
        beginConversation(.live)
    }

    private func beginConversation(_ activation: VoiceDialogue.Activation) {
        guard !closing, !workspace.blocked, dialogue.usesGPTLive || !workspace.models.checkingModel else { return }
        guard dialogue.enabled else { openSettings(.voice); return }
        if activation == .shortcut {
            // Background dictation must leave the frontmost application untouched.
            guard dialogue.usesGPTLive ? workspace.models.liveProvider(id: dialogue.liveProviderID) != nil
                                      : workspace.models.hasSelection else { return }
        } else if dialogue.usesGPTLive {
            guard workspace.models.liveProvider(id: dialogue.liveProviderID) != nil else { openSettings(.voice); return }
        } else if !workspace.models.hasSelection { openSettings(.models); return }
        voice.stop()
        dialogue.begin(in: workspace, activation: activation)
    }

    func startHold(_ source: VoiceDialogue.Activation) {
        guard !closing, dialogue.enabled, source != .live, !dialogue.holding else { return }
        if dialogue.takeOverReply(source) { return }
        if dialogue.active {
            // A held key must never inherit an open microphone from Live.
            if dialogue.automatic || dialogue.stage == .speaking || dialogue.stage == .waiting {
                dialogue.end()
            } else { return }
        }
        guard !workspace.blocked else { return }
        beginConversation(source)
    }

    func releaseShortcut() {
        guard dialogue.holding, dialogue.activation == .shortcut else { return }
        dialogue.finishPhrase()
    }

    func cancelShortcut() {
        guard dialogue.holding, dialogue.activation == .shortcut else { return }
        dialogue.end()
    }

    private func handleDialogueKey(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, dialogue.active, let window = event.window,
              (window === chatWindow || window === panel), window.attachedSheet == nil,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return false }
        if let editor = window.firstResponder as? NSTextView, editor.isEditable { return false }
        if event.keyCode == 53 { dialogue.end(); return true }
        if event.keyCode == 36 && dialogue.stage == .listening && dialogue.automatic && !dialogue.usesGPTLive {
            dialogue.finishPhrase()
            return true
        }
        return false
    }

    func showPanel() {
        if chatWindow?.attachedSheet != nil { showMain(); return }
        if panel == nil {
            let window = QuickPanel(contentRect: .init(origin: .zero, size: QuickPanelLayout.size(
                available: .init(width: 640, height: 720), controls: quickControlsHeight, transcript: nil)),
                                    styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            window.isFloatingPanel = true
            window.isReleasedWhenClosed = false
            window.hidesOnDeactivate = false
            window.canHide = false
            window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = true
            window.dismiss = { [weak self] in self?.hidePanel() }
            window.delegate = self
            panel = window
        }
        guard let panel else { return }

        let content = NSHostingView(rootView: QuickChat(workspace: workspace).environmentObject(self))
        content.sizingOptions = []
        panel.contentView = content
        resizePanel()
        panel.makeKeyAndOrderFront(nil)
        workspace.focus += 1
    }

    func fitTranscript(_ height: CGFloat) {
        let next = min(512, max(125, ceil(height) + 10))
        guard next != transcriptHeight else { return }
        transcriptHeight = next
        resizePanel()
    }

    func fitQuickControls(_ height: CGFloat) {
        let measured = ceil(height)
        guard measured > 0, measured != quickControlsHeight, panel?.contentView != nil else { return }
        quickControlsHeight = measured
        resizePanel()
    }

    func resizePanel() {
        guard let panel else { return }
        let button = statusItem?.button
        let chat = workspace.chat
        let available = button?.window?.screen?.visibleFrame.size ?? .init(width: 640, height: 720)
        let size = QuickPanelLayout.size(available: available, controls: quickControlsHeight,
                                         transcript: chat.items.isEmpty || (dialogue.active && dialogue.usesGPTLive) ? nil : transcriptHeight)
        if panel.frame.size != size { panel.setContentSize(size) }
        if let button { panel.position(below: button) }
        panel.invalidateShadow()
    }

    func hidePanel() {
        guard let panel, panel.isVisible else { return }
        voice.stop()
        panel.orderOut(nil)
        panel.contentView = nil
        quickControlsHeight = QuickPanelLayout.initialControls
        transcriptHeight = 135
    }

    func windowDidResignKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        voicePointer.cancelIfTracking(window: window, dialogue: dialogue)
        guard window === panel else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let panel = self.panel, !panel.isKeyWindow, panel.attachedSheet == nil,
                  NSApp.modalWindow == nil, NSApp.keyWindow?.isKind(of: NSOpenPanel.self) != true else { return }
            self.hidePanel()
        }
    }

    private func bringForward(_ window: NSWindow) {
        if !desktopWindows.contains(window) { desktopWindows.append(window) }
        updateDock()
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        updateSettingsLevel()
        var top = window
        while let sheet = top.attachedSheet { top = sheet }
        if top !== window { top.makeKeyAndOrderFront(nil) }
        NSApp.activate()
    }

    // Attaching Settings as a child makes AppKit drag both windows synchronously.
    // Elevate it only inside the active app, leaving sheets of the chat accessible.
    private func updateSettingsLevel() {
        guard let settingsWindow else { return }
        let aboveChat = NSApp.isActive && chatWindow?.isVisible == true && chatWindow?.attachedSheet == nil
        let level = aboveChat ? NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue + 1) : .normal
        if settingsWindow.level != level { settingsWindow.level = level }
    }

    func applicationDidBecomeActive(_ notification: Notification) { updateSettingsLevel() }
    func applicationWillResignActive(_ notification: Notification) { settingsWindow?.level = .normal }
    func windowDidDeminiaturize(_ notification: Notification) { updateSettingsLevel() }

    func windowWillBeginSheet(_ notification: Notification) {
        if notification.object as? NSWindow === chatWindow { settingsWindow?.level = .normal }
    }

    func windowDidEndSheet(_ notification: Notification) { updateSettingsLevel() }

    private func updateDock() {
        guard !closing, NSApp.delegate === self else { return }
        let policy: NSApplication.ActivationPolicy = desktopWindows.isEmpty ? .accessory : .regular
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, let index = desktopWindows.firstIndex(of: window) else { return }
        desktopWindows.remove(at: index)
        desktopWindows.append(window)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        voicePointer.cancelIfTracking(window: window, dialogue: dialogue)
        if window === chatWindow {
            settingsWindow?.level = .normal
            voice.stop()
        }
        if window === settingsWindow { dialogue.stopPreview() }
        if let index = desktopWindows.firstIndex(of: window) {
            desktopWindows.remove(at: index)
            // Let AppKit finish closing sheets and ordering the window out first.
            DispatchQueue.main.async { [weak self] in self?.updateDock() }
        }
    }

    @objc func showMain() {
        hidePanel()
        if let settingsWindow, settingsWindow.attachedSheet != nil {
            bringForward(settingsWindow)
            return
        }
        if chatWindow == nil {
            let window = DesktopChat.makeWindow(workspace: workspace, app: self)
            window.delegate = self
            window.center()
            window.setFrameAutosaveName("SuperGem Main")
            chatWindow = window
        }
        if let chatWindow { bringForward(chatWindow) }
        workspace.focus += 1
    }

    @objc private func showSettings() { openSettings(preferences) }
    @objc private func openVoiceSettings() { openSettings(.voice) }

    func openSettings(_ page: PreferencesPage, source: ModelSource? = nil) {
        hidePanel()
        if let settingsWindow, settingsWindow.attachedSheet != nil {
            bringForward(settingsWindow)
            return
        }
        if page == .models {
            modelSource = source ?? (workspace.models.isRemote ? .cloud :
                (workspace.models.installed.isEmpty ? .recommended : .local))
        }
        preferences = page
        if settingsWindow == nil {
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 858, height: 632),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.title = "Настройки SuperGem"
            window.delegate = self
            window.toolbarStyle = .unified
            window.isReleasedWhenClosed = false
            let initialFrame = window.frame
            let content = NSHostingController(rootView: DesktopPreferences(workspace: workspace).environmentObject(self))
            content.sizingOptions = []
            window.contentViewController = content
            window.minSize = .init(width: 738, height: 498)
            window.setFrame(initialFrame, display: false)
            window.center()
            window.setFrameAutosaveName("SuperGem Settings")
            settingsWindow = window
        }
        if let settingsWindow { bringForward(settingsWindow) }
    }

    func openCard(_ id: String) {
        Task {
            do { present(try await workspace.chat.openCard(id)) }
            catch { workspace.message = error.localizedDescription }
        }
    }

    func present(_ card: Artifact) {
        hidePanel()
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 540, height: min(660, max(490, card.height))),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = card.title
        window.minSize = .init(width: 402, height: 385)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: ArtifactCard(card: card, expanded: true).environmentObject(self))
        host.sizingOptions = []
        window.contentView = host
        window.center()
        window.delegate = self
        bringForward(window)
    }

    @objc func startChat() {
        guard !workspace.blocked else { NSSound.beep(); return }
        if panel?.isVisible != true { showMain() }
        voice.stop()
        dialogue.end()
        Task { await workspace.newChat() }
    }

    @objc private func closeActiveWindow() {
        if panel?.isKeyWindow == true { hidePanel() }
        else { NSApp.keyWindow?.performClose(nil) }
    }

    @objc func quit() { NSApp.terminate(nil) }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let window = desktopWindows.last(where: { $0.attachedSheet != nil }) ?? desktopWindows.last {
            bringForward(window)
        } else {
            showMain()
        }
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if closing { return .terminateLater }
        closing = true
        panelObservers.removeAll()
        menuGem.stop()
        voicePointer.stop()
        voiceShortcut.stop()
        workspace.modelMemory.stop()
        localServer.shutdown()
        companion.dismiss()
        dialogue.screenComments.canObserve = false
        dialogue.end()
        VoiceDucking.shared.endAll()
        voice.stop()
        workspace.chat.stop()
        workspace.hub.mcp.shutdown()
        Task {
            await workspace.engine.shutdown()
            await voices.stopSynthesis()
            await workspace.chat.saveForBackground()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func action(_ title: String, _ selector: Selector, _ key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
        item.target = self
        return item
    }

    private func makeMenu() -> NSMenu {
        let bar = NSMenu()
        let app = NSMenu()
        app.addItem(action("Настройки…", #selector(showSettings), ","))
        app.addItem(.separator())
        app.addItem(action("Завершить SuperGem", #selector(quit), "q"))
        let file = NSMenu(title: "Файл")
        file.addItem(action("Новый чат", #selector(startChat), "n"))
        file.addItem(action("Закрыть окно", #selector(closeActiveWindow), "w"))
        let edit = NSMenu(title: "Правка")
        edit.addItem(withTitle: "Отменить", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Повторить", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Вырезать", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Скопировать", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Вставить", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Выбрать всё", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        for submenu in [app, file, edit] {
            let item = NSMenuItem()
            item.submenu = submenu
            bar.addItem(item)
        }
        return bar
    }
}
