import Combine
import Foundation

@MainActor
protocol DialogueInput: AnyObject {
    var microphoneUID: String { get set }
    func start(language: String, automatic: Bool, onEvent: @escaping (TinyASREvent) -> Void) async throws
    func enableAutomatic()
    func finish()
    func stop()
}
extension TinyASRInput: DialogueInput {}

enum VoiceRecognizer: String, CaseIterable {
    case tinyASR = "TinyASR"
    case system = "macOS"

    var symbol: String { self == .system ? "mic.fill" : "waveform" }
}

/// Only a final transcript from the current capture may submit a turn. In particular,
/// cancellation, switching conversations and playing a voice preview cannot send a draft.
@MainActor
final class VoiceDialogue: ObservableObject {
    struct Caption: Equatable {
        var text = ""
        var reply = false
    }

    enum Stage: Equatable {
        case off, ready, starting, listening, finishing, waiting, speaking
    }
    enum Activation: Equatable { case shortcut, pointer, live }

    private let defaults: UserDefaults
    private let tinyASR: any DialogueInput
    private let system: any DialogueInput
    private var input: any DialogueInput { recognizer == .system ? system : tinyASR }
    private let output: any DialogueOutput
    private let live: any LiveConversation
    private let livePreview: any GPTLivePreviewing
    private weak var workspace: DesktopWorkspace?
    private weak var session: ChatSession?
    private var modelID = ""
    private var cycle = UUID()
    private var turn: UUID?
    private var earlySentence: String?
    private var remainder: String?
    private var interrupted = false
    private var liveStarted = false
    private var heldFinal: String?
    private var operation: Task<Void, Never>?
    private var captionTimeout: Task<Void, Never>?
    private var outputActivity = PlaybackSpeechActivity()
    private var observations = Set<AnyCancellable>()
    @Published private(set) var stage: Stage = .off
    @Published private(set) var activation: Activation = .live
    @Published private(set) var caption = Caption()
    @Published private(set) var partial = ""
    // Audio levels must not invalidate the editor, model lists or the entire preferences window.
    let replyCompleted = PassthroughSubject<Void, Never>()
    let levels = CurrentValueSubject<Double, Never>(0)
    let speechLevels = CurrentValueSubject<Double?, Never>(nil)
    private(set) var level: Double {
        get { levels.value }
        set { if levels.value != newValue { levels.send(newValue) } }
    }
    @Published private(set) var showHoldHint = false
    @Published private(set) var shortcutError: String?
    @Published private(set) var previewing = false
    @Published private(set) var preparingPreview = false
    @Published var previewError: String?
    @Published var sources: VoiceSources {
        didSet { sources.save(to: defaults) }
    }
    @Published var fastReplies: Bool {
        didSet { defaults.set(fastReplies, forKey: "dialogue.fastReplies") }
    }
    @Published var usesGPTLive: Bool {
        didSet {
            if oldValue != usesGPTLive { end(); previewError = nil }
            defaults.set(usesGPTLive, forKey: "dialogue.gptLive")
            updateInput()
        }
    }
    @Published var liveVoice: String {
        didSet {
            if oldValue != liveVoice { stopPreview(); previewError = nil }
            defaults.set(liveVoice, forKey: "dialogue.liveVoice")
        }
    }
    @Published var liveLanguage: String {
        didSet {
            if oldValue != liveLanguage { stopPreview(); previewError = nil }
            defaults.set(liveLanguage, forKey: "dialogue.liveLanguage")
        }
    }
    @Published var liveProviderID: UUID? {
        didSet {
            if oldValue != liveProviderID && usesGPTLive { end(); previewError = nil }
            defaults.set(liveProviderID?.uuidString, forKey: "dialogue.liveProvider")
        }
    }
    var automatic: Bool { activation == .live }
    var holding: Bool { !automatic && (stage == .starting || stage == .listening) }
    var symbol: String { usesGPTLive ? "waveform" : recognizer.symbol }
    @Published var microphoneUID: String {
        didSet {
            defaults.set(microphoneUID, forKey: "dialogue.microphoneUID")
            updateInput()
        }
    }
    @Published var recognizer: VoiceRecognizer {
        willSet { if newValue != recognizer { end() } }
        didSet {
            defaults.set(recognizer.rawValue, forKey: "dialogue.recognizer")
            updateInput()
        }
    }
    @Published var enabled: Bool {
        didSet {
            defaults.set(enabled, forKey: "dialogue.enabled")
            if !enabled { end() }
            updateInput()
        }
    }
    @Published var choice: SpeechChoice {
        didSet {
            if choice.language != oldValue.language { end() }
            else if choice != oldValue { stopPreview() }
            defaults.set(try? JSONEncoder().encode(choice), forKey: "dialogue.choice")
        }
    }
    var active: Bool { stage != .off }

    init(input: any DialogueInput, output: any DialogueOutput, defaults: UserDefaults = .standard,
         systemInput: (any DialogueInput)? = nil, live: (any LiveConversation)? = nil,
         livePreview: (any GPTLivePreviewing)? = nil) {
        self.live = live ?? GPTLiveConversation()
        self.livePreview = livePreview ?? GPTLiveVoicePreview()
        sources = VoiceSources.load(from: defaults)
        fastReplies = defaults.bool(forKey: "dialogue.fastReplies")
        usesGPTLive = defaults.bool(forKey: "dialogue.gptLive")
        let savedVoice = defaults.string(forKey: "dialogue.liveVoice") ?? "marin"
        liveVoice = GPTLiveSocket.voices.contains(savedVoice) ? savedVoice : "marin"
        liveProviderID = defaults.string(forKey: "dialogue.liveProvider").flatMap(UUID.init(uuidString:))
        self.tinyASR = input
        self.system = systemInput ?? SystemSpeechInput()
        self.output = output
        self.defaults = defaults
        microphoneUID = defaults.string(forKey: "dialogue.microphoneUID") ?? ""
        enabled = defaults.object(forKey: "dialogue.enabled") as? Bool ?? true
        recognizer = defaults.string(forKey: "dialogue.recognizer").flatMap(VoiceRecognizer.init) ?? .tinyASR
        let savedChoice = defaults.data(forKey: "dialogue.choice").flatMap { try? JSONDecoder().decode(SpeechChoice.self, from: $0) } ?? .preferred()
        choice = savedChoice
        liveLanguage = defaults.string(forKey: "dialogue.liveLanguage") ?? savedChoice.language
        updateInput()
    }

    private func updateInput() {
        tinyASR.microphoneUID = enabled && !usesGPTLive && recognizer == .tinyASR ? microphoneUID : ""
        system.microphoneUID = microphoneUID
    }

    func begin(in workspace: DesktopWorkspace, activation: Activation = .live) {
        guard enabled, !workspace.blocked, !active else { return }
        guard usesGPTLive || (workspace.models.hasSelection && !workspace.models.checkingModel) else {
            workspace.message = "Выберите модель для разговора."
            return
        }
        end()
        self.activation = activation
        self.workspace = workspace
        let chat = workspace.chat
        session = chat
        modelID = workspace.models.selectionID
        workspace.message = nil
        chat.error = nil
        workspace.models.selectionChanged.sink { [weak self] in
            guard let self, self.workspace?.models.selectionID != self.modelID else { return }
            self.end()
        }.store(in: &observations)
        workspace.$switching.filter { $0 }.sink { [weak self] _ in self?.end() }.store(in: &observations)
        workspace.$reading.filter { $0 }.sink { [weak self] _ in self?.end() }.store(in: &observations)
        chat.$busy.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] busy in
            guard let self, self.active else { return }
            if busy {
                if self.turn == nil { self.end() }
            } else if self.turn != nil { self.answerReady() }
        }.store(in: &observations)
        if usesGPTLive {
            workspace.models.$providerRevision.dropFirst().sink { [weak self] _ in self?.end() }.store(in: &observations)
            beginLive(in: workspace)
            return
        }
        if fastReplies {
            chat.$items.sink { [weak self] items in
                guard let self, self.stage == .waiting, !self.interrupted, self.earlySentence == nil,
                      self.session?.canStreamVoiceEarly == true,
                      let last = items.last, last.id == self.turn, !last.user, last.activities.isEmpty,
                      last.problem == nil, last.interruption == nil, last.toolTurns.isEmpty,
                      let sentence = SpokenText.firstSentence(last.text) else { return }
                self.earlySentence = sentence
                self.stage = .speaking
                self.speak(sentence, preview: false)
            }.store(in: &observations)
        }
        stage = .ready
        listen()
    }

    private func beginLive(in workspace: DesktopWorkspace) {
        live.microphoneUID = microphoneUID
        stage = .starting
        let id = cycle
        operation = Task { [weak self, live, liveLanguage, liveVoice, liveProviderID] in
            do {
                try Task.checkCancellation()
                let key = try workspace.models.liveKey(id: liveProviderID)
                let deliver: (LiveConversationEvent) -> Void = { [weak self] event in
                    guard let self, self.cycle == id else { return }
                    switch event {
                    case .level(let value, let playing):
                        if playing {
                            self.publishSpeechLevel(value)
                            if self.stage != .speaking { self.stage = .speaking }
                            self.level = value
                        } else {
                            let listening = self.automatic || self.holding
                            let next: Stage = listening ? .listening : .waiting
                            if self.stage != next { self.stage = next }
                            self.publishSpeechLevel(nil)
                            self.level = listening ? value : 0
                        }
                    case .subtitle(let text, let reply):
                        self.showCaption(text, reply: reply)
                        self.fadeCaption(after: 3)
                    case .failure(let message): self.fail(message)
                    case .closed: self.completeReply()
                    }
                }
                guard self?.cycle == id else { return }
                self?.liveStarted = true
                let role = workspace.roles.current.instructions
                if self?.automatic == true {
                    try await live.start(key: key, voice: liveVoice, language: liveLanguage, role: role, onEvent: deliver)
                } else {
                    try await live.startPushToTalk(key: key, voice: liveVoice, language: liveLanguage, role: role, onEvent: deliver)
                }
                if let self, self.cycle == id, self.stage == .starting { self.stage = .listening }
            } catch {
                if self?.cycle == id { self?.fail(error.localizedDescription) }
            }
        }
    }

    /// If speech overlaps the end of text generation, keep tracking release
    /// while cancellation drains. Never reopen capture after a quick release.
    func takeOverReply(_ source: Activation) -> Bool {
        guard !usesGPTLive, stage == .speaking || stage == .waiting,
              let turn, session?.items.last?.id == turn else { return false }
        activation = source
        cancelAnswer(resumeImmediately: true)
        return true
    }

    private func listen() {
        guard !usesGPTLive, stage == .ready || stage == .speaking else { return }
        if turn != nil { interrupt(); return }
        guard canSubmit else { end(); return }
        if stage == .speaking { showCaption("") }
        resetCycle()
        output.prepare(choice)
        stage = .starting
        let id = cycle
        operation = Task { [weak self, input, choice] in
            do {
                try Task.checkCancellation()
                let detectingPause = self?.automatic == true
                try await input.start(language: choice.language, automatic: detectingPause) { [weak self] event in
                    guard let self, self.cycle == id else { return }
                    self.receive(event)
                }
                if let self, self.cycle == id, self.stage == .starting {
                    self.stage = .listening
                    if self.automatic && !detectingPause { input.enableAutomatic() }
                }
            } catch {
                if self?.cycle == id { self?.fail(error.localizedDescription) }
            }
        }
    }

    private var canSubmit: Bool {
        guard let workspace, let session else { return false }
        return workspace.chat === session && !workspace.blocked && !workspace.models.checkingModel
            && workspace.models.hasSelection && workspace.models.selectionID == modelID
    }

    func cancelShortTap() {
        end()
        showHoldHint = true
        operation = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2.5)) } catch { return }
            self?.showHoldHint = false
        }
    }

    func lockConversation() {
        guard activation == .pointer, holding else { return }
        activation = .live
        if usesGPTLive {
            if liveStarted { live.lockInput() }
        } else if let heldFinal {
            receive(.final(heldFinal))
        } else if stage == .listening {
            input.enableAutomatic()
        }
    }

    func finishPhrase() {
        if usesGPTLive {
            guard holding else { return }
            guard liveStarted else { end(); return }
            stage = .waiting
            level = 0
            live.finishInput()
            return
        }
        if interrupted && stage == .starting { end(); return }
        if stage == .starting { end() }
        else if stage == .listening {
            stage = .finishing
            level = 0
            if let heldFinal { receive(.final(heldFinal)) }
            else { input.finish() }
        }
    }

    func interrupt() {
        guard automatic, !usesGPTLive, stage == .speaking || stage == .waiting else { return }
        if let turn, session?.items.last?.id == turn {
            cancelAnswer(resumeImmediately: stage == .speaking)
        } else if stage == .speaking { listen() }
    }

    private func cancelAnswer(resumeImmediately: Bool) {
        resetCycle()
        interrupted = true
        stage = resumeImmediately ? .starting : .waiting
        showCaption("")
        session?.stop()
    }

    private func receive(_ event: TinyASREvent) {
        guard [.starting, .listening, .finishing].contains(stage) else { return }
        switch event {
        case .level(let value): level = min(1, max(value, 0))
        case .partial(let text):
            partial = text
            showCaption(text)
        case .failure(let message): fail(message)
        case .final(let value):
            if holding {
                // Some recognizers can finalize a segment independently. Never
                // commit it to a chat until the person releases or locks.
                heldFinal = value
                partial = value
                showCaption(value)
                return
            }
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard canSubmit, let session else { end(); return }
            resetCycle()
            guard !text.isEmpty else { nextPhrase(); return }
            showCaption(text)
            fadeCaption(after: 4)
            stage = .waiting
            session.send(spokenText: text, fastVoice: fastReplies, voiceSources: sources)
            guard session.busy else { end(); return }
            turn = session.items.last?.id
        }
    }

    private func answerReady() {
        if interrupted {
            turn = nil
            interrupted = false
            if stage == .starting { stage = .ready; listen() }
            else { nextPhrase() }
            return
        }
        guard let session, let last = session.items.last, last.id == turn, !last.user, session.skillDraft == nil,
              last.problem == nil, !last.failedToolResponse, last.interruption == nil else { end(); return }
        turn = nil
        var reply = last.text
        if let earlySentence {
            if reply.hasPrefix(earlySentence) {
                reply = String(reply.dropFirst(earlySentence.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if stage == .speaking { remainder = reply; return }
        }
        guard !reply.isEmpty else { nextPhrase(); return }
        stage = .speaking
        speak(reply, preview: false)
    }

    private func nextPhrase() {
        guard automatic else { completeReply(); return }
        fadeCaption(after: 1.5)
        stage = .ready
        listen()
    }

    private func showCaption(_ text: String, reply: Bool = false) {
        captionTimeout?.cancel()
        caption = Caption(text: text, reply: reply)
    }

    private func fadeCaption(after seconds: Double) {
        captionTimeout?.cancel()
        captionTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { self?.caption = Caption() }
        }
    }

    func preview() {
        guard !active, !usesGPTLive else { return }
        if previewing { stopPreview(); return }
        previewError = nil
        preparingPreview = true
        previewing = true
        speak(choice.sample, preview: true)
    }

    func previewLive(using models: ModelCatalog) {
        guard !active, usesGPTLive else { return }
        if previewing { stopPreview(); return }
        previewError = nil
        do {
            let key = try models.liveKey(id: liveProviderID)
            guard let provider = models.liveProvider(id: liveProviderID) else { return }
            cycle = UUID()
            let id = cycle
            preparingPreview = true
            previewing = true
            livePreview.start(key: key, credentialID: provider.livePreviewCredentialID,
                              voice: liveVoice, language: liveLanguage) { [weak self] event in
                guard let self, self.cycle == id, self.previewing else { return }
                switch event {
                case .level(let value, let playing): self.publishSpeechLevel(playing ? value : nil)
                case .finished: self.finishPreview()
                case .failure(let message): self.finishPreview(error: message)
                }
            }
        } catch { previewError = error.localizedDescription }
    }

    func stopPreview() {
        if previewing { resetCycle(); previewing = false }
    }

    private func publishSpeechLevel(_ level: Double?) {
        if speechLevels.value != level { speechLevels.send(level) }
        if level != nil, preparingPreview { preparingPreview = false }
    }

    private func finishPreview(error: String? = nil) {
        outputActivity = PlaybackSpeechActivity()
        publishSpeechLevel(nil)
        level = 0
        preparingPreview = false
        previewing = false
        previewError = error
    }

    private func speak(_ text: String, preview: Bool) {
        let id = cycle
        operation = Task { [weak self, output, choice] in
            do {
                try Task.checkCancellation()
                try await output.speak(text, choice: choice, onCaption: { [weak self] phrase in
                    if !preview && self?.cycle == id { self?.showCaption(phrase, reply: true) }
                }) { [weak self] level in
                    guard let self, self.cycle == id else { return }
                    let speaking = self.outputActivity.update(level: level, at: ProcessInfo.processInfo.systemUptime)
                    self.publishSpeechLevel(speaking ? level : nil)
                    self.level = level
                }
                guard let self, self.cycle == id else { return }
                if preview { self.finishPreview(); return }
                if self.turn == nil, let tail = self.remainder, !tail.isEmpty {
                    self.remainder = nil
                    self.speak(tail, preview: false)
                    return
                }
                self.level = 0
                self.outputActivity = PlaybackSpeechActivity()
                self.publishSpeechLevel(nil)
                if self.turn != nil { self.stage = .waiting }
                else { self.nextPhrase() }
            } catch {
                guard let self, self.cycle == id else { return }
                if preview { self.finishPreview(error: error.localizedDescription) }
                else { self.fail(error.localizedDescription) }
            }
        }
    }

    private func fail(_ message: String) {
        let failedShortcut = activation == .shortcut && (stage == .listening || stage == .starting)
        workspace?.message = message
        end()
        if failedShortcut {
            shortcutError = message
            operation = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
                self?.shortcutError = nil
            }
        }
    }

    private func resetCycle() {
        cycle = UUID()
        if shortcutError != nil { shortcutError = nil }
        if previewing { livePreview.stop(); preparingPreview = false }
        if showHoldHint { showHoldHint = false }
        heldFinal = nil
        liveStarted = false
        earlySentence = nil
        remainder = nil
        interrupted = false
        operation?.cancel()
        operation = nil
        input.stop()
        output.stop()
        outputActivity = PlaybackSpeechActivity()
        publishSpeechLevel(nil)
        level = 0
        partial = ""
    }

    private func completeReply() {
        let answered = caption.reply || stage == .speaking
        if caption.reply { fadeCaption(after: 2) }
        else { showCaption("") }
        cleanUp()
        if answered { replyCompleted.send() }
    }

    func end() {
        showCaption("")
        cleanUp()
    }

    private func cleanUp() {
        observations.removeAll()
        if let turn, let session, session.busy, session.items.last?.id == turn { session.stop() }
        turn = nil
        resetCycle()
        live.stop()
        previewing = false
        stage = .off
        session = nil
        workspace = nil
    }
}
