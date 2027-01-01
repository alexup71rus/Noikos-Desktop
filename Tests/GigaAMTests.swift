import AVFoundation
import Foundation
import XCTest
@testable import NoikosDesktop

final class GigaAMTests: XCTestCase {
    func testInstalledRequiresCompleteRegularModelAndVocabulary() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = GigaAMFiles(root: DesktopPaths.recognitionRoot(in: root))
        XCTAssertEqual(files.directory.path, root.appending(path: "SpeechRecognition/gigaam-v3-e2e-ctc-int8").path)
        try FileManager.default.createDirectory(at: files.directory, withIntermediateDirectories: true)
        let model = files.directory.appending(path: GigaAMFiles.model.name)
        XCTAssertTrue(FileManager.default.createFile(atPath: model.path, contents: nil))
        let handle = try FileHandle(forWritingTo: model)
        try handle.truncate(atOffset: UInt64(GigaAMFiles.model.bytes))
        try handle.close()
        XCTAssertFalse(files.installed)

        let tokenData = Data(repeating: 0, count: Int(GigaAMFiles.tokens.bytes))
        let otherFile = root.appending(path: "vocabulary")
        try tokenData.write(to: otherFile)
        let tokens = files.directory.appending(path: GigaAMFiles.tokens.name)
        try FileManager.default.createSymbolicLink(at: tokens, withDestinationURL: otherFile)
        XCTAssertFalse(files.installed)
        try FileManager.default.removeItem(at: tokens)
        try tokenData.write(to: tokens)
        XCTAssertTrue(files.installed)
        XCTAssertThrowsError(try GigaAMFiles.tokens.verify(in: files.directory))
    }

    func testOrphanCleanupLeavesCurrentAndUnrelatedDirectories() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appending(path: ".download-" + UUID().uuidString)
        let current = root.appending(path: ".download-" + UUID().uuidString)
        let unrelated = root.appending(path: ".download-user-data")
        let files = FileManager.default
        for item in [old, current, unrelated] { try files.createDirectory(at: item, withIntermediateDirectories: true) }
        let now = Date()
        let yesterday = now.addingTimeInterval(-90_000)
        for item in [old, unrelated] { try files.setAttributes([.modificationDate: yesterday], ofItemAtPath: item.path) }
        GigaAMFiles(root: root).cleanOrphanedDownloads(now: now)
        XCTAssertFalse(files.fileExists(atPath: old.path))
        XCTAssertTrue(files.fileExists(atPath: current.path))
        XCTAssertTrue(files.fileExists(atPath: unrelated.path))
    }

    func testDownloadAndRemoveWhenRequested() async throws {
        guard ProcessInfo.processInfo.environment["NOIKOS_TEST_GIGAAM_DOWNLOAD"] == "1" else {
            throw XCTSkip("Set NOIKOS_TEST_GIGAAM_DOWNLOAD=1 to download the model into a temporary directory.")
        }
        let root = FileManager.default.temporaryDirectory.appending(path: "noikos-gigaam-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = GigaAMFiles(root: root)
        XCTAssertFalse(files.installed)
        try await files.download(progress: { _ in })
        XCTAssertTrue(files.installed)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [GigaAMFiles.directoryName])
        await MainActor.run {
            let library = GigaAMLibrary(files: files)
            XCTAssertTrue(library.installed)
            XCTAssertTrue(library.remove())
            XCTAssertFalse(library.installed)
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testLiveDecodesLongSpeechInSegmentsBeforeSubmittingTheFullTurn() throws {
        let runtime = TestGigaAMDecoder()
        let live = GigaAMUtterance(runtime: runtime, automatic: true)
        let pcm = [Float](repeating: 0.05, count: 512)
        var events = [TinyASREvent]()

        // Speak continuously for 25.6 seconds, past the 24-second decoder window.
        for _ in 0..<800 { events += try live.append(pcm) }
        XCTAssertEqual(runtime.decoded, [24 * 16_000])
        XCTAssertTrue(events.contains(.partial("Часть 1")))
        XCTAssertFalse(events.contains { if case .final = $0 { return true }; return false })

        runtime.state = .ended
        XCTAssertFalse(try live.append(pcm).contains(.final("Часть 1 Часть 2")))
        runtime.state = .quiet
        for _ in 0..<12 {
            XCTAssertEqual(try live.append(pcm), [.level(Double(Float(0.05)) * 3.5)])
        }

        // Speech after a pause cancels the tentative endpoint. A later pause sends both segments.
        runtime.state = .speaking
        XCTAssertEqual(try live.append(pcm), [.level(Double(Float(0.05)) * 3.5)])
        runtime.state = .ended
        _ = try live.append(pcm)
        runtime.state = .quiet
        var final: String?
        for _ in 0..<25 {
            for event in try live.append(pcm) {
                if case .final(let text) = event { final = text }
            }
            if final != nil { break }
        }
        XCTAssertEqual(final, "Часть 1 Часть 2")
        XCTAssertEqual(runtime.decoded.count, 2)
        XCTAssertLessThan(runtime.decoded[1], 24 * 16_000)
    }

    func testOfficialRussianRecordingWhenSupplied() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let root = environment["NOIKOS_TEST_GIGAAM_ROOT"], let wav = environment["NOIKOS_TEST_GIGAAM_WAV"] else {
            throw XCTSkip("Set NOIKOS_TEST_GIGAAM_ROOT and NOIKOS_TEST_GIGAAM_WAV to exercise the optional model.")
        }
        let files = GigaAMFiles(root: URL(fileURLWithPath: root, isDirectory: true))
        try GigaAMFiles.model.verify(in: files.directory)
        try GigaAMFiles.tokens.verify(in: files.directory)
        let runtime = try GigaAMRuntime(files: files)
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: wav))
        XCTAssertEqual(file.processingFormat.sampleRate, 16_000)
        XCTAssertEqual(file.processingFormat.channelCount, 1)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        let recording = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        let held = GigaAMUtterance(runtime: runtime, automatic: false)
        for start in stride(from: 0, to: recording.count, by: 640) {
            let events = try held.append(Array(recording[start..<min(start + 640, recording.count)]))
            XCTAssertFalse(events.contains { if case .final = $0 { return true }; return false })
        }
        let heldText = try held.finish()
        XCTAssertTrue(heldText.contains("У лукоморья дуб зелёный"), heldText)

        let live = GigaAMUtterance(runtime: runtime, automatic: true)
        let padded = recording + [Float](repeating: 0, count: 32_000)
        var final: String?
        for start in stride(from: 0, to: padded.count, by: 640) {
            for event in try live.append(Array(padded[start..<min(start + 640, padded.count)])) {
                if case .final(let text) = event { final = text }
            }
            if final != nil { break }
        }
        let liveText = try XCTUnwrap(final)
        XCTAssertTrue(liveText.contains("У лукоморья дуб зелёный"), liveText)
    }
}


private final class TestGigaAMDecoder: GigaAMDecoding {
    var state = GigaAMRuntime.SpeechActivity.speaking
    var decoded: [Int] = []

    func transcribe(_ audio: [Float]) throws -> String {
        decoded.append(audio.count)
        return "Часть \(decoded.count)"
    }

    func activity(in audio: ArraySlice<Float>) throws -> GigaAMRuntime.SpeechActivity { state }
    func resetActivity() {}
}
