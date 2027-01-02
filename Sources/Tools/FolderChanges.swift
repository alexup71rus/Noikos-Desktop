import Darwin
import Foundation

/// A reviewed batch bound to one directory identity and the state seen in its preview.
struct FolderChanges: Sendable {
    struct File: Sendable, Identifiable {
        var id: String { path }
        var removed: String? = nil
        var inserted: String? = nil
        let path: String
        let before: String?
        let after: String
    }

    private static let writeTool = "write_files"
    private static let editTool = "edit_file"
    private static let fileLimit = 12
    private static let byteLimit = 2_000_000
    private static let batchLimit = 8_000_000

    static var tools: [ToolSpec] {
        let string = ["type": "string"]
        let item: [String: Any] = [
            "type": "object", "properties": ["path": string, "text": string],
            "required": ["path", "text"], "additionalProperties": false
        ]
        let files: [String: Any] = ["type": "array", "items": item, "minItems": 1, "maxItems": fileLimit]
        return [
            ToolSpec(name: writeTool, summary: "Создать новые текстовые файлы в папке чата. path — относительный путь, text — полное содержимое. Можно создать подпапки.",
                     schema: ["type": "object", "properties": ["files": files],
                              "required": ["files"], "additionalProperties": false]),
            ToolSpec(name: editTool, summary: "Заменить одно точное вхождение old_text на new_text в файле папки чата. path — относительный путь.",
                     schema: ["type": "object", "properties": ["path": string, "old_text": ["type": "string", "minLength": 1], "new_text": string],
                              "required": ["path", "old_text", "new_text"], "additionalProperties": false])
        ]
    }

    static func handles(_ name: String) -> Bool { name == writeTool || name == editTool }

    let files: [File]
    private let folder: DocumentSource
    private let localURL: URL
    private let rootID: Identity
    private let plans: [Plan]

    @MainActor
    static func prepare(_ call: ToolCall, folder: DocumentSource, localURL: URL) async throws -> FolderChanges {
        let request = try Request(call)
        return try await background {
            try coordinatedFolder(folder, localURL: localURL, writing: false) { root in
                let plans = try request.plans(in: root)
                return FolderChanges(files: plans.map(\.preview), folder: folder, localURL: localURL,
                                     rootID: try root.identity, plans: plans)
            }
        }
    }

    func isFor(_ source: DocumentSource) -> Bool { folder == source }

    func apply() async throws -> String {
        try await Self.background {
            try Self.coordinatedFolder(folder, localURL: localURL, writing: true) { root in
                guard try root.identity == rootID else { throw Issue.changed }
                return try commit(in: root)
            }
        }
    }

    private struct RelativePath: Sendable {
        let path: String
        let parts: [String]
        var parents: ArraySlice<String> { parts.dropLast() }
        var basename: String { parts[parts.count - 1] }
        var parentPath: String { parents.joined(separator: "/") }

        init(_ value: String) throws {
            let parts = value.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard value.utf8.count <= 4_096, parts.count <= 32, !parts.isEmpty,
                  parts.allSatisfy({ part in
                      !part.isEmpty && !part.hasPrefix(".") && part.utf8.count <= 255 &&
                          !part.contains("\\") && !part.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
                  }) else { throw Issue("Укажите открытый относительный путь внутри выбранной папки.") }
            path = value
            self.parts = parts
        }
    }

    private enum Request: Sendable {
        case create([(RelativePath, String)])
        case edit(RelativePath, old: String, new: String)

        init(_ call: ToolCall) throws {
            switch call.name {
            case writeTool:
                guard Set(call.arguments.keys) == ["files"], let files = call.arguments["files"] as? [[String: Any]],
                      (1...fileLimit).contains(files.count) else { throw Issue("Укажите от 1 до \(fileLimit) новых файлов.") }
                var entries: [(RelativePath, String)] = []
                var total = 0
                var keys: Set<String> = []
                for file in files {
                    guard Set(file.keys) == ["path", "text"], let path = file["path"] as? String,
                          let text = file["text"] as? String else { throw Issue("Для каждого файла нужны path и text.") }
                    let relative = try RelativePath(path)
                    try validateText(text)
                    total += text.utf8.count
                    guard total <= batchLimit else { throw Issue("Пакет ограничен 8 МБ текста.") }
                    guard keys.insert(pathKey(path)).inserted else { throw Issue("Новый файл указан несколько раз.") }
                    entries.append((relative, text))
                }
                guard keys.allSatisfy({ candidate in !keys.contains(where: { candidate.hasPrefix($0 + "/") }) }) else {
                    throw Issue("Один путь указан и как файл, и как папка.")
                }
                self = .create(entries)
            case editTool:
                guard Set(call.arguments.keys) == ["path", "old_text", "new_text"], let path = call.arguments["path"] as? String,
                      let old = call.arguments["old_text"] as? String, let new = call.arguments["new_text"] as? String,
                      !old.isEmpty else { throw Issue("Укажите path, непустой old_text и new_text.") }
                try validateText(old)
                try validateText(new)
                guard !old.utf8.elementsEqual(new.utf8) else { throw Issue("Замена оставляет текст прежним.") }
                self = .edit(try RelativePath(path), old: old, new: new)
            default: throw Issue("Неизвестный инструмент записи файлов.")
            }
        }

        func plans(in root: Descriptor) throws -> [Plan] {
            switch self {
            case .create(let entries):
                return try entries.map { path, text in
                    try Task.checkCancellation()
                    let parent = try inspectParent(root, path: path)
                    if let handle = parent.handle {
                        guard try handle.status(path.basename) == nil else {
                            throw Issue("Новый файл «\(path.path)» уже существует.")
                        }
                    }
                    return Plan(path: path, parents: parent.identities, previous: nil,
                                preview: File(path: path.path, before: nil, after: text))
                }
            case .edit(let path, let old, let new):
                let parent = try inspectParent(root, path: path)
                guard let handle = parent.handle else { throw Issue("Файл «\(path.path)» не найден.") }
                let loaded = try readCurrent(handle, path.basename)
                var bytes = loaded.contents
                let needle = Data(old.utf8)
                guard let match = bytes.range(of: needle) else { throw Issue("Точный old_text не найден.") }
                guard bytes.range(of: needle, in: (match.lowerBound + 1)..<bytes.endIndex) == nil else {
                    throw Issue("old_text встречается несколько раз. Укажите больше контекста.")
                }
                bytes.replaceSubrange(match, with: new.utf8)
                guard bytes.count <= byteLimit else { throw Issue("Текст файла превышает 2 МБ.") }
                return [Plan(path: path, parents: parent.identities, previous: loaded.stamp,
                             preview: File(removed: old, inserted: new, path: path.path, before: String(decoding: loaded.contents, as: UTF8.self),
                                           after: String(decoding: bytes, as: UTF8.self)))]
            }
        }
    }

    private struct Plan: Sendable {
        let path: RelativePath
        let parents: [Identity?]
        let previous: Stamp?
        let preview: File
    }

    private struct Identity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
        }
    }

    private struct Stamp: Equatable, Sendable {
        let identity: Identity
        let size: off_t
        let mode: mode_t
        let modified: [Int]
        let changed: [Int]

        init(_ info: stat) {
            identity = Identity(info)
            size = info.st_size
            mode = info.st_mode
            modified = [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec]
            changed = [info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec]
        }

        // A rename can update ctime even when the file's contents and mtime stay the same.
        func matchesRenamed(_ other: Stamp) -> Bool {
            identity == other.identity && size == other.size && mode == other.mode && modified == other.modified
        }
    }

    private struct Issue: LocalizedError {
        let message: String
        let recoveryPath: String?
        var errorDescription: String? { message }

        init(_ message: String, recoveryPath: String? = nil) {
            self.message = message
            self.recoveryPath = recoveryPath
        }

        static var changed: Self { Issue("Файл или папка изменились после просмотра. Подготовьте изменение заново.") }
        static var unsafe: Self { Issue("Путь недоступен для этой операции.") }

        static func io(_ code: Int32) -> Self {
            switch code {
            case EEXIST, ENOENT, ENOTDIR, ELOOP: changed
            case ENOSPC, EDQUOT: Issue("Недостаточно места для записи.")
            case EACCES, EPERM, EROFS: Issue("Нет прав на запись в выбранной папке.")
            case ENOTSUP, EINVAL, EXDEV: Issue("Файловая система не поддерживает безопасную запись в этой папке.")
            default: Issue("Не удалось выполнить файловую операцию.")
            }
        }
    }

    private static func validateText(_ text: String) throws {
        guard text.utf8.count <= byteLimit, !text.contains("\0") else { throw Issue("Нужен текст до 2 МБ без нулевых символов.") }
    }

    private static func pathKey(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.lowercased()
    }

    private static func background<Value: Sendable>(_ body: @escaping @Sendable () throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        let task = Task.detached(priority: .userInitiated, operation: body)
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private static func coordinatedFolder<T>(_ source: DocumentSource, localURL: URL, writing: Bool,
                                              body: (Descriptor) throws -> T) throws -> T {
        try Task.checkCancellation()
        // The default library helper creates a missing directory. A preview must not do that.
        if source.isLocal {
            var info = stat()
            guard lstat(localURL.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw Issue.unsafe }
        }
        return try ReadOnlyLibrary.withFolder(source, localURL: localURL) { url in
            var result: Result<T, Error>?
            var error: NSError?
            let coordinator = NSFileCoordinator()
            let access: (URL) -> Void = { current in
                result = Result {
                    try Task.checkCancellation()
                    let root = try Descriptor(open(current.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
                    try root.validateVisible()
                    return try body(root)
                }
            }
            if writing {
                coordinator.coordinate(writingItemAt: url, options: .forMerging, error: &error, byAccessor: access)
            } else {
                coordinator.coordinate(readingItemAt: url, options: [.withoutChanges, .immediatelyAvailableMetadataOnly],
                                       error: &error, byAccessor: access)
            }
            if let result { return try result.get() }
            if error != nil { throw Issue("Не удалось получить доступ к выбранной папке.") }
            throw Issue.unsafe
        }
    }

    private final class Descriptor {
        let fd: Int32

        init(_ fd: Int32) throws {
            guard fd >= 0 else { throw Issue.io(errno) }
            self.fd = fd
        }

        deinit { close(fd) }

        var info: stat {
            get throws {
                var info = stat()
                guard fstat(fd, &info) == 0 else { throw Issue.io(errno) }
                return info
            }
        }

        var identity: Identity { get throws { Identity(try info) } }

        func validateVisible() throws {
            let info = try info
            guard info.st_flags & UInt32(UF_HIDDEN | SF_DATALESS) == 0 else { throw Issue.unsafe }
            var finderInfo = [UInt8](repeating: 0, count: 32)
            let count = finderInfo.withUnsafeMutableBytes { fgetxattr(fd, "com.apple.FinderInfo", $0.baseAddress, $0.count, 0, 0) }
            if count == 32, finderInfo[8] & 0x40 != 0 { throw Issue.unsafe }
        }

        func status(_ name: String) throws -> stat? {
            var value = stat()
            if fstatat(fd, name, &value, AT_SYMLINK_NOFOLLOW) == 0 { return value }
            if errno == ENOENT { return nil }
            throw Issue.io(errno)
        }

        func directory(_ name: String) throws -> Descriptor? {
            let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if child < 0, errno == ENOENT { return nil }
            let directory = try Descriptor(child)
            try directory.validateVisible()
            guard try directory.identity.device == identity.device else { throw Issue.unsafe }
            return directory
        }
    }

    private static func inspectParent(_ root: Descriptor, path: RelativePath)
        throws -> (handle: Descriptor?, identities: [Identity?]) {
        var parent: Descriptor? = root
        var identities: [Identity?] = []
        for component in path.parents {
            parent = try parent?.directory(component)
            identities.append(try parent?.identity)
        }
        return (parent, identities)
    }

    private struct Loaded {
        let descriptor: Descriptor
        let stamp: Stamp
        let contents: Data
    }

    private static func readCurrent(_ parent: Descriptor, _ name: String, cancellable: Bool = true) throws -> Loaded {
        guard let entry = try parent.status(name), entry.st_mode & S_IFMT == S_IFREG,
              entry.st_nlink == 1, entry.st_flags & UInt32(UF_HIDDEN | SF_DATALESS) == 0 else { throw Issue.unsafe }
        let file = try Descriptor(openat(parent.fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK))
        try file.validateVisible()
        let first = try file.info
        let stamp = Stamp(first)
        guard first.st_mode & S_IFMT == S_IFREG, first.st_nlink == 1,
              stamp.identity == Identity(entry), stamp.identity.device == (try parent.identity.device) else { throw Issue.unsafe }
        guard stamp.size <= byteLimit else { throw Issue("Текст файла превышает 2 МБ.") }
        var text = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            if cancellable { try Task.checkCancellation() }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(file.fd, $0.baseAddress, $0.count) }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw Issue.io(errno)
            }
            guard text.count + count <= byteLimit else { throw Issue("Текст файла превышает 2 МБ.") }
            text.append(contentsOf: buffer.prefix(count))
        }
        guard try Stamp(file.info) == stamp, try parent.status(name).map(Stamp.init) == stamp else { throw Issue.changed }
        guard !text.contains(0), String(data: text, encoding: .utf8) != nil else {
            throw Issue("Можно редактировать только обычный текст в UTF-8.")
        }
        return Loaded(descriptor: file, stamp: stamp, contents: text)
    }

    private struct DirectoryChange {
        let path: String
        let parent: Descriptor
        let name: String
        let identity: Identity
    }

    struct Report: Codable {
        let path: String
        let status: String
        var error: String?
        var recovery_path: String?
    }

    struct Outcome: Codable {
        let status: String
        let files: [Report]
        let created_directories: [String]

        var description: String {
            let paths = files.map { file in
                let state = switch file.status {
                case "created": "Создан"
                case "edited": "Изменён"
                case "failed": "Не удалось записать"
                default: "Пропущен"
                }
                let detail = file.error.map { " · " + $0 } ?? ""
                let recovery = file.recovery_path.map { "\nКопия для восстановления · " + $0 } ?? ""
                return state + " · " + file.path + detail + recovery
            }
            return paths.joined(separator: "\n")
        }
    }

    private func commit(in root: Descriptor) throws -> String {
        // Check the whole preview before making the first change. Recheck each item again before publication.
        for plan in plans {
            try Task.checkCancellation()
            let parent = try Self.inspectParent(root, path: plan.path)
            guard parent.identities == plan.parents else { throw Issue.changed }
            try Self.verify(plan, in: parent.handle)
        }

        var created: [DirectoryChange] = []
        var reports: [Report] = []
        var completed = 0
        var cancelled = false
        for plan in plans {
            do {
                try Task.checkCancellation()
                let parent = try Self.prepareParent(root, plan: plan, created: &created)
                try Self.publish(plan, root: root, parent: parent)
                reports.append(Report(path: plan.path.path, status: plan.previous == nil ? "created" : "edited"))
                completed += 1
            } catch is CancellationError {
                cancelled = true
                break
            } catch {
                reports.append(Report(path: plan.path.path, status: "failed", error: error.localizedDescription,
                                      recovery_path: (error as? Issue)?.recoveryPath))
                break
            }
        }
        let remainingDirectories = Self.removeEmptyDirectories(created, root: root)
        if cancelled, completed == 0, remainingDirectories.isEmpty { throw CancellationError() }
        for plan in plans.dropFirst(reports.count) {
            reports.append(Report(path: plan.path.path, status: "not_applied"))
        }
        let status: String
        if completed == plans.count { status = "applied" }
        else if cancelled { status = "cancelled" }
        else if completed > 0 || !remainingDirectories.isEmpty || reports.contains(where: { $0.recovery_path != nil }) {
            status = "partial"
        } else { status = "failed" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(Outcome(status: status, files: reports,
                                                          created_directories: remainingDirectories)), as: UTF8.self)
    }

    private static func verify(_ plan: Plan, in parent: Descriptor?) throws {
        if let expected = plan.previous, let before = plan.preview.before {
            guard let parent else { throw Issue.changed }
            let actual = try readCurrent(parent, plan.path.basename)
            guard actual.stamp == expected, actual.contents.elementsEqual(before.utf8) else { throw Issue.changed }
        } else if let parent {
            guard try parent.status(plan.path.basename) == nil else { throw Issue.changed }
        }
    }

    private static func prepareParent(_ root: Descriptor, plan: Plan, created: inout [DirectoryChange]) throws -> Descriptor {
        var parent = root
        var components: [String] = []
        for (index, component) in plan.path.parents.enumerated() {
            try Task.checkCancellation()
            components.append(component)
            let path = components.joined(separator: "/")
            let expected = plan.parents[index] ?? created.first { pathKey($0.path) == pathKey(path) }?.identity
            if let directory = try parent.directory(component) {
                guard try directory.identity == expected else { throw Issue.changed }
                parent = directory
            } else {
                guard expected == nil else { throw Issue.changed }
                try verifyParent(root, path: RelativePath(path), parent: parent)
                guard mkdirat(parent.fd, component, 0o777) == 0 else { throw Issue.io(errno) }
                guard let directory = try parent.directory(component) else { throw Issue.changed }
                created.append(DirectoryChange(path: path, parent: parent, name: component, identity: try directory.identity))
                parent = directory
            }
        }
        return parent
    }

    private static func removeEmptyDirectories(_ changes: [DirectoryChange], root: Descriptor) -> [String] {
        var remaining: [String] = []
        for change in changes.reversed() {
            do {
                let relative = try RelativePath(change.path)
                let live = try inspectParent(root, path: relative).handle
                guard let live, try live.identity == change.parent.identity,
                      try live.status(change.name).map(Identity.init) == change.identity else { continue }
                if unlinkat(live.fd, change.name, AT_REMOVEDIR) != 0 { remaining.append(change.path) }
            } catch {
                remaining.append(change.path)
            }
        }
        return remaining.reversed()
    }

    private static func publish(_ plan: Plan, root: Descriptor, parent: Descriptor) throws {
        let name = plan.path.basename
        try verifyParent(root, path: plan.path, parent: parent)
        let temp = ".noikos-change-" + UUID().uuidString.lowercased()
        let mode: mode_t = plan.previous == nil ? 0o644 : 0o600
        let stage = try Descriptor(openat(parent.fd, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode))
        let stageID = try stage.identity
        var safeToUnlink: Identity? = stageID
        defer {
            if let safeToUnlink, (try? parent.status(temp).map(Identity.init)) == safeToUnlink {
                _ = unlinkat(parent.fd, temp, 0)
            }
        }
        let bytes = Data(plan.preview.after.utf8)
        try bytes.withUnsafeBytes { buffer in
            var written = 0
            while written < buffer.count {
                try Task.checkCancellation()
                let count = Darwin.write(stage.fd, buffer.baseAddress?.advanced(by: written), buffer.count - written)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw Issue.io(errno) }
                written += count
            }
        }
        try verifyParent(root, path: plan.path, parent: parent)

        guard let expected = plan.previous, let before = plan.preview.before else {
            guard fsync(stage.fd) == 0 else { throw Issue.io(errno) }
            try verifyParent(root, path: plan.path, parent: parent)
            try Task.checkCancellation()
            let staged = try Stamp(stage.info)
            guard try parent.status(temp).map(Stamp.init) == staged else { throw Issue.changed }
            guard renameatx_np(parent.fd, temp, parent.fd, name, UInt32(RENAME_EXCL)) == 0 else { throw Issue.io(errno) }
            do {
                try verifyParent(root, path: plan.path, parent: parent)
                guard try parent.status(name).map(Identity.init) == stageID else { throw Issue.changed }
            } catch {
                if let written = try? readCurrent(parent, name, cancellable: false),
                   written.stamp.matchesRenamed(staged), written.contents == bytes {
                    _ = unlinkat(parent.fd, name, 0)
                }
                throw Issue.changed
            }
            return
        }

        let current = try readCurrent(parent, name)
        guard current.stamp == expected, current.contents.elementsEqual(before.utf8) else { throw Issue.changed }
        guard fcopyfile(current.descriptor.fd, stage.fd, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0,
              futimens(stage.fd, nil) == 0, fsync(stage.fd) == 0 else { throw Issue.io(errno) }
        let newStamp = try Stamp(stage.info)
        try verifyParent(root, path: plan.path, parent: parent)
        guard try parent.status(name).map(Stamp.init) == expected,
              try parent.status(temp).map(Stamp.init) == newStamp else { throw Issue.changed }
        try Task.checkCancellation()
        guard renameatx_np(parent.fd, temp, parent.fd, name, UInt32(RENAME_SWAP)) == 0 else { throw Issue.io(errno) }

        // If a non-cooperating writer won the last race, the swap gives us its original
        // directory entry. Restore it only while our replacement is still unchanged.
        safeToUnlink = nil
        let displacedStamp = try? parent.status(temp).map(Stamp.init)
        let displaced = try? readCurrent(parent, temp, cancellable: false)
        let published = try? readCurrent(parent, name, cancellable: false)
        let replacementIsCurrent = published.map { $0.stamp.matchesRenamed(newStamp) && $0.contents == bytes } == true
        if let displaced, displaced.stamp.matchesRenamed(expected), displaced.contents.elementsEqual(before.utf8),
           replacementIsCurrent, (try? verifyParent(root, path: plan.path, parent: parent)) != nil {
            safeToUnlink = expected.identity
            return
        }
        if replacementIsCurrent, let published, let displacedStamp,
           (try? parent.status(name).map(Stamp.init)) == published.stamp,
           (try? parent.status(temp).map(Stamp.init)) == displacedStamp,
           renameatx_np(parent.fd, temp, parent.fd, name, UInt32(RENAME_SWAP)) == 0 {
            safeToUnlink = stageID
            throw Issue.changed
        }
        let recovery = ([plan.path.parentPath, temp].filter { !$0.isEmpty }).joined(separator: "/")
        throw Issue("Файл изменился во время записи. Проверьте сохранённую версию в файле восстановления.",
                    recoveryPath: recovery)
    }

    private static func verifyParent(_ root: Descriptor, path: RelativePath, parent: Descriptor) throws {
        guard let live = try inspectParent(root, path: path).handle, try live.identity == parent.identity else {
            throw Issue.changed
        }
    }
}
