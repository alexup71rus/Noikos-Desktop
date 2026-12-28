import AVFoundation
import Foundation

struct SpeechChoice: Codable, Equatable {
    var language = VoiceDefaults.shared.primary.code
    var voiceID = ""
    var speakerID = 0
    var speed = 1.0

    static let preferredSpeaker = VoiceDefaults.shared.settings.preferredSileroSpeaker

    @MainActor static func preferred() -> Self {
        if VoiceDefaults.shared.primary.locale == VoiceLibrary.sileroVoice.languageCode.replacingOccurrences(of: "_", with: "-"), SileroSynthesis.available {
            return SpeechChoice(voiceID: VoiceLibrary.sileroID, speakerID: preferredSpeaker)
        }
        let male = AVSpeechSynthesisVoice.speechVoices().first { $0.language == VoiceDefaults.shared.primary.locale && $0.gender == .male }
        return SpeechChoice(voiceID: male?.identifier ?? "")
    }

    var locale: String { VoiceDefaults.shared.language(language).locale }
    var sample: String { VoiceDefaults.shared.language(language).sample }

}

@MainActor
protocol DialogueOutput: AnyObject {
    func prepare(_ choice: SpeechChoice)
    func speak(_ text: String, choice: SpeechChoice, shouldPlay: () -> Bool, onCaption: @escaping (String) -> Void,
               onLevel: @escaping (Double) -> Void) async throws
    func stop()
}

extension DialogueOutput {
    func prepare(_ choice: SpeechChoice) {}
}

enum SpokenText {
    static func tail(_ text: String, limit: Int) -> String {
        let recent = text.suffix(limit)
        guard recent.startIndex != text.startIndex else { return text }
        guard let boundary = recent.firstIndex(where: \.isWhitespace) else { return "…" + recent }
        return "… " + recent[boundary...].drop(while: \.isWhitespace)
    }

    // Only allow a complete sentence of plain prose on the no-tools path.
    static func firstSentence(_ text: String) -> String? {
        let prefix = String(text.prefix(241))
        guard let end = prefix.range(of: #"[.!?…]+(?=\s+\S)"#, options: .regularExpression)?.upperBound else { return nil }
        let sentence = String(prefix[..<end])
        guard sentence.count <= 220, sentence.contains(where: \.isLetter),
              sentence.allSatisfy({ $0.isLetter || $0.isNumber || $0 == " " || ".,!?…–—-«»'’".contains($0) }),
              !ChatGuidance.promisesToolAction(sentence) else { return nil }
        return sentence
    }

    // Keep a full sentence for prosody. Only split its visual presentation.
    static func captionPages(_ phrase: String) -> [(start: Double, text: String)] {
        var result: [(start: Double, text: String)] = []
        var line = ""
        var offset = 0
        let length = Double(max(1, phrase.utf16.count))
        for word in phrase.split(separator: " ") {
            if !line.isEmpty && line.count + 1 + word.count > 76 {
                result.append((Double(offset) / length, line))
                offset += line.utf16.count + 1
                line = ""
            }
            if !line.isEmpty { line += " " }
            line += word
        }
        if !line.isEmpty { result.append((Double(offset) / length, line)) }
        return result
    }

    static func phrases(_ text: String) -> [String] {
        let cleaned = text
            .replacingOccurrences(of: #"(?s)\x60{3}.*?(?:\x60{3}|$)"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"!?\[([^\]]+)\]\([^\)]+\)"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"https?://\S+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"[*_#~>|\x60]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        var parts = [String]()
        var phrase = ""
        for word in cleaned.split(separator: " ") {
            if phrase.count + word.count > 240 && !phrase.isEmpty {
                parts.append(phrase)
                phrase = ""
            }
            if !phrase.isEmpty { phrase += " " }
            phrase += word
            if let last = word.last, ".!?…".contains(last) {
                parts.append(phrase)
                phrase = ""
            }
        }
        if !phrase.isEmpty { parts.append(phrase) }
        return parts.filter { $0.contains { $0.isLetter || $0.isNumber } }
    }
}

struct SpeechPlaybackProgress {
    let profile: VoiceAudioRoute.BluetoothOutput?
    let offset: TimeInterval
    let speed: Double
    let started: TimeInterval
    var confirmed: TimeInterval

    init(profile: VoiceAudioRoute.BluetoothOutput?, offset: TimeInterval, speed: Double,
         started: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        self.profile = profile
        self.offset = offset
        self.speed = speed
        self.started = started
        confirmed = offset
    }

    // AudioQueue can advance its clock through a lost Bluetooth transport and
    // report success. Resume just before the last good sample, never a later phrase.
    var resumeAt: TimeInterval { max(offset, confirmed - 0.45 * speed) }

    func finishedEarly(duration: TimeInterval, now: TimeInterval) -> Bool {
        offset + (now - started + 0.15) * speed < duration
    }
}

@MainActor
final class VoiceOutput: NSObject, DialogueOutput, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    private struct PlaybackInterrupted: Error { let offset: TimeInterval }
    private let library: VoiceLibrary
    private var beforeCapture: VoiceAudioRoute.BluetoothOutput?
    private var playback: SpeechPlaybackProgress?
    private lazy var synthesizer: AVSpeechSynthesizer = {
        let synth = AVSpeechSynthesizer()
        synth.delegate = self
        return synth
    }()
    private var player: AVAudioPlayer?
    private var utterance: AVSpeechUtterance?
    private var meter: Task<Void, Never>?
    private var completion: CheckedContinuation<Void, Error>?
    private var level: ((Double) -> Void)?
    private var generation = UUID()
    private var wordStart: TimeInterval?
    private var caption: ((String) -> Void)?
    private var pages: [(start: Double, text: String)] = []
    private var currentPage: Int?

    init(library: VoiceLibrary) { self.library = library }

    func prepare(_ choice: SpeechChoice) {
        beforeCapture = VoiceAudioRoute.BluetoothOutput.current
        library.prepare(choice.voiceID)
    }

    func speak(_ text: String, choice: SpeechChoice, shouldPlay: () -> Bool = { true }, onCaption: @escaping (String) -> Void = { _ in },
               onLevel: @escaping (Double) -> Void) async throws {
        stop()
        let id = generation
        let expected = beforeCapture
        beforeCapture = nil
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(2600))
        level = onLevel
        caption = onCaption
        startMeter()
        defer {
            if generation == id {
                meter?.cancel()
                meter = nil
                level = nil
                caption = nil
            }
        }
        let downloaded = library.installed.contains { $0.id == choice.voiceID }
        let phrases = SpokenText.phrases(text)
        func generate(_ phrase: String) -> Task<Data, Error> {
            Task { [library] in
                try await library.synthesize(phrase, modelID: choice.voiceID, speakerID: choice.speakerID)
            }
        }
        // Keep one phrase ahead so synthesis doesn't introduce a gap at each sentence.
        var pending: Task<Data, Error>?
        defer { pending?.cancel() }
        for (index, phrase) in phrases.enumerated() {
            try Task.checkCancellation()
            guard id == generation else { throw CancellationError() }
            pages = SpokenText.captionPages(phrase)
            currentPage = nil
            if downloaded {
                let job = pending ?? generate(phrase)
                let audio = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
                try Task.checkCancellation()
                guard id == generation else { throw CancellationError() }
                pending = index + 1 < phrases.count ? generate(phrases[index + 1]) : nil
                if index == 0 { try await expected?.waitForPlayback(until: deadline) }
                guard shouldPlay() else { return }
                try await play(audio, speed: choice.speed, generation: id)
            } else {
                if index == 0 { try await expected?.waitForPlayback(until: deadline) }
                try Task.checkCancellation()
                guard id == generation else { throw CancellationError() }
                guard shouldPlay() else { return }
                let voice = choice.voiceID.isEmpty ? AVSpeechSynthesisVoice(language: choice.locale)
                    : AVSpeechSynthesisVoice(identifier: choice.voiceID)
                guard let voice else { throw SuperGemError("Голос недоступен. Выберите другой голос в настройках.") }
                let utterance = AVSpeechUtterance(string: phrase)
                utterance.voice = voice
                utterance.rate = AVSpeechUtteranceDefaultSpeechRate * Float(choice.speed)
                self.utterance = utterance
                try await withCheckedThrowingContinuation { continuation in
                    completion = continuation
                    synthesizer.speak(utterance)
                }
            }
        }
    }

    private func play(_ audio: Data, speed: Double, generation id: UUID) async throws {
        var offset: TimeInterval = 0
        for attempt in 0...2 {
            try Task.checkCancellation()
            guard id == generation else { throw CancellationError() }
            let player = try AVAudioPlayer(data: audio)
            player.isMeteringEnabled = true
            if speed != 1 {
                player.enableRate = true
                player.rate = Float(speed)
            }
            if offset > 0 { player.currentTime = offset }
            let profile = VoiceAudioRoute.BluetoothOutput.current
            player.delegate = self
            self.player = player
            playback = SpeechPlaybackProgress(profile: profile, offset: offset, speed: speed)
            do {
                try await withCheckedThrowingContinuation { continuation in
                    completion = continuation
                    startPlayback(player, offset: offset)
                }
                return
            } catch let interruption as PlaybackInterrupted {
                guard attempt < 2, let profile, profile.device == VoiceAudioRoute.BluetoothOutput.current?.device else {
                    throw SuperGemError("Воспроизведение прервано. Проверьте аудиовыход.")
                }
                offset = interruption.offset
                try await Task.sleep(for: .milliseconds(220))
            }
        }
    }

    // Opening the output queue can block for several display frames. The player
    // belongs to this serial queue until play returns, including during cancellation.
    private let startupQueue = DispatchQueue(label: "SuperGem.speech.start", qos: .userInitiated)
    private var startup: DispatchWorkItem?

    private func startPlayback(_ player: AVAudioPlayer, offset: TimeInterval) {
        let start = DispatchWorkItem { @Sendable [weak self] in
            let started = player.play()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.player === player else { return }
                self.startup = nil
                if !started { self.finish(PlaybackInterrupted(offset: offset)) }
            }
        }
        startup = start
        startupQueue.async(execute: start)
    }

    private func startMeter() {
        meter = Task { [weak self] in
            while !Task.isCancelled {
                self?.measure()
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    private func measure() {
        guard startup == nil else { return }
        if let player {
            if let profile = playback?.profile, profile.changedProfile(to: .current) {
                finish(PlaybackInterrupted(offset: playback?.resumeAt ?? 0))
                return
            }
            playback?.confirmed = player.currentTime
            guard player.isPlaying else { level?(0); return }
            displayCaption(at: player.currentTime / max(0.01, player.duration))
            player.updateMeters()
            let power = Double(player.averagePower(forChannel: 0))
            level?(min(1, max(0, (power + 48) / 36)))
        } else if let wordStart, synthesizer.isSpeaking, !synthesizer.isPaused {
            // System voices expose word timing, but don't expose the playback buffer.
            let now = ProcessInfo.processInfo.systemUptime
            // Word boundaries gate a continuous syllable rhythm instead of restarting the jaw.
            let fade = min(1, max(0, (0.6 - (now - wordStart)) / 0.16))
            level?(fade * (0.2 + 0.68 * abs(sin(now * 16 + 0.4 * sin(now * 8)))))
        } else {
            level?(0)
        }
    }

    private func displayCaption(at fraction: Double) {
        guard let page = pages.lastIndex(where: { $0.start <= fraction }), page != currentPage else { return }
        currentPage = page
        caption?(pages[page].text)
    }

    func stop() {
        generation = UUID()
        meter?.cancel()
        meter = nil
        if utterance != nil { synthesizer.stopSpeaking(at: .immediate) }
        finish(CancellationError())
        level = nil
        caption = nil
    }

    private func finish(_ error: Error? = nil) {
        if let startup, let player {
            startup.cancel()
            self.startup = nil
            startupQueue.async(execute: DispatchWorkItem { @Sendable in
                player.delegate = nil
                player.stop()
            })
        } else {
            player?.delegate = nil
            if error != nil { player?.stop() }
        }
        player = nil
        playback = nil
        utterance = nil
        wordStart = nil
        level?(0)
        let current = completion
        completion = nil
        if let error { current?.resume(throwing: error) } else { current?.resume() }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString range: NSRange,
                                       utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        let progress = Double(range.location) / Double(max(1, utterance.speechString.utf16.count))
        Task { @MainActor in
            guard self.utterance.map(ObjectIdentifier.init) == id else { return }
            self.wordStart = ProcessInfo.processInfo.systemUptime
            self.displayCaption(at: progress)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        ended(ObjectIdentifier(utterance), success: true)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        ended(ObjectIdentifier(utterance), success: false)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            guard self.player === player, let progress = self.playback else { return }
            let early = progress.finishedEarly(duration: player.duration, now: ProcessInfo.processInfo.systemUptime)
            if !flag || (progress.profile != nil && (early || progress.profile?.changedProfile(to: .current) == true)) {
                self.finish(PlaybackInterrupted(offset: progress.resumeAt))
            } else {
                self.finish()
            }
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        ended(ObjectIdentifier(player), success: false)
    }

    private nonisolated func ended(_ id: ObjectIdentifier, success: Bool) {
        Task { @MainActor in
            guard self.player.map(ObjectIdentifier.init) == id || self.utterance.map(ObjectIdentifier.init) == id else { return }
            self.finish(success ? nil : SuperGemError("Воспроизведение прервано. Проверьте выбранный голос."))
        }
    }
}
