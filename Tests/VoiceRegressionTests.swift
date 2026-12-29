import Foundation
import XCTest
@testable import SuperGemDesktop

@MainActor
final class VoiceRegressionTests: XCTestCase {
    func testQuietGPTLiveReplyFinishesWithoutPlaybackIndicator() async throws {
        let socket = QuietReplySocket()
        let audio = QuietReplyAudio()
        let conversation = GPTLiveConversation(makeSocket: { socket }, makeAudio: { audio })
        defer { conversation.stop() }

        let closed = expectation(description: "the quiet reply finishes while the socket stays open")
        try await conversation.startPushToTalk(key: "synthetic", voice: "marin", language: "ru", role: "") { event in
            switch event {
            case .closed: closed.fulfill()
            case .failure(let message): XCTFail(message)
            case .level(_, playing: true): XCTFail("The quiet reply should stay below the playback indicator's threshold")
            default: break
            }
        }
        audio.onInput?(.init(data: Data(repeating: 39, count: 9_600), level: 0.8))
        conversation.finishInput()
        XCTAssertEqual(socket.heldInput.count, 9_600)

        let pcm = Data((0..<480).flatMap { _ in [UInt8(164), 0] })
        var playback = GPTLivePCMQueue()
        playback.append(pcm)
        XCTAssertTrue(playback.hasAudibleSamples)
        let receive = try XCTUnwrap(socket.onEvent)
        receive(.audio(pcm))
        XCTAssertEqual(audio.played, [pcm])
        XCTAssertFalse(audio.isStopped)

        await fulfillment(of: [closed], timeout: 3)
        XCTAssertTrue(audio.isStopped)
    }
}

@MainActor
private final class QuietReplySocket: GPTLiveSocketSession {
    var hasPendingInput: Bool { false }
    var onEvent: ((GPTLiveEvent) -> Void)?
    private(set) var heldInput = Data()

    func prepare(key: String, voice: String, language: String, role: String,
                 onEvent: @escaping (GPTLiveEvent) -> Void) throws {
        self.onEvent = onEvent
    }

    func connect() async throws {}
    func append(_ pcm: Data) {}
    func appendHeld(_ pcm: Data) { heldInput.append(pcm) }
    func stop() { onEvent = nil }
}

@MainActor
private final class QuietReplyAudio: GPTLiveAudioSession {
    var microphoneUID = ""
    var hasAudiblePlayback: Bool { false }
    var onInput: ((GPTLiveCapture.Chunk) -> Void)?
    private var onLevel: ((Double, Bool) -> Void)?
    private(set) var played: [Data] = []
    private(set) var isStopped = false

    func start(onInput: @escaping (GPTLiveCapture.Chunk) -> Void, onLevel: @escaping (Double, Bool) -> Void,
               onError: @escaping (String) -> Void) async throws {
        self.onInput = onInput
        self.onLevel = onLevel
    }

    func finishCapture() throws -> GPTLiveCapture.Chunk? {
        onInput = nil
        return nil
    }

    func openPlayback() throws {}
    func openPlayback(onLevel: @escaping (Double, Bool) -> Void, onError: @escaping (String) -> Void) throws {
        self.onLevel = onLevel
    }

    func play(_ pcm: Data) {
        played.append(pcm)
        let amplitude = 164.0 / 32_768
        let level = GPTLivePCMQueue.normalizedLevel(power: amplitude * amplitude, count: 1)
        var activity = PlaybackSpeechActivity()
        onLevel?(level, activity.update(level: level, at: ProcessInfo.processInfo.systemUptime))
    }

    func interrupt() {}
    func stop() { isStopped = true }
}
