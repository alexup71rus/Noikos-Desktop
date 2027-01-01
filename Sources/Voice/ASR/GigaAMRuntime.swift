import Darwin
import Foundation

/// The two model handles are confined to the same serial queue as the audio decoder.
final class GigaAMRuntime: GigaAMDecoding {
    enum SpeechActivity: Int32 { case quiet, speaking, ended }

    private typealias LoadModel = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>, Int32) -> OpaquePointer?
    private typealias LoadVAD = @convention(c) (UnsafePointer<CChar>) -> OpaquePointer?
    private typealias Release = @convention(c) (OpaquePointer) -> Void
    private typealias Decode = @convention(c) (OpaquePointer, UnsafePointer<Float>?, Int32) -> UnsafeMutablePointer<CChar>?
    private typealias Detect = @convention(c) (OpaquePointer, UnsafePointer<Float>?, Int32) -> Int32

    private let library: UnsafeMutableRawPointer
    private let model: OpaquePointer
    private let vad: OpaquePointer
    private let releaseModel: Release
    private let releaseVAD: Release
    private let resetVAD: Release
    private let decode: Decode
    private let detect: Detect

    init(files: GigaAMFiles) throws {
        guard files.installed else { throw NoikosError("Скачайте GigaAM в настройках голоса.") }
        do {
            try GigaAMFiles.model.verify(in: files.directory)
            try GigaAMFiles.tokens.verify(in: files.directory)
        } catch {
            throw NoikosError("Файлы GigaAM повреждены. Удалите модель и скачайте её заново в настройках голоса.")
        }
        let assetDirectory: URL
        let libraryDirectory: URL
        if Bundle.main.bundleURL.pathExtension == "app", let resources = Bundle.main.resourceURL,
           let frameworks = Bundle.main.privateFrameworksURL {
            assetDirectory = resources.appending(path: "TinyASR", directoryHint: .isDirectory)
            libraryDirectory = frameworks
        } else {
            #if DEBUG
            let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            assetDirectory = project.appending(path: "Resources/TinyASR", directoryHint: .isDirectory)
            libraryDirectory = project.appending(path: "Vendor/VoiceASR", directoryHint: .isDirectory)
            #else
            throw NoikosError("Движок GigaAM доступен в пакете Noikos Desktop.app.")
            #endif
        }
        let location = libraryDirectory.appending(path: "libnoikos-gigaam.dylib")
        guard let library = dlopen(location.path, RTLD_NOW | RTLD_LOCAL) else {
            throw NoikosError("Не удалось открыть встроенный движок GigaAM.")
        }
        func symbol<T>(_ name: String, _ type: T.Type) throws -> T {
            guard let pointer = dlsym(library, "noikos_gigaam_" + name) else {
                throw NoikosError("Несовместимая версия встроенного движка GigaAM.")
            }
            return unsafeBitCast(pointer, to: type)
        }
        do {
            let loadModel = try symbol("load", LoadModel.self)
            let releaseModel = try symbol("release", Release.self)
            let decode = try symbol("decode", Decode.self)
            let loadVAD = try symbol("vad_load", LoadVAD.self)
            let releaseVAD = try symbol("vad_release", Release.self)
            let resetVAD = try symbol("vad_reset", Release.self)
            let detect = try symbol("vad_update", Detect.self)

            let temp = FileManager.default.temporaryDirectory.appending(path: "noikos-gigaam-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: temp) }
            let vadFile = temp.appending(path: "silero_vad.onnx")
            try TinyASRRuntime.inflate(assetDirectory.appending(path: "silero_vad.onnx.gz")).write(to: vadFile)
            guard let vad = loadVAD(vadFile.path) else { throw NoikosError("Не удалось открыть детектор речи GigaAM.") }

            let modelPath = files.directory.appending(path: GigaAMFiles.model.name).path
            let tokensPath = files.directory.appending(path: GigaAMFiles.tokens.name).path
            let threads = Int32(min(4, ProcessInfo.processInfo.activeProcessorCount))
            guard let model = loadModel(modelPath, tokensPath, threads) else {
                releaseVAD(vad)
                throw NoikosError("Не удалось загрузить модель GigaAM. Скачайте её заново в настройках голоса.")
            }
            self.library = library
            self.model = model
            self.vad = vad
            self.releaseModel = releaseModel
            self.releaseVAD = releaseVAD
            self.resetVAD = resetVAD
            self.decode = decode
            self.detect = detect
        } catch {
            dlclose(library)
            throw error
        }
    }

    deinit {
        releaseVAD(vad)
        releaseModel(model)
        dlclose(library)
    }

    func transcribe(_ audio: [Float]) throws -> String {
        guard audio.count >= 2_880 else { return "" }
        guard let text = audio.withUnsafeBufferPointer({ decode(model, $0.baseAddress, Int32($0.count)) }) else {
            throw NoikosError("GigaAM не удалось распознать фразу.")
        }
        defer { free(text) }
        return String(cString: text).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func activity(in audio: ArraySlice<Float>) throws -> SpeechActivity {
        let value = audio.withUnsafeBufferPointer { detect(vad, $0.baseAddress, Int32($0.count)) }
        guard let activity = SpeechActivity(rawValue: value) else { throw NoikosError("Сбой детектора речи GigaAM.") }
        return activity
    }

    func resetActivity() { resetVAD(vad) }
}

protocol GigaAMDecoding {
    func transcribe(_ audio: [Float]) throws -> String
    func activity(in audio: ArraySlice<Float>) throws -> GigaAMRuntime.SpeechActivity
    func resetActivity()
}

/// The offline CTC model decodes bounded segments. The local VAD finds the endpoint in Live.
final class GigaAMUtterance: TinyASRDecoding {
    private static let maximumSegmentSamples = 24 * 16_000
    private static let leadingSamples = 8_000
    private let runtime: any GigaAMDecoding
    private var automatic: Bool
    private var audio = [Float]()
    private var segments = [String]()
    private var heardSpeech = false
    private var speakingSamples = 0
    private var followingPause: Int?

    init(runtime: any GigaAMDecoding, automatic: Bool) {
        self.runtime = runtime
        self.automatic = automatic
        runtime.resetActivity()
    }

    func enableAutomatic() { automatic = true }
    func cancel() { audio.removeAll(); segments.removeAll() }

    func append(_ samples: [Float]) throws -> [TinyASREvent] {
        let peak = Double(samples.lazy.map { abs($0) }.max() ?? 0)
        var events: [TinyASREvent] = [.level(min(1, peak * 3.5))]
        // Bound each VAD call even if the device coalesces several audio tap buffers.
        for start in stride(from: 0, to: samples.count, by: 512) {
            let chunk = samples[start..<min(start + 512, samples.count)]
            let activity = try runtime.activity(in: chunk)
            heardSpeech = heardSpeech || activity != .quiet
            audio.append(contentsOf: chunk)
            if automatic {
                switch activity {
                case .speaking:
                    speakingSamples += chunk.count
                    followingPause = nil
                case .ended:
                    followingPause = 0
                case .quiet:
                    followingPause = followingPause.map { $0 + chunk.count }
                }
                // VAD has already observed 0.9 s of silence. Leave extra time for longer turns.
                let extraPause = speakingSamples >= 40_000 ? 9_600 : 0
                if let followingPause, followingPause >= extraPause {
                    events.append(.final(try finish()))
                    return events
                }
            }
            if automatic, !heardSpeech, audio.count > Self.leadingSamples {
                audio.removeFirst(audio.count - Self.leadingSamples)
            }
            if audio.count >= Self.maximumSegmentSamples {
                // Limit each inference window without sending the turn at the window boundary.
                let text = try decodeSegment()
                if !text.isEmpty { events.append(.partial(segments.joined(separator: " "))) }
            }
        }
        return events
    }

    func finish() throws -> String {
        _ = try decodeSegment()
        return segments.joined(separator: " ")
    }

    private func decodeSegment() throws -> String {
        defer { audio.removeAll(keepingCapacity: true); heardSpeech = false }
        // A very short held phrase can end before the detector confirms speech.
        guard heardSpeech || (!automatic && audio.contains(where: { abs($0) >= 0.02 })) else { return "" }
        let text = try runtime.transcribe(audio)
        if !text.isEmpty { segments.append(text) }
        return text
    }
}
