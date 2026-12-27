import Foundation
import Darwin
import zlib

struct TinyASRError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct TinyASRUpdate: Decodable {
    let type: String
    let words: [Word]?
    let open: [Word]?
    let tail: [Word]?
    let p: Double?

    struct Word: Decodable {
        let text: String
        let join: Bool?
    }
}

struct TinyASRTranscript {
    private var committed = [TinyASRUpdate.Word]()
    private var open = [TinyASRUpdate.Word]()
    private var tail = [TinyASRUpdate.Word]()

    mutating func apply(_ updates: [TinyASRUpdate]) {
        for update in updates {
            switch update.type {
            case "commit", "replace":
                if update.type == "replace" { committed.removeAll() }
                committed.append(contentsOf: update.words ?? [])
                open.removeAll()
                tail.removeAll()
            case "partial":
                open = update.open ?? []
                tail = update.tail ?? []
            default:
                break
            }
        }
    }

    var hasOpenWords: Bool { !open.isEmpty || !tail.isEmpty }

    var text: String {
        var rendered = ""
        for word in committed + open + tail {
            if !rendered.isEmpty, word.join != true,
               word.text.first?.isWhitespace != true, rendered.last?.isWhitespace != true {
                rendered += " "
            }
            rendered += word.text
        }
        return rendered.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private final class TinyASRLibrary {
    typealias Load = @convention(c) (UnsafePointer<UInt8>?, Int, UnsafePointer<UInt8>?, Int, UnsafeMutablePointer<CChar>?, Int) -> OpaquePointer?
    typealias SetThreads = @convention(c) (OpaquePointer, UInt32) -> Void
    typealias Free = @convention(c) (OpaquePointer) -> Void
    typealias Clock = @convention(c) () -> Double
    typealias NewSession = @convention(c) (OpaquePointer, UnsafePointer<CChar>, Clock, UInt32, Int32, UnsafeMutablePointer<CChar>?, Int) -> OpaquePointer?
    typealias Push = @convention(c) (OpaquePointer, UnsafePointer<Float>?, Int) -> UnsafePointer<CChar>?
    typealias Finish = @convention(c) (OpaquePointer) -> UnsafePointer<CChar>?

    private let handle: UnsafeMutableRawPointer
    let load: Load
    let setThreads: SetThreads
    let freeModel: Free
    let newSession: NewSession
    let push: Push
    let finish: Finish
    let freeSession: Free

    init(url: URL) throws {
        guard let handle = dlopen(url.path, RTLD_LOCAL | RTLD_NOW) else {
            let detail = dlerror().map { String(cString: $0) } ?? url.lastPathComponent
            throw TinyASRError("Не удалось загрузить TinyASR. " + detail)
        }
        var keepHandle = false
        defer { if !keepHandle { dlclose(handle) } }
        func symbol<T>(_ name: String, as type: T.Type) throws -> T {
            guard let pointer = dlsym(handle, name) else {
                throw TinyASRError("TinyASR не экспортирует функцию " + name + ".")
            }
            return unsafeBitCast(pointer, to: type)
        }

        let version = try symbol("tinyasr_version", as: (@convention(c) () -> UInt32).self)
        guard version() == 10 else { throw TinyASRError("Версия библиотеки TinyASR несовместима с приложением.") }
        load = try symbol("tinyasr_load", as: Load.self)
        setThreads = try symbol("tinyasr_set_threads", as: SetThreads.self)
        freeModel = try symbol("tinyasr_free", as: Free.self)
        newSession = try symbol("tinyasr_session_new", as: NewSession.self)
        push = try symbol("tinyasr_session_push", as: Push.self)
        finish = try symbol("tinyasr_session_finish", as: Finish.self)
        freeSession = try symbol("tinyasr_session_free", as: Free.self)
        self.handle = handle
        keepHandle = true
    }

    deinit { dlclose(handle) }
}

/// All calls on a live runtime take place on the recognizer's serial queue.
final class TinyASRRuntime {
    static let sampleRate = 16_000.0
    static let chunkSize = 640

    private let library: TinyASRLibrary
    private let model: OpaquePointer
    private var session: OpaquePointer?

    init(resources: URL, libraryURL: URL) throws {
        let library = try TinyASRLibrary(url: libraryURL)
        let weights = try Self.inflate(resources.appendingPathComponent("en-ru-uk.tzf.gz"))
        let vad = try Self.inflate(resources.appendingPathComponent("silero_vad.onnx.gz"))
        var error = [CChar](repeating: 0, count: 512)
        let model = weights.withUnsafeBytes { weightsBytes in
            vad.withUnsafeBytes { vadBytes in
                library.load(weightsBytes.bindMemory(to: UInt8.self).baseAddress, weightsBytes.count,
                             vadBytes.bindMemory(to: UInt8.self).baseAddress, vadBytes.count, &error, error.count)
            }
        }
        guard let model else { throw Self.engineError(error, fallback: "Не удалось загрузить модели TinyASR.") }
        library.setThreads(model, UInt32(min(4, ProcessInfo.processInfo.activeProcessorCount)))
        self.library = library
        self.model = model
    }

    deinit {
        cancel()
        library.freeModel(model)
    }

    static func languageCode(_ value: String) throws -> String {
        let code = Locale(identifier: value).language.languageCode?.identifier
        guard let code, ["ru", "en", "uk"].contains(code) else {
            throw TinyASRError("TinyASR поддерживает русский, английский и украинский языки.")
        }
        return code
    }

    func start(language: String) throws {
        cancel()
        let code = try Self.languageCode(language)
        var error = [CChar](repeating: 0, count: 512)
        let clock: TinyASRLibrary.Clock = { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }
        session = code.withCString { library.newSession(model, $0, clock, 1, 0, &error, error.count) }
        guard session != nil else { throw Self.engineError(error, fallback: "Не удалось начать распознавание TinyASR.") }
    }

    func push(_ pcm: ArraySlice<Float>) throws -> [TinyASRUpdate] {
        guard let session, !pcm.isEmpty else { return [] }
        return try pcm.withUnsafeBufferPointer { try decode(library.push(session, $0.baseAddress, $0.count)) }
    }

    func finish() throws -> [TinyASRUpdate] {
        guard let session else { return [] }
        defer { cancel() }
        return try decode(library.finish(session))
    }

    func cancel() {
        if let session { library.freeSession(session) }
        session = nil
    }

    private func decode(_ text: UnsafePointer<CChar>?) throws -> [TinyASRUpdate] {
        guard let text else { return [] }
        return try JSONDecoder().decode([TinyASRUpdate].self, from: Data(bytes: text, count: strlen(text)))
    }

    private static func engineError(_ text: [CChar], fallback: String) -> TinyASRError {
        let detail = String(cString: text)
        return TinyASRError(detail.isEmpty ? fallback : detail)
    }

    private static func inflate(_ path: URL) throws -> Data {
        guard let file = gzopen(path.path, "rb") else {
            throw TinyASRError("Не найден файл TinyASR \(path.lastPathComponent).")
        }
        defer { gzclose(file) }
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        let capacity = UInt32(buffer.count)
        while true {
            let count = gzread(file, &buffer, capacity)
            if count > 0 {
                output.append(contentsOf: buffer.prefix(Int(count)))
            } else {
                guard count == 0, gzeof(file) != 0, !output.isEmpty else {
                    throw TinyASRError("Не удалось распаковать \(path.lastPathComponent).")
                }
                return output
            }
        }
    }
}
