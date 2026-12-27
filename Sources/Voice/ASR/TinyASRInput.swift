import AVFoundation
import Combine
import Foundation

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
    private let worker = TinyASRWorker()
    private var microphone: TinyASRMicrophone?
    private var listeningID: UUID?
    private var isFinishing = false
    private var onEvent: ((TinyASREvent) -> Void)?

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
            let code = try TinyASRRuntime.languageCode(language)
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                throw TinyASRError("Разрешите SuperGem Desktop доступ к микрофону в настройках конфиденциальности macOS.")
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
        microphone?.stop()
        microphone = nil
        if let id { worker.cancel(id: id) }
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

/// Owns the cached models, audio queue, and native session outside the UI thread.
private final class TinyASRWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "SuperGem.TinyASR", qos: .userInitiated)
    private var runtime: TinyASRRuntime?
    private var active: (id: UUID, utterance: TinyASRUtterance, post: @Sendable (TinyASREvent) -> Void)?

    func start(id: UUID, language: String, automatic: Bool, post: @escaping @Sendable (TinyASREvent) -> Void) {
        queue.async {
            do {
                let runtime = try self.runtime ?? Self.loadRuntime()
                self.runtime = runtime
                let utterance = try TinyASRUtterance(runtime: runtime, language: language, automatic: automatic)
                self.active = (id, utterance, post)
            } catch {
                post(.failure(error.localizedDescription))
            }
        }
    }

    func append(_ samples: [Float], id: UUID) {
        queue.async {
            guard let active = self.active, active.id == id else { return }
            do {
                for event in try active.utterance.append(samples) {
                    if case .final = event { self.active = nil }
                    active.post(event)
                }
            } catch {
                self.fail(error, id: id)
            }
        }
    }

    func enableAutomatic(id: UUID) {
        queue.async {
            guard let active = self.active, active.id == id else { return }
            active.utterance.enableAutomatic()
        }
    }

    func finish(id: UUID) {
        queue.async {
            guard let active = self.active, active.id == id else { return }
            do {
                let text = try active.utterance.finish()
                self.active = nil
                active.post(.final(text))
            } catch {
                self.fail(error, id: id)
            }
        }
    }

    func cancel(id: UUID) {
        queue.async {
            guard self.active?.id == id else { return }
            self.runtime?.cancel()
            self.active = nil
        }
    }

    private func fail(_ error: Error, id: UUID) {
        guard let active, active.id == id else { return }
        runtime?.cancel()
        self.active = nil
        active.post(.failure(error.localizedDescription))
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
        throw TinyASRError("Модели TinyASR доступны в пакете SuperGem Desktop.app.")
        #endif
    }
}
