[Руководство](README.md) / Для разработчиков

<a name="конфигурация-по-умолчанию-тесты-и-лицензии"></a>

# Настройки, общие исходники и тесты

В приложении **Настройки → Модели** задают модель для новых чатов, а **Генерация** управляет окном контекста, рассуждениями, температурой и памятью локальных моделей. Тема, запуск при входе и папка данных находятся в разделе **Основные**. Обычные настройки сохраняются в профиле macOS. Часть из них можно перенести между Mac как `Settings.json`. [Переносимость](models-and-storage.md#папка-данных-и-переносимость) · [Настройки переписки](architecture.md#настройки-переписки-и-контекст)

## Общие исходники

`make bootstrap` загружает архив [Noikos для iPhone](https://github.com/alexup71rus/Noikos) по полной ревизии из [Scripts/bootstrap.sh](../Scripts/bootstrap.sh). SHA-256 архива проверяется при каждом запуске, включая использование копии из `.build`. Из архива восстанавливаются каталог `Vendor/Noikos`, выбранные Swift-файлы в `Sources/Shared`, реализация моста Kiwix в `Bridge/Generated` и заголовок `Bridge/include/ZIMBridge.h`. Для этого соседний checkout iPhone-проекта не нужен.

Перед копированием скрипт применяет патчи Desktop.

- [DocumentSources.patch](../Scripts/DocumentSources.patch) согласует вызовы с библиотекой документов macOS.
- [ChatReplay.patch](../Scripts/ChatReplay.patch) адаптирует обработку истории вызовов и ссылок для Desktop.
- [SkillCards.patch](../Scripts/SkillCards.patch) обновляет комплектные карточки.
- [Reminders.patch](../Scripts/Reminders.patch) согласует объявления инструментов с комплектным навыком напоминаний.

Генерируемые копии перезаписываются при сборке. Правьте общий код в проекте-источнике, а изменения для Desktop вносите в соответствующий патч. При смене ревизии обновите SHA-256 архива и проверьте, что патчи применяются к файлам новой ревизии. Там же закреплены версии `llama.cpp`, Kiwix и библиотек GigaAM. [Сборка](build.md)

<a name="настройки-сборки-resourcesdefaults"></a>

## Встроенные настройки

Для изменения значений, с которыми поставляется приложение, правьте JSON в [Resources/Defaults](../Resources/Defaults) и выполните `make build`. При упаковке `NoikosDesktop --validate-defaults` читает ресурсы теми же декодерами, что и приложение, и проверяет запуск помощника для Jinja. Правка ресурсов внутри готового `.app` нарушает его подпись.

| Файл | Назначение |
| --- | --- |
| [Models.json](../Resources/Defaults/Models.json) | Рекомендуемые модели, ссылки на исходники и лицензии, SHA-256 и подсказки для поиска. |
| [Roles.json](../Resources/Defaults/Roles.json) | Встроенные роли и роль по умолчанию. |
| [Chat.json](../Resources/Defaults/Chat.json) | Базовые инструкции чата, тексты действий и подсказки по инструментам. |
| [Generation.json](../Resources/Defaults/Generation.json) | Варианты размера окна, прежние значения для сохранённых чатов и стартовое окно 8192 токена. |
| [History.json](../Resources/Defaults/History.json) | Порог автосжатия 80%, резерв на ответ и шаблоны для сводки. |
| [Voice.json](../Resources/Defaults/Voice.json) и [Voice/](../Resources/Defaults/Voice) | Настройки распознавания и озвучивания, тайминги голоса, настройки GPT Live и языковые ресурсы. |
| [CompanionGaze.json](../Resources/Defaults/CompanionGaze.json) | Параметры взгляда и пауз персонажа. |
| [ScreenViewing.json](../Resources/Defaults/ScreenViewing.json) | Инструкции и интервалы для просмотра по просьбе, режима «Побыть рядом» и комментариев к экрану. |
| [ScreenCapture.json](../Resources/Defaults/ScreenCapture.json) | Профили захвата с предельной стороной JPEG 960, 1440 или 1920 пикселей. |
| [GPTLiveScreen.json](../Resources/Defaults/GPTLiveScreen.json) | Инструкции и схема инструмента просмотра экрана в GPT Live. |

<a name="тестирование"></a>

## Проверки

Для полного прогона из корня проекта выполните `make test`. Команда сама подготовит зависимости и выберет macOS SDK.

Для отдельных наборов достаточно подготовить зависимости через `make bootstrap`. Если они уже собраны, пропустите первую команду.

```sh
make bootstrap
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
swift test -j 5 --filter PortableStorageTests
swift test -j 5 --filter ScreenViewingTests
```

Основные тесты используют временные данные. Для полного локального прогона нужен Mac с Metal и графическим сеансом. Речевые тесты используют системные голоса, в том числе Milena и Samantha. В CI выполняется [выборка неинтерактивных проверок](../.github/workflows/desktop.yml).

<a name="отдельные-проверки-на-mac"></a>

### Проверки с моделями и графическим сеансом

Интеграционные сценарии подключаются флагом `-Xswiftc -DNOIKOS_INTEGRATION`. Запускайте нужный сценарий через `--filter`. Для [LiveModelsTests](../Tests/LiveModelsTests.swift) подготовьте отдельную папку с тестовыми файлами. Модели из каталога сохраняйте как `<sha256>.gguf` по [Models.json](../Resources/Defaults/Models.json). Для сценариев с LFM 3 VL используйте исходные имена файлов, например `LFM3-VL-2B-Q4_K_M.gguf` и `mmproj-LFM3-VL-2B-Q8_0.gguf`. Некоторые проверки используют жёсткие ссылки, поэтому файлы должны находиться на одном томе с временной папкой macOS.

```sh
# Предзагрузка, выгрузка и переключение CPU → Metal → CPU с одной моделью.
NOIKOS_TEST_MODELS=/path/to/fixtures swift test -j 5 -Xswiftc -DNOIKOS_INTEGRATION \
  --filter LiveModelsTests/testPreloadReuseAndReleaseSelectedGGUF

# Замер MoE в одном режиме. Допустимы CPU, GPU и CPU + GPU.
NOIKOS_TEST_MOE=/path/to/moe.gguf NOIKOS_TEST_MODE="CPU + GPU" \
  swift test -j 5 -Xswiftc -DNOIKOS_INTEGRATION --filter MoEBenchmarkTests

# Проверка кликов и снимок тестового окна персонажа.
NOIKOS_TEST_PANEL=1 swift test -j 5 -Xswiftc -DNOIKOS_INTEGRATION --filter CompanionPanelTests
```

Весь набор `LiveModelsTests` включает проверки Qwen 3.5, JoyCaption и LFM 3 VL, а также смену числа потоков CPU, повторное использование истории и запросы с несколькими изображениями. Для сценариев со зрением подготовьте соответствующие `mmproj`. Тест локального поиска доступен в сборке с индексом документов Noikos Search. Доступные методы показывает `swift test -j 5 -Xswiftc -DNOIKOS_INTEGRATION list`.

## Лицензии

- Исходный код Noikos Desktop распространяется по [лицензии MIT](../LICENSE).
- Движок и модель TinyASR распространяются по GPL-3.0-or-later. Исходники и уведомления находятся в [TinyASRCore](../TinyASRCore) и [Resources/TinyASR](../Resources/TinyASR).
- Встроенный Live2D-движок Purism Core распространяется по [MIT](../PurismCore/LICENSE.txt). Arch-chan от RavioliMavioli распространяется по [CC0](../Resources/Live2D/Arch/LICENSE.md). Авторы остальных персонажей и условия использования указаны в [галерее](../Resources/Live2D/Gallery/Credits.md).
- Тексты лицензий поставляемых компонентов можно открыть через **Настройки → О программе → Лицензии компонентов**.
