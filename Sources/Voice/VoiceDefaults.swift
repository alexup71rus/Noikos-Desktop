import Combine
import Foundation

struct VoiceDefaults {
    struct Settings: Decodable {
        struct Dialogue: Decodable {
            let enabled, fastReplies, duckBackground, gptLive: Bool
            let recognizer: VoiceRecognizer
        }
        let dialogue: Dialogue
        struct Timing: Decodable { let lookup, thinking, followUp, speechLimit: Double }
        struct Event: Decodable { let id: VoiceCue; let title: String }
        struct Live: Decodable {
            let voice, model, backendModel, conversation, preview, readSample: String
            let voices: [String]
            let events: [VoiceCue]
            let backendReasoning: RemoteProfile.Reasoning
        }
        let live: Live
        let phraseLimit, characterLimit, preferredSileroSpeaker: Int
        let chatInstruction: String
        let defaultLanguage: String
        let enabled: Bool
        let disabledCues: Set<VoiceCue>
        let timingSeconds: Timing
        let events: [Event]
    }
    struct Language: Decodable {
        struct Entry: Decodable { let status: String; let phrases: [String] }
        struct ScreenMessages: Decodable {
            let unreadable, permission, noDisplay, noWindow, interrupted, failure, tooLong: String
        }
        let screenMessages: ScreenMessages
        let name, locale, responseLanguage, sample, liveSample, pause, resume: String
        let cues: [String: Entry]
        var code: String { String(locale.prefix { $0 != "-" }) }
    }
    static let shared = VoiceDefaults()
    let settings: Settings
    let languages: [Language]
    let primary: Language

    init(root: URL = DefaultResources.root) {
        do {
            let config = try JSONDecoder().decode(Settings.self, from: Data(contentsOf: root.appending(path: "Voice.json")))
            let files = try FileManager.default.contentsOfDirectory(at: root.appending(path: "Voice"),
                                                                    includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            let packs = try files.filter { $0.pathExtension == "json" }.sorted { $0.path < $1.path }.map {
                try JSONDecoder().decode(Language.self, from: Data(contentsOf: $0))
            }
            guard let primary = packs.first(where: { $0.code == config.defaultLanguage }),
                  config.live.voices.contains(config.live.voice),
                  !config.live.events.isEmpty,
                  Set(config.live.events).isSubset(of: Set(config.events.map(\.id))),
                  config.phraseLimit > 0, config.characterLimit > 0,
                  Set(config.events.map(\.id)).count == config.events.count,
                  VoiceCue.allCases.allSatisfy({ primary.cues[$0.rawValue] != nil }),
                  Set(packs.map(\.code)).count == packs.count else {
                preconditionFailure("Incomplete or ambiguous voice defaults")
            }
            settings = config
            self.primary = primary
            languages = [primary] + packs.filter { $0.code != primary.code }
        } catch { preconditionFailure("Invalid bundled voice defaults: \(error)") }
    }

    func language(_ code: String) -> Language { languages.first { $0.code == code } ?? primary }

    func entry(_ cue: VoiceCue, _ code: String) -> Language.Entry {
        language(code).cues[cue.rawValue] ?? primary.cues[cue.rawValue]!
    }
}

@MainActor
final class VoiceCueSettings: ObservableObject {
    private struct Override: Codable {
        var enabled: Bool?
        var phrases: [String]?
    }
    private let master: String
    private let key: String
    private let defaults: UserDefaults
    private let config: VoiceDefaults
    private var last: [String: String] = [:]
    @Published private var overrides: [String: Override]
    @Published var enabled: Bool {
        didSet {
            if enabled == config.settings.enabled { defaults.removeObject(forKey: master) }
            else { defaults.set(enabled, forKey: master) }
        }
    }

    init(defaults: UserDefaults, config: VoiceDefaults = .shared, live: Bool = false) {
        let scope = live ? "dialogue.live.cues." : "dialogue.cues."
        master = scope + "enabled"
        key = scope + "overrides"
        self.defaults = defaults
        self.config = config
        enabled = defaults.object(forKey: master) as? Bool ?? config.settings.enabled
        overrides = defaults.data(forKey: self.key).flatMap { try? JSONDecoder().decode([String: Override].self, from: $0) } ?? [:]
    }

    func phrases(for cue: VoiceCue, language: String) -> [String] {
        overrides[id(cue, language)]?.phrases ?? config.entry(cue, language).phrases
    }

    func isEnabled(_ cue: VoiceCue, language: String) -> Bool {
        overrides[id(cue, language)]?.enabled ?? !config.settings.disabledCues.contains(cue)
    }

    func setEnabled(_ enabled: Bool, for cue: VoiceCue, language: String) {
        var entry = overrides[id(cue, language)] ?? Override()
        entry.enabled = enabled == !config.settings.disabledCues.contains(cue) ? nil : enabled
        save(entry, for: cue, language: language)
    }

    func set(_ phrases: [String], for cue: VoiceCue, language: String) {
        var entry = overrides[id(cue, language)] ?? Override()
        var seen = Set<String>()
        let lines = phrases.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        entry.phrases = lines == config.entry(cue, language).phrases ? nil : lines
        save(entry, for: cue, language: language)
    }

    func isCustom(_ cue: VoiceCue, language: String) -> Bool { overrides[id(cue, language)] != nil }

    func reset(_ cue: VoiceCue, language: String) { save(Override(), for: cue, language: language) }

    func next(_ cue: VoiceCue, language: String) -> String? {
        guard enabled, isEnabled(cue, language: language) else { return nil }
        let key = id(cue, language)
        let candidates = phrases(for: cue, language: language)
        let variants = candidates.filter { $0 != last[key] }
        guard let choice = variants.randomElement() ?? candidates.first else { return nil }
        last[key] = choice
        return choice
    }

    private func id(_ cue: VoiceCue, _ language: String) -> String { language + "." + cue.rawValue }

    private func save(_ entry: Override, for cue: VoiceCue, language: String) {
        let key = id(cue, language)
        overrides[key] = entry.enabled == nil && entry.phrases == nil ? nil : entry
        if overrides.isEmpty { defaults.removeObject(forKey: self.key) }
        else if let data = try? JSONEncoder().encode(overrides) { defaults.set(data, forKey: self.key) }
    }
}
