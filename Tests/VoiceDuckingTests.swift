import CoreAudio
import XCTest
@testable import SuperGemDesktop

@MainActor
final class VoiceDuckingTests: XCTestCase {
    func testReplyOnlyDucksAtPlaybackAndRestoresOnToggleCancelAndFinish() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let workspace = data.workspace(ScriptedEngine((0..<3).map { _ in { _, _ in Reply(text: "Ответ.") } }))
        let output = TestDuckingOutput()
        let mic = TestMicrophone(), speaker = TestSpeaker()
        let voice = VoiceDialogue(input: mic, output: speaker, defaults: data.defaults,
                                  ducking: VoiceDucking(backend: output.backend))
        defer { voice.end() }
        XCTAssertTrue(voice.duckBackground)
        speaker.hold = true
        speaker.beforePlay = { XCTAssertEqual(output.observers, 0) }
        for i in 1...3 {
            voice.begin(in: workspace, activation: .shortcut)
            try await data.wait { mic.recording }
            XCTAssertEqual(output.observers, 0)
            voice.finishPhrase()
            mic.events.last?(.final("Вопрос"))
            try await data.wait { speaker.replies.count == i }
            XCTAssertEqual(output.changes.last, .duck(10))
            if i == 1 {
                voice.duckBackground = false
                XCTAssertEqual(output.changes.last, .restore(10))
                XCTAssertFalse(VoiceDialogue(input: TestMicrophone(), output: TestSpeaker(), defaults: data.defaults).duckBackground)
                voice.end()
                voice.duckBackground = true
            } else if i == 2 {
                voice.end()
            } else {
                speaker.hold = false
                try await data.wait { !voice.active }
            }
            XCTAssertEqual(output.changes.last, .restore(10))
            XCTAssertEqual(output.observers, 0)
        }
        XCTAssertEqual(output.changes.count, 6)
    }

    func testOverlappingLeasesRestoreOnlyAfterLastReplyStops() {
        let output = TestDuckingOutput()
        let ducking = VoiceDucking(backend: output.backend)

        let first = ducking.begin()
        let second = ducking.begin()
        ducking.end(first)
        ducking.end(first)

        XCTAssertEqual(output.changes, [.duck(10)])
        XCTAssertEqual(output.observers, 1)

        ducking.end(second)
        XCTAssertEqual(output.changes, [.duck(10), .restore(10)])
        XCTAssertEqual(output.observers, 0)
    }

    func testOutputSwitchRestoresThePreviousDeviceAndDucksTheNewDevice() {
        let output = TestDuckingOutput()
        let ducking = VoiceDucking(backend: output.backend)
        let reply = ducking.begin()

        output.switchTo(20)
        output.switchTo(20)
        ducking.end(reply)

        XCTAssertEqual(output.changes, [.duck(10), .restore(10), .duck(20), .restore(20)])
        XCTAssertEqual(output.observers, 0)
    }

    func testPlaybackContinuesDuringTemporaryLossOfDefaultOutput() {
        let output = TestDuckingOutput()
        let ducking = VoiceDucking(backend: output.backend)
        let reply = ducking.begin()

        output.switchTo(nil)
        output.switchTo(20)
        ducking.endAll()
        let next = ducking.begin()
        ducking.end(reply)

        XCTAssertEqual(output.changes, [.duck(10), .restore(10), .duck(20), .restore(20), .duck(20)])
        ducking.end(next)
        XCTAssertEqual(output.changes.last, .restore(20))
    }

    func testDisconnectedDeviceDoesNotPreventDuckingTheNewOutput() {
        let output = TestDuckingOutput()
        let ducking = VoiceDucking(backend: output.backend)
        let reply = ducking.begin()
        output.nextRestoreStatus = kAudioHardwareBadDeviceError

        output.switchTo(20)
        ducking.end(reply)

        XCTAssertEqual(output.changes, [.duck(10), .restore(10), .duck(20), .restore(20)])
    }

    func testRetryRestoresAfterATemporaryCoreAudioError() async {
        let output = TestDuckingOutput()
        let ducking = VoiceDucking(backend: output.backend)
        let reply = ducking.begin()
        output.nextRestoreStatus = kAudioHardwareUnspecifiedError
        let restored = expectation(description: "restored previous output after a temporary error")
        output.onRestore = { restored.fulfill() }

        ducking.end(reply)
        await fulfillment(of: [restored], timeout: 2)

        XCTAssertEqual(output.changes, [.duck(10), .restore(10), .restore(10)])
    }

    func testUnavailableBackendAllowsBeginAndEnd() {
        let ducking = VoiceDucking(backend: nil)

        ducking.end(ducking.begin())
        ducking.endAll()
    }
}

@MainActor
final class TestDuckingOutput {
    enum Change: Equatable {
        case duck(AudioDeviceID)
        case restore(AudioDeviceID)
    }

    private var device: AudioDeviceID? = 10
    private(set) var changes: [Change] = []
    private var onOutputChange: (@MainActor () -> Void)?
    var observers: Int { onOutputChange == nil ? 0 : 1 }
    var nextRestoreStatus: OSStatus = noErr
    var onRestore: (() -> Void)?

    var backend: VoiceDucking.Backend {
        VoiceDucking.Backend(outputDevice: { self.device }, setLevel: { device, level, _ in
            if level < 1 {
                self.changes.append(.duck(device))
                return noErr
            }
            self.changes.append(.restore(device))
            let status = self.nextRestoreStatus
            self.nextRestoreStatus = noErr
            if status == noErr { self.onRestore?() }
            return status
        }, observeOutput: { onChange in
            self.onOutputChange = onChange
            return { self.onOutputChange = nil }
        })
    }

    func switchTo(_ device: AudioDeviceID?) {
        self.device = device
        onOutputChange?()
    }
}
