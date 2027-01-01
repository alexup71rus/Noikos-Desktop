import Foundation
import CryptoKit
#if canImport(NoikosSearchKit)
import NoikosSearchKit
#endif

enum StorageMaintenance {
    struct CategoryUsage: Identifiable, Sendable {
        let id: String
        let title: String
        let bytes: Int64
    }

    struct Summary: Sendable {
        let categories: [CategoryUsage]
        let temporaryBytes: Int64
        var oldAttachmentsBytes: Int64 = 0

        var totalBytes: Int64 {
            categories.reduce(0) { $0 + $1.bytes } + temporaryBytes
        }
    }

    static let defaultAttachmentRetentionDays = 30

    private static let tempPrefixes = [
        "Noikos-Kiwix-", "noikos-search-export-", "noikos-voice-", "noikos-silero-", "noikos-gigaam-", "supergem-voice-", "supergem-silero-", "live2d-"
    ]

    // TemporaryDirectory is shared with other apps on macOS. Match both
    // the generational UUID and the type produced by our writers.
    private static func ownsTemporaryItem(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        guard let prefix = tempPrefixes.first(where: { name.hasPrefix($0) }),
              let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey]),
              values.isSymbolicLink == false else { return false }
        let suffix = name.dropFirst(prefix.count)
        if values.isDirectory == true {
            return prefix != "live2d-" && UUID(uuidString: String(suffix)) != nil
        }
        let ext = prefix == "live2d-" ? ".zip" : ".wav"
        return values.isRegularFile == true && prefix != "noikos-search-export-" && prefix != "Noikos-Kiwix-" && prefix != "noikos-gigaam-" &&
            suffix.hasSuffix(ext) && UUID(uuidString: String(suffix.dropLast(ext.count))) != nil
    }

    @discardableResult
    static func cleanOrphanedTemporaryFiles(
        in directory: URL = FileManager.default.temporaryDirectory,
        olderThan age: TimeInterval = 3600,
        now: Date = Date()
    ) -> Int64 {
        let files = FileManager.default
        guard let entries = try? files.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey, .isDirectoryKey]
        ) else { return 0 }
        var reclaimed: Int64 = 0
        for entry in entries {
            guard ownsTemporaryItem(entry),
                  let modified = try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  now.timeIntervalSince(modified) >= age else { continue }
            let size = directorySize(entry)
            if (try? files.removeItem(at: entry)) != nil {
                reclaimed += size
            }
        }
        return reclaimed
    }

    static func scan(
        dataRoot: URL = DesktopPaths.root,
        modelsDirectory: URL = ModelFile.directory,
        adapterDirectory: URL = ModelStudioAdapter.directory,
        tempDirectory: URL = FileManager.default.temporaryDirectory
    ) -> Summary {
        let conversations = directorySize(dataRoot.appending(path: "Conversations"))
        let kiwix = directorySize(dataRoot.appending(path: "Kiwix"), excludingExtensions: ["part"])
        let voices = directorySize(dataRoot.appending(path: "Voices")) + directorySize(dataRoot.appending(path: "Silero"))
        let live2d = directorySize(dataRoot.appending(path: "Live2D"))
        let skillsAndLibrary = directorySize(dataRoot.appending(path: "Skills")) + directorySize(dataRoot.appending(path: "Library"))
        let modelsStaging = directorySize(modelsDirectory.appending(path: ".staging"))
        let models = max(0, directorySize(modelsDirectory) - modelsStaging)
        let adapters = directorySize(adapterDirectory)
        let kiwixPart = partFilesSize(in: dataRoot.appending(path: "Kiwix"))
        let systemTemp = orphanedTempSize(in: tempDirectory)
        let oldAttachments = oldAttachmentsSize(in: dataRoot, olderThanDays: defaultAttachmentRetentionDays)

        let categories: [CategoryUsage] = [
            .init(id: "models", title: "Модели", bytes: models),
            .init(id: "adapters", title: "Адаптеры LoRA", bytes: adapters),
            .init(id: "kiwix", title: "База знаний Kiwix", bytes: kiwix),
            .init(id: "search", title: "Noikos Search", bytes: directorySize(dataRoot.appending(path: "Search"))),
            .init(id: "voices", title: "Голоса и Silero", bytes: voices),
            .init(id: "recognition", title: "Распознавание речи", bytes: directorySize(DesktopPaths.recognitionRoot(in: dataRoot))),
            .init(id: "conversations", title: "Чаты и вложения", bytes: conversations),
            .init(id: "live2d", title: "Персонажи", bytes: live2d),
            .init(id: "skills", title: "Навыки и документы", bytes: skillsAndLibrary)
        ]
        return Summary(categories: categories, temporaryBytes: modelsStaging + kiwixPart + systemTemp,
                       oldAttachmentsBytes: oldAttachments)
    }

    @discardableResult
    static func cleanTemporaryData(
        dataRoot: URL = DesktopPaths.root,
        modelsDirectory: URL = ModelFile.directory,
        cleanModelStaging: Bool = false,
        cleanKiwixPartial: Bool = false,
        tempDirectory: URL = FileManager.default.temporaryDirectory
    ) -> Int64 {
        var reclaimed = cleanOrphanedTemporaryFiles(in: tempDirectory, olderThan: 0)
        let files = FileManager.default
        if cleanModelStaging {
            let staging = modelsDirectory.appending(path: ".staging")
            let size = directorySize(staging)
            if files.fileExists(atPath: staging.path), (try? files.removeItem(at: staging)) != nil {
                reclaimed += size
            }
        }
        if cleanKiwixPartial {
            let kiwix = dataRoot.appending(path: "Kiwix")
            let entries = (try? files.contentsOfDirectory(at: kiwix, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])) ?? []
            for entry in entries where entry.pathExtension == "part" {
                guard let values = try? entry.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                      values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                let size = directorySize(entry)
                if (try? files.removeItem(at: entry)) != nil { reclaimed += size }
            }
        }
        return reclaimed
    }

    private static func partFilesSize(in directory: URL) -> Int64 {
        let entries = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])) ?? []
        return entries.reduce(0) { total, url in
            guard url.pathExtension == "part",
                  let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true else { return total }
            return total + Int64(values.fileSize ?? 0)
        }
    }

    private static func orphanedTempSize(in directory: URL) -> Int64 {
        let entries = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isSymbolicLinkKey])) ?? []
        return entries.reduce(0) { total, url in
            guard ownsTemporaryItem(url) else { return total }
            return total + directorySize(url)
        }
    }

    static func oldAttachmentsSize(
        in dataRoot: URL = DesktopPaths.root,
        olderThanDays: Int = defaultAttachmentRetentionDays,
        now: Date = Date()
    ) -> Int64 {
        let cutoff = now.addingTimeInterval(-TimeInterval(max(1, olderThanDays)) * 86_400)
        let files = FileManager.default
        var total: Int64 = 0
        for folder in conversationFolders(in: dataRoot) {
            guard let enumerator = files.enumerator(
                at: folder,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey],
                options: [.skipsPackageDescendants]
            ) else { continue }
            for case let url as URL in enumerator where url.pathExtension == "jpeg" {
                guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]),
                      info.isRegularFile == true, info.isSymbolicLink != true,
                      let modified = info.contentModificationDate, modified <= cutoff else { continue }
                total += Int64(info.fileSize ?? 0)
            }
        }
        return total
    }

    struct AttachmentCleanup: Sendable {
        var reclaimed: Int64 = 0
        var detached = Set<UUID>()
        var incomplete = false
    }

    @discardableResult
    static func cleanOldAttachments(
        in dataRoot: URL = DesktopPaths.root,
        olderThanDays: Int = defaultAttachmentRetentionDays,
        now: Date = Date()
    ) -> AttachmentCleanup {
        let cutoff = now.addingTimeInterval(-TimeInterval(max(1, olderThanDays)) * 86_400)
        let files = FileManager.default
        var result = AttachmentCleanup()

        for directory in conversationStoreDirectories(in: dataRoot) {
            guard let entries = try? files.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
            ) else { continue }
            var expiredPhotos: [UUID: Int64] = [:]
            for url in entries where url.pathExtension == "jpeg" {
                guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                      let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]),
                      info.isRegularFile == true, info.isSymbolicLink != true,
                      let modified = info.contentModificationDate, modified <= cutoff else { continue }
                expiredPhotos[id] = Int64(info.fileSize ?? 0)
            }
            guard !expiredPhotos.isEmpty else { continue }

            // If any row is unreadable or cannot be updated, keep all JPEGs
            // in that directory. A later cleanup can finish the interrupted pass.
            do {
                let expired = Set(expiredPhotos.keys)
                try ChatStore(directory: directory).detachPhotos(expired)
                // A previous attempt may already have removed a reference on
                // disk while the open session still holds that photo in RAM.
                result.detached.formUnion(expired)
            } catch {
                result.incomplete = true
                continue
            }
            for (id, size) in expiredPhotos {
                let target = directory.appending(path: id.uuidString + ".jpeg")
                do {
                    try files.removeItem(at: target)
                    result.reclaimed += size
                } catch { result.incomplete = true }
            }
        }
        return result
    }

    private static func conversationFolders(in dataRoot: URL) -> [URL] {
        ["Conversations", "ChatHistory"].map { dataRoot.appending(path: $0) }
    }

    private static func conversationStoreDirectories(in dataRoot: URL) -> [URL] {
        let files = FileManager.default
        var dirs: [URL] = []
        for root in conversationFolders(in: dataRoot) {
            if files.fileExists(atPath: root.appending(path: "Index.plist").path) {
                dirs.append(root)
            }
            guard let children = try? files.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
            ) else { continue }
            for child in children {
                guard let info = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      info.isDirectory == true, info.isSymbolicLink != true,
                      files.fileExists(atPath: child.appending(path: "Index.plist").path) else { continue }
                dirs.append(child)
            }
        }
        return dirs
    }

    static func directorySize(_ url: URL, excludingExtensions: Set<String> = []) -> Int64 {
        let files = FileManager.default
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isSymbolicLink != true else { return 0 }
        if values.isRegularFile == true {
            return excludingExtensions.contains(url.pathExtension) ? 0 : Int64(values.fileSize ?? 0)
        }
        guard values.isDirectory == true,
              let enumerator = files.enumerator(
                  at: url,
                  includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
                  options: [.skipsPackageDescendants]
              ) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            if !excludingExtensions.isEmpty && excludingExtensions.contains(file.pathExtension) { continue }
            guard let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  info.isRegularFile == true, info.isSymbolicLink != true else { continue }
            total += Int64(info.fileSize ?? 0)
        }
        return total
    }
}

/// Saves and restores non-secret user preferences alongside portable data folders.
/// API keys and credentials always stay in macOS Keychain and are never exported here.
enum PortableSettings {
    static let filename = "Settings.json"

    // This local marker is deliberately not included in portableKeys. A Mac
    // may only overwrite a snapshot it wrote, loaded or recognized on launch.
    private static let snapshotKey = "storage.portableSnapshots"

    private static func track(_ data: Data, at url: URL, in defaults: UserDefaults) {
        var known = defaults.dictionary(forKey: snapshotKey) as? [String: Data] ?? [:]
        known[url.standardizedFileURL.path] = Data(SHA256.hash(data: data))
        defaults.set(known, forKey: snapshotKey)
    }

    static func canAutosave(from defaults: UserDefaults, to dataRoot: URL) -> Bool {
        let url = fileURL(in: dataRoot)
        do {
            let data = try Data(contentsOf: url)
            let saved = defaults.dictionary(forKey: snapshotKey)?[url.standardizedFileURL.path] as? Data
            return saved == Data(SHA256.hash(data: data))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return true }
        catch { return false }
    }

    static func autosave(from defaults: UserDefaults, to dataRoot: URL) throws {
        guard canAutosave(from: defaults, to: dataRoot) else { return }
        try export(from: defaults, to: dataRoot)
    }

    static let portableKeys: [String] = [
        "desktopAppearance",
        "chat.tools",
        "roles.entries",
        "roles.default",
        "roles.migratedAssistant",
        "tools.facts",
        "tools.facts.enabled",
        "tools.library.enabled",
        "tools.kiwix.enabled",
        "tools.mcp.enabled",
        "tools.web",
        "tools.web.provider",
        "tools.web.noikosAllowsFreshRead",
        "noikosSearch.capacityGB",
        "noikosSearch.batch",
        "tools.web.preferRussianDomains",
        "companion.screenComments",
        "local.preload",
        "local.preloadHistory",
        "local.cacheConversationModes",
        "local.idleMinutes",
        "dialogue.enabled",
        "dialogue.fastReplies",
        "dialogue.duckBackground",
        "dialogue.recognizer",
        "dialogue.recognitionLanguage",
        "companion.enabled",
        "companion.selection",
        "companion.repeatingActions",
        "companion.fps",
        "companion.followsPointer",
        "companion.animateIdle",
        "companion.opacity",
        "companion.fullScreen",
        "companion.clickThrough",
        "companion.subtitles",
        "companion.position",
        "companion.positionOffset",
        "companion.height.cloud",
        "companion.height.arch",
        "companion.recent"
    ]

    private struct Envelope: Codable {
        let version: Int
        let values: [String: Entry]
    }

    private enum Entry: Codable, Equatable {
        case bool(Bool)
        case int(Int)
        case double(Double)
        case string(String)
        case stringArray([String])
        case stringMap([String: String])
        case data(Data)
    }

    static func fileURL(in dataRoot: URL = DesktopPaths.root) -> URL {
        dataRoot.appending(path: filename)
    }

    private static func searchPreferences(in root: URL) -> [String: String] {
#if canImport(NoikosSearchKit)
        let database = root.appending(path: "Search/noikos-search.sqlite3")
        return Dictionary(uniqueKeysWithValues: NoikosSearchPreferences.portableKeys.map {
            ($0, NoikosSearchPreferences.key($0, database: database))
        })
#else
        return [:]
#endif
    }

    private static func snapshot(from defaults: UserDefaults, in root: URL) -> [String: Entry] {
        var values: [String: Entry] = [:]
#if canImport(NoikosSearchKit)
        for (key, local) in searchPreferences(in: root) {
            if let data = defaults.data(forKey: local),
               let safe = NoikosSearchPreferences.portableValue(data, for: key) {
                values[key] = .data(safe)
            }
        }
#endif
        for key in portableKeys {
            guard let raw = defaults.object(forKey: key) else { continue }
            if let data = raw as? Data {
                values[key] = .data(data)
            } else if let text = raw as? String {
                values[key] = .string(text)
            } else if let list = raw as? [String] {
                values[key] = .stringArray(list)
            } else if let map = raw as? [String: String] {
                values[key] = .stringMap(map)
            } else if let number = raw as? NSNumber {
                if CFGetTypeID(number) == CFBooleanGetTypeID() {
                    values[key] = .bool(number.boolValue)
                } else if CFNumberIsFloatType(number) {
                    values[key] = .double(number.doubleValue)
                } else {
                    values[key] = .int(number.intValue)
                }
            }
        }
        return values
    }

    @discardableResult
    static func export(from defaults: UserDefaults = .standard, to dataRoot: URL = DesktopPaths.root) throws -> URL {
        let values = snapshot(from: defaults, in: dataRoot)
        try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let payload = try encoder.encode(Envelope(version: 1, values: values))
        let target = fileURL(in: dataRoot)
        try payload.write(to: target, options: .atomic)
        track(payload, at: target, in: defaults)
        return target
    }

    @discardableResult
    static func restore(
        into defaults: UserDefaults = .standard, from dataRoot: URL = DesktopPaths.root, home: URL = .homeDirectory
    ) throws -> Int {
        let url = fileURL(in: dataRoot)
        let data = try Data(contentsOf: url)
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        guard envelope.version == 1 else { throw NoikosError("Неподдерживаемая версия файла настроек.") }
        let allowed = Set(portableKeys)
        var restored = 0
#if canImport(NoikosSearchKit)
        for (key, local) in searchPreferences(in: dataRoot) {
            if case .data(let data) = envelope.values[key],
               let safe = NoikosSearchPreferences.portableValue(data, for: key) {
                defaults.set(safe, forKey: local)
                restored += 1
            }
        }
#endif
        for (key, entry) in envelope.values where allowed.contains(key) {
            switch entry {
            case .bool(let v): defaults.set(v, forKey: key)
            case .int(let v): defaults.set(v, forKey: key)
            case .double(let v): defaults.set(v, forKey: key)
            case .string(let v): defaults.set(v, forKey: key)
            case .stringArray(let v): defaults.set(v, forKey: key)
            case .stringMap(let v): defaults.set(v, forKey: key)
            case .data(let v): defaults.set(v, forKey: key)
            }
            restored += 1
        }
        DesktopPreferenceMigration.relocateCompanionPaths(in: defaults, home: home)
        track(data, at: url, in: defaults)
        return restored
    }

    /// Restores Settings.json automatically only on a fresh install / new Mac where
    /// none of the portable preferences have been written yet.
    @discardableResult
    static func restoreIfFresh(into defaults: UserDefaults = .standard, from dataRoot: URL = DesktopPaths.root) -> Int {
        let url = fileURL(in: dataRoot)
        guard FileManager.default.fileExists(atPath: url.path) else { return 0 }
        let hasExisting = (portableKeys + Array(searchPreferences(in: dataRoot).values)).contains { defaults.object(forKey: $0) != nil }
        if hasExisting {
            // Previous releases did not record ownership. Adopt a matching
            // file before controllers have a chance to change the defaults.
            if let data = try? Data(contentsOf: url),
               let saved = try? JSONDecoder().decode(Envelope.self, from: data), saved.version == 1,
               saved.values == snapshot(from: defaults, in: dataRoot) {
                track(data, at: url, in: defaults)
            }
            return 0
        }
        return (try? restore(into: defaults, from: dataRoot)) ?? 0
    }
}
