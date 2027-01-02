import Combine
import XCTest
@testable import NoikosDesktop

@MainActor
final class KiwixTransferTests: XCTestCase {
    func testReopeningThroughDirectoryAliasKeepsCurrentFileAndCleansOnlyAbandonedTransfers() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let parent = fixture.directory.appending(path: "real", directoryHint: .isDirectory)
        let directory = parent.appending(path: "archives", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let alias = fixture.directory.appending(path: "linked", directoryHint: .isDirectory)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: parent)
        let data = try Self.syntheticZIM()
        let temp = directory.appending(path: "kept.part")
        try data.write(to: temp)
        let handle = try FileHandle(forReadingFrom: temp)
        defer { try? handle.close() }
        let archive = fixture.transfer(phase: "verifying").download
        let transfer = PendingTransfer(download: KiwixDownload(
            book: archive.book, size: Int64(data.count), digest: try handle.sha256FromStart(), mirrors: archive.mirrors
        ), phase: "verifying")
        let abandoned = directory.appending(path: UUID().uuidString + ".part")
        let unrelated = directory.appending(path: UUID().uuidString + ".part", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: false)
        try data.write(to: abandoned)
        try data.write(to: directory.appending(path: transfer.id.uuidString + ".part"))
        try fixture.persist(transfer)
        let store = KiwixStore(directory: alias.appending(path: "archives", directoryHint: .isDirectory), defaults: fixture.defaults)
        try await waitForIdle(store)
        XCTAssertEqual(store.archives.map(\.id), [transfer.id])
        XCTAssertNil(store.error)
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
        XCTAssertEqual(try Data(contentsOf: temp), data)
        XCTAssertNil(fixture.defaults.data(forKey: "kiwix.transfer"))
    }

    func testCorruptStagedDownloadTriesNextMirror() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let transfer = fixture.transfer(phase: "verifying", mirrorCount: 2)
        let staged = fixture.directory.appending(path: transfer.id.uuidString + ".part")
        try Data("bad".utf8).write(to: staged)
        try fixture.persist(transfer)

        let store = fixture.open()
        var stagedFileExistedAtRetry: Bool?
        let observation = store.$status.sink { status in
            if status == "Другое зеркало" {
                stagedFileExistedAtRetry = FileManager.default.fileExists(atPath: staged.path)
            }
        }
        defer { observation.cancel() }
        try await waitForIdle(store)

        XCTAssertEqual(stagedFileExistedAtRetry, false)
        XCTAssertNotNil(store.error)
        XCTAssertTrue(store.archives.isEmpty)
        XCTAssertNil(fixture.defaults.data(forKey: "kiwix.transfer"))
    }

    func testPausedTransferIgnoresLateCallbackAndCanBeCancelled() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let transfer = fixture.transfer(phase: "paused")
        try fixture.persist(transfer)
        let store = fixture.open()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let stale = session.downloadTask(with: try XCTUnwrap(transfer.download.mirrors.first))
        stale.taskDescription = transfer.id.uuidString
        let failure = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled, userInfo: [
            NSURLSessionDownloadTaskResumeData: Data("stale token".utf8)
        ])

        store.urlSession(session, task: stale, didCompleteWithError: failure)

        XCTAssertTrue(store.canContinue)
        XCTAssertFalse(store.canResume)
        store.cancel(ifCurrent: transfer.id)
        XCTAssertFalse(store.busy)
        XCTAssertNil(fixture.defaults.data(forKey: "kiwix.transfer"))
        XCTAssertTrue(store.archives.isEmpty)
    }

    func testImportedTitleOnlyArchiveCanBeSearchedAfterReenablingAndReopening() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let source = fixture.directory.appending(path: "Synthetic.zim")
        let original = try Self.syntheticZIM()
        try original.write(to: source)

        let store = fixture.open()
        store.importArchive(source)
        try await waitForIdle(store)
        XCTAssertNil(store.error)
        let archive = try XCTUnwrap(store.archives.first)
        XCTAssertEqual(archive.title, "Synthetic Kiwix archive")
        XCTAssertFalse(archive.indexed)
        XCTAssertEqual(try Data(contentsOf: source), original)
        let firstResult = try await store.search("zsig")
        XCTAssertEqual(firstResult.results.map(\.title), ["ZSIG"])

        store.setEnabled(false, for: archive.id)
        let reopened = fixture.open()
        XCTAssertEqual(reopened.enabledCount, 0)
        do {
            _ = try await reopened.search("zsig")
            XCTFail("A disabled archive was searched")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Включите справочник в разделе Kiwix.")
        }

        reopened.setEnabled(true, for: archive.id)
        let result = try await fixture.open().search("zsig")
        XCTAssertEqual(result.results.map(\.archive), ["Synthetic Kiwix archive"])
        XCTAssertTrue(try XCTUnwrap(result.results.first).text.contains("Zircon Signal is a fictional experiment"))
    }

    func testLegacyArchivesMigrateByDirectoryAndSurviveCopyToFreshDefaults() async throws {
        let original = try Fixture()
        defer { original.close() }
        let other = try Fixture()
        defer { other.close() }
        let bytes = try Self.syntheticZIM()
        let local = KiwixArchive(id: UUID(), book: nil, title: "Local title", size: Int64(bytes.count),
                                 indexed: false, enabled: false)
        let separate = KiwixArchive(id: UUID(), book: nil, title: "Other root", size: Int64(bytes.count),
                                    indexed: false, enabled: true)
        let truncated = KiwixArchive(id: UUID(), book: nil, title: "Truncated file", size: Int64(bytes.count),
                                     indexed: false, enabled: true)
        let symlink = KiwixArchive(id: UUID(), book: nil, title: "Symlink", size: Int64(bytes.count),
                                   indexed: false, enabled: true)
        try bytes.write(to: original.archiveURL(local.id))
        try bytes.write(to: other.archiveURL(separate.id))
        try bytes.prefix(12).write(to: original.archiveURL(truncated.id))
        try FileManager.default.createSymbolicLink(at: original.archiveURL(symlink.id), withDestinationURL: other.archiveURL(separate.id))
        original.defaults.set(try JSONEncoder().encode([local, separate, truncated, symlink]), forKey: "kiwix.archives")

        let store = original.open()
        XCTAssertNil(store.error)
        XCTAssertEqual(store.archives.map(\.id), [local.id])
        let otherStore = KiwixStore(directory: other.directory, defaults: original.defaults)
        XCTAssertNil(otherStore.error)
        XCTAssertEqual(otherStore.archives.map(\.id), [separate.id])

        let copied = other.directory.appending(path: "Kiwix", directoryHint: .isDirectory)
        try FileManager.default.copyItem(at: original.directory, to: copied)
        let reopened = KiwixStore(directory: copied, defaults: other.defaults)
        XCTAssertNil(other.defaults.data(forKey: "kiwix.archives"))
        let archive = try XCTUnwrap(reopened.archives.first)
        XCTAssertEqual(reopened.archives.count, 1)
        XCTAssertEqual(archive.id, local.id)
        XCTAssertEqual(archive.title, local.title)
        XCTAssertFalse(archive.enabled)
        reopened.setEnabled(true, for: archive.id)
        let enabled = KiwixStore(directory: copied, defaults: other.defaults)
        let result = try await enabled.search("zsig")
        XCTAssertEqual(result.results.map(\.archive), [local.title])
        enabled.remove(archive)
        XCTAssertNil(enabled.error)
        XCTAssertTrue(KiwixStore(directory: copied, defaults: other.defaults).archives.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copied.appending(path: archive.id.uuidString + ".zim").path))
        XCTAssertEqual(try Data(contentsOf: original.archiveURL(local.id)), bytes)
        XCTAssertEqual(try Data(contentsOf: other.archiveURL(separate.id)), bytes)
    }

    func testVerifiedUpdatePersistsReplacementAndKeepsEnabledPreference() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let clean = try Fixture()
        defer { clean.close() }
        let bytes = try Self.syntheticZIM()
        let book = fixture.transfer(phase: "verifying").download.book
        let oldBook = KiwixBook(title: book.title, summary: "", name: book.name, flavour: book.flavour, language: book.language,
                                category: book.category, date: "2025-12", indexed: false, size: Int64(bytes.count),
                                metalink: fixture.directory.appending(path: "old.zim.meta4"))
        let old = KiwixArchive(id: UUID(), book: oldBook, title: oldBook.label, size: Int64(bytes.count), indexed: false, enabled: false)
        try bytes.write(to: fixture.archiveURL(old.id))
        fixture.defaults.set(try JSONEncoder().encode([old]), forKey: "kiwix.archives")
        let file = try FileHandle(forReadingFrom: fixture.archiveURL(old.id))
        defer { try? file.close() }
        let transfer = PendingTransfer(download: KiwixDownload(
            book: book, size: Int64(bytes.count), digest: try file.sha256FromStart(), mirrors: [book.metalink]
        ), phase: "verifying")
        try bytes.write(to: fixture.directory.appending(path: transfer.id.uuidString + ".part"))
        try fixture.persist(transfer)

        let store = fixture.open()
        try await waitForIdle(store)
        XCTAssertNil(store.error)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.archiveURL(old.id).path))
        XCTAssertEqual(try Data(contentsOf: fixture.archiveURL(transfer.id)), bytes)
        XCTAssertNil(fixture.defaults.data(forKey: "kiwix.transfer"))

        let reopened = KiwixStore(directory: fixture.directory, defaults: clean.defaults)
        XCTAssertEqual(reopened.archives.map(\.id), [transfer.id])
        XCTAssertEqual(reopened.archives.first?.book, book)
        XCTAssertEqual(reopened.archives.first?.enabled, false)
    }

#if canImport(NoikosSearchKit)
    func testNoikosSearchCombinesEnabledKiwixWithSavedPagesInAutomaticChat() async throws {
        let bytes = try Self.syntheticZIM()
        let archive = KiwixArchive(id: UUID(), book: nil, title: "Test ZIM",
                                   size: Int64(bytes.count), indexed: false, enabled: true)
        let fixture = try ChatFixture(kiwixArchives: [archive])
        defer { fixture.close() }
        try bytes.write(to: fixture.root.appending(path: "Kiwix").appending(path: archive.id.uuidString + ".zim"))
        try await fixture.withModel()
        fixture.hub.webEnabled = true
        fixture.hub.webSearchProvider = .noikos
        var pages: [String] = []
        for number in 1...5 {
            let url = "https://fixture.example/page-\(number)"
            _ = try await PublicTools.localSearch(fixture.hub.searchDatabase, request: [
                "op": "add", "url": url, "title": "ZSIG note \(number)", "text": "ZSIG entry \(number)."
            ])
            pages.append(url)
        }

        for (number, pinned, enabled) in [(0, false, true), (1, true, true), (2, false, false)] {
            let combined = enabled && !pinned
            fixture.hub.kiwix.setEnabled(enabled, for: archive.id)
            let engine = ScriptedEngine([
                { _, _ in Reply(text: "", calls: [.init(name: "web_search", arguments: ["query": "zsig"])]) },
                { turns, _ in
                    let evidence = try XCTUnwrap(turns.last { $0.role == "tool" }?.text)
                    XCTAssertTrue(evidence.contains("ZSIG note"))
                    XCTAssertEqual(evidence.contains("Статья: ZSIG"), combined)
                    XCTAssertEqual(evidence.contains("Zircon Signal is a fictional experiment"), combined)
                    return Reply(text: "Готово.")
                }
            ])
            let chat = fixture.session(engine, history: "chat-\(number)")
            chat.selectedGroup = pinned ? .web : nil
            chat.draft = "Найди сведения о ZSIG"
            chat.send()
            try await fixture.wait { !chat.busy }
            let answer = try XCTUnwrap(chat.items.last)
            XCTAssertEqual(Set(answer.sources.map { $0.url.absoluteString }), Set(pages))
            XCTAssertEqual(answer.references.map(\.archive), combined ? ["Test ZIM"] : [])
            XCTAssertEqual(answer.activities.first?.search?.articles.map(\.title), combined ? ["ZSIG"] : [])
        }
    }
#endif

    func testAddingArchiveToAnOpenChatEnablesOfflineVoiceSearchAndRemovingItClearsSelection() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        try await fixture.withModel()
        let archive = fixture.hub.kiwix
        let chat = fixture.session(ScriptedEngine([
            { _, tools in
                XCTAssertEqual(tools.map(\.name), ["kiwix_search"])
                return Reply(text: "", calls: [.init(name: "kiwix_search", arguments: ["query": "zsig"])])
            },
            { messages, _ in
                let evidence = try XCTUnwrap(messages.last { $0.role == "tool" })
                XCTAssertTrue(evidence.text.contains("Zircon Signal is a fictional experiment"))
                return Reply(text: "Zircon Signal.")
            }
        ]))
        defer { chat.stop() }
        XCTAssertFalse(chat.availableTools.contains(where: ToolGroup.kiwix.includes))
        let source = fixture.root.appending(path: "Example.zim")
        try Self.syntheticZIM().write(to: source)
        archive.importArchive(source)
        try await waitForIdle(archive)
        let item = try XCTUnwrap(archive.archives.first)
        XCTAssertTrue(chat.availableTools.contains(where: ToolGroup.kiwix.includes))
        chat.send(spokenText: "Что такое ZSIG?", fastVoice: true, voiceSources: VoiceSources())
        try await fixture.wait { !chat.busy || chat.approval != nil }
        XCTAssertNil(chat.approval)
        XCTAssertEqual(chat.items.last?.text, "Zircon Signal.")
        XCTAssertEqual(chat.items.last?.references.first?.title, "ZSIG")
        chat.selectedGroup = .kiwix
        archive.remove(item)
        try await fixture.wait { chat.selectedGroup == nil }
        XCTAssertFalse(chat.availableTools.contains(where: ToolGroup.kiwix.includes))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testUSBPreviewDoesNotTransferAndRepeatedSyncDeduplicatesByContent() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let source = fixture.directory.appending(path: "Example.zim")
        let data = try Self.syntheticZIM()
        try data.write(to: source)
        let size = Int64(data.count)
        let sha = try await KiwixUSB.digest(source, size: size)
        let archive = KiwixArchive(id: UUID(), book: nil, title: "Test", size: size, indexed: false, enabled: false)
        let entry = KiwixUSB.Entry(archive: archive, sha256: sha)
        let phone = Phone(entries: [entry, .init(archive: .init(id: UUID(), book: nil, title: "Copy", size: size,
                                                               indexed: false, enabled: true), sha256: sha)], content: data)
        let store = fixture.open()
        store.compareUSB(phone: phone)
        try await waitForIdle(store)
        XCTAssertEqual(store.usbPlan?.count, 1)
        XCTAssertEqual(store.usbPlan?.downloadBytes, size)
        XCTAssertTrue(store.archives.isEmpty)
        let previewCopies = await phone.copies
        XCTAssertEqual(previewCopies, 0)
        store.dismissUSBPlan()
        store.confirmUSB()
        XCTAssertFalse(store.busy)
        store.compareUSB(phone: phone)
        try await waitForIdle(store)
        store.confirmUSB()
        try await waitForIdle(store)
        XCTAssertNil(store.usbError)
        let local = try XCTUnwrap(fixture.open().archives.first)
        XCTAssertNotEqual(local.id, archive.id)
        XCTAssertFalse(local.enabled)
        XCTAssertEqual(try Data(contentsOf: fixture.archiveURL(local.id)), data)
        store.setEnabled(true, for: local.id)
        let result = try await store.search("zsig")
        XCTAssertEqual(result.results.map(\.title), ["ZSIG"])
        store.compareUSB(phone: phone)
        try await waitForIdle(store)
        XCTAssertNil(store.usbPlan)
        XCTAssertNil(store.usbError)
        XCTAssertEqual(store.enabledCount, 1)
        let copies = await phone.copies
        XCTAssertEqual(copies, 1)

        let empty = Phone(entries: [], content: Data())
        store.compareUSB(phone: empty)
        try await waitForIdle(store)
        XCTAssertEqual(store.usbPlan?.uploads.map(\.sha256), [sha])
        store.confirmUSB()
        try await waitForIdle(store)
        XCTAssertNil(store.usbError)
        let uploaded = await empty.content
        XCTAssertEqual(uploaded, data)
    }

    func testUSBOneClickCopiesBothDirectionsFromOneManifest() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let source = fixture.directory.appending(path: "Example.zim")
        let local = try Self.syntheticZIM()
        try local.write(to: source)
        let store = fixture.open()
        store.importArchive(source)
        try await waitForIdle(store)
        let original = try XCTUnwrap(store.archives.first)

        // The ZIM header UUID can vary independently of the archive contents.
        var remote = local
        remote[8] ^= 0xff
        try remote.write(to: source)
        let archive = KiwixArchive(id: UUID(), book: nil, title: "Phone", size: Int64(remote.count),
                                   indexed: false, enabled: false)
        let sha = try await KiwixUSB.digest(source, size: archive.size)
        let phone = Phone(entries: [.init(archive: archive, sha256: sha)], content: remote)
        var reports = [String]()

        let summary = try await store.syncUSB(phone: phone) { reports.append($0) }

        let manifests = await phone.manifests
        let sent = await phone.content
        XCTAssertEqual(manifests, 1)
        XCTAssertEqual(sent, local)
        XCTAssertTrue(summary.contains("На Mac · 1 шт."))
        XCTAssertTrue(summary.contains("На iPhone · 1 шт."))
        XCTAssertTrue(reports.contains { $0.hasPrefix("На Mac · 1 из 2") })
        XCTAssertTrue(reports.contains { $0.hasPrefix("На iPhone · 2 из 2") })
        XCTAssertNil(store.usbPlan)
        XCTAssertFalse(store.busy)
        let added = try XCTUnwrap(fixture.open().archives.first { $0.id != original.id })
        XCTAssertEqual(try Data(contentsOf: fixture.archiveURL(added.id)), remote)
    }

    func testUSBOneClickCancelCleansDownloadAndRejectsConcurrentSync() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let data = try Self.syntheticZIM()
        let archive = KiwixArchive(id: UUID(), book: nil, title: "Phone", size: Int64(data.count),
                                   indexed: false, enabled: true)
        let entry = KiwixUSB.Entry(archive: archive, sha256: String(repeating: "a", count: 64))
        let phone = Phone(entries: [entry], content: data, pauseCopy: true)
        let store = fixture.open()
        let sync = Task { try await store.syncUSB(phone: phone) { _ in } }
        defer { sync.cancel() }
        try await waitForCopy(phone)
        XCTAssertTrue(store.canCancel)
        do {
            _ = try await store.syncUSB(phone: phone) { _ in }
            XCTFail("Started a second USB synchronization")
        } catch let error as NoikosError {
            XCTAssertTrue(error.localizedDescription.contains("текущей операции Kiwix"))
        }

        sync.cancel()
        do {
            _ = try await sync.value
            XCTFail("A cancelled download succeeded")
        } catch is CancellationError {}
        XCTAssertFalse(store.busy)
        XCTAssertNil(store.usbError)
        XCTAssertTrue(store.archives.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path).isEmpty)
        let manifests = await phone.manifests
        XCTAssertEqual(manifests, 1)
    }

    func testUSBOneClickCancelFromStoreStopsUpload() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let source = fixture.directory.appending(path: "Example.zim")
        try Self.syntheticZIM().write(to: source)
        let store = fixture.open()
        store.importArchive(source)
        try await waitForIdle(store)
        let phone = Phone(entries: [], content: Data(), pauseCopy: true)
        let sync = Task { try await store.syncUSB(phone: phone) { _ in } }
        defer { sync.cancel() }
        try await waitForCopy(phone)

        store.cancel()
        do {
            _ = try await sync.value
            XCTFail("A cancelled upload succeeded")
        } catch is CancellationError {}
        XCTAssertFalse(store.busy)
        XCTAssertNil(store.usbError)
        XCTAssertTrue(store.usbMessage?.contains("iPhone может закончить проверку") == true)
        XCTAssertEqual(store.archives.count, 1)
        let entries = await phone.entries
        XCTAssertTrue(entries.isEmpty)
    }

    func testUSBDoesNotSendMacArchiveReplacedAfterPreview() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let source = fixture.directory.appending(path: "Example.zim")
        let data = try Self.syntheticZIM()
        try data.write(to: source)
        let store = fixture.open()
        store.importArchive(source)
        try await waitForIdle(store)
        let archive = try XCTUnwrap(store.archives.first)
        let phone = Phone(entries: [], content: Data())

        store.compareUSB(phone: phone)
        try await waitForIdle(store)
        XCTAssertEqual(store.usbPlan?.uploads.map(\.archive.id), [archive.id])

        let installed = fixture.archiveURL(archive.id)
        var replacement = data
        replacement[replacement.startIndex + 8] ^= 0xff
        try replacement.write(to: installed, options: .atomic)
        store.confirmUSB()
        try await waitForIdle(store)

        let copies = await phone.copies
        XCTAssertEqual(copies, 0)
        XCTAssertNotNil(store.usbError)
        XCTAssertEqual(store.archives.map(\.id), [archive.id])
        XCTAssertEqual(try Data(contentsOf: installed), replacement)
    }

    func testUSBRejectsCorruptCopyAndInsufficientSpace() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let data = try Self.syntheticZIM()
        let archive = KiwixArchive(id: UUID(), book: nil, title: "Test", size: Int64(data.count), indexed: false, enabled: true)
        let entry = KiwixUSB.Entry(archive: archive, sha256: String(repeating: "a", count: 64))
        let phone = Phone(entries: [entry], content: data)
        let store = fixture.open()
        store.compareUSB(phone: phone)
        try await waitForIdle(store)
        store.confirmUSB()
        try await waitForIdle(store)
        XCTAssertNotNil(store.usbError)
        XCTAssertTrue(store.archives.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path).isEmpty)
        XCTAssertThrowsError(try KiwixUSB.Plan(phone: phone, mac: [entry], remote: .init(id: UUID(), entries: [], availableBytes: 0), sources: [:]))
    }

    func testUSBIgnoresWiFiSimulatorsAndAmbiguousDevices() throws {
        let id = UUID()
        func record(_ transport: String, _ reality: String = "physical", paired: Bool = true) -> [String: Any] {
            ["identifier": id.uuidString,
             "hardwareProperties": ["deviceType": "iPhone", "reality": reality],
             "connectionProperties": ["pairingState": paired ? "paired" : "unpaired", "transportType": transport]]
        }
        func list(_ devices: [[String: Any]]) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["result": ["devices": devices]])
        }
        let ignored = [record("localNetwork"), record("wired", "simulated"), record("wired", paired: false)]
        XCTAssertThrowsError(try KiwixCable.wiredPhone(list(ignored)))
        XCTAssertEqual(try KiwixCable.wiredPhone(list(ignored + [record("wired")])), id)
        XCTAssertThrowsError(try KiwixCable.wiredPhone(list([record("wired"), record("wired")])))
    }

    func testUSBOnlySelectsOneAccessibleDeveloperBuildOfNoikos() throws {
        func data(_ apps: [[String: Any]]) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["result": ["apps": apps]])
        }
        let app: [String: Any] = ["name": "Noikos", "builtByDeveloper": true, "containerAccessible": true,
                                   "bundleIdentifier": "com.example.personal"]
        let hidden = app.merging(["containerAccessible": false]) { _, new in new }
        let other = app.merging(["name": "Other"]) { _, new in new }
        XCTAssertEqual(try KiwixCable.noikosID(data([hidden, other, app])), "com.example.personal")
        XCTAssertThrowsError(try KiwixCable.noikosID(data([other, hidden])))
        XCTAssertThrowsError(try KiwixCable.noikosID(data([app, app])))
    }

    private actor Phone: KiwixUSBTransport {
        var entries: [KiwixUSB.Entry]
        var content: Data
        private let pauseCopy: Bool
        var copies = 0
        var manifests = 0

        init(entries: [KiwixUSB.Entry], content: Data, pauseCopy: Bool = false) {
            self.entries = entries
            self.content = content
            self.pauseCopy = pauseCopy
        }

        func manifest() -> KiwixUSB.Reply {
            manifests += 1
            return .init(id: UUID(), entries: entries, availableBytes: .max)
        }

        func receive(_ entry: KiwixUSB.Entry, to url: URL) async throws {
            copies += 1
            try content.write(to: url)
            if pauseCopy { try await Task.sleep(for: .seconds(10)) }
        }

        func send(_ entry: KiwixUSB.Entry, from url: URL) async throws {
            copies += 1
            if pauseCopy { try await Task.sleep(for: .seconds(10)) }
            content = try Data(contentsOf: url)
            entries.append(entry)
        }
    }

    private func waitForCopy(_ phone: Phone) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        while await phone.copies == 0 {
            guard ContinuousClock.now < deadline else { throw NoikosError("Kiwix did not begin copying") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func waitForIdle(_ store: KiwixStore) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        while store.busy {
            guard ContinuousClock.now < deadline else { throw NoikosError("Kiwix transfer timed out (\(store.status))") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private struct PendingTransfer: Encodable {
        let id = UUID()
        let download: KiwixDownload
        let mirror = 0
        let phase: String
    }

    @MainActor
    private struct Fixture {
        let suite = "KiwixTransferTests." + UUID().uuidString
        let directory: URL
        let defaults: UserDefaults

        init() throws {
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            directory = FileManager.default.temporaryDirectory.appending(path: suite, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }

        func open() -> KiwixStore { KiwixStore(directory: directory, defaults: defaults) }

        func archiveURL(_ id: UUID) -> URL { directory.appending(path: id.uuidString + ".zim") }

        func transfer(phase: String, mirrorCount: Int = 1) -> PendingTransfer {
            // The nonexistent file URLs keep fallback attempts local.
            let mirrors = (0..<mirrorCount).map { directory.appending(path: "mirror-\($0).zim") }
            let book = KiwixBook(title: "Synthetic", summary: "", name: "synthetic", flavour: "", language: "eng",
                                 category: "", date: "2026-01", indexed: false, size: 3,
                                 metalink: directory.appending(path: "synthetic.zim.meta4"))
            let download = KiwixDownload(book: book, size: 3, digest: String(repeating: "0", count: 64), mirrors: mirrors)
            return PendingTransfer(download: download, phase: phase)
        }

        func persist(_ transfer: PendingTransfer) throws {
            defaults.set(try JSONEncoder().encode(transfer), forKey: "kiwix.transfer")
        }

        func close() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private static func syntheticZIM() throws -> Data {
        let packed = try XCTUnwrap(Data(base64Encoded: packedZIM, options: .ignoreUnknownCharacters))
        return try (packed as NSData).decompressed(using: .zlib) as Data
    }

    // libzim Creator with configIndexing(false, "eng"), Title metadata and one
    // FRONT_ARTICLE named ZSIG (text/plain), then compressed with NSData .zlib.
    private static let packedZIM = """
    7dy/axRBFAfwN3eXHySXH4ZAsJq18BcSL2ehkh9YpAhBg4EIhoC642bubnRv9tydSy5BSJqIllql
    sRDBysLKOv4BSsqAIEkvaKNd0NnNxkTQCIKo8P3A29l5b97ebXVb7M3M+ESumbK0ce+sc+xt68Ou
    F+H1/Orh+SYiytjofUCJL6nhdD5J3+cvpXlRq/nKE0YFuhB4Rpr+yIRSVE81RE0J/fP6oqr6KjJK
    l8nIhinUfKH0vtMhryLCSJqRuin1nycAAAD4fazbHo7buGlD25ha0KYijfKci2peNRwRehU1J2dU
    6AXamVJlLXxHRY5wSsqLf8btVDZqMlRVqY1TCkInKJV8paUTybj59N5v+EiR5e1H5JeJum10dUwn
    DwXOmC+iKKfvuqPq49L40uorc+1GVFhhjPI5ambxc4h9GGG5nmaWTb51lnI99pCJq7m9zM6RUda2
    ZH9wswAAAAAAAAAAAAAAAAAAAPAnMOJ9vI+O8m3+nr/jb/hz/oQ/4iu8zm/xq3ycD//qCgAAAAAA
    AAAAAAAAAAAAAP8xty23GKkyY1Qk5rY3zeybdbcN1IJIaK8ShGmqNUObtqtIWbejiTYYsRbhhYFe
    qLptdk7EcjNT42NuPkvrbK9m29bTCm+ntTnh12VUFTWjjC8HB4aMCMvSTApTGSy6HW205gtdrouy
    lLrstjfT2m2lZ5PFbqedzQojSnXfjxvc5DYY8U2+SV18m3844G4BAAAAAAAAAAAAAAAAAADgH+G2
    Z4iNFnbfLUhyjPg6X6dDyf//tw7uBwAAAAAAAAAAAAAAAAAAgL/BbW2JtyUgYhm3s2NvUwKbYO7O
    kgzR6O5yZiN9O4DiPQfi4sRu0Z7TaFDXRtr27L5C7Eq8xUBygendC8Xhq8goXS4kOxBcDmdlKGcL
    c8Wk5dvCWLKg0BA1JTTR8v2d7ON0fJmOr9PxczpS684QpOPJwgXx9M7WuTMrz3pPHPkkvwI=
    """
}
