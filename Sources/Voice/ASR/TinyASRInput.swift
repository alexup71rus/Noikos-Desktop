import AVFoundation
import Combine
import Foundation
import os

enum TinyASREvent: Equatable, Sendable {
    case partial(String)
    case final(String)
    case level(Double)
    case failure(String)
}

@MainActor
final class TinyASRInput {
    var microphoneUID = "" {
        didSet {
            guard oldValue != microphoneUID else { return }
            preparation?.cancel()
            preparation = nil
            if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized { prepareInput() }
        }
    }
    private var preparation: Task<AVAudioEngine?, Never>?
    private let worker: TinyASRWorker
    private let languageCode: (String) throws -> String
    private var microphone: TinyASRMicrophone?
    private var listeningID: UUID?
    private var isFinishing = false
    private var onEvent: ((TinyASREvent) -> Void)?

    init(worker: TinyASRWorker = TinyASRWorker(), languageCode: @escaping (String) throws -> String = TinyASRRuntime.languageCode) {
        self.worker = worker
        self.languageCode = languageCode
    }

    // Resolving an explicit input alongside Bluetooth can take a second. Only
    // bind the stopped engine here. Install the tap and start I/O on press.
    private func prepareInput() {
        guard !microphoneUID.isEmpty, preparation == nil else { return }
        preparation = Task.detached(priority: .userInitiated) { [microphoneUID] in
            let engine = AVAudioEngine()
            guard !Task.isCancelled, (try? VoiceMicrophone.configure(engine, uid: microphoneUID)) != nil else { return nil }
            _ = engine.inputNode.outputFormat(forBus: 0)
            return engine
        }
    }

    func start(language: String, automatic: Bool = true, onEvent: @escaping (TinyASREvent) -> Void) async throws {
        stop()
        let id = UUID()
        listeningID = id
        self.onEvent = onEvent
        let post: @Sendable (TinyASREvent) -> Void = { [weak self] event in
            DispatchQueue.main.async { [weak self] in self?.receive(event, id: id) }
        }

        do {
            let code = try languageCode(language)
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                throw TinyASRError("Разрешите Noikos Desktop доступ к микрофону в настройках конфиденциальности macOS.")
            }
            try checkActive(id)
            prepareInput()
            let engine = await preparation?.value ?? AVAudioEngine()
            try checkActive(id)
            // The serial decoder queue loads the model before handling the first
            // samples. Start the microphone immediately so a cold load costs no words.
            worker.start(id: id, language: code, automatic: automatic, post: post)
            let worker = self.worker
            let microphone = try TinyASRMicrophone(engine: engine, uid: microphoneUID, onAudio: { samples in
                worker.append(samples, id: id)
            }, onFailure: { message in
                post(.failure(message))
            })
            self.microphone = microphone
        } catch {
            if listeningID == id { stop(); preparation = nil }
            throw error
        }
    }

    func enableAutomatic() {
        guard let id = listeningID, !isFinishing else { return }
        worker.enableAutomatic(id: id)
    }

    /// Ends capture immediately and finalizes audio already queued for decoding.
    func finish() {
        guard let id = listeningID, !isFinishing else { return }
        guard let microphone else {
            receive(.final(""), id: id)
            return
        }
        isFinishing = true
        microphone.stop()
        self.microphone = nil
        worker.finish(id: id)
    }

    /// Discards an unfinished or still-starting session.
    func stop() {
        let id = listeningID
        listeningID = nil
        isFinishing = false
        onEvent = nil
        if let id { worker.cancel(id: id) }
        microphone?.stop()
        microphone = nil
    }

    private func checkActive(_ id: UUID) throws {
        try Task.checkCancellation()
        guard listeningID == id else { throw CancellationError() }
    }

    private func receive(_ event: TinyASREvent, id: UUID) {
        guard listeningID == id, let onEvent else { return }
        switch event {
        case .failure:
            preparation = nil
            stop()
        case .final:
            stop()
        case .partial, .level:
            break
        }
        onEvent(event)
    }
}

/// AVAudioEngine taps run off the main thread. The converter belongs to the tap.
private final class TinyASRMicrophone {
    private let engine: AVAudioEngine
    private var configurationObserver: AnyCancellable?
    private var tapInstalled = false

    init(engine: AVAudioEngine, uid: String, onAudio: @escaping @Sendable ([Float]) -> Void,
         onFailure: @escaping @Sendable (String) -> Void) throws {
        self.engine = engine
        try VoiceMicrophone.configure(engine, uid: uid)
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0,
              let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: TinyASRRuntime.sampleRate,
                                       channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: format, to: mono) else {
            throw TinyASRError("Не удалось открыть вход микрофона.")
        }
        let ratio = mono.sampleRate / format.sampleRate
        let framesPerTap = AVAudioFrameCount(ceil(Double(TinyASRRuntime.chunkSize) / ratio))
        input.installTap(onBus: 0, bufferSize: framesPerTap, format: format) { buffer, _ in
            guard buffer.frameLength > 0 else { return }
            let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio) + 32)
            guard let output = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: capacity) else { return }
            var consumed = false
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, inputStatus in
                if consumed {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                inputStatus.pointee = .haveData
                return buffer
            }
            if status == .error {
                onFailure(error?.localizedDescription ?? "Не удалось преобразовать звук микрофона.")
            } else if let channel = output.floatChannelData?[0], output.frameLength > 0 {
                onAudio(Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength))))
            }
        }
        tapInstalled = true
        configurationObserver = VoiceMicrophone.observeInterruption(of: engine, onFailure: onFailure)

        do {
            engine.prepare()
            try engine.start()
        } catch {
            stop()
            throw error
        }
    }

    deinit { stop() }

    func stop() {
        configurationObserver = nil
        if tapInstalled {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
    }
}

protocol TinyASRDecoding: AnyObject {
    func append(_ samples: [Float]) throws -> [TinyASREvent]
    func enableAutomatic()
    func finish() throws -> String
    func cancel()
}

/// Owns the cached models and native session on the decoder queue. The tap
/// only puts PCM in the bounded inbox and never waits for a native call.
final class TinyASRWorker: @unchecked Sendable {
    private struct Request: Sendable {
        let id: UUID
        let post: @Sendable (TinyASREvent) -> Void
    }

    private enum Work: Sendable {
        case start(language: String, automatic: Bool)
        case append([Float])
        case enableAutomatic, finish, overflow, cancel
    }

    private struct Inbox: Sendable {
        var request: Request?
        var work = [Work]()
        var bufferedSamples = 0
        var automatic = false
        var acceptingAudio = false
        var overflowed = false
        var draining = false

        mutating func discard() {
            request = nil
            work.removeAll()
            bufferedSamples = 0
            acceptingAudio = false
            overflowed = false
        }

        mutating func next() -> (Request?, Work)? {
            guard !work.isEmpty else { draining = false; return nil }
            let step = work.removeFirst()
            if case let .append(samples) = step { bufferedSamples -= samples.count }
            return (request, step)
        }
    }

    private static let maximumBufferedSamples = 8 * Int(TinyASRRuntime.sampleRate)
    private static let maximumPendingSteps = 256
    private let inbox = OSAllocatedUnfairLock(initialState: Inbox())
    private let queue = DispatchQueue(label: "Noikos.TinyASR", qos: .userInitiated)
    private let engineName: String
    private let makeUtterance: (@Sendable (String, Bool) throws -> any TinyASRDecoding)?
    private var runtime: TinyASRRuntime?
    private var active: (id: UUID, utterance: any TinyASRDecoding)?

    init(engineName: String = "TinyASR", makeUtterance: (@Sendable (String, Bool) throws -> any TinyASRDecoding)? = nil) {
        self.engineName = engineName
        self.makeUtterance = makeUtterance
    }

    func start(id: UUID, language: String, automatic: Bool, post: @escaping @Sendable (TinyASREvent) -> Void) {
        schedule { state in
            state.discard()
            state.request = Request(id: id, post: post)
            state.automatic = automatic
            state.acceptingAudio = true
            state.work.append(.start(language: language, automatic: automatic))
        }
    }

    func append(_ samples: [Float], id: UUID) {
        guard !samples.isEmpty else { return }
        schedule { state in
            guard state.request?.id == id, state.acceptingAudio else { return }
            guard samples.count <= Self.maximumBufferedSamples - state.bufferedSamples,
                  state.work.count < Self.maximumPendingSteps else {
                // A missing span could change what the user said. Reject this
                // turn and release its PCM instead of decoding discontinuous audio.
                state.acceptingAudio = false
                state.overflowed = true
                state.bufferedSamples = 0
                state.work = [.overflow]
                return
            }
            state.work.append(.append(samples))
            state.bufferedSamples += samples.count
        }
    }

    func enableAutomatic(id: UUID) {
        schedule { state in
            guard state.request?.id == id, state.acceptingAudio, !state.automatic else { return }
            state.automatic = true
            state.work.append(.enableAutomatic)
        }
    }

    func finish(id: UUID) {
        schedule { state in
            guard state.request?.id == id, state.acceptingAudio else { return }
            state.acceptingAudio = false
            state.work.append(.finish)
        }
    }

    func cancel(id: UUID) {
        schedule { state in
            guard state.request?.id == id else { return }
            state.discard()
            state.work.append(.cancel)
        }
    }

    private func schedule(_ update: (inout Inbox) -> Void) {
        let launch = inbox.withLock { state in
            update(&state)
            guard !state.draining, !state.work.isEmpty else { return false }
            state.draining = true
            return true
        }
        if launch { queue.async { self.drain() } }
    }

    private func drain() {
        while let (request, step) = inbox.withLock({ $0.next() }) {
            guard let request else { cancelActive(); continue }
            if case .overflow = step {
                cancelActive()
                complete(request, with: .failure("\(engineName) не успевает обработать звук. Повторите фразу."), overflowed: true)
                continue
            }
            guard isCurrent(request) else { continue }
            do {
                switch step {
                case let .start(language, automatic):
                    cancelActive()
                    let utterance = try decoder(language, automatic: automatic, request: request)
                    active = (request.id, utterance)
                case let .append(samples):
                    guard let active, active.id == request.id else { continue }
                    for event in try active.utterance.append(samples) {
                        if case .final = event {
                            self.active = nil
                            complete(request, with: event)
                            break
                        }
                        guard isCurrent(request) else { break }
                        request.post(event)
                    }
                case .enableAutomatic:
                    if active?.id == request.id { active?.utterance.enableAutomatic() }
                case .finish:
                    guard let active, active.id == request.id else { continue }
                    let text = try active.utterance.finish()
                    self.active = nil
                    complete(request, with: .final(text))
                case .overflow, .cancel:
                    break
                }
            } catch {
                cancelActive()
                complete(request, with: .failure(error.localizedDescription))
            }
        }
    }

    private func isCurrent(_ request: Request) -> Bool {
        inbox.withLock { $0.request?.id == request.id && !$0.overflowed }
    }

    private func complete(_ request: Request, with event: TinyASREvent, overflowed: Bool = false) {
        let deliver = inbox.withLock { state in
            guard state.request?.id == request.id, state.overflowed == overflowed else { return false }
            state.discard()
            return true
        }
        if deliver { request.post(event) }
    }

    private func cancelActive() {
        active?.utterance.cancel()
        active = nil
    }

    private func decoder(_ language: String, automatic: Bool, request: Request) throws -> any TinyASRDecoding {
        if let makeUtterance { return try makeUtterance(language, automatic) }
        let runtime = try self.runtime ?? Self.loadRuntime()
        self.runtime = runtime
        guard isCurrent(request) else { throw CancellationError() }
        return try TinyASRUtterance(runtime: runtime, language: language, automatic: automatic)
    }

    private static func loadRuntime() throws -> TinyASRRuntime {
        if Bundle.main.bundleURL.pathExtension == "app",
           let resources = Bundle.main.resourceURL, let frameworks = Bundle.main.privateFrameworksURL {
            return try TinyASRRuntime(resources: resources.appendingPathComponent("TinyASR", isDirectory: true),
                                      libraryURL: frameworks.appendingPathComponent("libtinyasr.dylib"))
        }
        #if DEBUG
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return try TinyASRRuntime(resources: project.appendingPathComponent("Resources/TinyASR", isDirectory: true),
                                  libraryURL: project.appendingPathComponent("Vendor/VoiceASR/libtinyasr.dylib"))
        #else
        throw TinyASRError("Модели TinyASR доступны в пакете Noikos Desktop.app.")
        #endif
    }
}
