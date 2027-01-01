import Foundation
import OSLog

#if !canImport(llama)
#error("Run make bootstrap to install Vendor/llama.xcframework")
#endif

actor LocalEngine: LocalHistoryPreparing {
    private var loaded: LocalModel?
    private nonisolated let shutdownFlag = CancellationFlag()
    private nonisolated let events = AsyncStream<WeightState>.makeStream(bufferingPolicy: .bufferingNewest(1))
    nonisolated var weightStates: AsyncStream<WeightState> { events.stream }
    private var idleTimeout: Duration? = .seconds(ModelMemory.defaultMinutes * 60)
    private var modeCacheEnabled = true
    private var publishedModeBytes = 0
    private var lastUse: ContinuousClock.Instant?
    private var idleUnload: Task<Void, Never>?
    private(set) var weightLoadCount = 0
    private var generationMetrics = LocalGeneration.Metrics()
    var reusedTokenCount: Int { generationMetrics.reusedTokenCount }

    #if DEBUG
    private(set) var lastLoadSeconds: Double = 0
    var lastPrefillSeconds: Double { generationMetrics.prefillSeconds }
    var lastInputTokens: Int { generationMetrics.inputTokens }
    var hasVisionProjector: Bool { loaded?.hasVisionProjector == true }
    var textThreadCounts: [Int32] { loaded?.textThreadCounts ?? [] }
    #endif

    var savedModeBytes: Int { loaded?.savedModeBytes ?? 0 }

    private func publishModeSizeIfChanged() {
        guard let loaded, savedModeBytes != publishedModeBytes else { return }
        publishedModeBytes = savedModeBytes
        events.continuation.yield(.ready(loaded.target, savedModeBytes: publishedModeBytes))
    }

    func prepareHistory(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                        options: LocalOptions, prefill: Bool) async throws -> ContextUsage {
        guard options.chatMode != nil, !messages.contains(where: { !$0.images.isEmpty }) else {
            throw LocalEngineError.context
        }
        let cancellation = CancellationFlag(parent: shutdownFlag)
        return try await withTaskCancellationHandler {
            try cancellation.check()
            var local = options
            local.residentOnly = true
            local.contextUse = .chat
            // Neither counting nor preparation extends the user's idle timeout.
            defer { publishModeSizeIfChanged() }
            let result = try run(file: file, family: family, messages: messages, tools: tools, thinking: thinking,
                                 forceTool: false, options: local, cancellation: cancellation, onText: { _ in },
                                 history: prefill ? .prefill : .measure)
            guard case .history(let usage) = result else { throw LocalEngineError.context }
            return usage
        } onCancel: { cancellation.cancel() }
    }

    func generate(
        file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
        forceTool: Bool = false, options: LocalOptions = .init(), onText: @escaping @Sendable (String) -> Void
    ) async throws -> Reply {
        let cancellation = CancellationFlag(parent: shutdownFlag)
        return try await withTaskCancellationHandler {
            try cancellation.check()
            // Screen observations borrow resident weights without extending
            // the idle deadline or waking a model the user released.
            let background = options.residentOnly && options.contextUse == .oneShot
            if !background { idleUnload?.cancel() }
            generationMetrics.reusedTokenCount = 0
            defer {
                if background { publishModeSizeIfChanged() }
                else { finishUse() }
            }
            let result = try run(file: file, family: family, messages: messages, tools: tools, thinking: thinking,
                                 forceTool: forceTool, options: options, cancellation: cancellation, onText: onText)
            guard case .reply(let reply) = result else { throw LocalEngineError.generation }
            return reply
        } onCancel: {
            cancellation.cancel()
        }
    }

    // Load only the GGUF weights. KV, LoRA and the image encoder depend on the actual request.
    func preload(_ target: WeightTarget) async {
        let cancellation = CancellationFlag(parent: shutdownFlag)
        await withTaskCancellationHandler {
            guard !Task.isCancelled, !cancellation.isCancelled else { return }
            idleUnload?.cancel()
            defer { finishUse() }
            do {
                _ = try load(target.file, compute: target.mode, cancellation: cancellation, onLoad: {})
            } catch {
                // load publishes errors to settings. An actual request can retry normally.
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    func unload() {
        guard !Task.isCancelled else { return }
        releaseWeights()
    }

    nonisolated func shutdown() async {
        // Signal native callbacks before waiting for the actor that owns the model.
        shutdownFlag.cancel()
        await releaseWeights()
    }

    private func releaseWeights() {
        idleUnload?.cancel()
        idleUnload = nil
        lastUse = nil
        if loaded != nil { localGGUFLog.debug("Released GGUF weights") }
        loaded = nil
        generationMetrics.reusedTokenCount = 0
        events.continuation.yield(.empty)
    }

    func unloadIfMissing(from files: Set<URL>) {
        if let loaded, !files.contains(loaded.url) { unload() }
    }

    func resetConversation() async {
        loaded?.resetConversation()
        generationMetrics.reusedTokenCount = 0
        publishModeSizeIfChanged()
    }

    func setIdleTimeout(_ timeout: Duration?) {
        guard !Task.isCancelled else { return }
        idleTimeout = timeout
        scheduleIdleUnload()
    }

    func setModeCacheEnabled(_ enabled: Bool) {
        guard !Task.isCancelled else { return }
        modeCacheEnabled = enabled
        if !enabled { loaded?.discardSavedMode() }
        publishModeSizeIfChanged()
    }

    private func finishUse() {
        publishModeSizeIfChanged()
        lastUse = loaded == nil ? nil : .now
        scheduleIdleUnload()
    }

    private func scheduleIdleUnload() {
        idleUnload?.cancel()
        idleUnload = nil
        guard let lastUse, let idleTimeout else { return }
        let deadline = lastUse.advanced(by: idleTimeout)
        if deadline <= .now { unload(); return }
        idleUnload = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            await self?.unload()
        }
    }

    deinit {
        idleUnload?.cancel()
        events.continuation.finish()
    }

    private func run(
        file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
        forceTool: Bool, options: LocalOptions, cancellation: CancellationFlag, onText: (String) -> Void,
        history: LocalGeneration.HistoryAction? = nil
    ) throws -> LocalGeneration.Output {
        try cancellation.check()
        #if DEBUG
        let loadStart = ProcessInfo.processInfo.systemUptime
        let previousLoads = weightLoadCount
        #endif
        let model = try load(file, compute: options.compute.mode, cancellation: cancellation, onLoad: options.onLoad,
                             residentOnly: options.residentOnly)
        #if DEBUG
        lastLoadSeconds = weightLoadCount == previousLoads ? 0 : ProcessInfo.processInfo.systemUptime - loadStart
        #endif
        return try LocalGeneration.run(
            model: model, family: family, messages: messages, tools: tools, thinking: thinking, forceTool: forceTool,
            options: options, cancellation: cancellation, shutdown: shutdownFlag, modeCacheEnabled: modeCacheEnabled,
            onText: onText, history: history, metrics: &generationMetrics
        )
    }

    private func load(_ file: URL, compute: DesktopCompute.Mode, cancellation: CancellationFlag,
                      onLoad: () -> Void, residentOnly: Bool = false) throws -> LocalModel {
        let url = file.standardizedFileURL
        try cancellation.check()
        let target = WeightTarget(file: url, mode: compute)
        guard let resource = LocalGGUFFile(url: url) else {
            if residentOnly { throw CancellationError() }
            unload()
            events.continuation.yield(.failed(target, LocalEngineError.load.localizedDescription))
            throw LocalEngineError.load
        }
        if let loaded, loaded.file == resource, loaded.compute == compute {
            localGGUFLog.debug("Reusing GGUF weights")
            return loaded
        }
        guard !residentOnly else { throw CancellationError() }
        try cancellation.check()
        loaded = nil
        generationMetrics.reusedTokenCount = 0
        events.continuation.yield(.loading(target))
        onLoad()
        do {
            let model = try LocalModel.open(resource, compute: compute, cancellation: cancellation)
            try cancellation.check()
            loaded = model
            weightLoadCount += 1
            publishedModeBytes = 0
            events.continuation.yield(.ready(target))
            return model
        } catch {
            events.continuation.yield(error is CancellationError ? .empty : .failed(target, error.localizedDescription))
            throw error
        }
    }
}

final class CancellationFlag: @unchecked Sendable {
    private let parent: CancellationFlag?
    private var cancelled = false
    private let lock = NSLock()

    init(parent: CancellationFlag? = nil) { self.parent = parent }

    var isCancelled: Bool { parent?.isCancelled == true || lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }

    func check() throws {
        if isCancelled { throw CancellationError() }
        try Task.checkCancellation()
    }
}
