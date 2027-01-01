[Noikos Desktop](../README.md)

# Сборка для Mac

Готовые сборки находятся в [GitHub Releases](https://github.com/alexup71rus/Noikos-Desktop/releases/latest). Для запуска готового приложения Xcode и Rust не нужны.

## Из исходников

Подготовьте Mac с Apple Silicon и macOS 15 или новее, Xcode с macOS SDK 26 или новее, Git и Rust через rustup с Cargo (edition 2024). Для встроенного Piper нужна Rosetta 2. При первой сборке скрипт загружает зависимости и общие файлы Noikos. Скачивать проект для iPhone отдельно не нужно.

```sh
git clone https://github.com/alexup71rus/Noikos-Search.git NoikosSearch
git -C NoikosSearch checkout 5487c7804c8ae5d2a07a44eb1dc29042bfa7de65
git clone https://github.com/alexup71rus/Noikos-Desktop.git
cd Noikos-Desktop
./build.sh
open "dist/Noikos Desktop.app"
```

Сборка проверяет подпись приложения и встроенные ресурсы. По умолчанию используется локальная подпись ad hoc. Чтобы выбрать собственный сертификат, передайте `SIGN_IDENTITY` или запишите его 40-значный отпечаток из `security find-identity -v -p codesigning` в `.local/signing-identity`. Файл остаётся на вашем Mac.

| Задача | Команда |
| --- | --- |
| Собрать и запустить | `make run` |
| Установить собранное приложение в `~/Applications` | `./Scripts/install.sh` |
| Обновить системную копию в `/Applications` | `./Scripts/install.sh --system` |
| Открыть только в строке меню | `open -g "$HOME/Applications/Noikos Desktop.app" --args --background` |
| Запустить отладочную версию с отдельными данными | `make debug` |
| Выполнить локальные тесты | `make test` |

Перед установкой закройте запущенную копию Noikos Desktop. [Общие исходники, настройки и дополнительные проверки](configuration.md)

## Встроенный Noikos Search

GitHub Actions собирает приложение с [Noikos Search](https://github.com/alexup71rus/Noikos-Search) и проверяет автономный поиск. Команды выше используют ту же версию движка.

Скрипт ищет движок в соседней папке `NoikosSearch`. Для другой папки задайте её абсолютный путь в `NOIKOS_SEARCH_ROOT`. После обновления движка повторите `./build.sh`, чтобы пересобрать библиотеки в `Vendor/NoikosSearch`. В чистой сборке без исходников поисковика остаются обычные провайдеры.

## Сборки на GitHub

[GitHub Actions](https://github.com/alexup71rus/Noikos-Desktop/actions/workflows/desktop.yml) собирает приложение при изменении `main`, при проверке pull request, по тегу `v*` или вручную через **Run workflow**. На [стандартном Mac с Apple Silicon](https://docs.github.com/en/actions/reference/runners/github-hosted-runners) выполняются сборка, выборочные проверки чата, поиска, голоса и персонажа, затем повторная проверка распакованного архива. Полный набор тестов запускайте на Mac с графическим сеансом, Metal и русским системным голосом Milena.

В **Artifacts** 14 дней доступны архив приложения и его контрольная сумма. Обычная сборка ветки не создаёт публичный релиз.

## Выпуск версии

1. В [Resources/Info.plist](../Resources/Info.plist) обновите версию приложения и номер сборки. Проверьте `make test` и `./build.sh`.
2. В корне проекта выполните `./Scripts/archive.sh`. В `dist` появятся ZIP и файл `.sha256`. Для проверки запустите `shasum -a 256 -c ИМЯ_АРХИВА.zip.sha256` из папки с обоими файлами.
3. После проверки опубликуйте тег вида `v1.2.42` на нужном коммите. Числа должны совпасть с `CFBundleShortVersionString`. После успешной сборки [workflow](../.github/workflows/desktop.yml) публикует ZIP и контрольную сумму в GitHub Releases. Для загрузки всегда используйте [ссылку на последний релиз](https://github.com/alexup71rus/Noikos-Desktop/releases/latest).

У сборки из GitHub Actions подпись ad hoc. Сертификат разработчика и нотариальное заверение Apple в этом процессе не используются.
