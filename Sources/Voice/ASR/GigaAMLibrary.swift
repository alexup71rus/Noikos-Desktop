import Combine
import CryptoKit
import Foundation

struct GigaAMFiles: Sendable {
    struct Asset: Sendable {
        let name: String
        let bytes: Int64
        let digest: String

        var url: URL {
            URL(string: "https://huggingface.co/nocmt/GigaAM-v3-E2E-CTC-int8-ONNX/resolve/0928919f7df949871b507e16497b9e8cff7d0c6b/" + name)!
        }

        func verify(in directory: URL) throws {
            let url = directory.appending(path: name)
            guard exists(in: directory) else { throw VoiceModelError.invalidDownload }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var sha = SHA256()
            while let block = try handle.read(upToCount: 1_048_576), !block.isEmpty {
                try Task.checkCancellation()
                sha.update(data: block)
            }
            let actual = sha.finalize().map { String(format: "%02x", $0) }.joined()
            guard actual == digest else { throw VoiceModelError.invalidDownload }
        }

        func exists(in directory: URL) -> Bool {
            let url = directory.appending(path: name)
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            else { return false }
            return values.isRegularFile == true && values.isSymbolicLink == false && values.fileSize.map(Int64.init) == bytes
        }
    }

    static let directoryName = "gigaam-v3-e2e-ctc-int8"
    static let model = Asset(name: "model.int8.onnx", bytes: 224_893_668,
                             digest: "784d77aaa7a0899a247e72c71d667792087ee4dec985db1f57961767a5f6014f")
    static let tokens = Asset(name: "tokens.txt", bytes: 2_007,
                              digest: "142de7570b3de5b3035ce111a89c228e80e6085273731d944093ddf24fa539cd")
    private static let stagingPrefix = ".download-"
    let root: URL

    init(root: URL = DesktopPaths.recognitionRoot) { self.root = root }

    var directory: URL { root.appending(path: Self.directoryName, directoryHint: .isDirectory) }
    var installed: Bool { Self.model.exists(in: directory) && Self.tokens.exists(in: directory) }

    func download(progress: @escaping @Sendable (Double) -> Void) async throws {
        let files = FileManager.default
        let staging = root.appending(path: Self.stagingPrefix + UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: staging) }
        for asset in [Self.tokens, Self.model] {
            let response = try await VoiceDownload.get(asset.url, to: staging.appending(path: asset.name), size: asset.bytes) { value in
                if asset.name == Self.model.name { progress(value) }
            }
            guard let response = response as? HTTPURLResponse else { throw VoiceModelError.invalidDownload }
            guard (200..<300).contains(response.statusCode) else { throw VoiceModelError.downloadFailed(response.statusCode) }
            try asset.verify(in: staging)
        }
        try Task.checkCancellation()
        guard !installed else { return }
        if files.fileExists(atPath: directory.path) { try files.removeItem(at: directory) }
        do { try files.moveItem(at: staging, to: directory) }
        catch { if !installed { throw error } }
    }

    @MainActor
    func makeInput() -> TinyASRInput {
        let worker = TinyASRWorker(engineName: "GigaAM") { _, automatic in
            try GigaAMUtterance(runtime: GigaAMRuntime(files: self), automatic: automatic)
        }
        return TinyASRInput(worker: worker) { language in
            guard VoiceRecognizer.gigaAM.supports(language: language) else {
                throw NoikosError("GigaAM поддерживает русский язык.")
            }
            guard installed else { throw NoikosError("Скачайте GigaAM в настройках голоса.") }
            return "ru"
        }
    }

    func cleanOrphanedDownloads(now: Date = Date()) {
        let files = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        guard let entries = try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: keys) else { return }
        for entry in entries {
            let name = entry.lastPathComponent
            guard name.hasPrefix(Self.stagingPrefix), UUID(uuidString: String(name.dropFirst(Self.stagingPrefix.count))) != nil,
                  let values = try? entry.resourceValues(forKeys: Set(keys)),
                  values.isDirectory == true, values.isSymbolicLink == false,
                  let modified = values.contentModificationDate, now.timeIntervalSince(modified) >= 86_400 else { continue }
            try? files.removeItem(at: entry)
        }
    }
}

@MainActor
final class GigaAMLibrary: ObservableObject {
    let files: GigaAMFiles
    @Published private(set) var installed: Bool
    @Published private(set) var progress: Double?
    @Published private(set) var error: String?
    private var downloadTask: Task<Void, Never>?

    init(files: GigaAMFiles = GigaAMFiles()) {
        self.files = files
        installed = files.installed
    }

    func download() {
        guard downloadTask == nil, !installed else { return }
        progress = 0
        error = nil
        downloadTask = Task { [weak self, files] in
            defer {
                self?.downloadTask = nil
                self?.progress = nil
                self?.installed = files.installed
            }
            do {
                try await files.download { [weak self] value in
                    Task { @MainActor [weak self] in
                        guard let self, let progress = self.progress else { return }
                        self.progress = max(progress, value)
                    }
                }
            } catch is CancellationError {
                // Cancellation leaves the selected engine and existing files alone.
            } catch {
                self?.error = error.localizedDescription
            }
        }
    }

    func cancelDownload() { downloadTask?.cancel() }

    func refreshFromDisk() { installed = files.installed }

    @discardableResult
    func remove() -> Bool {
        guard downloadTask == nil else { return false }
        error = nil
        do {
            if FileManager.default.fileExists(atPath: files.directory.path) {
                try FileManager.default.removeItem(at: files.directory)
            }
            installed = false
            return true
        } catch {
            installed = files.installed
            self.error = error.localizedDescription
            return false
        }
    }
}
