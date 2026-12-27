import Foundation
import Metal
import XCTest
@testable import SuperGemDesktop

final class Live2DTests: XCTestCase {
    @MainActor
    func testBundledCharacterRendersWithTransparentBackground() async throws {
        let character = try LiveCharacter(url: LiveCharacter.bundledURL)
        let manifestChoice = try LiveCharacter(url: character.url)
        XCTAssertEqual(manifestChoice.url, character.url)
        XCTAssertEqual(character.name, "Arch-chan")
        XCTAssertGreaterThan(character.aspect, 0)
        XCTAssertNotNil(character.happyMotion)
        XCTAssertNotNil(character.makePhysics())
        XCTAssertFalse(character.blinkIDs.isEmpty)
        XCTAssertFalse(character.lipSyncIDs.isEmpty)

        let size = 160
        let scene = character.scene
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: size, height: size,
                                                                  mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .renderTarget
        let target = try XCTUnwrap(scene.painter.device.makeTexture(descriptor: descriptor))
        let mask = try XCTUnwrap(scene.makeMask(width: size, height: size))
        let command = try XCTUnwrap(scene.encode(to: target, mask: mask))
        await withCheckedContinuation { continuation in
            command.addCompletedHandler { _ in continuation.resume() }
            command.commit()
        }
        XCTAssertEqual(command.status, .completed)

        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        pixels.withUnsafeMutableBytes { buffer in
            target.getBytes(buffer.baseAddress!, bytesPerRow: size * 4,
                            from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)
        }
        XCTAssertEqual(pixels[3], 0)
        XCTAssertGreaterThan(stride(from: 3, to: pixels.count, by: 4).count(where: { pixels[$0] > 220 }), 1000)
    }

    @MainActor
    func testAnimationUsesAudioAndKeepsPerViewState() async throws {
        let character = try LiveCharacter(url: LiveCharacter.bundledURL)
        let lip = try XCTUnwrap(character.lipSyncIDs.first)
        let eye = try XCTUnwrap(character.blinkIDs.first)
        let mouthDefault = try XCTUnwrap(character.rig.defaults[lip])
        let eyeDefault = try XCTUnwrap(character.rig.defaults[eye])
        var first = LiveCharacterAnimation(character: character)
        var second = LiveCharacterAnimation(character: character)
        let speech = first.parameters(delta: 0.05, phase: .speaking, level: 1, cursor: SIMD2(1, 0), reduceMotion: false)
        let idle = second.parameters(delta: 0.05, phase: .idle, level: 0, cursor: .zero, reduceMotion: false)
        XCTAssertGreaterThan(speech[lip, default: 0], mouthDefault + 0.25)
        XCTAssertEqual(idle[lip], mouthDefault)
        XCTAssertGreaterThan(speech["ParamEyeBallX", default: 0], idle["ParamEyeBallX", default: 0] + 0.1)

        var blinking = idle
        for _ in 1...47 {
            blinking = second.parameters(delta: 0.05, phase: .idle, level: 0, cursor: .zero, reduceMotion: false)
        }
        XCTAssertLessThan(blinking[eye, default: 1], eyeDefault * 0.2)
        let quietSpeech = first.parameters(delta: 0.05, phase: .speaking, level: .nan, cursor: .zero, reduceMotion: false)
        XCTAssertLessThan(quietSpeech[lip, default: 1], speech[lip, default: 0])
    }

    @MainActor
    func testModelRejectsOutsideReferencesAndInvalidMoc() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let directory = root.appendingPathComponent("Model", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let external = root.appendingPathComponent("elsewhere.moc3")
        try Data(repeating: 0, count: 100).write(to: external)
        let link = directory.appendingPathComponent("model.moc3")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: external)
        XCTAssertThrowsError(try LiveCharacter.asset("model.moc3", in: directory))
        XCTAssertThrowsError(try LiveCharacter.asset("../elsewhere.moc3", in: directory))
        XCTAssertThrowsError(try LiveCharacter.asset("file://elsewhere.moc3", in: directory))

        let manifest = #"{"Version":3,"FileReferences":{"Moc":"damaged.moc3","Textures":["texture.png"]}}"#
        try Data(manifest.utf8).write(to: directory.appendingPathComponent("test.model3.json"))
        try Data(repeating: 0, count: 100).write(to: directory.appendingPathComponent("damaged.moc3"))
        try Data([0]).write(to: directory.appendingPathComponent("texture.png"))
        XCTAssertThrowsError(try LiveCharacter(url: directory)) { error in
            XCTAssertTrue(error.localizedDescription.contains("MOC3"))
        }
        try Data(manifest.utf8).write(to: directory.appendingPathComponent("other.model3.json"))
        XCTAssertThrowsError(try LiveCharacter.manifest(at: directory))
    }
}
