import Combine
import CryptoKit
import Foundation

@MainActor
final class VoiceLibrary: ObservableObject {
    static let sileroID = "silero-v5-ru"
    static let sileroVoice = VoiceModel(id: sileroID, name: "Silero v5", languageCode: "ru_RU",
        languageName: "Русский", quality: "", sizeBytes: nil, speakers: SileroSynthesis.speakers,
        modelCardURL: URL(string: "https://github.com/snakers4/silero-models#text-to-speech"))
    @Published private(set) var catalog: [VoiceModel] = []
    @Published private(set) var installed: [VoiceModel] = []
    @Published private(set) var progress: [String: Double] = [:]
    @Published private(set) var installingSilero = false

    private let root: URL
    private let engineDirectory: URL
    private let session: URLSession
    private let piper = PiperSynthesis()
    private let silero = SileroSynthesis()
    // The synthesizer can unload while the app stays open. Cache only the fixed prompts,
    // never a user's words, model answers or a file on disk. Speed is applied at playback.
    private let cueAudio: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.countLimit = 12
        cache.totalCostLimit = 3 * 1024 * 1024
        return cache
    }()
    private var entries: [String: PiperCatalogEntry] = [:]
    private var downloadIDs: [String: UUID] = [:]

    var engineAvailable: Bool {
        FileManager.default.isExecutableFile(atPath: engineDirectory.appending(path: "piper").path)
    }

    init(root: URL? = nil, engineDirectory: URL? = nil) {
        self.root = root ?? DesktopPaths.root.appending(path: "Voices", directoryHint: .isDirectory)
        self.engineDirectory = engineDirectory ?? Self.defaultEngineDirectory
        self.session = URLSession(configuration: .ephemeral)
        reloadInstalled()
        if let data = try? Data(contentsOf: catalogCache), let cached = try? PiperCatalogEntry.decode(data) {
            setCatalog(cached)
        }
    }

    private static var defaultEngineDirectory: URL {
        let directory = Bundle.main.resourceURL?.appending(path: "VoicePiper", directoryHint: .isDirectory)
        if Bundle.main.bundleURL.pathExtension == "app", let directory { return directory }
        if let directory, FileManager.default.fileExists(atPath: directory.path) { return directory }
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Vendor/VoicePiper", directoryHint: .isDirectory)
    }

    private var catalogCache: URL { root.appending(path: "catalog.json") }

    func refreshCatalog() async throws {
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(from: PiperCatalogEntry.catalogURL)
        } catch {
            try Task.checkCancellation()
            throw error
        }
        try Self.check(response)
        try Task.checkCancellation()
        let loaded = try PiperCatalogEntry.decode(data)
        setCatalog(loaded)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? data.write(to: catalogCache, options: .atomic)
    }

    func install(_ model: VoiceModel) async throws {
        if model.id == Self.sileroID { try await installSilero(); return }
        guard engineAvailable else { throw VoiceModelError.unavailable }
        guard let entry = entries[model.id] else { throw VoiceModelError.missingDownload }
        guard downloadIDs[model.id] == nil else { throw VoiceModelError.busy }
        if installed.contains(where: { $0.id == model.id }) { return }
        let downloadID = UUID()
        downloadIDs[model.id] = downloadID
        progress[model.id] = 0
        defer {
            progress[model.id] = nil
            downloadIDs[model.id] = nil
        }

        let staging = try newStagingDirectory()
        defer { try? FileManager.default.removeItem(at: staging) }
        let config = staging.appending(path: "original.onnx.json")
        try await Self.download(entry.configURL, descriptor: entry.configFile, to: config)
        let configuration = try PiperVoiceConfiguration.load(from: config, prepareAt: staging.appending(path: "model.onnx.json"))
        try await Self.download(entry.modelURL, descriptor: entry.modelFile, to: staging.appending(path: "model.onnx")) { [weak self] fraction in
            Task { @MainActor in
                guard let self, self.downloadIDs[model.id] == downloadID else { return }
                self.progress[model.id] = max(self.progress[model.id] ?? 0, fraction)
            }
        }
        try await validateVoice(in: staging, speakerID: configuration.speakers.count > 1 ? 0 : nil)
        try Task.checkCancellation()
        try publish(entry.voice.updating(configuration: configuration), from: staging)
    }

    func importModel(from modelURL: URL, config configURL: URL? = nil) async throws -> VoiceModel {
        guard engineAvailable else { throw VoiceModelError.unavailable }
        let config = configURL ?? modelURL.appendingPathExtension("json")
        let staging = try newStagingDirectory()
        defer { try? FileManager.default.removeItem(at: staging) }
        let voice = try await Self.stageImport(modelURL, config: config, into: staging)
        try await validateVoice(in: staging, speakerID: voice.speakers.count > 1 ? 0 : nil)
        try Task.checkCancellation()
        try publish(voice, from: staging)
        return voice
    }

    func remove(_ model: VoiceModel) async throws {
        guard installed.contains(where: { $0.id == model.id }) else { return }
        guard downloadIDs[model.id] == nil else { throw VoiceModelError.busy }
        if model.id == Self.sileroID {
            try await silero.uninstall()
            reloadInstalled()
            return
        }
        await piper.stop(modelDirectory: modelFolder(for: model))
        try FileManager.default.trashItem(at: modelFolder(for: model), resultingItemURL: nil)
        reloadInstalled()
    }

    func prepare(_ modelID: String) {
        if modelID == Self.sileroID { Task { await silero.prepare() } }
    }

    func synthesize(_ text: String, modelID: String, speakerID: Int = 0) async throws -> Data {
        guard let model = installed.first(where: { $0.id == modelID }) else { throw VoiceModelError.invalidModel }
        guard model.speakers.contains(where: { $0.id == speakerID }) else { throw VoiceModelError.invalidSpeaker }
        try Task.checkCancellation()
        let key = VoiceCue.phrases.contains(text) ? "\(modelID)/\(speakerID)/\(text)" as NSString : nil
        if let key, let audio = cueAudio.object(forKey: key) { return audio as Data }
        let audio: Data
        if modelID == Self.sileroID {
            audio = try await silero.synthesize(text, speakerID: speakerID)
        } else {
            guard engineAvailable else { throw VoiceModelError.unavailable }
            audio = try await piper.synthesize(
                text, speakerID: model.speakers.count > 1 ? speakerID : nil,
                modelDirectory: modelFolder(for: model), engineDirectory: engineDirectory
            )
        }
        if let key { cueAudio.setObject(audio as NSData, forKey: key, cost: audio.count) }
        return audio
    }

    func stopSynthesis() async {
        await piper.stop()
        await silero.stop()
    }

    private func installSilero() async throws {
        guard downloadIDs[Self.sileroID] == nil else { throw VoiceModelError.busy }
        downloadIDs[Self.sileroID] = UUID()
        installingSilero = true
        defer {
            downloadIDs[Self.sileroID] = nil
            installingSilero = false
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [engineDirectory.deletingLastPathComponent().appending(path: "VoiceSilero/silero-bootstrap.sh").path]
        var env = ProcessInfo.processInfo.environment
        env["SUPERGEM_SILERO_DIR"] = DesktopPaths.sileroRoot.path
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let success: Bool = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { child in continuation.resume(returning: child.terminationStatus == 0) }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
        guard success, SileroSynthesis.available else {
            throw SuperGemError("Не удалось установить Silero. Проверьте подключение к интернету и свободное место на Mac.")
        }
        reloadInstalled()
    }

    private func modelFolder(for model: VoiceModel) -> URL {
        root.appending(path: model.id, directoryHint: .isDirectory)
    }

    private func setCatalog(_ loaded: [PiperCatalogEntry]) {
        entries = Dictionary(uniqueKeysWithValues: loaded.map { ($0.voice.id, $0) })
        catalog = loaded.map(\.voice).sorted(by: Self.sorted)
    }

    private func reloadInstalled() {
        cueAudio.removeAllObjects()
        let directories = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: .skipsHiddenFiles
        )) ?? []
        installed = directories.compactMap { folder -> VoiceModel? in
            guard let properties = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  properties.isDirectory == true, properties.isSymbolicLink == false,
                  let data = try? Data(contentsOf: folder.appending(path: "voice.json")),
                  let voice = try? JSONDecoder().decode(VoiceModel.self, from: data),
                  voice.id == folder.lastPathComponent, voice.id != Self.sileroID, PiperCatalogEntry.isSafeComponent(voice.id),
                  !voice.speakers.isEmpty,
                  FileManager.default.fileExists(atPath: folder.appending(path: "model.onnx").path),
                  FileManager.default.fileExists(atPath: folder.appending(path: "model.onnx.json").path) else { return nil }
            return voice
        }.sorted(by: Self.sorted)
        if SileroSynthesis.available { installed.insert(Self.sileroVoice, at: 0) }
    }

    private static func sorted(_ left: VoiceModel, _ right: VoiceModel) -> Bool {
        let language = left.languageName.localizedStandardCompare(right.languageName)
        if language != .orderedSame { return language == .orderedAscending }
        return left.id.localizedStandardCompare(right.id) == .orderedAscending
    }

    private func newStagingDirectory() throws -> URL {
        let directory = root.appending(path: ".install-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func publish(_ model: VoiceModel, from staging: URL) throws {
        try JSONEncoder().encode(model).write(to: staging.appending(path: "voice.json"), options: .atomic)
        try FileManager.default.moveItem(at: staging, to: modelFolder(for: model))
        reloadInstalled()
    }

    private func validateVoice(in directory: URL, speakerID: Int?) async throws {
        let temporaryPiper = PiperSynthesis()
        do {
            _ = try await temporaryPiper.synthesize("123.", speakerID: speakerID, modelDirectory: directory, engineDirectory: engineDirectory)
            await temporaryPiper.stop()
        } catch {
            await temporaryPiper.stop()
            throw error
        }
    }

    private nonisolated static func stageImport(_ modelURL: URL, config: URL, into staging: URL) async throws -> VoiceModel {
        let source = modelURL.resolvingSymlinksInPath()
        let properties = try source.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard modelURL.pathExtension.lowercased() == "onnx", properties.isRegularFile == true,
              let size = properties.fileSize, size > 0 else { throw VoiceModelError.invalidModel }
        let copiedConfig = staging.appending(path: "original.onnx.json")
        try FileManager.default.copyItem(at: config.resolvingSymlinksInPath(), to: copiedConfig)
        let configuration = try PiperVoiceConfiguration.load(
            from: copiedConfig, prepareAt: staging.appending(path: "model.onnx.json")
        )
        try Task.checkCancellation()
        try FileManager.default.copyItem(at: source, to: staging.appending(path: "model.onnx"))
        let languageCode = configuration.languageCode ?? "und"
        return VoiceModel(
            id: "local-\(UUID().uuidString)", name: modelURL.deletingPathExtension().lastPathComponent,
            languageCode: languageCode,
            languageName: configuration.languageName ?? Locale.current.localizedString(forIdentifier: languageCode) ?? languageCode,
            quality: configuration.quality ?? "", sizeBytes: Int64(size),
            speakers: configuration.speakers, modelCardURL: nil
        )
    }

    private nonisolated static func download(
        _ url: URL, descriptor: PiperCatalogEntry.File, to target: URL,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws {
        let response = try await VoiceDownload.get(url, to: target, size: descriptor.sizeBytes, progress: progress)
        try check(response)
        let bytes = try target.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard Int64(bytes) == descriptor.sizeBytes else { throw VoiceModelError.invalidDownload }
        let handle = try FileHandle(forReadingFrom: target)
        defer { try? handle.close() }
        var digest = Insecure.MD5()
        while let block = try handle.read(upToCount: 1_048_576), !block.isEmpty {
            try Task.checkCancellation()
            digest.update(data: block)
        }
        let hash = digest.finalize().map { String(format: "%02x", $0) }.joined()
        guard hash == descriptor.md5Digest else { throw VoiceModelError.invalidDownload }
        try Task.checkCancellation()
    }

    private nonisolated static func check(_ response: URLResponse) throws {
        guard let response = response as? HTTPURLResponse else { throw VoiceModelError.invalidDownload }
        guard (200..<300).contains(response.statusCode) else { throw VoiceModelError.downloadFailed(response.statusCode) }
    }
}

private final class VoiceDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let size: Int64
    private let progress: @Sendable (Double) -> Void
    private let outcome: AsyncThrowingStream<URLResponse, Error>.Continuation
    // URLSession invokes these callbacks on its serial delegate queue.
    private var percentage = 0

    init(destination: URL, size: Int64, progress: @escaping @Sendable (Double) -> Void,
         outcome: AsyncThrowingStream<URLResponse, Error>.Continuation) {
        self.destination = destination
        self.size = size
        self.progress = progress
        self.outcome = outcome
    }

    static func get(
        _ url: URL, to destination: URL, size: Int64, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URLResponse {
        let (responses, continuation) = AsyncThrowingStream<URLResponse, Error>.makeStream()
        let delegate = VoiceDownload(destination: destination, size: size, progress: progress, outcome: continuation)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        let task = session.downloadTask(with: url)
        defer { session.finishTasksAndInvalidate() }

        do {
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                task.resume()
                var iterator = responses.makeAsyncIterator()
                let response = try await iterator.next()
                try Task.checkCancellation()
                guard let response else { throw VoiceModelError.invalidDownload }
                return response
            } onCancel: {
                task.cancel()
            }
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesWritten <= size else {
            outcome.finish(throwing: VoiceModelError.invalidDownload)
            downloadTask.cancel()
            return
        }
        let next = min(99, Int(Double(totalBytesWritten) / Double(size) * 100))
        if next > percentage {
            percentage = next
            progress(Double(next) / 100)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        do {
            guard let response = downloadTask.response else { throw VoiceModelError.invalidDownload }
            if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                try FileManager.default.moveItem(at: location, to: destination)
            }
            outcome.yield(response)
            outcome.finish()
        } catch {
            outcome.finish(throwing: error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        outcome.finish(throwing: error)
    }
}
