import Foundation

enum LocalEngineError: LocalizedError {
    case load, unsupported, chatTemplate, tokenizer, context, promptTooLong, generation, invalidToolCall, emptyReply, missingProjector, invalidProjector, invalidImage
    case metalUnavailable, invalidToolArguments(String), outputLimitReached

    static func unavailableTool(_ name: String, tools: [ToolSpec]) -> Self {
        // Only echo an identifier, never arbitrary generated text in a system message.
        let safe = !name.isEmpty && name.utf8.count <= 64 && name.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 95 || $0 == 45
        }
        let identifier = safe ? " «" + name + "»" : ""
        let available = tools.map(\.name).joined(separator: ", ")
        return .invalidToolArguments("Инструмент отсутствует в списке доступных" + identifier + "." +
                                     (available.isEmpty ? "" : " Доступны " + available + "."))
    }

    var errorDescription: String? {
        switch self {
        case .metalUnavailable: "Metal недоступен. Выберите CPU в меню модели."
        case .load: "Не удалось загрузить модель. Проверьте файл GGUF и доступную память."
        case .unsupported: "Нужна поддерживаемая модель GGUF с шаблоном чата."
        case .tokenizer: "Не удалось преобразовать сообщение в токены. Проверьте словарь GGUF или выберите другой файл модели."
        case .chatTemplate: "Не удалось применить шаблон чата из GGUF. Проверьте, что файл предназначен для диалога."
        case .context: "Не удалось выделить память для локального контекста."
        case .promptTooLong: "Последнее сообщение и инструкции не помещаются в контекст модели."
        case .generation: "Локальная модель прервала генерацию из-за ошибки."
        case .outputLimitReached: "Достигнут лимит длины ответа."
        case .invalidToolCall: "Модель отправила некорректный запрос к инструменту."
        case .invalidToolArguments(let reason): reason
        case .emptyReply: "Модель не вернула текст ответа."
        case .missingProjector: "Для изображения нужен совместимый файл mmproj."
        case .invalidProjector: "Не удалось открыть vision-проектор. Проверьте, что файл mmproj подходит выбранной модели."
        case .invalidImage: "Не удалось подготовить изображение для модели."
        }
    }
}
