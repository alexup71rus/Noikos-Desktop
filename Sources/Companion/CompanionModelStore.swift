import CryptoKit
import Foundation
import ZIPFoundation

struct CompanionModelStore: Sendable {
    let root: URL

    init(root: URL = DesktopPaths.root.appending(path: "Live2D/v1", directoryHint: .isDirectory)) {
        self.root = root
    }

    func entryURL(_ pack: CompanionModelPack) -> URL {
        folder(pack).appending(path: pack.entryPath)
    }

    func isInstalled(_ pack: CompanionModelPack) -> Bool {
        (try? validate(pack, at: entryURL(pack))) != nil
    }

    func download(_ pack: CompanionModelPack, progress: @escaping @Sendable (Double) async -> Void = { _ in }) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        if pack.isFrames {
            try await downloadFrames(pack, session: session, progress: progress)
            return
        }
        if let ranges = pack.exportRanges {
            try await downloadExport(pack, ranges: ranges, session: session, progress: progress)
            return
        }
        let (file, response) = try await session.download(from: pack.download.url)
        defer { try? FileManager.default.removeItem(at: file) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw LiveCharacterError("Сервер не отдал файл модели. Попробуйте скачать её позже.")
        }
        try install(pack, file: file)
    }

    private func downloadExport(_ pack: CompanionModelPack, ranges: [CompanionModelExportRange],
                                session: URLSession, progress: @Sendable (Double) async -> Void) async throws {
        let fs = FileManager.default
        let file = fs.temporaryDirectory.appending(path: "live2d-\(UUID().uuidString).zip")
        guard fs.createFile(atPath: file.path, contents: nil) else {
            throw LiveCharacterError("Не удалось создать временный файл модели.")
        }
        defer { try? fs.removeItem(at: file) }
        let archive = pack.download
        let totalBytes = pack.transferBytes
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        var receivedBytes = 0
        for range in ranges {
            try Task.checkCancellation()
            let data = try await range.fetch(from: archive.url, archiveSize: archive.bytes, session: session) { partial in
                await progress(Double(receivedBytes + partial) / Double(totalBytes))
            }
            try handle.seek(toOffset: UInt64(range.bytes.lowerBound))
            try handle.write(contentsOf: data)
            receivedBytes += data.count
            await progress(Double(receivedBytes) / Double(totalBytes))
        }
        try installVerified(pack, file: file)
    }

    private func downloadFrames(_ pack: CompanionModelPack, session: URLSession,
                                progress: @escaping @Sendable (Double) async -> Void) async throws {
        let files = pack.frameFiles
        let base = pack.download.url.deletingLastPathComponent()
        let fs = FileManager.default
        let stage = root.appending(path: ".install-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fs.removeItem(at: stage) }
        let targets = files.map { stage.appending(path: $0) }
        for directory in Set(targets.map { $0.deletingLastPathComponent() }) {
            try fs.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            var completed = 0
            for index in files.indices {
                if index >= 6 {
                    try await group.next()
                    completed += 1
                    if completed.isMultiple(of: 4) { await progress(Double(completed) / Double(files.count)) }
                }
                try Task.checkCancellation()
                let source = base.appending(path: files[index])
                let target = targets[index]
                group.addTask { try await Self.fetchFrame(from: source, to: target, session: session) }
            }
            try await group.waitForAll()
        }
        try installFrames(pack, from: stage)
    }

    private static func fetchFrame(from source: URL, to target: URL, session: URLSession) async throws {
        for attempt in 0...2 {
            try Task.checkCancellation()
            do {
                let (data, response) = try await session.data(from: source)
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      (1...2_000_000).contains(data.count) else { throw URLError(.badServerResponse) }
                try data.write(to: target)
                return
            } catch let error as URLError where attempt < 2 && error.code != .cancelled {
                try await Task.sleep(for: .milliseconds(350 * (attempt + 1)))
            }
        }
    }

    func installFrames(_ pack: CompanionModelPack, from stage: URL) throws {
        let expected = pack.download
        var digest = SHA256(), bytes = 0
        // Hash each file first, so that shifting bytes between adjacent frames can't give the same digest.
        for path in pack.frameFiles {
            try Task.checkCancellation()
            let data = try Data(contentsOf: stage.appending(path: path), options: .mappedIfSafe)
            bytes += data.count
            digest.update(data: Data(SHA256.hash(data: data)))
        }
        guard pack.isFrames, bytes == expected.bytes,
              digest.finalize().map({ String(format: "%02x", $0) }).joined() == expected.sha256 else {
            throw LiveCharacterError("Не все кадры загрузились правильно. Скачайте модель заново.")
        }
        try validate(pack, at: stage.appending(path: pack.entryPath))
        try Task.checkCancellation()
        try publish(pack, model: stage)
    }

    func install(_ pack: CompanionModelPack, file: URL) throws {
        let expected = pack.download
        guard try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == expected.bytes,
              SHA256.hash(data: try Data(contentsOf: file, options: .mappedIfSafe))
                .map({ String(format: "%02x", $0) }).joined() == expected.sha256 else {
            throw LiveCharacterError("Файл модели повреждён. Скачайте его заново.")
        }
        try installVerified(pack, file: file)
    }

    private func installVerified(_ pack: CompanionModelPack, file: URL) throws {
        try Task.checkCancellation()
        let fs = FileManager.default
        let stagingRoot = root.appending(path: ".install-\(UUID().uuidString)", directoryHint: .isDirectory)
        let model = stagingRoot.appending(path: pack.directory, directoryHint: .isDirectory)
        try fs.createDirectory(at: model, withIntermediateDirectories: true)
        defer { try? fs.removeItem(at: stagingRoot) }
        let entry = model.appending(path: pack.entryPath)
        if pack.spriteRows != nil {
            try fs.copyItem(at: file, to: entry)
        } else {
            try extract(pack, from: file, into: stagingRoot)
        }
        try validate(pack, at: entry)
        try Task.checkCancellation()
        try publish(pack, model: model)
    }

    private func publish(_ pack: CompanionModelPack, model: URL) throws {
        let fs = FileManager.default
        let destination = folder(pack)
        if fs.fileExists(atPath: destination.path) {
            _ = try fs.replaceItemAt(destination, withItemAt: model)
        } else {
            try fs.moveItem(at: model, to: destination)
        }
    }

    private func extract(_ pack: CompanionModelPack, from file: URL, into stagingRoot: URL) throws {
        let archive = try Archive(url: file, accessMode: .read)
        let exportFolder = (pack.entryPath as NSString).deletingLastPathComponent
        let excludedSuffixes = pack.exportRanges == nil
            ? [".cmo3", ".psd2live.json"]
            : [".webp", ".webp.report.json", ".can3", ".cmo3", ".psd2live.json", ".vtube.json"]
        for entry in archive {
            try Task.checkCancellation()
            let path = entry.type == .directory && entry.path.hasSuffix("/") ? String(entry.path.dropLast()) : entry.path
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            guard pack.hasFlatArchive || components.first == Substring(pack.directory),
                  !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
                  !path.contains("\\"), entry.type != .symlink else {
                throw LiveCharacterError("В архиве обнаружен недопустимый путь к файлу.")
            }
            if !exportFolder.isEmpty {
                let exportPath = "\(pack.directory)/\(exportFolder)/"
                guard path.hasPrefix(exportPath), !excludedSuffixes.contains(where: { path.hasSuffix($0) }) else { continue }
            }
            let base = pack.hasFlatArchive ? stagingRoot.appending(path: pack.directory) : stagingRoot
            let output = base.appending(path: path)
            guard try archive.extract(entry, to: output) == entry.checksum else {
                throw LiveCharacterError("Не удалось распаковать модель. Скачайте её заново.")
            }
        }
    }

    func remove(_ pack: CompanionModelPack) throws {
        let fs = FileManager.default
        let destination = folder(pack)
        if fs.fileExists(atPath: destination.path) { try fs.removeItem(at: destination) }
    }

    private func validate(_ pack: CompanionModelPack, at url: URL) throws {
        if pack.isFrames {
            try CompanionFrames.validateInstalled(pack, manifest: url)
        } else if pack.spriteRows != nil {
            _ = try CompanionSprite.atlas(at: url, pack: pack)
        } else {
            try LiveCharacter.validatePack(url)
        }
    }

    private func folder(_ pack: CompanionModelPack) -> URL {
        root.appending(path: pack.directory, directoryHint: .isDirectory)
    }
}
