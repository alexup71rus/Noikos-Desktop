import AVFoundation
import Combine
import Speech

/// Apple Speech remains on-device. Live waits for a pause; push-to-talk waits for explicit release.
@MainActor
final class SystemSpeechInput: DialogueInput {
    var microphoneUID = ""
    private let dictating: Bool
    private var engine: AVAudioEngine?
    private var configurationObserver: AnyCancellable?
    private var task: SFSpeechRecognitionTask?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognizer: SFSpeechRecognizer?
    private var onEvent: ((TinyASREvent) -> Void)?
    private var id = UUID()
    private var finishing = false
    private var automatic = false
    private var finalReceived = false
    private var latest = ""
    private var activity = Activity()
    private var timeout: Task<Void, Never>?

    init(dictating: Bool = false) { self.dictating = dictating }

    func start(language: String, automatic: Bool, onEvent: @escaping (TinyASREvent) -> Void) async throws {
        stop()
        let current = id
        let locale = Locale(identifier: SpeechChoice(language: language).locale)
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.supportsOnDeviceRecognition else {
            throw NoikosError("Для этого языка нет локального распознавания macOS. Выберите TinyASR в разделе «Голос».")
        }
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard current == id, !Task.isCancelled else { throw CancellationError() }
        guard status == .authorized, await AVCaptureDevice.requestAccess(for: .audio) else {
            throw NoikosError("Разрешите доступ к микрофону и распознаванию речи в настройках конфиденциальности macOS.")
        }
        guard current == id, !Task.isCancelled else { throw CancellationError() }
        self.recognizer = recognizer
        self.onEvent = onEvent
        self.automatic = automatic
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        self.request = request
        let engine = AVAudioEngine()
        try VoiceMicrophone.configure(engine, uid: microphoneUID)
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw NoikosError("Микрофон недоступен.") }
        self.engine = engine
        Self.tap(input, format: format, request: request) { [weak self] rms, duration in
            Task { @MainActor in
                guard let self, self.id == current, !self.finishing else { return }
                self.onEvent?(.level(min(1, rms * 6)))
                guard self.id == current, !self.finishing else { return }
                self.activity.append(rms: rms, duration: duration)
                if self.automatic && !self.latest.isEmpty && self.activity.paused { self.finish() }
            }
        }
        configurationObserver = VoiceMicrophone.observeInterruption(of: engine) { [weak self] message in
            guard let self, self.id == current, !self.finishing else { return }
            self.deliver(.failure(message))
        }
        engine.prepare()
        do { try engine.start() }
        catch { stop(); throw error }
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let final = result?.isFinal == true
            let message = error?.localizedDescription
            Task { @MainActor in
                guard let self, self.id == current, !self.finalReceived else { return }
                if let text, !text.isEmpty, text != self.latest {
                    self.latest = text
                    self.onEvent?(.partial(text))
                    if self.id == current, !self.finishing { self.activity.resetPause() }
                }
                guard self.id == current else { return }
                if final || (message != nil && self.finishing) {
                    self.finalReceived = true
                    self.stopCapture()
                    if self.automatic || self.finishing || self.dictating { self.deliver(.final(self.latest)) }
                } else if let message {
                    self.deliver(.failure(message))
                }
            }
        }
    }

    private nonisolated static func tap(_ input: AVAudioInputNode, format: AVAudioFormat,
                                        request: SFSpeechAudioBufferRecognitionRequest,
                                        level: @escaping @Sendable (Double, Double) -> Void) {
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { buffer, _ in
            request.append(buffer)
            guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
            let energy = UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength))
                .reduce(0.0) { $0 + Double($1 * $1) }
            let frames = Double(buffer.frameLength)
            level(sqrt(energy / frames), frames / buffer.format.sampleRate)
        }
    }

    func enableAutomatic() {
        guard !finishing else { return }
        automatic = true
        if finalReceived { deliver(.final(latest)) }
        else if !latest.isEmpty && activity.paused { finish() }
    }

    func finish() {
        guard onEvent != nil, !finishing else { return }
        finishing = true
        stopCapture()
        if finalReceived { deliver(.final(latest)); return }
        timeout?.cancel()
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, let self else { return }
            self.deliver(.final(self.latest))
        }
    }

    private func deliver(_ event: TinyASREvent) {
        let callback = onEvent
        stop()
        callback?(event)
    }

    private func stopCapture() {
        configurationObserver = nil
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        engine = nil
        request?.endAudio()
        request = nil
    }

    func stop() {
        id = UUID()
        timeout?.cancel()
        timeout = nil
        stopCapture()
        task?.cancel()
        task = nil
        recognizer = nil
        onEvent = nil
        latest = ""
        activity = Activity()
        finishing = false
        finalReceived = false
    }

    struct Activity {
        private var noiseFloor = 0.003
        private var speech = 0.0
        private var quiet = 0.0
        private var lowLevelRun: (rms: Double, duration: Double)?

        var paused: Bool { quiet >= (speech >= 2.5 ? 1.55 : 0.88) || (lowLevelRun?.duration ?? 0) >= 1.55 }

        mutating func append(rms: Double, duration: Double) {
            if rms > max(0.007, noiseFloor * 2.5) {
                speech += duration
                quiet = 0
                // A steady low background can sit above the quiet gate. Track
                // it separately so it does not raise the threshold for speech.
                if rms > 0.012 { lowLevelRun = nil }
                else if let run = lowLevelRun, abs(rms - run.rms) <= 0.0008 {
                    lowLevelRun?.duration += duration
                } else {
                    lowLevelRun = (rms, duration)
                }
            } else {
                lowLevelRun = nil
                quiet += duration
                noiseFloor += (rms - noiseFloor) * min(1, duration / 0.5)
            }
        }

        mutating func resetPause() {
            quiet = 0
            lowLevelRun = nil
        }
    }
}
