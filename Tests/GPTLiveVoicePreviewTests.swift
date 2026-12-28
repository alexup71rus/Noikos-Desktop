import Foundation
import XCTest
@testable import SuperGemDesktop

final class GPTLiveVoicePreviewTests: XCTestCase {
    private static let speech = Data(repeating: 0x20, count: 960)

    @MainActor
    func testPreviewSendsOnlyFixedScriptAndSilenceAndPlaysRequestedVoice() async {
        let socket = PreviewSocket()
        let audio = PreviewAudio()
        let preview = GPTLiveVoicePreview(makeSocket: { socket }, makeAudio: { audio })
        let silenceSent = expectation(description: "synthetic input")
        let finished = expectation(description: "preview ended")
        var playbackLevels: [Double?] = []
        socket.onFirstInput = { silenceSent.fulfill() }

        preview.start(key: "fake-key", credentialID: UUID(), voice: "pearl", language: "uk") { event in
            switch event {
            case .level(let value, let playing): playbackLevels.append(playing ? value : nil)
            case .finished: finished.fulfill()
            case .failure(let message): XCTFail(message)
            }
        }
        await fulfillment(of: [silenceSent], timeout: 1)
        XCTAssertEqual(socket.voice, "pearl")
        XCTAssertTrue(socket.instructions.hasSuffix("Привіт! Сьогодні чудова погода для прогулянки й цікавої розмови."))
        XCTAssertEqual(socket.input.first, Data(repeating: 0, count: 4_800))
        XCTAssertTrue(audio.didOpenPlayback)

        socket.emit(.audio(Data(repeating: 0, count: 960)))
        XCTAssertTrue(playbackLevels.isEmpty)
        XCTAssertTrue(audio.played.isEmpty)

        let speech = Self.speech
        socket.emit(.audio(speech))
        socket.emit(.audio(speech))
        XCTAssertEqual(audio.played, [speech, speech])
        XCTAssertTrue(playbackLevels.isEmpty)
        audio.onLevel?(0.65, true)
        audio.onLevel?(0, false)
        XCTAssertEqual(playbackLevels, [0.65, nil])

        socket.emit(.closed)
        await fulfillment(of: [finished], timeout: 1)
        XCTAssertTrue(socket.didStop)
        XCTAssertTrue(audio.didStop)
    }

    @MainActor
    func testChangingVoiceStopsPreviousPreviewAndIgnoresItsLateEvents() {
        var sockets = [PreviewSocket(), PreviewSocket()]
        var audioSessions = [PreviewAudio(), PreviewAudio()]
        let originalSocket = sockets[0]
        let originalAudio = audioSessions[0]
        let newSocket = sockets[1]
        let newAudio = audioSessions[1]
        let credentialID = UUID()
        let preview = GPTLiveVoicePreview(makeSocket: { sockets.removeFirst() }, makeAudio: { audioSessions.removeFirst() })

        preview.start(key: "fake-key", credentialID: credentialID, voice: "pearl", language: "en") { _ in
            XCTFail("Cancelled preview emitted an event")
        }
        preview.start(key: "fake-key", credentialID: credentialID, voice: "yaz", language: "en") { _ in
            XCTFail("Late event from the previous voice escaped cancellation")
        }
        XCTAssertTrue(originalSocket.didStop)
        XCTAssertTrue(originalAudio.didStop)
        XCTAssertEqual(newSocket.voice, "yaz")
        originalSocket.emit(.audio(Data(repeating: 0x20, count: 960)))
        originalSocket.emit(.failure("late error"))
        originalAudio.onLevel?(0.6, true)
        XCTAssertTrue(originalAudio.played.isEmpty)
        XCTAssertTrue(newAudio.played.isEmpty)

        preview.stop()
        XCTAssertTrue(newSocket.didStop)
        XCTAssertTrue(newAudio.didStop)
    }

    @MainActor
    func testCacheReplaysWithoutASocketAndWaitsForPlaybackToDrain() async throws {
        let replayAudio = PreviewAudio()
        var audioSessions = [PreviewAudio(), replayAudio]
        var socketsCreated = 0
        let credentialID = UUID()
        let preview = GPTLiveVoicePreview(makeSocket: {
            socketsCreated += 1
            return PreviewSocket(sample: Self.speech)
        }, makeAudio: { audioSessions.removeFirst() })
        await playToCompletion(preview, credentialID: credentialID, voice: "yomna", language: "ru")

        let finished = expectation(description: "cached audio drained")
        var playbackStarted = false
        var playbackFinished = false
        replayAudio.hasPendingPlayback = true
        preview.start(key: "fake-key", credentialID: credentialID, voice: "yomna", language: "ru") { event in
            switch event {
            case .level(_, let playing): playbackStarted = playing
            case .finished:
                playbackFinished = true
                finished.fulfill()
            case .failure(let message): XCTFail(message)
            }
        }
        XCTAssertFalse(playbackStarted)
        replayAudio.onLevel?(0.6, true)
        XCTAssertTrue(playbackStarted)
        XCTAssertEqual(socketsCreated, 1)
        XCTAssertEqual(replayAudio.played, [Self.speech])
        // The clip's nominal duration is shorter than the simulated device latency.
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertFalse(playbackFinished)
        XCTAssertFalse(replayAudio.didStop)
        replayAudio.hasPendingPlayback = false
        await fulfillment(of: [finished], timeout: 1)
        XCTAssertTrue(replayAudio.didStop)
    }

    @MainActor
    func testCacheSeparatesVoiceLanguageAndCredentialAndKeepsSixRecentSamples() async {
        var socketsCreated = 0
        let originalCredential = UUID()
        let newCredential = UUID()
        let preview = GPTLiveVoicePreview(makeSocket: {
            socketsCreated += 1
            return PreviewSocket(sample: Self.speech)
        }, makeAudio: { PreviewAudio() })

        for voice in ["marin", "pearl", "nira", "shida", "bailin", "brise"] {
            await playToCompletion(preview, credentialID: originalCredential, voice: voice, language: "ru")
        }
        await playToCompletion(preview, credentialID: originalCredential, voice: "marin", language: "ru")
        XCTAssertEqual(socketsCreated, 6)
        await playToCompletion(preview, credentialID: originalCredential, voice: "marin", language: "en")
        await playToCompletion(preview, credentialID: originalCredential, voice: "pearl", language: "ru")
        XCTAssertEqual(socketsCreated, 8)
        await playToCompletion(preview, credentialID: newCredential, voice: "marin", language: "ru")
        XCTAssertEqual(socketsCreated, 9)
    }

    @MainActor
    func testFailedSampleIsNotCachedAndCachedPlaybackCanBeStopped() async {
        let socket = PreviewSocket(sample: Self.speech)
        let replayAudio = PreviewAudio()
        var socketsCreated = 0
        var audioSessions = [PreviewAudio(), PreviewAudio(), replayAudio]
        let credentialID = UUID()
        let preview = GPTLiveVoicePreview(makeSocket: {
            socketsCreated += 1
            return socket
        }, makeAudio: { audioSessions.removeFirst() })

        preview.start(key: "fake-key", credentialID: credentialID, voice: "pearl", language: "en") { _ in }
        socket.emit(.audio(Self.speech))
        socket.emit(.failure("synthetic transport failure"))
        await playToCompletion(preview, credentialID: credentialID, voice: "pearl", language: "en")
        XCTAssertEqual(socketsCreated, 2)

        replayAudio.hasPendingPlayback = true
        preview.start(key: "fake-key", credentialID: credentialID, voice: "pearl", language: "en") { event in
            switch event {
            case .level: XCTFail("Cancelled cached preview emitted a playback level")
            case .finished, .failure: XCTFail("Cancelled cached preview emitted a terminal event")
            }
        }
        preview.stop()
        replayAudio.onError?("late output error")
        replayAudio.onLevel?(0.6, true)
        XCTAssertEqual(socketsCreated, 2)
        XCTAssertTrue(replayAudio.didStop)
    }

    @MainActor
    private func playToCompletion(_ preview: GPTLiveVoicePreview, credentialID: UUID, voice: String, language: String) async {
        let finished = expectation(description: "\(voice) preview ended")
        preview.start(key: "fake-key", credentialID: credentialID, voice: voice, language: language) { event in
            switch event {
            case .level: break
            case .finished: finished.fulfill()
            case .failure(let message): XCTFail(message)
            }
        }
        await fulfillment(of: [finished], timeout: 1)
    }
}

@MainActor
private final class PreviewSocket: GPTLivePreviewSocketSession {
    private let sample: Data?
    private var onEvent: ((GPTLiveEvent) -> Void)?
    var onFirstInput: (() -> Void)?
    private(set) var voice = ""
    private(set) var instructions = ""
    private(set) var input: [Data] = []
    private(set) var didStop = false
    var hasPendingInput: Bool { false }

    init(sample: Data? = nil) { self.sample = sample }

    func preparePreview(key: String, voice: String, onEvent: @escaping (GPTLiveEvent) -> Void) throws {
        self.voice = voice
        self.onEvent = onEvent
    }
    func connect() async throws {}
    func requestPreviewSpeech(_ instructions: String) async throws {
        self.instructions = instructions
        if let sample {
            emit(.audio(sample))
            emit(.closed)
        }
    }
    func append(_ pcm: Data) {
        input.append(pcm)
        if input.count == 1 { onFirstInput?() }
    }
    func emit(_ event: GPTLiveEvent) { onEvent?(event) }
    func stop() { didStop = true }
}

@MainActor
private final class PreviewAudio: GPTLiveAudioSession {
    var microphoneUID = ""
    private(set) var didOpenPlayback = false
    private(set) var didStop = false
    private(set) var played: [Data] = []
    var hasAudiblePlayback: Bool { false }
    var hasPendingPlayback = false
    private(set) var onLevel: ((Double, Bool) -> Void)?
    private(set) var onError: ((String) -> Void)?

    func start(onInput: @escaping (GPTLiveCapture.Chunk) -> Void, onLevel: @escaping (Double, Bool) -> Void,
               onError: @escaping (String) -> Void) async throws {
        XCTFail("Voice preview requested microphone capture")
    }
    func finishCapture() throws -> GPTLiveCapture.Chunk? {
        XCTFail("Voice preview accessed microphone capture")
        return nil
    }
    func openPlayback() throws { didOpenPlayback = true }
    func openPlayback(onLevel: @escaping (Double, Bool) -> Void, onError: @escaping (String) -> Void) throws {
        self.onLevel = onLevel
        self.onError = onError
        try openPlayback()
    }
    func play(_ pcm: Data) { played.append(pcm) }
    func interrupt() {}
    func stop() { didStop = true }
}
