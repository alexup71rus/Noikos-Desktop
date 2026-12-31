import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import NoikosDesktop

@MainActor
final class SpriteMotionLibraryTests: XCTestCase {
    func testFrameLibraryUsesActualTriggersAndListsManualTracks() async throws {
        let root = try temporaryDirectory()
        let manifest = root.appending(path: "pet.json")
        let spec = """
        {"petManifestVersion":2,"renderer":"frames2d","frames2d":{
            "defaultFrameMs":100,"phases":{"idle":"rest","speaking":"voice"},
            "tracks":{"rest":{},"work":{},"voice":{"frameMs":[50,90]},
                      "pose":{"loop":false,"fallback":"work"},"missing":{},
                      "drag":{},"move":{},"manual":{"loop":false,"fallback":"missing"}}}}
        """
        let data = try Data(contentsOf: LiveCharacter.bundledURL.appending(path: "Preview.png"))
        for path in ["rest/a.png", "work/a.png", "voice/a.png", "voice/b.png",
                     "pose/a.png", "drag/a.png", "move/a.png", "manual/a.png"] {
            let file = root.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
        }
        try Data(spec.utf8).write(to: manifest)
        let sprite = try CompanionSprite(manifest: manifest, name: "Fixture")
        let library = sprite.motionLibrary
        XCTAssertEqual(library.map(\.id), ["rest", "drag", "manual", "move", "pose", "voice", "work"])
        XCTAssertEqual(library.map(\.name), library.map(\.id))
        let model = CompanionModel.sprite(sprite)
        XCTAssertEqual(model.actionSections.flatMap(\.rows).map(\.name), library.map(\.name))
        XCTAssertTrue(model.animationSections.contains { $0.kind == .reactions })
        let entries = Dictionary(uniqueKeysWithValues: library.map { ($0.id, $0) })
        XCTAssertEqual(entries["rest"]?.phases, [.idle])
        XCTAssertEqual(entries["voice"]?.phases, [.speaking])
        XCTAssertEqual(entries["work"]?.phases, [.thinking])
        XCTAssertEqual(entries["manual"]?.phases, [])
        XCTAssertEqual(entries["voice"]?.duration ?? 0, 0.14, accuracy: 0.0001)
        XCTAssertEqual(library.filter(\.dragging).map(\.id), ["drag"])
        XCTAssertEqual(entries["pose"]?.fallback, "work")
        XCTAssertEqual(entries["manual"]?.fallback, "rest")

        let sequence = try XCTUnwrap(sprite.sequence)
        XCTAssertEqual(sequence.missingTrackCount, 1)
        XCTAssertEqual(sequence.sample(track: "pose", elapsed: 0.3).0, "work")
        XCTAssertEqual(sequence.sample(track: "pose", elapsed: 0.3, preview: true).0, "pose")
    }

    func testAtlasLibraryUsesUpstreamTimingAndDesktopTriggers() async throws {
        let root = try temporaryDirectory()
        let file = root.appending(path: "atlas.png")
        let (width, height) = CompanionSprite.cell(for: .deepChan)
        let rows = try XCTUnwrap(CompanionModelPack.deepChan.spriteRows)
        let context = try XCTUnwrap(CGContext(data: nil, width: width * CompanionSprite.columns, height: height * rows,
                                             bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        let sprite = try CompanionSprite(pack: .deepChan, url: file)
        let library = sprite.motionLibrary
        XCTAssertEqual(library.map(\.id), ["idle", "running-right", "running-left", "waving", "jumping", "failed",
                                         "waiting", "running", "review"])
        XCTAssertEqual(library.map(\.name), library.map(\.id))
        let entries = Dictionary(uniqueKeysWithValues: library.map { ($0.id, $0) })
        XCTAssertEqual(entries["idle"]?.phases, [.idle])
        XCTAssertEqual(entries["failed"]?.phases, [])
        XCTAssertEqual(entries["waiting"]?.phases, [.ready, .listening])
        XCTAssertEqual(entries["failed"]?.duration ?? 0, 4.66, accuracy: 0.0001)
        XCTAssertFalse(library.contains(where: \.dragging))

        let first = try XCTUnwrap(sprite.previewFrame(track: "failed", elapsed: 0))
        let second = try XCTUnwrap(sprite.previewFrame(track: "failed", elapsed: 0.56))
        let last = try XCTUnwrap(sprite.previewFrame(track: "failed", elapsed: 5))
        XCTAssertFalse(first === second)
        XCTAssertFalse(first === last)
        let track = try XCTUnwrap(entries["failed"])
        let item = CompanionAnimation.track(track)
        let preview = try item.play(on: .sprite(sprite))
        let loop = try item.play(on: .sprite(sprite), loops: true)
        let motion = SpriteMotion()

        func frame(at time: TimeInterval, playback: CompanionPlayback?) -> CGImage? {
            motion.advance(sprite: sprite, time: time, phase: .idle, level: 0,
                           dragging: false, animateIdle: false, reduceMotion: true, playback: playback).first?.image
        }

        XCTAssertTrue(frame(at: 0, playback: preview) === first)
        XCTAssertTrue(frame(at: 0.57, playback: preview) === second)
        XCTAssertTrue(frame(at: 5, playback: preview) === last)
        XCTAssertTrue(frame(at: 10, playback: loop) === first)
        XCTAssertTrue(frame(at: 10 + track.duration + 0.05, playback: loop) === first)
        XCTAssertTrue(frame(at: 10 + 2 * track.duration + 0.57, playback: loop) === second)
        XCTAssertTrue(frame(at: 21, playback: nil) === sprite.previewFrame(track: "idle", elapsed: 0))
    }

    private func temporaryDirectory() throws -> URL {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
}
