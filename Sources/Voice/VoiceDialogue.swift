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
    private enum Speech: Equatable { case preview, reply, progress, failure(resume: Bool), screenComment, reminder }

    struct FeedbackTiming {
        var lookup: Duration = .seconds(VoiceDefaults.shared.settings.timingSeconds.lookup)
        var thinking: Duration = .seconds(VoiceDefaults.shared.settings.timingSeconds.thinking)
        var followUp: Duration = .seconds(VoiceDefaults.shared.settings.timingSeconds.followUp)
        var speechLimit: Duration = .seconds(VoiceDefaults.shared.settings.timingSeconds.speechLimit)
        var screenSpeechLimit: Duration = .seconds(40)
    }

    private let preferences: DialoguePreferences
    private let tinyASR: any DialogueInput
    private let system: any DialogueInput
    private let gigaAM: any DialogueInput
    private let gigaAMAvailable: () -> Bool
    private var refreshingRecognizer = false
    private var input: any DialogueInput {
        switch recognizer {
        case .tinyASR: return tinyASR
        case .system: return system
        case .gigaAM: return gigaAM
        }
    }
    private let output: any DialogueOutput
    private let ducking: VoiceDucking?
    private var duckLease: VoiceDucking.Lease?
    private var restoreBackground: Task<Void, Never>?
    private let live: any LiveConversation
    private let livePreview: any GPTLivePreviewing
    private weak var workspace: DesktopWorkspace?
    private weak var session: ChatSession?
    private var modelID = ""
    private var cycle = UUID()
    private var turn: UUID?
    private var earlySentence: String?
    private var remainder: (text: String, kind: Speech)?
    private let timing: FeedbackTiming
    private var feedback: Task<Void, Never>?
    private var feedbackCount = 0
    private var lookup: VoiceCue?
    let cues: VoiceCueSettings
    let liveCues: VoiceCueSettings
    private var attemptedLookup = false
    private var speechID = UUID()
    @Published private(set) var progressText: String?
    private var interrupted = false
    private var liveStarted = false
    private var heldFinal: String?
    private var operation: Task<Void, Never>?
    private var screenSpeech: Task<Void, Never>?
    private var pendingReminder: (text: String, expires: ContinuousClock.Instant)?
    private var quietSince: ContinuousClock.Instant?
    private var captionTimeout: Task<Void, Never>?
    private var outputActivity = PlaybackSpeechActivity()
    private var observations = Set<AnyCancellable>()
    @Published private(set) var stage: Stage = .off
    @Published private(set) var activation: Activation = .live
    @Published private(set) var caption = Caption()
    @Published private(set) var partial = ""
    // Audio levels must not invalidate the editor, model lists or the entire preferences window.
    let replyCompleted = PassthroughSubject<Void, Never>()
    let replyProse = PassthroughSubject<String, Never>()
    let screenViewing: ScreenViewing
    let liveScreen: GPTLiveScreenSettings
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
        didSet { preferences.sources = sources }
    }
    @Published var fastReplies: Bool {
        didSet { preferences.fastReplies = fastReplies }
    }
    @Published var duckBackground: Bool {
        didSet {
            preferences.duckBackground = duckBackground
            if !duckBackground { endDucking() }
            else if (stage == .speaking || speakingScreenComment) && speechLevels.value != nil { beginDucking() }
        }
    }
    @Published var usesGPTLive: Bool {
        didSet {
            if oldValue != usesGPTLive { screenViewing.endSharing(); end(); previewError = nil }
            preferences.usesGPTLive = usesGPTLive
            updateInput()
        }
    }
    @Published var liveVoice: String {
        didSet {
            if oldValue != liveVoice { stopPreview(); previewError = nil }
            preferences.liveVoice = liveVoice
        }
    }
    @Published private(set) var liveLanguage: String
    @Published private(set) var recognitionLanguage: String
    @Published var liveProviderID: UUID? {
        didSet {
            if oldValue != liveProviderID && usesGPTLive { end(); previewError = nil }
            preferences.liveProviderID = liveProviderID
        }
    }
    var automatic: Bool { activation == .live }
    var holding: Bool { !automatic && (stage == .starting || stage == .listening) }
    var symbol: String { usesGPTLive ? "waveform" : recognizer.symbol }
    @Published var microphoneUID: String {
        didSet {
            preferences.microphoneUID = microphoneUID
            updateInput()
        }
    }
    @Published var recognizer: VoiceRecognizer {
        willSet { if newValue != recognizer { end() } }
        didSet {
            if !refreshingRecognizer { preferences.recognizer = recognizer }
            updateInput()
        }
    }
    @Published var enabled: Bool {
        didSet {
            preferences.enabled = enabled
            if !enabled { screenViewing.endSharing(); end() }
            updateInput()
        }
    }
    @Published var choice: SpeechChoice {
        didSet {
            if choice.language != oldValue.language { end() }
            else if choice != oldValue { stopPreview() }
            preferences.choice = choice
        }
    }
    var active: Bool { stage != .off }
    var speakingScreenComment: Bool { screenSpeech != nil }

    init(input: any DialogueInput, output: any DialogueOutput, defaults: UserDefaults = .standard,
         systemInput: (any DialogueInput)? = nil, gigaAMInput: (any DialogueInput)? = nil,
         gigaAMAvailable: @escaping () -> Bool = { GigaAMFiles().installed },
         live: (any LiveConversation)? = nil,
         livePreview: (any GPTLivePreviewing)? = nil, timing: FeedbackTiming = FeedbackTiming(),
         screenEnvironment: ScreenViewing.Environment = .init(), ducking: VoiceDucking? = nil) {
        self.ducking = ducking
        let preferences = DialoguePreferences(defaults)
        self.preferences = preferences
        duckBackground = preferences.duckBackground
        screenViewing = ScreenViewing(defaults: defaults, environment: screenEnvironment)
        let liveScreen = GPTLiveScreenSettings(defaults: defaults, environment: screenEnvironment)
        self.liveScreen = liveScreen
        self.timing = timing
        let liveCues = VoiceCueSettings(defaults: defaults, live: true)
        self.liveCues = liveCues
        cues = VoiceCueSettings(defaults: defaults)
        self.live = live ?? GPTLiveConversation(makeSocket: { GPTLiveSocket(cues: liveCues, screen: liveScreen) })
        self.livePreview = livePreview ?? GPTLiveVoicePreview()
        sources = preferences.sources
        fastReplies = preferences.fastReplies
        usesGPTLive = preferences.usesGPTLive
        liveVoice = preferences.liveVoice
        liveProviderID = preferences.liveProviderID
        self.tinyASR = input
        self.system = systemInput ?? SystemSpeechInput()
        self.gigaAM = gigaAMInput ?? GigaAMFiles().makeInput()
        self.gigaAMAvailable = gigaAMAvailable
        self.output = output
        microphoneUID = preferences.microphoneUID
        enabled = preferences.enabled
        recognizer = preferences.recognizer
        let savedChoice = preferences.choice
        choice = savedChoice
        liveLanguage = preferences.liveLanguage ?? DialoguePreferences.languageCode(savedChoice.language) ?? VoiceDefaults.shared.primary.code
        recognitionLanguage = preferences.recognitionLanguage
        // Capture the legacy input language before the first independent change to the TTS language.
        preferences.recognitionLanguage = recognitionLanguage
        refreshRecognizerAvailability()
        updateInput()
    }

    func setLiveLanguage(_ value: String) {
        guard let language = DialoguePreferences.languageCode(value), language != liveLanguage else { return }
        stopPreview()
        previewError = nil
        liveLanguage = language
        preferences.liveLanguage = language
    }

    func setRecognitionLanguage(_ value: String) {
        guard let language = DialoguePreferences.languageCode(value, allowsAutomatic: true),
              language != recognitionLanguage else { return }
        end()
        recognitionLanguage = language
        preferences.recognitionLanguage = language
        if !preferences.recognizer.supports(language: language) { recognizer = .builtIn(for: language) }
        refreshRecognizerAvailability()
    }

    func refreshRecognizerAvailability() {
        guard !active else { return }
        let saved = preferences.recognizer
        let available = saved.supports(language: recognitionLanguage) && (saved != .gigaAM || gigaAMAvailable())
        let selected = available ? saved : VoiceRecognizer.builtIn(for: recognitionLanguage)
        guard recognizer != selected else { return }
        // A portable root may be temporarily missing the files. Keep the saved preference
        // so returning to the root containing GigaAM restores the explicit selection.
        refreshingRecognizer = true
        recognizer = selected
        refreshingRecognizer = false
    }

    private func updateInput() {
        tinyASR.microphoneUID = enabled && !usesGPTLive && recognizer == .tinyASR ? microphoneUID : ""
        system.microphoneUID = microphoneUID
        gigaAM.microphoneUID = enabled && !usesGPTLive && recognizer == .gigaAM ? microphoneUID : ""
    }

    func begin(in workspace: DesktopWorkspace, activation: Activation = .live) {
        guard enabled, !workspace.blocked, !active else { return }
        guard usesGPTLive || (workspace.chat.hasConversationModel && !workspace.chat.checkingConversationModel) else {
            workspace.message = "Выберите модель для разговора."
            return
        }
        end()
        if !usesGPTLive {
            refreshRecognizerAvailability()
            workspace.historyMaintenance.voiceBegan()
        }
        self.activation = activation
        self.workspace = workspace
        let chat = workspace.chat
        session = chat
        modelID = workspace.chat.conversationSelectionID
        workspace.message = nil
        chat.error = nil
        workspace.models.selectionChanged.sink { [weak self] in
            guard let self, self.workspace?.chat.conversationSelectionID != self.modelID else { return }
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
        chat.voiceLookup.sink { [weak self] notice in
            guard let self, self.turn == notice.turn, !self.interrupted else { return }
            self.lookupChanged(notice.event)
        }.store(in: &observations)
        chat.$items.sink { [weak self] items in
            guard let self, self.stage == .waiting, !self.interrupted, self.earlySentence == nil,
                  self.session?.conversationFastVoice == true, self.session?.canStreamVoiceEarly == true,
                  let last = items.last, last.id == self.turn, !last.user, last.activities.isEmpty,
                  last.problem == nil, last.interruption == nil, last.toolTurns.isEmpty,
                  let sentence = SpokenText.firstSentence(last.text) else { return }
            self.earlySentence = sentence
            self.clearFeedback()
            self.stage = .speaking
            self.speak(sentence, kind: .reply)
        }.store(in: &observations)
        stage = .ready
        listen()
    }

    private func beginLive(in workspace: DesktopWorkspace) {
        live.microphoneUID = microphoneUID
        let scope = LiveReminderReceipt()
        live.addReminder = workspace.chat.liveReminderHandler(in: scope)
        live.undoReminder = workspace.chat.liveReminderUndoHandler(in: scope)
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
                            self.beginDucking()
                            self.publishSpeechLevel(value)
                            if self.stage != .speaking { self.stage = .speaking }
                            self.level = value
                        } else {
                            self.restoreAfterLivePause()
                            let listening = (self.automatic || self.holding) && self.progressText == nil
                            let next: Stage = listening ? .listening : .waiting
                            if self.stage != next { self.stage = next }
                            self.publishSpeechLevel(nil)
                            self.level = listening ? value : 0
                        }
                    case .subtitle(let text, let reply):
                        self.showCaption(text, reply: reply)
                        self.fadeCaption(after: 3)
                    case .lookup(let cue):
                        let previous = self.progressText
                        self.progressText = cue?.status(self.liveLanguage)
                        if let status = self.progressText {
                            if self.stage != .speaking { self.stage = .waiting }
                            self.showCaption(status, reply: true)
                        } else if self.caption.text == previous {
                            self.showCaption("")
                        }
                    case .failure(let message): self.fail(message)
                    case .closed: self.completeReply()
                    }
                }
                guard self?.cycle == id else { return }
                self?.liveStarted = true
                let role = workspace.chat.conversationRole.instructions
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
        operation = Task { [weak self, input, recognitionLanguage] in
            do {
                try Task.checkCancellation()
                let detectingPause = self?.automatic == true
                try await input.start(language: recognitionLanguage, automatic: detectingPause) { [weak self] event in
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
        return workspace.chat === session && !workspace.blocked && !workspace.chat.checkingConversationModel
            && workspace.chat.hasConversationModel && workspace.chat.conversationSelectionID == modelID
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
        screenViewing.stop()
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
            if !automatic, let workspace { screenViewing.pinForRequest(in: workspace) }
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
        case .level(let value):
            level = min(1, max(value, 0))
            guard pendingReminder != nil, automatic, stage == .listening else { return }
            // Finalize (never discard) any buffered audio before switching to the speaker.
            // If a phrase is underway, let the recognizer finish it as usual.
            guard partial.isEmpty, value < 0.025 else { quietSince = nil; return }
            if let quietSince {
                if ContinuousClock.now - quietSince >= .milliseconds(650) { finishPhrase() }
            } else { quietSince = .now }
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
            // Live has no release event. Bind the display when a phrase is finalized.
            if automatic, let workspace { screenViewing.pinForRequest(in: workspace) }
            let control = workspace.flatMap { screenViewing.prepareTurn(in: $0, dialogue: self) }
            let context = screenViewing.enabled(in: session) ? screenViewing.context(for: session, spoken: true) : nil
            session.send(spokenText: text, fastVoice: fastReplies, voiceSources: sources, screenControl: control,
                         screenContext: context)
            guard session.busy else {
                if let error = session.error { fail(error) } else { end() }
                return
            }
            turn = session.items.last?.id
            if cues.enabled, cues.isEnabled(.thinking, language: choice.language) {
                scheduleFeedback(after: timing.thinking)
            }
        }
    }

    private func lookupChanged(_ event: VoiceLookupEvent) {
        switch event {
        case .started(let source):
            let first = lookup == nil
            lookup = source
            progressText = source.status(choice.language)
            if first && stage == .waiting { scheduleFeedback(after: timing.lookup) }
        case .finished(let failed):
            if failed { lookup = .unavailable }
            progressText = (failed ? VoiceCue.unavailable : .checking).text(choice.language)
        }
        if stage == .waiting, let progressText { showCaption(progressText, reply: true) }
    }

    // Keep fast answers immediate. One update for the whole tool chain and at most one
    // extra acknowledgment if the model takes a long time to choose a tool or finish.
    private func scheduleFeedback(after delay: Duration) {
        feedback?.cancel()
        guard feedbackCount < 2 else { return }
        let id = cycle
        feedback = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled, self.cycle == id, self.stage == .waiting,
                  self.turn != nil, self.session?.busy == true, self.earlySentence == nil else { return }
            let event: VoiceCue
            if let lookup = self.lookup, !self.attemptedLookup {
                self.attemptedLookup = true
                event = lookup
            } else {
                event = self.feedbackCount == 0 ? .thinking : .stillWorking
            }
            guard let cue = self.cues.next(event, language: self.choice.language) else { return }
            self.feedbackCount += 1
            self.stage = .speaking
            self.speak(cue, kind: .progress)
        }
    }

    private func clearFeedback() {
        feedback?.cancel()
        feedback = nil
        lookup = nil
        feedbackCount = 0
        attemptedLookup = false
        progressText = nil
    }

    private func answerReady() {
        if interrupted {
            turn = nil
            interrupted = false
            if stage == .starting { stage = .ready; listen() }
            else { nextPhrase() }
            return
        }
        // A due reminder can append a separate pair while the busy update is queued.
        guard let session, let turn, let last = session.items.last(where: { $0.id == turn }),
              !last.user, session.skillDraft == nil,
              last.interruption == nil || last.interruption == .outputLimit else { end(); return }
        self.turn = nil
        clearFeedback()
        let truncated = last.interruption == .outputLimit
        var reply = last.text
        let failed = truncated ? reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            : last.problem != nil || last.failedToolResponse
        let kind: Speech = failed ? .failure(resume: truncated) : .reply
        if failed { reply = VoiceCue.failure.text(choice.language) }
        if !failed, let earlySentence, reply.hasPrefix(earlySentence) {
            reply = String(reply.dropFirst(earlySentence.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if stage == .speaking { remainder = (reply, kind); return }
        guard !reply.isEmpty else { nextPhrase(); return }
        stage = .speaking
        speak(reply, kind: kind)
    }

    private func nextPhrase() {
        if let text = takeReminder() {
            resetCycle()
            stage = .speaking
            speak(text, kind: .reminder)
            return
        }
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
            guard let self, !Task.isCancelled else { return }
            if let status = self.progressText { self.caption = Caption(text: status, reply: true) }
            else { self.caption = Caption() }
        }
    }

    func preview() {
        guard !active, !usesGPTLive else { return }
        stopScreenComment()
        screenViewing.stop()
        if previewing { stopPreview(); return }
        previewError = nil
        preparingPreview = true
        previewing = true
        speak(choice.sample, kind: .preview)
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

    private func beginDucking() {
        restoreBackground?.cancel()
        restoreBackground = nil
        guard duckBackground, duckLease == nil else { return }
        duckLease = ducking?.begin()
    }

    private func restoreAfterLivePause() {
        // Live emits silence at word boundaries. Don't pump the background audio.
        guard duckLease != nil, restoreBackground == nil else { return }
        restoreBackground = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            self?.endDucking()
        }
    }

    private func endDucking() {
        restoreBackground?.cancel()
        restoreBackground = nil
        if let duckLease { ducking?.end(duckLease) }
        duckLease = nil
    }

    private func finishPreview(error: String? = nil) {
        outputActivity = PlaybackSpeechActivity()
        publishSpeechLevel(nil)
        level = 0
        preparingPreview = false
        previewing = false
        previewError = error
    }

    @discardableResult
    func speakScreenComment(_ text: String, stillRelevant: @escaping @MainActor () -> Bool = { true },
                            onPlayback: @escaping @MainActor (String) -> Void = { _ in },
                            onFailure: @escaping @MainActor () -> Void = {}) -> Bool {
        guard enabled, !usesGPTLive, !active, !previewing, !speakingScreenComment,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        // Keep the dialogue idle while playing a comment so manual input can start normally.
        speak(text, kind: .screenComment, stillRelevant: stillRelevant, onPlayback: onPlayback, onFailure: onFailure)
        return true
    }

    func speakReminder(_ text: String) {
        guard !text.isEmpty else { return }
        if active {
            // Voice input and replies have priority. Never feed an announcement
            // to a microphone or forward a private reminder to the GPT Live socket.
            pendingReminder = (text, .now.advanced(by: .seconds(90)))
            return
        }
        guard !previewing, !speakingScreenComment else { return }
        speak(text, kind: .screenComment)
    }

    private func takeReminder() -> String? {
        defer { pendingReminder = nil; quietSince = nil }
        guard let pendingReminder, pendingReminder.expires > .now else { return nil }
        return pendingReminder.text
    }

    func stopScreenComment() {
        guard let screenSpeech else { return }
        speechID = UUID()
        screenSpeech.cancel()
        output.stop()
        finishScreenComment(keepCaption: false)
    }

    private func finishScreenComment(keepCaption: Bool) {
        speechID = UUID()
        screenSpeech = nil
        endDucking()
        outputActivity = PlaybackSpeechActivity()
        publishSpeechLevel(nil)
        level = 0
        if keepCaption { fadeCaption(after: 2) }
        else { showCaption("") }
    }

    private func speak(_ text: String, kind: Speech,
                       stillRelevant: @escaping @MainActor () -> Bool = { true },
                       onPlayback: @escaping @MainActor (String) -> Void = { _ in },
                       onFailure: @escaping @MainActor () -> Void = {}) {
        if kind == .reply { replyProse.send(text) }
        speechID = UUID()
        let id = speechID
        let source = lookup
        let task = Task { [weak self, output, choice] in
            guard let timing = self?.timing, self?.speechID == id else { return }
            if kind == .progress, self?.session?.busy != true {
                self?.speechFinished(kind)
                return
            }
            var timeout: Task<Void, Never>?
            if kind == .progress || kind == .screenComment || kind == .reminder {
                // A missing audio callback must release the dialogue and the next screen check.
                let limit = kind == .progress ? timing.speechLimit : timing.screenSpeechLimit
                timeout = Task { [weak self] in
                    do { try await Task.sleep(for: limit) } catch { return }
                    guard let self, self.speechID == id else { return }
                    if kind == .screenComment {
                        self.stopScreenComment()
                        onFailure()
                        return
                    }
                    self.operation?.cancel()
                    self.output.stop()
                    self.speechFinished(kind)
                }
            }
            defer { timeout?.cancel() }
            do {
                try Task.checkCancellation()
                try await output.speak(text, choice: choice, shouldPlay: { [weak self] in
                    guard let self, self.speechID == id, stillRelevant() else { return false }
                    // Synthesis or Bluetooth recovery may have outlasted the lookup.
                    if kind == .progress {
                        guard self.turn != nil, self.session?.busy == true, source == self.lookup else { return false }
                    }
                    if kind != .preview { self.beginDucking() }
                    return true
                }, onCaption: { [weak self] phrase in
                    guard let self, self.speechID == id, kind != .preview else { return }
                    if kind == .screenComment { onPlayback(phrase) }
                    self.showCaption(phrase, reply: true)
                }) { [weak self] level in
                    guard let self, self.speechID == id else { return }
                    let speaking = self.outputActivity.update(level: level, at: ProcessInfo.processInfo.systemUptime)
                    self.publishSpeechLevel(speaking ? level : nil)
                    self.level = level
                }
                guard let self, self.speechID == id else { return }
                self.speechFinished(kind)
            } catch {
                guard let self, self.speechID == id else { return }
                switch kind {
                case .preview: self.finishPreview(error: error.localizedDescription)
                case .progress, .reminder: self.speechFinished(kind)
                case .reply, .failure: self.fail(error.localizedDescription)
                case .screenComment:
                    self.finishScreenComment(keepCaption: false)
                    if !(error is CancellationError) { onFailure() }
                }
            }
        }
        if kind == .screenComment { screenSpeech = task }
        else { operation = task }
    }

    private func speechFinished(_ kind: Speech) {
        if kind == .screenComment { finishScreenComment(keepCaption: true); return }
        endDucking()
        speechID = UUID()
        if kind == .preview { finishPreview(); return }
        level = 0
        outputActivity = PlaybackSpeechActivity()
        publishSpeechLevel(nil)
        if kind == .failure(resume: false) {
            screenViewing.stop()
            fadeCaption(after: 3)
            cleanUp()
        } else if let tail = remainder, !tail.text.isEmpty {
            remainder = nil
            speak(tail.text, kind: tail.kind)
        } else if turn != nil {
            stage = .waiting
            if kind == .progress {
                if let progressText { showCaption(progressText, reply: true) }
                else { fadeCaption(after: 2) }
                // Reserve the second cue for the actual source if the model is still deciding.
                if lookup != nil { scheduleFeedback(after: attemptedLookup ? timing.followUp : timing.lookup) }
            }
        } else { nextPhrase() }
    }

    private func fail(_ message: String) {
        let failedShortcut = activation == .shortcut && (stage == .listening || stage == .starting)
        let failedReply = stage == .speaking || stage == .waiting
        let language = usesGPTLive ? liveLanguage : choice.language
        workspace?.message = message
        end()
        if failedReply {
            showCaption(VoiceCue.failure.text(language), reply: true)
            fadeCaption(after: 4)
        }
        if failedShortcut {
            shortcutError = message
            operation = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
                self?.shortcutError = nil
            }
        }
    }

    private func resetCycle() {
        endDucking()
        cycle = UUID()
        speechID = UUID()
        clearFeedback()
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
        quietSince = nil
    }

    private func completeReply() {
        let reminder = takeReminder()
        let answered = caption.reply || stage == .speaking
        if caption.reply { fadeCaption(after: 2) }
        else { showCaption("") }
        cleanUp()
        if answered { replyCompleted.send() }
        screenViewing.stop()
        if let reminder { speakReminder(reminder) }
    }

    func end() {
        stopScreenComment()
        screenViewing.stop()
        showCaption("")
        cleanUp()
    }

    private func cleanUp() {
        observations.removeAll()
        pendingReminder = nil
        if let turn, let session, session.busy, session.items.last?.id == turn { session.stop() }
        turn = nil
        resetCycle()
        live.stop()
        live.addReminder = nil
        live.undoReminder = nil
        previewing = false
        stage = .off
        session = nil
        workspace?.historyMaintenance.voiceEnded()
        workspace = nil
    }
}
