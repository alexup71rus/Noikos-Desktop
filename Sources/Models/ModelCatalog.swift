import Foundation
import Combine

@MainActor
final class ModelCatalog: ObservableObject {
    @Published private(set) var installed: [ModelFile] = []
    @Published private(set) var downloading: ModelFile?
    @Published private(set) var paused: [PausedModelDownload] = []
    @Published private var incompleteCleanup = false
    var hasModelDownloads: Bool {
        !downloaded.isEmpty || !paused.isEmpty || downloading != nil || incompleteCleanup
    }
    @Published private(set) var progress: Double = 0
    @Published private(set) var transferPart = ""
    @Published private(set) var isVerifying = false
    @Published private(set) var isCancelling = false
    @Published private(set) var isPausing = false
    @Published private var inspecting = Set<String>()
    var checkingModel: Bool { inspecting.contains(selection) }
    @Published private var profiles: [String: ModelMetadata.Inspection] = [:]
    @Published private(set) var inspectionErrors: [String: String] = [:]
    @Published private(set) var importingFilename: String?
    @Published var error: String?
    // @Published emits before assignment. Chat settings must follow the committed selection synchronously.
    let selectionChanged = PassthroughSubject<Void, Never>()
    let localModelChanged = PassthroughSubject<Void, Never>()
    @Published private(set) var providerState: SavedProviderState {
        didSet { selectionChanged.send() }
    }
    @Published private(set) var providerRevision = 0
    let providerAccess: ProviderAccess

    func providerDidChange() { providerRevision += 1 }

    @Published var selection: String {
        didSet {
            defaults.set(selection, forKey: "selectedModel")
            selectionChanged.send()
        }
    }
    private var transfer: Task<Void, Never>?
    private var transferID: UUID?
    private var inspection: Task<Void, Never>?
    private let defaults: UserDefaults
    @Published private(set) var directory: URL
    @Published private(set) var adapterDirectory: URL
    @Published var importingAdapter = false {
        didSet { if !importingAdapter && refreshPending { refreshDirectories() } }
    }
    private let defaultDirectory: URL
    private var staging: ModelDownloadStaging
    private let downloadConfiguration: URLSessionConfiguration
    var usingDefaultModels: Bool { directory.path == defaultDirectory.path }
    var usingDefaultAdapters: Bool { adapterDirectory.path == ModelStudioAdapter.directory.path }
    var changingFoldersAllowed: Bool { downloading == nil && importingFilename == nil && !importingAdapter }
    var directoryOffline: Bool { !usingDefaultModels && !ModelFolders.accessible(directory) }
    private var refreshPending = false
    private var downloaded: [ModelFile] = []
    private var references: [ModelFile] = []
    private var folderModels: [ModelFile] = []
    private var folderScan: Task<Void, Never>?
    @Published private(set) var scanningFolder = false
    @Published private(set) var folderIssues: [String] = []
    private var folderIndexKey: String { "folderModels." + directory.path }
    static let remote = "external"
    var current: ModelFile? { usableModel(id: selection) }

    func usableModel(id: String) -> ModelFile? {
        guard var model = installed.first(where: { $0.id == id }), canUse(model) else { return nil }
        if let inspection = profiles[model.id] { model.family = inspection.family }
        return model
    }
    var capabilities: ModelCapabilities {
        current.flatMap(installedCapabilities) ?? ModelCapabilities()
    }
    var isRemote: Bool {
        selection == Self.remote && providerConfigured && remoteProfile.endpoint != nil
            && CloudDiscovery.isChatModel(base: remoteProfile.base, model: remoteProfile.model)
    }
    var selectionID: String {
        isRemote ? GenerationSettings.key(fileID: selection, remote: remoteProfile) : selection
    }
    var formattedProgress: String {
        progress.formatted(.percent.precision(.fractionLength(2)).locale(Locale(identifier: "ru_RU")))
    }

    init(defaults: UserDefaults = .standard, directory: URL = ModelFile.directory,
         credential: ProviderCredential = .keychain, downloadConfiguration: URLSessionConfiguration = .ephemeral) {
        self.defaults = defaults
        defaultDirectory = directory
        self.downloadConfiguration = downloadConfiguration
        let active = ModelFolders.saved(.models, in: defaults) ?? directory
        self.directory = active
        adapterDirectory = ModelFolders.saved(.adapters, in: defaults) ?? ModelStudioAdapter.directory
        providerAccess = ProviderAccess(credential: credential)
        staging = ModelDownloadStaging(modelDirectory: active, createRoot: active.path == directory.path)
        providerState = SavedProviderState.open(defaults: defaults, credential: credential)
        selection = defaults.string(forKey: "selectedModel") ?? ""
        readDownloads()
        let storedReferences = index("referencedModelIndex")
        var seen = Set<String>()
        references = storedReferences.filter {
            $0.isReferenced && !$0.isDiscovered && !$0.isLiteRT && $0.weight.hasValidSHA256 && seen.insert($0.id).inserted
        }.map { model in
            var model = model
            model.referencedWeight = model.referencedWeight?.restored()
            model.referencedProjector = model.referencedProjector?.restored()
            return model
        }
        scanFolder()
        updateInstalled()
        if !isRemote && !directoryOffline && !installed.contains(where: { $0.id == selection })
            && !index("modelIndex").contains(where: { $0.id == selection })
            && !index(folderIndexKey).contains(where: { $0.id == selection }) {
            selection = installed.first(where: \.isAvailable)?.id ?? ""
        }
        if activeReferences != storedReferences { saveReferences() }
        refreshCapabilities()
    }

    private func index(_ key: String) -> [ModelFile] {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([ModelFile].self, from: $0) } ?? []
    }

    // Remember downloaded metadata by digest even if the user later moves a library to another disk.
    private func remember(_ models: [ModelFile]) {
        var seen = Set<String>()
        let records = (models + index("modelMetadata")).filter {
            ModelDownloadStaging.valid($0) && seen.insert($0.id + ":" + ($0.projector?.sha256 ?? "")).inserted
        }.map { model in
            var value = model
            value.installedDirectory = nil
            return value
        }
        if let data = try? JSONEncoder().encode(records) { defaults.set(data, forKey: "modelMetadata") }
    }

    private func readDownloads() {
        downloaded = []
        paused = []
        guard ModelFolders.accessible(directory) else { return }
        var positions: [String: Int] = [:]
        for var model in index("modelIndex") + index("modelMetadata") + ModelFile.knownModels {
            guard ModelDownloadStaging.valid(model), model.weight.isInstalled(in: directory) else { continue }
            model.installedDirectory = directory
            if let index = positions[model.id] {
                if downloaded[index].projectorURL == nil && model.projectorURL != nil { downloaded[index] = model }
            } else {
                positions[model.id] = downloaded.count
                downloaded.append(model)
            }
        }
        paused = staging.restore()
    }

    deinit { folderScan?.cancel() }

    private func scanFolder() {
        folderScan?.cancel()
        folderModels = []
        folderIssues = []
        scanningFolder = ModelFolders.accessible(directory)
        guard scanningFolder else { return }
        let cached = index(folderIndexKey).filter {
            $0.isDiscovered && $0.isReferenced && $0.weight.hasValidSHA256 &&
                $0.localURL.path.hasPrefix(directory.path + "/")
        }
        let managedPaths = Set(downloaded.map { $0.localURL.path })
        folderModels = cached.filter {
            !managedPaths.contains($0.localURL.path) && $0.isAvailable &&
                $0.localURL.resolvingSymlinksInPath().path == $0.localURL.path
        }
        let library = directory
        let managed = downloaded
        let previous = cached + references
        folderScan = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let job = Task.detached(priority: .utility) {
                try ModelDiscovery(directory: library, managed: managed, cached: previous)
            }
            let result = await withTaskCancellationHandler { await job.result } onCancel: { job.cancel() }
            guard let self, !Task.isCancelled else { return }
            defer { self.scanningFolder = false }
            guard ModelFolders.accessible(library) else { return }
            switch result {
            case .success(let scan):
                self.applyDiscovery(scan, cached: cached)
            case .failure(let error):
                self.folderIssues = [error.localizedDescription]
            }
        }
    }

    private func applyDiscovery(_ scan: ModelDiscovery, cached: [ModelFile]) {
        folderIssues = scan.issues
        let paths = Set(downloaded.map { $0.localURL.path })
        let found = scan.models.filter { !paths.contains($0.localURL.path) && $0.isAvailable }.map { model in
            // A manual selection made during hashing wins over automatic pairing.
            folderModels.first { $0.id == model.id && $0.folderProjector == .manual
                && $0.localURL == model.localURL && $0.referencedWeight?.identity == model.referencedWeight?.identity } ?? model
        }
        guard found != folderModels || cached != found else { return }
        folderModels = found
        saveFolderModels()
        let before = installed
        updateInstalled()
        if selection.isEmpty || (folderIssues.isEmpty && cached.contains { $0.id == selection }
            && !installed.contains { $0.id == selection }) {
            selection = installed.first(where: \.isAvailable)?.id ?? ""
        }
        guard installed != before else { return }
        let oldModels = Set(before)
        for model in installed where !oldModels.contains(model) {
            profiles[model.id] = nil
            inspectionErrors[model.id] = nil
        }
        refreshCapabilities()
    }

    private func saveFolderModels() {
        // Keep explicit choices for subfolders that could not be enumerated this time.
        var cache = folderModels
        if !folderIssues.isEmpty {
            let ids = Set(cache.map(\.id))
            cache += index(folderIndexKey).filter { $0.folderProjector == .manual && !ids.contains($0.id) }
        }
        defaults.set(try? JSONEncoder().encode(cache), forKey: folderIndexKey)
        saveReferences()
    }

    func chooseDirectory(_ url: URL?, for role: ModelFolders.Role) throws {
        guard changingFoldersAllowed else {
            throw SuperGemError("Приостановите загрузку или дождитесь проверки файлов.")
        }
        let fallback = role == .models ? defaultDirectory : ModelStudioAdapter.directory
        let next = try url.map(ModelFolders.validate) ?? fallback
        if role == .models {
            remember(index("modelIndex") + downloaded)
            directory = next
            staging = ModelDownloadStaging(modelDirectory: next, createRoot: usingDefaultModels)
            incompleteCleanup = false
        } else {
            adapterDirectory = next
        }
        defaults.set(next.path == fallback.path ? nil : next.path, forKey: role.rawValue)
        refreshDirectories()
    }

    func refreshDirectories() {
        guard changingFoldersAllowed else { refreshPending = true; return }
        refreshPending = false
        inspection?.cancel()
        profiles = [:]
        inspectionErrors = [:]
        readDownloads()
        let restored = references.map { model in
            var model = model
            model.referencedWeight = model.referencedWeight?.restored()
            model.referencedProjector = model.referencedProjector?.restored()
            return model
        }
        references = restored
        scanFolder()
        saveReferences()
        updateInstalled()
        if !directoryOffline { save() }
        if selection.isEmpty, let first = installed.first(where: \.isAvailable) { selection = first.id }
        else { selectionChanged.send() }
        refreshCapabilities()
        let folder = adapterDirectory
        adapterDirectory = folder
    }

    private func finishImport() {
        importingFilename = nil
        if refreshPending { refreshDirectories() }
    }

    func installedCapabilities(_ model: ModelFile) -> ModelCapabilities? {
        guard var result = profiles[model.id]?.capabilities else { return nil }
        if result.vision && model.projectorURL == nil { result.vision = false }
        return result
    }
    func installedWeightURL(_ model: ModelFile) -> URL { model.localURL }
    func canUse(_ model: ModelFile) -> Bool { model.isAvailable && inspectionErrors[model.id] == nil }

    func missingProjector(for model: ModelFile) -> ModelFile? {
        guard let installed = downloaded.first(where: { $0.id == model.id }),
              downloading?.id != model.id, !paused.contains(where: { $0.id == model.id }) else { return nil }
        let bundle = installed.projector == nil ? model : installed.refreshingPaths(from: model)
        return bundle.projector != nil && bundle.projectorURL(in: directory) == nil ? bundle : nil
    }

    func selectLocal(_ model: ModelFile) {
        guard let stored = installed.first(where: { $0.id == model.id }), canUse(stored) else { return }
        selection = stored.id
    }

    func publishProviders(_ next: SavedProviderState) throws {
        try next.persist(in: defaults)
        providerState = next
    }

    private func refreshCapabilities(invalidating id: String? = nil, with value: ModelMetadata.Inspection? = nil) {
        inspection?.cancel()
        let currentID = selection
        let available = installed.filter(\.isAvailable)
        let ids = Set(available.map(\.id))
        profiles = profiles.filter { ids.contains($0.key) }
        inspectionErrors = inspectionErrors.filter { ids.contains($0.key) }
        if let id {
            profiles[id] = value
            inspectionErrors[id] = nil
        }
        let queue = available.filter { profiles[$0.id] == nil && inspectionErrors[$0.id] == nil }.sorted {
            $0.id == currentID && $1.id != currentID
        }
        inspecting = Set(queue.map(\.id))
        localModelChanged.send()
        inspection = Task { [weak self] in
            for model in queue {
                guard !Task.isCancelled else { return }
                let reader = Task.detached(priority: .userInitiated) {
                    try ModelMetadata.inspect(weight: model.localURL, projector: model.projectorURL)
                }
                let result = await withTaskCancellationHandler { await reader.result } onCancel: { reader.cancel() }
                guard let self, !Task.isCancelled else { return }
                switch result {
                case .success(let value):
                    self.profiles[model.id] = value
                case .failure(let error):
                    self.inspectionErrors[model.id] = error.localizedDescription
                }
                self.inspecting.remove(model.id)
                if model.id == self.selection { self.localModelChanged.send() }
            }
        }
    }

    func importModel(_ url: URL, projector: URL? = nil) async throws {
        guard importingFilename == nil else { throw SuperGemError("Дождитесь проверки открытого файла GGUF.") }
        importingFilename = url.lastPathComponent
        defer { finishImport() }
        let previous = references + folderModels
        let job = Task.detached(priority: .userInitiated) {
            let weight = try ReferencedGGUF(url)
            let existing = previous.first { $0.referencedWeight?.identity == weight.identity }
            let projection = try projector.map(ReferencedGGUF.init) ?? existing?.referencedProjector
            let inspection = try ModelMetadata.inspect(weight: weight.url, projector: projection?.isAvailable == true ? projection?.url : nil)
            if projector != nil && !inspection.capabilities.vision { throw Self.incompatibleProjector }
            let sha256 = try existing?.sha256 ?? weight.checksum()
            let known = ModelFile.knownModels.first { $0.id == sha256 }
            let title = known?.displayName ?? weight.url.deletingPathExtension().lastPathComponent
            let model = ModelFile(title: title, repo: "", file: weight.url.lastPathComponent,
                                  size: weight.identity.size, sha256: sha256, family: inspection.family,
                                  projector: try Self.projectorAsset(projection, previous: existing),
                                  referencedWeight: weight, referencedProjector: projection)
            return (model, inspection)
        }
        let (model, inspection) = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
        try Task.checkCancellation()
        guard model.isAvailable else { throw SuperGemError("Файл изменился во время проверки.") }
        references.removeAll { $0.id == model.id || $0.localURL == model.localURL }
        references.append(model)
        saveReferences()
        updateInstalled()
        refreshCapabilities(invalidating: model.id, with: inspection)
        selection = model.id
    }

    func setProjector(_ url: URL?, for model: ModelFile) async throws {
        guard importingFilename == nil, var model = activeReferences.first(where: {
            $0.id == model.id && $0.referencedWeight == model.referencedWeight
        }), model.isAvailable else {
            throw SuperGemError("Сначала откройте файл модели GGUF.")
        }
        importingFilename = url?.lastPathComponent ?? model.file
        defer { finishImport() }
        let weightURL = model.localURL
        let job = Task.detached(priority: .userInitiated) { [model] in
            let reference = try url.map(ReferencedGGUF.init)
            let inspection = try ModelMetadata.inspect(weight: weightURL, projector: reference?.url)
            if reference != nil && !inspection.capabilities.vision { throw Self.incompatibleProjector }
            let asset = try Self.projectorAsset(reference, previous: model)
            return (reference, asset, inspection)
        }
        let (reference, asset, inspection) = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
        try Task.checkCancellation()
        guard model.isAvailable, reference?.isAvailable != false,
              let index = (model.isDiscovered ? folderModels : references).firstIndex(where: {
                  $0.id == model.id && $0.referencedWeight == model.referencedWeight
              }) else {
            throw SuperGemError("Файлы модели изменились во время проверки.")
        }
        model.referencedProjector = reference
        model.projector = asset
        if model.isDiscovered {
            model.folderProjector = .manual
            folderModels[index] = model
            saveFolderModels()
        } else {
            references[index] = model
            saveReferences()
        }
        updateInstalled()
        refreshCapabilities(invalidating: model.id, with: inspection)
    }

    nonisolated private static var incompatibleProjector: SuperGemError {
        SuperGemError("Модуль зрения GGUF не подходит к этой модели.")
    }

    nonisolated private static func projectorAsset(_ reference: ReferencedGGUF?, previous: ModelFile?) throws -> ModelProjector? {
        guard let reference else { return nil }
        if previous?.referencedProjector?.identity == reference.identity { return previous?.projector }
        return ModelProjector(file: reference.url.lastPathComponent, size: reference.identity.size,
                              sha256: try reference.checksum())
    }

    func download(_ choice: ModelFile) {
        guard transfer == nil else { return }
        guard !directoryOffline else {
            error = "Папка моделей недоступна. Подключите диск или выберите другую папку."
            return
        }
        guard ModelDownloadStaging.valid(choice) else {
            error = "Неверные данные загрузки модели."
            return
        }
        let incumbent = downloaded.first { $0.id == choice.id }
        let bundle = incumbent?.projector == nil && choice.projector != nil ? choice : incumbent ?? choice
        let base = paused.first(where: { $0.id == choice.id })?.model
            ?? ModelFile.knownModels.first { $0.id == choice.id }
            ?? bundle
        let original = base.refreshingPaths(from: choice)
        let missing = original.assets.filter { !$0.isInstalled(in: directory) }
        guard !missing.isEmpty else {
            if incumbent != original { finishInstallation(original) }
            updatePaused(original)
            return
        }
        guard missing.allSatisfy({ !FileManager.default.fileExists(atPath: $0.localURL(in: directory).path) }) else {
            error = "Файл с тем же именем уже есть в папке моделей. Проверьте его перед загрузкой."
            return
        }
        let id = UUID()
        transferID = id
        downloading = original
        progress = 0
        error = nil
        transfer = Task { [self] in
            var model = original
            var verified: [(ModelAsset, URL)] = []
            var committing = false
            defer {
                if isCancelling {
                    do { try staging.discard(model) }
                    catch { self.error = error.localizedDescription }
                }
                updatePaused(model)
                downloading = nil
                transfer = nil
                transferID = nil
                isVerifying = false
                isCancelling = false
                isPausing = false
                transferPart = ""
                if refreshPending { refreshDirectories() }
            }
            do {
                try Task.checkCancellation()
                try staging.prepare(model)
                let size = missing.reduce(Int64.zero) { $0 + $1.size }
                let offsets = missing.map { staging.savedBytes(for: $0, in: model) }
                let saved = offsets.reduce(0, +)
                try Self.prepareStorage(in: directory, expectedBytes: size - saved, excludeFromBackup: usingDefaultModels)
                var completed: Int64 = 0
                for (index, asset) in missing.enumerated() {
                    try Task.checkCancellation()
                    isVerifying = false
                    transferPart = asset.sha256 == model.weight.sha256 ? "Модель" : "Модуль зрения"
                    let earlier = completed
                    let laterSaved = offsets.dropFirst(index + 1).reduce(0, +)
                    let alreadySaved = earlier + laterSaved
                    let part = transferPart
                    let partial = staging.partialURL(for: model, sha256: asset.sha256)
                    progress = Double(alreadySaved + offsets[index]) / Double(size)
                    try await staging.fetch(asset, for: &model, offset: offsets[index],
                                            configuration: downloadConfiguration) { [weak self] bytes in
                        let fraction = Double(alreadySaved + bytes) / Double(size)
                        Task { @MainActor in
                            guard let self, self.transferID == id, self.transferPart == part, !self.isVerifying else { return }
                            self.progress = fraction
                        }
                    }
                    completed += asset.size
                    progress = Double(completed + laterSaved) / Double(size)
                    isVerifying = true
                    do {
                        try await Self.check(partial, asset: asset)
                    } catch let invalid as ModelIntegrityError {
                        try FileManager.default.removeItem(at: partial)
                        throw invalid
                    }
                    verified.append((asset, partial))
                }
                try Task.checkCancellation()
                // Recover a published weight if the app stops between the file moves.
                save(pending: model)
                committing = true
                try Self.commit(verified, in: directory)
                finishInstallation(model)
                try staging.discard(model)
            } catch {
                if committing {
                    if model.weight.isInstalled(in: directory) { finishInstallation(model) }
                    else { save() }
                }
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    func pause() {
        guard let transfer, !isCancelling, !isPausing else { return }
        isPausing = true
        transfer.cancel()
    }

    func cancel() {
        guard let transfer, let downloading, !isCancelling, !isPausing else { return }
        isCancelling = true
        transfer.cancel()
        // Unlink staging immediately so a relaunch during cancellation cannot restore the transfer.
        // An open file handle remains valid until the transfer closes it.
        try? staging.discard(downloading)
    }

    func deletePartial(_ model: ModelFile) {
        guard downloading?.id != model.id else { return }
        do {
            try staging.discard(model)
            updatePaused(model)
        } catch { self.error = error.localizedDescription }
    }

    private func updatePaused(_ model: ModelFile) {
        paused.removeAll { $0.id == model.id }
        if let item = staging.recover(model) { paused.append(item) }
        paused.sort { $0.model.title.localizedStandardCompare($1.model.title) == .orderedAscending }
    }

    func trashReference(_ model: ModelFile, moveToTrash: (URL) throws -> Void = {
        try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
    }) {
        guard importingFilename == nil else {
            error = "Дождитесь проверки открытого файла GGUF."
            return
        }
        // The reference or the file itself may have changed while the dialog was open.
        guard !model.isDiscovered, let weight = model.referencedWeight, !ReferencedGGUF.isBlob(weight.url),
              references.contains(where: { $0.id == model.id && $0.referencedWeight == weight }),
              weight.isAvailable else {
            error = "Файл модели изменился или недоступен. Проверьте его расположение."
            return
        }
        do {
            try moveToTrash(weight.url)
            // A user can also open a downloaded GGUF directly from the Models folder.
            if let index = downloaded.firstIndex(where: { $0.localURL == weight.url }) {
                downloaded.remove(at: index)
                save()
            }
            remove(model)
        } catch {
            self.error = "Не удалось переместить файл в Корзину. " + error.localizedDescription
        }
    }

    func remove(_ model: ModelFile) {
        if model.isReferenced {
            guard importingFilename == nil, !model.isDiscovered else { return }
            references.removeAll { $0.id == model.id }
            saveReferences()
        } else {
            // A transfer can share its projector with an installed model.
            guard downloading == nil, ModelFolders.accessible(directory),
                  model.installedDirectory == nil || model.installedDirectory?.path == directory.path,
                  let stored = downloaded.first(where: { $0.id == model.id }) else { return }
            do {
                try deleteManaged(stored.weight)
                downloaded.removeAll { $0.id == model.id }
                save()
                if let projection = stored.projection,
                   !downloaded.contains(where: { $0.projector?.sha256 == projection.sha256 }),
                   !paused.contains(where: { $0.model.projector?.sha256 == projection.sha256 }) {
                    try deleteManaged(projection)
                }
            } catch { self.error = error.localizedDescription }
        }
        updateInstalled()
        refreshCapabilities(invalidating: model.id)
        if selection == model.id && current == nil { selection = installed.first(where: canUse)?.id ?? "" }
    }

    func removeAllModels() {
        guard transfer == nil, importingFilename == nil else {
            error = "Дождитесь окончания загрузки или проверки файла GGUF."
            return
        }
        guard !directoryOffline else {
            error = "Папка моделей недоступна. Подключите диск и обновите список."
            return
        }
        let index = index("modelIndex")
        // A digest-shaped filename alone cannot identify a downloaded copy on macOS.
        let models = (downloaded + index + paused.map(\.model) + ModelFile.knownModels).filter(ModelDownloadStaging.valid)
        let externalFiles = (references + folderModels).flatMap { [$0.referencedWeight, $0.referencedProjector].compactMap { $0 } }
        let protected = Set(externalFiles.flatMap { [$0.url, $0.restored().url] }
            .map { $0.resolvingSymlinksInPath().standardizedFileURL.path.lowercased() })
        let assets = models.flatMap(\.assets)
        var failures: [String] = []
        var failedPaths = Set<String>()
        var seen = Set<String>()
        do {
            let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else {
                throw SuperGemError("Папка скачанных моделей недоступна.")
            }
            for asset in assets {
                let url = asset.localURL(in: directory)
                let path = url.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
                guard !protected.contains(path), seen.insert(url.path).inserted else { continue }
                do { try deleteManaged(asset) }
                catch {
                    failures.append(error.localizedDescription)
                    failedPaths.insert(url.path)
                }
            }
            failures.append(contentsOf: staging.discardAll())
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            if !usingDefaultModels { self.error = "Папка моделей недоступна."; return }
        } catch {
            // An inaccessible model folder may still contain all its downloads.
            self.error = error.localizedDescription
            return
        }

        downloaded = downloaded.filter { failedPaths.contains($0.weight.localURL(in: directory).path) }
        var retained = downloaded
        var retainedIDs = Set(retained.map(\.id))
        for model in models where model.assets.contains(where: { failedPaths.contains($0.localURL(in: directory).path) })
            && retainedIDs.insert(model.id).inserted {
            retained.append(model)
        }
        defaults.set(try? JSONEncoder().encode(retained), forKey: "modelIndex")
        paused = staging.restore()
        updateInstalled()
        if selection != Self.remote && current == nil { selection = installed.first(where: canUse)?.id ?? "" }
        refreshCapabilities()
        incompleteCleanup = !failures.isEmpty
        error = failures.isEmpty ? nil : "Не удалось полностью очистить модели.\n" + failures.joined(separator: "\n")
    }

    private func deleteManaged(_ asset: ModelAsset) throws {
        let url = asset.localURL(in: directory)
        if (references + folderModels).contains(where: { $0.localURL == url || $0.referencedProjector?.url == url }) { return }
        do {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true, asset.isInstalled(in: directory) else {
                throw SuperGemError("Путь «\(url.lastPathComponent)» занят.")
            }
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
        }
    }

    private func finishInstallation(_ model: ModelFile) {
        var stored = model
        stored.installedDirectory = directory
        if let index = downloaded.firstIndex(where: { $0.id == model.id }) { downloaded[index] = stored }
        else { downloaded.append(stored) }
        save()
        // The running enumerator may already have seen files published by this download.
        if scanningFolder { scanFolder() }
        saveReferences()
        updateInstalled()
        if selection.isEmpty { selection = model.id }
        refreshCapabilities(invalidating: model.id)
    }

    private var activeReferences: [ModelFile] {
        let reserved = Set((downloaded + references.filter(\.isAvailable)).map(\.id))
        return references + folderModels.filter { !reserved.contains($0.id) }
    }

    private func updateInstalled() {
        let libraryIDs = Set((downloaded + folderModels).map(\.id))
        let visibleReferences = activeReferences.filter { !libraryIDs.contains($0.id) || $0.isAvailable }
        let referencedIDs = Set(visibleReferences.map(\.id))
        installed = (visibleReferences + downloaded.filter { !referencedIDs.contains($0.id) }).sorted {
            let order = $0.displayName.localizedStandardCompare($1.displayName)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    private func save(pending: ModelFile? = nil) {
        var items = downloaded.filter { $0.id != pending?.id }
        if let pending { items.append(pending) }
        remember(items + index("modelIndex"))
        defaults.set(try? JSONEncoder().encode(items), forKey: "modelIndex")
    }

    private func saveReferences() {
        defaults.set(try? JSONEncoder().encode(activeReferences), forKey: "referencedModelIndex")
    }

    nonisolated private static func prepareStorage(in directory: URL, expectedBytes: Int64, excludeFromBackup: Bool) throws {
        var folder = directory
        if excludeFromBackup {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
        }
        if expectedBytes > 0,
           let available = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           available < expectedBytes + 100_000_000 { throw SuperGemError("Недостаточно места для загрузки модели.") }
    }

    nonisolated private static func check(_ url: URL, asset: ModelAsset) async throws {
        let job = Task.detached(priority: .utility) { try asset.verify(at: url) }
        try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
    }

    nonisolated private static func commit(_ staging: [(ModelAsset, URL)], in directory: URL) throws {
        for (asset, temp) in staging where !asset.isInstalled(in: directory) {
            let destination = asset.localURL(in: directory)
            guard ModelFolders.accessible(directory), !FileManager.default.fileExists(atPath: destination.path) else {
                throw SuperGemError("Папка недоступна или файл модели уже существует. Проверьте папку моделей.")
            }
            try FileManager.default.moveItem(at: temp, to: destination)
        }
    }

    nonisolated static func verify(_ url: URL, model: ModelFile) throws {
        try model.weight.verify(at: url)
    }
}
