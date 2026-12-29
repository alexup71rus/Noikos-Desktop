import SwiftUI
import UniformTypeIdentifiers

enum PreferencesPage: String, CaseIterable, Identifiable {
    case general = "Основные"
    case models = "Модели"
    case voice = "Голос"
    case companion = "Персонаж"
    case generation = "Генерация"
    case skills = "Навыки"
    case tools = "Инструменты"
    case facts = "Память"
    case documents = "Документы"
    case kiwix = "Знания"
    case mcp = "Серверы MCP"
    case server = "Локальный сервер"
    case about = "О программе"

    var id: String { rawValue }
    var icon: String {
        switch self {
        case .general: "gearshape"
        case .models: "cpu"
        case .server: "server.rack"
        case .generation: "slider.horizontal.3"
        case .voice: "waveform"
        case .companion: "cloud"
        case .skills: "square.stack.3d.up"
        case .mcp: "cable.connector"
        case .tools: "wrench.and.screwdriver"
        case .facts: "brain.head.profile"
        case .documents: "folder"
        case .kiwix: "books.vertical"
        case .about: "info.circle"
        }
    }
}

struct DesktopPreferences: View {
    @EnvironmentObject private var app: ApplicationController
    @ObservedObject var workspace: DesktopWorkspace
    @State private var modelChange: ContextChangeConfirmation?

    var body: some View {
        NavigationSplitView {
            PreferencesSidebar(selection: $app.preferences)
                .navigationSplitViewColumnWidth(min: 186, ideal: 204, max: 258)
        } detail: {
            VStack(spacing: 0) {
                if workspace.generating && app.preferences == .models {
                    Text("Менять модели можно после завершения ответа.").foregroundStyle(.secondary).padding(.top, 8)
                }
                Group {
                    switch app.preferences {
                    case .general: GeneralPreferences(settings: app.generalSettings, chat: workspace.chat,
                                                      models: workspace.models, kiwix: workspace.hub.kiwix)
                    case .models:
                        DesktopModelsSettings(catalog: workspace.models, source: $app.modelSource,
                            selection: ChatModelSelection(chat: workspace.chat, pending: $modelChange) {
                                workspace.models.error = $0
                            })
                            .disabled(workspace.generating)
                            .confirmContextChange($modelChange)
                    case .server:
                        LocalServerSettings(server: app.localServer, catalog: workspace.models)
                    case .generation:
                        GenerationPreferences(chat: workspace.chat, models: workspace.models, memory: workspace.modelMemory)
                    case .voice: VoicePreferences(dialogue: app.dialogue, library: app.voices, models: workspace.models)
                    case .companion: CompanionPreferences(companion: app.companion)
                    case .skills: DesktopSkillsSettings(skills: workspace.skills)
                    case .mcp: DesktopMCPSettings(mcp: workspace.hub.mcp, hub: workspace.hub)
                    case .tools: ToolsPreferences(chat: workspace.chat, hub: workspace.hub)
                    case .facts: FactsPreferences(hub: workspace.hub)
                    case .documents: SourcesPreferences(hub: workspace.hub, sources: workspace.hub.documents)
                    case .kiwix: KnowledgePreferences(hub: workspace.hub, store: workspace.hub.kiwix)
                    case .about: AboutPreferences()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .id(app.preferences)
            }
            .navigationTitle(app.preferences.rawValue)
        }
        .navigationSplitViewStyle(.balanced)
        .desktopPalette()
    }
}

private struct PreferencesSidebar: View {
    @Binding var selection: PreferencesPage
    @FocusState private var focused: PreferencesPage?
    @State private var hovered: PreferencesPage?
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(PreferencesPage.allCases) { page in
                        if page == .skills || page == .mcp {
                            Rectangle().fill(Color.sidebarLabel.opacity(contrast == .increased ? 0.4 : 0.13))
                                .frame(height: 1).padding(.horizontal, 9).padding(.vertical, 7)
                                .accessibilityHidden(true)
                        }
                        row(page).id(page)
                    }
                }
                .padding(.horizontal, 9).padding(.vertical, 7)
            }
            .onAppear { reader.scrollTo(selection) }
            .onChange(of: selection) { _, page in reader.scrollTo(page) }
            .onMoveCommand { direction in
                guard direction == .up || direction == .down else { return }
                let pages = PreferencesPage.allCases
                guard let index = pages.firstIndex(of: focused ?? selection) else { return }
                let next = index + (direction == .down ? 1 : -1)
                guard pages.indices.contains(next) else { return }
                selection = pages[next]
                focused = selection
            }
        }
        .navigationTitle("Настройки")
    }

    private func row(_ page: PreferencesPage) -> some View {
        let active = selection == page
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return Button {
            selection = page
            // Return from keyboard navigation without leaving a focus ring
            // on the previously focused row. Preserve Tab, arrows and Space.
            if let event = NSApp.currentEvent, event.type == .leftMouseDown || event.type == .leftMouseUp {
                focused = nil
            }
        } label: {
            HStack(spacing: 9) {
                Image(systemName: page.icon)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(active ? Color.selectedLabel : .accentForeground)
                    .frame(width: 19).accessibilityHidden(true)
                Text(page.rawValue)
                    .font(.system(size: 13, weight: active ? .semibold : .regular))
                    .foregroundStyle(active ? Color.selectedLabel : .sidebarLabel)
                    .lineLimit(1).minimumScaleFactor(0.92)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            .background(active ? Color.selectedSurface : .sidebarLabel.opacity(hovered == page ? 0.06 : 0), in: shape)
            .overlay {
                if active && contrast == .increased { shape.strokeBorder(Color.selectedLabel) }
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .focused($focused, equals: page)
        .onHover { inside in
            if inside { hovered = page } else if hovered == page { hovered = nil }
        }
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("Preferences." + String(describing: page))
    }
}

private struct GenerationPreferences: View {
    @ObservedObject var chat: ChatSession
    @ObservedObject var models: ModelCatalog
    @ObservedObject var memory: ModelMemory
    @State private var adapterImport = false
    @State private var busy = false
    @State private var info: String?
    @State private var removal: ModelStudioAdapter?
    @State private var contextChange: ContextChangeConfirmation?

    var body: some View {
        Form {
            Section {
                Picker("Окно контекста", selection: Binding(get: { chat.settings.contextLimit }, set: {
                    chat.changeContextLimit($0, confirmIn: $contextChange)
                })) {
                    ForEach(chat.settings.windowChoices(for: chat.capabilities), id: \.self) { choice in
                        let limit = ContextWindow.limit(choice, maximum: chat.capabilities.maxContext)
                        if limit.isMultiple(of: 1024) {
                            Text("\(limit / 1024)K · \(limit) токенов").tag(choice)
                        } else {
                            Text("\(limit) токенов").tag(choice)
                        }
                    }
                }
                Toggle("Сжимать длинные диалоги", isOn: $chat.settings.autoCompact)
                    .help("При заполнении \(HistoryDefaults.current.thresholdPercent) % контекста SuperGem заменяет старые реплики краткой сводкой для модели. В чате остаются все сообщения.")
                switch chat.capabilities.thinking {
                case .toggle: Toggle("Рассуждения", isOn: $chat.settings.thinking)
                case .always: LabeledContent("Рассуждения", value: "Всегда")
                case .effort:
                    Picker("Рассуждения", selection: $chat.settings.effort) {
                        ForEach(models.remoteProfile.reasoningLevels, id: \.self) { Text($0.title).tag($0) }
                    }
                default: EmptyView()
                }
                if chat.supportsTemperature {
                    Toggle("Задать температуру", isOn: Binding(get: { chat.settings.temperature != nil }, set: {
                        chat.settings.temperature = $0 ? chat.capabilities.defaultTemperature ?? 0.7 : nil
                    }))
                    if let temperature = chat.settings.temperature {
                        HStack {
                            Slider(value: Binding(get: { chat.settings.temperature ?? temperature }, set: { chat.settings.temperature = $0 }),
                                   in: 0...2, step: 0.05)
                            Text(temperature.formatted(.number.precision(.fractionLength(2)))).monospacedDigit()
                        }
                    }
                }
                if !chat.capabilities.details.isEmpty && chat.capabilities.details != models.activeName {
                    Text(chat.capabilities.details).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            } header: {
                Text(models.activeName)
            } footer: {
                if models.hasSelection {
                    if models.isRemote {
                        Text("Окно задаёт объём истории для этой модели. У провайдера может быть свой предел.")
                    } else {
                        Text("Параметры сохраняются для каждой модели. Длинные диалоги требуют больше памяти.")
                    }
                }
            }
            .disabled(!models.hasSelection)
            if let model = models.current {
                let mode = chat.computeMode(for: model)
                Section {
                    ComputeModePicker(chat: chat, model: model, contextChange: $contextChange)
                    if mode.usesCPUThreads {
                        CPUThreadPicker(chat: chat, model: model)
                    }
                } header: {
                    Text("Локальная генерация")
                } footer: {
                    if mode == .hybrid {
                        Text("CPU обрабатывает экспертов, GPU ускоряет остальные слои. macOS может освобождать память, занятую весами экспертов.")
                    } else if mode == .cpu {
                        Text("Число потоков сохраняется для этой модели и меняется со следующего запроса.")
                    }
                }
            }
            Section {
                Toggle("Загружать при запуске и смене модели", isOn: $memory.preloadEnabled)
                    .accessibilityIdentifier("PreloadLocalModel")
                Toggle("Готовить историю при запуске и смене чата", isOn: $memory.preloadHistoryEnabled)
                    .padding(.leading, 14)
                    .disabled(!memory.preloadEnabled)
                    .foregroundStyle(memory.preloadEnabled ? .primary : .secondary)
                    .accessibilityIdentifier("PreloadLocalHistory")
                Toggle(isOn: $memory.modeCacheEnabled) {
                    Text("Быстро переключаться между текстом и голосом")
                    Group {
                        if memory.savedModeBytes > 0 {
                            let size = max(1, Int((Double(memory.savedModeBytes) / 1_048_576).rounded()))
                            Text("Дополнительный кеш занимает \(size) МиБ. Отключите, чтобы освободить память.")
                        } else {
                            Text("После переключения SuperGem хранит контекст обоих режимов в памяти до смены чата или выгрузки модели.")
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityIdentifier("CacheConversationModes")
                Picker("Выгружать при простое", selection: $memory.idleMinutes) {
                    ForEach(ModelMemory.intervals, id: \.self) { minutes in
                        Text(intervalTitle(minutes)).tag(minutes)
                    }
                }.accessibilityIdentifier("LocalModelIdleTime")
                if models.current != nil {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            if models.checkingModel || memory.isLoading || chat.compactingHistory { ProgressView().controlSize(.small) }
                            Text(modelStatus).foregroundStyle(.secondary)
                                .accessibilityIdentifier("LocalModelState")
                            Spacer()
                            ModelMemoryButton(memory: memory, compact: true)
                                .disabled(chat.localGenerationActive || models.checkingModel)
                        }
                        if let progress = memory.historyPreparationProgress {
                            ProgressView(value: progress) {
                                Text("Подготовка истории · \(Int(progress * 100)) %")
                                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                            }
                            .controlSize(.small)
                            .tint(Color.actionFill)
                            .accessibilityIdentifier("LocalHistoryPreparationProgress")
                        }
                    }
                    if let error = memory.loadError { Text(error).font(.callout).foregroundStyle(Color.errorText) }
                }
                if let other = memory.otherResidentModel {
                    HStack {
                        Text("В памяти · \(other.displayName)").lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Выгрузить") { memory.unload() }.disabled(chat.localGenerationActive)
                    }
                }
            } header: {
                Text("Память локальных моделей")
            } footer: {
                if memory.idleMinutes == 0 {
                    Text("SuperGem не выгружает модель при простое. macOS может освободить часть памяти и при необходимости снова прочитать данные из файла модели.")
                } else {
                    Text("Таймер запускается после загрузки модели и каждого ответа.")
                }
            }
            if models.current?.family.supportsStudioAdapter == true {
                adapterControls
            }
        }
        .formStyle(.grouped)
        .onChange(of: models.selectionID) { _, _ in info = nil }
        .fileImporter(isPresented: $adapterImport, allowedContentTypes: [.item], allowsMultipleSelection: true) { response in
            busy = true
            Task {
                defer { busy = false }
                do { info = try await chat.adapters.importAdapter(response.get()) }
                catch { info = error.localizedDescription }
            }
        }
        .alert("Удалить адаптер с Mac?", isPresented: .init(get: { removal != nil }, set: { if !$0 { removal = nil } }),
               presenting: removal) { adapter in
            Button("Отмена", role: .cancel) {}
            Button("Удалить", role: .destructive) {
                do { try chat.adapters.remove(adapter); info = nil }
                catch { info = error.localizedDescription }
            }
        } message: { adapter in Text(adapter.title) }
        .confirmContextChange($contextChange)
    }

    private var modelStatus: String {
        if models.checkingModel { return "Проверка модели…" }
        if memory.isLoading { return "Загрузка модели…" }
        if chat.compactingHistory { return "Сжимаю историю…" }
        return memory.isLoaded ? "Модель в памяти" : "Модель не загружена"
    }

    private func intervalTitle(_ minutes: Int) -> String {
        switch minutes {
        case 0: "Никогда"
        case 60: "Через час"
        case 120: "Через 2 часа"
        default: "Через \(minutes) мин"
        }
    }

    private var adapterControls: some View {
        Section("Адаптеры LoRA") {
            if !chat.adapters.available.isEmpty {
                Picker("Адаптер", selection: Binding(get: { chat.adapters.selected?.id }, set: chat.adapters.select)) {
                    Text("Без адаптера").tag(nil as String?)
                    ForEach(chat.adapters.available) { Text($0.title).tag(Optional($0.id)) }
                }
                if let adapter = chat.adapters.selected {
                    let strength = Binding(get: { chat.adapters.strength(adapter.id) },
                                           set: { chat.adapters.update(adapter.id, strength: $0) })
                    HStack {
                        Text("Влияние")
                        Slider(value: strength, in: 0...2, step: 0.05)
                        Text(strength.wrappedValue.formatted(.number.precision(.fractionLength(2)))).monospacedDigit()
                    }
                    Button("Удалить «\(adapter.title)»…", role: .destructive) { removal = adapter }
                }
                if chat.hasLocalContext && (chat.adapters.selected != nil || chat.showAdapterChangeAdvice) {
                    Text("После смены активного адаптера или его влияния модель заново прочитает историю.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            HStack {
                Button("Импортировать LoRA…") { adapterImport = true }
                if busy { ProgressView().controlSize(.small) }
            }
            if let info { Text(info).font(.callout).foregroundStyle(.secondary) }
        }.disabled(chat.localGenerationActive || busy)
    }
}

private struct AboutPreferences: View {
    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Prism(size: 52)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("SuperGem Desktop").font(.headline)
                        Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Сборка для разработки")
                            .foregroundStyle(.secondary)
                    }
                }
                Text("Нажмите на кристалл в строке меню для быстрого чата. Правая кнопка открывает меню приложения. Для новой строки нажмите Shift + Return.")
                Button("Показать данные в Finder") { NSWorkspace.shared.open(DesktopPaths.root) }
                if let url = Bundle.main.url(forResource: "Licenses", withExtension: nil) {
                    Button("Лицензии компонентов") { NSWorkspace.shared.open(url) }
                }
            }
        }.formStyle(.grouped)
    }
}
