import XCTest
#if canImport(NoikosSearchKit)
import NoikosSearchKit
#endif
@testable import NoikosDesktop

final class PortableStorageTests: XCTestCase {
    func testApplicationSupportUsesExistingLegacyRootInPlace() throws {
        let files = FileManager.default
        let base = files.temporaryDirectory.appending(path: UUID().uuidString)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }

        let fresh = DesktopPaths.applicationSupportRoot(in: base)
        XCTAssertTrue(fresh.lastPathComponent.hasPrefix("Noikos Desktop"))
        let legacy = base.appending(path: "SuperGem" + fresh.lastPathComponent.dropFirst("Noikos".count))
        let oldModel = legacy.appending(path: "Models/existing.gguf")
        try files.createDirectory(at: oldModel.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: oldModel)

        XCTAssertEqual(DesktopPaths.applicationSupportRoot(in: base).path, legacy.path)
        XCTAssertTrue(files.fileExists(atPath: oldModel.path))
        XCTAssertFalse(files.fileExists(atPath: fresh.path))
    }

    func testResolveRootFollowsPortablePrecedence() throws {
        let files = FileManager.default
        let base = files.temporaryDirectory.appending(path: "NoikosPortableTest-\(UUID().uuidString)", directoryHint: .isDirectory)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }

        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let fallback = base.appending(path: "Default", directoryHint: .isDirectory)
        let configured = base.appending(path: "Configured", directoryHint: .isDirectory)
        let appContainer = base.appending(path: "PortableDisk", directoryHint: .isDirectory)
        let appBundle = appContainer.appending(path: "Noikos Desktop.app", directoryHint: .isDirectory)
        let portableData = appContainer.appending(path: DesktopPaths.portableFolderName, directoryHint: .isDirectory)
        let legacyData = appContainer.appending(path: "SuperGemData", directoryHint: .isDirectory)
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

        // 3. Both portable folder names work, with the current name taking precedence.
        try files.createDirectory(at: legacyData, withIntermediateDirectories: true)
        XCTAssertEqual(
            DesktopPaths.resolveRoot(environment: [:], bundleURL: appBundle, defaults: defaults, defaultRoot: fallback).path,
            legacyData.resolvingSymlinksInPath().standardizedFileURL.path
        )
        try files.createDirectory(at: portableData, withIntermediateDirectories: true)
        XCTAssertEqual(
            DesktopPaths.resolveRoot(environment: [:], bundleURL: appBundle, defaults: defaults, defaultRoot: fallback).path,
            portableData.resolvingSymlinksInPath().standardizedFileURL.path
        )

        // 4. Environment variable NOIKOS_DATA_DIR overrides everything.
        XCTAssertEqual(
            DesktopPaths.resolveRoot(environment: [DesktopPaths.environmentKey: "relative", "SUPERGEM_DATA_DIR": envDir.path],
                                     bundleURL: appBundle, defaults: defaults, defaultRoot: fallback).path,
            envDir.standardizedFileURL.path
        )
        XCTAssertEqual(
            DesktopPaths.resolveRoot(environment: [DesktopPaths.environmentKey: envDir.path, "SUPERGEM_DATA_DIR": legacyData.path],
                                     bundleURL: appBundle, defaults: defaults, defaultRoot: fallback).path,
            envDir.standardizedFileURL.path
        )

        // Reset configured root restores default when portable dir is gone.
        try files.removeItem(at: portableData)
        try files.removeItem(at: legacyData)
        try DesktopPaths.setConfiguredRoot(nil, defaults: defaults)
        XCTAssertEqual(
            DesktopPaths.resolveRoot(environment: [:], bundleURL: appBundle, defaults: defaults, defaultRoot: fallback),
            fallback
        )
    }

    func testCleanOrphanedTemporaryFilesOnlyRemovesStaleAppEntries() throws {
        let files = FileManager.default
        let temp = files.temporaryDirectory.appending(path: "NoikosTempCleanup-\(UUID().uuidString)", directoryHint: .isDirectory)
        try files.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: temp) }

        let oldVoice = temp.appending(path: "noikos-voice-\(UUID().uuidString)", directoryHint: .isDirectory)
        let oldUSB = temp.appending(path: "Noikos-Kiwix-\(UUID().uuidString)", directoryHint: .isDirectory)
        let freshVoice = temp.appending(path: "noikos-voice-\(UUID().uuidString)", directoryHint: .isDirectory)
        let oldZip = temp.appending(path: "live2d-\(UUID().uuidString).zip")
        let oldSilero = temp.appending(path: "supergem-silero-\(UUID().uuidString).wav")
        let unrelated = temp.appending(path: "other-app.tmp")

        try files.createDirectory(at: oldVoice, withIntermediateDirectories: true)
        try files.createDirectory(at: oldUSB, withIntermediateDirectories: false)
        try Data([1]).write(to: oldUSB.appending(path: "request.json"))
        try files.createDirectory(at: freshVoice, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 512).write(to: oldVoice.appending(path: "a.wav"))
        try Data(repeating: 2, count: 256).write(to: freshVoice.appending(path: "b.wav"))
        try Data(repeating: 3, count: 1024).write(to: oldZip)
        try Data(repeating: 5, count: 64).write(to: oldSilero)
        try Data(repeating: 4, count: 128).write(to: unrelated)

        let staleDate = Date().addingTimeInterval(-7200)
        try files.setAttributes([.modificationDate: staleDate], ofItemAtPath: oldVoice.path)
        try files.setAttributes([.modificationDate: staleDate], ofItemAtPath: oldUSB.path)
        try files.setAttributes([.modificationDate: staleDate], ofItemAtPath: oldZip.path)
        try files.setAttributes([.modificationDate: staleDate], ofItemAtPath: oldSilero.path)
        try files.setAttributes([.modificationDate: staleDate], ofItemAtPath: unrelated.path)

        let reclaimed = StorageMaintenance.cleanOrphanedTemporaryFiles(in: temp, olderThan: 3600)
        XCTAssertEqual(reclaimed, 1601)
        XCTAssertFalse(files.fileExists(atPath: oldUSB.path))
        XCTAssertFalse(files.fileExists(atPath: oldVoice.path))
        XCTAssertFalse(files.fileExists(atPath: oldZip.path))
        XCTAssertFalse(files.fileExists(atPath: oldSilero.path))
        XCTAssertTrue(files.fileExists(atPath: freshVoice.path))
        XCTAssertTrue(files.fileExists(atPath: unrelated.path))
    }

    func testCleanupDoesNotClaimUnrelatedFilesWithSimilarNames() throws {
        let files = FileManager.default
        let temp = files.temporaryDirectory.appending(path: UUID().uuidString)
        try files.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: temp) }
        let untouched = ["Noikos-Kiwix-\(UUID().uuidString).wav", "Noikos-Kiwix-notes", "live2d-character.zip", "noikos-voice-recording", "noikos-search-export-notes",
                         "noikos-silero-\(UUID().uuidString).txt", "live2d-\(UUID().uuidString)"]
        for name in untouched {
            try Data([1]).write(to: temp.appending(path: name))
        }
        let directory = temp.appending(path: "live2d-\(UUID().uuidString).zip")
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        try Data([2]).write(to: directory.appending(path: "notes"))
        let old = Date(timeIntervalSinceNow: 7200)
        XCTAssertEqual(StorageMaintenance.cleanOrphanedTemporaryFiles(in: temp, now: old), 0)
        XCTAssertEqual(StorageMaintenance.cleanOrphanedTemporaryFiles(in: temp, olderThan: 0), 0)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: temp.path).count, untouched.count + 1)
    }

    func testScanAndCleanTemporaryDataReportAccurateSizes() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: "NoikosScan-\(UUID().uuidString)", directoryHint: .isDirectory)
        let temp = files.temporaryDirectory.appending(path: "NoikosScanTmp-\(UUID().uuidString)", directoryHint: .isDirectory)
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
        let search = root.appending(path: "Search", directoryHint: .isDirectory)
        for dir in [models, staging, kiwix, silero, search] {
            try files.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try Data(repeating: 0, count: 1200).write(to: search.appending(path: "noikos-search.sqlite3"))
        try Data(repeating: 0, count: 2000).write(to: models.appending(path: "m.gguf"))
        try Data(repeating: 0, count: 500).write(to: staging.appending(path: "half.partial"))
        try Data(repeating: 0, count: 1000).write(to: kiwix.appending(path: "wiki.zim"))
        try Data(repeating: 0, count: 300).write(to: kiwix.appending(path: "dl.part"))
        try Data(repeating: 0, count: 700).write(to: silero.appending(path: "v5_ru.pt"))
        try Data(repeating: 0, count: 200).write(to: temp.appending(path: "live2d-\(UUID().uuidString).zip"))

        let before = StorageMaintenance.scan(dataRoot: root, modelsDirectory: models,
                                             adapterDirectory: root.appending(path: "Adapters"), tempDirectory: temp)
        XCTAssertEqual(before.categories.first { $0.id == "models" }?.bytes, 2000)
        XCTAssertEqual(before.categories.first { $0.id == "kiwix" }?.bytes, 1000)
        XCTAssertEqual(before.categories.first { $0.id == "voices" }?.bytes, 700)
        XCTAssertEqual(before.categories.first { $0.id == "search" }?.bytes, 1200)
        XCTAssertEqual(before.temporaryBytes, 1000)

        let reclaimed = StorageMaintenance.cleanTemporaryData(
            dataRoot: root, modelsDirectory: models,
            cleanModelStaging: true, cleanKiwixPartial: true, tempDirectory: temp
        )
        XCTAssertEqual(reclaimed, 1000)
        let after = StorageMaintenance.scan(dataRoot: root, modelsDirectory: models,
                                            adapterDirectory: root.appending(path: "Adapters"), tempDirectory: temp)
        XCTAssertEqual(after.categories.first { $0.id == "search" }?.bytes, 1200)
        XCTAssertEqual(after.temporaryBytes, 0)
        XCTAssertEqual(after.categories.first { $0.id == "models" }?.bytes, 2000)
        XCTAssertEqual(after.categories.first { $0.id == "kiwix" }?.bytes, 1000)
    }

#if canImport(NoikosSearchKit)
    func testSubscriptionsStayInTheirOwnRootAndRestoreWithoutAutomaticDownloadsOrDeletions() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appending(path: suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let source = root.appending(path: "source")
        let destination = root.appending(path: "destination")
        let key = "noikosSearch.news"
        func local(_ folder: URL) -> String {
            NoikosSearchPreferences.key(key, database: folder.appending(path: "Search/noikos-search.sqlite3"))
        }
        let data = Data(#"{"feeds":[{"url":"https://example.org/rss","title":"News","enabled":true}],"interval":1,"retention":7}"#.utf8)
        defaults.set(data, forKey: local(source))
        let path = try PortableSettings.export(from: defaults, to: source)
        XCTAssertNil(defaults.data(forKey: local(destination)))
        try FileManager.default.copyItem(at: source, to: destination)
        XCTAssertFalse(try String(contentsOf: path, encoding: .utf8).contains(root.path))
        XCTAssertEqual(try PortableSettings.restore(into: defaults, from: destination), 1)
        XCTAssertEqual(defaults.data(forKey: local(source)), data)
        let copy = try XCTUnwrap(defaults.data(forKey: local(destination)))
        let config = try XCTUnwrap(JSONSerialization.jsonObject(with: copy) as? [String: Any])
        XCTAssertEqual(config["interval"] as? Int, 0)
        XCTAssertEqual(config["retention"] as? Int, 0)
        XCTAssertEqual((config["feeds"] as? [[String: Any]])?.first?["url"] as? String, "https://example.org/rss")
    }
#endif

    func testPortableSettingsRoundTripExcludesUnknownOrSecretKeys() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: "NoikosSettings-\(UUID().uuidString)", directoryHint: .isDirectory)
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
        src.set(5, forKey: "noikosSearch.capacityGB")
        src.set(50, forKey: "noikosSearch.batch")
        src.set(15, forKey: "local.idleMinutes")
        src.set("auto", forKey: "dialogue.recognitionLanguage")
        src.set(0.75, forKey: "companion.opacity")
        src.set(["/tmp/model-a", "/tmp/model-b"], forKey: "companion.recent")
        src.set(Data("facts-blob".utf8), forKey: "tools.facts")
        src.set("top-secret-token", forKey: "api.secret.key")

        let exported = try PortableSettings.export(from: src, to: root)
        XCTAssertTrue(files.fileExists(atPath: exported.path))
        let raw = try String(contentsOf: exported, encoding: .utf8)
        XCTAssertFalse(raw.contains("top-secret-token"))

        let count = try PortableSettings.restore(into: dst, from: root)
        XCTAssertEqual(count, 9)
        XCTAssertEqual(dst.integer(forKey: "noikosSearch.capacityGB"), 5)
        XCTAssertEqual(dst.integer(forKey: "noikosSearch.batch"), 50)
        XCTAssertEqual(dst.string(forKey: "desktopAppearance"), "dark")
        XCTAssertEqual(dst.string(forKey: "dialogue.recognitionLanguage"), "auto")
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
        XCTAssertEqual(PortableSettings.restoreIfFresh(into: fresh, from: root), 9)
        XCTAssertEqual(fresh.string(forKey: "desktopAppearance"), "dark")
        XCTAssertEqual(fresh.double(forKey: "companion.opacity"), 0.75, accuracy: 0.0001)
    }

    func testPortableAutosavePreservesFactsWhenExistingPreferencesSkipRestore() throws {
        try withPortableSettings { root, owner, other in
            let facts = try JSONEncoder().encode([PersonalFact(text: "Fact saved on the first Mac")])
            owner.set(facts, forKey: "tools.facts")
            try PortableSettings.export(from: owner, to: root)

            other.set("dark", forKey: "desktopAppearance")
            XCTAssertEqual(PortableSettings.restoreIfFresh(into: other, from: root), 0)
            XCTAssertNil(other.data(forKey: "tools.facts"))
            try PortableSettings.autosave(from: other, to: root)

            owner.removeObject(forKey: "tools.facts")
            try PortableSettings.restore(into: owner, from: root)
            XCTAssertEqual(owner.data(forKey: "tools.facts"), facts)
        }
    }

    func testPortableAutosaveCreatesSnapshotAndSavesChangesAfterRestore() throws {
        try withPortableSettings { root, owner, other in
            let initial = try JSONEncoder().encode([PersonalFact(text: "First fact")])
            owner.set(initial, forKey: "tools.facts")
            XCTAssertEqual(PortableSettings.restoreIfFresh(into: owner, from: root), 0)
            try PortableSettings.autosave(from: owner, to: root)

            XCTAssertEqual(PortableSettings.restoreIfFresh(into: other, from: root), 1)
            XCTAssertEqual(other.data(forKey: "tools.facts"), initial)
            let updated = try JSONEncoder().encode([PersonalFact(text: "Updated fact")])
            other.set(updated, forKey: "tools.facts")
            try PortableSettings.autosave(from: other, to: root)

            owner.removeObject(forKey: "tools.facts")
            try PortableSettings.restore(into: owner, from: root)
            XCTAssertEqual(owner.data(forKey: "tools.facts"), updated)
        }
    }

    func testPortableAutosaveDoesNotResurrectFactsRemovedAfterRestore() throws {
        try withPortableSettings { root, owner, other in
            let facts = try JSONEncoder().encode([PersonalFact(text: "Fact to delete")])
            owner.set(facts, forKey: "tools.facts")
            owner.set("dark", forKey: "desktopAppearance")
            try PortableSettings.export(from: owner, to: root)

            XCTAssertEqual(PortableSettings.restoreIfFresh(into: other, from: root), 2)
            XCTAssertEqual(other.data(forKey: "tools.facts"), facts)
            other.removeObject(forKey: "tools.facts")
            try PortableSettings.autosave(from: other, to: root)

            owner.removeObject(forKey: "tools.facts")
            XCTAssertEqual(try PortableSettings.restore(into: owner, from: root), 1)
            XCTAssertNil(owner.data(forKey: "tools.facts"))
        }
    }

    func testPortableAutosaveNeverOverwritesAnExternallyReplacedFile() throws {
        try withPortableSettings { root, owner, other in
            owner.set("dark", forKey: "desktopAppearance")
            let url = try PortableSettings.export(from: owner, to: root)
            other.set("light", forKey: "desktopAppearance")
            try PortableSettings.export(from: other, to: root)
            let replacement = try Data(contentsOf: url)
            try PortableSettings.autosave(from: owner, to: root)
            XCTAssertEqual(try Data(contentsOf: url), replacement)
        }
    }

    private func withPortableSettings(_ test: (URL, UserDefaults, UserDefaults) throws -> Void) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: "NoikosSettings-\(UUID().uuidString)")
        let ownerSuite = UUID().uuidString
        let otherSuite = UUID().uuidString
        let owner = try XCTUnwrap(UserDefaults(suiteName: ownerSuite))
        let other = try XCTUnwrap(UserDefaults(suiteName: otherSuite))
        defer {
            try? files.removeItem(at: root)
            owner.removePersistentDomain(forName: ownerSuite)
            other.removePersistentDomain(forName: otherSuite)
        }
        try test(root, owner, other)
    }

    func testMovedProjectPathsRestoreStorageSkillsAndPortableCompanionSettings() throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        let projects = home.appending(path: "Documents/HomeProjects")
        let original = projects.appending(path: "SuperGem")
        let moved = projects.appending(path: "Noikos")
        let formerDesktop = projects.appending(path: "SuperGemDesktop")
        let desktop = projects.appending(path: "NoikosDesktop")
        let oldSkills = formerDesktop.appending(path: "Skills")
        let skills = desktop.appending(path: "Skills")
        let oldCharacter = original.appending(path: "person/model3.json")
        let character = moved.appending(path: "person/model3.json")
        let settingsRoot = home.appending(path: "Portable")
        for folder in [oldSkills, oldCharacter.deletingLastPathComponent(), settingsRoot] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? files.removeItem(at: home) }
        try Data("{}".utf8).write(to: oldCharacter)

        let suite = UUID().uuidString
        let destination = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let portable = try XCTUnwrap(UserDefaults(suiteName: destination))
        defer {
            defaults.removePersistentDomain(forName: suite)
            portable.removePersistentDomain(forName: destination)
        }
        defaults.set(formerDesktop.path, forKey: DesktopPaths.configuredRootKey)
        defaults.set(original.path, forKey: ModelFolders.Role.models.rawValue)
        defaults.set(oldSkills.path, forKey: "supergem.skills.directory")
        defaults.set(["bundled-id"], forKey: "supergem.skills.disabled")
        defaults.set([oldSkills.path: ["custom-id"]], forKey: "supergem.skills.disabledByFolder")
        defaults.set(["custom-id"], forKey: "supergem.skills.selection.user." + oldSkills.path)
        defaults.set(["bundled-id"], forKey: "supergem.skills.selection.bundled")
        defaults.set(oldCharacter.path, forKey: "companion.selection")
        defaults.set([oldCharacter.path, character.path, "cloud"], forKey: "companion.recent")
        defaults.set(211.0, forKey: "companion.height.model." + oldCharacter.path)
        defaults.set([oldCharacter.path: 0.7], forKey: "companion.physics")
        defaults.set([oldCharacter.path: "reaction-dance"], forKey: "companion.repeatingActions")
        defaults.set(Data([1, 2, 3]), forKey: "folderModels." + original.path)
        _ = try PortableSettings.export(from: defaults, to: settingsRoot)

        try files.moveItem(at: formerDesktop, to: desktop)
        try files.moveItem(at: original, to: moved)
        DesktopPreferenceMigration.relocatePaths(in: defaults, home: home)
        XCTAssertEqual(DesktopPaths.configuredRoot(defaults: defaults)?.path, desktop.path)
        XCTAssertEqual(ModelFolders.saved(.models, in: defaults)?.path, moved.path)
        XCTAssertEqual(defaults.data(forKey: "folderModels." + moved.path), Data([1, 2, 3]))
        XCTAssertEqual(defaults.double(forKey: "companion.height.model." + character.path), 211.0)
        XCTAssertNotNil(defaults.dictionary(forKey: "companion.physics")?[character.path])
        XCTAssertNil(DesktopPaths.relocatedProjectPath(original.appending(path: "missing").path, home: home))
        XCTAssertNil(DesktopPaths.relocatedProjectPath(projects.appending(path: "SuperGemOther").path, home: home))

        let preferences = SkillPreferences(defaults: defaults, home: home)
        XCTAssertEqual(preferences.selectedDirectory?.path, skills.path)
        XCTAssertEqual(preferences.disabledIDs(in: skills), Set(["bundled-id", "custom-id"]))
        XCTAssertEqual(preferences.selection(in: .user, directory: skills), ["custom-id"])
        XCTAssertEqual(preferences.selection(in: .bundled, directory: skills), ["bundled-id"])
        preferences.saveSelection(nil, in: .user, directory: skills)
        XCTAssertEqual(SkillPreferences(defaults: defaults, home: home).selection(in: .user, directory: skills), [])

        XCTAssertEqual(try PortableSettings.restore(into: portable, from: settingsRoot, home: home), 3)
        XCTAssertEqual(portable.dictionary(forKey: "companion.repeatingActions") as? [String: String],
                       [character.path: "reaction-dance"])
        XCTAssertEqual(portable.string(forKey: "companion.selection"), character.path)
        XCTAssertEqual(portable.stringArray(forKey: "companion.recent"), [character.path, "cloud"])
    }

    @MainActor func testPreferenceRenamePreservesWindowAndMCPCredentialIdentity() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set("original main frame", forKey: "NSWindow Frame SuperGem Main")
        defaults.set("original settings frame", forKey: "NSWindow Frame SuperGem Settings")
        defaults.set("updated settings frame", forKey: "NSWindow Frame Noikos Settings")
        DesktopPreferenceMigration.migrateWindowFrames(in: defaults)
        XCTAssertEqual(defaults.string(forKey: "NSWindow Frame Noikos Main"), "original main frame")
        XCTAssertEqual(defaults.string(forKey: "NSWindow Frame Noikos Settings"), "updated settings frame")

        let server = DesktopMCPServer(credentialID: UUID(), name: "test-server",
                                      url: try XCTUnwrap(URL(string: "https://example.com/mcp")),
                                      enabled: true, hasToken: true)
        let record = try JSONEncoder().encode([server])
        defaults.set(record, forKey: "supergem.desktop.mcpServers.v1")
        let migrated = try XCTUnwrap(MCPManager(defaults: defaults).servers.first)
        XCTAssertEqual(migrated.id, server.id)
        XCTAssertEqual(migrated.secretAccount, server.secretAccount)
        XCTAssertTrue(migrated.hasToken)
        XCTAssertTrue(migrated.enabled)
        XCTAssertEqual(defaults.data(forKey: "noikos.desktop.mcpServers.v1"), record)
    }

    func testMovedProjectKeepsModelIdentityAndDocumentBookmark() throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        let projects = home.appending(path: "Documents/HomeProjects")
        let original = projects.appending(path: "SuperGemDesktop")
        let moved = projects.appending(path: "NoikosDesktop")
        try files.createDirectory(at: original, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: home) }

        let originalModel = original.appending(path: "model.gguf")
        let originalDocument = original.appending(path: "document.txt")
        try (Data("GGUF".utf8) + Data(repeating: 0, count: 32)).write(to: originalModel)
        try Data("notes".utf8).write(to: originalDocument)
        let model = try ReferencedGGUF(originalModel)
        let document = try ReadOnlyLibrary.bookmark(originalDocument, kind: .file).source
        try files.moveItem(at: original, to: moved)

        let restoredModel = model.restored(home: home)
        XCTAssertTrue(restoredModel.isAvailable)
        XCTAssertEqual(restoredModel.identity, model.identity)
        XCTAssertEqual(restoredModel.url.path, moved.appending(path: "model.gguf").path)
        let bookmark = try XCTUnwrap(document.bookmark)
        let resolved = try ReadOnlyLibrary.resolvedBookmark(bookmark, home: home)
        XCTAssertEqual(resolved.resolvingSymlinksInPath().standardizedFileURL.path,
                       moved.appending(path: "document.txt").standardizedFileURL.path)

        // A bookmark for an unrelated move must not start reading a replacement file.
        try files.moveItem(at: resolved, to: moved.appending(path: "elsewhere.txt"))
        try Data("replacement".utf8).write(to: moved.appending(path: "document.txt"))
        XCTAssertThrowsError(try ReadOnlyLibrary.resolvedBookmark(bookmark, home: home))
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
