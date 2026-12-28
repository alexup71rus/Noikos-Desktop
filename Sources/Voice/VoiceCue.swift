import Foundation

enum VoiceLookupEvent {
    case started(VoiceCue)
    case finished(failed: Bool)
}

/// Only these short phrases reach the speaker. Never read a tool's arguments, model preamble,
/// URL, server error or untrusted page text as a progress update.
enum VoiceCue: String, CaseIterable, Codable {
    case web, page, knowledge, memory, documents, weather, rates, reminders, screen
    case thinking, stillWorking, checking, unavailable, failure

    init?(tool: String) {
        switch tool {
        case "web_search": self = .web
        case "web_read": self = .page
        case "kiwix_search", "render_quiz": self = .knowledge
        case "fact_search": self = .memory
        case "library_list", "library_search", "library_read": self = .documents
        case "weather": self = .weather
        case "exchange_rates": self = .rates
        case "reminder_list": self = .reminders
        default: return nil
        }
    }

    static var editable: [Self] { VoiceDefaults.shared.settings.events.map(\.id) }
    var title: String { VoiceDefaults.shared.settings.events.first { $0.id == self }?.title ?? rawValue }

    static let phrases = Set(VoiceDefaults.shared.languages.flatMap { language in
        language.cues.values.flatMap { $0.phrases + [$0.status] }
    })

    func status(_ language: String) -> String { VoiceDefaults.shared.entry(self, language).status }
    func text(_ language: String) -> String {
        let entry = VoiceDefaults.shared.entry(self, language)
        return entry.phrases.first ?? entry.status
    }
}
