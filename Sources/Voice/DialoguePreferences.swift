import Foundation

enum VoiceRecognizer: String, CaseIterable, Decodable {
    case tinyASR = "TinyASR"
    case system = "macOS"

    var symbol: String { self == .system ? "mic.fill" : "waveform" }
}

/// Keep the persisted keys stable across releases. History prefill and the
/// actual voice turn must resolve fast replies in exactly the same way.
struct DialoguePreferences {
    private let defaults: UserDefaults
    private let initial = VoiceDefaults.shared.settings.dialogue

    init(_ defaults: UserDefaults) { self.defaults = defaults }

    private enum Key: String {
        case enabled, fastReplies, duckBackground, gptLive, liveVoice, liveLanguage
        case liveProvider, microphoneUID, recognizer, choice
        var name: String { "dialogue." + rawValue }
    }

    private subscript<T>(key: Key) -> T? {
        get { defaults.object(forKey: key.name) as? T }
        nonmutating set { defaults.set(newValue, forKey: key.name) }
    }

    var enabled: Bool {
        get { self[.enabled] ?? initial.enabled }
        nonmutating set { self[.enabled] = newValue }
    }
    var fastReplies: Bool {
        get { self[.fastReplies] ?? initial.fastReplies }
        nonmutating set { self[.fastReplies] = newValue }
    }
    var duckBackground: Bool {
        get { self[.duckBackground] ?? initial.duckBackground }
        nonmutating set { self[.duckBackground] = newValue }
    }
    var usesGPTLive: Bool {
        get { self[.gptLive] ?? initial.gptLive }
        nonmutating set { self[.gptLive] = newValue }
    }
    var liveVoice: String {
        get {
            let live = VoiceDefaults.shared.settings.live
            guard let saved: String = self[.liveVoice], live.voices.contains(saved) else { return live.voice }
            return saved
        }
        nonmutating set { self[.liveVoice] = newValue }
    }
    var liveProviderID: UUID? {
        get { self[.liveProvider].flatMap(UUID.init(uuidString:)) }
        nonmutating set { self[.liveProvider] = newValue?.uuidString }
    }
    var liveLanguage: String? {
        get { self[.liveLanguage] }
        nonmutating set { self[.liveLanguage] = newValue }
    }
    var microphoneUID: String {
        get { self[.microphoneUID] ?? "" }
        nonmutating set { self[.microphoneUID] = newValue }
    }
    var recognizer: VoiceRecognizer {
        get { self[.recognizer].flatMap(VoiceRecognizer.init(rawValue:)) ?? initial.recognizer }
        nonmutating set { self[.recognizer] = newValue.rawValue }
    }
    @MainActor var choice: SpeechChoice {
        get {
            self[.choice].flatMap { try? JSONDecoder().decode(SpeechChoice.self, from: $0) } ?? .preferred()
        }
        nonmutating set { self[.choice] = try? JSONEncoder().encode(newValue) }
    }
    var sources: VoiceSources {
        get { VoiceSources.load(from: defaults) }
        nonmutating set { newValue.save(to: defaults) }
    }
}
