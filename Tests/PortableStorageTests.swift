import XCTest
@testable import SuperGemDesktop

final class PortableStorageTests: XCTestCase {
    func testResolveRootFollowsPortablePrecedence() throws {
        let files = FileManager.default
        let base = files.temporaryDirectory.appending(path: "SuperGemPortableTest-\(UUID().uuidString)", directoryHint: .isDirectory)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }

        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let fallback = base.appending(path: "Default", directoryHint: .isDirectory)
        let configured = base.appending(path: "Configured", directoryHint: .isDirectory)
        let appContainer = base.appending(path: "PortableDisk", directoryHint: .isDirectory)
        let appBundle = appContainer.appending(path: "SuperGem Desktop.app", directoryHint: .isDirectory)
        let portableData = appContainer.appending(path: DesktopPaths.portableFolderName, directoryHint: .isDirectory)
        let envDir = base.appending(path: "EnvData", directoryHint: .isDirectory)

        for dir in [fallback, configured, appBundle, envDir] {
            try files.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        // 1. Default when nothing is configured.
        XCTAssertEqual(
            DesktopPaths.resolveRoot(environment: [:], bundleURL: appBundle, defaults: defaults, defaultRoot: fallback),
            fallback
        )

        // 2. Configured folder in UserDefaults takes precedence over default.
        try DesktopPaths.setConfiguredRoot(configured, defaults: defaults)
        XCTAssertEqual(
            DesktopPaths.resolveRoot(environment: [:], bundleURL: appBundle, defaults: defaults, defaultRoot: fallback).path,
            configured.resolvingSymlinksInPath().standardizedFileURL.path
        )

        // 3. Adjacent SuperGemData next to .app bundle overrides UserDefaults.
        try files.createDirectory(at: portableData, withIntermediateDirectories: true)
        XCTAssertEqual(
            DesktopPaths.resolveRoot(environment: [:], bundleURL: appBundle, defaults: defaults, defaultRoot: fallback).path,
            portableData.resolvingSymlinksInPath().standardizedFileURL.path
        )

        // 4. Environment variable SUPERGEM_DATA_DIR overrides everything.
        XCTAssertEqual(
            DesktopPaths.resolveRoot(environment: [DesktopPaths.environmentKey: envDir.path],
                                     bundleURL: appBundle, defaults: defaults, defaultRoot: fallback).path,
            envDir.standardizedFileURL.path
        )

        // Reset configured root restores default when portable dir is gone.
        try files.removeItem(at: portableData)
        try DesktopPaths.setConfiguredRoot(nil, defaults: defaults)
        XCTAssertEqual(
            DesktopPaths.resolveRoot(environment: [:], bundleURL: appBundle, defaults: defaults, defaultRoot: fallback),
            fallback
        )
    }

    func testCleanOrphanedTemporaryFilesOnlyRemovesStaleAppEntries() throws {
        let files = FileManager.default
        let temp = files.temporaryDirectory.appending(path: "SuperGemTempCleanup-\(UUID().uuidString)", directoryHint: .isDirectory)
        try files.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: temp) }

        let oldVoice = temp.appending(path: "supergem-voice-old", directoryHint: .isDirectory)
        let freshVoice = temp.appending(path: "supergem-voice-fresh", directoryHint: .isDirectory)
        let oldZip = temp.appending(path: "live2d-stale.zip")
        let unrelated = temp.appending(path: "other-app.tmp")

        try files.createDirectory(at: oldVoice, withIntermediateDirectories: true)
        try files.createDirectory(at: freshVoice, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 512).write(to: oldVoice.appending(path: "a.wav"))
        try Data(repeating: 2, count: 256).write(to: freshVoice.appending(path: "b.wav"))
        try Data(repeating: 3, count: 1024).write(to: oldZip)
        try Data(repeating: 4, count: 128).write(to: unrelated)

        let staleDate = Date().addingTimeInterval(-7200)
        try files.setAttributes([.modificationDate: staleDate], ofItemAtPath: oldVoice.path)
        try files.setAttributes([.modificationDate: staleDate], ofItemAtPath: oldZip.path)
        try files.setAttributes([.modificationDate: staleDate], ofItemAtPath: unrelated.path)

        let reclaimed = StorageMaintenance.cleanOrphanedTemporaryFiles(in: temp, olderThan: 3600)
        XCTAssertEqual(reclaimed, 1536)
        XCTAssertFalse(files.fileExists(atPath: oldVoice.path))
        XCTAssertFalse(files.fileExists(atPath: oldZip.path))
        XCTAssertTrue(files.fileExists(atPath: freshVoice.path))
        XCTAssertTrue(files.fileExists(atPath: unrelated.path))
    }

    func testScanAndCleanTemporaryDataReportAccurateSizes() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: "SuperGemScan-\(UUID().uuidString)", directoryHint: .isDirectory)
        let temp = files.temporaryDirectory.appending(path: "SuperGemScanTmp-\(UUID().uuidString)", directoryHint: .isDirectory)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        try files.createDirectory(at: temp, withIntermediateDirectories: true)
        defer {
            try? files.removeItem(at: root)
            try? files.removeItem(at: temp)
        }

        let models = root.appending(path: "Models", directoryHint: .isDirectory)
        let staging = models.appending(path: ".staging", directoryHint: .isDirectory)
        let kiwix = root.appending(path: "Kiwix", directoryHint: .isDirectory)
        let silero = root.appending(path: "Silero", directoryHint: .isDirectory)
        for dir in [models, staging, kiwix, silero] {
            try files.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try Data(repeating: 0, count: 2000).write(to: models.appending(path: "m.gguf"))
        try Data(repeating: 0, count: 500).write(to: staging.appending(path: "half.partial"))
        try Data(repeating: 0, count: 1000).write(to: kiwix.appending(path: "wiki.zim"))
        try Data(repeating: 0, count: 300).write(to: kiwix.appending(path: "dl.part"))
        try Data(repeating: 0, count: 700).write(to: silero.appending(path: "v5_ru.pt"))
        try Data(repeating: 0, count: 200).write(to: temp.appending(path: "live2d-x.zip"))

        let before = StorageMaintenance.scan(dataRoot: root, modelsDirectory: models,
                                             adapterDirectory: root.appending(path: "Adapters"), tempDirectory: temp)
        XCTAssertEqual(before.categories.first { $0.id == "models" }?.bytes, 2000)
        XCTAssertEqual(before.categories.first { $0.id == "kiwix" }?.bytes, 1000)
        XCTAssertEqual(before.categories.first { $0.id == "voices" }?.bytes, 700)
        XCTAssertEqual(before.temporaryBytes, 1000)

        let reclaimed = StorageMaintenance.cleanTemporaryData(
            dataRoot: root, modelsDirectory: models,
            cleanModelStaging: true, cleanKiwixPartial: true, tempDirectory: temp
        )
        XCTAssertEqual(reclaimed, 1000)
        let after = StorageMaintenance.scan(dataRoot: root, modelsDirectory: models,
                                            adapterDirectory: root.appending(path: "Adapters"), tempDirectory: temp)
        XCTAssertEqual(after.temporaryBytes, 0)
        XCTAssertEqual(after.categories.first { $0.id == "models" }?.bytes, 2000)
        XCTAssertEqual(after.categories.first { $0.id == "kiwix" }?.bytes, 1000)
    }

    func testPortableSettingsRoundTripExcludesUnknownOrSecretKeys() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: "SuperGemSettings-\(UUID().uuidString)", directoryHint: .isDirectory)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }

        let srcSuite = UUID().uuidString
        let dstSuite = UUID().uuidString
        let src = try XCTUnwrap(UserDefaults(suiteName: srcSuite))
        let dst = try XCTUnwrap(UserDefaults(suiteName: dstSuite))
        defer {
            src.removePersistentDomain(forName: srcSuite)
            dst.removePersistentDomain(forName: dstSuite)
        }

        src.set("dark", forKey: "desktopAppearance")
        src.set(true, forKey: "tools.web")
        src.set(15, forKey: "local.idleMinutes")
        src.set(0.75, forKey: "companion.opacity")
        src.set(["/tmp/model-a", "/tmp/model-b"], forKey: "companion.recent")
        src.set(Data("facts-blob".utf8), forKey: "tools.facts")
        src.set("top-secret-token", forKey: "api.secret.key")

        let exported = try PortableSettings.export(from: src, to: root)
        XCTAssertTrue(files.fileExists(atPath: exported.path))
        let raw = try String(contentsOf: exported, encoding: .utf8)
        XCTAssertFalse(raw.contains("top-secret-token"))

        let count = try PortableSettings.restore(into: dst, from: root)
        XCTAssertEqual(count, 6)
        XCTAssertEqual(dst.string(forKey: "desktopAppearance"), "dark")
        XCTAssertEqual(dst.bool(forKey: "tools.web"), true)
        XCTAssertEqual(dst.integer(forKey: "local.idleMinutes"), 15)
        XCTAssertEqual(dst.double(forKey: "companion.opacity"), 0.75, accuracy: 0.0001)
        XCTAssertEqual(dst.stringArray(forKey: "companion.recent"), ["/tmp/model-a", "/tmp/model-b"])
        XCTAssertEqual(dst.data(forKey: "tools.facts"), Data("facts-blob".utf8))
        XCTAssertNil(dst.string(forKey: "api.secret.key"))

        // restoreIfFresh must not overwrite existing user defaults.
        dst.set("light", forKey: "desktopAppearance")
        XCTAssertEqual(PortableSettings.restoreIfFresh(into: dst, from: root), 0)
        XCTAssertEqual(dst.string(forKey: "desktopAppearance"), "light")

        // restoreIfFresh hydrates a brand-new defaults domain from Settings.json.
        let freshSuite = UUID().uuidString
        let fresh = try XCTUnwrap(UserDefaults(suiteName: freshSuite))
        defer { fresh.removePersistentDomain(forName: freshSuite) }
        XCTAssertEqual(PortableSettings.restoreIfFresh(into: fresh, from: root), 6)
        XCTAssertEqual(fresh.string(forKey: "desktopAppearance"), "dark")
        XCTAssertEqual(fresh.double(forKey: "companion.opacity"), 0.75, accuracy: 0.0001)
    }

    @MainActor func testCleanOldAttachmentsRemovesExpiredJPEGsAndKeepsHistoryReadable() async throws {
        let files = FileManager.default
        let fixture = try ChatFixture()
        defer { fixture.close() }
        let root = fixture.root
        let folder = "Conversations/\(UUID().uuidString)"
        let convDir = root.appending(path: folder, directoryHint: .isDirectory)
        try files.createDirectory(at: convDir, withIntermediateDirectories: true)

        let oldAttachment = Attachment(name: "old.png", text: "Old OCR", jpeg: Data(repeating: 0xAA, count: 400))
        let newAttachment = Attachment(name: "new.png", text: "New OCR", jpeg: Data(repeating: 0xBB, count: 300))
        let snapshot = ChatSnapshot(
            items: [
                ChatItem(user: true, text: "Look", attachments: [oldAttachment, newAttachment]),
                ChatItem(user: false, text: "Done")
            ],
            contextStart: 0,
            currentScope: "test",
            memory: ContextMemory(),
            usage: 0,
            generating: false
        )
        let store = ChatStore(directory: convDir)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            store.save(snapshot, changedFrom: 0) { cont.resume(with: $0) }
        }

        let oldJPEG = convDir.appending(path: "\(oldAttachment.id.uuidString).jpeg")
        let oldDate = Date().addingTimeInterval(-40 * 86_400)
        try files.setAttributes([.modificationDate: oldDate], ofItemAtPath: oldJPEG.path)

        let measured = StorageMaintenance.oldAttachmentsSize(in: root, olderThanDays: 30)
        XCTAssertEqual(measured, 400)

        let session = fixture.session(ScriptedEngine([]), history: folder)
        XCTAssertNotNil(session.items.first?.attachments.first?.jpeg)
        let cleanup = try await session.cleanOldAttachments(in: root)
        XCTAssertEqual(cleanup.reclaimed, 400)
        XCTAssertFalse(cleanup.incomplete)
        XCTAssertNil(session.items.first?.attachments.first?.jpeg)
        try await session.changeMessage(try XCTUnwrap(session.items.last), to: "Edited")
        XCTAssertFalse(files.fileExists(atPath: oldJPEG.path))
        XCTAssertEqual(StorageMaintenance.oldAttachmentsSize(in: root, olderThanDays: 30), 0)

        let reloaded = try XCTUnwrap(try store.load())
        XCTAssertEqual(reloaded.items.last?.text, "Edited")
        let reloadedAttachments = reloaded.items[0].attachments
        XCTAssertEqual(reloadedAttachments.count, 2)
        XCTAssertNil(reloadedAttachments[0].jpeg)
        XCTAssertEqual(reloadedAttachments[0].text, "Old OCR")
        XCTAssertNotNil(reloadedAttachments[1].jpeg)
        XCTAssertEqual(reloadedAttachments[1].jpeg?.count, 300)
    }
}
