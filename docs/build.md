[Руководство](README.md) / Для разработчиков

<a name="сборка-для-mac"></a>

# Сборка Noikos Desktop

Готовый ZIP для **Apple Silicon и macOS 15 или новее** доступен в [GitHub Releases](https://github.com/alexup71rus/Noikos-Desktop/releases/latest). Xcode и Rust нужны при сборке из исходников. Xcode также нужен для [обмена данными с iPhone по USB](tools-and-agents.md#синхронизация-mac-и-iphone). Для озвучки через комплектный Piper на Apple Silicon нужна Rosetta 2.

## Из исходников

Подготовьте Mac с Apple Silicon, Git, Xcode с SDK macOS 26 или новее и Rust через rustup с Cargo и поддержкой edition 2024. Версия macOS на машине сборки должна поддерживать выбранный Xcode. В GitHub Actions используется Xcode 27.3. Для сборки установите Rosetta 2, поскольку скрипт подготовки проверяет запуск Piper.

Из каталога, где планируете держать оба репозитория, выполните команды ниже. Ревизия движка поиска совпадает с версией в CI.

```sh
git clone https://github.com/alexup71rus/Noikos-Search.git NoikosSearch
git -C NoikosSearch checkout 96ee5d615e3912494033204fc5af2c584b90fd40
git clone https://github.com/alexup71rus/Noikos-Desktop.git NoikosDesktop
cd NoikosDesktop
./build.sh
open "dist/Noikos Desktop.app"
```

Первая сборка обращается к сети за зависимостями и [общими исходниками Noikos для iPhone](configuration.md#общие-исходники). Скрипт собирает Swift-пакет, упаковывает ресурсы и библиотеки, проверяет подпись и запускает `NoikosDesktop --validate-defaults`. [Скрипт упаковки](../Scripts/package.sh)

| Задача | Команда |
| --- | --- |
| Собрать и запустить приложение | `make run` |
| Собрать Debug и открыть его | `make debug` |
| Запустить тесты с подготовкой зависимостей | `make test` |
| Установить уже собранное приложение в `~/Applications` | `./Scripts/install.sh` |
| Обновить экземпляр в `/Applications` | `./Scripts/install.sh --system` |
| Собрать и установить в `~/Applications` | `make install` |
| Запустить установленное приложение без открытия окна | `open -g "$HOME/Applications/Noikos Desktop.app" --args --background` |

`make debug` создаёт `.build/Noikos Desktop Debug.app` с отдельным идентификатором и [отдельной папкой данных по умолчанию](models-and-storage.md#папка-данных-и-переносимость). Перед установкой через [Scripts/install.sh](../Scripts/install.sh) завершите работающую копию Noikos Desktop. Скрипт проверяет подпись и идентификатор пакета перед заменой.

По умолчанию используется подпись ad hoc. Для своей подписи передайте `SIGN_IDENTITY` или сохраните 40-значный отпечаток действующего сертификата в `.local/signing-identity`. Список доступных сертификатов показывает `security find-identity -v -p codesigning`. Скрипт читает локальный файл только для Release при пустой переменной `SIGN_IDENTITY`.

<a name="встроенный-noikos-search"></a>

## Noikos Search в составе сборки

[Scripts/bootstrap.sh](../Scripts/bootstrap.sh) ищет исходники в соседней папке `NoikosSearch`. Для другой папки задайте абсолютный путь в `NOIKOS_SEARCH_ROOT`. Скрипт собирает библиотеки в `Vendor/NoikosSearch/macosx` для локального Swift и macOS SDK. После смены Xcode или ревизии движка запустите `./build.sh` снова с нужным исходным каталогом.

[Package.swift](../Package.swift) включает Noikos Search при наличии модуля Swift в `Vendor/NoikosSearch/macosx`. Отдельные возможности зависят от заголовка этой сборки. `NOIKOS_DOCUMENT_INDEX` включается, когда доступна функция индекса документов. `NOIKOS_SEARCH_USB_SYNC` включается, когда библиотека объявляет соответствующий флаг синхронизации, и открывает обмен поиском и новостями по USB и Wi-Fi.

В чистом checkout без Noikos Search работают обычные провайдеры веб-поиска и Kiwix. Если уже собранные библиотеки остались в `Vendor/NoikosSearch`, отсутствие исходников рядом не отключает их. Пустое состояние проще проверить в отдельном чистом checkout. [Поиск и локальные источники](tools-and-agents.md)

<a name="сборки-на-github"></a><a name="выпуск-версии"></a>

## Сборка и выпуск на GitHub

[Workflow desktop.yml](../.github/workflows/desktop.yml) запускается для изменений в `main`, pull request в `main`, тегов `v*` и вручную через **Run workflow**. Он проверяет архитектуру Apple Silicon, собирает приложение с Noikos Search, прогоняет выборочные неинтерактивные тесты и проверяет ZIP после распаковки. Архив и файл SHA-256 хранятся в **Artifacts** 14 дней. Публикация релиза запускается по отправке тега `v*`.

1. Обновите `CFBundleShortVersionString` и `CFBundleVersion` в [Resources/Info.plist](../Resources/Info.plist). Выполните `make test` и `./build.sh`.
2. Выполните `./Scripts/archive.sh` из корня проекта. Скрипт создаёт в `dist/` файлы `Noikos-Desktop-<версия>-macOS-arm64.zip` и `Noikos-Desktop-<версия>-macOS-arm64.zip.sha256`. Он проверяет архитектуру, подпись и ресурсы распакованного приложения. Для повторной проверки контрольной суммы выполните `shasum -a 256 -c ИМЯ_АРХИВА.zip.sha256` в папке с обоими файлами.
3. Опубликуйте тег вида `v1.2.63` на нужном коммите. Workflow сверяет тег с `CFBundleShortVersionString` и публикует ZIP и его контрольную сумму после успешных проверок.

Релизы GitHub подписываются ad hoc и выходят без нотариального заверения Apple. [Scripts/archive.sh](../Scripts/archive.sh) · [Тесты на Mac](configuration.md#проверки)
