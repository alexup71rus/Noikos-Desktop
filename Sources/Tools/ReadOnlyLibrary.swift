import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum ReadOnlyLibrary {
    private static let textExtensions: Set<String> = [
        "", "txt", "md", "markdown", "csv", "tsv", "json", "jsonl", "xml", "html", "htm",
        "yaml", "yml", "org", "ini", "toml", "rst", "log", "text", "swift", "py", "js", "ts", "css", "sql"
    ]
    private static let documentExtensions: Set<String> = ["pdf", "xlsx"]
    private static let itemKeys: Set<URLResourceKey> = [
        .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isPackageKey
    ]
    private static let fileKeys: Set<URLResourceKey> = itemKeys.union([
        .fileSizeKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey
    ])
    private static let textLimit = 2_000_000
    private static let documentLimit = 32_000_000
    private static let listLimit = 60

    typealias ExtractedText = (contents: String, omittedPDFPages: Int, truncated: Bool)

    struct Result: Sendable {
        let json: String
        var openedSources: Set<String> = []
        var unavailableSources: Set<String> = []
        var photo: FileEvidence?
    }

    struct UnavailableSource: LocalizedError {
        let id: String
        let name: String
        var errorDescription: String? {
            "Источник «\(name)» недоступен. Проверьте его в Finder или выберите заново."
        }
    }

    private struct Root {
        let original: URL
        let canonicalPath: [String]
    }

    struct Target: Sendable {
        let source: DocumentSource
        let components: [String]

        var path: String { ([source.id] + components).joined(separator: "/") }

        func child(_ component: String) -> Self {
            Self(source: source, components: components + [component])
        }

        func item(name: String, kind: DocumentSource.Kind) -> [String: String] {
            ["name": name, "kind": kind.rawValue, "path": path, "source": source.name]
        }

        var unavailable: UnavailableSource { UnavailableSource(id: source.id, name: source.name) }
    }

    private struct Entry {
        let url: URL
        let kind: DocumentSource.Kind
        var name: String { url.lastPathComponent }
    }

    static var defaultURL: URL {
        DesktopPaths.root.appendingPathComponent("Library", isDirectory: true)
    }

    static func createDefault(at url: URL = defaultURL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    static func bookmark(_ url: URL, kind: DocumentSource.Kind) throws -> (source: DocumentSource, location: String) {
        guard url.isFileURL else {
            throw NoikosError("Не удалось получить доступ к источнику.")
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let info = try url.resourceValues(forKeys: itemKeys)
        guard info.isSymbolicLink != true, matches(kind, info: info) else {
            throw NoikosError("Выберите папку или обычный файл в Finder.")
        }
        guard kind != .file || canRead(url) || canPreviewPhoto(url) else {
            throw NoikosError("Выберите текстовый файл, PDF, XLSX или изображение.")
        }
        let data = try url.bookmarkData(options: [.minimalBookmark], includingResourceValuesForKeys: nil, relativeTo: nil)
        let name = url.lastPathComponent.isEmpty ? "Выбранная папка" : url.lastPathComponent
        return (DocumentSource(id: "source-" + UUID().uuidString.lowercased(), name: name,
                               kind: kind, enabled: true, bookmark: data), canonical(url).path)
    }

    static func sourceLocations(_ sources: [DocumentSource], localURL: URL) -> [String: String] {
        var locations = [canonical(localURL).path: DocumentSource.localID]
        for source in sources where !source.isLocal && !Task.isCancelled {
            if let bookmark = source.bookmark, let location = try? resolvedBookmark(bookmark, allowStale: true) {
                locations[canonical(location).path] = source.id
            }
        }
        return locations
    }

    static func unavailableSources(_ sources: [DocumentSource], localURL: URL) -> Set<String> {
        var failed: Set<String> = []
        for source in sources where !Task.isCancelled {
            if (try? withSource(source, localURL: localURL) { _ in true }) == nil { failed.insert(source.id) }
        }
        return failed
    }

    static func withFolder<T>(_ source: DocumentSource, localURL: URL, body: (URL) throws -> T) throws -> T {
        guard source.enabled, source.kind == .folder else { throw NoikosError("Выберите доступную папку.") }
        return try withSource(source, localURL: localURL) { try body($0.original) }
    }

    #if canImport(NoikosSearchKit) && NOIKOS_DOCUMENT_INDEX
    static func indexDatabase(for localURL: URL) -> URL {
        let key = SHA256.hash(data: Data(canonical(localURL).path.utf8)).map { String(format: "%02x", $0) }.joined()
        return DesktopPaths.root.appendingPathComponent("DocumentIndex", isDirectory: true)
            .appendingPathComponent(key + ".sqlite3")
    }

    static func indexTargets(path: String, sources: [DocumentSource]) throws -> [Target] {
        try resolveTarget(path, sources: sources).map { [$0] }
            ?? sources.map { Target(source: $0, components: []) }
    }

    struct IndexFile: Sendable {
        let target: Target
        let relativePath: String
        let revision: String
    }

    struct IndexScan: Sendable {
        var files: [IndexFile] = []
        var cloud = 0
        var unreadable = 0
        var unsupported = 0
    }

    struct IndexExtraction: Sendable {
        let text: String
        let skippedScans: Int
        let truncated: Bool
    }

    static func indexFiles(_ target: Target, localURL: URL) throws -> IndexScan {
        try withSource(target.source, localURL: localURL) { root in
            let url = try selection(root, target: target)
            let kind: DocumentSource.Kind = try url.resourceValues(forKeys: itemKeys).isDirectory == true ? .folder : .file
            let scope = SHA256.hash(data: Data(root.canonicalPath.joined(separator: "/").utf8) + (target.source.bookmark ?? Data()))
                .map { String(format: "%02x", $0) }.joined()
            var scan = IndexScan()
            try visitIndex(url, kind: kind, root: root, target: target, scope: scope, scan: &scan, isTop: true)
            return scan
        }
    }

    private static func visitIndex(_ url: URL, kind: DocumentSource.Kind, root: Root, target: Target, scope: String,
                                   scan: inout IndexScan, isTop: Bool = false) throws {
        try Task.checkCancellation()
        if kind == .folder {
            do {
                let directory = try children(url, root: root, target: target)
                scan.unreadable += directory.unreadable
                for entry in directory.entries {
                    try visitIndex(entry.url, kind: entry.kind, root: root, target: target.child(entry.name),
                                   scope: scope, scan: &scan)
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                if isTop { throw error }
                scan.unreadable += 1
            }
            return
        }
        guard validComponent(url.lastPathComponent) else { return }
        let image = !canRead(url)
        guard !image || canPreviewPhoto(url) else { scan.unsupported += 1; return }
        do {
            let metadata = try url.resourceValues(forKeys: fileKeys)
            guard try canSearchLocally(url, info: metadata) else { scan.cloud += 1; return }
            let textSizes = 0...(documentExtensions.contains(url.pathExtension.lowercased()) ? documentLimit : textLimit)
            let relative = target.components.isEmpty ? url.lastPathComponent : target.components.joined(separator: "/")
            guard (image ? photoSizes : textSizes).contains(metadata.fileSize ?? 0), relative.utf8.count <= 4_096,
                  let stat = indexFileRevision(url) else { scan.unreadable += 1; return }
            scan.files.append(IndexFile(target: target, relativePath: relative, revision: "v2:\(scope):\(stat)"))
        } catch { scan.unreadable += 1 }
    }

    static func extractForIndex(_ file: IndexFile, localURL: URL) throws -> IndexExtraction {
        try withIndexFile(file, localURL: localURL) { url, root in
            // The name and folder are indexed separately. Don't read the image
            // or invent a description during a background scan.
            if !canRead(url) { return IndexExtraction(text: "", skippedScans: 0, truncated: false) }
            let extraction = try autoreleasepool { try text(url, root: root, target: file.target, isSearch: true) }
            try Task.checkCancellation()
            guard let revision = indexFileRevision(url), file.revision.hasSuffix(":" + revision) else {
                throw NoikosError("Файл изменился во время чтения.")
            }
            let maximum = 2 * 1_024 * 1_024
            let utf8 = extraction.contents.utf8
            let truncated = utf8.count > maximum
            var end = utf8.endIndex
            if truncated {
                end = utf8.index(utf8.startIndex, offsetBy: maximum)
                while utf8[end] & 0b1100_0000 == 0b1000_0000 { utf8.formIndex(before: &end) }
            }
            let content = String(decoding: utf8[..<end], as: UTF8.self)
            let searchable = content.replacingOccurrences(of: "\0", with: " ")
            return IndexExtraction(text: searchable, skippedScans: extraction.omittedPDFPages, truncated: truncated || extraction.truncated)
        }
    }

    static func indexFileIsCurrent(_ file: IndexFile, localURL: URL) throws -> Bool {
        do { return try withIndexFile(file, localURL: localURL) { _, _ in true } }
        catch is CancellationError { throw CancellationError() }
        catch { return false }
    }

    private static func withIndexFile<T>(_ file: IndexFile, localURL: URL, body: (URL, Root) throws -> T) throws -> T {
        try withSource(file.target.source, localURL: localURL) { root in
            let url = try selection(root, target: file.target)
            let metadata = try url.resourceValues(forKeys: fileKeys)
            let scope = SHA256.hash(data: Data(root.canonicalPath.joined(separator: "/").utf8) + (file.target.source.bookmark ?? Data()))
                .map { String(format: "%02x", $0) }.joined()
            guard try canSearchLocally(url, info: metadata), let stat = indexFileRevision(url),
                  file.revision == "v2:\(scope):\(stat)" else {
                throw NoikosError("Файл изменился или больше недоступен.")
            }
            return try body(url, root)
        }
    }

    private static func indexFileRevision(_ url: URL) -> String? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        let revision = "\(info.st_dev):\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)"
        return url.pathExtension.lowercased() == "xlsx" ? Attachment.workbookTextRevision + ":" + revision : revision
    }
    #endif


    private static func readingOffset(_ contents: String, offset: Int, aroundLine: Int?, anchor: String) -> Int {
        guard offset == 0, let aroundLine, aroundLine > 0 else { return min(contents.count, offset) }
        var line = 1
        var starts = [contents.startIndex]
        var lineEnd = contents.endIndex
        for index in contents.indices {
            let character = contents[index]
            guard character == "\n" || character == "\r" || character == "\r\n" else { continue }
            if line == aroundLine {
                lineEnd = index
                break
            }
            line += 1
            let next = contents.index(after: index)
            if next != contents.endIndex { starts.append(next) }
            if starts.count > 3 { starts.removeFirst() }
        }
        let target = starts.last ?? contents.startIndex
        let targetOffset = contents.distance(from: contents.startIndex, to: target)
        let contextOffset = contents.distance(from: contents.startIndex, to: starts[0])
        let first = max(contextOffset, targetOffset - 240)
        let needle = anchor.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "…")))
        guard needle.count <= 360, let firstLine = needle.split(whereSeparator: \.isNewline).first,
              let match = contents.range(of: firstLine, range: target..<lineEnd) else { return first }
        return max(first, contents.distance(from: contents.startIndex, to: match.lowerBound) - 170)
    }

    static func execute(name: String, path: String, query: String, offset: Int, cursor: String,
                        sources: [DocumentSource], localURL: URL, resultBytes: Int = 16_384,
                        aroundLine: Int? = nil) throws -> Result {
        try Task.checkCancellation()
        guard offset >= 0 else { throw NoikosError("offset должен быть неотрицательным.") }
        guard name == "library_list" || name == "library_read" || name == "library_search" else {
            throw NoikosError("Неизвестный инструмент библиотеки.")
        }
        let target = try resolveTarget(path, sources: sources)
        if name == "library_search" {
            return try search(targets: target.map { [$0] } ?? sources.map { Target(source: $0, components: []) },
                              query: query, cursor: cursor, localURL: localURL)
        }
        if name == "library_list", target == nil {
            return try Result(json: listPage(sources.map {
                Target(source: $0, components: []).item(name: $0.name, kind: $0.kind)
            }, offset: offset))
        }
        guard let target else { throw NoikosError("Укажите путь к файлу из списка источников.") }
        do {
            let result = try withSource(target.source, localURL: localURL) { root -> Result in
                let url = try selection(root, target: target)
                if name == "library_read" {
                    if canPreviewPhoto(url) { return try photoResult(url, root: root, target: target) }
                    let json = try read(url, root: root, target: target, offset: offset, resultBytes: resultBytes,
                                        aroundLine: aroundLine, anchor: query)
                    return Result(json: json, openedSources: [target.source.id])
                }
                if try url.resourceValues(forKeys: itemKeys).isRegularFile == true {
                    let displayName = target.components.last ?? target.source.name
                    return try Result(json: listPage([target.item(name: displayName, kind: .file)], offset: offset), openedSources: [target.source.id])
                }
                let directory = try children(url, root: root, target: target)
                let entries = directory.entries.map { target.child($0.name).item(name: $0.name, kind: $0.kind) }
                return try Result(json: listPage(entries, offset: offset, unreadable: directory.unreadable), openedSources: [target.source.id])
            }
            return result
        } catch let error as UnavailableSource { throw error }
        catch is CancellationError { throw CancellationError() }
        catch let error as NoikosError { throw error }
        catch {
            if target.components.isEmpty { throw target.unavailable }
            throw NoikosError("Не удалось открыть выбранный путь. Проверьте, что он доступен в Finder.")
        }
    }

    #if canImport(NoikosSearchKit) && NOIKOS_DOCUMENT_INDEX
    static let photoHint = " Фото увидит только пользователь."
    private static let photoFormats = Set(CGImageSourceCopyTypeIdentifiers() as? [String] ?? [])
    #else
    static let photoHint = ""
    private static let photoFormats: Set<String> = []
    #endif
    // Reject files too short even for an image header without opening their contents.
    private static let photoSizes = 8...32_000_000

    static func isPhotoName(_ path: String, source: String) -> Bool {
        canPreviewPhoto(URL(fileURLWithPath: path.contains("/") ? path : source))
    }

    private static func canPreviewPhoto(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension.lowercased()), type.conforms(to: .image) else { return false }
        return !type.conforms(to: .svg) && photoFormats.contains(type.identifier)
    }

    private static func photoResult(_ url: URL, root: Root, target: Target) throws -> Result {
        let version = try withPhotoFile(url, root: root, target: target) { _, version in version }
        let text = "Изображение можно открыть в чате. Его содержимое модели недоступно."
        let evidence = FileEvidence(source: target.source.name, path: target.path, line: nil, text: text,
                                    read: true, photo: LibraryPhoto(version: version))
        return Result(json: try toolJSON(["kind": "image", "text": text]),
                      openedSources: [target.source.id], photo: evidence)
    }

    static func loadPhoto(for evidence: FileEvidence, source: DocumentSource, localURL: URL) async throws -> Data {
        try Task.checkCancellation()
        let task = Task.detached(priority: .userInitiated) {
            try photoData(for: evidence, source: source, localURL: localURL)
        }
        let bytes = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        try Task.checkCancellation()
        return bytes
    }

    static func photoData(for evidence: FileEvidence, source: DocumentSource, localURL: URL) throws -> Data {
        guard source.enabled, let photo = evidence.photo,
              let target = try resolveTarget(evidence.path, sources: [source]), target.path == evidence.path else {
            throw NoikosError("Изображение больше недоступно.")
        }
        let bytes = try withSource(source, localURL: localURL) { root in
            let url = try selection(root, target: target)
            guard canPreviewPhoto(url) else { throw NoikosError("Не удалось открыть изображение.") }
            return try withPhotoFile(url, root: root, target: target) { descriptor, version in
                guard photo.version == version else { throw NoikosError("Изображение изменилось после просмотра.") }
                let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
                var bytes = Data()
                while let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty {
                    try Task.checkCancellation()
                    guard bytes.count + chunk.count <= photoSizes.upperBound else { throw photoUnavailable }
                    bytes.append(chunk)
                }
                return bytes
            }
        }
        try Task.checkCancellation()
        // The gallery downsamples once at the size it needs. Re-encoding a
        // full-size preview as PNG here doubles the work for every thumbnail.
        guard let source = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let identifier = CGImageSourceGetType(source), let format = UTType(identifier as String),
              format.conforms(to: .image), !format.conforms(to: .svg) else { throw photoUnavailable }
        return bytes
    }

    private static var photoUnavailable: NoikosError {
        NoikosError("Не удалось открыть локальное изображение размером до 32 МБ.")
    }

    private static func withPhotoFile<T>(_ url: URL, root: Root, target: Target,
                                         body: (Int32, Data) throws -> T) throws -> T {
        try coordinated(url, options: [.withoutChanges, .immediatelyAvailableMetadataOnly]) { file in
            try checkPhysicalPath(file, root: root, target: target)
            guard try canSearchLocally(file, info: file.resourceValues(forKeys: fileKeys)) else { throw photoUnavailable }
            // Pin the allowed root and traverse without following links, including
            // when a parent is replaced after the path check.
            let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
            var descriptor = open(root.original.path, flags | (target.components.isEmpty ? 0 : O_DIRECTORY))
            guard descriptor >= 0 else { throw photoUnavailable }
            defer { close(descriptor) }
            for (index, component) in target.components.enumerated() {
                let isDirectory = index < target.components.count - 1
                let child = openat(descriptor, component, flags | (isDirectory ? O_DIRECTORY : 0))
                guard child >= 0 else { throw photoUnavailable }
                close(descriptor)
                descriptor = child
            }
            // Container paths and ctime can change during an iOS update without
            // changing the photo. Persist the scoped file identity, and also
            // check the volume and metadata clock during each actual read.
            func fileIdentity(_ info: stat) -> String {
                "\(info.st_ino):\(info.st_birthtimespec.tv_sec):\(info.st_birthtimespec.tv_nsec):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)"
            }
            func stamp(_ info: stat) -> String {
                "\(fileIdentity(info)):\(info.st_dev):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)"
            }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_nlink == 1, info.st_flags & UInt32(UF_HIDDEN | SF_DATALESS) == 0,
                  photoSizes.contains(Int(info.st_size)) else { throw photoUnavailable }
            let original = stamp(info)
            let identity = target.path + "\u{0000}" + fileIdentity(info)
            let version = Data(SHA256.hash(data: Data(identity.utf8) + (target.source.bookmark ?? Data())))
            let result = try body(descriptor, version)
            guard fstat(descriptor, &info) == 0, stamp(info) == original,
                  lstat(file.path, &info) == 0, stamp(info) == original else { throw photoUnavailable }
            try checkPhysicalPath(file, root: root, target: target)
            try Task.checkCancellation()
            return result
        }
    }

    private static func resolveTarget(_ path: String, sources: [DocumentSource]) throws -> Target? {
        if path.isEmpty || path == "." { return nil }
        guard path.utf8.count <= 8_192 else { throw NoikosError("Путь к файлу слишком длинный.") }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.allSatisfy(validComponent), let first = parts.first else {
            throw NoikosError("Укажите относительный путь из списка источников.")
        }
        if let source = sources.first(where: { $0.id == first }) {
            return Target(source: source, components: Array(parts.dropFirst()))
        }
        // Earlier messages may still contain relative paths from the original single-folder library.
        let isSourceID = first.hasPrefix("source-") && UUID(uuidString: String(first.dropFirst("source-".count))) != nil
        guard first != DocumentSource.localID, !isSourceID, let source = sources.first else {
            throw NoikosError("Источник отключён или удалён. Запросите список доступных источников.")
        }
        return Target(source: source, components: parts)
    }

    private static func validComponent(_ component: String) -> Bool {
        !component.isEmpty && !component.hasPrefix(".") && !component.contains("\u{0000}") && !component.contains("/")
    }

    private static func canonical(_ url: URL) -> URL {
        url.resolvingSymlinksInPath().standardizedFileURL
    }

    static func resolvedBookmark(_ bookmark: Data, allowStale: Bool = false, home: URL = .homeDirectory) throws -> URL {
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
        guard url.isFileURL else { throw NoikosError("Доступ к источнику истёк.") }
        if stale, !allowStale {
            // A bookmark follows the same item through a rename, but macOS marks it stale.
            guard let original = URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: bookmark)?.path,
                  let projects = original.range(of: "/Documents/HomeProjects/"),
                  canonical(URL(fileURLWithPath: String(original[..<projects.lowerBound]))).path == canonical(home).path,
                  let moved = DesktopPaths.relocatedProjectPath(
                    home.path + original[projects.lowerBound...], home: home
                  ),
                  canonical(url).path == canonical(URL(fileURLWithPath: moved)).path else {
                throw NoikosError("Доступ к источнику истёк.")
            }
        }
        return url
    }

    private static func matches(_ kind: DocumentSource.Kind, info: URLResourceValues) -> Bool {
        kind == .folder ? info.isDirectory == true : info.isRegularFile == true
    }

    private static func withSource<T>(_ source: DocumentSource, localURL: URL, body: (Root) throws -> T) throws -> T {
        try Task.checkCancellation()
        let failure = UnavailableSource(id: source.id, name: source.name)
        let url: URL
        var scoped = false
        if source.isLocal {
            do { try createDefault(at: localURL) } catch { throw failure }
            url = localURL
        } else {
            guard let bookmark = source.bookmark, let resolved = try? resolvedBookmark(bookmark) else { throw failure }
            url = resolved
            scoped = url.startAccessingSecurityScopedResource()
        }
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let info = try? url.resourceValues(forKeys: itemKeys),
              info.isSymbolicLink != true, matches(source.kind, info: info) else { throw failure }
        return try body(Root(original: url, canonicalPath: canonical(url).pathComponents))
    }

    private static func selection(_ root: Root, target: Target) throws -> URL {
        guard target.source.kind != .file || target.components.isEmpty else {
            throw NoikosError("Этот источник содержит один файл.")
        }
        let url = try target.components.reduce(root.original) { parent, component in
            let child = parent.appendingPathComponent(component)
            let info = try child.resourceValues(forKeys: itemKeys)
            guard info.isSymbolicLink != true, info.isPackage != true else {
                throw NoikosError("Этот путь недоступен для чтения.")
            }
            return child
        }
        try checkPhysicalPath(url, root: root, target: target)
        return url
    }

    private static func checkPhysicalPath(_ url: URL, root: Root, target: Target) throws {
        guard canonical(url).pathComponents == root.canonicalPath + target.components else {
            throw NoikosError("Этот путь недоступен для чтения.")
        }
    }

    private static func coordinated<T>(_ url: URL, options: NSFileCoordinator.ReadingOptions,
                                       body: (URL) throws -> T) throws -> T {
        try Task.checkCancellation()
        var result: Swift.Result<T, Error>?
        var error: NSError?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: url, options: options, error: &error) { url in
            result = Swift.Result {
                try Task.checkCancellation()
                return try body(url)
            }
        }
        if let error { throw error }
        guard let result else { throw NoikosError("Не удалось открыть источник.") }
        return try result.get()
    }

    private static func children(_ url: URL, root: Root, target: Target) throws -> (entries: [Entry], unreadable: Int) {
        try coordinated(url, options: [.immediatelyAvailableMetadataOnly, .withoutChanges]) { coordinatedURL in
            try checkPhysicalPath(coordinatedURL, root: root, target: target)
            let urls = try FileManager.default.contentsOfDirectory(
                at: coordinatedURL, includingPropertiesForKeys: Array(itemKeys), options: [.skipsHiddenFiles]
            )
            var unreadable = 0
            let entries: [Entry] = try urls.compactMap { child in
                try Task.checkCancellation()
                guard validComponent(child.lastPathComponent) else { return nil }
                guard let info = try? child.resourceValues(forKeys: itemKeys) else {
                    unreadable += 1
                    return nil
                }
                guard info.isSymbolicLink != true, info.isPackage != true else { return nil }
                if info.isDirectory == true { return Entry(url: child, kind: .folder) }
                if info.isRegularFile == true { return Entry(url: child, kind: .file) }
                return nil
            }.sorted { ordered($0.name, before: $1.name) }
            return (entries, unreadable)
        }
    }

    private static func ordered(_ lhs: String, before rhs: String) -> Bool {
        lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
    }

    private static func listPage(_ entries: [[String: String]], offset: Int, unreadable: Int = 0) throws -> String {
        let start = min(entries.count, offset)
        let page = Array(entries.dropFirst(start).prefix(listLimit))
        let end = start + page.count
        return try toolJSON(["entries": page, "next_offset": end < entries.count ? end as Any : NSNull(),
                             "truncated": end < entries.count, "skipped_unreadable_items": unreadable])
    }

    private static func canRead(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return textExtensions.contains(ext) || documentExtensions.contains(ext)
    }

    private static func canSearchLocally(_ url: URL, info: URLResourceValues) throws -> Bool {
        if info.isUbiquitousItem == true && info.ubiquitousItemDownloadingStatus != .current { return false }
        // File Provider items may use APFS dataless files without iCloud URL metadata.
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0 else { throw NoikosError("Файл недоступен.") }
        return metadata.st_flags & UInt32(SF_DATALESS) == 0
    }

    private static func text(_ url: URL, root: Root, target: Target, isSearch: Bool) throws -> ExtractedText {
        guard canRead(url) else { throw NoikosError("Поддерживаются текстовые файлы, PDF и XLSX.") }
        let extensionType = url.pathExtension.lowercased()
        let isDocument = documentExtensions.contains(extensionType)
        let limit = isDocument ? documentLimit : textLimit
        if isSearch {
            let metadata = try url.resourceValues(forKeys: fileKeys)
            guard try canSearchLocally(url, info: metadata) else {
                throw NoikosError("Файл ещё не доступен офлайн.")
            }
        }
        return try coordinated(url, options: [.withoutChanges]) { file in
            try checkPhysicalPath(file, root: root, target: target)
            let info = try file.resourceValues(forKeys: fileKeys)
            if isSearch {
                guard try canSearchLocally(file, info: info) else {
                    throw NoikosError("Файл ещё не доступен офлайн.")
                }
            }
            guard info.isRegularFile == true, info.isSymbolicLink != true else {
                throw NoikosError("Укажите обычный файл.")
            }
            guard (info.fileSize ?? 0) <= limit else {
                throw NoikosError(isDocument ? "Файл больше 32 МБ." : "Текстовый файл больше 2 МБ.")
            }
            if isDocument {
                return try Attachment.libraryText(file, recognizeScannedPDF: !isSearch)
            }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: limit + 1) ?? Data()
            guard data.count <= limit else { throw NoikosError("Текстовый файл больше 2 МБ.") }
            let encoding: String.Encoding = data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff]) ? .utf16 : .utf8
            guard let text = String(data: data, encoding: encoding), !text.contains("\0") else {
                throw NoikosError("Поддерживается текст в UTF-8 или UTF-16 с BOM.")
            }
            return (text, 0, false)
        }
    }

    private static func read(_ url: URL, root: Root, target: Target, offset: Int,
                             resultBytes: Int, aroundLine: Int?, anchor: String) throws -> String {
        let extraction = try text(url, root: root, target: target, isSearch: aroundLine != nil)
        let contents = extraction.contents
        let start = readingOffset(contents, offset: offset, aroundLine: aroundLine, anchor: anchor)
        let remaining = contents.dropFirst(start)
        func encode(_ count: Int) throws -> String {
            let page = remaining.prefix(count)
            let end = start + page.count
            let hasNext = page.endIndex < remaining.endIndex
            var result: [String: Any] = ["path": target.path, "source": target.source.name, "text": String(page),
                                        "next_offset": hasNext ? end as Any : NSNull(), "truncated": hasNext]
            if aroundLine != nil { result["offset"] = start }
            if extraction.truncated { result["document_truncated"] = true }
            if extraction.omittedPDFPages > 0 { result["skipped_pdf_scan_pages"] = extraction.omittedPDFPages }
            return try toolJSON(result)
        }
        var high = min(remaining.count, 6_000)
        let full = try encode(high)
        guard full.utf8.count > resultBytes, high > 1 else { return full }
        var low = 2
        var best = try encode(1)
        while low <= high {
            let middle = (low + high) / 2
            let candidate = try encode(middle)
            if candidate.utf8.count <= resultBytes {
                best = candidate
                low = middle + 1
            } else {
                high = middle - 1
            }
        }
        return best
    }

    private struct Position: Codable {
        let source: String
        let components: [String]
        let line: Int

        init(_ target: Target, line: Int = 0) {
            source = target.source.id
            components = target.components
            self.line = line
        }
    }

    private struct Cursor: Codable {
        let signature: String
        let position: Position
    }

    private static func search(targets: [Target], query: String, cursor: String, localURL: URL) throws -> Result {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, query.utf8.count <= 1024 else {
            throw NoikosError("Укажите искомый текст длиной до 1024 байт.")
        }
        let scope = try JSONEncoder().encode([query] + targets.map(\.path))
        let signature = Data(SHA256.hash(data: scope)).base64EncodedString()
        var startingIndex = 0
        var resume: Position?
        if !cursor.isEmpty {
            guard cursor.utf8.count <= 16_384, let data = Data(base64Encoded: cursor),
                  let decoded = try? JSONDecoder().decode(Cursor.self, from: data), decoded.signature == signature,
                  let index = targets.firstIndex(where: { $0.source.id == decoded.position.source }),
                  decoded.position.components.starts(with: targets[index].components),
                  decoded.position.components.allSatisfy(validComponent), decoded.position.line >= 0 else {
                throw NoikosError("Указатель поиска недействителен. Запустите поиск без cursor.")
            }
            startingIndex = index
            resume = decoded.position
        }

        var search = SearchPage(query: query, resume: resume)
        var opened: Set<String> = []
        var unavailable: Set<String> = []
        var problems: [[String: String]] = []
        for target in targets.dropFirst(startingIndex) {
            try Task.checkCancellation()
            do {
                try withSource(target.source, localURL: localURL) { root in
                    let url = try selection(root, target: target)
                    let kind: DocumentSource.Kind = try url.resourceValues(forKeys: itemKeys).isDirectory == true ? .folder : .file
                    try search.visit(url, kind: kind, root: root, target: target, isTop: true)
                }
                opened.insert(target.source.id)
            } catch is CancellationError { throw CancellationError() }
            catch {
                if error is UnavailableSource || target.components.isEmpty { unavailable.insert(target.source.id) }
                problems.append(["source": target.source.name, "path": target.path,
                                 "message": "Не удалось открыть. Проверьте доступ в Finder."])
            }
            if search.next != nil { break }
            search.resume = nil
        }

        let next = try search.next.map {
            try JSONEncoder().encode(Cursor(signature: signature, position: $0)).base64EncodedString()
        }
        var response: [String: Any] = [
            "matches": search.matches, "next_cursor": next.map { $0 as Any } ?? NSNull(), "truncated": next != nil,
            "skipped_cloud_files": search.skippedCloud, "skipped_unreadable_items": search.skippedUnreadable,
            "skipped_pdf_scan_pages": search.skippedPDFPages,
            "partial": next != nil || search.skippedCloud > 0 || search.skippedUnreadable > 0
                || search.skippedPDFPages > 0 || !problems.isEmpty
        ]
        if !problems.isEmpty { response["unavailable"] = problems }
        return try Result(json: toolJSON(response), openedSources: opened, unavailableSources: unavailable)
    }

    private struct SearchPage {
        var query: String
        var resume: Position?
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        var next: Position?
        var matches: [[String: Any]] = []
        var skippedCloud = 0
        var skippedUnreadable = 0
        var skippedPDFPages = 0
        private var visited = 0
        private var bytes = 0
        private let entryLimit = 1_000
        private let byteLimit = 16_000_000
        private let matchLimit = 12

        init(query: String, resume: Position?) {
            self.query = query
            self.resume = resume
        }

        mutating func visit(_ url: URL, kind: DocumentSource.Kind, root: Root, target: Target, isTop: Bool = false) throws {
            try Task.checkCancellation()
            let components = target.components
            let position = resume
            let resumeParts = position?.components ?? []
            let before = position != nil && components.lexicographicallyPrecedes(resumeParts, by: ordered)
            if before && !resumeParts.starts(with: components) { return }
            if !before {
                if visited > 0 && (visited >= entryLimit || bytes >= byteLimit || ContinuousClock.now >= deadline || matches.count >= matchLimit) {
                    next = Position(target)
                    return
                }
                visited += 1
            }
            if kind == .file {
                guard !before else { return }
                let firstLine = position.flatMap { $0.components == components ? $0.line : nil } ?? 0
                try visitFile(url, root: root, target: target, firstLine: firstLine)
                return
            }
            do {
                let directory = try children(url, root: root, target: target)
                skippedUnreadable += directory.unreadable
                for entry in directory.entries {
                    try visit(entry.url, kind: entry.kind, root: root, target: target.child(entry.name))
                    if next != nil { break }
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                if isTop { throw error }
                skippedUnreadable += 1
            }
        }

        private mutating func visitFile(_ url: URL, root: Root, target: Target, firstLine: Int) throws {
            let name = target.components.last ?? target.source.name
            if firstLine == 0, name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                matches.append(["path": target.path, "source": target.source.name, "kind": "name", "text": name])
                if matches.count == matchLimit {
                    if canRead(url) { next = Position(target, line: 1) }
                    return
                }
            }
            guard canRead(url) else { return }
            do {
                let metadata = try url.resourceValues(forKeys: fileKeys)
                guard try canSearchLocally(url, info: metadata) else {
                    skippedCloud += 1
                    return
                }
                let size = max(0, metadata.fileSize ?? 0)
                guard size <= (documentExtensions.contains(url.pathExtension.lowercased()) ? documentLimit : textLimit) else {
                    skippedUnreadable += 1
                    return
                }
                bytes += size
                let extraction = try autoreleasepool { try text(url, root: root, target: target, isSearch: true) }
                skippedPDFPages += extraction.omittedPDFPages
                let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
                let query = query
                let budget = matchLimit - matches.count
                var fileMatches: [[String: Any]] = []
                var nextLine: Int?
                var line = 0
                extraction.contents.enumerateLines { value, stop in
                    line += 1
                    if Task.isCancelled { stop = true; return }
                    guard line >= firstLine, let range = value.range(of: query, options: options) else { return }
                    let snippet = String(value[..<range.lowerBound].suffix(75)) + String(value[range.lowerBound...].prefix(175))
                    fileMatches.append(["path": target.path, "source": target.source.name, "kind": "content",
                                        "line": line, "text": snippet])
                    if fileMatches.count == budget {
                        nextLine = line + 1
                        stop = true
                    }
                }
                try Task.checkCancellation()
                matches.append(contentsOf: fileMatches)
                if let nextLine { next = Position(target, line: nextLine) }
            } catch is CancellationError { throw CancellationError() }
            catch { skippedUnreadable += 1 }
        }
    }
}
