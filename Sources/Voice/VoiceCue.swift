import Foundation

enum VoiceLookupEvent {
    case started(VoiceCue)
    case finished(failed: Bool)
}

/// Only these short phrases reach the speaker. Never read a tool's arguments, model preamble,
/// URL, server error or untrusted page text as a progress update.
enum VoiceCue: CaseIterable {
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

    static let phrases = Set(allCases.flatMap { cue in
        ["ru", "en", "uk"].flatMap { language in [cue.text(language), cue.status(language)] }
    })

    // The source may have already returned by the time the model starts reading the result.
    func status(_ language: String) -> String {
        let phrase: (ru: String, en: String, uk: String)? = switch self {
        case .web: ("Проверяю в интернете.", "I'm checking online.", "Перевіряю в інтернеті.")
        case .screen: ("Смотрю на экран.", "I'm looking at your screen.", "Дивлюся на екран.")
        case .page: ("Читаю страницу.", "I'm reading the page.", "Читаю сторінку.")
        case .knowledge: ("Сверяюсь с базой знаний.", "I'm checking the knowledge base.", "Звіряюся з базою знань.")
        case .memory: ("Смотрю, что у меня в памяти.", "I'm checking my memory.", "Перевіряю, що є в пам’яті.")
        case .documents: ("Смотрю в документах.", "I'm checking the documents.", "Переглядаю документи.")
        case .weather: ("Смотрю прогноз.", "I'm checking the forecast.", "Перевіряю прогноз.")
        case .rates: ("Смотрю курс валют.", "I'm checking the exchange rate.", "Перевіряю курс валют.")
        case .reminders: ("Смотрю список напоминаний.", "I'm checking your reminders.", "Переглядаю нагадування.")
        default: nil
        }
        guard let phrase else { return text(language) }
        return Self.localized(phrase, language)
    }

    func text(_ language: String) -> String {
        let phrase: (ru: String, en: String, uk: String) = switch self {
        case .web: ("Сейчас поищу в интернете.", "I'll look that up online now.", "Зараз пошукаю в інтернеті.")
        case .screen: ("Сейчас посмотрю на экран.", "I'll take a look at your screen.", "Зараз гляну на екран.")
        case .page: ("Сейчас открою страницу.", "I'll check that page.", "Зараз відкрию сторінку.")
        case .knowledge: ("Посмотрю в базе знаний.", "I'll check the knowledge base.", "Перевірю в базі знань.")
        case .memory: ("Проверю, что у меня в памяти.", "I'll check my memory.", "Перевірю, що є в пам’яті.")
        case .documents: ("Посмотрю в документах.", "I'll check the documents.", "Перегляну документи.")
        case .weather: ("Сейчас посмотрю прогноз.", "I'll check the forecast.", "Зараз перевірю прогноз.")
        case .rates: ("Уточню курс.", "I'll check the exchange rate.", "Уточню курс.")
        case .reminders: ("Проверю список напоминаний.", "I'll check your reminders.", "Перевірю нагадування.")
        case .thinking: ("Секунду, я подумаю.", "Let me think for a second.", "Секунду, я подумаю.")
        case .stillWorking: ("Мне нужно ещё немного времени.", "I need a little more time.", "Мені потрібно ще трохи часу.")
        case .checking: ("Смотрю результаты…", "Checking the results…", "Переглядаю результати…")
        case .unavailable: ("Не удалось получить данные.", "I couldn't retrieve the data.", "Не вдалося отримати дані.")
        case .failure: ("Не удалось получить ответ.", "I couldn't get an answer.", "Не вдалося отримати відповідь.")
        }
        return Self.localized(phrase, language)
    }

    private static func localized(_ phrase: (ru: String, en: String, uk: String), _ language: String) -> String {
        switch language {
        case "en": return phrase.en
        case "uk": return phrase.uk
        default: return phrase.ru
        }
    }
}
