import Foundation
import CryptoKit
import llama
import OSLog

let localGGUFLog = Logger(subsystem: "SuperGemDesktop", category: "GGUF")

struct LocalGGUFFile: Equatable {
    let url: URL
    private let size: Int
    private let modified: Date?

    init?(url: URL) {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
              values.isRegularFile == true, let size = values.fileSize, size > 0 else { return nil }
        self.url = url
        self.size = size
        modified = values.contentModificationDate
    }
}

private extension GGUFChatTemplate {
    init(_ source: String, toolTemplate: String?, vocab: OpaquePointer) throws {
        func text(_ id: llama_token) -> String {
            guard id >= 0, id < llama_vocab_n_tokens(vocab), let value = llama_vocab_get_text(vocab, id) else { return "" }
            return String(cString: value)
        }
        let tokens = ["bos_token": text(llama_vocab_bos(vocab)), "eos_token": text(llama_vocab_eos(vocab)),
                      "eot_token": text(llama_vocab_eot(vocab)), "sep_token": text(llama_vocab_sep(vocab))]
        var controls = Set<String>()
        for id in 0..<llama_vocab_n_tokens(vocab) where llama_vocab_is_control(vocab, id) {
            controls.insert(text(id))
        }
        try self.init(source, toolTemplate: toolTemplate, tokens: tokens, addBOS: llama_vocab_get_add_bos(vocab), controls: controls)
    }
}

final class LocalModel {
    private let pointer: OpaquePointer
    let vocab: OpaquePointer
    let file: LocalGGUFFile
    let family: ModelFamily
    let compute: DesktopCompute.Mode
    private let metalDevice: ggml_backend_dev_t?
    private let format: GGUFChatFormat
    let sampling: LocalSamplingDefaults
    private var textContext: LocalDecodeContext?
    private var decisionContext: LocalDecodeContext?
    private var visionProjector: VisionProjector?
    private var adapterBase: StudioAdapter.Base?
    private var adapter: LoadedAdapter?
    private var adapterScale: Float = 0

    var url: URL { file.url }
    var target: WeightTarget { WeightTarget(file: url, mode: compute) }
    var savedModeBytes: Int { textContext?.savedModeBytes ?? 0 }

    #if DEBUG
    var hasVisionProjector: Bool { visionProjector != nil }
    var textThreadCounts: [Int32] {
        guard let context = textContext?.pointer else { return [] }
        return [llama_n_threads(context), llama_n_threads_batch(context)]
    }
    #endif

    private static let backend: Void = {
        let logger: ggml_log_callback = { level, message, _ in
            guard level == GGML_LOG_LEVEL_WARN || level == GGML_LOG_LEVEL_ERROR, let message else { return }
            fputs(message, stderr)
        }
        llama_log_set(logger, nil)
        mtmd_helper_log_set(logger, nil)
        llama_backend_init()
    }()
    private static let metalDevice: ggml_backend_dev_t? = {
        _ = backend
        // llama.cpp exposes Metal as MTL in some builds. Select the device by type.
        return ggml_backend_dev_by_type(GGML_BACKEND_DEVICE_TYPE_GPU)
            ?? ggml_backend_dev_by_type(GGML_BACKEND_DEVICE_TYPE_IGPU)
    }()

    static func open(_ file: LocalGGUFFile, compute: DesktopCompute.Mode,
                     cancellation: CancellationFlag) throws -> LocalModel {
        var parameters = llama_model_default_params()
        parameters.load_mode = LLAMA_LOAD_MODE_MMAP
        localGGUFLog.debug("Loading GGUF weights with \(compute.rawValue, privacy: .public)")
        _ = Self.backend
        let metalDevice = compute.usesGPU ? Self.metalDevice : nil
        if compute.usesGPU && metalDevice == nil { throw LocalEngineError.metalUnavailable }
        parameters.n_gpu_layers = compute.usesGPU ? -1 : 0
        if compute.usesCPUThreads { parameters.use_extra_bufts = false }
        parameters.progress_callback = { _, data in
            guard let data else { return true }
            return !Unmanaged<CancellationFlag>.fromOpaque(data).takeUnretainedValue().isCancelled
        }
        parameters.progress_callback_user_data = Unmanaged.passUnretained(cancellation).toOpaque()
        let pointer = file.url.withUnsafeFileSystemRepresentation { path -> OpaquePointer? in
            guard let path else { return nil }
            // A leading null restricts CPU mode to CPU devices, including in the scheduler.
            var devices: [ggml_backend_dev_t?] = [metalDevice, nil]
            return devices.withUnsafeMutableBufferPointer { devices in
                parameters.devices = devices.baseAddress
                guard compute == .hybrid else { return llama_model_load_from_file(path, parameters) }
                // Same placement as llama.cpp --cpu-moe. Both the pattern and the
                // sentinel-terminated override array must outlive the load call.
                return #"\.ffn_(up|down|gate|gate_up)_(ch|)exps"#.withCString { pattern in
                    let overrides = [
                        llama_model_tensor_buft_override(pattern: pattern, buft: ggml_backend_cpu_buffer_type()),
                        llama_model_tensor_buft_override(pattern: nil, buft: nil)
                    ]
                    return overrides.withUnsafeBufferPointer {
                        parameters.tensor_buft_overrides = $0.baseAddress
                        return llama_model_load_from_file(path, parameters)
                    }
                }
            }
        }
        guard let pointer else {
            try cancellation.check()
            throw LocalEngineError.load
        }
        do {
            try cancellation.check()
            return try LocalModel(pointer: pointer, file: file, compute: compute, metalDevice: metalDevice)
        } catch {
            llama_model_free(pointer)
            throw error
        }
    }

    private init(pointer: OpaquePointer, file: LocalGGUFFile, compute: DesktopCompute.Mode,
                 metalDevice: ggml_backend_dev_t?) throws {
        self.pointer = pointer
        self.compute = compute
        self.metalDevice = metalDevice
        self.file = file
        guard let vocab = llama_model_get_vocab(pointer) else { throw LocalEngineError.load }
        self.vocab = vocab
        let architecture = Self.metadata(pointer, "general.architecture")
        if compute == .hybrid, (Int(Self.metadata(pointer, architecture + ".expert_count")) ?? 0) < 2 {
            throw SuperGemError("Для гибридного режима нужна модель с несколькими экспертами.")
        }
        format = try GGUFChatFormat(metadata: { key in
            // The GGUF reader and llama.cpp have different accessors for long templates.
            switch key {
            case "tokenizer.chat_template": return llama_model_chat_template(pointer, nil).map { String(cString: $0) }
            case "tokenizer.chat_template.default": return llama_model_chat_template(pointer, "default").map { String(cString: $0) }
            case "tokenizer.chat_template.tool_use": return llama_model_chat_template(pointer, "tool_use").map { String(cString: $0) }
            default: return Self.metadata(pointer, key)
            }
        }, makeTemplate: { try GGUFChatTemplate($0, toolTemplate: $1, vocab: vocab) })
        family = format.family
        sampling = LocalSamplingDefaults(family: family) { Self.metadata(pointer, $0) }
    }

    func contextLimit(for requested: Int) -> Int {
        ContextWindow.limit(requested, maximum: Int(llama_model_n_ctx_train(pointer)))
    }

    func availableTools(_ tools: [ToolSpec], forceTool: Bool) throws -> [ToolSpec] {
        let canCall = format.supportsTools
        if format.embedded != nil, !canCall && (!tools.isEmpty || forceTool) { throw LocalEngineError.invalidToolCall }
        return canCall ? tools : []
    }

    func makePrompt(thinking: Bool, tool: ToolSpec?, mediaMarker: String?) -> LocalPrompt {
        let first = (tool?.schema["required"] as? [String])?.first
        let properties = tool?.schema["properties"] as? [String: [String: Any]]
        let requestedThinking = LocalPrompt.shouldThink(requested: thinking && format.thinking != .none,
                                                       required: family.usesQwen3ChatTemplate && format.thinking == .always, forcedTool: tool?.name)
        return LocalPrompt(
            family: family, thinking: requestedThinking, lfmThinking: family == .lfm && format.thinking == .always,
            forcedTool: tool?.name, mediaMarker: mediaMarker,
            qwen3EmptyThought: family.usesQwen3ChatTemplate && format.thinking == .toggle,
            gemma4EmptyThought: format.gemma4EmptyThought,
            lfm3AdditionalTools: format.lfm3AdditionalTools,
            firstStringArgument: first.flatMap { properties?[$0]?["type"] as? String == "string" ? $0 : nil },
            gigaSystem: format.gigaSystem, embedded: format.embedded
        )
    }

    func decodeContext(cache: LocalDecodeContext.Cache, required: Int, size: Int, limit: Int,
                       batchSize: Int, threads: Int32, cancellation: CancellationFlag) throws -> LocalDecodeContext {
        let cached: LocalDecodeContext?
        switch cache {
        case .chat: cached = textContext
        case .decision: cached = decisionContext
        case .none: cached = nil
        }
        if let cached, cached.limit == limit, cached.capacity >= required {
            // The thread budget can change without invalidating the conversation's KV cache.
            llama_set_n_threads(cached.pointer, threads, threads)
            return cached
        }
        discardContext(in: cache)
        try cancellation.check()
        let context = try LocalDecodeContext(model: pointer, size: size, limit: limit,
                                             batchSize: batchSize, threads: threads, compute: compute)
        try applyAdapter(to: context.pointer)
        // Keep decision state only after the transient tokens have been removed.
        if cache == .chat { textContext = context }
        return context
    }

    func discardContext(in cache: LocalDecodeContext.Cache) {
        switch cache {
        case .chat: textContext = nil
        case .decision: decisionContext = nil
        case .none: break
        }
    }

    func saveDecisionContext(_ context: LocalDecodeContext, prefix: Int) {
        if context.reusePrefix(matching: prefix) == prefix { decisionContext = context }
    }

    func discardSavedMode() { textContext?.discardSavedMode() }

    private func discardTextContexts() {
        textContext = nil
        decisionContext = nil
    }

    func resetConversation() {
        discardTextContexts()
        discardProjector()
    }

    func discardProjector() { visionProjector = nil }

    func projector(for file: URL?, use: LocalOptions.ContextUse, threads: Int32, cancellation: CancellationFlag,
                   onLoad: () -> Void) throws -> VisionProjector {
        switch family {
        case .lfm3, .gemma4, .qwen3vl, .joyCaption, .qwen35: break
        default: throw LocalEngineError.invalidProjector
        }
        guard let file else { throw LocalEngineError.missingProjector }
        // An attachment changes the chat prompt. A screen observation has
        // its own short-lived context and must not invalidate either cache.
        if use == .chat { discardTextContexts() }
        guard let resource = LocalGGUFFile(url: file.standardizedFileURL) else { throw LocalEngineError.invalidProjector }
        if let visionProjector, visionProjector.matches(resource, threads: threads) {
            localGGUFLog.debug("Reusing GGUF image encoder weights")
            return visionProjector
        }
        discardProjector()
        let projector = try VisionProjector(file: resource, model: pointer, family: family, compute: compute,
                                            metalDevice: metalDevice, threads: threads, cancellation: cancellation,
                                            onLoad: onLoad)
        visionProjector = projector
        return projector
    }

    deinit {
        resetConversation()
        adapter = nil
        llama_model_free(pointer)
    }

    private func checkAdapter(_ data: Data, cancellation: CancellationFlag) throws {
        if adapterBase == nil {
            guard family.supportsStudioAdapter else { throw StudioAdapter.Failure.incompatible }
            let checksum = try StudioAdapter.checksum(of: url) { try cancellation.check() }
            adapterBase = try StudioAdapter.inspectBase(at: url, checksum: checksum)
        }
        guard let base = adapterBase else { throw StudioAdapter.Failure.incompatible }
        _ = try StudioAdapter.validate(data, against: base)
        try cancellation.check()
    }

    func configureAdapter(_ options: LocalAdapter?, cancellation: CancellationFlag) throws {
        if let options, !(0...2).contains(options.scale) { throw StudioAdapter.Failure.invalidScale }
        guard let options, options.scale > 0 else {
            if adapter != nil {
                discardTextContexts()
                adapter = nil
                adapterScale = 0
            }
            return
        }
        let url = options.url.standardizedFileURL
        let identity = try StudioAdapter.identity(of: url)
        if let adapter, adapter.url == url, adapter.identity == identity {
            if adapterScale != options.scale {
                discardTextContexts()
                adapterScale = options.scale
            }
            return
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try StudioAdapter.read(file)
        if let expected = options.expectedSHA256 {
            let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard actual == expected else { throw StudioAdapter.Failure.invalid }
        }
        try checkAdapter(data, cancellation: cancellation)

        // Validate and load the same open file even if another process replaces its path.
        try file.seek(toOffset: 0)
        let descriptor = dup(file.fileDescriptor)
        guard descriptor >= 0 else { throw StudioAdapter.Failure.load }
        guard let stream = fdopen(descriptor, "rb") else {
            close(descriptor)
            throw StudioAdapter.Failure.load
        }
        defer { fclose(stream) }
        guard let pointer = llama_adapter_lora_init_from_file_ptr(self.pointer, stream) else {
            throw StudioAdapter.Failure.load
        }
        let replacement = LoadedAdapter(url: url, identity: identity, pointer: pointer)
        try cancellation.check()
        discardTextContexts()
        adapter = replacement
        adapterScale = options.scale
    }

    private func applyAdapter(to context: OpaquePointer) throws {
        guard let adapter else { return }
        var pointer: OpaquePointer? = adapter.pointer
        var scale = adapterScale
        guard llama_set_adapters_lora(context, &pointer, 1, &scale) == 0 else {
            throw StudioAdapter.Failure.load
        }
    }

    fileprivate static func metadata(_ pointer: OpaquePointer, _ key: String) -> String {
        var value = [CChar](repeating: 0, count: 256)
        guard llama_model_meta_val_str(pointer, key, &value, value.count) >= 0 else { return "" }
        return String(cString: value)
    }
}
private final class LoadedAdapter {
    let url: URL
    let identity: StudioAdapter.Identity
    let pointer: OpaquePointer

    init(url: URL, identity: StudioAdapter.Identity, pointer: OpaquePointer) {
        self.url = url
        self.identity = identity
        self.pointer = pointer
    }

    deinit { llama_adapter_lora_free(pointer) }
}

struct LocalSamplingDefaults {
    let suggestedTemperature: Float?
    let topK: Int32
    let topP: Float
    let repeatPenalty: Float

    init(family: ModelFamily, metadata: (String) -> String) {
        let gemma4 = family == .gemma4
        let temperature = Float(metadata("general.sampling.temp"))
        suggestedTemperature = family == .gigachat ? 0 : temperature.flatMap { (0...2).contains($0) ? $0 : nil } ?? (gemma4 ? 1 : nil)
        topK = Int32(metadata("general.sampling.top_k")).flatMap { $0 >= 0 ? $0 : nil } ?? (gemma4 ? 64 : 40)
        let defaultTopP: Float = gemma4 ? 0.95 : (family == .lfm3 ? 1 : 0.9)
        topP = Float(metadata("general.sampling.top_p")).flatMap { (0...1).contains($0) ? $0 : nil } ?? defaultTopP
        repeatPenalty = Float(metadata("general.sampling.penalty_repeat")).flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 1
    }
}
