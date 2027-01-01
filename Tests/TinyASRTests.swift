import AVFoundation
import os
import XCTest
@testable import NoikosDesktop

final class TinyASRTests: XCTestCase {
    func testWorkerCancelsQueuedAudioAndFinalizesOnlyTheNewCaptureInOrder() async {
        let decoding = expectation(description: "old capture is decoding its first buffer")
        let finished = expectation(description: "new capture finished")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        let worker = TinyASRWorker { language, _ in
            TestTinyASRDecoder(append: { samples in
                calls.withLock { $0.append("\(language):\(Int(samples[0]))") }
                if language == "ru" {
                    if samples == [1] {
                        decoding.fulfill()
                        XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
                    }
                    return [.partial("stale")]
                }
                return []
            }, enableAutomatic: {
                calls.withLock { $0.append("\(language):automatic") }
            }, finish: {
                calls.withLock { $0.append("\(language):finish") }
                return "new capture"
            }, cancel: {
                calls.withLock { $0.append("\(language):cancel") }
            })
        }
        let old = UUID(), new = UUID()
        worker.start(id: old, language: "ru", automatic: false) { XCTFail("Stale event: \($0)") }
        worker.append([1], id: old)
        await fulfillment(of: [decoding], timeout: 3)
        for _ in 0..<100 { worker.append([2], id: old) }
        worker.finish(id: old)
        worker.cancel(id: old)
        worker.start(id: new, language: "en", automatic: false) { event in
            XCTAssertEqual(event, .final("new capture"))
            finished.fulfill()
        }
        worker.cancel(id: old)
        for _ in 0..<100 { worker.append([3], id: old) }
        worker.append([4], id: new)
        worker.enableAutomatic(id: new)
        worker.append([5], id: new)
        worker.finish(id: new)
        worker.append([6], id: new)
        release.signal()
        await fulfillment(of: [finished], timeout: 3)

        XCTAssertEqual(calls.withLock { $0 }, ["ru:1", "ru:cancel", "en:4", "en:automatic", "en:5", "en:finish"])
    }

    func testWorkerRejectsOverloadWithoutDecodingOrFinalizingDiscardedAudio() async {
        for sampleCount in [1024, 1] {
            let decoding = expectation(description: "decoder holds one in-flight buffer")
            let failed = expectation(description: "overload reports exactly one failure")
            let release = DispatchSemaphore(value: 0)
            defer { release.signal() }
            let appended = OSAllocatedUnfairLock(initialState: 0)
            let cancelled = OSAllocatedUnfairLock(initialState: 0)
            let worker = TinyASRWorker { _, _ in
                TestTinyASRDecoder(append: { _ in
                    let count = appended.withLock { count in
                        count += 1
                        return count
                    }
                    if count == 1 {
                        decoding.fulfill()
                        XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
                    }
                    return [.partial("discarded")]
                }, finish: {
                    XCTFail("An overloaded capture cannot be submitted")
                    return ""
                }, cancel: {
                    cancelled.withLock { $0 += 1 }
                })
            }
            let id = UUID()
            worker.start(id: id, language: "ru", automatic: false) { event in
                guard case .failure = event else { XCTFail("Unexpected event: \(event)"); return }
                failed.fulfill()
            }
            worker.append([0], id: id)
            await fulfillment(of: [decoding], timeout: 3)
            for value in 0..<2000 {
                worker.append(Array(repeating: Float(value), count: sampleCount), id: id)
            }
            worker.finish(id: id)
            release.signal()
            await fulfillment(of: [failed], timeout: 3)
            XCTAssertEqual(appended.withLock { $0 }, 1)
            XCTAssertEqual(cancelled.withLock { $0 }, 1)
        }
    }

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

    func testSystemSpeechEndpointKeepsShortRepliesFastAndLetsLongSpeechResume() {
        var short = SystemSpeechInput.Activity()
        short.append(rms: 0.02, duration: 0.5)
        short.append(rms: 0.002, duration: 0.8)
        XCTAssertFalse(short.paused)
        short.append(rms: 0.002, duration: 0.1)
        XCTAssertTrue(short.paused)

        var long = SystemSpeechInput.Activity()
        long.append(rms: 0.02, duration: 40)
        long.append(rms: 0.002, duration: 1.1)
        XCTAssertFalse(long.paused)
        long.append(rms: 0.012, duration: 0.06)
        long.append(rms: 0.002, duration: 1.5)
        XCTAssertFalse(long.paused)
        long.append(rms: 0.002, duration: 0.1)
        XCTAssertTrue(long.paused)
    }

    func testSystemSpeechEndpointDetectsSteadyLowBackgroundAfterQuietSpeech() {
        var activity = SystemSpeechInput.Activity()
        for chunk in 0..<900 {
            let rms = chunk.isMultiple(of: 3) ? 0.0105 : 0.0085
            activity.append(rms: rms, duration: 0.05)
            XCTAssertFalse(activity.paused)
        }

        for chunk in 0..<30 {
            let rms = chunk.isMultiple(of: 2) ? 0.009 : 0.0094
            activity.append(rms: rms, duration: 0.05)
            XCTAssertFalse(activity.paused)
        }
        activity.resetPause()
        activity.append(rms: 0.009, duration: 0.1)
        XCTAssertFalse(activity.paused)
        activity.append(rms: 0.009, duration: 1.5)
        XCTAssertTrue(activity.paused)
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
        let pause = [Float](repeating: 0, count: 100 * frame)
        let trailing = [Float](repeating: 0, count: 200 * frame)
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

    func testAutoDetectsEachSpokenLanguageAndReplaysTheBeginning() throws {
        let runtime = try makeRuntime()
        let english = try spokenAudio("Please tell me about voice recognition and give me a short example.", voice: "Samantha")
        let leadingSilence = [Float](repeating: 0, count: 16_000 * 8)
        let clips = [
            (try russianSpeech(), "расскажи мне про голосовой диалог"),
            (leadingSilence + english, "please tell me about voice recognition")
        ]
        for (samples, expected) in clips {
            let utterance = try TinyASRUtterance(runtime: runtime, language: "auto", automatic: true)
            var final: String?
            for chunk in chunks(samples) {
                for event in try utterance.append(chunk) {
                    if case .final(let text) = event { final = text; break }
                }
                if final != nil { break }
            }
            let text = try XCTUnwrap(final).lowercased()
            XCTAssertTrue(text.contains(expected), text)
        }
    }

    func testAutoDoesNotSubmitSilenceAndDetectsShortPushToTalkOnRelease() throws {
        let runtime = try makeRuntime()
        let silent = try TinyASRUtterance(runtime: runtime, language: "auto", automatic: true)
        let silence = [Float](repeating: 0, count: 16_000 * 9)
        for chunk in chunks(silence) {
            XCTAssertEqual(try silent.append(chunk), [.level(0)])
        }
        XCTAssertEqual(try silent.finish(), "")

        let shortSpeech = try spokenAudio("Good morning.", voice: "Samantha", trailingSilence: 0)
        let manual = try TinyASRUtterance(runtime: runtime, language: "auto", automatic: false)
        for chunk in chunks(shortSpeech) {
            XCTAssertTrue(try manual.append(chunk).allSatisfy { if case .level = $0 { return true }; return false })
        }
        let text = try manual.finish().lowercased()
        XCTAssertTrue(text.contains("good morning"), text)
    }

    private func makeRuntime() throws -> TinyASRRuntime {
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try TinyASRRuntime(
            resources: project.appendingPathComponent("Resources/TinyASR", isDirectory: true),
            libraryURL: project.appendingPathComponent("Vendor/VoiceASR/libtinyasr.dylib")
        )
    }

    private func russianSpeech() throws -> [Float] {
        try spokenAudio("Расскажи мне про голосовой диалог на русском языке и покажи короткий пример.", voice: "Milena")
    }

    private func spokenAudio(_ phrase: String, voice: String, trailingSilence: Int = 35_200) throws -> [Float] {
        // Generate speech locally, without a recording or an audio device.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let speech = Process()
        speech.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        speech.arguments = ["-v", voice, "-r", "210", "-o", url.path, "--data-format=LEI16@16000", phrase]
        try speech.run()
        speech.waitUntilExit()
        guard speech.terminationStatus == 0 else {
            throw NoikosError("Для тестов TinyASR установите голос \(voice) в macOS.")
        }
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(file.processingFormat.sampleRate, TinyASRRuntime.sampleRate)
        XCTAssertEqual(file.processingFormat.channelCount, 1)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                   frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        return [Float](repeating: 0, count: 4800) + samples + [Float](repeating: 0, count: trailingSilence)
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

private final class TestTinyASRDecoder: TinyASRDecoding, Sendable {
    private let onAppend: @Sendable ([Float]) throws -> [TinyASREvent]
    private let onEnableAutomatic: @Sendable () -> Void
    private let onFinish: @Sendable () throws -> String
    private let onCancel: @Sendable () -> Void

    init(append: @escaping @Sendable ([Float]) throws -> [TinyASREvent],
         enableAutomatic: @escaping @Sendable () -> Void = {},
         finish: @escaping @Sendable () throws -> String,
         cancel: @escaping @Sendable () -> Void) {
        onAppend = append
        onEnableAutomatic = enableAutomatic
        onFinish = finish
        onCancel = cancel
    }

    func append(_ samples: [Float]) throws -> [TinyASREvent] { try onAppend(samples) }
    func enableAutomatic() { onEnableAutomatic() }
    func finish() throws -> String { try onFinish() }
    func cancel() { onCancel() }
}
