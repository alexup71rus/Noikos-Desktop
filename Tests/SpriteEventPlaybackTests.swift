import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import NoikosDesktop

@MainActor
final class SpriteEventPlaybackTests: XCTestCase {
    func testAtlasVariesPerTriggerAndPreviewLeavesSelectionAlone() async throws {
        var sprite = try atlas()
        XCTAssertEqual(sprite.reactionDuration(for: .click), sprite.reactionDuration(for: .happy))
        sprite.configureAnimations([
            "track-failed": [.click, .ready],
            "track-running": [.click],
            "track-missing": [.attention]
        ])
        XCTAssertEqual(sprite.reactionDuration(for: .click), 4.66, accuracy: 0.0001)
        XCTAssertEqual(sprite.reactionDuration(for: .attention), 0)
        let failed = try XCTUnwrap(sprite.previewFrame(track: "failed", elapsed: 0))
        let running = try XCTUnwrap(sprite.previewFrame(track: "running", elapsed: 0))
        let motion = SpriteMotion()

        func frame(at time: TimeInterval, event: CompanionEvent = .click, revision: UInt64 = 0,
                   playback: CompanionPlayback? = nil) -> CGImage? {
            motion.advance(sprite: sprite, time: time, phase: .idle, level: 0,
                           dragging: false, animateIdle: false, reduceMotion: true,
                           eventRevision: revision, event: event, playback: playback).first?.image
        }

        let first = try XCTUnwrap(frame(at: 0))
        XCTAssertTrue(first === failed || first === running)
        XCTAssertTrue(frame(at: 0.1) === first)
        let preview = try XCTUnwrap(sprite.motionLibrary.first { $0.id == "running-left" })
        let playback = try CompanionAnimation.track(preview).play(on: .sprite(sprite))
        XCTAssertTrue(frame(at: 0.2, playback: playback) === sprite.previewFrame(track: preview.id, elapsed: 0))
        XCTAssertTrue(frame(at: 0.3) === first)
        let second = try XCTUnwrap(frame(at: 0.4, revision: 1))
        XCTAssertTrue(second === (first === failed ? running : failed))
        XCTAssertTrue(frame(at: 0.5, event: .ready) === failed)
        XCTAssertTrue(frame(at: 0.6, revision: 1) === first)

        var defaults = Dictionary(uniqueKeysWithValues: sprite.motionLibrary.map {
            ("track-" + $0.id, CompanionAnimation.track($0).defaultEvents)
        })
        defaults["gesture-speaking"] = [.speaking]
        defaults["track-missing"] = [.click]
        sprite.configureAnimations(defaults)
        XCTAssertEqual(sprite.reactionDuration(for: .click), 1.25, accuracy: 0.0001)
        XCTAssertTrue(frame(at: 0.7, revision: 2) === sprite.previewFrame(track: "jumping", elapsed: 0))
    }

    func testAtlasAnimatesAnAssignedRowAndBlendsLiveBindingChanges() async throws {
        var sprite = try atlas()
        let idle = try XCTUnwrap(sprite.previewFrame(track: "idle", elapsed: 0))
        let failedFirst = try XCTUnwrap(sprite.previewFrame(track: "failed", elapsed: 0))
        let failedSecond = try XCTUnwrap(sprite.previewFrame(track: "failed", elapsed: 0.6))
        let running = try XCTUnwrap(sprite.previewFrame(track: "running", elapsed: 0))
        let motion = SpriteMotion()
        sprite.configureAnimations(["track-failed": [.thinking]])

        func advance(at time: TimeInterval) -> [SpriteMotion.Layer] {
            motion.advance(sprite: sprite, time: time, phase: .idle, level: 0, dragging: false,
                           animateIdle: false, reduceMotion: false, event: .thinking)
        }

        XCTAssertTrue(advance(at: 0).first?.image === failedFirst)
        XCTAssertTrue(advance(at: 0.6).first?.image === failedSecond)
        sprite.configureAnimations(["track-running": [.thinking]])
        XCTAssertTrue(advance(at: 0.7).first?.image === failedSecond)
        let blend = advance(at: 0.82)
        XCTAssertEqual(blend.count, 2)
        XCTAssertEqual(blend.last?.opacity ?? 0, 0.5, accuracy: 0.0001)
        XCTAssertTrue(blend.last?.image === running)
        XCTAssertTrue(advance(at: 0.95).first?.image === running)
        sprite.configureAnimations([:])
        let removed = advance(at: 1)
        XCTAssertEqual(removed.count, 1)
        XCTAssertTrue(removed.first?.image !== idle)
        XCTAssertTrue(advance(at: 1.3).first?.image === idle)
        XCTAssertTrue(advance(at: 2).first?.image === idle)
    }

    func testAnimationBindingsFollowCharacterAcrossSwitchesAndRelaunch() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        let first = try frameManifest().resolvingSymlinksInPath().path
        let second = try frameManifest().resolvingSymlinksInPath().path
        let store = CompanionModelStore(root: fixture.root.appending(path: "Packs"))
        let companion = DesktopCompanion(defaults: fixture.defaults, modelStore: store)

        companion.select(first)
        XCTAssertEqual(companion.selection, first)
        let firstModel = try companion.previewModel(first)
        let firstRows = firstModel.animationSections.flatMap(\.rows)
        let gesture = try XCTUnwrap(firstRows.first { $0.bindingID == "track-old" })
        let nod = try XCTUnwrap(firstRows.first { $0.bindingID == "track-custom" })
        var firstBindings = companion.bindings(for: first)
        firstBindings[gesture] = [.click, .attention]
        firstBindings[nod] = [.click]
        try companion.setBindings(firstBindings, for: first, model: firstModel)

        companion.select(second)
        XCTAssertEqual(companion.selection, second)
        XCTAssertTrue(companion.bindings(for: second).changes.isEmpty)
        let secondModel = try companion.previewModel(second)
        var secondBindings = companion.bindings(for: second)
        secondBindings[gesture] = []
        secondBindings[nod] = [.attention]
        try companion.setBindings(secondBindings, for: second, model: secondModel)
        let secondSprite = try XCTUnwrap(companion.sprite)
        XCTAssertEqual(clickFrameWidths(secondSprite), [12])
        XCTAssertEqual(secondSprite.reactionDuration(for: .attention), 0.2, accuracy: 0.0001)

        companion.select(first)
        XCTAssertEqual(companion.selection, first)
        XCTAssertNil(companion.error)
        XCTAssertEqual(companion.bindings(for: first), firstBindings)
        XCTAssertEqual(clickFrameWidths(try XCTUnwrap(companion.sprite)), [18, 24])

        let reopenedDefaults = try XCTUnwrap(UserDefaults(suiteName: fixture.identity))
        let reopened = DesktopCompanion(defaults: reopenedDefaults, modelStore: store)
        XCTAssertEqual(reopened.selection, first)
        reopened.loadPreview()
        XCTAssertEqual(reopened.bindings(for: first), firstBindings)
        XCTAssertEqual(clickFrameWidths(try XCTUnwrap(reopened.sprite)), [18, 24])

        reopened.select(second)
        XCTAssertEqual(reopened.selection, second)
        XCTAssertEqual(reopened.bindings(for: second), secondBindings)
        let reopenedSecond = try XCTUnwrap(reopened.sprite)
        XCTAssertEqual(clickFrameWidths(reopenedSecond), [12])
        XCTAssertEqual(reopenedSecond.reactionDuration(for: .attention), 0.2, accuracy: 0.0001)
        try reopened.setBindings(CompanionBindings(), for: second, model: .sprite(reopenedSecond))
        XCTAssertTrue(reopened.bindings(for: second).changes.isEmpty)
        let resetSecond = try XCTUnwrap(reopened.sprite)
        XCTAssertEqual(resetSecond.reactionDuration(for: .click), 0.2, accuracy: 0.0001)
        XCTAssertEqual(resetSecond.reactionDuration(for: .attention), 0)

        reopened.select(first)
        XCTAssertEqual(reopened.selection, first)
        XCTAssertEqual(reopened.bindings(for: first), firstBindings)
        XCTAssertEqual(clickFrameWidths(try XCTUnwrap(reopened.sprite)), [18, 24])
    }

    private func clickFrameWidths(_ sprite: CompanionSprite) -> Set<Int> {
        let motion = SpriteMotion()
        return Set((0..<2).compactMap { click in
            motion.advance(sprite: sprite, time: Double(click), phase: .idle, level: 0,
                           dragging: false, animateIdle: false, reduceMotion: true,
                           eventRevision: UInt64(click), event: .click).last?.image.width
        })
    }

    func testFrameManifestManualTrackPlaysForBothAssignedEvents() async throws {
        let manifest = try frameManifest()
        var sprite = try CompanionSprite(manifest: manifest, name: "Fixture")
        sprite.configureAnimations(["track-custom": [.click, .dragging]])
        XCTAssertEqual(sprite.reactionDuration(for: .click), 0.2, accuracy: 0.0001)
        XCTAssertEqual(sprite.reactionDuration(for: .happy), 0)

        let motion = SpriteMotion()
        func width(at time: TimeInterval, event: CompanionEvent, immediate: Bool = true) -> Int? {
            motion.advance(sprite: sprite, time: time, phase: .happy, level: 0,
                           dragging: false, animateIdle: true, reduceMotion: immediate, event: event).last?.image.width
        }
        // Reduced motion stills also work on the first update with a cold cache.
        XCTAssertEqual(width(at: 0, event: .click), 24)
        XCTAssertEqual(width(at: 1, event: .dragging), 24)
        XCTAssertEqual(width(at: 1, event: .dragging, immediate: false), 24)
        XCTAssertEqual(width(at: 1.3, event: .dragging, immediate: false), 24)
        XCTAssertEqual(width(at: 1.6, event: .dragging, immediate: false), 12)
        XCTAssertEqual(width(at: 2, event: .happy), 12)
    }

    func testFrameManifestRepeatsAnExplicitTrackPastItsAutomaticFallback() async throws {
        let sprite = try CompanionSprite(manifest: frameManifest(), name: "Fixture")
        let track = try XCTUnwrap(sprite.motionLibrary.first { $0.id == "custom" })
        let playback = try CompanionAnimation.track(track).play(on: .sprite(sprite), loops: true)
        let sequence = try XCTUnwrap(sprite.sequence)
        let (fallback, fallbackFrame) = sequence.sample(track: track.id, elapsed: 0.55)
        XCTAssertEqual(fallback, "rest")
        XCTAssertTrue(fallbackFrame === sequence.first)
        let motion = SpriteMotion()

        func width(at time: TimeInterval, playback: CompanionPlayback?) -> Int? {
            motion.advance(sprite: sprite, time: time, phase: .idle, level: 0,
                           dragging: false, animateIdle: false, reduceMotion: true,
                           playback: playback).first?.image.width
        }

        XCTAssertEqual(width(at: 5, playback: playback), 24)
        XCTAssertEqual(width(at: 5.55, playback: playback), 24)
        XCTAssertEqual(width(at: 5.7, playback: nil), 12)
    }

    private func frameManifest() throws -> URL {
        let root = try temporaryDirectory()
        let manifest = root.appending(path: "pet.json")
        let spec = """
        {"petManifestVersion":2,"renderer":"frames2d","frames2d":{
            "defaultFrameMs":200,"phases":{"idle":"rest","happy":"old"},
            "tracks":{"rest":{},"old":{},"custom":{"loop":false,"fallback":"rest"}}}}
        """
        for (track, width) in [("rest", 12), ("old", 18), ("custom", 24)] {
            let directory = root.appending(path: track, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            try writePNG(to: directory.appending(path: "frame.png"), width: width, height: 10)
        }
        try Data(spec.utf8).write(to: manifest)
        return manifest
    }

    private func atlas() throws -> CompanionSprite {
        let file = try temporaryDirectory().appending(path: "atlas.png")
        let (width, height) = CompanionSprite.cell(for: .deepChan)
        let rows = try XCTUnwrap(CompanionModelPack.deepChan.spriteRows)
        try writePNG(to: file, width: width * CompanionSprite.columns, height: height * rows)
        return try CompanionSprite(pack: .deepChan, url: file)
    }

    private func writePNG(to file: URL, width: Int, height: Int) throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    private func temporaryDirectory() throws -> URL {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
}
