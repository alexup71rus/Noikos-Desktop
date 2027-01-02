import AppKit
import Combine
import SwiftUI
#if canImport(NoikosSearchKit)
import NoikosSearchKit
#endif

@main
@MainActor
enum NoikosDesktopApplication {
    static func main() {
        // Packaging validates the signed resources using the same decoders as the app.
        if CommandLine.arguments.dropFirst().elementsEqual(["--validate-defaults"]) {
            _ = VoiceDefaults.shared
            _ = HistoryDefaults.current
            _ = ContextWindow.initial
            _ = AssistantRole.standard
            _ = RecommendedModels.current
            _ = ChatDefaults.current
            _ = ScreenRequestDefaults.current
            _ = ScreenCaptureDefaults.current
            _ = CompanionGaze.Settings.current
            guard NoikosCat.coat != nil, NoikosMark.image?.isValid == true else {
                FileHandle.standardError.write(Data("Bundled Noikos-Fur.png or Noikos.svg failed validation.\n".utf8))
                exit(1)
            }
            _ = GPTLiveScreenInstructions.shared
            // Exercise the signed companion executable at its actual bundle location.
            guard (try? GGUFChatTemplate("{% for m in messages %}{{ m.role }}:{{ m.content }}{% endfor %}")) != nil else {
                FileHandle.standardError.write(Data("Bundled GGUF chat renderer failed validation.\n".utf8))
                exit(1)
            }
            return
        }
        // On a fresh install / portable drive launch, hydrate non-secret preferences
        // from Settings.json before controllers read UserDefaults.
        DesktopPreferenceMigration.relocatePaths(in: .standard)
        DesktopPreferenceMigration.migrateWindowFrames(in: .standard)
        _ = PortableSettings.restoreIfFresh(into: .standard, from: DesktopPaths.root)
        let application = NSApplication.shared
        let controller = ApplicationController()
        application.setActivationPolicy(.accessory)
        application.delegate = controller
        withExtendedLifetime(controller) { application.run() }
    }
}

@MainActor
final class ApplicationController: NSObject, NSApplicationDelegate, ObservableObject, NSWindowDelegate {
    private(set) lazy var workspace = DesktopWorkspace(models: ModelCatalog(), skills: SkillLibrary(), hub: ToolHub())
    private(set) lazy var chatArtifactCards = ChatArtifactCards(stateStore: workspace.artifactStateStore)
    private(set) lazy var localServer = LocalModelServer(workspace: workspace)
    private let menuIcon = MenuBarIcon()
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
    private let keyboardFocus = DesktopKeyboardFocus()
    private var transcriptHeight: CGFloat = 135
    private var quickControlsHeight = QuickPanelLayout.initialControls
    let voice = VoiceInput()
    let voiceShortcut = VoiceShortcut()
    private(set) lazy var companion = DesktopCompanion()
    let voices = VoiceLibrary()
    let recognition = GigaAMLibrary()
    lazy var dialogue: VoiceDialogue = {
        let files = recognition.files
        return VoiceDialogue(input: TinyASRInput(), output: VoiceOutput(library: voices),
                             gigaAMInput: files.makeInput(), gigaAMAvailable: { files.installed }, ducking: .shared)
    }()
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
        dialogue.screenViewing.connect(to: workspace, dialogue: dialogue)
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        ReminderNotificationDelegate.install()
    }

    private func startReminders() {
        let store = workspace.hub.reminders
        store.onOpen = { [weak self] id in
            Task { @MainActor in
                guard let self else { return }
                if let id {
                    await self.workspace.select(id)
                    if self.workspace.tab.id == id { self.showMain(); return }
                }
                self.workspace.hub.reminders.showsReminders = true
                self.openSettings(.facts)
            }
        }
        workspace.reminderConversation.speak = { [weak self] text in
            self?.dialogue.speakReminder(text)
        }
        store.connectNotifications()
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak store] _ in store?.notifications?.checkDue() }
            .store(in: &observations)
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
        Task.detached(priority: .background) {
            _ = StorageMaintenance.cleanOrphanedTemporaryFiles()
            GigaAMFiles().cleanOrphanedDownloads()
        }
#if canImport(NoikosSearchKit)
        NoikosNews.setActive(true, database: PublicTools.indexURL)
#endif
        NSApp.mainMenu = makeMenu()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePanel)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.setAccessibilityLabel("Noikos")
        }
        if workspace.models.isRemote { modelSource = .cloud }
        else if !workspace.models.installed.isEmpty { modelSource = .local }
        voice.$listening.removeDuplicates()
            .sink { [weak self] in self?.dialogue.screenViewing.dictating = $0 }
            .store(in: &observations)
        ScreenSnapshot.sessionAvailable.removeDuplicates()
            .sink { [weak self] in self?.dialogue.screenViewing.sessionAvailable = $0 }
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
        startReminders()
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
        let inputEvents: NSEvent.EventTypeMask = [.keyDown, .keyUp, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: inputEvents) { [weak self] event in
            self?.keyboardFocus.handle(event)
            guard event.type == .keyDown || event.type == .keyUp else { return event }
            if self?.voiceShortcut.isRecording == true { return event }
            if self?.handleDialogueKey(event) == true { return nil }
            guard event.type == .keyDown else { return event }
            guard let self, event.window?.attachedSheet == nil, !event.isARepeat,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command else { return event }
            return self.handleMenuShortcut(event.charactersIgnoringModifiers) ? nil : event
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
                self.menuIcon.speechLevel = speechLevel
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
        let screen = dialogue.screenViewing
        let commentStatus = screen.$comments.map { session -> AnyPublisher<(Bool, ScreenCommentary.Pause?), Never> in
            guard let session else { return Just((false, nil as ScreenCommentary.Pause?)).eraseToAnyPublisher() }
            return session.$pause.map { (true, $0) }.eraseToAnyPublisher()
        }.switchToLatest()
        let sharing = screen.$alongside.combineLatest(commentStatus)
        let voiceStatus = dialogue.$stage.combineLatest(dialogue.$shortcutError, dialogue.$progressText, sharing)
        let response = chat.$busy.combineLatest(chat.writingReply)
        response.combineLatest(chat.$approval, voiceStatus, voice.$listening)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] response, approval, status, dictating in
                let (busy, writing) = response
                guard let self, let button = self.statusItem.button else { return }
                let (stage, shortcutError, progress, (alongside, (comments, pause))) = status
                let state: (MenuBarIcon.State, String)
                if approval != nil { state = (.approval, "Noikos ждёт подтверждения") }
                else if dictating { state = (.listening, "Диктовка") }
                else if let shortcutError, stage == .off, !busy { state = (.muted, shortcutError) }
                else if case .failed(let reason) = pause, stage == .off, !busy { state = (.approval, reason) }
                else {
                    state = switch stage {
                    case .listening: (.listening, self.dialogue.usesGPTLive ? "GPT Live · Слушаю" : "Слушаю")
                    case .speaking: (.speaking, progress ?? "Озвучиваю ответ")
                    case .waiting, .finishing: (.thinking, progress ?? "Готовлю ответ")
                    case .starting: (.listening, "Включаю микрофон")
                    case .ready: (.ready, "Разговор по кнопке")
                    case .off where busy && writing: (.writing, "Noikos пишет ответ…")
                    case .off where busy: (.thinking, "Noikos думает…")
                    case .off: (.idle, "Noikos")
                    }
                }
                let sharing = alongside != nil || (comments && pause == nil)
                let label = [state.1, alongside != nil ? "Побыть рядом" : nil,
                             comments ? "Комментарии к экрану" : nil,
                             pause == .waitingForReply ? pause?.title : nil].compactMap { $0 }.joined(separator: " · ")
                self.menuIcon.display(on: button, state: state.0, label: label, alongside: sharing)
                button.toolTip = state.0 == .idle && !sharing && !comments ? nil : label
                self.resizePanel()
            }.store(in: &panelObservers)
        chat.$items.map(\.isEmpty).combineLatest(chat.$historyPreview.map { $0?.isEmpty == false },
                                               chat.$spokenComments.map { $0 != nil })
            .map { !$0 || $1 || $2 }
            .removeDuplicates().receive(on: DispatchQueue.main)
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

    @objc func toggleDialogue() {
        if dialogue.active { dialogue.end(); return }
        beginConversation(.live)
    }

    private func beginConversation(_ activation: VoiceDialogue.Activation) {
        guard !closing, !workspace.blocked, dialogue.usesGPTLive || !workspace.chat.checkingConversationModel else { return }
        guard dialogue.enabled else { openSettings(.voice); return }
        if activation == .shortcut {
            // Background dictation must leave the frontmost application untouched.
            guard dialogue.usesGPTLive ? workspace.models.liveProvider(id: dialogue.liveProviderID) != nil
                                      : workspace.chat.hasConversationModel else { return }
        } else if dialogue.usesGPTLive {
            guard workspace.models.liveProvider(id: dialogue.liveProviderID) != nil else { openSettings(.voice); return }
        } else if !workspace.chat.hasConversationModel { openSettings(.models); return }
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

    static let maximumTranscriptHeight: CGFloat = 512

    func fitTranscript(_ height: CGFloat) {
        let next = min(Self.maximumTranscriptHeight, max(125, ceil(height) + 10))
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
                                         transcript: !chat.hasTranscript || (dialogue.active && dialogue.usesGPTLive) ? nil : transcriptHeight)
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
        // Reorder an existing Settings window so AppKit can place it in the active Space.
        // Leave an attached sheet in place so AppKit can move it with its parent.
        if window === settingsWindow, window.isVisible, !window.isOnActiveSpace, window.attachedSheet == nil {
            window.orderOut(nil)
        }
        // Lower Settings before ordering a card or chat forward. AppKit
        // does not reorder windows from different levels against each other.
        if window !== settingsWindow && settingsWindow?.attachedSheet == nil {
            settingsWindow?.level = .normal
        }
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
        let focusInSettings = settingsWindow.isKeyWindow || settingsWindow.attachedSheet?.isKeyWindow == true
        let aboveChat = NSApp.isActive && focusInSettings && chatWindow?.isVisible == true && chatWindow?.attachedSheet == nil
        let level = aboveChat ? NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue + 1) : .normal
        if settingsWindow.level != level { settingsWindow.level = level }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        updateSettingsLevel()
        workspace.hub.reminders.notifications?.refresh()
    }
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
        updateSettingsLevel()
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
            window.setFrameAutosaveName("Noikos Main")
            chatWindow = window
        }
        if let chatWindow { bringForward(chatWindow) }
        workspace.focus += 1
    }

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
            window.title = "Настройки Noikos"
            window.tabbingMode = .disallowed
            window.delegate = self
            window.toolbarStyle = .unified
            window.isReleasedWhenClosed = false
            window.collectionBehavior.insert(.moveToActiveSpace)
            let initialFrame = window.frame
            let content = NSHostingController(rootView: DesktopPreferences(workspace: workspace).environmentObject(self))
            content.sizingOptions = []
            window.contentViewController = content
            window.minSize = .init(width: 738, height: 498)
            window.setFrame(initialFrame, display: false)
            window.center()
            window.setFrameAutosaveName("Noikos Settings")
            settingsWindow = window
        }
        if let settingsWindow { bringForward(settingsWindow) }
    }

    func openCard(_ id: String) {
        Task {
            do { present(try await workspace.chat.openCard(id), standaloneSkillID: id) }
            catch { workspace.message = error.localizedDescription }
        }
    }

    func openSavedCard(_ id: UUID) {
        do {
            let item = try workspace.skills.savedCards.open(id)
            guard let card = item.artifact else { return }
            present(card, standaloneSkillID: item.standaloneID)
        } catch {
            workspace.message = error.localizedDescription
        }
    }

    private func standaloneWindow(_ id: String) -> NSWindow? {
        desktopWindows.first { $0.identifier?.rawValue == "Noikos.Card." + id }
    }

    func closeSavedCard(_ item: ChatCreation) {
        standaloneWindow(item.standaloneID)?.close()
    }

    func openChatCard(_ card: Artifact, in chatID: UUID, photo: Data? = nil) {
        hidePanel()
        chatArtifactCards.open(card, in: chatID, photo: photo, present: { present(card, transferring: $0) },
                               focus: bringForward)
    }

    func removeSavedCard(_ item: ChatCreation) {
        do {
            try workspace.skills.savedCards.delete(item.id)
            closeSavedCard(item)
            workspace.artifactStateStore.removeStandalone(item.standaloneID)
        } catch {
            workspace.message = error.localizedDescription
        }
    }

    @discardableResult
    func present(_ card: Artifact, transferring contents: NSView? = nil, standaloneSkillID: String? = nil) -> NSWindow {
        hidePanel()
        if let standaloneSkillID, let window = standaloneWindow(standaloneSkillID) {
            bringForward(window)
            return window
        }
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 540, height: min(660, max(490, card.height))),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        if let standaloneSkillID { window.identifier = NSUserInterfaceItemIdentifier("Noikos.Card." + standaloneSkillID) }
        window.title = card.title
        window.tabbingMode = .disallowed
        window.minSize = .init(width: 402, height: 385)
        window.isReleasedWhenClosed = false
        if let contents {
            window.contentView = contents
        } else {
            let host = NSHostingView(rootView: ArtifactCardContents(
                card: card, photo: nil, scope: standaloneSkillID.map(ArtifactStateScope.standalone),
                stateStore: workspace.artifactStateStore
            ).frame(maxWidth: .infinity, maxHeight: .infinity).desktopPalette())
            host.sizingOptions = []
            window.contentView = host
        }
        window.center()
        window.delegate = self
        bringForward(window)
        return window
    }

    @objc func startChat() {
        guard !workspace.navigationBlocked else { NSSound.beep(); return }
        if panel?.isVisible != true { showMain() }
        voice.stop()
        dialogue.end()
        Task { await workspace.newChat() }
    }

    @objc func closeActiveWindow() {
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
        dialogue.end()
        voice.stop()
        workspace.chat.stop()
        workspace.deviceSync.cancel()
        Task {
            await workspace.deviceSync.waitUntilFinished()
            do {
                try await workspace.chat.saveForTermination()
            } catch {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Не удалось сохранить переписку"
                alert.informativeText = "Если выйти сейчас, последние изменения могут потеряться. Проверьте свободное место и доступ к папке чатов."
                alert.addButton(withTitle: "Остаться")
                alert.addButton(withTitle: "Выйти без сохранения")
                guard alert.runModal() == .alertSecondButtonReturn else {
                    closing = false
                    sender.reply(toApplicationShouldTerminate: false)
                    return
                }
            }
            panelObservers.removeAll()
            menuIcon.stop()
            voicePointer.stop()
            voiceShortcut.stop()
            workspace.modelMemory.stop()
            localServer.shutdown()
            companion.dismiss()
            dialogue.screenViewing.sessionAvailable = false
            VoiceDucking.shared.endAll()
            workspace.hub.mcp.shutdown()
            await workspace.engine.shutdown()
            await voices.stopSynthesis()
            await workspace.chat.saveForBackground()
            try? PortableSettings.autosave(from: .standard, to: DesktopPaths.root)
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
