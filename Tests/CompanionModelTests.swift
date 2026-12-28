import ImageIO
import os
import UniformTypeIdentifiers
import XCTest
@testable import SuperGemDesktop

final class CompanionModelTests: XCTestCase {
    func testGallerySeparatesLiveRigsFromSpritesAndImportedFrameSequences() {
        let live = CompanionGalleryFilter.live2D
        let frames = CompanionGalleryFilter.frames
        XCTAssertTrue(CompanionGalleryFilter.all.includes(DesktopCompanion.cloud))
        XCTAssertFalse(live.includes(DesktopCompanion.cloud))
        XCTAssertFalse(frames.includes(DesktopCompanion.cloud))
        for id in [DesktopCompanion.arch, "/local/character.MODEL3.JSON", CompanionModelPack.inori.id] {
            XCTAssertTrue(live.includes(id))
            XCTAssertFalse(frames.includes(id))
        }
        for id in ["/local/pet.json", CompanionModelPack.bird.id, CompanionModelPack.jyn.id] {
            XCTAssertTrue(frames.includes(id))
            XCTAssertFalse(live.includes(id))
        }
        let packs = CompanionModelPack.allCases
        XCTAssertEqual(Set(packs.map(\.directory)).count, packs.count)
        for pack in packs {
            XCTAssertTrue(CompanionGalleryFilter.all.includes(pack.id))
            XCTAssertEqual(live.includes(pack.id), pack.isLive2D)
            XCTAssertEqual(frames.includes(pack.id), pack.isFrames || pack.spriteRows != nil)
        }
    }

    func testPartialDownloadsStayWithinTheirPinnedArchives() throws {
        for pack in [CompanionModelPack.inori, .dsGirl] {
            let ranges = try XCTUnwrap(pack.exportRanges)
            var cursor = 0
            for part in ranges {
                XCTAssertGreaterThanOrEqual(part.bytes.lowerBound, cursor)
                XCTAssertEqual(part.sha256.count, 64)
                cursor = part.bytes.upperBound + 1
            }
            XCTAssertEqual(cursor, pack.download.bytes)
            XCTAssertEqual(pack.transferBytes, ranges.reduce(0) { $0 + $1.bytes.count })
            XCTAssertLessThan(pack.transferBytes, pack.download.bytes / 10)
        }
        XCTAssertEqual(CompanionModelPack.snowDancer.transferBytes, CompanionModelPack.snowDancer.download.bytes)
    }

    func testExportRetriesTimedOutRangeAndRejectsChangedContent() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ExportRangeFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        ExportRangeFixture.requests.withLock { $0 = 0 }
        let part = CompanionModelExportRange(bytes: 10...12,
            sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let url = URL(string: "https://fixture.example/model.zip")!
        let data = try await part.fetch(from: url, archiveSize: 64, session: session) { _ in }
        XCTAssertEqual(data, Data("abc".utf8))
        XCTAssertEqual(ExportRangeFixture.requests.withLock { $0 }, 2)
        do {
            _ = try await part.fetch(from: url, archiveSize: 64, session: session) { _ in }
            XCTFail("Accepted different bytes for the same range")
        } catch is LiveCharacterError {}
        XCTAssertEqual(ExportRangeFixture.requests.withLock { $0 }, 3)
    }

    @MainActor
    func testAudioMeterDoesNotInvalidateControlsOrRestartGesturesDuringPauses() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        let companion = DesktopCompanion(defaults: fixture.defaults, modelStore: .init(root: fixture.root))
        companion.update(.speaking, level: 0.75)
        var changes = 0
        let token = companion.objectWillChange.sink { changes += 1 }
        defer { token.cancel() }
        for i in 0..<120 { companion.update(.speaking, level: Double(i) / 120) }
        XCTAssertEqual(companion.level, 119.0 / 120)
        companion.update(.thinking)
        XCTAssertEqual(companion.level, 0)
        XCTAssertEqual(companion.phase, .speaking)
        companion.update(.speaking, level: 0.6)
        try await Task.sleep(for: .milliseconds(310))
        XCTAssertEqual(companion.phase, .speaking)
        XCTAssertEqual(changes, 0)
        companion.update(.thinking)
        try await fixture.wait { companion.phase == .thinking }
        XCTAssertEqual(changes, 1)
        companion.update(.speaking, level: 0.4)
        companion.update(.thinking)
        companion.update(.listening)
        XCTAssertEqual(companion.phase, .listening)
    }

    @MainActor
    func testPhysicsIsSavedPerModelAndZeroSurvivesRelaunch() throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        let model = DesktopCompanion(defaults: fixture.defaults)
        model.select(DesktopCompanion.arch)
        XCTAssertEqual(model.physicsStrength, 1)
        model.physicsStrength = 1.65
        let manifest = try XCTUnwrap(model.character?.url.path)
        model.select(manifest)
        XCTAssertEqual(model.physicsStrength, 1)
        model.physicsStrength = 3
        XCTAssertEqual(model.physicsStrength, 2)
        model.physicsStrength = .nan
        XCTAssertEqual(model.physicsStrength, 2)
        model.physicsStrength = 0

        let reopened = DesktopCompanion(defaults: fixture.defaults)
        reopened.loadPreview()
        XCTAssertEqual(reopened.physicsStrength, 0)
        reopened.select(DesktopCompanion.arch)
        XCTAssertEqual(reopened.physicsStrength, 1.65)
        reopened.physicsStrength = 1
        reopened.forget(manifest)
        XCTAssertTrue(fixture.defaults.dictionary(forKey: "companion.physics")?.isEmpty == true)
        XCTAssertEqual(DesktopCompanion(defaults: fixture.defaults).physicsStrength, 1)
    }

    @MainActor
    func testCompanionUsesSmallerDefaultsAndKeepsSeparateCustomHeights() async throws {
        let suite = "CompanionModelTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = CompanionModelStore(root: URL.temporaryDirectory.appending(path: suite))

        let cloud = DesktopCompanion(defaults: defaults, modelStore: store)
        XCTAssertEqual(cloud.height, 98)
        XCTAssertFalse(cloud.hasCustomHeight)
        cloud.height = 152

        defaults.set(DesktopCompanion.arch, forKey: "companion.selection")
        let live = DesktopCompanion(defaults: defaults, modelStore: store)
        XCTAssertEqual(live.height, 210)
        XCTAssertFalse(live.hasCustomHeight)
        live.height = 800
        XCTAssertEqual(live.height, 800)
        live.height = 801
        let reopened = DesktopCompanion(defaults: defaults, modelStore: store)
        XCTAssertEqual(reopened.height, 800)
        XCTAssertTrue(reopened.hasCustomHeight)
        defaults.set(CompanionModelPack.bird.id, forKey: "companion.selection")
        let bird = DesktopCompanion(defaults: defaults, modelStore: store)
        XCTAssertEqual(bird.height, 210)
        bird.height = 126
        XCTAssertEqual(DesktopCompanion(defaults: defaults, modelStore: store).height, 126)
        defaults.set(DesktopCompanion.arch, forKey: "companion.selection")
        XCTAssertEqual(DesktopCompanion(defaults: defaults, modelStore: store).height, 800)
        reopened.resetHeight()
        XCTAssertEqual(reopened.height, 210)
        XCTAssertNil(defaults.object(forKey: "companion.height.live"))

        reopened.select(DesktopCompanion.cloud)
        XCTAssertEqual(reopened.height, 152)
        reopened.height = 20
        XCTAssertEqual(reopened.height, DesktopCompanion.heightRange.lowerBound)
        reopened.resetHeight()
        XCTAssertEqual(reopened.height, 98)
        XCTAssertFalse(reopened.hasCustomHeight)
    }

    @MainActor
    func testFreshVisibilityIsOffAndExplicitPreferenceIsKept() async throws {
        let suite = "CompanionModelTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = CompanionModelStore(root: URL.temporaryDirectory.appending(path: suite))

        XCTAssertFalse(DesktopCompanion(defaults: defaults, modelStore: store).enabled)
        XCTAssertNil(defaults.object(forKey: "companion.enabled"))
        defaults.set(true, forKey: "companion.enabled")
        XCTAssertTrue(DesktopCompanion(defaults: defaults, modelStore: store).enabled)
        defaults.set(false, forKey: "companion.enabled")
        XCTAssertFalse(DesktopCompanion(defaults: defaults, modelStore: store).enabled)
    }

    func testIncompletePackIsRejectedAndRemovalLeavesOtherFilesAlone() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CompanionModelStore(root: root)
        try makeFixture(for: .radium, in: store)
        try makeFixture(for: .puer, in: store)
        XCTAssertTrue(store.isInstalled(.radium))
        XCTAssertTrue(store.isInstalled(.puer))

        let model = store.entryURL(.radium).deletingLastPathComponent()
        try FileManager.default.removeItem(at: model.appending(path: "texture.png"))
        XCTAssertFalse(store.isInstalled(.radium))
        try store.remove(.radium)
        XCTAssertFalse(FileManager.default.fileExists(atPath: model.path))
        XCTAssertTrue(store.isInstalled(.puer))
    }

    func testCorruptedArchiveCannotReplaceAnInstalledPack() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CompanionModelStore(root: root)
        try makeFixture(for: .radium, in: store)
        let corrupt = root.appending(path: "corrupt.zip")
        try Data(repeating: 0, count: CompanionModelPack.radium.download.bytes).write(to: corrupt)

        XCTAssertThrowsError(try store.install(.radium, file: corrupt))
        XCTAssertTrue(store.isInstalled(.radium))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".install-") })
    }

    private func writeAtlas(to file: URL, width: Int, height: Int) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    func testSpriteDimensionsAreValidatedPerPack() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "atlas.png")
        try writeAtlas(to: file, width: 2048, height: 2592)
        XCTAssertThrowsError(try CompanionSprite(pack: .bird, url: file))
        let sprite = try CompanionSprite(pack: .deepChan, url: file)
        let frame = try XCTUnwrap(sprite.frame(phase: .thinking, elapsed: 2.5, animated: true))
        XCTAssertEqual(frame.width, 256)
        XCTAssertEqual(frame.height, 288)
        let preview = await CompanionSprite.preview(at: file, pack: .deepChan)
        XCTAssertEqual(preview?.width, frame.width)
        XCTAssertEqual(preview?.height, frame.height)
    }

    @MainActor
    func testInstalledSpriteCanBeSelectedRestoredAndRemoved() async throws {
        let suite = "CompanionModelTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = URL.temporaryDirectory.appending(path: suite, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CompanionModelStore(root: root)
        try writeAtlas(to: store.entryURL(.bird), width: 1536, height: 1872)

        let companion = DesktopCompanion(defaults: defaults, modelStore: store)
        XCTAssertTrue(companion.installedModels.contains(.bird))
        XCTAssertEqual(companion.selection, DesktopCompanion.cloud)
        companion.select(CompanionModelPack.bird.id)
        XCTAssertEqual(companion.selection, CompanionModelPack.bird.id)
        XCTAssertNotNil(companion.sprite?.frame(phase: .happy, elapsed: 1.4, animated: true))
        XCTAssertTrue(companion.recent.isEmpty)

        let reopened = DesktopCompanion(defaults: defaults, modelStore: store)
        reopened.loadPreview()
        XCTAssertEqual(reopened.selection, CompanionModelPack.bird.id)
        XCTAssertEqual(reopened.sprite?.name, CompanionModelPack.bird.name)
        reopened.deleteModel(.bird)
        XCTAssertEqual(reopened.selection, DesktopCompanion.cloud)
        XCTAssertNil(reopened.sprite)
        XCTAssertFalse(store.isInstalled(.bird))
    }

    private func makeFixture(for pack: CompanionModelPack, in store: CompanionModelStore) throws {
        let manifest = store.entryURL(pack)
        let folder = manifest.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let json = #"{"Version":3,"FileReferences":{"Moc":"model.moc3","Textures":["texture.png"]}}"#
        try Data(json.utf8).write(to: manifest)
        try Data([0]).write(to: folder.appending(path: "model.moc3"))
        try Data([0]).write(to: folder.appending(path: "texture.png"))
    }
}

private final class ExportRangeFixture: URLProtocol, @unchecked Sendable {
    static let requests = OSAllocatedUnfairLock(initialState: 0)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let attempt = Self.requests.withLock { count in count += 1; return count }
        XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=10-12")
        if attempt == 1 {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: nil,
                                       headerFields: ["Content-Range": "bytes 10-12/64"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data((attempt == 2 ? "abc" : "xyz").utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
