import Foundation

/// Only user files in the chosen library. They never become managed downloads.
struct ModelDiscovery {
    private struct Entry {
        let file: ReferencedGGUF
        let header: GGUFHeader
    }

    private(set) var models: [ModelFile] = []
    private(set) var issues: [String] = []
    private var digests: [URL: (ReferencedGGUF.Identity, String)] = [:]

    private mutating func digest(_ file: ReferencedGGUF) throws -> String {
        if let (identity, hash) = digests[file.url], identity == file.identity,
           identity.inode != nil, identity.device != nil { return hash }
        let value = try file.checksum()
        digests[file.url] = (file.identity, value)
        return value
    }

    init(directory: URL, managed: [ModelFile], cached: [ModelFile]) throws {
        for model in cached {
            if let file = model.referencedWeight { digests[file.url] = (file.identity, model.id) }
            if let file = model.referencedProjector, let hash = model.projector?.sha256 {
                digests[file.url] = (file.identity, hash)
            }
        }
        let excluded = Set(managed.flatMap(\.assets).map { $0.localURL(in: directory).path })
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        var failures: [String] = []
        guard let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { url, error in
                failures.append("\(url.lastPathComponent) — \(error.localizedDescription)")
                return !Task.isCancelled
            }) else { throw SuperGemError("Не удалось прочитать папку моделей.") }

        var weights: [Entry] = []
        var projectors: [URL: [Entry]] = [:]
        for case let entryURL as URL in files {
            try Task.checkCancellation()
            // Foundation enumerates /var as /private/var. Compare the same spelling without following file symlinks.
            let url = entryURL.standardizedFileURL
            let blob = ReferencedGGUF.isBlob(url)
            guard blob || url.pathExtension.lowercased() == "gguf", !excluded.contains(url.path) else { continue }
            do {
                let values = try url.resourceValues(forKeys: keys)
                guard values.isRegularFile == true, values.isSymbolicLink == false,
                      url.resolvingSymlinksInPath().standardizedFileURL.path == url.path else { continue }
                // Ollama also stores templates and other non-GGUF data as blobs.
                let file: ReferencedGGUF
                do { file = try ReferencedGGUF(url) }
                catch where blob { continue }
                let entry = try Entry(file: file, header: GGUFHeader(url: url))
                let type = entry.header.text("general.type")
                if type == "adapter" { continue }
                if entry.header.text("general.architecture") == "clip" || type == "mmproj" {
                    projectors[url.deletingLastPathComponent(), default: []].append(entry)
                } else {
                    weights.append(entry)
                }
            } catch {
                failures.append("\(url.lastPathComponent) — \(error.localizedDescription)")
            }
        }
        var positions: [String: Int] = [:]
        for entry in weights.sorted(by: { $0.file.url.path < $1.file.url.path }) {
            try Task.checkCancellation()
            let file = entry.file
            do {
                let info = try ModelMetadata.inspect(model: entry.header, projector: nil)
                let id = try digest(file)
                guard file.isAvailable else { continue }
                let name = file.url.deletingPathExtension().lastPathComponent
                let title = ReferencedGGUF.isBlob(file.url) || ModelAsset.validSHA256(name)
                    ? (entry.header.text("general.name") ?? name) : name
                var model = ModelFile(title: title, repo: "", file: file.url.lastPathComponent,
                                      size: file.identity.size, sha256: id, family: info.family,
                                      referencedWeight: file, folderProjector: .automatic)
                if let previous = cached.first(where: { $0.id == id && $0.folderProjector == .manual }) {
                    model.folderProjector = .manual
                    model.referencedProjector = previous.referencedProjector
                    model.projector = previous.projector
                } else {
                    let matches = projectors[file.url.deletingLastPathComponent(), default: []].filter {
                        ModelMetadata.supportsImages(model: entry.header, projector: $0.header, family: info.family)
                    }
                    if matches.count == 1, let projector = matches.first?.file {
                        do {
                            model.projector = try ModelProjector(file: projector.url.lastPathComponent,
                                size: projector.identity.size, sha256: digest(projector))
                            model.referencedProjector = projector
                        } catch {
                            failures.append("\(projector.url.lastPathComponent) — \(error.localizedDescription)")
                        }
                    } else if matches.count > 1 {
                        failures.append("\(name) — найдено несколько модулей зрения. Выберите модуль в меню модели.")
                    }
                }
                if let index = positions[id] {
                    // Prefer a complete pair when two copies contain the same weights.
                    if models[index].projectorURL == nil && model.projectorURL != nil { models[index] = model }
                } else {
                    positions[id] = models.count
                    models.append(model)
                }
            } catch {
                failures.append("\(file.url.lastPathComponent) — \(error.localizedDescription)")
            }
        }
        try Task.checkCancellation()
        issues = failures
    }
}
