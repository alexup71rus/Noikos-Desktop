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

    func download(_ pack: CompanionModelPack) async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (file, response) = try await session.download(from: pack.download.url)
        defer { try? FileManager.default.removeItem(at: file) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw LiveCharacterError("Сервер не отдал файл модели. Попробуйте скачать её позже.")
        }
        try install(pack, file: file)
    }

    func install(_ pack: CompanionModelPack, file: URL) throws {
        let expected = pack.download
        guard try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == expected.bytes,
              SHA256.hash(data: try Data(contentsOf: file, options: .mappedIfSafe))
                .map({ String(format: "%02x", $0) }).joined() == expected.sha256 else {
            throw LiveCharacterError("Файл модели повреждён. Скачайте его заново.")
        }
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
        for entry in archive {
            let path = entry.type == .directory && entry.path.hasSuffix("/") ? String(entry.path.dropLast()) : entry.path
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            guard components.first == Substring(pack.directory),
                  !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
                  !path.contains("\\"), entry.type != .symlink else {
                throw LiveCharacterError("В архиве обнаружен недопустимый путь к файлу.")
            }
            if !exportFolder.isEmpty {
                let exportPath = "\(pack.directory)/\(exportFolder)/"
                guard path.hasPrefix(exportPath), !path.hasSuffix(".cmo3"), !path.hasSuffix(".psd2live.json") else { continue }
            }
            let output = stagingRoot.appending(path: path)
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
        if let rows = pack.spriteRows {
            _ = try CompanionSprite.atlas(at: url, rows: rows)
        } else {
            try LiveCharacter.validatePack(url)
        }
    }

    private func folder(_ pack: CompanionModelPack) -> URL {
        root.appending(path: pack.directory, directoryHint: .isDirectory)
    }
}
