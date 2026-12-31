import Foundation

/// Conversation settings are independent of the installed phrase packs and system locales.
enum DialogueLanguage: String, CaseIterable {
    case russian = "ru"
    case english = "en"

    var title: String {
        switch self {
        case .russian: "Русский"
        case .english: "Английский"
        }
    }

    init?(locale: String) {
        guard let code = Locale(identifier: locale).language.languageCode?.identifier else { return nil }
        self.init(rawValue: code)
    }
}

enum VoiceRecognizer: String, CaseIterable, Decodable {
    case tinyASR = "TinyASR"
    case system = "macOS"
    case gigaAM = "GigaAM v3"

    var symbol: String { self == .system ? "mic.fill" : "waveform" }

    static func builtIn(for language: String) -> Self {
        tinyASR.supports(language: language) ? .tinyASR : .system
    }

    func supports(language: String) -> Bool {
        guard let code = try? TinyASRRuntime.languageCode(language) else { return false }
        switch self {
        case .tinyASR: return true
        case .system: return code == "ru" || code == "en"
        case .gigaAM: return code == "ru"
        }
    }
}

/// Keep the persisted keys stable across releases. History prefill and the
/// actual voice turn must resolve fast replies in exactly the same way.
struct DialoguePreferences {
    private let defaults: UserDefaults
    private let initial = VoiceDefaults.shared.settings.dialogue

    init(_ defaults: UserDefaults) { self.defaults = defaults }

    private enum Key: String {
        case enabled, fastReplies, duckBackground, gptLive, liveVoice, liveLanguage
        case liveProvider, microphoneUID, recognizer, recognitionLanguage, choice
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
        get { Self.languageCode(self[.liveLanguage]) }
        nonmutating set { self[.liveLanguage] = Self.languageCode(newValue) }
    }

    @MainActor var recognitionLanguage: String {
        get {
            Self.languageCode(self[.recognitionLanguage], allowsAutomatic: true)
                ?? Self.languageCode(choice.language)
                ?? VoiceDefaults.shared.primary.code
        }
        nonmutating set {
            let saved: String? = self[.recognitionLanguage]
            let normalized = Self.languageCode(newValue, allowsAutomatic: true)
            if saved != normalized { self[.recognitionLanguage] = normalized }
        }
    }

    static func languageCode(_ value: String?, allowsAutomatic: Bool = false) -> String? {
        guard let value else { return nil }
        if allowsAutomatic && value == "auto" { return value }
        return DialogueLanguage(locale: value)?.rawValue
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
            guard let data: Data = self[.choice],
                  var saved = try? JSONDecoder().decode(SpeechChoice.self, from: data) else { return .preferred() }
            guard let language = DialogueLanguage(locale: saved.language) else {
                // Older versions exposed every phrase pack. A stored system voice can
                // override its locale, so fall back as a unit without erasing the original.
                var fallback = SpeechChoice.preferred()
                fallback.speed = saved.speed
                return fallback
            }
            saved.language = language.rawValue
            return saved
        }
        nonmutating set { self[.choice] = try? JSONEncoder().encode(newValue) }
    }
    var sources: VoiceSources {
        get { VoiceSources.load(from: defaults) }
        nonmutating set { newValue.save(to: defaults) }
    }
}
