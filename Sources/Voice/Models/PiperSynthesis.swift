import Darwin
import Foundation

actor PiperSynthesis {
    private final class Worker {
        let id = UUID()
        let modelDirectory: URL
        let workDirectory: URL
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        var response = Data()

        init(modelDirectory: URL) throws {
            self.modelDirectory = modelDirectory
            workDirectory = FileManager.default.temporaryDirectory.appending(
                path: "supergem-voice-\(UUID().uuidString)", directoryHint: .isDirectory
            )
            try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: false)
        }

        deinit {
            output.fileHandleForReading.readabilityHandler = nil
            if process.isRunning { process.terminate() }
            try? input.fileHandleForWriting.close()
            try? FileManager.default.removeItem(at: workDirectory)
        }
    }

    private struct Request {
        let id: UUID
        let file: URL
        let result: CheckedContinuation<URL, Error>
        let timeout: Task<Void, Never>
    }

    private var worker: Worker?
    private var request: Request?

    func synthesize(_ text: String, speakerID: Int?, modelDirectory: URL, engineDirectory: URL) async throws -> Data {
        try Task.checkCancellation()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !text.unicodeScalars.contains("\0") else { throw VoiceModelError.synthesisFailed }
        if request != nil || worker?.modelDirectory != modelDirectory || worker?.process.isRunning != true {
            stop()
            worker = try start(modelDirectory: modelDirectory, engineDirectory: engineDirectory)
        }
        guard let worker else { throw VoiceModelError.unavailable }
        let id = UUID()
        let file = worker.workDirectory.appending(path: "\(id.uuidString).wav")
        defer { try? FileManager.default.removeItem(at: file) }

        var fields: [String: Any] = ["text": text, "output_file": file.path]
        if let speakerID { fields["speaker_id"] = speakerID }
        let json = try JSONSerialization.data(withJSONObject: fields)
        try await withTaskCancellationHandler {
            _ = try await withCheckedThrowingContinuation { (result: CheckedContinuation<URL, Error>) in
                guard !Task.isCancelled else {
                    result.resume(throwing: CancellationError())
                    return
                }
                let timeout = Task { [weak self] in
                    do {
                        try await Task.sleep(for: .seconds(30))
                        await self?.failRequest(id, error: VoiceModelError.timedOut)
                    } catch {}
                }
                request = Request(id: id, file: file, result: result, timeout: timeout)
                do {
                    try worker.input.fileHandleForWriting.write(contentsOf: json + Data([10]))
                } catch {
                    failRequest(id, error: VoiceModelError.synthesisFailed)
                }
            }
        } onCancel: { [weak self] in
            Task { await self?.failRequest(id, error: CancellationError()) }
        }

        // Piper logs the path before its file stream is destroyed.
        // Wait for the complete WAV payload before passing it to playback.
        for _ in 0..<20 {
            try Task.checkCancellation()
            if let data = try? Data(contentsOf: file), Self.isCompleteWave(data) { return data }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw VoiceModelError.synthesisFailed
    }

    func stop(modelDirectory: URL? = nil) {
        if let modelDirectory, worker?.modelDirectory != modelDirectory { return }
        finish(throwing: CancellationError())
        worker = nil
    }

    private func start(modelDirectory: URL, engineDirectory: URL) throws -> Worker {
        let worker = try Worker(modelDirectory: modelDirectory)
        let id = worker.id
        worker.process.executableURL = engineDirectory.appending(path: "piper")
        worker.process.currentDirectoryURL = worker.workDirectory
        worker.process.arguments = [
            "--model", modelDirectory.appending(path: "model.onnx").path,
            "--config", modelDirectory.appending(path: "model.onnx.json").path,
            "--espeak_data", engineDirectory.appending(path: "espeak-ng-data").path,
            "--json-input", "--quiet"
        ]
        worker.process.standardInput = worker.input
        worker.process.standardOutput = worker.output
        worker.process.standardError = FileHandle.nullDevice
        // A corrupt/imported model can make the worker exit with stdin pending.
        // Return EPIPE to Swift instead of delivering SIGPIPE to the app.
        guard fcntl(worker.input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw VoiceModelError.unavailable
        }
        worker.output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            Task { await self?.didRead(data, workerID: id) }
        }
        try worker.process.run()
        return worker
    }

    private func didRead(_ data: Data, workerID: UUID) {
        guard let worker, worker.id == workerID else { return }
        guard !data.isEmpty else {
            finish(throwing: VoiceModelError.synthesisFailed)
            self.worker = nil
            return
        }
        worker.response.append(data)
        guard let newline = worker.response.firstIndex(of: 10) else { return }
        let response = String(decoding: worker.response[..<newline], as: UTF8.self)
        worker.response.removeSubrange(...newline)
        guard let request, response == request.file.path else { return }
        self.request = nil
        request.timeout.cancel()
        request.result.resume(returning: request.file)
    }

    private func failRequest(_ id: UUID, error: Error) {
        guard request?.id == id else { return }
        finish(throwing: error)
        worker = nil
    }

    private func finish(throwing error: Error) {
        guard let request else { return }
        self.request = nil
        request.timeout.cancel()
        request.result.resume(throwing: error)
    }

    static func isCompleteWave(_ data: Data) -> Bool {
        guard data.count > 44, data.starts(with: "RIFF".utf8),
              data[8..<12].elementsEqual("WAVE".utf8) else { return false }
        let riffSize = data[4..<8].enumerated().reduce(0) { $0 + (Int($1.element) << ($1.offset * 8)) }
        return data.count == riffSize + 8
    }
}
