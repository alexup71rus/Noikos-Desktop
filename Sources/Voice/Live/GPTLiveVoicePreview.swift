import Foundation

@MainActor
protocol GPTLivePreviewing: AnyObject {
    func start(key: String, credentialID: UUID, voice: String, language: String,
               onEvent: @escaping (GPTLiveVoicePreview.Event) -> Void)
    func stop()
}

@MainActor
protocol GPTLivePreviewSocketSession: AnyObject {
    var hasPendingInput: Bool { get }
    func preparePreview(key: String, voice: String, onEvent: @escaping (GPTLiveEvent) -> Void) throws
    func connect() async throws
    func requestPreviewSpeech(_ instructions: String) async throws
    func append(_ pcm: Data)
    func stop()
}

@MainActor
final class GPTLiveVoicePreview: GPTLivePreviewing {
    enum Event {
        case level(Double, playing: Bool)
        case finished
        case failure(String)
    }

    private struct SampleKey: Equatable {
        let voice: String
        let language: String
    }

    private struct Recording {
        let key: SampleKey
        var pcm = Data()
        var lastSpeechEnd = 0
    }

    private let makeSocket: @MainActor () -> any GPTLivePreviewSocketSession
    private let makeAudio: @MainActor () -> any GPTLiveAudioSession
    private var socket: (any GPTLivePreviewSocketSession)?
    private var audio: (any GPTLiveAudioSession)?
    private var task: Task<Void, Never>?
    private var sessionID: UUID?
    private var reply = GPTLiveHeldReply()
    private var onEvent: ((Event) -> Void)?
    private var cacheCredentialID: UUID?
    private var cache: [(key: SampleKey, pcm: Data)] = []
    private var recording: Recording?

    init(makeSocket: @escaping @MainActor () -> any GPTLivePreviewSocketSession = { GPTLiveSocket() },
         makeAudio: @escaping @MainActor () -> any GPTLiveAudioSession = { GPTLiveAudio() }) {
        self.makeSocket = makeSocket
        self.makeAudio = makeAudio
    }

    func start(key: String, credentialID: UUID, voice: String, language: String, onEvent: @escaping (Event) -> Void) {
        stop()
        if cacheCredentialID != credentialID {
            cache.removeAll()
            cacheCredentialID = credentialID
        }
        let sample = SampleKey(voice: voice, language: language)
        let cached = cachedSample(for: sample)
        let id = UUID()
        let socket = cached == nil ? makeSocket() : nil
        let audio = makeAudio()
        self.sessionID = id
        self.socket = socket
        self.audio = audio
        self.onEvent = onEvent
        do {
            try socket?.preparePreview(key: key, voice: voice) { [weak self] event in
                guard self?.sessionID == id else { return }
                self?.receive(event)
            }
            try audio.openPlayback(onLevel: { [weak self] level, playing in
                guard self?.sessionID == id else { return }
                self?.onEvent?(.level(level, playing: playing))
            }, onError: { [weak self] message in
                guard self?.sessionID == id else { return }
                self?.complete(.failure(message))
            })
        } catch {
            complete(.failure(error.localizedDescription))
            return
        }
        guard sessionID == id else { return }
        if let cached {
            playCached(cached, id: id, audio: audio)
            return
        }
        guard let socket else { return }

        recording = Recording(key: sample)
        let instructions = Self.instructions(language: language)
        task = Task { [weak self] in
            do {
                try Task.checkCancellation()
                try await socket.connect()
                try Task.checkCancellation()
                try await socket.requestPreviewSpeech(instructions)
                let startedAt = ProcessInfo.processInfo.systemUptime
                while !Task.isCancelled, self?.advance(id: id, startedAt: startedAt) == true {
                    try await Task.sleep(for: .milliseconds(100))
                }
            } catch {
                guard self?.sessionID == id else { return }
                self?.complete(.failure(error.localizedDescription))
            }
        }
    }

    func stop() {
        sessionID = nil
        onEvent = nil
        task?.cancel()
        task = nil
        socket?.stop()
        socket = nil
        audio?.stop()
        audio = nil
        reply = GPTLiveHeldReply()
        recording = nil
    }

    private func receive(_ event: GPTLiveEvent) {
        switch event {
        case .audio(let data):
            var chunk = GPTLivePCMQueue()
            chunk.append(data)
            let audible = chunk.hasAudibleSamples
            if audible {
                reply.heardAudio(at: ProcessInfo.processInfo.systemUptime)
            }
            if reply.heardAudio {
                record(data, audible: audible)
                audio?.play(data)
            }
        case .subtitle(_, reply: true):
            reply.heardTranscript(at: ProcessInfo.processInfo.systemUptime)
        case .closed:
            if reply.heardAudio {
                reply.remoteClosed = true
            } else {
                complete(.failure("GPT Live завершил сеанс без образца голоса."))
            }
        case .failure(let message):
            complete(.failure(message))
        case .subtitle, .interrupted, .delegatedWorkStarted, .webSearchStarted, .delegatedWorkFinished:
            break
        }
    }

    private func advance(id: UUID, startedAt: TimeInterval) -> Bool {
        guard sessionID == id, let socket else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        let playing = reply.remoteClosed ? audio?.hasPendingPlayback : audio?.hasAudiblePlayback
        if reply.finished(at: now, audiblePlayback: playing == true) {
            rememberSample()
            complete(.finished)
            return false
        }
        if now - startedAt >= 15 {
            complete(reply.heardAudio ? .finished : .failure("GPT Live не прислал образец голоса за 15 секунд."))
            return false
        }
        // The Live timeline advances on input frames, so supply generated silence at real-time pace.
        if !reply.remoteClosed && !socket.hasPendingInput { socket.append(Self.silence) }
        return true
    }

    private func complete(_ event: Event) {
        let callback = onEvent
        stop()
        callback?(event)
    }

    private func cachedSample(for key: SampleKey) -> Data? {
        guard let index = cache.firstIndex(where: { $0.key == key }) else { return nil }
        let sample = cache.remove(at: index)
        cache.append(sample)
        return sample.pcm
    }

    private func record(_ pcm: Data, audible: Bool) {
        guard let count = recording?.pcm.count else { return }
        guard pcm.count <= Self.maximumSampleBytes - count else {
            recording = nil
            return
        }
        recording?.pcm.append(pcm)
        if audible { recording?.lastSpeechEnd = count + pcm.count }
    }

    private func rememberSample() {
        guard let recording, recording.lastSpeechEnd > 0 else { return }
        let end = recording.lastSpeechEnd + GPTLivePCMQueue.sampleRate * 2 / 4
        cache.append((recording.key, Data(recording.pcm.prefix(end))))
        if cache.count > 6 { cache.removeFirst() }
    }

    private func playCached(_ pcm: Data, id: UUID, audio: any GPTLiveAudioSession) {
        audio.play(pcm)
        guard sessionID == id else { return }
        // The player accounts for the device's output delay, including Bluetooth.
        let expectedDuration = Double(pcm.count) / Double(GPTLivePCMQueue.sampleRate * 2)
        let deadline = ProcessInfo.processInfo.systemUptime + expectedDuration + 8
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.sessionID == id else { return }
                if !audio.hasPendingPlayback {
                    self.complete(.finished)
                    return
                }
                if ProcessInfo.processInfo.systemUptime >= deadline {
                    self.complete(.failure("Не удалось закончить воспроизведение образца голоса."))
                    return
                }
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
        }
    }

    private static let maximumSampleBytes = GPTLivePCMQueue.sampleRate * 2 * 15
    private static let silence = Data(repeating: 0, count: GPTLivePCMQueue.sampleRate * 2 / 10)

    private static func instructions(language: String) -> String {
        let script = switch language {
        case "en": "Hello! It's a lovely day for a walk and a good conversation."
        case "uk": "Привіт! Сьогодні чудова погода для прогулянки й цікавої розмови."
        default: "Привет! Сегодня отличная погода для прогулки и хорошего разговора."
        }
        return "Speak immediately. Read this exact line aloud once, then remain silent: \(script)"
    }
}
