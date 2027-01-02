import AVFoundation
import CoreAudio
import XCTest
@testable import NoikosDesktop

final class GPTLiveAudioTests: XCTestCase {
    func testBluetoothAndMixedRoutesAvoidVoiceProcessingIO() {
        let builtIn = kAudioDeviceTransportTypeBuiltIn
        for bluetooth in [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE] {
            let headset = VoiceAudioRoute(input: bluetooth, output: bluetooth)
            XCTAssertTrue(headset.headset)
            XCTAssertFalse(headset.preferVoiceProcessing)
            for mixed in [VoiceAudioRoute(input: builtIn, output: bluetooth),
                          VoiceAudioRoute(input: bluetooth, output: builtIn)] {
                XCTAssertFalse(mixed.headset)
                XCTAssertFalse(mixed.preferVoiceProcessing)
            }
        }
        XCTAssertTrue(VoiceAudioRoute(input: builtIn, output: builtIn).preferVoiceProcessing)
    }

    func testRecordedInputIsPacedEvenAfterAStall() {
        var clock = GPTLiveInputClock()
        XCTAssertEqual(clock.reserve(bytes: 4_800, now: 10), 0)
        XCTAssertEqual(clock.reserve(bytes: 4_800, now: 10), 0.085, accuracy: 0.001)
        XCTAssertEqual(clock.reserve(bytes: 4_800, now: 10.1), 0.085, accuracy: 0.001)
        XCTAssertEqual(clock.reserve(bytes: 4_800, now: 12), 0)
        XCTAssertEqual(clock.reserve(bytes: 4_800, now: 12), 0.085, accuracy: 0.001)
    }

    func testLiveStreamCanContinueWhileStartupAudioDrainsAtRealTime() {
        var queue = GPTLiveInputBuffer()
        XCTAssertTrue(queue.appendHeld(Data(repeating: 1, count: 48_000 * 3)))
        let chunk = Data(repeating: 2, count: 4_800)
        for _ in 0..<150 {
            XCTAssertEqual(queue.take()?.count, chunk.count)
            XCTAssertTrue(queue.append(chunk, connecting: false))
        }
        XCTAssertFalse(queue.append(Data(repeating: 5, count: 96_000), connecting: false))
        while queue.take() != nil {}
        XCTAssertTrue(queue.isEmpty)
    }

    func testConnectionKeepsFirstWordsAndRestoresNetworkBoundAfterDraining() {
        var queue = GPTLiveInputBuffer()
        let hello = Data(repeating: 13, count: 96_000)
        let tail = Data(repeating: 42, count: 800)
        XCTAssertTrue(queue.append(hello, connecting: true))
        XCTAssertTrue(queue.append(tail, connecting: false))
        var received = Data()
        while let part = queue.take() {
            XCTAssertLessThanOrEqual(part.count, 24_000)
            received.append(part)
        }
        XCTAssertEqual(received, hello + tail)
        XCTAssertFalse(queue.append(hello, connecting: false))
        XCTAssertNil(queue.take())
    }

    private func playbackFormat() throws -> AVAudioFormat {
        try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
    }

    func testPCMPlaybackDecodesSignedLittleEndianAndKeepsSplitSamples() throws {
        let format = try playbackFormat()
        var queue = GPTLivePCMQueue()
        queue.append(Data([0x00, 0x80, 0x00, 0x40, 0xff]))
        let first = try XCTUnwrap(queue.schedule(format: format, maxFrames: 1000))
        XCTAssertEqual(first.frameLength, 2)
        XCTAssertEqual(first.floatChannelData?[0][0], -1)
        XCTAssertEqual(first.floatChannelData?[0][1], 0.5)
        queue.acknowledge(through: queue.scheduledThrough)
        XCTAssertEqual(queue.byteCount, 1)
        XCTAssertNil(queue.schedule(format: format, maxFrames: 1000))

        queue.append(Data([0x7f, 0x00, 0xc0]))
        let second = try XCTUnwrap(queue.schedule(format: format, maxFrames: 1000))
        XCTAssertEqual(second.frameLength, 2)
        XCTAssertEqual(second.floatChannelData?[0][0], 32767.0 / 32768.0)
        XCTAssertEqual(second.floatChannelData?[0][1], -0.5)
        queue.acknowledge(through: queue.scheduledThrough)
        XCTAssertEqual(queue.byteCount, 0)
    }

    func testReschedulingPlaysOnlyUnacknowledgedSamplesInOrder() throws {
        let format = try playbackFormat()
        var queue = GPTLivePCMQueue()
        queue.append(Data([0, 0x10, 0, 0x20, 0, 0x30, 0]))
        let first = try XCTUnwrap(queue.schedule(format: format, maxFrames: 1))
        XCTAssertEqual(first.floatChannelData?[0][0], 0.125)
        let firstEnd = queue.scheduledThrough
        _ = try XCTUnwrap(queue.schedule(format: format, maxFrames: 1))
        queue.acknowledge(through: firstEnd)

        queue.rescheduleUnplayed()
        queue.append(Data([0x40]))
        let resumed = try XCTUnwrap(queue.schedule(format: format, maxFrames: 2))
        XCTAssertEqual(resumed.frameLength, 2)
        XCTAssertEqual(resumed.floatChannelData?[0][0], 0.25)
        XCTAssertEqual(resumed.floatChannelData?[0][1], 0.375)
        queue.acknowledge(through: queue.scheduledThrough)
        queue.acknowledge(through: firstEnd)
        let last = try XCTUnwrap(queue.schedule(format: format, maxFrames: 2))
        XCTAssertEqual(last.frameLength, 1)
        XCTAssertEqual(last.floatChannelData?[0][0], 0.5)
        queue.acknowledge(through: queue.scheduledThrough)
        XCTAssertEqual(queue.byteCount, 0)
    }

    func testStreamingSilenceDoesNotActivatePlaybackIndicator() throws {
        let format = try playbackFormat()
        var queue = GPTLivePCMQueue()
        var activity = PlaybackSpeechActivity()
        func level(of data: Data) throws -> Double {
            queue.append(data)
            let buffer = try XCTUnwrap(queue.schedule(format: format, maxFrames: 1000))
            queue.acknowledge(through: queue.scheduledThrough)
            return try XCTUnwrap(GPTLivePCMQueue.playbackLevel(buffer))
        }
        let silence = Data(repeating: 0, count: 1200) // 25 ms per chunk
        var pending = GPTLivePCMQueue()
        pending.append(silence)
        XCTAssertFalse(pending.hasAudibleSamples)
        for tick in 0..<40 {
            XCTAssertFalse(activity.update(level: try level(of: silence), at: Double(tick) * 0.025))
        }
        let loud = Data((0..<600).flatMap { _ in [UInt8(0), UInt8(0x20)] })
        pending.append(loud)
        XCTAssertTrue(pending.hasAudibleSamples)
        XCTAssertTrue(activity.update(level: try level(of: loud), at: 1))
        for tick in 1...6 {
            XCTAssertTrue(activity.update(level: try level(of: silence), at: 1 + Double(tick) * 0.025))
        }
        XCTAssertTrue(activity.update(level: try level(of: loud), at: 1.175))
        XCTAssertTrue(activity.update(level: try level(of: silence), at: 1.3))
        XCTAssertFalse(activity.update(level: try level(of: silence), at: 1.4))
        XCTAssertFalse(activity.update(level: try level(of: silence), at: 1.425))
    }

    func testCaptureResamplesMicrophoneFormatsToMonoPCM24k() throws {
        for rate in [44_100.0, 48_000.0] {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
            let converter = try XCTUnwrap(GPTLiveCapture(source: format))
            let frames = AVAudioFrameCount(rate / 50)
            let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            input.frameLength = frames
            let channels = try XCTUnwrap(input.floatChannelData)
            var samples = 0
            for chunk in 0..<50 {
                for i in 0..<Int(frames) {
                    let time = Double(chunk * Int(frames) + i) / rate
                    let sample = 0.25 * Float(sin(time * 2 * .pi * 440))
                    channels[0][i] = sample
                    channels[1][i] = sample
                }
                let output = try XCTUnwrap(converter.convert(input))
                XCTAssertTrue(output.data.count.isMultiple(of: 2))
                XCTAssertGreaterThan(output.level, 0.4)
                samples += output.data.count / 2
            }
            XCTAssertEqual(Double(samples), 24_000, accuracy: 64)
        }
    }

    func testCaptureQueuePreservesSilenceAndSampleOrder() throws {
        let queue = GPTLiveCaptureQueue(startedAt: 10)
        let silence = Data([0, 0])
        let speech = Data([12, 48, 35, 16])
        queue.append(.init(data: silence, level: 0), at: 10.02)
        queue.append(.init(data: speech, level: 0.6), at: 10.04)
        let drained = try XCTUnwrap(queue.drain(at: 10.05))
        XCTAssertEqual(drained.data, silence + speech)
        XCTAssertEqual(drained.level, 0.6)
        XCTAssertNil(try queue.drain(at: 10.06))
        queue.append(.init(data: silence, level: 0), at: 11.9)
        XCTAssertEqual(try queue.drain(at: 12.5)?.data, silence)
        queue.append(nil, at: 13.8)
        XCTAssertThrowsError(try queue.drain(at: 14))
    }

    func testCaptureQueueReportsBackpressureInsteadOfDroppingSpeech() {
        let queue = GPTLiveCaptureQueue(startedAt: 0)
        queue.append(.init(data: Data(repeating: 0, count: 48_000), level: 0), at: 1)
        queue.append(.init(data: Data([12, 48]), level: 0.4), at: 1.1)
        XCTAssertThrowsError(try queue.drain(at: 1.2))
    }

    @MainActor
    func testStopAndInterruptWithoutStartingAudioDevices() async {
        let audio = GPTLiveAudio()
        audio.stop()
        audio.play(Data([0x00, 0x40]))
        audio.interrupt()
        audio.stop()
    }

    func testFinishCapturePreservesTailAndRejectsLateTapBuffers() throws {
        let queue = GPTLiveCaptureQueue(startedAt: 0)
        let speech = GPTLiveCapture.Chunk(data: Data([8, 24]), level: 0.6)
        let quiet = GPTLiveCapture.Chunk(data: Data([0, 0]), level: 0)
        queue.append(speech, at: 0.02)
        queue.append(quiet, at: 0.04)
        let tail = try XCTUnwrap(queue.finish())
        XCTAssertEqual(tail.data, speech.data + quiet.data)
        XCTAssertEqual(tail.level, speech.level)
        queue.append(speech, at: 0.06)
        XCTAssertNil(try queue.finish())
    }

    func testHeldAudioCanQueueBeforeTheHandshakeAndKeepsItsTail() {
        var queue = GPTLiveInputBuffer()
        let held = Data(repeating: 47, count: 48_000 * 17)
        let liveContinuation = Data(repeating: 59, count: 800)
        XCTAssertTrue(queue.appendHeld(held))
        XCTAssertTrue(queue.append(liveContinuation, connecting: true))
        var received = Data()
        while let part = queue.take() { received.append(part) }
        XCTAssertEqual(received, held + liveContinuation)
        XCTAssertFalse(queue.append(held, connecting: false))
    }

    func testHeldReplyWaitsForAudiblePlaybackAndSilence() {
        var reply = GPTLiveHeldReply()
        XCTAssertFalse(reply.finished(at: 3, audiblePlayback: false))
        reply.heardAudio(at: 3)
        XCTAssertFalse(reply.finished(at: 3.5, audiblePlayback: false))
        XCTAssertFalse(reply.finished(at: 4.7, audiblePlayback: true))
        reply.heardTranscript(at: 4.7)
        XCTAssertFalse(reply.finished(at: 5.5, audiblePlayback: false))
        XCTAssertTrue(reply.finished(at: 6.3, audiblePlayback: false))
        reply.remoteClosed = true
        XCTAssertFalse(reply.finished(at: 5.5, audiblePlayback: true))
        XCTAssertTrue(reply.finished(at: 5.5, audiblePlayback: false))
    }

    @MainActor
    func testReleasingDuringAudioPermissionDoesNotStartCaptureWhenPermissionReturns() async throws {
        let permissionRequested = expectation(description: "permission request suspended")
        var permission: CheckedContinuation<Bool, Never>?
        let audio = GPTLiveAudio(requestAccess: {
            await withCheckedContinuation { continuation in
                permission = continuation
                permissionRequested.fulfill()
            }
        })
        let startup = Task {
            try await audio.start(onInput: { _ in XCTFail("Unexpected microphone input") },
                                  onLevel: { _, _ in }, onError: { XCTFail($0) })
        }
        await fulfillment(of: [permissionRequested], timeout: 1)
        XCTAssertNil(try audio.finishCapture())
        permission?.resume(returning: true)
        do {
            try await startup.value
            XCTFail("Capture started after release")
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }
}

@MainActor
final class GPTLiveHeldConversationTests: XCTestCase {
    func testDelegationIsSilentUntilSearchAndTheProgressClipDoesNotEndTheTurn() async throws {
        let socket = TestSocket()
        let audio = TestAudio()
        let live = GPTLiveConversation(makeSocket: { socket }, makeAudio: { audio })
        defer { live.stop() }
        var updates: [Bool] = []
        var closed = false
        socket.onConnect = { socket.open(); socket.onConnect = nil }
        try await live.startPushToTalk(key: "test", voice: "marin", language: "ru", role: "") { event in
            switch event {
            case .lookup(let value): updates.append(value == .web)
            case .closed: closed = true
            case .failure(let message): XCTFail(message)
            default: break
            }
        }
        let spoken = Data(repeating: 39, count: 9_600)
        audio.onInput?(.init(data: spoken, level: 0.8))
        live.finishInput()
        let receive = try XCTUnwrap(socket.event)
        receive(.delegatedWorkStarted)
        XCTAssertTrue(updates.isEmpty)
        receive(.lookupStarted(.web))
        receive(.audio(spoken))
        XCTAssertEqual(updates, [true])
        receive(.delegatedWorkFinished(failed: false))
        audio.hasAudiblePlayback = false
        XCTAssertEqual(updates, [true, false])
        XCTAssertFalse(audio.capturing)
        XCTAssertFalse(closed || audio.stopped)
        receive(.audio(spoken))
        XCTAssertEqual(audio.played, [spoken, spoken])
        live.stop()
        receive(.lookupStarted(.web))
        XCTAssertEqual(updates, [true, false])
    }

    func testHeldAudioStaysLocalUntilReleaseDuringSocketStartup() async throws {
        let socket = TestSocket()
        let audio = TestAudio()
        let live = GPTLiveConversation(makeSocket: { socket }, makeAudio: { audio })
        live.microphoneUID = "builtin-test"
        live.addReminder = { id, arguments in "\(id) \(arguments)" }
        let connecting = expectation(description: "socket connection suspended")
        let closed = expectation(description: "reply playback ends")
        socket.onConnect = { connecting.fulfill() }
        let startup = Task {
            try await live.startPushToTalk(key: "test", voice: "marin", language: "ru", role: "") { event in
                if case .closed = event { closed.fulfill() }
            }
        }
        await fulfillment(of: [connecting], timeout: 1)
        XCTAssertEqual(audio.microphoneUID, "builtin-test")
        let addReminder = try XCTUnwrap(socket.reminderWhenPrepared)
        let result = await addReminder("fixture-call", #"{"title":"Test"}"#)
        XCTAssertEqual(result, #"fixture-call {"title":"Test"}"#)
        let spoken = Data(repeating: 39, count: 9_600)
        let tail = Data([13, 26])
        audio.onInput?(.init(data: spoken, level: 0.8))
        audio.tail = .init(data: tail, level: 0.3)
        XCTAssertTrue(socket.sent.isEmpty)
        socket.event?(.audio(spoken))
        XCTAssertTrue(audio.played.isEmpty)

        live.finishInput()
        live.finishInput()
        XCTAssertEqual(socket.sent, [spoken + tail])
        XCTAssertFalse(audio.capturing)
        XCTAssertEqual(audio.playbackStarts, 1)
        socket.open()
        try await startup.value
        let sentSilence = expectation(description: "post-release signal contains synthetic silence")
        socket.onAppend = {
            XCTAssertEqual($0, Data(repeating: 0, count: 4_800))
            sentSilence.fulfill()
            socket.onAppend = nil
        }
        await fulfillment(of: [sentSilence], timeout: 1)

        socket.event?(.audio(spoken))
        XCTAssertEqual(audio.played, [spoken])
        socket.event?(.closed)
        XCTAssertFalse(audio.stopped)
        audio.hasAudiblePlayback = false
        await fulfillment(of: [closed], timeout: 1)
        XCTAssertTrue(audio.stopped)
        XCTAssertFalse(audio.capturing)
        XCTAssertEqual(audio.captureStarts, 1)
    }

    func testLockFlushesHeldPrefixAndKeepsStreamingOnTheSameGraph() async throws {
        let socket = TestSocket()
        let audio = TestAudio()
        let live = GPTLiveConversation(makeSocket: { socket }, makeAudio: { audio })
        let connecting = expectation(description: "socket connection suspended")
        socket.onConnect = { connecting.fulfill() }
        let startup = Task {
            try await live.startPushToTalk(key: "test", voice: "marin", language: "ru", role: "") { _ in }
        }
        await fulfillment(of: [connecting], timeout: 1)
        let first = Data([38, 48])
        let second = Data([56, 68])
        audio.onInput?(.init(data: first, level: 0.5))
        XCTAssertTrue(socket.sent.isEmpty)
        live.lockInput()
        live.finishInput()
        audio.onInput?(.init(data: second, level: 0.5))
        XCTAssertEqual(socket.sent, [first, second])
        XCTAssertTrue(audio.capturing)
        XCTAssertEqual(audio.captureStarts, 1)
        XCTAssertEqual(audio.playbackStarts, 0)
        socket.open()
        try await startup.value
        live.stop()
    }

    func testShortPressClosesWithoutSendingSoundOrOpeningPlayback() async throws {
        let socket = TestSocket()
        let audio = TestAudio()
        let live = GPTLiveConversation(makeSocket: { socket }, makeAudio: { audio })
        let connecting = expectation(description: "socket connection suspended")
        let closed = expectation(description: "short press closes")
        socket.onConnect = { connecting.fulfill() }
        let startup = Task {
            try await live.startPushToTalk(key: "test", voice: "marin", language: "ru", role: "") { event in
                if case .closed = event { closed.fulfill() }
            }
        }
        await fulfillment(of: [connecting], timeout: 1)
        audio.onInput?(.init(data: Data(repeating: 10, count: 1_000), level: 1))
        live.finishInput()
        await fulfillment(of: [closed], timeout: 1)
        XCTAssertTrue(socket.sent.isEmpty)
        XCTAssertFalse(audio.capturing)
        XCTAssertEqual(audio.playbackStarts, 0)
        do {
            try await startup.value
            XCTFail("Socket startup should cancel with an accidental press")
        } catch is CancellationError {
        }
    }
}

@MainActor
private final class TestSocket: GPTLiveSocketSession {
    var addReminder: (@MainActor @Sendable (String, String) async -> String)?
    private(set) var reminderWhenPrepared: (@MainActor @Sendable (String, String) async -> String)?
    var hasPendingInput = false
    var onConnect: (() -> Void)?
    var onAppend: ((Data) -> Void)?
    private var startup: CheckedContinuation<Void, Error>?
    var event: ((GPTLiveEvent) -> Void)?
    var sent: [Data] = []

    func prepare(key: String, voice: String, language: String, role: String,
                 onEvent: @escaping (GPTLiveEvent) -> Void) throws {
        reminderWhenPrepared = addReminder
        event = onEvent
    }

    func connect() async throws {
        try await withCheckedThrowingContinuation { continuation in
            startup = continuation
            onConnect?()
        }
    }

    func open() {
        startup?.resume()
        startup = nil
    }

    func append(_ pcm: Data) {
        sent.append(pcm)
        onAppend?(pcm)
    }

    func appendHeld(_ pcm: Data) { append(pcm) }

    func stop() {
        startup?.resume(throwing: CancellationError())
        startup = nil
        event = nil
    }
}

@MainActor
private final class TestAudio: GPTLiveAudioSession {
    var microphoneUID = ""
    var onInput: ((GPTLiveCapture.Chunk) -> Void)?
    var tail: GPTLiveCapture.Chunk?
    var captureStarts = 0
    var playbackStarts = 0
    var capturing = false
    var stopped = false
    var played: [Data] = []
    var hasAudiblePlayback = false

    func start(onInput: @escaping (GPTLiveCapture.Chunk) -> Void, onLevel: @escaping (Double, Bool) -> Void,
               onError: @escaping (String) -> Void) async throws {
        self.onInput = onInput
        captureStarts += 1
        capturing = true
    }

    func finishCapture() throws -> GPTLiveCapture.Chunk? {
        capturing = false
        onInput = nil
        return tail
    }

    func openPlayback() throws { playbackStarts += 1 }
    func openPlayback(onLevel: @escaping (Double, Bool) -> Void, onError: @escaping (String) -> Void) throws {
        XCTFail("Conversation opened preview playback")
    }

    func play(_ pcm: Data) {
        played.append(pcm)
        hasAudiblePlayback = true
    }

    func interrupt() {}

    func stop() {
        capturing = false
        stopped = true
        onInput = nil
    }
}
