import AVFoundation
import Foundation

struct SpeechChoice: Codable, Equatable {
    var language = "ru"
    var voiceID = ""
    var speakerID = 0
    var speed = 1.0

    static let preferredSpeaker = 3

    @MainActor static func preferred() -> Self {
        if SileroSynthesis.available {
            return SpeechChoice(voiceID: VoiceLibrary.sileroID, speakerID: preferredSpeaker)
        }
        let male = AVSpeechSynthesisVoice.speechVoices().first { $0.language == "ru-RU" && $0.gender == .male }
        return SpeechChoice(voiceID: male?.identifier ?? "")
    }

    var locale: String {
        switch language {
        case "uk": "uk-UA"
        case "en": "en-US"
        default: "ru-RU"
        }
    }

    var sample: String {
        switch language {
        case "uk": "Привіт! Як пройшов твій день?"
        case "en": "Hi! How was your day?"
        default: "Привет! Как прошёл твой день?"
        }
    }
}

@MainActor
protocol DialogueOutput: AnyObject {
    func prepare(_ choice: SpeechChoice)
    func speak(_ text: String, choice: SpeechChoice, onCaption: @escaping (String) -> Void,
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

@MainActor
final class VoiceOutput: NSObject, DialogueOutput, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    private let library: VoiceLibrary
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
    private var wordStart: TimeInterval = 0
    private var caption: ((String) -> Void)?
    private var pages: [(start: Double, text: String)] = []
    private var currentPage: Int?

    init(library: VoiceLibrary) { self.library = library }

    func prepare(_ choice: SpeechChoice) {
        library.prepare(choice.voiceID)
    }

    func speak(_ text: String, choice: SpeechChoice, onCaption: @escaping (String) -> Void = { _ in },
               onLevel: @escaping (Double) -> Void) async throws {
        stop()
        let id = generation
        level = onLevel
        caption = onCaption
        defer { if generation == id { level = nil; caption = nil } }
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
                let player = try AVAudioPlayer(data: audio)
                self.player = player
                player.isMeteringEnabled = true
                if choice.speed != 1 {
                    player.enableRate = true
                    player.rate = Float(choice.speed)
                }
                player.delegate = self
                try await withCheckedThrowingContinuation { continuation in
                    completion = continuation
                    guard player.play() else { finish(SuperGemError("Не удалось воспроизвести ответ.")); return }
                    startMeter()
                }
            } else {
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
                    startMeter()
                }
            }
        }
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
        if let player {
            displayCaption(at: player.currentTime / max(0.01, player.duration))
            player.updateMeters()
            let power = Double(player.averagePower(forChannel: 0))
            level?(min(1, max(0, (power + 48) / 36)))
        } else {
            // System voices expose word timing, but don't expose the playback buffer.
            let elapsed = ProcessInfo.processInfo.systemUptime - wordStart
            level?(elapsed < 0.6 ? 0.22 + 0.72 * abs(sin(elapsed * 19 + 0.7)) : 0)
        }
    }

    private func displayCaption(at fraction: Double) {
        guard let page = pages.lastIndex(where: { $0.start <= fraction }), page != currentPage else { return }
        currentPage = page
        caption?(pages[page].text)
    }

    func stop() {
        generation = UUID()
        player?.stop()
        if utterance != nil { synthesizer.stopSpeaking(at: .immediate) }
        finish(CancellationError())
        level = nil
        caption = nil
    }

    private func finish(_ error: Error? = nil) {
        meter?.cancel()
        meter = nil
        player = nil
        utterance = nil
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
        ended(ObjectIdentifier(player), success: flag)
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
