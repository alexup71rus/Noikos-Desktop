import AVFoundation
import XCTest
@testable import SuperGemDesktop

final class TinyASRTests: XCTestCase {
    @MainActor func testBindingNotificationDoesNotEndHealthyCaptureButInterruptionDoes() async throws {
        let engine = AVAudioEngine()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 1024)
        try engine.start()
        defer { engine.stop() }
        var failures = 0
        let observer = VoiceMicrophone.observeInterruption(of: engine) { _ in failures += 1 }
        defer { observer.cancel() }
        func notify() async {
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        await notify()
        XCTAssertEqual(failures, 0)
        engine.stop()
        await notify()
        XCTAssertEqual(failures, 1)
        observer.cancel()
        await notify()
        XCTAssertEqual(failures, 1)
    }

    func testNativeModelStreamsAndEndsATurnThenRestartsForManualSubmission() throws {
        let runtime = try makeRuntime()
        let samples = try russianSpeech()
        let automatic = try TinyASRUtterance(runtime: runtime, language: "ru-RU", automatic: true)
        var heardPartial = false
        var final: String?

        for chunk in chunks(samples) {
            for event in try automatic.append(chunk) {
                if case .partial(let text) = event, !text.isEmpty { heardPartial = true }
                if case .final(let text) = event { final = text }
            }
            if final != nil { break }
        }
        XCTAssertTrue(heardPartial)
        XCTAssertTrue(try XCTUnwrap(final).lowercased().contains("голосовой диалог на русском языке"))

        let noisy = try TinyASRUtterance(runtime: runtime, language: "ru", automatic: true)
        var noisyFinal: String?
        for chunk in chunks(withRoomNoise(samples)) {
            for event in try noisy.append(chunk) {
                if case .final(let text) = event { noisyFinal = text }
            }
            if noisyFinal != nil { break }
        }
        XCTAssertTrue(try XCTUnwrap(noisyFinal).lowercased().contains("голосовой диалог"))

        // Starting another turn reuses loaded models. Silence cannot submit an empty turn.
        let empty = try TinyASRUtterance(runtime: runtime, language: "ru", automatic: true)
        let silence = [Float](repeating: 0, count: TinyASRRuntime.chunkSize)
        for _ in 0..<45 {
            XCTAssertEqual(try empty.append(silence), [.level(0)])
        }
        runtime.cancel()

        let manual = try TinyASRUtterance(runtime: runtime, language: "ru", automatic: false)
        for chunk in chunks(samples + samples) {
            XCTAssertFalse(try manual.append(chunk).contains { event in
                if case .final = event { return true }
                return false
            })
        }
        let text = try manual.finish().lowercased()
        XCTAssertEqual(text.components(separatedBy: "голосовой диалог").count, 3)

        let promoted = try TinyASRUtterance(runtime: runtime, language: "ru", automatic: false)
        var locked = false
        var promotedText: String?
        for chunk in chunks(samples) {
            for event in try promoted.append(chunk) {
                if !locked, case .partial(let text) = event, !text.isEmpty {
                    locked = true
                    promoted.enableAutomatic()
                }
                if case .final(let text) = event { promotedText = text }
            }
            if promotedText != nil { break }
        }
        XCTAssertTrue(locked)
        XCTAssertTrue(try XCTUnwrap(promotedText).lowercased().contains("голосовой диалог на русском языке"))
    }

    func testAutomaticEndpointLetsSpeechResumeAfterBriefPause() throws {
        let runtime = try makeRuntime()
        let samples = try russianSpeech()
        let frame = 160
        let audibleWindows = stride(from: 0, to: samples.count, by: frame).filter { offset in
            samples[offset..<min(offset + frame, samples.count)].contains { abs($0) > 0.018 }
        }
        let first = try XCTUnwrap(audibleWindows.first)
        let last = try XCTUnwrap(audibleWindows.last)
        let speech = samples[max(0, first - 2 * frame)..<min(samples.count, last + 3 * frame)]
        let leading = [Float](repeating: 0, count: 20 * frame)
        let pause = [Float](repeating: 0, count: 70 * frame)
        let trailing = [Float](repeating: 0, count: 125 * frame)
        let audio = leading + speech + pause + speech + trailing

        let utterance = try TinyASRUtterance(runtime: runtime, language: "ru", automatic: true)
        var final: String?
        for chunk in chunks(audio) {
            for event in try utterance.append(chunk) {
                if case .final(let text) = event { final = text; break }
            }
            if final != nil { break }
        }
        let text = try XCTUnwrap(final).lowercased()
        XCTAssertEqual(text.components(separatedBy: "голосовой диалог").count, 3)
    }

    private func makeRuntime() throws -> TinyASRRuntime {
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try TinyASRRuntime(
            resources: project.appendingPathComponent("Resources/TinyASR", isDirectory: true),
            libraryURL: project.appendingPathComponent("Vendor/VoiceASR/libtinyasr.dylib")
        )
    }

    private func russianSpeech() throws -> [Float] {
        // Generate speech locally, without a recording or an audio device.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let speech = Process()
        speech.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        speech.arguments = ["-v", "Milena", "-r", "210", "-o", url.path, "--data-format=LEI16@16000",
                            "Расскажи мне про голосовой диалог на русском языке и покажи короткий пример."]
        try speech.run()
        speech.waitUntilExit()
        guard speech.terminationStatus == 0 else {
            throw SuperGemError("Для тестов TinyASR установите русский голос Milena в macOS.")
        }
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(file.processingFormat.sampleRate, TinyASRRuntime.sampleRate)
        XCTAssertEqual(file.processingFormat.channelCount, 1)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                   frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        return [Float](repeating: 0, count: 4800) + samples + [Float](repeating: 0, count: 35200)
    }

    private func withRoomNoise(_ samples: [Float]) -> [Float] {
        var seed: UInt32 = 46_035
        var noise: Float = 0
        return samples.map { sample in
            seed = 1_664_525 &* seed &+ 1_013_904_223
            let white = Float(seed) / Float(UInt32.max) * 2 - 1
            noise += (white - noise) * 0.45
            return sample + 0.11 * noise
        }
    }

    private func chunks(_ samples: [Float]) -> [[Float]] {
        // Hardware taps may emit buffers that aren't aligned with the model's 640-sample frames.
        let hardwareChunk = 1_371
        return stride(from: 0, to: samples.count, by: hardwareChunk).map { offset in
            Array(samples[offset..<min(offset + hardwareChunk, samples.count)])
        }
    }
}
