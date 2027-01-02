import Foundation

enum LiveConversationEvent {
    case level(Double, playing: Bool)
    case subtitle(String, reply: Bool)
    case lookup(VoiceCue?)
    case failure(String)
    case closed
}

@MainActor
protocol LiveConversation: AnyObject {
    var microphoneUID: String { get set }
    var addReminder: (@MainActor @Sendable (String, String) async -> String)? { get set }
    var undoReminder: (@MainActor @Sendable () async -> String)? { get set }
    func start(key: String, voice: String, language: String, role: String, onEvent: @escaping (LiveConversationEvent) -> Void) async throws
    func startPushToTalk(key: String, voice: String, language: String, role: String, onEvent: @escaping (LiveConversationEvent) -> Void) async throws
    func finishInput()
    func lockInput()
    func stop()
}

extension LiveConversation {
    var addReminder: (@MainActor @Sendable (String, String) async -> String)? {
        get { nil }
        set {}
    }

    var undoReminder: (@MainActor @Sendable () async -> String)? {
        get { nil }
        set {}
    }
}

/// Live handles the conversation and sends tool requests through its delegation.
@MainActor
final class GPTLiveConversation: LiveConversation {
    var microphoneUID = ""
    var addReminder: (@MainActor @Sendable (String, String) async -> String)?
    var undoReminder: (@MainActor @Sendable () async -> String)?
    private let makeSocket: @MainActor () -> any GPTLiveSocketSession
    private let makeAudio: @MainActor () -> any GPTLiveAudioSession
    private var socket: (any GPTLiveSocketSession)?
    private var audio: (any GPTLiveAudioSession)?
    private var onEvent: ((LiveConversationEvent) -> Void)?
    private var connected = false
    private var held: GPTLiveHeldInput?
    private var reply: GPTLiveHeldReply?
    private var lookingUp = false
    private var replyTask: Task<Void, Never>?

    init(makeSocket: @escaping @MainActor () -> any GPTLiveSocketSession = { GPTLiveSocket() },
         makeAudio: @escaping @MainActor () -> any GPTLiveAudioSession = { GPTLiveAudio() }) {
        self.makeSocket = makeSocket
        self.makeAudio = makeAudio
    }

    func start(key: String, voice: String, language: String, role: String, onEvent: @escaping (LiveConversationEvent) -> Void) async throws {
        try await start(key: key, voice: voice, language: language, role: role, holding: false, onEvent: onEvent)
    }

    func startPushToTalk(key: String, voice: String, language: String, role: String, onEvent: @escaping (LiveConversationEvent) -> Void) async throws {
        try await start(key: key, voice: voice, language: language, role: role, holding: true, onEvent: onEvent)
    }

    private func start(key: String, voice: String, language: String, role: String, holding: Bool,
                       onEvent: @escaping (LiveConversationEvent) -> Void) async throws {
        stop()
        try Task.checkCancellation()
        let socket = makeSocket()
        socket.addReminder = addReminder
        socket.undoReminder = undoReminder
        let audio = makeAudio()
        audio.microphoneUID = microphoneUID
        self.socket = socket
        self.audio = audio
        self.onEvent = onEvent
        held = holding ? GPTLiveHeldInput() : nil
        do {
            // Prepare the queue before microphone capture can produce its first buffer.
            try socket.prepare(key: key, voice: voice, language: language, role: role) { [weak self, weak socket] event in
                guard let self, let socket, self.socket === socket else { return }
                self.receive(event)
            }
            try await audio.start(onInput: { [weak self, weak audio] chunk in
                guard let self, let audio, self.audio === audio else { return }
                self.receiveInput(chunk)
            }, onLevel: { [weak self, weak audio] value, playing in
                guard let self, let audio, self.audio === audio else { return }
                if playing, self.reply?.activity == nil {
                    self.reply?.heardAudio(at: ProcessInfo.processInfo.systemUptime)
                }
                if self.connected || (holding && self.held != nil) { self.onEvent?(.level(value, playing: playing)) }
            }, onError: { [weak self, weak audio] message in
                guard let self, let audio, self.audio === audio else { return }
                self.complete(.failure(message))
            })
            try Task.checkCancellation()
            guard self.socket === socket else { throw CancellationError() }
            try await socket.connect()
            try Task.checkCancellation()
            guard self.socket === socket else { throw CancellationError() }
            connected = true
            if reply != nil { waitForReply() }
        } catch {
            if self.socket === socket { stop() }
            throw error
        }
    }

    func finishInput() {
        guard var held, let audio, let socket else { return }
        self.held = nil
        do {
            // Tear down the input graph synchronously, including while the socket is still connecting.
            if let tail = try audio.finishCapture(), !held.append(tail) {
                throw GPTLiveHeldInput.tooLong
            }
            guard held.hasUtterance else { complete(.closed); return }
            try audio.openPlayback()
            reply = GPTLiveHeldReply(duration: Double(held.pcm.count) / Double(GPTLivePCMQueue.sampleRate * 2))
            socket.appendHeld(held.pcm)
            if connected { waitForReply() }
        } catch {
            complete(.failure(error.localizedDescription))
        }
    }

    func lockInput() {
        guard let held, let socket else { return }
        self.held = nil
        socket.appendHeld(held.pcm)
    }

    func stop() {
        let audio = self.audio
        let socket = self.socket
        let callback = onEvent
        let wasLookingUp = lookingUp
        self.audio = nil
        self.socket = nil
        onEvent = nil
        connected = false
        held = nil
        reply = nil
        lookingUp = false
        replyTask?.cancel()
        replyTask = nil
        audio?.stop()
        socket?.stop()
        if wasLookingUp { callback?(.lookup(nil)) }
    }

    private func receiveInput(_ chunk: GPTLiveCapture.Chunk) {
        if held != nil {
            if held?.append(chunk) == false { complete(.failure(GPTLiveHeldInput.tooLong.localizedDescription)) }
        } else if reply == nil {
            socket?.append(chunk.data)
        }
    }

    private func receive(_ event: GPTLiveEvent) {
        switch event {
        case .audio(let data):
            if held == nil {
                // Quiet speech can stay below the playback indicator's threshold.
                // While a tool is running the progress phrase is not the final reply.
                if let reply, reply.delegationStartedAt == nil, GPTLivePCMQueue.containsAudibleSamples(data) {
                    self.reply?.heardAudio(at: ProcessInfo.processInfo.systemUptime)
                }
                audio?.play(data)
            }
        case .interrupted:
            audio?.interrupt()
        case .subtitle(let text, let isReply):
            if held == nil {
                if isReply { reply?.heardTranscript(at: ProcessInfo.processInfo.systemUptime) }
                onEvent?(.subtitle(text, reply: isReply))
            }
        case .delegatedWorkStarted:
            reply?.beginDelegatedWork(at: ProcessInfo.processInfo.systemUptime)
        case .lookupStarted(let cue):
            reply?.activity = cue
            lookingUp = true
            onEvent?(.lookup(cue))
        case .delegatedWorkFinished(let failed):
            reply?.finishDelegatedWork(at: ProcessInfo.processInfo.systemUptime, failed: failed)
            if lookingUp {
                lookingUp = false
                onEvent?(.lookup(nil))
            }
        case .failure(let message):
            complete(.failure(message))
        case .closed:
            if let reply, reply.delegationStartedAt != nil {
                complete(.failure(reply.didSearch ? "GPT Live завершил сеанс до окончания веб-поиска."
                    : "GPT Live завершил сеанс до получения ответа."))
            } else if let reply, reply.heardAudio || audio?.hasAudiblePlayback == true {
                self.reply?.remoteClosed = true
            } else {
                complete(.closed)
            }
        }
    }

    private func waitForReply() {
        guard replyTask == nil else { return }
        let zeroPCM = Data(repeating: 0, count: GPTLivePCMQueue.sampleRate * 2 / 10)
        replyTask = Task { [weak self] in
            let startedAt = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let self, let reply = self.reply else { return }
                let now = ProcessInfo.processInfo.systemUptime
                let audiblePlayback = self.audio?.hasAudiblePlayback == true
                let sending = !reply.remoteClosed && self.socket?.hasPendingInput == true
                if !sending && reply.finished(at: now, audiblePlayback: audiblePlayback) {
                    self.complete(.closed)
                    return
                }
                if let failure = reply.timeoutMessage(at: now, startedAt: startedAt, audiblePlayback: audiblePlayback) {
                    self.complete(.failure(failure))
                    return
                }
                // The primary socket takes a continuous PCM stream. Give the model silence
                // for end-of-speech detection without keeping any audio input device open.
                if !reply.remoteClosed && !sending { self.socket?.append(zeroPCM) }
            }
        }
    }

    private func complete(_ event: LiveConversationEvent) {
        let callback = onEvent
        stop()
        callback?(event)
    }
}

struct GPTLiveHeldInput {
    static let maxBytes = GPTLivePCMQueue.sampleRate * 2 * 90
    static let tooLong = GPTLiveError("Сообщение для GPT Live слишком длинное. Удерживайте микрофон до 90 секунд.")
    private(set) var pcm = Data()
    private var heardSignal = false

    var hasUtterance: Bool { pcm.count >= GPTLivePCMQueue.sampleRate * 2 * 12 / 100 && heardSignal }

    mutating func append(_ chunk: GPTLiveCapture.Chunk) -> Bool {
        guard chunk.data.count <= Self.maxBytes - pcm.count else { return false }
        pcm.append(chunk.data)
        heardSignal = heardSignal || chunk.level >= 0.1
        return true
    }
}

struct GPTLiveHeldReply {
    let duration: TimeInterval
    init(duration: TimeInterval = 0) { self.duration = duration }

    private(set) var heardAudio = false
    private var lastActivity: TimeInterval = 0
    private(set) var delegationStartedAt: TimeInterval?
    private var delegationFinishedAt: TimeInterval?
    private var delegationFailed = false
    var activity: VoiceCue?
    var didSearch: Bool { activity == .web }
    var remoteClosed = false

    mutating func heardAudio(at time: TimeInterval) {
        if delegationStartedAt == nil { heardAudio = true }
        lastActivity = time
    }

    mutating func heardTranscript(at time: TimeInterval) {
        lastActivity = time
    }

    mutating func beginDelegatedWork(at time: TimeInterval) {
        delegationStartedAt = time
        heardAudio = false
        delegationFinishedAt = nil
        delegationFailed = false
    }

    mutating func finishDelegatedWork(at time: TimeInterval, failed: Bool) {
        delegationStartedAt = nil
        delegationFinishedAt = time
        delegationFailed = failed
    }

    func timeoutMessage(at time: TimeInterval, startedAt: TimeInterval, audiblePlayback: Bool) -> String? {
        if let delegationStartedAt {
            guard time - delegationStartedAt >= 45 else { return nil }
            return didSearch ? "Веб-поиск GPT Live не завершился за 45 секунд."
                : "GPT Live не получил ответ за 45 секунд."
        }
        guard !heardAudio, !audiblePlayback,
              time >= (delegationFinishedAt.map { $0 + 25 } ?? (startedAt + duration + 25)) else { return nil }
        return delegationFailed && didSearch ? "GPT Live не смог выполнить веб-поиск."
            : "GPT Live не ответил на голосовое сообщение."
    }

    func finished(at time: TimeInterval, audiblePlayback: Bool) -> Bool {
        // The primary socket has no output-audio-done event and can stream silence.
        guard !audiblePlayback else { return false }
        // A fast lookup may complete while the progress phrase is still arriving on the voice stream.
        let possibleProgressTail = activity != nil && delegationFinishedAt.map { lastActivity - $0 < 3 } == true
        let quietPeriod: TimeInterval = possibleProgressTail ? 4 : 1.5
        return remoteClosed || (delegationStartedAt == nil && heardAudio && time - lastActivity >= quietPeriod)
    }
}
