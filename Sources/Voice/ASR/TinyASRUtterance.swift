import Foundation

/// A full turn of 16 kHz mono PCM. Runs on the same serial queue as the native engine.
final class TinyASRUtterance: TinyASRDecoding {
    private static let languageProbeInterval = 8_000
    private static let enoughSpeechForLanguageDetection = 32_000
    private static let shortTurnPause = 12_800
    private static let maximumLanguageBuffer = 112_000
    private static let silenceOverlap = 16_000

    private let runtime: TinyASRRuntime
    private var automatic: Bool
    private var waitingForLanguage: Bool
    private var lastLanguageProbe = 0
    private var lastSpeechChange = 0
    private var speechSampleCount = 0
    private var transcript = TinyASRTranscript()
    private var samples = [Float]()
    private var lastPartial = ""
    private var quietSamples = 0
    private var voicedSamples = 0
    private var noiseFloor = 0.008
    private var endHintAge: Int?
    private var confirmedPause: (rms: Double, samples: Int)?

    init(runtime: TinyASRRuntime, language: String, automatic: Bool) throws {
        self.runtime = runtime
        self.automatic = automatic
        waitingForLanguage = language == "auto"
        if waitingForLanguage {
            runtime.cancel()
            try runtime.prepareLanguageDetection()
        } else {
            try runtime.start(language: language)
        }
    }

    func enableAutomatic() { automatic = true }

    func cancel() { runtime.cancel() }

    func append(_ incoming: [Float]) throws -> [TinyASREvent] {
        let peak = Double(incoming.lazy.map { abs($0) }.max() ?? 0)
        var events: [TinyASREvent] = [.level(min(1, peak * 3.5))]
        samples.append(contentsOf: incoming)
        if waitingForLanguage, try !selectLanguageWhenReady() { return events }

        // The recognizer starts with the original PCM, including audio collected by language detection.
        let chunk = TinyASRRuntime.chunkSize
        let ready = samples.count / chunk * chunk
        for start in stride(from: 0, to: ready, by: chunk) {
            let audio = samples[start..<(start + chunk)]
            let updates = try runtime.push(audio)
            transcript.apply(updates)
            let partial = transcript.text
            if partial != lastPartial {
                events.append(.partial(partial))
                lastPartial = partial
            }
            if isEndOfTurn(audio: audio, updates: updates), automatic {
                // The rest of this hardware buffer is already past the endpoint.
                samples.removeAll()
                events.append(.final(try finish()))
                return events
            }
        }
        samples.removeFirst(ready)
        return events
    }

    func finish() throws -> String {
        // Push-to-talk can end before we have enough speech for the normal streaming probe.
        if waitingForLanguage, try !selectDetectedLanguage() {
            samples.removeAll()
            return ""
        }
        if !samples.isEmpty {
            transcript.apply(try runtime.push(samples[...]))
            samples.removeAll()
        }
        transcript.apply(try runtime.finish())
        return transcript.text
    }

    private func selectLanguageWhenReady() throws -> Bool {
        let full = samples.count >= Self.maximumLanguageBuffer
        guard full || samples.count - lastLanguageProbe >= Self.languageProbeInterval else { return false }
        lastLanguageProbe = samples.count
        let speech = try runtime.speechSampleCount(in: samples)
        if speech != speechSampleCount {
            speechSampleCount = speech
            lastSpeechChange = samples.count
        }
        if speech > 0 {
            let shortTurnEnded = automatic && samples.count - lastSpeechChange >= Self.shortTurnPause
            if full || shortTurnEnded || speech >= Self.enoughSpeechForLanguageDetection {
                return try selectDetectedLanguage()
            }
        } else if full {
            // Silero has found no speech yet. Keep some audio in case a word crosses this boundary.
            samples.removeFirst(samples.count - Self.silenceOverlap)
            lastLanguageProbe = samples.count
            lastSpeechChange = 0
        }
        return false
    }

    private func selectDetectedLanguage() throws -> Bool {
        guard let language = try runtime.detectLanguage(in: samples) else { return false }
        try runtime.start(language: language)
        waitingForLanguage = false
        return true
    }

    private func isEndOfTurn(audio: ArraySlice<Float>, updates: [TinyASRUpdate]) -> Bool {
        let energy = audio.reduce(into: 0.0) { $0 += Double($1 * $1) }
        let rms = sqrt(energy / Double(audio.count))
        let quietThreshold = max(0.003, noiseFloor * 2.5)
        if rms <= quietThreshold {
            quietSamples += audio.count
            let rate = rms < noiseFloor ? 0.08 : 0.02
            noiseFloor = min(0.05, noiseFloor + (rms - noiseFloor) * rate)
        } else {
            quietSamples = 0
            voicedSamples += audio.count
        }
        endHintAge = endHintAge.map { $0 + audio.count }
        if let pause = confirmedPause {
            if transcript.hasOpenWords || rms > max(0.007, pause.rms * 2) {
                confirmedPause = nil
            } else {
                confirmedPause?.samples += audio.count
            }
        }
        for update in updates {
            if update.type == "eou" {
                endHintAge = (update.p ?? 0) > 0.5 ? 0 : nil
            } else if update.type == "commit", !transcript.hasOpenWords {
                // A provisional EOU can mistake a short mid-phrase pause for the end.
                // Wait for the recognizer to commit and give resumed speech time to cancel the endpoint.
                if let endHintAge, endHintAge <= 9_600 {
                    confirmedPause = (rms, 0)
                }
            }
        }
        guard !lastPartial.isEmpty else { return false }
        // The ASR head detects sentence boundaries, including inside the same turn.
        // Leave more room to breathe after a sustained stretch of speech.
        let confirmation = voicedSamples >= 32_000 ? 19_200 : 6_400
        return quietSamples >= 24_000 || (confirmedPause?.samples ?? 0) >= confirmation
    }
}
