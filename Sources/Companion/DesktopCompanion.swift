import AppKit
import SwiftUI

enum CompanionFrameRate: Int, CaseIterable {
    case low = 15, film = 24, normal = 30, smooth = 60
    var interval: TimeInterval { 1 / Double(rawValue) }
}

@MainActor
final class DesktopCompanion: ObservableObject {
    nonisolated static let cloud = "cloud", arch = "arch"
    static let heightRange: ClosedRange<Double> = 64...800
    private let defaults: UserDefaults
    private let modelStore: CompanionModelStore
    private var window: CompanionPanel?
    private var subtitles: CompanionSubtitles?
    private var caption = ""
    private var captionIsReply = false
    weak var app: ApplicationController?
    private var reaction: Task<Void, Never>?
    private var pendingThought: Task<Void, Never>?
    private var lastTextReplyID: UUID?
    private var voiceEmotion: CompanionEvent?
    private var pendingVoiceEmotion = false
    private var lastEmotionAt = -Double.infinity
    @Published private(set) var phase: CompanionPhase = .idle {
        didSet { if oldValue != phase, reactionEvent == nil, !dragging { chooseReaction() } }
    }
    @Published private var reactionEvent: CompanionEvent?
    @Published private(set) var eventRevision: UInt64 = 0
    private var reactionChoices: [CompanionEvent: [CompanionPhase]] = [:]
    private var usesCustomReactions = false
    private var variations: [CompanionEvent: CompanionVariation] = [:]
    private(set) var visualPhase: CompanionPhase = .idle
    var event: CompanionEvent {
        if dragging { return .dragging }
        return reactionEvent ?? CompanionEvent(phase)
    }
    // Audio arrives independently of the display. Sample it in the renderer without rebuilding settings.
    private(set) var level = 0.0
    @Published private(set) var character: LiveCharacter?
    @Published private(set) var sprite: CompanionSprite?
    @Published private(set) var repeatingAction: CompanionPlayback?
    @Published private(set) var selection: String
    @Published private(set) var recent: [String]
    @Published private(set) var installedModels: Set<CompanionModelPack>
    @Published private(set) var downloadingModels: Set<CompanionModelPack> = []
    @Published private(set) var downloadProgress: [CompanionModelPack: Double] = [:]
    private var downloads: [CompanionModelPack: Task<Void, Never>] = [:]
    @Published fileprivate var dragging = false {
        didSet {
            guard oldValue != dragging else { return }
            if dragging { reaction?.cancel(); reactionEvent = nil }
            chooseReaction()
        }
    }
    @Published private(set) var modelErrors: [CompanionModelPack: String] = [:]
    @Published var error: String?
    @Published var enabled: Bool {
        didSet {
            defaults.set(enabled, forKey: "companion.enabled")
            if enabled { show() } else { dismiss() }
        }
    }
    @Published private var customHeight: Double?
    var height: Double {
        get { customHeight ?? (selection == Self.cloud ? 98 : 210) }
        set {
            guard newValue.isFinite else { return }
            let size = min(Self.heightRange.upperBound, max(Self.heightRange.lowerBound, newValue.rounded()))
            defaults.set(size, forKey: Self.heightKey(for: selection))
            customHeight = size
            resize()
        }
    }
    var hasCustomHeight: Bool { customHeight != nil }
    @Published private var physicsByModel: [String: Float] {
        didSet { defaults.set(physicsByModel, forKey: "companion.physics") }
    }
    func physicsStrength(for id: String) -> Float { physicsByModel[id] ?? 1 }

    var physicsStrength: Float {
        get { physicsStrength(for: selection) }
        set {
            guard character?.hasPhysics == true, newValue.isFinite else { return }
            let value = min(2, max(0, newValue))
            guard physicsStrength != value else { return }
            physicsByModel[selection] = value == 1 ? nil : value
        }
    }
    @Published var frameRate: CompanionFrameRate {
        didSet { defaults.set(frameRate.rawValue, forKey: "companion.fps") }
    }
    @Published var followsPointer: Bool {
        didSet { defaults.set(followsPointer, forKey: "companion.followsPointer") }
    }
    @Published var animateIdle: Bool {
        didSet { defaults.set(animateIdle, forKey: "companion.animateIdle") }
    }
    @Published var opacity: Double {
        didSet {
            defaults.set(opacity, forKey: "companion.opacity")
            window?.alphaValue = opacity
        }
    }
    @Published var showInFullScreen: Bool {
        didSet {
            defaults.set(showInFullScreen, forKey: "companion.fullScreen")
            window?.collectionBehavior = spaceBehavior
            subtitles?.spaceBehavior = spaceBehavior
        }
    }
    var spaceBehavior: NSWindow.CollectionBehavior {
        [.canJoinAllSpaces, .ignoresCycle, showInFullScreen ? .fullScreenAuxiliary : .fullScreenNone]
    }
    @Published var clickThrough: Bool {
        didSet {
            defaults.set(clickThrough, forKey: "companion.clickThrough")
            if oldValue != clickThrough { window?.setClickThrough(clickThrough) }
        }
    }
    @Published var subtitlesEnabled: Bool {
        didSet {
            defaults.set(subtitlesEnabled, forKey: "companion.subtitles")
            refreshSubtitle()
        }
    }
    init(defaults: UserDefaults = .standard, modelStore: CompanionModelStore = .init()) {
        self.defaults = defaults
        self.modelStore = modelStore
        let strengths = defaults.dictionary(forKey: "companion.physics") ?? [:]
        physicsByModel = strengths.compactMapValues { entry -> Float? in
            guard let value = entry as? Float, (0...2).contains(value) else { return nil }
            return value
        }
        frameRate = CompanionFrameRate(rawValue: defaults.integer(forKey: "companion.fps")) ?? .normal
        followsPointer = defaults.object(forKey: "companion.followsPointer") as? Bool ?? true
        animateIdle = defaults.object(forKey: "companion.animateIdle") as? Bool ?? true
        let alpha = defaults.double(forKey: "companion.opacity")
        opacity = (0.35...1).contains(alpha) ? alpha : 1
        showInFullScreen = defaults.object(forKey: "companion.fullScreen") as? Bool ?? true
        installedModels = Set(CompanionModelPack.allCases.filter(modelStore.isInstalled))
        enabled = defaults.bool(forKey: "companion.enabled")
        clickThrough = defaults.bool(forKey: "companion.clickThrough")
        subtitlesEnabled = defaults.object(forKey: "companion.subtitles") == nil || defaults.bool(forKey: "companion.subtitles")
        let selected = defaults.string(forKey: "companion.selection") ?? Self.cloud
        selection = selected
        recent = defaults.stringArray(forKey: "companion.recent") ?? []
        // Before per-model sizing, one height was shared by all Live2D models.
        // Transfer it once to the model that was on screen at upgrade time.
        if selected != Self.cloud, selected != Self.arch,
           !defaults.bool(forKey: "companion.perModelHeight"),
           Self.savedHeight(for: selected, defaults: defaults) == nil,
           let previous = Self.savedHeight(for: Self.arch, defaults: defaults) {
            defaults.set(previous, forKey: Self.heightKey(for: selected))
        }
        if !defaults.bool(forKey: "companion.perModelHeight") {
            defaults.set(true, forKey: "companion.perModelHeight")
        }
        customHeight = Self.savedHeight(for: selected, defaults: defaults)
        if selected == Self.cloud {
            configureReactions(.cloud, bindings: bindings(for: selected))
            restoreAction()
        }
    }

    private static func heightKey(for selection: String) -> String {
        // Keep the original preference keys for the two bundled characters.
        if selection == cloud { return "companion.height.cloud" }
        if selection == arch { return "companion.height.live" }
        return "companion.height.model." + selection
    }

    private static func savedHeight(for selection: String, defaults: UserDefaults) -> Double? {
        let saved = defaults.double(forKey: heightKey(for: selection))
        return heightRange.contains(saved) ? saved : nil
    }

    func resetHeight() {
        defaults.removeObject(forKey: Self.heightKey(for: selection))
        customHeight = nil
        resize()
    }

    func resetPosition() {
        defaults.removeObject(forKey: "companion.position")
        defaults.removeObject(forKey: "companion.positionOffset")
        guard enabled else { return }
        dismiss()
        show()
    }

    func restore() {
        if enabled { show() }
    }

    func loadPreview() {
        if selection != Self.cloud, character == nil, sprite == nil {
            select(selection)
            if character == nil, sprite == nil {
                let problem = error
                select(Self.cloud)
                error = problem
            }
        }
    }

    nonisolated static func localModelName(_ path: String) -> String {
        let url = URL(fileURLWithPath: path)
        if url.lastPathComponent == "pet.json" { return url.deletingLastPathComponent().lastPathComponent }
        return url.deletingPathExtension().deletingPathExtension().lastPathComponent
    }

    private var currentModel: CompanionModel? {
        if let character { return .live(character) }
        if let sprite { return .sprite(sprite) }
        return selection == Self.cloud ? .cloud : nil
    }

    func previewModel(_ id: String) throws -> CompanionModel {
        if selection == id, let currentModel { return currentModel }
        return try openModel(id).model
    }

    var actionSections: [CompanionAnimationSection] {
        currentModel?.actionSections ?? []
    }

    private var savedActions: [String: String] {
        get { defaults.dictionary(forKey: "companion.repeatingActions") as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: "companion.repeatingActions") }
    }

    // Resolve against the loaded model. Library indices and clip instances change on reload.
    private func actionPlayback(_ id: String) throws -> CompanionPlayback {
        guard let currentModel, let item = actionSections.lazy.flatMap(\.rows).first(where: { $0.bindingID == id })
        else { throw LiveCharacterError("Для этого персонажа действие больше недоступно.") }
        return try item.play(on: currentModel, loops: true)
    }

    func setRepeatingAction(_ id: String?) throws {
        // A failed lazy load must leave the current action and its saved choice intact.
        repeatingAction = try id.map(actionPlayback)
        savedActions[selection] = id
    }

    private func restoreAction() {
        let saved = savedActions[selection]
        // Older versions allowed looping the cat's reactions on other characters.
        if selection != Self.cloud, saved?.hasPrefix(CompanionAnimation.reactionPrefix) == true {
            repeatingAction = nil
            savedActions[selection] = nil
            return
        }
        do {
            repeatingAction = try saved.map(actionPlayback)
        } catch {
            repeatingAction = nil
            savedActions[selection] = nil
            self.error = "Повтор действия отключён. " + error.localizedDescription
        }
    }

    private func openModel(_ id: String) throws -> (id: String, model: CompanionModel) {
        if id == Self.cloud { return (id, .cloud) }
        if id == Self.arch { return (id, .live(try LiveCharacter(url: LiveCharacter.bundledURL))) }
        let requested = CompanionModelPack(rawValue: id)
        if let requested, requested.spriteRows != nil {
            return (id, .sprite(try CompanionSprite(pack: requested, url: modelStore.entryURL(requested))))
        }
        let url = (requested.map(modelStore.entryURL) ?? URL(fileURLWithPath: id))
            .standardizedFileURL.resolvingSymlinksInPath()
        let pet = url.hasDirectoryPath ? url.appending(path: "pet.json") : url
        let frames = pet.lastPathComponent == "pet.json" && FileManager.default.fileExists(atPath: pet.path)
        let manifest = try frames ? pet : LiveCharacter.manifest(at: url)
        let pack = requested ?? CompanionModelPack.allCases.first {
            $0.spriteRows == nil && modelStore.entryURL($0).standardizedFileURL.resolvingSymlinksInPath() == manifest
        }
        let canonicalID = pack?.id ?? manifest.path
        if frames {
            let name = pack?.name ?? Self.localModelName(manifest.path)
            return (canonicalID, .sprite(try CompanionSprite(manifest: manifest, name: name)))
        }
        return (canonicalID, .live(try LiveCharacter(url: manifest, displayName: pack?.name)))
    }

    func bindings(for id: String) -> CompanionBindings {
        CompanionBindings(modelID: id, defaults: defaults)
    }

    // Validate before persisting. Previewing a different model must never select it.
    func setBindings(_ bindings: CompanionBindings, for id: String, model: CompanionModel) throws {
        let configured = try model.applying(bindings)
        bindings.save(modelID: id, defaults: defaults)
        if id == selection {
            if case .sprite(let sprite) = configured { self.sprite = sprite }
            configureReactions(configured, bindings: bindings)
            eventRevision &+= 1
        }
    }

    private func configureReactions(_ model: CompanionModel, bindings: CompanionBindings) {
        variations.removeAll()
        usesCustomReactions = bindings.changes.keys.contains { $0.hasPrefix(CompanionAnimation.reactionPrefix) }
        reactionChoices.removeAll()
        for item in model.animationSections.flatMap(\.rows) {
            guard case .reaction(let phase) = item else { continue }
            for event in bindings[item] { reactionChoices[event, default: []].append(phase) }
        }
        if let current = reactionEvent, current.isReplyEmotion,
           reactionChoices[current]?.isEmpty != false, reactionDuration(for: current) == 0 {
            reaction?.cancel()
            reaction = nil
            reactionEvent = nil
        }
        chooseReaction()
    }

    private func chooseReaction() {
        let current = event
        if !current.isReplyEmotion && !usesCustomReactions {
            visualPhase = (current == .click || current == .happy) ? .happy : phase
            return
        }
        guard let options = reactionChoices[current], !options.isEmpty else { visualPhase = .idle; return }
        visualPhase = options[variations[current, default: .init()].next(count: options.count)]
    }

    func select(_ id: String) {
        do {
            let previous = selection
            let opened = try openModel(id)
            var settings = bindings(for: opened.id)
            var model = opened.model
            var warning: String?
            if !settings.changes.isEmpty {
                do { model = try model.applying(settings) }
                catch {
                    // A broken optional clip must never prevent the character from appearing.
                    warning = "Возвращены стандартные движения. " + error.localizedDescription
                    settings = CompanionBindings()
                }
            }
            // A late frame from the previous character must not replace the new silhouette.
            window?.region = CompanionHitRegion()
            switch model {
            case .cloud: character = nil; sprite = nil
            case .live(let model): character = model; sprite = nil
            case .sprite(let model): sprite = model; character = nil
            }
            selection = opened.id
            reaction?.cancel()
            reactionEvent = nil
            configureReactions(model, bindings: settings)
            if selection != Self.cloud, selection != Self.arch, CompanionModelPack(rawValue: selection) == nil {
                recent = [selection] + recent.filter { $0 != selection }
                defaults.set(recent, forKey: "companion.recent")
            }
            defaults.set(selection, forKey: "companion.selection")
            if previous != selection { customHeight = Self.savedHeight(for: selection, defaults: defaults) }
            error = warning
            restoreAction()
            resize()
        } catch { self.error = error.localizedDescription }
    }

    func installedSpriteURL(_ pack: CompanionModelPack) -> URL? {
        guard !pack.isLive2D, installedModels.contains(pack) else { return nil }
        return modelStore.entryURL(pack)
    }

    func refreshModels() {
        let installed = Set(CompanionModelPack.allCases.filter(modelStore.isInstalled))
        if installed != installedModels { installedModels = installed }
    }

    func downloadModel(_ pack: CompanionModelPack) {
        guard !installedModels.contains(pack), downloadingModels.insert(pack).inserted else { return }
        modelErrors[pack] = nil
        downloads[pack] = Task { [weak self, modelStore] in
            do {
                try await modelStore.download(pack) { [weak self] value in
                    await self?.reportProgress(value, pack: pack)
                }
                self?.refreshModels()
            } catch {
                if !Task.isCancelled { self?.modelErrors[pack] = error.localizedDescription }
            }
            self?.downloadProgress[pack] = nil
            self?.downloadingModels.remove(pack)
            self?.downloads[pack] = nil
        }
    }

    private func reportProgress(_ value: Double, pack: CompanionModelPack) {
        downloadProgress[pack] = value
    }

    func cancelDownload(_ pack: CompanionModelPack) {
        downloads[pack]?.cancel()
    }

    func deleteModel(_ pack: CompanionModelPack) {
        guard !downloadingModels.contains(pack) else { return }
        do {
            try modelStore.remove(pack)
            savedActions[pack.id] = nil
            if selection == pack.id { select(Self.cloud) }
            let modelPath = modelStore.entryURL(pack).path
            if recent.contains(modelPath) { forget(modelPath) }
            modelErrors[pack] = nil
        } catch {
            modelErrors[pack] = error.localizedDescription
        }
        refreshModels()
    }

    func forget(_ path: String) {
        if selection == path { select(Self.cloud) }
        recent.removeAll { $0 == path }
        defaults.removeObject(forKey: Self.heightKey(for: path))
        physicsByModel.removeValue(forKey: path)
        savedActions[path] = nil
        CompanionBindings().save(modelID: path, defaults: defaults)
        defaults.set(recent, forKey: "companion.recent")
    }

    func update(_ next: CompanionPhase, level: Double = 0) {
        update(next, level: level, allowSpeechGap: true)
    }

    private func update(_ next: CompanionPhase, level: Double = 0, allowSpeechGap: Bool) {
        // The player can report silence between two sentences while generation continues.
        // Close the mouth immediately, but do not start a new thinking gesture for each pause.
        if allowSpeechGap && phase == .speaking && next == .thinking {
            deferThinkingGesture()
            return
        }
        pendingThought?.cancel()
        pendingThought = nil
        if phase != next, next != .idle, next != .ready, reactionEvent != nil {
            reaction?.cancel()
            reactionEvent = nil
        }
        if phase != next { phase = next }
        self.level = level.isFinite ? min(1, max(0, level)) : 0
        if next == .speaking { playPendingVoiceEmotion() }
    }

    private func deferThinkingGesture() {
        level = 0
        guard pendingThought == nil else { return }
        pendingThought = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(260)) } catch { return }
            guard let self, !Task.isCancelled, self.phase == .speaking else { return }
            self.pendingThought = nil
            self.update(.thinking, allowSpeechGap: false)
        }
    }

    func react(to event: CompanionEvent = .click) {
        guard !dragging, event == .click || (event == .happy && (phase == .idle || phase == .ready)) else { return }
        let duration = reactionDuration(for: event)
        startReaction(event, duration: min(30, max(1.5, duration)))
    }

    func completedTextReply(_ text: String, id: UUID) {
        guard id != lastTextReplyID else { return }
        lastTextReplyID = id
        guard phase == .idle || phase == .ready else { return }
        if let emotion = CompanionEmoji.event(in: text) {
            reactToEmotion(emotion)
        } else if reactionEvent?.isReplyEmotion != true {
            react(to: .happy)
        }
    }

    func voiceReplyCaption(_ text: String) {
        guard voiceEmotion == nil, let event = CompanionEmoji.event(in: text) else { return }
        voiceEmotion = event
        pendingVoiceEmotion = true
        if phase == .speaking { playPendingVoiceEmotion() }
    }

    func completedVoiceReply() {
        defer { resetVoiceReply() }
        if voiceEmotion == nil, reactionEvent?.isReplyEmotion != true {
            react(to: .happy)
        } else if phase == .idle || phase == .ready {
            playPendingVoiceEmotion()
        }
    }

    func resetVoiceReply() {
        voiceEmotion = nil
        pendingVoiceEmotion = false
    }

    private func playPendingVoiceEmotion() {
        guard pendingVoiceEmotion, let voiceEmotion else { return }
        pendingVoiceEmotion = false
        reactToEmotion(voiceEmotion)
    }

    private func reactionDuration(for event: CompanionEvent) -> TimeInterval {
        character?.reactionDuration(for: event) ?? sprite?.reactionDuration(for: event) ?? 0
    }

    private func reactToEmotion(_ event: CompanionEvent) {
        let now = ProcessInfo.processInfo.systemUptime
        guard !dragging, reactionEvent != .click, reactionEvent?.isReplyEmotion != true,
              now - lastEmotionAt >= 3 else { return }
        let duration = reactionDuration(for: event)
        guard duration > 0 || reactionChoices[event]?.isEmpty == false else { return }
        lastEmotionAt = now
        startReaction(event, duration: min(3.5, max(1.8, duration)))
    }

    private func startReaction(_ event: CompanionEvent, duration: TimeInterval) {
        reaction?.cancel()
        reactionEvent = event
        chooseReaction()
        eventRevision &+= 1
        reaction = Task { [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled, let self else { return }
            self.reactionEvent = nil
            self.reaction = nil
            if !self.dragging { self.chooseReaction() }
        }
    }

    func subtitle(_ text: String, reply: Bool) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text != caption || reply != captionIsReply else { return }
        caption = text
        captionIsReply = reply
        refreshSubtitle()
    }

    private func refreshSubtitle() {
        guard subtitlesEnabled, !caption.isEmpty, let window, window.isVisible else {
            subtitles?.hide()
            return
        }
        if subtitles == nil { subtitles = CompanionSubtitles() }
        subtitles?.show(caption, reply: captionIsReply, over: window)
    }

    func drag(to origin: NSPoint) {
        guard let window else { return }
        window.setFrameOrigin(origin)
        subtitles?.reposition(over: window)
    }

    private func show() {
        loadPreview()
        if window == nil {
            // Attaching the Live2D host to a zero-size panel can leave it transparent
            // even after Metal starts presenting full-size frames.
            let panel = CompanionPanel(contentRect: placement().frame, styleMask: [.borderless, .nonactivatingPanel],
                                       backing: .buffered, defer: true)
            panel.isReleasedWhenClosed = false
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.hasShadow = false
            panel.hidesOnDeactivate = false
            panel.canHide = false
            panel.level = .floating
            panel.collectionBehavior = spaceBehavior
            panel.alphaValue = opacity
            panel.setClickThrough(clickThrough)
            panel.setAccessibilityLabel("Персонаж Noikos")
            window = panel
            var gaze = CompanionGaze()
            let host = CompanionHost(rootView: CompanionPortrait(companion: self, pointer: { [weak panel, weak self] in
                guard let self, let panel, panel.isVisible, let screen = panel.screen, !dragging
                else { return .neutral }
                // A global location keeps working when the panel passes mouse events through.
                return gaze.cloud(at: ProcessInfo.processInfo.systemUptime, pointer: followsPointer ? NSEvent.mouseLocation : nil,
                                  frame: panel.frame, screen: screen.frame, animateIdle: animateIdle)
            }, panel: panel))
            host.wantsLayer = true
            host.sizingOptions = []
            host.setAccessibilityHelp("Нажатие запускает анимацию. Правой кнопкой открывается меню.")
            panel.contentView = host
        } else {
            resize()
        }
        window?.orderFrontRegardless()
        if subtitlesEnabled && subtitles == nil { subtitles = CompanionSubtitles() }
        refreshSubtitle()
    }

    func dismiss() {
        dragging = false
        resetVoiceReply()
        reaction?.cancel()
        reaction = nil
        reactionEvent = nil
        chooseReaction()
        subtitles?.dismiss()
        window?.stopTracking()
        window?.orderOut(nil)
        window?.contentView = nil
        window = nil
    }

    func moved() {
        guard let window, let screen = window.screen ?? NSScreen.main else { return }
        guard let placement = Self.placement(of: window.frame, on: screen.frame) else { return }
        defaults.set(NSStringFromPoint(placement.anchor), forKey: "companion.position")
        defaults.set(NSStringFromPoint(placement.offset), forKey: "companion.positionOffset")
        subtitles?.reposition(over: window, on: screen)
    }

    // Keep an on-screen point stable when resizing a cropped character. The feet
    // can be several hundred points below the display and cannot identify it.
    static func placement(of frame: CGRect, on screen: CGRect) -> (anchor: CGPoint, offset: CGPoint)? {
        let overlap = frame.intersection(screen)
        guard !overlap.isEmpty else { return nil }
        let anchor = CGPoint(x: overlap.midX, y: frame.minY < screen.minY ? overlap.midY : frame.minY)
        return (anchor, CGPoint(x: (anchor.x - frame.minX) / frame.width,
                                y: (anchor.y - frame.minY) / frame.height))
    }

    func resize() {
        guard let window else { return }
        let (frame, screen) = placement()
        if window.frame != frame { window.setFrame(frame, display: true) }
        window.updatePointer()
        subtitles?.reposition(over: window, on: screen)
    }

    private func placement() -> (frame: CGRect, screen: NSScreen?) {
        let anchor = defaults.string(forKey: "companion.position").map(NSPointFromString)
        let savedScreen = anchor.flatMap { point in NSScreen.screens.first { $0.frame.contains(point) } }
        let screen = savedScreen ?? NSScreen.main ?? NSScreen.screens.first
        // Positions saved before free dragging used the bottom centre.
        let offset = defaults.string(forKey: "companion.positionOffset").map(NSPointFromString) ?? CGPoint(x: 0.5, y: 0)
        let aspect = character?.aspect ?? sprite?.aspect
        let ratio = aspect.map { min(1.7, $0 + 0.1) } ?? 1.0
        let frame = Self.frame(in: screen?.visibleFrame ?? .zero, anchor: savedScreen == nil ? nil : anchor,
                               height: height, aspect: ratio, offset: offset)
        return (frame, screen)
    }

    static func frame(in visible: CGRect, anchor: CGPoint?, height: Double, aspect: Double,
                      offset: CGPoint = .init(x: 0.5, y: 0)) -> CGRect {
        let width = (height * aspect).rounded()
        if let anchor {
            return CGRect(x: (anchor.x - width * offset.x).rounded(), y: (anchor.y - height * offset.y).rounded(),
                          width: width, height: height)
        }
        // Only the default/reset location avoids the Dock and menu bar.
        return CGRect(x: max(visible.minX, visible.maxX - width - 20),
                      y: min(visible.minY + 12, visible.maxY - height), width: width, height: height)
    }
}

struct CompanionPortrait: View {
    @ObservedObject var companion: DesktopCompanion
    var pointer: (() -> CompanionPointer)? = nil
    var speechPreview: Double? = nil
    weak var panel: CompanionPanel?

    var body: some View {
        // Keep the settings portrait and its speech test independent of the desktop loop.
        let action = panel == nil ? nil : companion.repeatingAction
        let phase = action?.phase ?? (speechPreview == nil ? companion.visualPhase : .speaking)
        let event: CompanionEvent = action != nil ? .idle : (speechPreview == nil ? companion.event : .speaking)
        let speechActive = companion.phase == .speaking && (action != nil || event.isReplyEmotion)
        let revision = action == nil ? companion.eventRevision : 0
        let animateIdle = companion.animateIdle || (action?.isReaction == true && phase == .idle)
        let region = companion.clickThrough ? nil : panel?.region
        let level = { [weak companion, speechPreview] in
            if let speechPreview { return speechPreview }
            if let action, !speechActive, phase != companion?.phase { return action.level }
            if phase == .speaking && event != .speaking && !speechActive {
                return 0.6 * abs(sin(ProcessInfo.processInfo.systemUptime * 11))
            }
            return companion?.level ?? 0
        }
        if let model = companion.character {
            LiveCharacterView(character: model, phase: phase, level: level,
                              frameRate: companion.frameRate, followsPointer: companion.followsPointer,
                              animateIdle: animateIdle, physicsStrength: companion.physicsStrength, playback: action,
                              eventRevision: revision, event: event, speechActive: speechActive,
                              hitRegion: region)
        } else if let sprite = companion.sprite {
            CompanionSpriteView(sprite: sprite, phase: phase, level: level, dragging: companion.dragging,
                                frameInterval: companion.frameRate.interval, animateIdle: animateIdle, playback: action,
                                eventRevision: revision, event: event, speechActive: speechActive,
                                hitRegion: region)
                .id(companion.selection)
        } else {
            NoikosCat(phase: phase, level: level, pointer: companion.followsPointer || animateIdle ? pointer : nil,
                     frameRate: companion.frameRate, animateIdle: animateIdle, previewing: action != nil,
                     loopDuration: action?.duration, speechActive: speechActive,
                     clicked: event == .click && phase == .happy, dragging: event == .dragging && phase == .idle,
                     revision: revision, hitRegion: region)
        }
    }
}

private final class CompanionHost: NSHostingView<CompanionPortrait> {
    private var origin: NSPoint?
    private var offset: NSPoint?
    private var companion: DesktopCompanion { rootView.companion }
    override func hitTest(_ point: NSPoint) -> NSView? { self }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { rightMouseDown(with: event); return }
        (window as? CompanionPanel)?.trackingPress = true
        origin = NSEvent.mouseLocation
        offset = event.locationInWindow
    }

    override func mouseDragged(with event: NSEvent) {
        guard let offset else { return }
        let pointer = NSEvent.mouseLocation
        if let origin, hypot(pointer.x - origin.x, pointer.y - origin.y) < 3 { return }
        if origin != nil { companion.dragging = true }
        origin = nil
        companion.drag(to: .init(x: pointer.x - offset.x, y: pointer.y - offset.y))
    }

    override func mouseUp(with event: NSEvent) {
        guard offset != nil else { return }
        let click = origin != nil
        if companion.dragging { companion.dragging = false }
        offset = nil
        origin = nil
        if click { companion.react() } else { companion.moved() }
        if let panel = window as? CompanionPanel {
            panel.trackingPress = false
            panel.updatePointer()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let menu = menu(for: event) else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        companion.app?.companionMenu()
    }
}
