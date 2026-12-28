import AppKit
import XCTest
@testable import SuperGemDesktop

@MainActor
final class CompanionFrameTests: XCTestCase {
    private func fixture() throws -> URL {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let manifest = root.appending(path: "pet.json")
        let spec = """
        {"petManifestVersion":2,"renderer":"frames2d","frames2d":{
            "defaultFrameMs":100,"phases":{"idle":"idle","speaking":"voice"},
            "tracks":{"idle":{},"work":{},"voice":{"frames":["b.png","a.png"],"frameMs":[50,90]},
                      "happy":{"loop":false,"fallback":"work"}}}}
        """
        let data = try Data(contentsOf: LiveCharacter.bundledURL.appending(path: "Preview.png"))
        for path in ["idle/img10_40.png", "idle/img2_120.png", "work/frame.png",
                     "voice/a.png", "voice/b.png", "happy/frame.png"] {
            let url = root.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        try Data(spec.utf8).write(to: manifest)
        return manifest
    }

    func testFrameOrderingTimingAndFallback() async throws {
        let sequence = try CompanionFrames(url: fixture())
        let idle = try XCTUnwrap(sequence.clips["idle"])
        XCTAssertEqual(idle.files.map(\.lastPathComponent), ["img2_120.png", "img10_40.png"])
        XCTAssertEqual(idle.index(at: 119), 0)
        XCTAssertEqual(idle.index(at: 120), 1)
        XCTAssertEqual(idle.index(at: 160), 0)
        let talk = sequence.track(for: .speaking, dragging: false)
        XCTAssertEqual(talk, "voice")
        XCTAssertEqual(sequence.clips[talk]?.files.map(\.lastPathComponent), ["b.png", "a.png"])
        XCTAssertEqual(sequence.clips[talk]?.ends, [50, 140])
        XCTAssertEqual(sequence.sample(track: "happy", elapsed: 0.1).0, "work")
        XCTAssertEqual(sequence.track(for: .thinking, dragging: false), "work")
        XCTAssertEqual(sequence.track(for: .listening, dragging: false), "idle")
    }

    func testFolderAndManifestReopenAsSameCharacterAndRejectEscapingFrames() async throws {
        let url = try fixture()
        let root = url.deletingLastPathComponent()
        let data = try ChatFixture()
        defer { data.close() }
        let companion = DesktopCompanion(defaults: data.defaults)
        companion.select(root.path)
        XCTAssertNil(companion.error)
        XCTAssertNotNil(companion.sprite?.sequence)
        companion.height = 520
        companion.select(url.path)
        XCTAssertEqual(companion.recent.count, 1)
        let reopened = DesktopCompanion(defaults: data.defaults)
        reopened.loadPreview()
        XCTAssertEqual(reopened.sprite?.name, root.lastPathComponent)
        XCTAssertEqual(reopened.height, 520)
        let file = root.appending(path: "voice/a.png")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: LiveCharacter.bundledURL.appending(path: "Preview.png"))
        XCTAssertThrowsError(try CompanionFrames(url: url))
        reopened.forget(reopened.selection)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    func testFadeKeepsCurrentPoseWhenInterruptedAndSpeechSettles() async throws {
        let sprite = try CompanionSprite(manifest: fixture(), name: "Test")
        let motion = SpriteMotion()
        let frames = try XCTUnwrap(sprite.sequence)
        let image = frames.first
        let first = motion.blend(image: image, track: "idle", time: 0, immediate: false)
        XCTAssertEqual(first.map(\.opacity), [1])
        _ = motion.blend(image: image, track: "work", time: 1, immediate: false)
        let midway = motion.blend(image: image, track: "work", time: 1.12, immediate: false)
        XCTAssertEqual(midway.first?.opacity ?? 0, 0.5, accuracy: 0.001)
        let retargeted = motion.blend(image: image, track: "voice", time: 1.12, immediate: false)
        XCTAssertEqual(retargeted.map(\.opacity), midway.map(\.opacity))
        let settled = motion.blend(image: image, track: "voice", time: 1.37, immediate: false)
        XCTAssertEqual(settled.map(\.opacity), [1])
        for frame in 0..<4 {
            _ = motion.advance(sprite: sprite, time: 2 + Double(frame) / 30, phase: .speaking,
                               level: 0.8, dragging: false, animateIdle: false, reduceMotion: false)
        }
        XCTAssertGreaterThan(motion.emphasis, 0.55)
        let quiet = motion.advance(sprite: sprite, time: 3, phase: .idle, level: 0,
                                   dragging: false, animateIdle: false, reduceMotion: true)
        XCTAssertEqual(quiet.map(\.opacity), [1])
        XCTAssertEqual(motion.emphasis, 0)
    }
}
