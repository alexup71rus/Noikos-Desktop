import Foundation

struct VoiceModelSpeaker: Codable, Equatable, Identifiable, Sendable {
    let id: Int
    let name: String

    static func speakers(count: Int, names: [String: Int]) -> [Self] {
        let namesByID = Dictionary(grouping: names.keys.sorted()) { names[$0, default: -1] }
        return (0..<max(1, count)).map { id in
            Self(id: id, name: namesByID[id]?.first ?? (count == 1 ? "Основной" : "Диктор \(id + 1)"))
        }
    }
}

struct VoiceModel: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let languageCode: String
    let languageName: String
    let quality: String
    let sizeBytes: Int64?
    let speakers: [VoiceModelSpeaker]
    let modelCardURL: URL?

    func updating(configuration: PiperVoiceConfiguration) -> Self {
        Self(
            id: id, name: name, languageCode: languageCode, languageName: languageName,
            quality: quality, sizeBytes: sizeBytes, speakers: configuration.speakers, modelCardURL: modelCardURL
        )
    }
}

enum VoiceModelError: LocalizedError {
    case unavailable
    case invalidCatalog
    case missingDownload
    case invalidConfiguration
    case unsupportedPhonemes(String)
    case invalidModel
    case invalidSpeaker
    case invalidDownload
    case downloadFailed(Int)
    case busy
    case synthesisFailed
    case timedOut

    var errorDescription: String? {
        switch self {
        case .unavailable: return "Движок озвучки Piper недоступен в этой сборке."
        case .invalidCatalog: return "Не удалось прочитать каталог голосов Piper."
        case .missingDownload: return "Этот голос больше недоступен в каталоге."
        case .invalidConfiguration: return "Выберите модель Piper .onnx и соответствующий ей файл настроек .onnx.json."
        case .unsupportedPhonemes(let type): return "Эта сборка Piper не поддерживает тип фонем «\(type)»."
        case .invalidModel: return "Не удалось открыть модель голоса Piper."
        case .invalidSpeaker: return "Этот диктор недоступен для выбранного голоса."
        case .invalidDownload: return "Голос скачан не полностью или его файлы отличаются от указанных в каталоге."
        case .downloadFailed(let status): return "Сервер голосов вернул ошибку HTTP \(status)."
        case .busy: return "Этот голос уже устанавливается."
        case .synthesisFailed: return "Piper не удалось озвучить текст выбранным голосом."
        case .timedOut: return "Piper не успел завершить озвучку."
        }
    }
}

struct PiperVoiceConfiguration {
    let languageCode: String?
    let languageName: String?
    let quality: String?
    let speakers: [VoiceModelSpeaker]

    static func load(from url: URL, prepareAt destination: URL) throws -> Self {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= 4 * 1024 * 1024,
              var json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
              var phonemes = json["phoneme_id_map"] as? [String: [Int]], !phonemes.isEmpty,
              let audio = json["audio"] as? [String: Any],
              let sampleRate = audio["sample_rate"] as? Int, (8_000...96_000).contains(sampleRate),
              let speakerCount = json["num_speakers"] as? Int, (1...10_000).contains(speakerCount) else {
            throw VoiceModelError.invalidConfiguration
        }
        let type = json["phoneme_type"] as? String ?? "espeak"
        switch type {
        case "espeak":
            // This Piper/eSpeak build emits one Unicode scalar at a time.
            // Newer catalog configs can contain additional diphthong entries.
            phonemes = phonemes.filter { $0.key.unicodeScalars.count == 1 }
            json["phoneme_id_map"] = phonemes
        case "text":
            break
        default:
            throw VoiceModelError.unsupportedPhonemes(type)
        }
        guard ["_", "^", "$"].allSatisfy({ phonemes[$0]?.isEmpty == false }) else {
            throw VoiceModelError.invalidConfiguration
        }
        let language = json["language"] as? [String: Any]
        let espeak = json["espeak"] as? [String: String]
        let languageCode = (language?["code"] as? String) ?? espeak?["voice"]?.replacingOccurrences(of: "-", with: "_")
        let languageName = language?["name_native"] as? String
        let configData = try JSONSerialization.data(withJSONObject: json)
        try configData.write(to: destination, options: .atomic)
        return Self(
            languageCode: languageCode,
            languageName: languageName,
            quality: audio["quality"] as? String,
            speakers: VoiceModelSpeaker.speakers(count: speakerCount, names: json["speaker_id_map"] as? [String: Int] ?? [:])
        )
    }
}

struct PiperCatalogEntry: Sendable {
    struct File: Decodable, Sendable {
        let sizeBytes: Int64
        let md5Digest: String

        enum CodingKeys: String, CodingKey {
            case sizeBytes = "size_bytes"
            case md5Digest = "md5_digest"
        }
    }

    private struct Record: Decodable {
        struct Language: Decodable {
            let code: String
            let nameNative: String

            enum CodingKeys: String, CodingKey {
                case code
                case nameNative = "name_native"
            }
        }

        let name: String
        let language: Language
        let quality: String
        let numSpeakers: Int
        let speakerIDMap: [String: Int]
        let files: [String: File]

        enum CodingKeys: String, CodingKey {
            case name, language, quality, files
            case numSpeakers = "num_speakers"
            case speakerIDMap = "speaker_id_map"
        }
    }

    let voice: VoiceModel
    let modelURL: URL
    let modelFile: File
    let configURL: URL
    let configFile: File

    static let source = URL(string: "https://huggingface.co/rhasspy/piper-voices")!
    static let catalogURL = source.appending(path: "resolve/main/voices.json")

    static func decode(_ data: Data) throws -> [Self] {
        let records = try JSONDecoder().decode([String: Record].self, from: data)
        let entries = records.compactMap { id, record -> Self? in
            guard (1...10_000).contains(record.numSpeakers), isSafeComponent(id),
                  let modelPath = record.files.keys.first(where: { $0.hasSuffix("/\(id).onnx") }),
                  let model = record.files[modelPath], isSafePath(modelPath),
                  let config = record.files[modelPath + ".json"],
                  model.sizeBytes > 0, (1...4_194_304).contains(config.sizeBytes),
                  model.sizeBytes <= Int64.max - config.sizeBytes else { return nil }

            let card = record.files.keys.first(where: { $0.hasSuffix("/MODEL_CARD") && isSafePath($0) })
            return Self(
                voice: VoiceModel(
                    id: id, name: record.name, languageCode: record.language.code,
                    languageName: record.language.nameNative, quality: record.quality,
                    sizeBytes: model.sizeBytes + config.sizeBytes,
                    speakers: VoiceModelSpeaker.speakers(count: record.numSpeakers, names: record.speakerIDMap),
                    modelCardURL: card.map { source.appending(path: "blob/main/\($0)") }
                ),
                modelURL: source.appending(path: "resolve/main/\(modelPath)"),
                modelFile: model,
                configURL: source.appending(path: "resolve/main/\(modelPath).json"),
                configFile: config
            )
        }
        guard !entries.isEmpty else { throw VoiceModelError.invalidCatalog }
        return entries
    }

    static func isSafeComponent(_ value: String) -> Bool {
        !value.isEmpty && !value.hasPrefix(".") &&
        value.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0) }
    }

    private static func isSafePath(_ value: String) -> Bool {
        value.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { isSafeComponent(String($0)) }
    }
}
