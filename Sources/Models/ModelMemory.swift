import Combine
import Foundation

struct WeightTarget: Equatable, Sendable {
    let file: URL
    let mode: DesktopCompute.Mode
}

enum WeightState: Equatable, Sendable {
    case empty
    case loading(WeightTarget)
    case ready(WeightTarget, savedModeBytes: Int = 0)
    case failed(WeightTarget, String)
}

protocol ModelWeightManaging: ChatInference {
    nonisolated var weightStates: AsyncStream<WeightState> { get }
    func preload(_ target: WeightTarget) async
    func setIdleTimeout(_ timeout: Duration?) async
    func setModeCacheEnabled(_ enabled: Bool) async
    func unloadIfMissing(from files: Set<URL>) async
}

/// A separate path from generation. Counting and priming never sample a reply.
protocol LocalHistoryPreparing: ModelWeightManaging {
    func prepareHistory(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                        options: LocalOptions, prefill: Bool) async throws -> ContextUsage
}

/// One set of weights is shared by the chat, voice turns and the local API.
/// A catalog refresh or a new conversation must not undo a manual or timed release.
@MainActor
final class ModelMemory: ObservableObject {
    nonisolated static let defaultMinutes = 10
    static let intervals = [1, 5, 10, 15, 30, 60, 120, 0]
    private static let preloadKey = "local.preload"
    private static let preloadHistoryKey = "local.preloadHistory"
    private static let modeCacheKey = "local.cacheConversationModes"
    private static let idleKey = "local.idleMinutes"
    private let defaults: UserDefaults
    private let models: ModelCatalog
    private let engine: (any ModelWeightManaging)?
    private weak var chat: ChatSession?
    private var chatChanges: AnyCancellable?
    private var observations = Set<AnyCancellable>()
    private var updates: Task<Void, Never>?
    private var operation: Task<Void, Never>?
    private var preloadPending = false
    private var timeoutChange: Task<Void, Never>?
    private var modeCacheChange: Task<Void, Never>?
    private var validation: Task<Void, Never>?
    @Published private(set) var target: WeightTarget?
    @Published private(set) var state: WeightState = .empty
    @Published var historyPreparationProgress: Double?
    let releasing = PassthroughSubject<Void, Never>()

    @Published var preloadEnabled: Bool {
        didSet {
            guard preloadEnabled != oldValue else { return }
            defaults.set(preloadEnabled, forKey: Self.preloadKey)
            if preloadEnabled { load() }
            else if preloadPending && !isLoaded { unload() }
        }
    }

    @Published var preloadHistoryEnabled: Bool {
        didSet {
            guard preloadHistoryEnabled != oldValue else { return }
            defaults.set(preloadHistoryEnabled, forKey: Self.preloadHistoryKey)
        }
    }

    @Published var modeCacheEnabled: Bool {
        didSet {
            guard modeCacheEnabled != oldValue else { return }
            defaults.set(modeCacheEnabled, forKey: Self.modeCacheKey)
            applyModeCache()
        }
    }

    @Published var idleMinutes: Int {
        didSet {
            guard idleMinutes != oldValue else { return }
            defaults.set(idleMinutes, forKey: Self.idleKey)
            applyTimeout()
        }
    }

    var shouldPrepareHistory: Bool { preloadEnabled && preloadHistoryEnabled && isLoaded }

    var isLoaded: Bool {
        if case .ready(let key, _) = state { return key == target }
        return false
    }

    var savedModeBytes: Int {
        guard modeCacheEnabled, case .ready(let key, let bytes) = state, key == target else { return 0 }
        return bytes
    }

    var isLoading: Bool {
        if case .loading(let key) = state { return key == target }
        return false
    }

    var loadError: String? {
        if case .failed(let key, let error) = state, key == target { return error }
        return nil
    }

    var otherResidentModel: ModelFile? {
        guard case .ready(let key, _) = state, key != target else { return nil }
        return models.installed.first { $0.localURL.standardizedFileURL == key.file }
    }

    init(models: ModelCatalog, engine: any ChatInference, defaults: UserDefaults, chat: ChatSession? = nil) {
        self.models = models
        self.defaults = defaults
        self.engine = engine as? any ModelWeightManaging
        preloadEnabled = defaults.object(forKey: Self.preloadKey) as? Bool ?? true
        preloadHistoryEnabled = defaults.object(forKey: Self.preloadHistoryKey) as? Bool ?? true
        modeCacheEnabled = defaults.object(forKey: Self.modeCacheKey) as? Bool ?? true
        let saved = defaults.object(forKey: Self.idleKey) as? Int
        idleMinutes = saved.flatMap { Self.intervals.contains($0) ? $0 : nil } ?? Self.defaultMinutes
        guard let engine = self.engine else { return }
        let states = engine.weightStates
        updates = Task { [weak self] in
            for await state in states { self?.state = state }
        }
        models.selectionChanged.merge(with: models.localModelChanged)
            .sink { [weak self] in self?.refresh() }
            .store(in: &observations)
        models.$installed.dropFirst().sink { [weak self] installed in
            // The API can keep a different model resident, including with no idle timeout.
            let files = Set(installed.filter(\.isAvailable).map { $0.localURL.standardizedFileURL })
            self?.validation?.cancel()
            self?.validation = Task { await engine.unloadIfMissing(from: files) }
        }.store(in: &observations)
        applyModeCache()
        applyTimeout()
        observe(chat)
    }

    func observe(_ chat: ChatSession?) {
        guard engine != nil else { return }
        self.chat = chat
        chatChanges = nil
        if let chat {
            chatChanges = chat.$configuration.combineLatest(
                chat.$historyPreview.map { $0 != nil }.removeDuplicates(), chat.$hasUnavailableHistory
            ).dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.refresh()
            }
        }
        refresh()
    }

    private func applyModeCache() {
        guard let engine else { return }
        modeCacheChange?.cancel()
        modeCacheChange = Task { [modeCacheEnabled] in await engine.setModeCacheEnabled(modeCacheEnabled) }
    }

    private func applyTimeout() {
        guard let engine else { return }
        let delay: Duration? = idleMinutes == 0 ? nil : .seconds(idleMinutes * 60)
        timeoutChange?.cancel()
        timeoutChange = Task { await engine.setIdleTimeout(delay) }
    }

    private func refresh() {
        guard chat?.loadingHistory != true else { return }
        let next: WeightTarget?
        if let chat {
            next = chat.hasUnavailableHistory ? nil : chat.conversationWeightTarget
        } else {
            next = models.current.map {
                WeightTarget(file: $0.localURL.standardizedFileURL, mode: DesktopCompute.mode(for: $0.id, defaults: defaults))
            }
        }
        guard next != target else { return }
        // A saved configuration has already identified the weights. For drafts,
        // wait for catalog inspection before starting a load.
        if chat?.configuration == nil, let model = models.current,
           next != nil, models.installedCapabilities(model) == nil {
            if target != nil { target = nil; unload() }
            return
        }
        let previous = target
        target = next
        if next != nil, preloadEnabled {
            if !isLoaded || preloadPending { load() }
        } else if previous != nil { unload() }
    }

    func load() {
        guard chat?.loadingHistory != true, let engine, let target else { return }
        operation?.cancel()
        preloadPending = true
        operation = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await engine.preload(target)
            if !Task.isCancelled { self?.preloadPending = false }
        }
    }

    func unload() {
        guard let engine else { return }
        releasing.send()
        operation?.cancel()
        preloadPending = false
        operation = Task { await engine.unload() }
    }

    func stop() {
        releasing.send()
        observations.removeAll()
        chatChanges = nil
        updates?.cancel()
        operation?.cancel()
        modeCacheChange?.cancel()
        timeoutChange?.cancel()
        validation?.cancel()
    }

    deinit {
        updates?.cancel()
        operation?.cancel()
        modeCacheChange?.cancel()
        timeoutChange?.cancel()
        validation?.cancel()
    }
}
