import Foundation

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

    private static let tempPrefixes = ["supergem-voice-", "supergem-silero-", "live2d-"]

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
            let name = entry.lastPathComponent
            guard tempPrefixes.contains(where: { name.hasPrefix($0) }) else { continue }
            guard let values = try? entry.resourceValues(forKeys: [.isSymbolicLinkKey, .contentModificationDateKey]),
                  values.isSymbolicLink != true else { continue }
            if let modified = values.contentModificationDate, now.timeIntervalSince(modified) < age {
                continue
            }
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
            .init(id: "voices", title: "Голоса и Silero", bytes: voices),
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
            guard tempPrefixes.contains(where: { url.lastPathComponent.hasPrefix($0) }),
                  (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else { return total }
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

    private struct StoredRow: Codable {
        var item: ChatItem
        var photos: [UUID]
    }

    @discardableResult
    static func cleanOldAttachments(
        in dataRoot: URL = DesktopPaths.root,
        olderThanDays: Int = defaultAttachmentRetentionDays,
        now: Date = Date()
    ) -> Int64 {
        let cutoff = now.addingTimeInterval(-TimeInterval(max(1, olderThanDays)) * 86_400)
        let files = FileManager.default
        let decoder = PropertyListDecoder()
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        var reclaimed: Int64 = 0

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

            // Detach expired photo IDs from their row plists before removing the JPEG files.
            var stillReferenced = Set<UUID>()
            for url in entries where url.pathExtension == "plist" && url.lastPathComponent != "Index.plist" {
                guard let data = try? Data(contentsOf: url),
                      var row = try? decoder.decode(StoredRow.self, from: data),
                      !row.photos.isEmpty else { continue }
                let kept = row.photos.filter { expiredPhotos[$0] == nil }
                if kept.count != row.photos.count {
                    row.photos = kept
                    if let updated = try? encoder.encode(row) {
                        do {
                            try updated.write(to: url, options: .atomic)
                        } catch {
                            stillReferenced.formUnion(row.photos)
                            continue
                        }
                    } else {
                        stillReferenced.formUnion(row.photos)
                        continue
                    }
                }
                stillReferenced.formUnion(kept)
            }

            for (id, size) in expiredPhotos where !stillReferenced.contains(id) {
                let target = directory.appending(path: id.uuidString + ".jpeg")
                if (try? files.removeItem(at: target)) != nil {
                    reclaimed += size
                }
            }
        }
        return reclaimed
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

    static let portableKeys: [String] = [
        "desktopAppearance",
        "chat.tools",
        "roles.entries",
        "roles.default",
        "tools.facts",
        "tools.facts.enabled",
        "tools.library.enabled",
        "tools.kiwix.enabled",
        "tools.mcp.enabled",
        "tools.web",
        "tools.web.provider",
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
        "companion.enabled",
        "companion.selection",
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
        case data(Data)
    }

    static func fileURL(in dataRoot: URL = DesktopPaths.root) -> URL {
        dataRoot.appending(path: filename)
    }

    @discardableResult
    static func export(from defaults: UserDefaults = .standard, to dataRoot: URL = DesktopPaths.root) throws -> URL {
        var values: [String: Entry] = [:]
        for key in portableKeys {
            guard let raw = defaults.object(forKey: key) else { continue }
            if let data = raw as? Data {
                values[key] = .data(data)
            } else if let text = raw as? String {
                values[key] = .string(text)
            } else if let list = raw as? [String] {
                values[key] = .stringArray(list)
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
        try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let payload = try encoder.encode(Envelope(version: 1, values: values))
        let target = fileURL(in: dataRoot)
        try payload.write(to: target, options: .atomic)
        return target
    }

    @discardableResult
    static func restore(into defaults: UserDefaults = .standard, from dataRoot: URL = DesktopPaths.root) throws -> Int {
        let url = fileURL(in: dataRoot)
        let data = try Data(contentsOf: url)
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        guard envelope.version == 1 else { throw SuperGemError("Неподдерживаемая версия файла настроек.") }
        let allowed = Set(portableKeys)
        var restored = 0
        for (key, entry) in envelope.values where allowed.contains(key) {
            switch entry {
            case .bool(let v): defaults.set(v, forKey: key)
            case .int(let v): defaults.set(v, forKey: key)
            case .double(let v): defaults.set(v, forKey: key)
            case .string(let v): defaults.set(v, forKey: key)
            case .stringArray(let v): defaults.set(v, forKey: key)
            case .data(let v): defaults.set(v, forKey: key)
            }
            restored += 1
        }
        return restored
    }

    /// Restores Settings.json automatically only on a fresh install / new Mac where
    /// none of the portable preferences have been written yet.
    @discardableResult
    static func restoreIfFresh(into defaults: UserDefaults = .standard, from dataRoot: URL = DesktopPaths.root) -> Int {
        let url = fileURL(in: dataRoot)
        guard FileManager.default.fileExists(atPath: url.path) else { return 0 }
        let hasExisting = portableKeys.contains { defaults.object(forKey: $0) != nil }
        guard !hasExisting else { return 0 }
        return (try? restore(into: defaults, from: dataRoot)) ?? 0
    }
}
