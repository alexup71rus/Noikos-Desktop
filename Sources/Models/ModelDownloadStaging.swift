import Foundation

struct PausedModelDownload: Identifiable {
    let model: ModelFile
    let bytes: Int64

    var id: String { model.id }
    var formattedBytes: String { ModelFile.format(bytes) }
}

struct ModelDownloadStaging {
    let modelDirectory: URL
    let createRoot: Bool

    init(modelDirectory: URL, createRoot: Bool = true) {
        self.modelDirectory = modelDirectory
        self.createRoot = createRoot
    }
    private var root: URL { modelDirectory.appendingPathComponent(".staging", isDirectory: true) }
    private let files = FileManager.default

    func prepare(_ model: ModelFile) throws {
        guard Self.valid(model) else { throw SuperGemError("Неверные данные загрузки модели.") }
        let folder = directory(for: model)
        if createRoot { try files.createDirectory(at: modelDirectory, withIntermediateDirectories: true) }
        guard ModelFolders.accessible(modelDirectory) else { throw SuperGemError("Папка моделей недоступна.") }
        for directory in [root, folder] {
            if !files.fileExists(atPath: directory.path) {
                try files.createDirectory(at: directory, withIntermediateDirectories: false)
            }
            guard Self.isDirectory(directory) else { throw SuperGemError("Папка загрузки модели недоступна.") }
        }
        let metadata = manifest(in: folder)
        if let values = try? metadata.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) {
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  let stored = storedModel(in: folder), stored.id == model.id else {
                throw SuperGemError("Файл состояния загрузки модели недоступен.")
            }
            if stored == model { return }
        }
        // Stage on the selected volume even when macOS cannot allocate a replacement directory.
        let temporary = folder.appendingPathComponent(".model-\(UUID().uuidString).tmp")
        let data = try JSONEncoder().encode(model)
        try data.write(to: temporary, options: .withoutOverwriting)
        if rename(temporary.path, metadata.path) != 0 {
            let code = errno
            try? files.removeItem(at: temporary)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    func partialURL(for model: ModelFile, sha256: String) -> URL {
        directory(for: model).appendingPathComponent(sha256 + ".partial")
    }

    func discard(_ model: ModelFile) throws {
        guard Self.valid(model), Self.isDirectory(modelDirectory), Self.isDirectory(root) else { return }
        let folder = directory(for: model)
        guard let stored = storedModel(in: folder), stored.id == model.id else { return }
        for asset in stored.assets {
            let url = partialURL(for: stored, sha256: asset.sha256)
            if let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
               values.isRegularFile == true, values.isSymbolicLink != true {
                try files.removeItem(at: url)
            }
        }
        try files.removeItem(at: manifest(in: folder))
        if try files.contentsOfDirectory(atPath: folder.path).isEmpty { try files.removeItem(at: folder) }
    }

    func discardAll() -> [String] {
        var failures: [String] = []
        do {
            let values = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else {
                throw SuperGemError("Папка незавершённых загрузок недоступна.")
            }
            for folder in try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            where ModelAsset.validSHA256(folder.lastPathComponent) {
                do {
                    guard Self.isDirectory(folder) else {
                        throw SuperGemError("Папка загрузки «\(folder.lastPathComponent)» недоступна.")
                    }
                    guard let model = storedModel(in: folder), model.id == folder.lastPathComponent else { continue }
                    try discard(model)
                } catch {
                    failures.append(error.localizedDescription)
                }
            }
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
        } catch {
            failures.append(error.localizedDescription)
        }
        return failures
    }

    func restore() -> [PausedModelDownload] {
        guard Self.isDirectory(modelDirectory), Self.isDirectory(root),
              let entries = try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
        return entries.compactMap { folder in
            guard let model = storedModel(in: folder), model.id == folder.lastPathComponent else { return nil }
            return recover(model)
        }.sorted { $0.model.title.localizedStandardCompare($1.model.title) == .orderedAscending }
    }

    func recover(_ model: ModelFile) -> PausedModelDownload? {
        guard Self.valid(model), Self.isDirectory(modelDirectory), Self.isDirectory(root),
              Self.isDirectory(directory(for: model)) else { return nil }
        let bytes = model.assets.filter { !$0.isInstalled(in: modelDirectory) }
            .reduce(Int64.zero) { $0 + savedBytes(for: $1, in: model) }
        return bytes > 0 ? PausedModelDownload(model: model, bytes: bytes) : nil
    }

    func savedBytes(for asset: ModelAsset, in model: ModelFile) -> Int64 {
        let url = partialURL(for: model, sha256: asset.sha256)
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size > 0, Int64(size) <= asset.size,
              let file = try? FileHandle(forReadingFrom: url) else { return 0 }
        defer { try? file.close() }
        let prefix = asset.format.header.prefix(size)
        return (try? file.read(upToCount: prefix.count)) == prefix ? Int64(size) : 0
    }

    @MainActor func fetch(_ asset: ModelAsset, for model: inout ModelFile, offset: Int64,
                          configuration: URLSessionConfiguration,
                          update: @escaping @Sendable (Int64) -> Void) async throws {
        let partial = partialURL(for: model, sha256: asset.sha256)
        do {
            try await AssetTransfer.fetch(from: asset.downloadURL, size: asset.size, to: partial, offset: offset,
                                          configuration: configuration, update: update)
        } catch let error as TransferError where error.isMissingFile {
            let relocated = try? await HuggingFace.relocatedAsset(asset, configuration: configuration)
            try Task.checkCancellation()
            guard let relocated else { throw error }
            let refreshed = model.refreshingPath(from: relocated)
            try prepare(refreshed)
            model = refreshed
            let saved = savedBytes(for: relocated, in: refreshed)
            try await AssetTransfer.fetch(from: relocated.downloadURL, size: relocated.size, to: partial, offset: saved,
                                          configuration: configuration, update: update)
        }
    }

    private func directory(for model: ModelFile) -> URL {
        root.appendingPathComponent(model.id, isDirectory: true)
    }

    private func manifest(in directory: URL) -> URL {
        directory.appendingPathComponent("model.json")
    }

    private func storedModel(in folder: URL) -> ModelFile? {
        let url = manifest(in: folder)
        guard Self.isDirectory(folder),
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? 0) <= 64_000,
              let data = try? Data(contentsOf: url), let model = try? JSONDecoder().decode(ModelFile.self, from: data),
              Self.valid(model) else { return nil }
        return model
    }

    static func isDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return values.isDirectory == true && values.isSymbolicLink != true
    }

    static func valid(_ model: ModelFile) -> Bool {
        !model.isLiteRT && !model.isReferenced && model.referencedProjector == nil
            && HuggingFace.validRepository(model.repo) && model.projection?.sha256 != model.sha256
            && model.assets.allSatisfy {
                (24..<1_000_000_000_000).contains($0.size) && $0.hasValidSHA256
                    && HuggingFace.validAssetPath($0.file)
            }
    }
}
