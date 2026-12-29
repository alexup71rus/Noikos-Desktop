import AVFoundation
import CoreAudio
import Foundation
import os

@MainActor
protocol GPTLiveAudioSession: AnyObject {
    var microphoneUID: String { get set }
    var hasAudiblePlayback: Bool { get }
    var hasPendingPlayback: Bool { get }
    func start(onInput: @escaping (GPTLiveCapture.Chunk) -> Void, onLevel: @escaping (Double, Bool) -> Void,
               onError: @escaping (String) -> Void) async throws
    func finishCapture() throws -> GPTLiveCapture.Chunk?
    func openPlayback() throws
    func openPlayback(onLevel: @escaping (Double, Bool) -> Void, onError: @escaping (String) -> Void) throws
    func play(_ pcm: Data)
    func interrupt()
    func stop()
}

extension GPTLiveAudioSession {
    var hasPendingPlayback: Bool { hasAudiblePlayback }
}

@MainActor
final class GPTLiveAudio: GPTLiveAudioSession {
    var microphoneUID = ""
    private static let playbackRouteChanged = "Аудиовыход изменился. Запустите образец голоса снова."
    private var engine: AVAudioEngine?
    private var separateInput: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var playbackFormat: AVAudioFormat?
    private var configurationObservers: [NSObjectProtocol] = []
    private var sessionID: UUID?
    private var graphID = UUID()
    private var playbackID = UUID()
    private var bluetoothOutput: AudioDeviceID?
    private var outputObserver: AudioObjectPropertyListenerBlock?
    private var captureRequested = false
    private var playbackOnly = false
    private var suppressEcho = false
    private var captureQueue: GPTLiveCaptureQueue?
    private var onInput: ((GPTLiveCapture.Chunk) -> Void)?
    private var onLevel: ((Double, Bool) -> Void)?
    private var onError: ((String) -> Void)?

    private var pending = GPTLivePCMQueue()
    private var inputPump: Task<Void, Never>?
    private var flush: Task<Void, Never>?
    private var drain: Task<Void, Never>?
    private var activity = PlaybackSpeechActivity()
    private var meterResetAt = 0.0
    private var meter = 0.0

    private let requestAccess: () async -> Bool

    init(requestAccess: @escaping () async -> Bool = { await AVCaptureDevice.requestAccess(for: .audio) }) {
        self.requestAccess = requestAccess
    }

    var hasAudiblePlayback: Bool { pending.hasAudibleSamples }
    var hasPendingPlayback: Bool { pending.frameCount > 0 }

    private static let defaultOutput = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    private static var currentOutput: AudioDeviceID? {
        var address = defaultOutput
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else { return nil }
        return device
    }

    private var outputIsAllowed: Bool { bluetoothOutput == nil || bluetoothOutput == Self.currentOutput }
    private var outputError: String {
        playbackOnly ? Self.playbackRouteChanged : "Аудиовыход изменился. Запустите разговор GPT Live снова."
    }

    func start(onInput: @escaping (GPTLiveCapture.Chunk) -> Void, onLevel: @escaping (Double, Bool) -> Void,
               onError: @escaping (String) -> Void) async throws {
        stop()
        let id = UUID()
        sessionID = id
        captureRequested = true
        let allowed = await requestAccess()
        do {
            try Task.checkCancellation()
            guard sessionID == id, captureRequested else { throw CancellationError() }
            guard allowed else {
                throw GPTLiveAudioError("Разрешите SuperGem Desktop доступ к микрофону в настройках конфиденциальности macOS.")
            }
            self.onInput = onInput
            self.onLevel = onLevel
            self.onError = onError
            bluetoothOutput = VoiceAudioRoute.current.outputIsBluetooth ? Self.currentOutput : nil
            try openGraph(capturing: true)
        } catch {
            if sessionID == id { stop() }
            throw error
        }
    }

    func finishCapture() throws -> GPTLiveCapture.Chunk? {
        captureRequested = false
        onInput = nil
        // The voice processing I/O unit owns microphone capture. Stop and discard that
        // graph before opening output; leaving a running graph with no tap can keep input active.
        defer { closeGraph() }
        return try captureQueue?.finish()
    }

    func openPlayback() throws {
        try openGraph(capturing: false)
    }

    func openPlayback(onLevel: @escaping (Double, Bool) -> Void, onError: @escaping (String) -> Void) throws {
        stop()
        sessionID = UUID()
        playbackOnly = true
        bluetoothOutput = VoiceAudioRoute.current.outputIsBluetooth ? Self.currentOutput : nil
        self.onLevel = onLevel
        self.onError = onError
        do {
            try openPlayback()
        } catch {
            stop()
            throw error
        }
    }

    func play(_ pcm: Data) {
        guard player != nil, !pcm.isEmpty else { return }
        guard outputIsAllowed else { fail(outputError); return }
        // Keep the playback backlog bounded even if the server gets far ahead.
        guard pcm.count <= GPTLivePCMQueue.sampleRate * 90 * 2 - pending.byteCount else {
            fail("Очередь воспроизведения GPT Live переполнена.")
            return
        }
        pending.append(pcm)
        guard pending.unscheduledFrames > 0 else { return }
        if pending.scheduledFrames > 0 || pending.unscheduledFrames >= GPTLivePCMQueue.sampleRate * 60 / 1000 {
            schedulePending()
        } else if flush == nil {
            // Let a few network chunks arrive before starting an empty player.
            flush = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(60))
                guard !Task.isCancelled else { return }
                self?.schedulePending()
            }
        }
    }

    func interrupt() {
        resetPlayback()
        onLevel?(0, false)
    }

    func stop() {
        let levelCallback = onLevel
        sessionID = nil
        captureRequested = false
        playbackOnly = false
        bluetoothOutput = nil
        onInput = nil
        onLevel = nil
        onError = nil
        closeGraph()
        levelCallback?(0, false)
    }

    private func openGraph(capturing: Bool) throws {
        guard outputIsAllowed else { throw GPTLiveAudioError(outputError) }
        let route = capturing ? VoiceAudioRoute.current : nil
        // VoiceProcessingIO aggregates the default pair and may override an explicit input.
        if microphoneUID.isEmpty && route?.preferVoiceProcessing == true {
            do {
                try buildGraph(capturing: true, processVoice: true)
                return
            } catch {
                // A failed VPIO graph cannot be converted into a normal I/O graph in place.
                closeGraph(preservingPlayback: true)
            }
        }
        do {
            try buildGraph(capturing: capturing, processVoice: false)
            suppressEcho = capturing && route?.outputIsBluetooth != true
        } catch let error as VoiceMicrophone.Failure {
            closeGraph()
            throw error
        } catch {
            closeGraph()
            throw GPTLiveAudioError(capturing
                ? "Не удалось включить звук. Проверьте микрофон и выход в настройках звука macOS."
                : "Не удалось включить воспроизведение. Проверьте выход в настройках звука macOS.")
        }
    }

    private func buildGraph(capturing: Bool, processVoice: Bool) throws {
        let engine = AVAudioEngine()
        // An explicit CurrentDevice also moves the output of the same I/O unit.
        // Keep playback on the system output, including when the mic is built in.
        let inputEngine = capturing && !microphoneUID.isEmpty ? AVAudioEngine() : engine
        if capturing { try VoiceMicrophone.configure(inputEngine, uid: microphoneUID) }
        guard let playbackFormat = AVAudioFormat(standardFormatWithSampleRate: Double(GPTLivePCMQueue.sampleRate),
                                                 channels: 1) else {
            throw GPTLiveAudioError("Не удалось подготовить аудиовыход GPT Live.")
        }
        let captureQueue = try capturing ? openInput(on: inputEngine, processVoice: processVoice) : nil
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playbackFormat)
        let graph = graphID
        player.installTap(onBus: 0, bufferSize: 480, format: nil) { @Sendable [weak self] buffer, _ in
            guard let level = GPTLivePCMQueue.playbackLevel(buffer) else { return }
            let time = ProcessInfo.processInfo.systemUptime
            DispatchQueue.main.async { [weak self] in
                guard let self, self.graphID == graph, time >= self.meterResetAt else { return }
                self.receivePlaybackLevel(level, at: time)
            }
        }
        self.engine = engine
        separateInput = inputEngine === engine ? nil : inputEngine
        self.player = player
        self.playbackFormat = playbackFormat
        self.captureQueue = captureQueue
        configurationObservers = [engine, separateInput].compactMap { $0 }.map { source in
            NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: source, queue: nil
            ) { [weak self] _ in
                DispatchQueue.main.async { [weak self] in
                    guard self?.graphID == graph else { return }
                    self?.reopenGraph()
                }
            }
        }
        let outputObserver: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.graphID == graph, !self.outputIsAllowed else { return }
                self.fail(self.outputError)
            }
        }
        var outputProperty = Self.defaultOutput
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &outputProperty,
                                               DispatchQueue.main, outputObserver) == noErr {
            self.outputObserver = outputObserver
        }
        if let separateInput {
            separateInput.prepare()
            try separateInput.start()
        }
        engine.prepare()
        try engine.start()
        if let captureQueue { startInputPump(captureQueue, graph: graph) }
    }

    private func openInput(on engine: AVAudioEngine, processVoice: Bool) throws -> GPTLiveCaptureQueue {
        let input = engine.inputNode
        if processVoice {
            // AVAudioEngine enables voice processing on the paired output as well.
            // The player must use this same graph so its audio reaches the echo canceller.
            try input.setVoiceProcessingEnabled(true)
            guard input.isVoiceProcessingEnabled, engine.outputNode.isVoiceProcessingEnabled else {
                throw GPTLiveAudioError("Выбранные устройства не поддерживают эхоподавление.")
            }
        }
        let source = input.outputFormat(forBus: 0)
        guard let capture = GPTLiveCapture(source: source) else {
            throw GPTLiveAudioError("Не удалось открыть микрофон для GPT Live.")
        }
        let captureQueue = GPTLiveCaptureQueue(startedAt: ProcessInfo.processInfo.systemUptime)
        let tapFrames = AVAudioFrameCount(max(1, (source.sampleRate * 0.02).rounded()))
        input.installTap(onBus: 0, bufferSize: tapFrames, format: source) { @Sendable buffer, _ in
            do {
                let chunk = try capture.convert(buffer)
                captureQueue.append(chunk, at: ProcessInfo.processInfo.systemUptime)
            } catch {
                captureQueue.fail(error.localizedDescription)
            }
        }
        return captureQueue
    }

    private func startInputPump(_ captureQueue: GPTLiveCaptureQueue, graph: UUID) {
        inputPump = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
                guard let self, self.graphID == graph else { return }
                do {
                    if let chunk = try captureQueue.drain(at: ProcessInfo.processInfo.systemUptime) {
                        self.receiveInput(chunk)
                    }
                } catch {
                    self.fail(error.localizedDescription)
                    return
                }
            }
        }
    }

    private func reopenGraph() {
        guard let id = sessionID, let engine, !engine.isRunning || separateInput?.isRunning == false else { return }
        guard outputIsAllowed, !playbackOnly || !hasPendingPlayback else { fail(outputError); return }
        let capturing = captureRequested
        closeGraph(preservingPlayback: true)
        onLevel?(0, false)
        guard sessionID == id else { return }
        do {
            try openGraph(capturing: capturing)
            schedulePending()
        } catch {
            fail("Не удалось переключить аудиоустройство GPT Live. " + error.localizedDescription)
        }
    }

    private func closeGraph(preservingPlayback: Bool = false) {
        graphID = UUID()
        inputPump?.cancel()
        inputPump = nil
        configurationObservers.forEach { NotificationCenter.default.removeObserver($0) }
        configurationObservers.removeAll()
        if let outputObserver {
            var outputProperty = Self.defaultOutput
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &outputProperty,
                                                   DispatchQueue.main, outputObserver)
            self.outputObserver = nil
        }
        resetPlayback(preservingPlayback: preservingPlayback)
        separateInput?.stop()
        if let engine {
            engine.stop()
            if captureQueue != nil { (separateInput ?? engine).inputNode.removeTap(onBus: 0) }
            player?.removeTap(onBus: 0)
        }
        engine = nil
        separateInput = nil
        suppressEcho = false
        captureQueue = nil
        player = nil
        playbackFormat = nil
    }

    private func receiveInput(_ chunk: GPTLiveCapture.Chunk) {
        let graph = graphID
        if suppressEcho && activity.isSpeaking {
            onInput?(.init(data: Data(count: chunk.data.count), level: 0))
            return
        }
        onInput?(chunk)
        if graphID == graph, !activity.isSpeaking { publishLevel(chunk.level) }
    }

    private func receivePlaybackLevel(_ level: Double, at time: TimeInterval) {
        let wasSpeaking = activity.isSpeaking
        let speaking = activity.update(level: level, at: time)
        if speaking != wasSpeaking { meter = 0 }
        if speaking || wasSpeaking { publishLevel(speaking ? level : 0) }
    }

    private func schedulePending() {
        flush?.cancel()
        flush = nil
        guard let player, let playbackFormat, engine?.isRunning == true else { return }
        guard outputIsAllowed else { fail(outputError); return }
        // Keep enough material queued for output latency without replaying a long
        // passage if Core Audio stops before acknowledging scheduled buffers.
        let chunk = GPTLivePCMQueue.sampleRate / 20
        while pending.unscheduledFrames > 0 && pending.scheduledFrames < 6 * chunk {
            guard let buffer = pending.schedule(format: playbackFormat, maxFrames: chunk) else {
                fail("Не удалось подготовить звук ответа GPT Live.")
                return
            }
            drain?.cancel()
            drain = nil
            let id = playbackID
            let through = pending.scheduledThrough
            player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { @Sendable [weak self] _ in
                DispatchQueue.main.async { [weak self] in
                    guard self?.playbackID == id else { return }
                    self?.didPlay(through: through)
                }
            }
        }
        if pending.scheduledFrames > 0, !player.isPlaying { player.play() }
    }

    private func didPlay(through frame: Int) {
        // AVAudioPlayerNode also releases callbacks when a stopped graph
        // discards buffers. Those samples have not necessarily reached output.
        guard engine?.isRunning == true else { reopenGraph(); return }
        pending.acknowledge(through: frame)
        if pending.unscheduledFrames > 0 { schedulePending() }
        guard pending.scheduledFrames == 0 else { return }
        drain = Task { [weak self] in
            // Avoid flickering out of the speaking state during a small network gap.
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, let self, self.pending.scheduledFrames == 0 else { return }
            self.drain = nil
            if self.activity.isSpeaking {
                self.activity = PlaybackSpeechActivity()
                self.meter = 0
                self.onLevel?(0, false)
            }
        }
    }

    private func resetPlayback(preservingPlayback: Bool = false) {
        playbackID = UUID()
        flush?.cancel()
        flush = nil
        drain?.cancel()
        drain = nil
        if preservingPlayback { pending.rescheduleUnplayed() }
        else { pending = GPTLivePCMQueue() }
        activity = PlaybackSpeechActivity()
        meterResetAt = ProcessInfo.processInfo.systemUptime
        meter = 0
        player?.stop()
    }

    private func publishLevel(_ level: Double) {
        meter += (level - meter) * (level > meter ? 0.60 : 0.28)
        onLevel?(meter, activity.isSpeaking)
    }

    private func fail(_ message: String) {
        let callback = onError
        stop()
        callback?(message)
    }
}

/// The capture tap and the main actor share a bounded queue. Silence remains
/// part of the PCM stream and counts as healthy capture.
final class GPTLiveCaptureQueue: Sendable {
    private struct State {
        var lastBufferAt: TimeInterval
        var pcm = Data()
        var level = 0.0
        var failure: String?
        var finished = false

        mutating func take() throws -> GPTLiveCapture.Chunk? {
            if let failure { throw GPTLiveAudioError(failure) }
            guard !pcm.isEmpty else { return nil }
            let chunk = GPTLiveCapture.Chunk(data: pcm, level: level)
            pcm = Data()
            level = 0
            return chunk
        }
    }

    private let state: OSAllocatedUnfairLock<State>

    init(startedAt: TimeInterval) {
        state = OSAllocatedUnfairLock(initialState: State(lastBufferAt: startedAt))
    }

    func append(_ chunk: GPTLiveCapture.Chunk?, at time: TimeInterval) {
        state.withLock { state in
            guard !state.finished, state.failure == nil, let chunk else { return }
            state.lastBufferAt = time
            guard chunk.data.count <= GPTLivePCMQueue.sampleRate * 2 - state.pcm.count else {
                state.failure = "Очередь микрофона GPT Live переполнена."
                return
            }
            state.pcm.append(chunk.data)
            state.level = max(state.level, chunk.level)
        }
    }

    func fail(_ message: String) {
        state.withLock { state in
            if !state.finished && state.failure == nil { state.failure = message }
        }
    }

    func drain(at time: TimeInterval) throws -> GPTLiveCapture.Chunk? {
        try state.withLock { state in
            if let failure = state.failure { throw GPTLiveAudioError(failure) }
            guard time - state.lastBufferAt < 2 else {
                throw GPTLiveAudioError("Микрофон перестал передавать звук в GPT Live.")
            }
            return try state.take()
        }
    }

    func finish() throws -> GPTLiveCapture.Chunk? {
        try state.withLock { state in
            state.finished = true
            return try state.take()
        }
    }
}

/// Only audible playback starts the speaking indicator. Brief gaps in the
/// rendered signal keep it steady.
struct PlaybackSpeechActivity {
    private(set) var isSpeaking = false
    private var lastAudible: TimeInterval = 0

    mutating func update(level: Double, at time: TimeInterval) -> Bool {
        let threshold = isSpeaking ? 0.07 : 0.14
        if level >= threshold {
            lastAudible = time
            isSpeaking = true
        } else if time - lastAudible >= 0.20 {
            isSpeaking = false
        }
        return isSpeaking
    }
}

struct GPTLivePCMQueue {
    static let sampleRate = 24_000
    private var bytes = Data()
    private var playedThrough = 0
    private(set) var scheduledThrough = 0
    var byteCount: Int { bytes.count }
    var frameCount: Int { bytes.count / 2 }
    var scheduledFrames: Int { scheduledThrough - playedThrough }
    var unscheduledFrames: Int { frameCount - scheduledFrames }

    mutating func append(_ bytes: Data) { self.bytes.append(bytes) }

    mutating func schedule(format: AVAudioFormat, maxFrames: Int) -> AVAudioPCMBuffer? {
        let frames = min(unscheduledFrames, maxFrames)
        guard frames > 0, let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let channel = output.floatChannelData?[0] else { return nil }
        let offset = scheduledFrames
        bytes.withUnsafeBytes { raw in
            for index in 0..<frames {
                let sample = raw.loadUnaligned(fromByteOffset: (offset + index) * 2, as: Int16.self)
                channel[index] = Float(Int16(littleEndian: sample)) / 32768
            }
        }
        output.frameLength = AVAudioFrameCount(frames)
        scheduledThrough += frames
        return output
    }

    mutating func acknowledge(through frame: Int) {
        guard frame > playedThrough, frame <= scheduledThrough else { return }
        // Keep an incomplete sample split across two network chunks.
        bytes.removeFirst((frame - playedThrough) * 2)
        playedThrough = frame
    }

    mutating func rescheduleUnplayed() { scheduledThrough = playedThrough }

    static func playbackLevel(_ buffer: AVAudioPCMBuffer) -> Double? {
        let count = Int(buffer.frameLength)
        guard count > 0, let channel = buffer.floatChannelData?[0] else { return nil }
        var power = 0.0
        for i in 0..<count {
            let sample = Double(channel[i])
            power += sample * sample
        }
        return normalizedLevel(power: power, count: count)
    }

    var hasAudibleSamples: Bool { Self.containsAudibleSamples(bytes) }

    static func containsAudibleSamples(_ bytes: Data) -> Bool {
        let count = bytes.count / 2
        return bytes.withUnsafeBytes { raw in
            let windowFrames = Self.sampleRate / 50
            for start in stride(from: 0, to: count, by: windowFrames) {
                let end = min(start + windowFrames, count)
                var power = 0.0
                for i in start..<end {
                    let word = raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                    let sample = Double(Int16(littleEndian: word)) / 32768
                    power += sample * sample
                }
                if Self.normalizedLevel(power: power, count: end - start) >= 0.07 { return true }
            }
            return false
        }
    }

    static func normalizedLevel(power: Double, count: Int) -> Double {
        min(1, max(0, (20 * log10(sqrt(power / Double(count)) + 1e-6) + 50) / 42))
    }
}

/// Audio engine tap callbacks are serial. The resampler stays on the tap and
/// retains its filter history across successive microphone buffers.
final class GPTLiveCapture: @unchecked Sendable {
    struct Chunk: Sendable {
        let data: Data
        let level: Double
    }

    private let target: AVAudioFormat
    private let converter: AVAudioConverter
    private let ratio: Double

    init?(source: AVAudioFormat) {
        guard source.sampleRate > 0, source.channelCount > 0,
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                         sampleRate: Double(GPTLivePCMQueue.sampleRate), channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: source, to: target) else { return nil }
        self.target = target
        self.converter = converter
        ratio = target.sampleRate / source.sampleRate
    }

    func convert(_ buffer: AVAudioPCMBuffer) throws -> Chunk? {
        guard buffer.frameLength > 0 else { return nil }
        let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio) + 32)
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
            throw GPTLiveAudioError("Не удалось подготовить буфер микрофона GPT Live.")
        }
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
            throw GPTLiveAudioError(error?.localizedDescription ?? "Не удалось преобразовать звук микрофона GPT Live.")
        }
        let count = Int(output.frameLength)
        guard count > 0, let channel = output.int16ChannelData?[0] else { return nil }
        var power = 0.0
        for index in 0..<count {
            let sample = Double(channel[index]) / 32768
            power += sample * sample
        }
        // The supported macOS architectures store Int16 in little-endian order.
        return Chunk(data: Data(bytes: channel, count: count * 2),
                     level: GPTLivePCMQueue.normalizedLevel(power: power, count: count))
    }
}

private struct GPTLiveAudioError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
