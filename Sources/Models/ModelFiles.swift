import Foundation
import CryptoKit

extension FileHandle {
    func sha256FromStart() throws -> String {
        try seek(toOffset: 0)
        var hash = SHA256()
        // Foundation can retain autoreleased read buffers for the entire detached task.
        // Drain each chunk before reading the next one, even for multi-GB downloads.
        while true {
            try Task.checkCancellation()
            let finished = try autoreleasepool {
                guard let block = try read(upToCount: 2 * 1024 * 1024), !block.isEmpty else { return true }
                hash.update(data: block)
                return false
            }
            if finished { break }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

struct ModelProjector: Codable, Hashable, Sendable {
    fileprivate(set) var file: String
    let size: Int64
    let sha256: String
}

struct ModelAsset: Sendable {
    enum Format: String {
        case gguf, litertlm

        var title: String { self == .gguf ? "GGUF" : "LiteRT-LM" }
        var header: Data { Data((self == .gguf ? "GGUF" : "LITERTLM").utf8) }
    }

    let repo: String
    let file: String
    let size: Int64
    let sha256: String
    var format: Format { file.lowercased().hasSuffix(".litertlm") ? .litertlm : .gguf }

    var hasValidSHA256: Bool { Self.validSHA256(sha256) }

    func matches(_ candidate: ModelAsset) -> Bool {
        repo.caseInsensitiveCompare(candidate.repo) == .orderedSame
            && hasValidSHA256 && sha256 == candidate.sha256 && size == candidate.size
            && format == .gguf && HuggingFace.validAssetPath(candidate.file)
    }

    static func validSHA256(_ sha256: String) -> Bool {
        sha256.utf8.count == 64 && sha256.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    func localURL(in directory: URL) -> URL { directory.appendingPathComponent(sha256 + "." + format.rawValue) }
    var downloadURL: URL { URL(string: "https://huggingface.co")!.appending(path: repo).appending(path: "resolve/main").appending(path: file) }
    func isInstalled(in directory: URL) -> Bool {
        guard hasValidSHA256 else { return false }
        let localURL = localURL(in: directory)
        guard let values = try? localURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink != true, values.fileSize == Int(exactly: size),
              let handle = try? FileHandle(forReadingFrom: localURL) else { return false }
        defer { try? handle.close() }
        let header = format.header
        return (try? handle.read(upToCount: header.count)) == header
    }

    func verify(at url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard try handle.seekToEnd() == size else { throw ModelIntegrityError.incomplete }
        try handle.seek(toOffset: 0)
        let header = format.header
        guard try handle.read(upToCount: header.count) == header else { throw ModelIntegrityError.invalidFormat(format) }
        guard try handle.sha256FromStart() == sha256 else { throw ModelIntegrityError.checksum }
    }
}

struct ModelFile: Identifiable, Codable, Hashable, Sendable {
    let title: String
    let repo: String
    private(set) var file: String
    let size: Int64
    let sha256: String
    var family: ModelFamily
    var projector: ModelProjector? = nil
    var referencedWeight: ReferencedGGUF? = nil
    var referencedProjector: ReferencedGGUF? = nil
    var installedDirectory: URL? = nil
    // Only files discovered in the active folder have a projector policy.
    enum FolderProjector: String, Codable, Sendable { case automatic, manual }
    var folderProjector: FolderProjector? = nil
    var isDiscovered: Bool { folderProjector != nil }
    var isReferenced: Bool { referencedWeight != nil }
    var id: String { sha256 }
    var downloadSize: Int64 { size + (projector?.size ?? 0) }
    var formattedSize: String { Self.format(downloadSize) }
    var formattedWeightSize: String { Self.format(size) }
    var formattedProjectorSize: String? { projector.map { Self.format($0.size) } }
    var formattedInstalledSize: String { Self.format(size + (projectorURL == nil ? 0 : (projector?.size ?? 0))) }
    var downloadURL: URL { weight.downloadURL }
    var localURL: URL { referencedWeight?.url ?? weight.localURL(in: installedDirectory ?? Self.directory) }
    var projectorURL: URL? { projectorURL(in: installedDirectory ?? Self.directory) }
    var isAvailable: Bool {
        referencedWeight?.isAvailable ?? weight.isInstalled(in: installedDirectory ?? Self.directory)
    }
    var requiresDownload: Bool { !isReferenced && (!isAvailable || (projector != nil && projectorURL == nil)) }
    func projectorURL(in directory: URL) -> URL? {
        if let referencedProjector { return referencedProjector.isAvailable ? referencedProjector.url : nil }
        return projection.flatMap { $0.isInstalled(in: directory) ? $0.localURL(in: directory) : nil }
    }
    var weight: ModelAsset { .init(repo: repo, file: file, size: size, sha256: sha256) }
    var projection: ModelAsset? {
        projector.map { .init(repo: repo, file: $0.file, size: $0.size, sha256: $0.sha256) }
    }
    var assets: [ModelAsset] { [weight] + (projection.map { [$0] } ?? []) }

    func refreshingPath(from candidate: ModelAsset) -> Self {
        var result = self
        if weight.matches(candidate) { result.file = candidate.file }
        else if projection?.matches(candidate) == true { result.projector?.file = candidate.file }
        return result
    }

    func refreshingPaths(from choice: ModelFile) -> Self {
        guard weight.matches(choice.weight) else { return self }
        var result = refreshingPath(from: choice.weight)
        if let candidate = choice.projection, projection?.matches(candidate) == true {
            result.projector?.file = candidate.file
        }
        return result
    }

    func restoringReferences() -> Self {
        var result = self
        result.referencedWeight = referencedWeight?.restored()
        result.referencedProjector = referencedProjector?.restored()
        return result
    }

    static var directory: URL {
        DesktopPaths.root.appendingPathComponent("Models", isDirectory: true)
    }

    static func format(_ bytes: Int64) -> String {
        bytes.formatted(.byteCount(style: .file).locale(Locale(identifier: "ru_RU")))
    }

    var isLiteRT: Bool { weight.format == .litertlm }
    var displayName: String {
        let catalogFile = isReferenced ? file : Self.knownModels.first { $0.id == id }?.file ?? file
        return title + RecommendedModels.current.displaySuffix(for: catalogFile)
    }

    func contentDescription(vision: Bool) -> String {
        RecommendedModels.current.contentDescription(vision: vision, family: family)
    }

    static let featured = RecommendedModels.current.featured
    static let knownModels = RecommendedModels.current.models
}

struct ReferencedGGUF: Codable, Hashable, Sendable {
    let url: URL
    let bookmark: Data?
    let identity: Identity

    struct Identity: Codable, Hashable, Sendable {
        let size: Int64
        let modification: Date
        let inode: UInt64?
        let device: UInt64?

        init(_ url: URL) throws {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = (attributes[.size] as? NSNumber)?.int64Value, size >= 24,
                  let modification = attributes[.modificationDate] as? Date else {
                throw NoikosError("Выберите обычный файл GGUF.")
            }
            self.size = size
            self.modification = modification
            inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
            device = (attributes[.systemNumber] as? NSNumber)?.uint64Value
        }
    }

    static func isBlob(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        return name.hasPrefix("sha256-") && ModelAsset.validSHA256(String(name.dropFirst(7)))
    }

    init(_ url: URL) throws {
        let url = url.resolvingSymlinksInPath().standardizedFileURL
        guard url.isFileURL, url.pathExtension.lowercased() == "gguf" || Self.isBlob(url) else {
            throw NoikosError("Выберите файл .gguf или файл весов GGUF из папки blobs.")
        }
        self.url = url
        identity = try Identity(url)
        if Self.isBlob(url) {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            guard try handle.read(upToCount: 4) == ModelAsset.Format.gguf.header else {
                throw ModelIntegrityError.invalidFormat(.gguf)
            }
        }
        bookmark = try? url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    var isAvailable: Bool { (try? Identity(url)) == identity }

    func restored(home: URL = .homeDirectory) -> Self {
        guard !isAvailable else { return self }
        if let path = DesktopPaths.relocatedProjectPath(url.path, isDirectory: false, home: home),
           let moved = try? Self(URL(fileURLWithPath: path)), moved.identity == identity {
            return moved
        }
        guard let bookmark else { return self }
        var stale = false
        guard let resolved = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                      relativeTo: nil, bookmarkDataIsStale: &stale),
              let moved = try? Self(resolved), moved.identity == identity else { return self }
        return moved
    }

    func checksum() throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard try handle.read(upToCount: 4) == ModelAsset.Format.gguf.header else {
            throw ModelIntegrityError.invalidFormat(.gguf)
        }
        let digest = try handle.sha256FromStart()
        guard isAvailable else { throw NoikosError("Файл изменился во время проверки.") }
        return digest
    }
}

enum ModelIntegrityError: LocalizedError {
    case incomplete, invalidFormat(ModelAsset.Format), checksum

    var errorDescription: String? {
        switch self {
        case .incomplete: "Файл модели загружен не полностью."
        case .invalidFormat(let format): "Файл не в формате \(format.title)."
        case .checksum: "Контрольная сумма файла не совпала. Обновите результаты поиска."
        }
    }
}
