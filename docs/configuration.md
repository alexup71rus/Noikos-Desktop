# Конфигурация по умолчанию, тесты и лицензии

## Общие исходники

`make bootstrap` загружает архив [Noikos для iPhone](https://github.com/alexup71rus/Noikos) по полной ревизии из [Scripts/bootstrap.sh](../Scripts/bootstrap.sh). При каждом запуске проверяется SHA-256 архива, включая локальную копию в `.build`. Из каталога `Noikos-<ревизия>/Noikos` восстанавливаются `Vendor/Noikos`, `Sources/Shared`, `Bridge/Generated` и заголовок `Bridge/include/ZIMBridge.h`. Соседний checkout не требуется.

Патч [DocumentSources.patch](../Scripts/DocumentSources.patch) согласует вызовы с библиотекой документов macOS. Патч [SkillCards.patch](../Scripts/SkillCards.patch) обновляет карточки из этого архива. При смене ревизии проверьте содержимое архива, обновите его SHA-256 и сверяйте патч с исходным файлом в `Vendor/Noikos`. Генерируемые копии перезаписываются при сборке.

## Настройки сборки (`Resources/Defaults`)

Правьте JSON-файлы в [Resources/Defaults](../Resources/Defaults) и пересобирайте приложение командой `make build`. Во время упаковки запускается проверка `NoikosDesktop --validate-defaults`. Редактирование файлов внутри уже подписанного `.app` нарушает кодовую подпись.

| Файл | Назначение |
| --- | --- |
| [Models.json](../Resources/Defaults/Models.json) | Рекомендуемые модели, источники, лицензии, SHA-256 и подсказки поиска |
| [Roles.json](../Resources/Defaults/Roles.json) | Встроенные роли ассистента и роль по умолчанию |
| [Chat.json](../Resources/Defaults/Chat.json) | Базовые инструкции чата, правила исправления вызовов и подписи действий |
| [Generation.json](../Resources/Defaults/Generation.json) | Пресеты окна контекста и стартовый размер (`8192`) |
| [History.json](../Resources/Defaults/History.json) | Порог автосжатия (80%), резерв токенов на ответ и промпт сводки |
| [Voice.json](../Resources/Defaults/Voice.json) и `Voice/*.json` | Настройки речи, тайминги, параметры GPT Live и языковые пакеты |
| [CompanionGaze.json](../Resources/Defaults/CompanionGaze.json) | Параметры взгляда и пауз персонажа |
| [ScreenViewing.json](../Resources/Defaults/ScreenViewing.json), [ScreenCapture.json](../Resources/Defaults/ScreenCapture.json), [GPTLiveScreen.json](../Resources/Defaults/GPTLiveScreen.json) | Просмотр по просьбе, «Побыть рядом», промпт и интервалы комментариев, профили JPEG (`960 / 1440 / 1920 px`), инструмент GPT Live |

## Тестирование

Базовый прогон (чат, инструменты, экран, переносимость, MCP, голос на временных данных):

```sh
make test
```

Для запуска конкретного набора:

```sh
swift test --filter PortableStorageTests

# Голосовой просмотр экрана с заданными ответами и тестовыми снимками
swift test --filter ScreenViewingTests
```

### Отдельные проверки на Mac

Обычный прогон не требует весов и не снимает изображение окна персонажа. Для проверок с реальными ресурсами добавьте `-Xswiftc -DNOIKOS_INTEGRATION` и выберите нужный сценарий через `--filter`. Отсутствие запрошенных файлов или настроек завершает проверку с ошибкой.

Для [проверок движка](../Tests/LiveModelsTests.swift) используйте отдельную папку с моделями из каталога. Сохраните имена файлов по SHA-256. Папка должна находиться на одном томе с временным каталогом macOS, поскольку тест создаёт жёсткие ссылки.

```sh
# Загрузка, выгрузка и переключение CPU → Metal → CPU с одной моделью GGUF
NOIKOS_TEST_MODELS=/path/to/fixtures swift test -j 5 -Xswiftc -DNOIKOS_INTEGRATION \
  --filter LiveModelsTests/testPreloadReuseAndReleaseSelectedGGUF

# Замеры MoE для одного режима. Доступны CPU, GPU и CPU + GPU.
NOIKOS_TEST_MOE=/path/to/moe.gguf NOIKOS_TEST_MODE="CPU + GPU" \
  swift test -j 5 -Xswiftc -DNOIKOS_INTEGRATION --filter MoEBenchmarkTests

# Проверка кликов и снимок тестового окна персонажа в графическом сеансе
NOIKOS_TEST_PANEL=1 swift test -j 5 -Xswiftc -DNOIKOS_INTEGRATION --filter CompanionPanelTests
```

Весь набор `--filter LiveModelsTests` также проверяет смену числа потоков CPU, кэш истории и обработку двух изображений. Для него нужны Qwen 3.5 и JoyCaption с соответствующими модулями зрения. Доступные методы можно посмотреть через `swift test -j 5 -Xswiftc -DNOIKOS_INTEGRATION list`.

## Лицензии

- Исходный код: [LICENSE](../LICENSE).
- TinyASR (движок и модель): GPL-3.0-or-later, исходники в [TinyASRCore](../TinyASRCore).
- Live2D: Purism Core (MIT), Arch-chan от RavioliMavioli (CC0); авторы галереи перечислены в [Resources/Live2D/Gallery/Credits.md](../Resources/Live2D/Gallery/Credits.md).
- Полные тексты лицензий сторонних библиотек доступны в приложении: **Настройки → О программе → Лицензии компонентов**.
