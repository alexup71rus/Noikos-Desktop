import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

private extension VoiceModel {
    var displayName: String {
        ["irina": "Ирина", "dmitri": "Дмитрий", "ruslan": "Руслан", "denis": "Денис", "natasha": "Наташа"][name] ??
            name.replacingOccurrences(of: "_", with: " ").capitalized
    }

    var title: String {
        [displayName, languageName, qualityTitle]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var qualityTitle: String {
        ["x_low": "минимальное качество", "low": "низкое качество",
         "medium": "среднее качество", "high": "высокое качество"][quality] ?? quality
    }
}

private struct LiveScreenRow: View {
    @ObservedObject var settings: GPTLiveScreenSettings
    @State private var authorized = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle("Смотреть на экран по просьбе", isOn: $settings.enabled)
                .toggleStyle(.switch).accessibilityIdentifier("GPTLiveScreen")
            Text("OpenAI проверит текст просьбы и получит один снимок дисплея под указателем мыши, включая уведомления. Возможна дополнительная оплата.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if settings.enabled && !authorized {
                ScreenPermissionButton { authorized = settings.hasAccess }
            }
        }
        .onAppear { authorized = settings.enabled && settings.hasAccess }
        .onChange(of: settings.enabled) { _, value in authorized = value && settings.hasAccess }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            authorized = settings.enabled && settings.hasAccess
        }
    }
}

struct VoicePreferences: View {
    @State private var filePanel = FilePanelHost()
    @EnvironmentObject private var app: ApplicationController
    @ObservedObject var dialogue: VoiceDialogue
    @ObservedObject var library: VoiceLibrary
    @ObservedObject var recognition: GigaAMLibrary
    @ObservedObject var models: ModelCatalog
    @State private var browse = false
    @State private var showSources = false
    @State private var showCues = false
    @State private var importing = false
    @State private var dictating = false
    @State private var removal: VoiceModel?
    @State private var help = false
    @State private var configured: UUID?
    @State private var available = AVSpeechSynthesisVoice.speechVoices()

    private var selected: VoiceModel? { library.installed.first { $0.id == dialogue.choice.voiceID } }
    private var systemVoices: [AVSpeechSynthesisVoice] {
        // macOS may list compact and super-compact variants with identical menu names.
        let candidates = available.filter { $0.language.hasPrefix(dialogue.choice.language) }
        let grouped = Dictionary(grouping: candidates) { $0.language + "/" + $0.name }
        return grouped.values.compactMap { group in
            group.first { $0.identifier == dialogue.choice.voiceID } ??
                group.max { $0.quality.rawValue < $1.quality.rawValue }
        }.sorted { ($0.name, $0.language) < ($1.name, $1.language) }
    }
    private var mode: Binding<Int> {
        Binding(get: { dialogue.enabled ? (dialogue.usesGPTLive ? 2 : 1) : 0 }, set: { tag in
            if tag != 0 { dialogue.usesGPTLive = tag == 2 }
            dialogue.enabled = tag != 0
        })
    }

    var body: some View {
        Form {
            Section {
                HStack {
                    ChoiceBar(title: "Разговор", choices: [0, 1, 2], selection: mode, compact: true) { value in
                        Text(["Выкл.", "Модель чата", "GPT Live"][value])
                    }
                    .frame(width: 306)
                    .accessibilityIdentifier("VoiceMode").disabled(dialogue.active || importing)
                    Button { help.toggle() } label: { Image(systemName: "questionmark.circle") }
                        .buttonStyle(.plain).foregroundStyle(Color.accentForeground)
                        .accessibilityLabel("О голосовом режиме")
                        .popover(isPresented: $help) { voiceHelp }
                    if dialogue.enabled && !dialogue.usesGPTLive {
                        Spacer()
                        Button(models.hasSelection ? models.compactName : "Выбрать модель…") { app.openSettings(.models) }
                            .buttonStyle(AccentLinkStyle()).lineLimit(1).truncationMode(.middle).disabled(dialogue.active)
                    }
                }
                MicrophonePicker(selection: $dialogue.microphoneUID, dictation: app.voice)
                    .disabled(dialogue.active)
                if dialogue.enabled {
                    if !dialogue.usesGPTLive {
                        VoiceRecognitionSettings(selection: $dialogue.recognizer, language: dialogue.recognitionLanguage,
                                                 library: recognition, active: dialogue.active || dictating)
                    }
                    VoiceLanguagePicker(field: dialogue.usesGPTLive ? .live : .recognition, selection: dialogue.usesGPTLive
                        ? Binding(get: { dialogue.liveLanguage }, set: dialogue.setLiveLanguage)
                        : Binding(get: { dialogue.recognitionLanguage }, set: dialogue.setRecognitionLanguage))
                        .disabled(dialogue.active || dictating)
                }
                if dialogue.active {
                    HStack {
                        Text("Идёт разговор").foregroundStyle(.secondary)
                        Spacer()
                        Button("Завершить разговор", action: dialogue.end)
                    }
                }
            }
            if dialogue.enabled {
                if dialogue.usesGPTLive { directVoice } else { localVoice }
                controls
            }
        }
        .formStyle(.grouped)
        .background(filePanel)
        .onAppear {
            refreshRecognition()
            if dialogue.enabled && !dialogue.usesGPTLive && !dialogue.active { library.prepare(dialogue.choice.voiceID) }
        }
        .onDisappear { dialogue.stopPreview() }
        .onReceive(app.voice.$listening) { dictating = $0 }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            available = AVSpeechSynthesisVoice.speechVoices()
            refreshRecognition()
        }
        .onChange(of: recognition.installed) { _, _ in dialogue.refreshRecognizerAvailability() }
        .sheet(isPresented: $showCues) { VoiceCuePreferences(dialogue: dialogue) }
        .sheet(isPresented: $showSources) {
            VoiceSourcePreferences(dialogue: dialogue, chat: app.workspace.chat, hub: app.workspace.hub,
                                   skills: app.workspace.skills, models: models)
        }
        .sheet(isPresented: $browse) {
            VoiceCatalogSheet(library: library, initialLanguage: dialogue.choice.locale.replacingOccurrences(of: "-", with: "_"),
                              currentVoiceID: dialogue.choice.voiceID, select: selectVoice)
        }
        .alert("Переместить модель в Корзину?", isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
               presenting: removal) { voice in
            Button("Отмена", role: .cancel) {}
            Button("Удалить", role: .destructive) {
                dialogue.stopPreview()
                Task {
                    do {
                        try await library.remove(voice)
                        if dialogue.choice.voiceID == voice.id { selectVoice("") }
                    } catch { dialogue.previewError = error.localizedDescription }
                }
            }
        } message: { voice in
            Text(voice.id == VoiceLibrary.sileroID ? "Silero v5 и все пять голосов можно будет скачать снова." : voice.title)
        }
    }

    private var localVoice: some View {
        Section {
            VoiceLanguagePicker(field: .output, selection: Binding(
                get: { dialogue.choice.language }, set: changeOutputLanguage
            ))
            HStack(spacing: 10) {
                Picker("Озвучка", selection: Binding(get: { selected?.id ?? "" }, set: selectVoice)) {
                    ForEach(library.installed) { voice in
                        Text(voice.id == VoiceLibrary.sileroID ? voice.name : "Piper · " + voice.displayName)
                            .tag(voice.id)
                    }
                    Text("macOS").tag("")
                }.accessibilityIdentifier("VoiceEngine")
                Button { dialogue.stopPreview(); browse = true } label: {
                    Label("Скачать голоса…", systemImage: "arrow.down.circle")
                }.accessibilityIdentifier("BrowseVoices")
                Menu {
                    Button("Импортировать Piper…", action: importVoice)
                    if let selected {
                        Button("Удалить модель…", role: .destructive) { removal = selected }.disabled(dialogue.active)
                    }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Файлы озвучки")
                if importing { ProgressView().controlSize(.small) }
            }
            HStack(spacing: 10) {
                if let selected {
                    if selected.speakers.count > 1 {
                        Picker("Голос", selection: $dialogue.choice.speakerID) {
                            ForEach(selected.speakers) { speaker in Text(speaker.name).tag(speaker.id) }
                        }.accessibilityIdentifier("VoiceSpeaker")
                    } else {
                        Text("Голос")
                        Spacer()
                        Text("Только \(selected.displayName)").foregroundStyle(.secondary).lineLimit(1)
                    }
                } else {
                    Picker("Голос", selection: Binding(get: { dialogue.choice.voiceID }, set: selectVoice)) {
                        Text("По умолчанию").tag("")
                        ForEach(systemVoices, id: \.identifier) { voice in
                            Text("\(voice.name) · \(voice.language)").tag(voice.identifier)
                        }
                        if !dialogue.choice.voiceID.isEmpty && !systemVoices.contains(where: { $0.identifier == dialogue.choice.voiceID }) {
                            Text("Недоступен").tag(dialogue.choice.voiceID)
                        }
                    }.accessibilityIdentifier("VoiceSpeaker")
                }
                Button { app.voice.stop(); dialogue.preview() } label: {
                    Label(dialogue.previewing ? "Остановить" : "Послушать", systemImage: dialogue.previewing ? "stop.fill" : "play.fill")
                }.disabled(dialogue.active).accessibilityIdentifier("PreviewVoice")
            }
            HStack(spacing: 12) {
                Slider(value: $dialogue.choice.speed, in: 0.7...1.4, step: 0.05) { Text("Скорость") }
                Text(dialogue.choice.speed.formatted(.number.precision(.fractionLength(1...2))) + "×")
                    .monospacedDigit().frame(minWidth: 42, alignment: .trailing)
            }
            if let message = dialogue.previewError { Text(message).font(.callout).foregroundStyle(.secondary) }
        }.disabled(importing || dialogue.active)
    }

    private var directVoice: some View {
        Section {
            let provider = models.liveProvider(id: dialogue.liveProviderID)
            if models.liveProviders.count > 1 || (provider == nil && !models.liveProviders.isEmpty) {
                Picker("Сервер OpenAI", selection: Binding(get: { provider?.id }, set: { dialogue.liveProviderID = $0 })) {
                    Text("Выбрать…").tag(nil as UUID?)
                    ForEach(models.liveProviders) { server in Text(server.name).tag(Optional(server.id)) }
                }
            }
            HStack(spacing: 10) {
                Picker("Голос", selection: $dialogue.liveVoice) {
                    ForEach(GPTLiveSocket.voices, id: \.self) { name in Text(name.capitalized).tag(name) }
                }.accessibilityIdentifier("GPTLiveVoice")
                Button {
                    app.voice.stop()
                    dialogue.previewLive(using: models)
                } label: {
                    if dialogue.preparingPreview {
                        HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Отмена") }
                    } else {
                        Label(dialogue.previewing ? "Остановить" : "Послушать",
                              systemImage: dialogue.previewing ? "stop.fill" : "play.fill")
                    }
                }
                .disabled(provider == nil || configured != provider?.id)
                .accessibilityIdentifier("PreviewLiveVoice")
            }
            LabeledContent("Веб-поиск", value: "OpenAI · автоматически")
                .accessibilityIdentifier("GPTLiveWebSearch")
            LiveScreenRow(settings: dialogue.liveScreen)
            if provider == nil || configured != provider?.id {
                Button("Настроить ключ OpenAI…") { app.openSettings(.models, source: .cloud) }
            }
            if let message = dialogue.previewError { Text(message).font(.callout).foregroundStyle(.secondary) }
        } footer: {
            Text("GPT Live сам решает, когда искать в интернете. Разговор, поиск и образец голоса оплачиваются по тарифам OpenAI. При прослушивании образца микрофон выключен.")
                .fixedSize(horizontal: false, vertical: true)
        }.disabled(dialogue.active)
        .task(id: models.liveProvider(id: dialogue.liveProviderID)) {
            if let server = models.liveProvider(id: dialogue.liveProviderID), models.hasKey(for: server.id) {
                configured = server.id
            } else {
                configured = nil
            }
        }
    }

    private var controls: some View {
        Section {
            if !dialogue.usesGPTLive {
                ScreenViewingRow(viewing: dialogue.screenViewing, dialogue: dialogue, models: models, chat: app.workspace.chat)
                HStack {
                    Toggle("Быстрые ответы", isOn: $dialogue.fastReplies)
                        .toggleStyle(.checkbox)
                        .accessibilityIdentifier("FastVoiceReplies")
                        .help("Сократить размышление и начать озвучку раньше, когда можно ответить сразу.")
                    Spacer()
                    Button("Источники и навыки…", systemImage: "slider.horizontal.3") { showSources = true }
                        .accessibilityIdentifier("VoiceSources")
                }
                .disabled(dialogue.active)
            }
            HStack {
                Toggle("Приглушать фон", isOn: $dialogue.duckBackground)
                    .toggleStyle(.checkbox)
                    .accessibilityIdentifier("DuckBackgroundAudio")
                    .help("Музыка и видео звучат тише, пока говорит Noikos. Уровень громкости Mac сохраняется.")
                Spacer()
                Button("Промежуточные реплики…", systemImage: "quote.bubble") { showCues = true }
                    .accessibilityIdentifier("VoiceCues")
            }
            VoiceShortcutPicker(shortcut: app.voiceShortcut)
        } footer: {
            Text("Удерживайте клавишу в любом приложении. Отпустите, чтобы отправить. В чате потяните кнопку записи вверх для Live.")
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var voiceHelp: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Голосовой разговор").font(.title2.bold())
            Text("Одна запись — одна реплика. Микрофон выключается при отпускании кнопки. В Live разговор продолжается даже при закрытом окне. Для завершения нажмите красную трубку или Esc.")
            Text("В режиме «Модель чата» распознавание и озвучка работают на Mac. GPT Live ведёт отдельный разговор и получает аудио. Просмотр экрана включается для каждого режима отдельно.")
            if dialogue.usesGPTLive {
                Text("GPT Live получает запись после отпускания в темпе речи. Для ответа без этой задержки потяните кнопку вверх. Разговор не добавляется в чат.")
                Text("Поиск выполняет OpenAI через GPT-6 Luna. Локальные навыки, память и документы Noikos в этом разговоре недоступны.")
            } else {
                if models.hasSelection { Text("Модель чата — \(models.activeName).") }
                Text("Быстрые ответы сокращают размышление. Доступ к поиску, памяти и документам настраивается в «Источниках и навыках».")
                Text("В «Скачать голоса» выберите язык и модель. Если дикторов несколько, они появятся в списке «Голос».")
                Text("Для импорта Piper выберите .onnx с одноимённым файлом .onnx.json рядом.")
                    .foregroundStyle(.secondary)
            }
        }.fixedSize(horizontal: false, vertical: true).frame(width: 310).padding(18)
    }

    private func refreshRecognition() {
        recognition.refreshFromDisk()
        dialogue.refreshRecognizerAvailability()
    }

    private func changeOutputLanguage(_ code: String) {
        var next = dialogue.choice
        next.language = code
        next.voiceID = library.installed.first { $0.languageCode.hasPrefix(code + "_") }?.id ?? ""
        next.speakerID = next.voiceID == VoiceLibrary.sileroID ? SpeechChoice.preferredSpeaker : 0
        dialogue.choice = next
    }

    private func selectVoice(_ id: String) {
        dialogue.previewError = nil
        var next = dialogue.choice
        if let model = library.installed.first(where: { $0.id == id }),
           let language = DialogueLanguage(locale: model.languageCode) {
            next.language = language.rawValue
        }
        next.voiceID = id
        next.speakerID = id == VoiceLibrary.sileroID ? SpeechChoice.preferredSpeaker : 0
        if id == dialogue.choice.voiceID { next.speakerID = dialogue.choice.speakerID }
        dialogue.choice = next
    }

    private func importVoice() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "onnx") ?? .item]
        panel.message = "Выберите модель Piper .onnx. Рядом должен быть одноимённый файл .onnx.json."
        filePanel.present(panel) { url in loadVoice(from: url) }
    }

    private func loadVoice(from url: URL) {
        dialogue.stopPreview()
        importing = true
        Task {
            defer { importing = false }
            do { selectVoice(try await library.importModel(from: url).id) }
            catch { dialogue.previewError = error.localizedDescription }
        }
    }
}

struct VoiceLanguagePicker: View {
    enum Field: String {
        case recognition = "Язык распознавания"
        case output = "Язык озвучки"
        case live = "Язык"
    }

    let field: Field
    @Binding var selection: String

    var body: some View {
        Picker(field.rawValue, selection: $selection) {
            ForEach(DialogueLanguage.allCases, id: \.self) { language in
                Text(language.title).tag(language.rawValue)
            }
            if field == .recognition { Text("Авто").tag("auto") }
        }
        .accessibilityIdentifier(field == .output ? "VoiceOutputLanguage" : "VoiceLanguage")
    }
}

struct VoiceRecognitionSettings: View {
    @Binding var selection: VoiceRecognizer
    let language: String
    @ObservedObject var library: GigaAMLibrary
    let active: Bool
    @State private var managing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Picker("Распознавание", selection: $selection) {
                    ForEach(VoiceRecognizer.allCases, id: \.self) { engine in
                        if engine.supports(language: language), engine != .gigaAM || library.installed {
                            Text(engine.rawValue).tag(engine)
                        }
                    }
                }
                .accessibilityIdentifier("VoiceRecognizer")
                Button { managing = true } label: {
                    Label("Модели…", systemImage: "square.grid.2x2")
                }
                .accessibilityIdentifier("ManageRecognitionModels")
            }
            .disabled(active)
            if let error = library.error { VoiceRecognitionError(message: error) }
        }
        .sheet(isPresented: $managing) {
            VoiceRecognitionModelManager(library: library, selection: selection, language: language, active: active) { engine in
                if selection != engine { selection = engine }
                managing = false
            } remove: {
                if library.remove(), selection == .gigaAM { selection = .builtIn(for: language) }
            }
            .interactiveDismissDisabled(library.progress != nil)
        }
    }
}

struct VoiceRecognitionModelManager: View {
    @ObservedObject var library: GigaAMLibrary
    let selection: VoiceRecognizer
    let language: String
    let active: Bool
    let select: (VoiceRecognizer) -> Void
    let remove: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingRemoval = false

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Модели распознавания").font(.title3.weight(.semibold)).padding(.bottom, 4)
            builtIn(.tinyASR)
            gigaAMModel
            builtIn(.system)
            if let progress = library.progress {
                ProgressView(value: progress).accessibilityLabel("Загрузка GigaAM")
                Text("Не закрывайте окно до завершения загрузки.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if confirmingRemoval {
                HStack {
                    Text("Удалить GigaAM v3?")
                    Spacer()
                    Button("Отмена") { confirmingRemoval = false }
                    Button("Удалить", role: .destructive) {
                        confirmingRemoval = false
                        if !active { remove() }
                    }.disabled(active)
                }.padding(.top, 4)
            }
            if let error = library.error { VoiceRecognitionError(message: error) }
            HStack {
                Spacer()
                if library.progress != nil {
                    Button("Отменить загрузку", action: library.cancelDownload)
                } else {
                    Button("Готово") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            }.padding(.top, 7)
        }
        .padding(22)
        .frame(width: 414)
    }

    private func builtIn(_ engine: VoiceRecognizer) -> some View {
        let compatible = engine.supports(language: language)
        let actionable = compatible && !active && library.progress == nil && !confirmingRemoval
        let status = compatible ? (engine == selection ? "Выбрано" : "Выбрать") : "Недоступно в режиме «Авто»"
        return Button { select(engine) } label: {
            modelLabel(engine, status: status, detail: "Встроено", highlighted: actionable && engine != selection)
        }
        .buttonStyle(.bordered)
        .disabled(!actionable)
    }

    private var gigaAMModel: some View {
        let compatible = VoiceRecognizer.gigaAM.supports(language: language)
        let actionable = library.progress == nil && !confirmingRemoval && (!library.installed || (compatible && !active))
        let status: String
        if library.progress != nil { status = "Загрузка…" }
        else if !library.installed { status = "Скачать" }
        else if !compatible { status = "Установлено" }
        else { status = selection == .gigaAM ? "Выбрано" : "Выбрать" }

        return HStack(spacing: 8) {
            Button {
                if library.installed { select(.gigaAM) }
                else { library.download() }
            } label: {
                modelLabel(.gigaAM, status: status, detail: compatible ? "225 МБ" : "Только русский",
                           highlighted: actionable && selection != .gigaAM)
            }
            .buttonStyle(.bordered)
            .disabled(!actionable)
            .accessibilityIdentifier(library.installed ? "SelectGigaAM" : "DownloadGigaAM")
            if library.installed {
                RemoveButton("Удалить GigaAM v3") { confirmingRemoval = true }
                    .disabled(active || confirmingRemoval)
                    .accessibilityIdentifier("RemoveGigaAM")
            }
        }
    }

    private func modelLabel(_ engine: VoiceRecognizer, status: String, detail: String, highlighted: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: engine.symbol).font(.system(size: 15)).foregroundStyle(Color.secondary)
                .frame(width: 18).accessibilityHidden(true)
            Text(engine.rawValue).font(.body.weight(.medium)).foregroundStyle(Color.primary)
            Text(detail).font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 10)
            Text(status).font(.callout).foregroundStyle(highlighted ? Color.accentForeground : Color.secondary)
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, minHeight: 40)
        .contentShape(Rectangle())
    }
}

private struct VoiceRecognitionError: View {
    let message: String

    var body: some View {
        Label(message, systemImage: "exclamationmark.circle")
            .font(.caption).foregroundStyle(Color.errorText)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct MicrophonePicker: View {
    @Binding var selection: String
    @ObservedObject var dictation: VoiceInput
    @State private var devices: [VoiceMicrophone] = []

    var body: some View {
        Picker("Микрофон", selection: $selection) {
            Text("Системный").tag("")
            if !devices.isEmpty { Divider() }
            ForEach(devices) { device in
                Text(device.name).tag(device.id)
            }
            if !selection.isEmpty && !devices.contains(where: { $0.id == selection }) {
                Text("Микрофон недоступен").tag(selection)
            }
        }
        .lineLimit(1)
        .disabled(dictation.listening)
        .accessibilityIdentifier("VoiceMicrophone")
        .help("Для диктовки и разговора. Вывод звука остаётся системным.")
        .onAppear { devices = VoiceMicrophone.available() }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)
            .merge(with: NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification))
            .merge(with: NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
            .receive(on: DispatchQueue.main)) { _ in
                devices = VoiceMicrophone.available()
            }
    }
}

@MainActor
struct VoiceCatalogSheet: View {
    private enum Page: String, CaseIterable {
        case recommended = "Рекомендуемое", search = "Поиск", installed = "На Mac"

        var symbol: String {
            switch self {
            case .recommended: "sparkles"
            case .search: "magnifyingglass"
            case .installed: "laptopcomputer"
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @ObservedObject var library: VoiceLibrary
    let initialLanguage: String
    var currentVoiceID = ""
    let select: (String) -> Void
    @State private var page = Page.recommended
    @State private var language: String?
    @State private var query = ""
    @State private var error: String?
    @State private var refreshing = false
    @State private var download: Task<Void, Never>?
    @State private var installing: VoiceModel?
    @State private var removal: VoiceModel?
    @State private var deleting = false

    private static let locale = Locale(identifier: "ru")
    private static let recommendedIDs = [
        "ru_RU-dmitri-medium", "ru_RU-irina-medium", "ru_RU-denis-medium", "ru_RU-ruslan-medium",
        "en_US-lessac-medium", "en_US-john-medium"
    ]
    private static let sileroLicense = URL(string: "https://github.com/snakers4/silero-models/blob/master/LICENSE")!

    private func languageTitle(_ code: String) -> String {
        Self.locale.localizedString(forIdentifier: code)?.capitalized(with: Self.locale) ?? code
    }

    private var silero: [VoiceModel] {
        #if arch(arm64)
        [VoiceLibrary.sileroVoice]
        #else
        []
        #endif
    }

    private var voices: [VoiceModel] {
        silero + library.catalog.filter { DialogueLanguage(locale: $0.languageCode) != nil }
    }

    private var languages: [String] {
        Set(voices.map(\.languageCode)).sorted {
            languageTitle($0).localizedStandardCompare(languageTitle($1)) == .orderedAscending
        }
    }

    private var searchLanguage: String {
        let preference = language ?? initialLanguage
        return languages.contains(preference) ? preference : ""
    }

    private var displayed: [VoiceModel] {
        switch page {
        case .recommended:
            let supported = voices
            let picks = silero + Self.recommendedIDs.compactMap { id in supported.first { $0.id == id } }
            return picks.filter { $0.languageCode == initialLanguage } + picks.filter { $0.languageCode != initialLanguage }
        case .search:
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let code = searchLanguage
            return voices.filter { model in
                guard code.isEmpty || code == model.languageCode else { return false }
                let names = [model.name, model.displayName, model.id, model.languageName, languageTitle(model.languageCode)]
                    + model.speakers.map(\.name)
                return term.isEmpty || names.contains { $0.localizedStandardContains(term) }
            }
        case .installed:
            return library.installed
        }
    }

    private var busy: Bool { installing != nil || deleting }
    private var canCancelDownload: Bool { installing.map { $0.id != VoiceLibrary.sileroID } ?? false }

    var body: some View {
        let shown = displayed
        VStack(spacing: 12) {
            HStack {
                Text("Каталог голосов").font(.title2.bold())
                Spacer()
                if page != .installed {
                    if refreshing {
                        ProgressView().controlSize(.small).accessibilityLabel("Обновляется каталог Piper")
                    }
                    RoundButton("arrow.clockwise", "Обновить каталог Piper") { Task { await refresh() } }
                        .disabled(refreshing || busy)
                }
            }
            ChoiceBar(title: "Каталог голосов", choices: Page.allCases, selection: $page, compact: true) { tab in
                Label(tab.rawValue, systemImage: tab.symbol)
            }.accessibilityIdentifier("VoiceCatalogPage")
            if page == .search {
                HStack {
                    Picker("Язык", selection: Binding(get: { searchLanguage }, set: { language = $0 })) {
                        Text("Все языки").tag("")
                        ForEach(languages, id: \.self) { code in Text(languageTitle(code)).tag(code) }
                    }.labelsHidden().accessibilityLabel("Язык").frame(width: 204)
                    TextField("Поиск голосов", text: $query, prompt: Text("Имя, язык или диктор"))
                        .textFieldStyle(.roundedBorder).accessibilityIdentifier("SearchVoices")
                }
            }
            List(shown) { model in voiceRow(model) }
                .listStyle(.bordered)
                .overlay {
                    if shown.isEmpty && (!refreshing || page == .installed) {
                        Text(page == .installed ? "На Mac пока нет скачанных или импортированных голосов."
                                                : "Подходящих голосов нет.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            if let error {
                Text(error).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if page != .installed {
                    Link("Piper на Hugging Face", destination: PiperCatalogEntry.source)
                        .buttonStyle(AccentLinkStyle()).font(.callout)
                }
                Spacer()
                Button(canCancelDownload ? "Отменить загрузку" : "Закрыть") {
                    if canCancelDownload { download?.cancel() }
                    else { dismiss() }
                }.keyboardShortcut(.cancelAction).disabled(deleting)
            }
        }
        .frame(width: 548, height: 416).padding(20)
        .interactiveDismissDisabled(busy)
        .task {
            if library.catalog.isEmpty { await refresh() }
        }
        .onDisappear { download?.cancel() }
        .confirmationDialog("Переместить голос в Корзину?", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), titleVisibility: .visible, presenting: removal) { model in
            Button("Удалить", role: .destructive) { remove(model) }
            Button("Отмена", role: .cancel) {}
        } message: { model in
            Text(model.id == VoiceLibrary.sileroID ? "Удалятся модель Silero v5 и все пять её голосов." : model.title)
        }
    }

    private func voiceRow(_ model: VoiceModel) -> some View {
        let installed = library.installed.contains { $0.id == model.id }
        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(model.id == VoiceLibrary.sileroID ? "Silero v5 · 5 голосов" : model.displayName).fontWeight(.medium)
                Text(detail(model, installed: installed)).font(.caption).foregroundStyle(.secondary)
                if model.id == VoiceLibrary.sileroID {
                    HStack(spacing: 8) {
                        if let url = model.modelCardURL { Link("Silero Team", destination: url) }
                        Link("CC BY-NC-SA 4.0", destination: Self.sileroLicense)
                    }.buttonStyle(AccentLinkStyle()).font(.caption)
                } else if let url = model.modelCardURL {
                    Link("Карточка и условия", destination: url).buttonStyle(AccentLinkStyle()).font(.caption)
                }
            }
            Spacer(minLength: 0)
            actions(model, installed: installed).fixedSize()
        }
        .padding(.vertical, 5)
        .controlSize(.small)
    }

    private func detail(_ model: VoiceModel, installed: Bool) -> String {
        var parts = [model.languageName]
        if model.id == VoiceLibrary.sileroID {
            parts.append(installed ? "≈ 900 МБ" : "≈ 320 МБ загрузка · 900 МБ на диске")
        } else {
            parts.append(model.id.hasPrefix("local-") ? "Импортирован" : "Piper")
            if !model.qualityTitle.isEmpty { parts.append(model.qualityTitle) }
            if let size = model.sizeBytes { parts.append(ModelFile.format(size)) }
            if model.speakers.count > 1 { parts.append("Дикторов — \(model.speakers.count)") }
        }
        if installed && page != .installed { parts.insert("На Mac", at: 0) }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    @ViewBuilder private func actions(_ model: VoiceModel, installed: Bool) -> some View {
        if installed {
            if currentVoiceID == model.id {
                Label("Выбран", systemImage: "checkmark").font(.caption).foregroundStyle(.secondary)
            } else {
                Button("Выбрать") { select(model.id); dismiss() }.buttonStyle(.bordered).disabled(busy)
            }
            if page == .installed {
                Button(role: .destructive) { removal = model } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless).disabled(busy)
                    .help("Удалить голос…").accessibilityLabel("Удалить \(model.displayName)")
            }
        } else if model.id == VoiceLibrary.sileroID && (library.installingSilero || installing?.id == model.id) {
            ProgressView().controlSize(.small)
            Text("Устанавливается").font(.caption).foregroundStyle(.secondary)
        } else if installing?.id == model.id {
            ProgressView(value: library.progress[model.id] ?? 0).frame(width: 70)
            RoundButton("xmark", "Отменить загрузку") { download?.cancel() }
        } else {
            Button("Скачать") { install(model) }.buttonStyle(.bordered)
                .disabled(busy || (model.id != VoiceLibrary.sileroID && !library.engineAvailable))
        }
    }

    private func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        error = nil
        defer { refreshing = false }
        do { try await library.refreshCatalog() }
        catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }

    private func install(_ model: VoiceModel) {
        error = nil
        installing = model
        download = Task {
            defer { installing = nil; download = nil }
            do {
                try await library.install(model)
                guard !Task.isCancelled else { return }
                select(model.id)
                dismiss()
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    private func remove(_ model: VoiceModel) {
        error = nil
        deleting = true
        Task {
            defer { deleting = false }
            do {
                try await library.remove(model)
                if currentVoiceID == model.id { select("") }
            } catch { self.error = error.localizedDescription }
        }
    }
}
