import Foundation

enum GPTLiveEvent {
    case audio(Data)
    case subtitle(String, reply: Bool)
    case failure(String)
    case closed
    case interrupted
    case delegatedWorkStarted
    case lookupStarted(VoiceCue)
    case delegatedWorkFinished(failed: Bool)
}

/// Keep audio from the moment the user starts the call. The socket can take
/// longer than a spoken question to connect. Preserve that backlog when
/// recording continues at the same rate as playback after locking Live.
struct GPTLiveInputBuffer {
    private static let second = 48_000
    private var pending = Data()
    private var startupBytes = 0
    private var heldBytes = 0
    var isEmpty: Bool { pending.isEmpty }

    mutating func append(_ data: Data, connecting: Bool) -> Bool {
        let limit = connecting ? Self.second * 15 + heldBytes : Self.second + startupBytes
        guard data.count <= limit - pending.count else { return false }
        pending.append(data)
        if connecting { startupBytes = pending.count }
        return true
    }

    mutating func appendHeld(_ data: Data) -> Bool {
        guard pending.isEmpty, data.count <= GPTLiveHeldInput.maxBytes else { return false }
        pending = data
        heldBytes = data.count
        startupBytes = data.count
        return true
    }

    mutating func take() -> Data? {
        let count = min(Self.second / 10, pending.count - pending.count % 2)
        guard count > 0 else { return nil }
        let data = pending.prefix(count)
        pending.removeFirst(count)
        startupBytes = min(startupBytes, pending.count)
        heldBytes = max(0, heldBytes - count)
        return data
    }
}

/// Pace recorded and pre-handshake PCM on a monotonic 24 kHz timeline.
/// A late network write must not cause the next seconds of audio to burst.
struct GPTLiveInputClock {
    private var next: TimeInterval = 0

    mutating func reserve(bytes: Int, now: TimeInterval) -> TimeInterval {
        let start = max(next, now - 0.015)
        next = start + Double(bytes) / Double(GPTLivePCMQueue.sampleRate * 2)
        return max(0, start - now)
    }
}

@MainActor
protocol GPTLiveSocketSession: AnyObject {
    var hasPendingInput: Bool { get }
    func prepare(key: String, voice: String, language: String, role: String,
                 onEvent: @escaping (GPTLiveEvent) -> Void) throws
    func connect() async throws
    func append(_ pcm: Data)
    func appendHeld(_ pcm: Data)
    func stop()
}

@MainActor
final class GPTLiveSocket: GPTLiveSocketSession, GPTLivePreviewSocketSession {
    enum Purpose { case conversation, voicePreview }
    private static let settings = VoiceDefaults.shared.settings.live
    static let voices = settings.voices

    var hasPendingInput: Bool { connection?.hasPendingInput ?? false }
    private let cues: VoiceCueSettings
    private let screen: GPTLiveScreenSettings?

    init(cues: VoiceCueSettings? = nil, screen: GPTLiveScreenSettings? = nil) {
        self.cues = cues ?? VoiceCueSettings(defaults: .standard, live: true)
        self.screen = screen
    }

    private var connection: GPTLiveConnection?
    private var startupMessage: URLSessionWebSocketTask.Message?

    func prepare(key: String, voice: String, language: String, role: String,
                 onEvent: @escaping (GPTLiveEvent) -> Void) throws {
        let selectedVoice = Self.voices.contains(voice) ? voice : Self.settings.voice
        let replyLanguage = VoiceDefaults.shared.language(language).responseLanguage
        let instructions = DefaultResources.render(Self.settings.conversation, ["language": replyLanguage])
        try prepare(key: key, voice: selectedVoice,
                    instructions: instructions + "\n" + role,
                    purpose: .conversation,
                    progressUpdate: { [cues] event in cues.next(event, language: language) },
                    onEvent: onEvent)
    }

    func preparePreview(key: String, voice: String, onEvent: @escaping (GPTLiveEvent) -> Void) throws {
        guard Self.voices.contains(voice) else { throw GPTLiveError("Этот голос GPT Live недоступен.") }
        try prepare(key: key, voice: voice,
                    instructions: Self.settings.preview,
                    purpose: .voicePreview,
                    onEvent: onEvent)
    }

    private func prepare(key: String, voice: String, instructions: String, purpose: Purpose, progressUpdate: ((VoiceCue) -> String?)? = nil,
                         onEvent: @escaping (GPTLiveEvent) -> Void) throws {
        try Task.checkCancellation()
        stop()
        let apiKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !apiKey.isEmpty else { throw GPTLiveError("Добавьте ключ OpenAI для GPT Live.") }
        let screenAccess = purpose == .conversation ? screen?.session(key: apiKey) : nil
        startupMessage = try GPTLiveConnection.message(Self.sessionStart(
            voice: voice, instructions: instructions, purpose: purpose, screenEnabled: screenAccess != nil
        ))
        connection = GPTLiveConnection(key: apiKey, progressUpdate: progressUpdate, screen: screenAccess, onEvent: onEvent)
    }

    static func progressCommentary(_ content: String, eventID: String) -> [String: Any] {
        [
            "type": "session.commentary.append",
            "event_id": eventID,
            "delegation_id": NSNull(),
            "content": content,
        ]
    }

    static func sessionStart(
        voice: String, instructions: String, purpose: Purpose, screenEnabled: Bool = false
    ) -> [String: Any] {
        let delegation: [String: Any]
        var liveInstructions = instructions
        if purpose == .conversation {
            let screen = GPTLiveScreenInstructions.shared
            var tools: [[String: Any]] = [["type": "web_search"]]
            var responses: [String: Any] = ["model": settings.backendModel, "tool_choice": "auto"]
            if settings.backendReasoning != .automatic {
                responses["reasoning"] = ["effort": settings.backendReasoning.rawValue]
            }
            if screenEnabled {
                tools.append(screen.tool)
                responses["instructions"] = screen.backend
                responses["parallel_tool_calls"] = false
            }
            responses["tools"] = tools
            delegation = ["type": "responses", "responses": responses]
            liveInstructions += "\n" + (screenEnabled ? screen.enabled : screen.disabled)
        } else {
            delegation = ["type": "client"]
        }
        return [
            "type": "session.start",
            "session": [
                "model": settings.model,
                "instructions": liveInstructions,
                "audio": ["format": ["type": "audio/pcm", "rate": 24_000], "output": ["voice": voice]],
                "delegation": delegation,
                "store": false,
            ],
        ]
    }

    func connect() async throws {
        guard let next = connection, let start = startupMessage else { throw CancellationError() }
        startupMessage = nil
        do {
            try await withTaskCancellationHandler {
                try await next.start(with: start)
                try Task.checkCancellation()
                guard connection === next else { throw CancellationError() }
            } onCancel: {
                Task { @MainActor in next.stop() }
            }
        } catch {
            if connection === next { connection = nil }
            next.stop()
            throw error
        }
    }

    func requestPreviewSpeech(_ instructions: String) async throws {
        guard let connection else { throw CancellationError() }
        try await connection.requestPreviewSpeech(instructions)
    }

    func append(_ pcm: Data) { connection?.append(pcm) }
    func appendHeld(_ pcm: Data) { connection?.append(pcm, held: true) }

    func stop() {
        let previous = connection
        connection = nil
        startupMessage = nil
        previous?.stop()
    }
}

struct GPTLiveError: LocalizedError {
    let message: String

    init(_ message: String) { self.message = message }

    var errorDescription: String? { message }
}

private final class GPTLiveSessionDelegate: NSObject, URLSessionTaskDelegate {
    // This connection carries a user-supplied credential for exactly api.openai.com.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct GPTLiveServerEvent: Decodable {
    struct ServerError: Decodable {
        let code: String?
        let client_event_id: String?
    }
    struct Delegation: Decodable {
        let id: String
        let target: String
        let response_id: String?
    }
    struct ResponseEvent: Decodable {
        struct Response: Decodable { let id: String? }
        struct Item: Decodable {
            struct Caller: Decodable { let type: String? }
            let type: String?
            let call_id: String?
            let name: String?
            let arguments: String?
            let status: String?
            let caller: Caller?
        }
        let type: String
        let response_id: String?
        let response: Response?
        let item: Item?
    }

    let type: String
    let delta: String?
    let start_ms: Int?
    let end_ms: Int?
    let reason: String?
    let offset_ms: Int?
    let error: ServerError?
    let delegation: Delegation?
    let delegation_id: String?
    let event: ResponseEvent?
}

struct GPTLiveResponsesProgress {
    private var active = Set<String>()
    private var failed = false
    private var announcedWebSearch = false

    mutating func receive(_ notice: GPTLiveServerEvent) -> GPTLiveEvent? {
        if notice.type == "session.delegation.created", let delegation = notice.delegation,
           delegation.target == "responses", !delegation.id.isEmpty {
            let first = active.isEmpty
            active.insert(delegation.id)
            if first {
                failed = false
                announcedWebSearch = false
                return .delegatedWorkStarted
            }
        } else if notice.type == "response.event", let id = notice.delegation_id, let event = notice.event {
            switch event.type {
            case "response.web_search_call.in_progress", "response.web_search_call.searching":
                guard active.contains(id), !announcedWebSearch else { return nil }
                announcedWebSearch = true
                return .lookupStarted(.web)
            case "response.completed", "response.failed", "response.incomplete", "response.cancelled", "error":
                guard active.remove(id) != nil else { return nil }
                failed = failed || event.type != "response.completed"
                if active.isEmpty { return .delegatedWorkFinished(failed: failed) }
            default:
                break
            }
        }
        return nil
    }
}

@MainActor
private final class GPTLiveConnection {
    private enum State { case connecting, active, closing, finished }

    private struct Caption {
        var text = ""
        var lastEnd: Int?

        mutating func append(_ fragment: String, start: Int?, end: Int?) -> String {
            // GPT Live supplies timeline fragments without a turn identifier.
            if let start, let lastEnd, start > lastEnd, start - lastEnd > 1_000 { text = "" }
            text.append(fragment)
            if text.count > 512 { text = String(text.suffix(512)) }
            if let end { lastEnd = max(lastEnd ?? end, end) }
            return text
        }
    }

    private let session: URLSession
    private let socket: URLSessionWebSocketTask
    private var onEvent: ((GPTLiveEvent) -> Void)?
    private var state = State.connecting
    private var startup: CheckedContinuation<Void, Error>?
    private var reader: Task<Void, Never>?
    private var writer: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var heartbeat: Task<Void, Never>?
    private var awaitingPong = false
    private var activityToken: (any NSObjectProtocol)?
    private var queuedPCM = GPTLiveInputBuffer()
    private var inputClock = GPTLiveInputClock()
    var hasPendingInput: Bool { writer != nil || !queuedPCM.isEmpty }
    private var inputCaption = Caption()
    private var outputCaption = Caption()
    private var responsesProgress: GPTLiveResponsesProgress?
    private let progressUpdate: ((VoiceCue) -> String?)?
    private var pendingCommentary: URLSessionWebSocketTask.Message?
    private let screen: GPTLiveScreenAccess?
    private var screenProgress: GPTLiveScreenProgress?
    private var screenCapture: (round: GPTLiveScreenProgress.Round, task: Task<Void, Never>, timeout: Task<Void, Never>)?
    private var pendingScreenResults: [(round: GPTLiveScreenProgress.Round, frame: ScreenSnapshot.Result?)] = []
    private static let progressEventIDPrefix = "live_progress_"

    init(key: String, progressUpdate: ((VoiceCue) -> String?)?, screen: GPTLiveScreenAccess?,
         onEvent: @escaping (GPTLiveEvent) -> Void) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration, delegate: GPTLiveSessionDelegate(), delegateQueue: nil)
        var request = URLRequest(url: URL(string: "wss://api.openai.com/v1/live/sessions")!)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = 1_048_576
        self.onEvent = onEvent
        self.progressUpdate = progressUpdate
        self.screen = screen
        screenProgress = screen == nil ? nil : GPTLiveScreenProgress()
        responsesProgress = progressUpdate == nil ? nil : GPTLiveResponsesProgress()
    }

    deinit { session.invalidateAndCancel() }

    static func message(_ body: [String: Any]) throws -> URLSessionWebSocketTask.Message {
        let json = try JSONSerialization.data(withJSONObject: body)
        return .string(String(decoding: json, as: UTF8.self))
    }

    func start(with firstMessage: URLSessionWebSocketTask.Message) async throws {
        guard state == .connecting else { throw CancellationError() }
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { continuation in
            startup = continuation
            deadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                self?.fail(GPTLiveError("GPT Live не ответил за 15 секунд."))
            }
            socket.resume()
            reader = Task { [weak self, socket] in
                do {
                    try await socket.send(firstMessage)
                    while !Task.isCancelled {
                        let message = try await socket.receive()
                        guard self?.receive(message) == true else { return }
                    }
                } catch {
                    self?.transportFailed(error)
                }
            }
        }
    }

    func append(_ pcm: Data, held: Bool = false) {
        guard (state == .active || state == .connecting), !pcm.isEmpty else { return }
        // The service uses a continuous PCM timeline. Truncating a stalled
        // queue silently changes the user's words and transcript timestamps.
        if held { screenProgress?.pinHeldTarget(screen?.pin()) }
        let queued = held ? queuedPCM.appendHeld(pcm) : queuedPCM.append(pcm, connecting: state == .connecting)
        guard queued else {
            fail(GPTLiveError("Соединение с GPT Live не успевает передавать звук. Запустите разговор снова."))
            return
        }
        if state == .active { startWriter() }
    }

    func requestPreviewSpeech(_ instructions: String) async throws {
        try Task.checkCancellation()
        guard state == .active else { throw CancellationError() }
        let message = try Self.message([
            "type": "session.instructions.append",
            "delegation_id": NSNull(),
            "content": instructions,
        ])
        do {
            try await socket.send(message)
        } catch {
            try Task.checkCancellation()
            throw GPTLiveError("Не удалось запросить образец голоса GPT Live.")
        }
    }

    func stop() {
        onEvent = nil
        clearScreenWork()
        switch state {
        case .connecting:
            finish(error: CancellationError())
        case .active:
            state = .closing
            heartbeat?.cancel()
            heartbeat = nil
            queuedPCM = GPTLiveInputBuffer()
            // Retain this connection until the server finalizes it or the close deadline elapses.
            deadline = Task {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                finish()
            }
            startWriter()
        case .closing, .finished:
            break
        }
    }

    private func startWriter() {
        guard writer == nil else { return }
        writer = Task { [weak self, socket] in
            do {
                while !Task.isCancelled {
                    if self?.state == .closing {
                        try await socket.send(.string(#"{"type":"session.close"}"#))
                        break
                    }
                    guard let self, self.state == .active else { break }
                    if !self.pendingScreenResults.isEmpty {
                        let result = self.pendingScreenResults.removeFirst()
                        try await self.sendScreenResult(result.round, frame: result.frame)
                        continue
                    }
                    if let update = self.pendingCommentary {
                        self.pendingCommentary = nil
                        // A best-effort update shares the existing writer. Keep reading PCM and
                        // terminal events even while the transport is busy sending it.
                        try? await socket.send(update)
                        continue
                    }
                    guard let pcm = self.queuedPCM.take() else { break }
                    let delay = self.inputClock.reserve(bytes: pcm.count, now: ProcessInfo.processInfo.systemUptime)
                    if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
                    guard self.state == .active else { continue }
                    let outgoing = try Self.message(["type": "session.input_audio.append", "audio": pcm.base64EncodedString()])
                    try await socket.send(outgoing)
                }
                self?.writer = nil
            } catch {
                self?.transportFailed(error)
            }
        }
    }

    private func receive(_ message: URLSessionWebSocketTask.Message) -> Bool {
        guard state != .finished else { return false }
        let data: Data
        switch message {
        case .string(let text): data = Data(text.utf8)
        case .data(let bytes): data = bytes
        @unknown default: return true
        }
        guard let event = try? JSONDecoder().decode(GPTLiveServerEvent.self, from: data) else { return true }
        let action = state == .active ? screenProgress?.receive(event, now: ProcessInfo.processInfo.systemUptime,
                                                               display: { [screen] in screen?.pin() }) : nil
        if let capture = screenCapture, screenProgress?.permitsFrame(for: capture.round) != true {
            resolveScreenCapture(capture.round, frame: nil)
        }
        switch event.type {
        case "session.started" where state == .connecting:
            state = .active
            startWriter()
            deadline?.cancel()
            deadline = nil
            activityToken = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                                 reason: "GPT Live voice conversation")
            let continuation = startup
            startup = nil
            continuation?.resume()
            startHeartbeat()
        case "session.closed":
            switch event.reason {
            case "connection_lost":
                fail(GPTLiveError("Соединение с GPT Live прервано."))
            case "expired":
                fail(GPTLiveError("Лимит времени сессии GPT Live исчерпан. Запустите разговор снова."))
            case "content":
                fail(GPTLiveError("OpenAI завершил разговор из-за фильтра безопасности GPT Live."))
            case "error" where state != .closing:
                fail(GPTLiveError("OpenAI завершил сессию GPT Live с ошибкой."))
            default:
                if state == .connecting {
                    fail(GPTLiveError("OpenAI закрыл соединение до запуска GPT Live."))
                } else {
                    finish(event: .closed)
                }
            }
        case "error":
            if event.error?.client_event_id?.hasPrefix(Self.progressEventIDPrefix) == true { break }
            fail(GPTLiveError(serverErrorMessage(code: event.error?.code)))
        case "session.delegation.created", "response.event":
            switch action {
            case .run(let round):
                startScreenCapture(round)
                return state != .finished
            case .hold:
                return state != .finished
            case .pass, nil:
                break
            }
            if state == .active, let progress = responsesProgress?.receive(event) {
                publish(progress)
            }
        case "session.output_audio.delta" where state == .active:
            if let encoded = event.delta, let pcm = Data(base64Encoded: encoded), !pcm.isEmpty,
               pcm.count.isMultiple(of: 2) { onEvent?(.audio(pcm)) }
        case "session.input_transcript.delta", "session.output_transcript.delta":
            if let text = event.delta, !text.isEmpty, state == .active {
                let reply = event.type == "session.output_transcript.delta"
                let caption = reply ? outputCaption.append(text, start: event.start_ms, end: event.end_ms)
                    : inputCaption.append(text, start: event.start_ms, end: event.end_ms)
                onEvent?(.subtitle(caption, reply: reply))
            }
        default:
            break
        }
        return state != .finished
    }

    private func publish(_ progress: GPTLiveEvent) {
        onEvent?(progress)
        if case .lookupStarted(let cue) = progress, state == .active, !Task.isCancelled,
           let update = progressUpdate?(cue) {
            let body = GPTLiveSocket.progressCommentary(update, eventID: Self.progressEventIDPrefix + UUID().uuidString)
            pendingCommentary = try? Self.message(body)
            startWriter()
        } else if case .delegatedWorkFinished = progress {
            pendingCommentary = nil
        }
    }

    private func startScreenCapture(_ round: GPTLiveScreenProgress.Round) {
        guard let screen, let utterance = round.currentUtterance, let target = round.target, screenCapture == nil,
              screen.isEnabled(), screenProgress?.permitsFrame(for: round) == true else {
            enqueueScreenResult(round, frame: nil)
            return
        }
        let task = Task { [weak self] in
            // Live has no transcript-done event. Allow a queued correction to
            // invalidate the candidate before starting the independent check.
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard self?.state == .active, self?.screenProgress?.permitsFrame(for: round) == true,
                  screen.isEnabled(), !Task.isCancelled else {
                self?.resolveScreenCapture(round, frame: nil)
                return
            }
            let frame = await screen.capture(utterance, using: target)
            guard !Task.isCancelled else { return }
            self?.resolveScreenCapture(round, frame: frame)
        }
        let timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            self?.resolveScreenCapture(round, frame: nil)
        }
        screenCapture = (round, task, timeout)
    }

    private func resolveScreenCapture(_ round: GPTLiveScreenProgress.Round, frame: ScreenSnapshot.Result?) {
        guard let capture = screenCapture, capture.round.delegationID == round.delegationID,
              capture.round.responseID == round.responseID else { return }
        screenCapture = nil
        capture.timeout.cancel()
        capture.task.cancel()
        enqueueScreenResult(round, frame: frame)
    }

    private func enqueueScreenResult(_ round: GPTLiveScreenProgress.Round, frame: ScreenSnapshot.Result?) {
        guard state == .active, screenProgress?.awaitsResult(for: round) == true else { return }
        let canShare = screen?.isEnabled() == true && screenProgress?.permitsFrame(for: round) == true
        pendingScreenResults.append((round, canShare ? frame : nil))
        startWriter()
    }

    private func sendScreenResult(_ round: GPTLiveScreenProgress.Round, frame: ScreenSnapshot.Result?) async throws {
        guard state == .active, !Task.isCancelled, screenProgress?.awaitsResult(for: round) == true else { return }
        let canShare = screen?.isEnabled() == true && screenProgress?.permitsFrame(for: round) == true
            && frame?.accessValid() == true
        let commands = round.commands(jpeg: canShare ? frame?.jpeg : nil)
        // The image, when present, is sent once in its matched function result.
        // If that write fails, close instead of retrying it on another response.
        for command in commands.dropLast() {
            guard state == .active, !Task.isCancelled, screenProgress?.awaitsResult(for: round) == true else { return }
            try await socket.send(Self.message(command))
        }
        guard state == .active, !Task.isCancelled, screenProgress?.awaitsResult(for: round) == true,
              let continuation = commands.last else { return }
        // The status appears only after a validated frame was actually sent.
        if canShare, frame != nil, screenProgress?.permitsFrame(for: round) == true {
            publish(.lookupStarted(.screen))
        }
        screenProgress?.sentResult(for: round)
        try await socket.send(Self.message(continuation))
    }

    private func clearScreenWork() {
        screenCapture?.task.cancel()
        screenCapture?.timeout.cancel()
        screenCapture = nil
        pendingScreenResults.removeAll()
        screenProgress = nil
    }

    private func startHeartbeat() {
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
                self?.ping()
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                if self?.awaitingPong == true {
                    self?.fail(GPTLiveError("Потеряно соединение с GPT Live."))
                    return
                }
            }
        }
    }

    private func ping() {
        awaitingPong = true
        socket.sendPing { [weak self] error in
            Task { @MainActor in
                guard let self, self.state == .active else { return }
                self.awaitingPong = false
                if let error { self.transportFailed(error) }
            }
        }
    }

    private func transportFailed(_ error: Error) {
        guard state != .finished else { return }
        if state == .closing { finish(); return }
        let status = (socket.response as? HTTPURLResponse)?.statusCode
        if status == 401 || status == 403 {
            fail(GPTLiveError("OpenAI отклонил подключение. Проверьте ключ и доступ к GPT Live."))
        } else if let status, status >= 400 {
            fail(GPTLiveError("OpenAI отклонил подключение к GPT Live (HTTP \(status))."))
        } else {
            let code = (error as NSError).code
            fail(GPTLiveError("Соединение с GPT Live прервано (код \(code))."))
        }
    }

    private func serverErrorMessage(code: String?) -> String {
        switch code {
        case "input_audio_rate_limit_exceeded":
            return "GPT Live не успел принять запись. Попробуйте ещё раз."
        case "invalid_api_key", "invalid_authentication":
            return "OpenAI отклонил ключ для GPT Live."
        case "model_not_found", "insufficient_permissions":
            return "У ключа OpenAI нет доступа к GPT Live."
        default:
            guard let code, code.utf8.count <= 64,
                  code.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 95 })
            else { return "OpenAI вернул ошибку GPT Live." }
            return "OpenAI вернул ошибку GPT Live (\(code))."
        }
    }

    private func fail(_ error: GPTLiveError) {
        let event: GPTLiveEvent? = state == .active ? .failure(error.message) : nil
        finish(error: error, event: event)
    }

    private func finish(error: Error? = nil, event: GPTLiveEvent? = nil) {
        guard state != .finished else { return }
        state = .finished
        clearScreenWork()
        deadline?.cancel()
        reader?.cancel()
        writer?.cancel()
        heartbeat?.cancel()
        deadline = nil
        reader = nil
        writer = nil
        heartbeat = nil
        if let activityToken { ProcessInfo.processInfo.endActivity(activityToken) }
        activityToken = nil
        queuedPCM = GPTLiveInputBuffer()
        socket.cancel(with: .normalClosure, reason: nil)
        session.finishTasksAndInvalidate()
        let continuation = startup
        startup = nil
        continuation?.resume(throwing: error ?? CancellationError())
        let handler = onEvent
        onEvent = nil
        if let event { handler?(event) }
    }
}
