import Darwin
import Foundation

actor SileroSynthesis {
    enum Failure: LocalizedError {
        case unavailable
        case invalidModel
        case invalidSpeaker
        case busy
        case synthesisFailed
        case timedOut

        var errorDescription: String? {
            switch self {
            case .unavailable: return "Локальная озвучка Silero недоступна. Проверьте установку в настройках голоса."
            case .invalidModel: return "Файл голоса Silero повреждён. Переустановите голос."
            case .invalidSpeaker: return "Этот диктор недоступен в Silero."
            case .busy: return "Silero уже озвучивает текст."
            case .synthesisFailed: return "Silero не удалось озвучить этот текст."
            case .timedOut: return "Silero не успел завершить озвучку."
            }
        }
    }

    private static let speakerOptions = [
        (key: "xenia", name: "Ксения"),
        (key: "kseniya", name: "Ксения (второй голос)"),
        (key: "baya", name: "Байя"),
        (key: "aidar", name: "Айдар"),
        (key: "eugene", name: "Евгений")
    ]
    static let speakers = speakerOptions.enumerated().map { VoiceModelSpeaker(id: $0.offset, name: $0.element.name) }

    private struct Runtime: Sendable {
        let directory: URL
        let script: URL?

        var python: URL { directory.appending(path: "env/bin/python") }
        var model: URL { directory.appending(path: "v5_ru.pt") }
        var available: Bool {
#if arch(arm64)
            guard let script else { return false }
            let files = FileManager.default
            return files.isReadableFile(atPath: script.path) && files.isExecutableFile(atPath: python.path)
                && files.isReadableFile(atPath: model.path)
                && files.fileExists(atPath: directory.appending(path: ".ready").path)
#else
            return false
#endif
        }

        static var current: Self {
            let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appending(path: "SuperGem Desktop/Silero/runtime-v1", directoryHint: .isDirectory)
            var script = Bundle.main.url(forResource: "worker", withExtension: "py", subdirectory: "VoiceSilero")
            #if DEBUG
            if Bundle.main.bundleURL.pathExtension != "app" {
                let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                    .deletingLastPathComponent().deletingLastPathComponent()
                script = root.appending(path: "Resources/VoiceSilero/worker.py")
            }
            #endif
            return Self(directory: directory, script: script)
        }
    }

    nonisolated static var available: Bool { Runtime.current.available }

    private final class Worker {
        let id = UUID()
        let directory: URL
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        var ready = false
        var buffer = Data()
        var receive: Task<Void, Never>?
        var deadline: Task<Void, Never>?
        private var terminated = false

        init() throws {
            directory = FileManager.default.temporaryDirectory.appending(
                path: "supergem-silero-\(UUID().uuidString)", directoryHint: .isDirectory
            )
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }

        func terminate() {
            guard !terminated else { return }
            terminated = true
            receive?.cancel()
            deadline?.cancel()
            output.fileHandleForReading.readabilityHandler = nil
            try? input.fileHandleForWriting.close()
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            try? FileManager.default.removeItem(at: directory)
        }

        deinit { terminate() }
    }

    private struct Request {
        let id: String
        let speaker: String
        let output: URL
        let continuation: CheckedContinuation<Data, Error>
    }

    private let runtime: Runtime
    private var worker: Worker?
    private var request: Request?

    init() { runtime = .current }

    init(runtimeDirectory: URL, workerScript: URL) {
        runtime = Runtime(directory: runtimeDirectory, script: workerScript)
    }

    func prepare() async {
        guard !Task.isCancelled, worker?.process.isRunning != true else { return }
        try? start()
    }

    func synthesize(_ text: String, speakerID: Int) async throws -> Data {
        try Task.checkCancellation()
        guard Self.speakerOptions.indices.contains(speakerID) else { throw Failure.invalidSpeaker }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count <= 64 * 1024, !text.unicodeScalars.contains("\0") else { throw Failure.synthesisFailed }
        guard request == nil else { throw Failure.busy }
        if worker?.process.isRunning != true { try start() }
        guard let worker else { throw Failure.unavailable }

        let id = UUID().uuidString
        let source = worker.directory.appending(path: "\(id).txt")
        let destination = worker.directory.appending(path: "\(id).wav")
        try Data(text.utf8).write(to: source)
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }
        let speaker = Self.speakerOptions[speakerID].key
        let audio: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                request = Request(id: id, speaker: speaker, output: destination, continuation: continuation)
                if worker.ready { sendRequest(to: worker) }
            }
        } onCancel: { [weak self] in
            Task { await self?.cancelRequest(id) }
        }
        try Task.checkCancellation()
        return audio
    }

    func stop() async { reset(throwing: CancellationError()) }

    func uninstall() throws {
        let files = FileManager.default
        let folder = runtime.directory
        guard runtime.available,
              try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              try folder.deletingLastPathComponent().resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false
        else { throw Failure.invalidModel }
        reset(throwing: CancellationError())
        // Only remove this version's model and environment. Never touch shared Python installations.
        try files.trashItem(at: folder, resultingItemURL: nil)
    }

    private func start() throws {
        guard runtime.available, let script = runtime.script else { throw Failure.unavailable }
        let next = try Worker()
        next.process.executableURL = runtime.python
        next.process.currentDirectoryURL = next.directory
        next.process.arguments = ["-I", "-B", "-u", script.path, "--model", runtime.model.path,
                                  "--workspace", next.directory.path, "--parent", String(getpid())]
        next.process.environment = ["HOME": NSHomeDirectory(), "LANG": "en_US.UTF-8", "PATH": "/usr/bin:/bin"]
        next.process.standardInput = next.input
        next.process.standardOutput = next.output
        next.process.standardError = FileHandle.nullDevice
        guard fcntl(next.input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw Failure.unavailable
        }

        // One consumer preserves byte order when the pipe produces partial lines.
        let (stream, continuation) = AsyncStream.makeStream(of: Data.self)
        next.output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                continuation.finish()
            } else {
                continuation.yield(data)
            }
        }
        do { try next.process.run() } catch { throw Failure.unavailable }
        let id = next.id
        worker = next
        deadline(for: next, seconds: 25, error: Failure.timedOut)
        next.receive = Task { [weak self] in
            for await data in stream { await self?.consume(data, workerID: id) }
            await self?.workerEnded(id)
        }
    }

    private func consume(_ data: Data, workerID: UUID) {
        guard let worker, worker.id == workerID else { return }
        worker.buffer.append(data)
        while let end = worker.buffer.firstIndex(of: 10) {
            let line = String(decoding: worker.buffer[..<end], as: UTF8.self)
            worker.buffer.removeSubrange(...end)
            receive(line, from: worker)
            guard self.worker?.id == workerID else { return }
        }
        if worker.buffer.count > 1024 { reset(throwing: Failure.synthesisFailed) }
    }

    private func receive(_ line: String, from worker: Worker) {
        if !worker.ready {
            guard line == "ready" else {
                reset(throwing: line == "invalid-model" ? Failure.invalidModel : Failure.unavailable)
                return
            }
            worker.ready = true
            if request != nil {
                sendRequest(to: worker)
            } else {
                deadline(for: worker, seconds: 180, error: CancellationError())
            }
            return
        }

        guard let request else { return }
        if line == "ok \(request.id)", let audio = try? Data(contentsOf: request.output), Self.isCompleteWave(audio) {
            finish(.success(audio))
        } else {
            finish(.failure(Failure.synthesisFailed))
        }
        deadline(for: worker, seconds: 180, error: CancellationError())
    }

    private func sendRequest(to worker: Worker) {
        guard let request else { return }
        do {
            let command = try JSONSerialization.data(withJSONObject: ["id": request.id, "speaker": request.speaker])
            try worker.input.fileHandleForWriting.write(contentsOf: command + Data([10]))
            deadline(for: worker, seconds: 20, error: Failure.timedOut)
        } catch {
            reset(throwing: Failure.synthesisFailed)
        }
    }

    private func deadline(for worker: Worker, seconds: Int64, error: Error) {
        worker.deadline?.cancel()
        let id = worker.id
        worker.deadline = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(seconds))
                await self?.expireWorker(id, error: error)
            } catch {}
        }
    }

    private func expireWorker(_ id: UUID, error: Error) {
        guard !Task.isCancelled, worker?.id == id else { return }
        reset(throwing: error)
    }

    private func workerEnded(_ id: UUID) {
        guard worker?.id == id else { return }
        reset(throwing: worker?.ready == true ? Failure.synthesisFailed : Failure.unavailable)
    }

    private func cancelRequest(_ id: String) {
        guard request?.id == id else { return }
        reset(throwing: CancellationError())
    }

    private func reset(throwing error: Error) {
        worker?.terminate()
        worker = nil
        finish(.failure(error))
    }

    private func finish(_ result: Result<Data, Error>) {
        guard let request else { return }
        self.request = nil
        request.continuation.resume(with: result)
    }

    private static func isCompleteWave(_ data: Data) -> Bool {
        guard data.count > 44, data.starts(with: "RIFF".utf8), data[8..<12].elementsEqual("WAVE".utf8) else {
            return false
        }
        let size = data[4..<8].enumerated().reduce(0) { $0 + (Int($1.element) << ($1.offset * 8)) }
        return size + 8 == data.count
    }
}
