import SwiftUI

enum ModelSource: String, CaseIterable {
    case local = "На Mac", recommended = "Рекомендуемое", download = "Поиск", cloud = "Облако"

    var symbol: String {
        switch self {
        case .local: "laptopcomputer"
        case .recommended: "sparkles"
        case .download: "magnifyingglass"
        case .cloud: "cloud"
        }
    }
}

@MainActor
struct DesktopModelsSettings: View {
    @State private var filePanel = FilePanelHost()
    @ObservedObject var catalog: ModelCatalog
    @Binding var source: ModelSource
    @State private var confirmation: Confirmation?

    private enum Confirmation {
        case trashReference(ModelFile)
        case deleteModel(ModelFile)
        case deletePartial(ModelFile)
        case cancelDownload
        case deleteAllDownloads

        var title: String {
            switch self {
            case .trashReference(let model): "Переместить «\(model.displayName)» в Корзину?"
            case .deleteModel(let model): "Удалить «\(model.displayName)»?"
            case .deletePartial(let model): "Удалить незавершённую загрузку «\(model.displayName)»?"
            case .cancelDownload: "Отменить загрузку и удалить скачанную часть?"
            case .deleteAllDownloads: "Удалить все скачанные модели?"
            }
        }

        var button: String {
            switch self {
            case .trashReference: "Переместить в Корзину"
            case .cancelDownload: "Отменить загрузку"
            case .deleteAllDownloads: "Удалить скачанные модели"
            default: "Удалить"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ChoiceBar(title: "Источник модели", choices: ModelSource.allCases, selection: $source) { item in
                HStack(spacing: 6) {
                    Image(systemName: item.symbol).accessibilityHidden(true)
                    Text(item.rawValue).minimumScaleFactor(0.9)
                }
                .frame(minWidth: item == .recommended ? 148 : nil)
            }
            .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 3)
            .accessibilityIdentifier("modelSourcePicker")
            Form {
                switch source {
                case .local:
                    installedModels
                    transfers
                    ModelFolderSettings(catalog: catalog)
                case .cloud:
                    DesktopCloudModelsSection(catalog: catalog)
                case .recommended:
                    transfers
                    if catalog.directoryOffline { ModelFolderSettings(catalog: catalog) }
                    recommendedModels
                case .download:
                    transfers
                    if catalog.directoryOffline { ModelFolderSettings(catalog: catalog) }
                    DesktopHuggingFaceSection(catalog: catalog)
                    if !catalog.directoryOffline { ModelFolderSettings(catalog: catalog) }
                }
            }
            .formStyle(.grouped)
        }
        .background(filePanel)
        .confirmationDialog(confirmation?.title ?? "", isPresented: Binding(
            get: { confirmation != nil },
            set: { if !$0 { confirmation = nil } }
        ), titleVisibility: .visible, presenting: confirmation) { action in
            Button(action.button, role: .destructive) {
                switch action {
                case .trashReference(let model): catalog.trashReference(model)
                case .deleteModel(let model): catalog.remove(model)
                case .deletePartial(let model): catalog.deletePartial(model)
                case .cancelDownload: catalog.cancel()
                case .deleteAllDownloads: catalog.removeAllModels()
                }
            }
            Button("Отмена", role: .cancel) {}
        } message: { action in
            if case .trashReference(let model) = action {
                Text("В Корзину попадёт исходный файл GGUF. Другие приложения потеряют к нему доступ. Модуль зрения останется на диске.\n\n\(model.localURL.path)")
            } else if case .deleteAllDownloads = action {
                Text("Удалятся модели, модули зрения и незавершённые загрузки из выбранной папки. Подключённые файлы GGUF и чаты сохранятся.\n\n\(catalog.directory.path)")
            }
        }
        .alert("Не удалось выполнить действие", isPresented: Binding(
            get: { catalog.error != nil },
            set: { if !$0 { catalog.error = nil } }
        )) {
            Button("Закрыть") { catalog.error = nil }
        } message: {
            Text(catalog.error ?? "")
        }
    }

    private var installedModels: some View {
        Section("Локальные модели") {
            HStack(spacing: 10) {
                Button {
                    chooseFile(projectorFor: nil)
                } label: {
                    Label("Открыть GGUF…", systemImage: "folder")
                }
                .buttonStyle(.borderedProminent).tint(.actionFill)
                .disabled(catalog.importingFilename != nil)
                .accessibilityIdentifier("openModelFile")
                Button {
                    source = .recommended
                } label: {
                    Label("Скачать модель", systemImage: "arrow.down")
                }
                Spacer(minLength: 4)
                if catalog.hasModelDownloads {
                    Menu {
                        Button("Удалить все скачанные модели…", role: .destructive) { confirmation = .deleteAllDownloads }
                            .disabled(catalog.downloading != nil || catalog.importingFilename != nil)
                            .accessibilityIdentifier("removeAllModels")
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("Действия со скачанными моделями")
                }
            }
            if let file = catalog.importingFilename {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Проверка «\(file)»…")
                }
            } else if catalog.scanningFolder {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Поиск и проверка GGUF…").foregroundStyle(.secondary)
                }
            } else if catalog.installed.isEmpty {
                Text("Локальных моделей пока нет.").foregroundStyle(.secondary)
            }
            ForEach(catalog.installed) { model in
                installedRow(model)
            }
        }
    }

    @ViewBuilder private var transfers: some View {
        if catalog.downloading != nil || !catalog.paused.isEmpty {
            Section("Загрузки") {
                if let model = catalog.downloading { activeDownload(model) }
                ForEach(catalog.paused) { item in
                    pausedDownload(item)
                }
            }
        }
    }

    @ViewBuilder private var recommendedModels: some View {
        let models = catalog.recommendations
        Section("Лёгкие · до 2 ГБ") {
            ForEach(models.filter { $0.downloadSize < 2_000_000_000 }) {
                ModelDownloadRow(catalog: catalog, model: $0)
            }
        }
        Section("Для повседневных задач") {
            ForEach(models.filter { (2_000_000_000..<10_000_000_000).contains($0.downloadSize) }) {
                ModelDownloadRow(catalog: catalog, model: $0)
            }
        }
        Section("Для Mac с большим объёмом памяти") {
            ForEach(models.filter { $0.downloadSize >= 10_000_000_000 }) {
                ModelDownloadRow(catalog: catalog, model: $0)
            }
        }
    }

    private func chooseFile(projectorFor model: ModelFile?) {
        let picker = NSOpenPanel()
        picker.showsHiddenFiles = true
        picker.canChooseDirectories = false
        picker.message = model == nil ? "Выберите файл .gguf или веса GGUF из папки blobs в Ollama." : "Выберите совместимый модуль зрения GGUF."
        picker.prompt = "Подключить"
        filePanel.present(picker) { url in importFile(url, projectorFor: model) }
    }

    private func importFile(_ url: URL, projectorFor model: ModelFile?) {
        Task {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                if let model { try await catalog.setProjector(url, for: model) }
                else { try await catalog.importModel(url) }
            } catch is CancellationError {
            } catch { catalog.error = error.localizedDescription }
        }
    }

    private func installedRow(_ model: ModelFile) -> some View {
        let selected = catalog.selection == model.id
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                if catalog.canUse(model) {
                    Button {
                        if !selected { catalog.selectLocal(model) }
                    } label: {
                        modelSummary(model, selected: selected)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                } else {
                    modelSummary(model, selected: nil)
                }
                Menu {
                    Button("Показать в Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([model.localURL])
                    }
                    .disabled(!model.isAvailable)
                    if let page = model.repositoryURL {
                        Link("Открыть сборку на Hugging Face", destination: page)
                    }
                    if let origin = model.origin {
                        Link("Лицензия · " + origin.license, destination: origin.terms)
                    }
                    Divider()
                    if model.isReferenced {
                        Button(model.projector == nil ? "Выбрать модуль зрения…" : "Заменить модуль зрения…") {
                            chooseFile(projectorFor: model)
                        }
                        .disabled(!model.isAvailable || catalog.importingFilename != nil)
                        if model.projector != nil {
                            Button("Отключить модуль зрения") {
                                Task {
                                    do { try await catalog.setProjector(nil, for: model) }
                                    catch { catalog.error = error.localizedDescription }
                                }
                            }
                            .disabled(!model.isAvailable || catalog.importingFilename != nil)
                        }
                        if !model.isDiscovered {
                            Divider()
                            Button("Убрать из списка") { catalog.remove(model) }
                                .disabled(catalog.importingFilename != nil)
                            if !ReferencedGGUF.isBlob(model.localURL) {
                                Button("Переместить в Корзину…", role: .destructive) {
                                    confirmation = .trashReference(model)
                                }
                                .disabled(!model.isAvailable || catalog.importingFilename != nil)
                            }
                        }
                    } else {
                        Button("Удалить файлы…", role: .destructive) { confirmation = .deleteModel(model) }
                            .disabled(catalog.downloading != nil)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Действия модели")
            }
            if let error = catalog.inspectionErrors[model.id] {
                Text(error).font(.caption).foregroundStyle(.secondary)
            } else if !model.isAvailable {
                Text("Файл перемещён, изменён или недоступен. Откройте GGUF снова.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if model.projectorURL == nil && (model.projector != nil || model.family == .joyCaption) {
                HStack(spacing: 7) {
                    Text("Только текст")
                        .font(.caption).foregroundStyle(.secondary)
                    if let bundle = catalog.missingProjector(for: model) {
                        Button("Скачать модуль зрения" + (bundle.formattedProjectorSize.map { " · " + $0 } ?? "")) {
                            catalog.download(bundle)
                        }
                        .buttonStyle(AccentLinkStyle())
                        .font(.callout)
                        .controlSize(.small)
                        .disabled(catalog.downloading != nil || catalog.importingFilename != nil)
                    }
                }
            }
        }
        .padding(.vertical, 2)
        .help([model.localURL.path, catalog.installedCapabilities(model)?.details].compactMap { $0 }.joined(separator: "\n"))
    }

    private func modelSummary(_ model: ModelFile, selected: Bool?) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(model.displayName).fontWeight(.medium)
                Text(modelInfo(model)).font(.caption).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            ModelFeatures(model, installed: true, capabilities: catalog.installedCapabilities(model))
            if let selected {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? Color.accentForeground : Color.secondary.opacity(0.5))
                    .font(.title3)
                    .accessibilityHidden(true)
            }
        }
    }

    private func modelInfo(_ model: ModelFile) -> String {
        var items = [model.formattedInstalledSize]
        items.append(model.isDiscovered ? "Из папки" : model.isReferenced ? "Файл на диске" : "Папка загрузок")
        if model.isDiscovered && model.projector == nil && model.family == .qwen3vl { items.append("Только текст") }
        if let capabilities = catalog.installedCapabilities(model) {
            if let context = capabilities.maxContext {
                let limit = min(GenerationSettings.windows.last ?? 16384, context)
                items.append("До " + limit.formatted(.number.locale(Locale(identifier: "ru_RU"))) + " токенов в чате")
            }
        }
        return items.joined(separator: " · ")
    }

    private func activeDownload(_ model: ModelFile) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(model.displayName).fontWeight(.medium)
            ProgressView(value: catalog.progress) {
                Text(transferStatus).font(.caption)
            } currentValueLabel: {
                Text(catalog.formattedProgress).monospacedDigit()
            }
            HStack {
                Button("Пауза") { catalog.pause() }
                Button("Отменить…") { confirmation = .cancelDownload }
            }
            .controlSize(.small)
            .disabled(catalog.isPausing || catalog.isCancelling)
        }
        .padding(.vertical, 3)
    }

    private var transferStatus: String {
        if catalog.isCancelling { return "Отмена…" }
        if catalog.isPausing { return "Приостановка…" }
        if catalog.isVerifying { return "Проверка файла…" }
        return catalog.transferPart.isEmpty ? "Подготовка…" : catalog.transferPart
    }

    private func pausedDownload(_ item: PausedModelDownload) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(item.model.displayName).fontWeight(.medium)
            Text("Скачано \(item.formattedBytes)").font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Продолжить") { catalog.download(item.model) }.disabled(catalog.downloading != nil)
                Button("Удалить…") { confirmation = .deletePartial(item.model) }.disabled(catalog.downloading?.id == item.id)
            }
            .controlSize(.small)
        }
    }
}

@MainActor
private struct DesktopHuggingFaceSection: View {
    @ObservedObject var catalog: ModelCatalog
    @State private var query = ""
    @State private var repositories: [String] = []
    @State private var selectedRepository = ""
    @State private var models: [ModelFile] = []
    @State private var request: SearchRequest?
    @State private var status: String?

    private struct SearchRequest: Equatable {
        enum Kind: Equatable { case search(String), files(String) }
        let id = UUID()
        let kind: Kind
    }

    var body: some View {
        Section("Поиск GGUF на Hugging Face") {
            HStack {
                TextField("Поиск GGUF", text: $query, prompt: Text("Модель или автор/репозиторий"))
                    .labelsHidden()
                    .autocorrectionDisabled()
                    .onSubmit(search)
                    .accessibilityIdentifier("huggingFaceSearch")
                Button("Найти", action: search)
                    .disabled(term.isEmpty)
            }
            if !repositories.isEmpty {
                Picker("Репозиторий", selection: $selectedRepository) {
                    ForEach(repositories, id: \.self) { Text($0).tag($0) }
                }
                .onChange(of: selectedRepository) { _, repository in
                    if !repository.isEmpty { load(repository) }
                }
            }
            if request != nil {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Загрузка каталога…").foregroundStyle(.secondary)
                }
            }
            if let status { Text(status).foregroundStyle(.secondary) }
            ForEach(models) { ModelDownloadRow(catalog: catalog, model: $0) }
        }
        .task(id: request) {
            if let request { await run(request) }
        }
    }

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func search() {
        guard !term.isEmpty else { return }
        repositories = []
        selectedRepository = ""
        if HuggingFace.validRepository(term) { load(term) }
        else {
            models = []
            status = nil
            request = SearchRequest(kind: .search(term))
        }
    }

    private func load(_ repository: String) {
        guard request?.kind != .files(repository) else { return }
        models = []
        status = nil
        request = SearchRequest(kind: .files(repository))
    }

    private func run(_ action: SearchRequest) async {
        defer { if request == action { request = nil } }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        do {
            switch action.kind {
            case .search(let query):
                let result = try await HuggingFace.search(query, session: session)
                try Task.checkCancellation()
                guard request == action else { return }
                repositories = result
                if let first = result.first {
                    selectedRepository = first
                    load(first)
                } else { status = "Репозитории GGUF не найдены." }
            case .files(let repository):
                let result = try await HuggingFace.files(repository, session: session)
                try Task.checkCancellation()
                guard request == action else { return }
                models = result
                if result.isEmpty { status = "В репозитории нет отдельных файлов GGUF для чата." }
            }
        } catch {
            if !Task.isCancelled && request == action { status = error.localizedDescription }
        }
    }
}

@MainActor
private struct ModelDownloadRow: View {
    @ObservedObject var catalog: ModelCatalog
    let model: ModelFile

    var body: some View {
        let installed = catalog.installed.first { $0.id == model.id && $0.isAvailable }
        let missingProjector = installed == nil ? nil : catalog.missingProjector(for: model)
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(model.displayName)
                    .fontWeight(.medium)
                Text(summary(installed))
                    .foregroundStyle(.secondary)
                    .font(.caption)
                originLinks
                if let error = catalog.inspectionErrors[model.id], installed != nil {
                    Text(error).foregroundStyle(.secondary).font(.caption)
                } else if model.family == .auto && installed == nil {
                    Text("Совместимость можно проверить после загрузки.")
                        .foregroundStyle(.secondary).font(.caption)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            actions(installed, missingProjector: missingProjector)
                .fixedSize()
        }
        .controlSize(.small)
        .padding(.vertical, 4)
    }

    @ViewBuilder private var originLinks: some View {
        if let repositoryURL = model.repositoryURL {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { originLinks(to: repositoryURL) }
                VStack(alignment: .leading, spacing: 3) { originLinks(to: repositoryURL) }
            }
            .font(.caption)
            .buttonStyle(AccentLinkStyle())
        }
    }

    @ViewBuilder private func originLinks(to repositoryURL: URL) -> some View {
        if let origin = model.origin {
            if origin.original != repositoryURL {
                Link(origin.author, destination: origin.original).help("Страница автора модели")
            }
            let publisher = model.repo.split(separator: "/").first.map(String.init) ?? origin.author
            Link("GGUF · " + publisher, destination: repositoryURL).help(model.file)
            Link(origin.license, destination: origin.terms).help("Условия использования")
        } else {
            Link(model.repo, destination: repositoryURL).help(model.file)
        }
    }

    private func summary(_ installed: ModelFile?) -> String {
        let vision: Bool
        if let installed {
            vision = catalog.installedCapabilities(installed)?.vision ?? (installed.projectorURL != nil)
        } else {
            vision = model.projector != nil
        }
        let purpose: String
        if model.family == .joyCaption && vision {
            purpose = "Подписи к изображениям"
        } else if vision {
            purpose = "Текст и изображения"
        } else {
            purpose = "Текст"
        }
        guard let installed else { return model.formattedSize + " · " + purpose }
        return "На Mac · " + installed.formattedInstalledSize + " · " + purpose
    }

    @ViewBuilder private func actions(_ installed: ModelFile?, missingProjector: ModelFile?) -> some View {
        if catalog.downloading?.id == model.id {
            Text(catalog.isVerifying ? "Проверяется" : "Скачивается").font(.caption).foregroundStyle(.secondary)
        } else if let paused = catalog.paused.first(where: { $0.id == model.id }) {
            Button("Продолжить") { catalog.download(paused.model) }
                .disabled(!catalog.changingFoldersAllowed || catalog.directoryOffline)
        } else if let installed, catalog.canUse(installed) {
            VStack(alignment: .trailing, spacing: 5) {
                if catalog.selection == model.id {
                    Label("Выбрана", systemImage: "checkmark").font(.caption).foregroundStyle(.secondary)
                } else {
                    Button("Выбрать") { catalog.selectLocal(installed) }
                }
                if let missingProjector, let size = missingProjector.formattedProjectorSize {
                    Button("Модуль зрения · " + size) { catalog.download(missingProjector) }
                        .help("Скачать модуль для работы с изображениями")
                        .disabled(!catalog.changingFoldersAllowed || catalog.directoryOffline)
                }
            }
        } else if installed == nil {
            Button("Скачать") { catalog.download(model) }
                .disabled(!catalog.changingFoldersAllowed || catalog.directoryOffline)
        }
    }
}
