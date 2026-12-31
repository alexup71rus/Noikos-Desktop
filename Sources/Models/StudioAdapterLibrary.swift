import Foundation
import Combine
import CryptoKit
import Darwin

struct ModelStudioAdapter: Identifiable, Equatable, Sendable {
    let url: URL
    let title: String
    let checksum: String
    fileprivate let stamp: StudioAdapterFileStamp
    var id: String { url.lastPathComponent }

    static var directory: URL {
        DesktopPaths.root.appendingPathComponent("Adapters", isDirectory: true)
    }
}

private struct LegacyStudioAdapter: Decodable {
    let id: UUID
    let title: String
    let enabled: Bool
    let strength: Float

    var filename: String { id.uuidString + ".gguf" }
}

private struct StudioAdapterPreferences: Codable {
    var selection: String?
    var strengths: [String: Float] = [:]
}

fileprivate struct StudioAdapterFileStamp: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let modified: timespec
    let changed: timespec

    init?(_ url: URL) {
        var info = stat()
        guard url.withUnsafeFileSystemRepresentation({ lstat($0, &info) }) == 0,
              info.st_mode & S_IFMT == S_IFREG else { return nil }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modified = info.st_mtimespec
        changed = info.st_ctimespec
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.device == rhs.device && lhs.inode == rhs.inode && lhs.size == rhs.size
            && lhs.modified.tv_sec == rhs.modified.tv_sec && lhs.modified.tv_nsec == rhs.modified.tv_nsec
            && lhs.changed.tv_sec == rhs.changed.tv_sec && lhs.changed.tv_nsec == rhs.changed.tv_nsec
    }
}

private struct StudioAdapterDirectoryIdentity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t

    init?(_ url: URL) {
        var info = stat()
        guard ModelFolders.accessible(url), url.withUnsafeFileSystemRepresentation({ lstat($0, &info) }) == 0,
              info.st_mode & S_IFMT == S_IFDIR else { return nil }
        device = info.st_dev
        inode = info.st_ino
    }
}

private struct StudioAdapterLocation: Equatable, Sendable {
    let modelID: String
    let baseURL: URL
    let directory: URL
    let directoryIdentity: StudioAdapterDirectoryIdentity
}

private final class StudioAdapterMonitor {
    private let source: DispatchSourceFileSystemObject

    init?(url: URL, onChange: @escaping @MainActor () -> Void) {
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_EVTONLY | O_NOFOLLOW)
        }
        guard fd >= 0 else { return nil }
        source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .extend, .attrib, .delete, .rename, .revoke], queue: .main
        )
        source.setEventHandler { MainActor.assumeIsolated { onChange() } }
        source.setCancelHandler { close(fd) }
        source.activate()
    }

    deinit { source.cancel() }
}

private actor StudioAdapterIndex {
    struct Candidate: Sendable {
        let url: URL
        let checksum: String?
        var legacyTitle: String? = nil
    }

    #if canImport(llama)
    private struct Check {
        let stamp: StudioAdapterFileStamp
        let adapter: (title: String, checksum: String)?
    }

    private var baseURL: URL?
    private var baseStamp: StudioAdapterFileStamp?
    private var baseChecksum: String?
    private var base: StudioAdapter.Base?
    private var checks: [URL: Check] = [:]
    #endif

    func scan(_ candidates: [Candidate], baseURL url: URL, checksum: String) -> [ModelStudioAdapter] {
        #if canImport(llama)
        // Inspect only the active base, and only if a candidate exists.
        guard !candidates.isEmpty, let stamp = StudioAdapterFileStamp(url) else {
            checks.removeAll()
            return []
        }
        if url != baseURL || stamp != baseStamp || checksum != baseChecksum {
            baseURL = url
            baseStamp = stamp
            baseChecksum = checksum
            base = try? StudioAdapter.inspectBase(at: url, checksum: checksum)
            checks.removeAll()
        }
        guard let base, StudioAdapterFileStamp(url) == stamp else { return [] }
        var current: [URL: Check] = [:]
        var adapters: [ModelStudioAdapter] = []
        for candidate in candidates {
            guard !Task.isCancelled, let stamp = StudioAdapterFileStamp(candidate.url) else { continue }
            let check: Check
            if let cached = checks[candidate.url], cached.stamp == stamp {
                check = cached
            } else {
                let adapter = validate(candidate, against: base)
                guard StudioAdapterFileStamp(candidate.url) == stamp else { continue }
                check = Check(stamp: stamp, adapter: adapter)
            }
            current[candidate.url] = check
            if let verified = check.adapter {
                adapters.append(ModelStudioAdapter(url: candidate.url, title: candidate.legacyTitle ?? verified.title,
                                                   checksum: verified.checksum, stamp: stamp))
            }
        }
        checks = current
        return adapters.sorted {
            let order = $0.title.localizedStandardCompare($1.title)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        #else
        []
        #endif
    }

    #if canImport(llama)
    private func validate(_ candidate: Candidate, against base: StudioAdapter.Base) -> (title: String, checksum: String)? {
        guard let data = try? StudioAdapter.read(from: candidate.url) else { return nil }
        // Older filenames contain a UUID. Bind the chat to the validated
        // bytes even when no checksum was encoded in the filename.
        let checksum = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard candidate.checksum == nil || candidate.checksum == checksum,
              let title = try? StudioAdapter.validate(data, against: base) else { return nil }
        return (title, checksum)
    }
    #endif
}

@MainActor
final class StudioAdapterLibrary: ObservableObject {
    let selectionChanged = PassthroughSubject<Void, Never>()
    private let catalog: ModelCatalog
    private let defaults: UserDefaults
    private var observers = Set<AnyCancellable>()
    private var isGenerating: () -> Bool = { false }
    private var controlsDisabled: Bool { isGenerating() || isImporting }
    @Published private var snapshot: (location: StudioAdapterLocation, adapters: [ModelStudioAdapter])?
    @Published private(set) var isImporting = false
    private let directoryOverride: URL?
    private var folder: URL { directoryOverride ?? catalog.adapterDirectory }
    private let index = StudioAdapterIndex()
    private var directoryMonitor: (url: URL, identity: StudioAdapterDirectoryIdentity, monitor: StudioAdapterMonitor)?
    private var fileMonitors: [StudioAdapterMonitor] = []
    private var refreshTask: Task<Void, Never>?
    private var needsRefresh = false

    init(catalog: ModelCatalog, defaults: UserDefaults, directory: URL?) {
        self.catalog = catalog
        self.defaults = defaults
        self.directoryOverride = directory
    }

    func observe(isGenerating: @escaping () -> Bool) {
        self.isGenerating = isGenerating
        catalog.$selection.combineLatest(catalog.$installed.map { $0.map(\.localURL) })
            .removeDuplicates { $0 == $1 }
            .sink { [weak self] _ in self?.invalidate() }
            .store(in: &observers)
        // A newly imported GGUF can resolve from .auto to a supported family
        // after inspection without a change to its path or selection.
        catalog.localModelChanged.map { [weak catalog] in catalog?.current?.family }
            .removeDuplicates()
            .sink { [weak self] _ in self?.invalidate() }
            .store(in: &observers)
        if directoryOverride == nil {
            catalog.$adapterDirectory.dropFirst().sink { [weak self] _ in
                self?.directoryMonitor = nil
                self?.invalidate()
            }.store(in: &observers)
        }
    }
    private var baseModel: ModelFile? {
        #if canImport(llama)
        guard let model = catalog.current, model.family.supportsStudioAdapter,
              !model.isLiteRT, model.weight.hasValidSHA256 else { return nil }
        return model
        #else
        return nil
        #endif
    }
    var available: [ModelStudioAdapter] {
        guard let model = baseModel, let snapshot,
              snapshot.location == location(for: model) else { return [] }
        return snapshot.adapters
    }
    var selected: ModelStudioAdapter? {
        guard let model = baseModel else { return nil }
        let selection = adapterPreferences(for: model).selection
        return available.first { $0.id == selection }
    }

    func resumeRefreshIfNeeded() {
        if needsRefresh { startRefresh() }
    }

    func waitForSelection(for model: ModelFile) async throws {
        if adapterPreferences(for: model).selection != nil, let refresh = refreshTask {
            await refresh.value
            try Task.checkCancellation()
        }
    }

    private func legacyAdapter(for model: ModelFile) -> LegacyStudioAdapter? {
        guard let data = defaults.data(forKey: "studio.adapter." + model.sha256) else { return nil }
        return try? JSONDecoder().decode(LegacyStudioAdapter.self, from: data)
    }

    private func adapterPreferences(for model: ModelFile) -> StudioAdapterPreferences {
        if let data = defaults.data(forKey: "studio.adapters." + model.sha256),
           let preferences = try? JSONDecoder().decode(StudioAdapterPreferences.self, from: data) {
            return preferences
        }
        guard let legacy = legacyAdapter(for: model), (0...2).contains(legacy.strength) else { return .init() }
        return .init(selection: legacy.enabled ? legacy.filename : nil, strengths: [legacy.filename: legacy.strength])
    }

    private func saveAdapterPreferences(_ preferences: StudioAdapterPreferences, for model: ModelFile) {
        guard let data = try? JSONEncoder().encode(preferences) else { return }
        let old = adapterPreferences(for: model)
        objectWillChange.send()
        defaults.set(data, forKey: "studio.adapters." + model.sha256)
        if old.selection != preferences.selection ||
            old.selection.map({ old.strengths[$0] != preferences.strengths[$0] }) == true {
            selectionChanged.send()
        }
    }

    func select(_ id: String?) {
        guard !controlsDisabled, let model = baseModel,
              id == nil || available.contains(where: { $0.id == id }) else { return }
        var preferences = adapterPreferences(for: model)
        preferences.selection = id
        saveAdapterPreferences(preferences, for: model)
    }

    func strength(_ id: String) -> Float {
        guard let model = baseModel, let strength = adapterPreferences(for: model).strengths[id],
              (0...2).contains(strength) else { return 1 }
        return strength
    }

    func update(_ id: String, strength: Float) {
        guard !controlsDisabled, let model = baseModel, (0...2).contains(strength),
              available.contains(where: { $0.id == id }) else { return }
        var preferences = adapterPreferences(for: model)
        preferences.strengths[id] = strength
        saveAdapterPreferences(preferences, for: model)
    }

    func remove(_ adapter: ModelStudioAdapter) throws {
        guard !controlsDisabled else {
            throw NoikosError("Дождитесь окончания генерации и повторите удаление.")
        }
        let id = adapter.id
        guard let model = baseModel, let location = self.location(for: model),
              available.contains(adapter), StudioAdapterFileStamp(adapter.url) == adapter.stamp else {
            refresh()
            throw NoikosError("Список LoRA изменился. Выберите адаптер заново.")
        }
        do {
            try FileManager.default.removeItem(at: adapter.url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile { }
        var preferences = adapterPreferences(for: model)
        if preferences.selection == id { preferences.selection = nil }
        preferences.strengths.removeValue(forKey: id)
        saveAdapterPreferences(preferences, for: model)
        if legacyAdapter(for: model)?.filename == id {
            defaults.removeObject(forKey: "studio.adapter." + model.sha256)
        }
        snapshot = (location, available.filter { $0.id != id })
        refresh()
    }

    func activeAdapter(for model: ModelFile?) throws -> LocalAdapter? {
        guard let model, model.id == baseModel?.id,
              adapterPreferences(for: model).selection != nil else { return nil }
        guard let location = self.location(for: model) else { return nil }
        guard snapshot?.location == location else {
            throw NoikosError("Проверяю LoRA выбранной модели. Повторите отправку через несколько секунд.")
        }
        guard let adapter = selected else { return nil }
        guard StudioAdapterFileStamp(adapter.url) == adapter.stamp else {
            refresh()
            throw NoikosError("Файл LoRA изменился. Дождитесь окончания проверки и повторите отправку.")
        }
        return LocalAdapter(url: adapter.url, scale: strength(adapter.id), expectedSHA256: adapter.checksum)
    }

    func conversationAdapter(filename: String, scale: Float, sha256: String) throws -> LocalAdapter {
        guard filename == URL(fileURLWithPath: filename).lastPathComponent,
              filename.hasSuffix(".gguf"), ModelAsset.validSHA256(sha256), (0...2).contains(scale) else {
            throw NoikosError("Не удалось восстановить исходный LoRA-адаптер чата.")
        }
        let file = folder.appending(path: filename)
        guard StudioAdapterFileStamp(file) != nil else {
            throw NoikosError("Исходный LoRA-адаптер чата недоступен.")
        }
        return LocalAdapter(url: file, scale: scale, expectedSHA256: sha256)
    }

    private func location(for model: ModelFile) -> StudioAdapterLocation? {
        let directory = folder
        guard let identity = StudioAdapterDirectoryIdentity(directory) else { return nil }
        return StudioAdapterLocation(modelID: model.id, baseURL: catalog.installedWeightURL(model),
                                     directory: directory, directoryIdentity: identity)
    }

    private func monitorDirectory() {
        let directory = folder
        if directoryOverride != nil || catalog.usingDefaultAdapters {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        guard let identity = StudioAdapterDirectoryIdentity(directory) else {
            directoryMonitor = nil
            return
        }
        if let current = directoryMonitor, current.url == directory, current.identity == identity { return }
        directoryMonitor = StudioAdapterMonitor(url: directory) { [weak self] in
            self?.invalidate()
        }.map { (directory, identity, $0) }
    }

    private func invalidate() {
        snapshot = nil
        fileMonitors = []
        refresh()
    }

    func refresh() {
        needsRefresh = true
        startRefresh()
    }

    func importAdapter(_ urls: [URL]) async throws -> String {
        #if canImport(llama)
        guard !controlsDisabled, !catalog.importingAdapter else {
            throw NoikosError("Дождитесь окончания генерации или импорта LoRA.")
        }
        guard let model = baseModel else {
            throw NoikosError("Сначала выберите скачанную модель GGUF, для которой создана LoRA.")
        }
        monitorDirectory()
        guard let location = self.location(for: model) else {
            throw NoikosError("Папка адаптеров LoRA недоступна.")
        }
        isImporting = true
        catalog.importingAdapter = true
        defer {
            catalog.importingAdapter = false
            isImporting = false
            refresh()
        }
        let title = try await Task.detached(priority: .userInitiated) {
            let files = FileManager.default
            let staging = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? files.removeItem(at: staging) }
            let title = try AdapterImport.install(urls, baseURL: location.baseURL, checksum: location.modelID, directory: staging)
            let result = try files.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)
            guard result.count == 1, let file = result.first else {
                throw NoikosError("Не удалось подготовить файл LoRA.")
            }
            let destination = location.directory.appendingPathComponent(file.lastPathComponent)
            let data = try StudioAdapter.read(from: file)
            guard StudioAdapterDirectoryIdentity(location.directory) == location.directoryIdentity else {
                throw NoikosError("Папка адаптеров LoRA изменилась или недоступна.")
            }
            var existing = stat()
            if destination.withUnsafeFileSystemRepresentation({ lstat($0, &existing) }) == 0 {
                guard StudioAdapterFileStamp(destination) != nil,
                      (try? StudioAdapter.read(from: destination)) == data else {
                    throw NoikosError("Файл назначения LoRA уже занят.")
                }
            } else {
                let temporary = location.directory.appendingPathComponent(".\(UUID().uuidString).partial")
                defer {
                    if StudioAdapterDirectoryIdentity(location.directory) == location.directoryIdentity {
                        try? files.removeItem(at: temporary)
                    }
                }
                try data.write(to: temporary, options: .withoutOverwriting)
                guard StudioAdapterDirectoryIdentity(location.directory) == location.directoryIdentity else {
                    throw NoikosError("Папка адаптеров LoRA изменилась или недоступна.")
                }
                try files.moveItem(at: temporary, to: destination)
            }
            return title
        }.value
        return "«\(title)» доступна для \(model.displayName). Выберите её в настройках генерации."
        #else
        throw NoikosError("В этой сборке нет движка GGUF.")
        #endif
    }

    private func startRefresh() {
        guard !controlsDisabled, refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self else { return }
            defer {
                refreshTask = nil
                if needsRefresh { startRefresh() }
            }
            guard !controlsDisabled else { return }
            needsRefresh = false
            monitorDirectory()
            guard let model = baseModel, let location = self.location(for: model),
                  let candidates = self.candidates(for: model, directory: location.directory) else {
                fileMonitors = []
                snapshot = nil
                return
            }
            // A direct USB copy may keep writing after the directory entry first appears.
            fileMonitors = candidates.compactMap { candidate in
                StudioAdapterMonitor(url: candidate.url) { [weak self] in self?.refresh() }
            }
            let adapters = await index.scan(candidates, baseURL: location.baseURL, checksum: model.sha256)
            guard !controlsDisabled, let current = baseModel,
                  self.location(for: current) == location, !needsRefresh else {
                needsRefresh = true
                return
            }
            // A model's selection follows the adapter's content-based filename across folders.
            // Absence from the active folder can also mean the disk was disconnected.
            if snapshot?.location != location || snapshot?.adapters != adapters {
                snapshot = (location, adapters)
            }
        }
    }

    private func candidates(for model: ModelFile, directory: URL) -> [StudioAdapterIndex.Candidate]? {
        let legacy = legacyAdapter(for: model)
        let prefix = model.sha256 + "."
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return nil }
        return files.compactMap { url in
            let filename = url.lastPathComponent
            if let legacy, filename == legacy.filename {
                return .init(url: url, checksum: nil, legacyTitle: legacy.title)
            }
            guard filename.hasPrefix(prefix), filename.hasSuffix(".gguf") else { return nil }
            let checksum = String(filename.dropFirst(prefix.count).dropLast(".gguf".count))
            guard ModelAsset.validSHA256(checksum) else { return nil }
            return .init(url: url, checksum: checksum)
        }
    }

}
