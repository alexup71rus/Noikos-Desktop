# Конфигурация по умолчанию, тесты и лицензии

## Настройки сборки (`Resources/Defaults`)

Правьте JSON-файлы в [Resources/Defaults](../Resources/Defaults) и пересобирайте приложение командой `make build`. Во время упаковки запускается проверка `SuperGemDesktop --validate-defaults`. Редактирование файлов внутри уже подписанного `.app` нарушает кодовую подпись.

| Файл | Назначение |
| --- | --- |
| [Models.json](../Resources/Defaults/Models.json) | Рекомендуемые модели, источники, лицензии, SHA-256 и подсказки поиска |
| [Roles.json](../Resources/Defaults/Roles.json) | Встроенные роли ассистента и роль по умолчанию |
| [Chat.json](../Resources/Defaults/Chat.json) | Базовые инструкции чата, правила исправления вызовов и подписи действий |
| [Generation.json](../Resources/Defaults/Generation.json) | Пресеты окна контекста и стартовый размер (`8192`) |
| [History.json](../Resources/Defaults/History.json) | Порог автосжатия (80%), резерв токенов на ответ и промпт сводки |
| [Voice.json](../Resources/Defaults/Voice.json) и `Voice/*.json` | Настройки речи, тайминги, параметры GPT Live и языковые пакеты |
| [CompanionGaze.json](../Resources/Defaults/CompanionGaze.json) | Параметры взгляда и пауз персонажа |
| [ScreenComments.json](../Resources/Defaults/ScreenComments.json), [ScreenCapture.json](../Resources/Defaults/ScreenCapture.json), [GPTLiveScreen.json](../Resources/Defaults/GPTLiveScreen.json) | Интервалы и инструкции экрана, профили JPEG (`960 / 1440 / 1920 px`), инструмент GPT Live |

## Тестирование

Базовый прогон (чат, инструменты, экран, переносимость, MCP, голос на временных данных):

```sh
make test
```

Для запуска конкретного набора:

```sh
swift test --filter PortableStorageTests
```

Опциональные интеграционные тесты на реальных локальных весах:

```sh
# Проверка локального каталога моделей
SUPERGEM_TEST_MODELS="$HOME/Library/Application Support/SuperGem Desktop/Models" make test

# Сравнение нативного вызова инструментов
SUPERGEM_TEST_TOOL_MODEL="/path/to/model.gguf" swift test --filter ToolInterfaceExperimentTests

# Проверка голосового просмотра экрана на локальной VLM
SUPERGEM_TEST_SCREEN_MODEL="/path/to/catalog-sha256.gguf" swift test --filter ScreenVoiceModelTests

# Бенчмарк MoE (CPU / GPU / CPU + GPU)
SUPERGEM_TEST_MOE="/path/to/moe.gguf" SUPERGEM_TEST_MODE="CPU + GPU" swift test --filter MoEBenchmarkTests

# Проверка окна Live2D в графическом сеансе
SUPERGEM_TEST_PANEL=1 make test
```

## Лицензии

- Исходный код: [LICENSE](../LICENSE).
- TinyASR (движок и модель): GPL-3.0-or-later, исходники в [TinyASRCore](../TinyASRCore).
- Live2D: Purism Core (MIT), Arch-chan от RavioliMavioli (CC0); авторы галереи перечислены в [Resources/Live2D/Gallery/Credits.md](../Resources/Live2D/Gallery/Credits.md).
- Полные тексты лицензий сторонних библиотек доступны в приложении: **Настройки → О программе → Лицензии компонентов**.
