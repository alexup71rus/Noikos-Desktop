import Foundation
import llama
import OSLog
import TokenizerBridge

enum LocalGeneration {
    static let maximumPromptBytes = 1024 * 1024
    private static let minimumNativeContext = 512
    private static let contextAllocationStep = 256

    enum HistoryAction { case measure, prefill }
    enum Output { case reply(Reply), history(ContextUsage) }

    struct Metrics {
        var reusedTokenCount = 0

        #if DEBUG
        var prefillSeconds: Double = 0
        var inputTokens = 0
        #endif
    }

    static func run(
        model: LocalModel, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
        forceTool: Bool, options: LocalOptions, cancellation: CancellationFlag, shutdown: CancellationFlag,
        modeCacheEnabled: Bool, onText: (String) -> Void, history: HistoryAction?, metrics: inout Metrics
    ) throws -> Output {
        let threads = options.compute.threads
        guard family == .auto || family == model.family else { throw LocalEngineError.unsupported }
        if history != .measure { try model.configureAdapter(options.adapter, cancellation: cancellation) }
        let tools = try model.availableTools(tools, forceTool: forceTool)
        let single = forceTool && messages.last?.role == "user" && tools.count == 1 ? tools.first : nil
        let isQwen35 = model.family == .qwen35
        let imageData = messages.filter { $0.role == "user" }.flatMap(\.images)
        let projector: VisionProjector?
        if imageData.isEmpty {
            projector = nil
        } else {
            projector = try model.projector(for: options.projector, use: options.contextUse, threads: threads,
                                            cancellation: cancellation, onLoad: options.onProjectorLoad)
        }
        var prompt = model.makePrompt(thinking: thinking, tool: single, mediaMarker: projector?.marker)
        let contextLimit = model.contextLimit(for: options.contextLimit)
        guard contextLimit >= minimumNativeContext else { throw LocalEngineError.context }
        let system = messages.filter { $0.role == "system" }
        let conversation = messages.filter { $0.role != "system" }
        let formatted: String
        let requestedOutput = options.maxOutputTokens.map { max(1, $0) } ?? contextLimit
        let minimumOutput = min(ContextUsage.reserve(in: contextLimit), requestedOutput)
        let media: VisionInput?
        if let projector, history == nil, options.contextUse == .oneShot, tools.isEmpty,
           imageData.count == 1, let screen = options.screenHistory {
            // The projector knows the exact cost of this frame and template.
            // Only the chosen input goes through vision inference and decoding.
            (formatted, media) = try fitScreen(screen, limit: contextLimit - min(requestedOutput, contextLimit / 4)) { turns in
                try cancellation.check()
                let rendered = try prompt.render(system: system, conversation: turns, tools: [])
                let input = try VisionInput(prompt: rendered, images: imageData, projector: projector,
                                            pixelLimit: options.imagePixelLimit, cancellation: cancellation)
                return (rendered, input)
            }
        } else {
            formatted = try history == nil
                ? prompt.render(system: system, conversation: conversation, tools: tools)
                : prompt.historyPrefix(system: system, conversation: conversation, tools: tools)
            media = try projector.map {
                try VisionInput(prompt: formatted, images: imageData, projector: $0,
                                pixelLimit: options.imagePixelLimit, cancellation: cancellation)
            }
        }
        if model.family == .template {
            prompt.templateStartsInThought = formatted.suffix(128).trimmingCharacters(in: .whitespacesAndNewlines)
                .hasSuffix(prompt.thoughtMarkers.0)
        }
        prompt.continuesToolTurn = model.family == .gemma4 && formatted.hasSuffix(LocalGemma4.thoughtPrefix)
        let tokens: [llama_token]
        if media != nil {
            tokens = []
        } else {
            var requiredTokens: Int?
            do {
                tokens = try Self.promptTokens(formatted, vocab: model.vocab, maxTokens: contextLimit - minimumOutput) { count in
                    requiredTokens = count
                    options.onUsage(count)
                    options.onContext(ContextUsage(tokens: count, limit: contextLimit))
                }
            } catch LocalEngineError.promptTooLong where history == .measure {
                return .history(.init(tokens: requiredTokens ?? contextLimit, limit: contextLimit))
            }
        }
        let promptTokens = media?.tokens ?? tokens.count
        let occupancy = max(promptTokens, media?.positions ?? 0)
        options.onUsage(promptTokens)
        let usage = ContextUsage(tokens: occupancy, limit: contextLimit)
        options.onContext(usage)
        if history == .measure { return .history(usage) }
        if options.autoCompact && usage.reachedCompactionThreshold { throw LocalEngineError.promptTooLong }
        guard occupancy + minimumOutput <= contextLimit else { throw LocalEngineError.promptTooLong }
        let outputLimit = min(requestedOutput, contextLimit - occupancy)
        let required = occupancy + outputLimit
        let cache = LocalDecodeContext.Cache(using: options.contextUse, withImages: media != nil)
        let minimumSize = options.contextUse == .chat ? ContextWindow.minimum : minimumNativeContext
        let roundedSize = ((required + contextAllocationStep - 1) / contextAllocationStep) * contextAllocationStep
        let contextSize = min(contextLimit, max(minimumSize, roundedSize))
        // Larger batches make fewer passes over mapped expert pages during prefill.
        let screenPrefill = media != nil && options.contextUse == .oneShot && model.compute == .gpu
        let batchSize = screenPrefill || (model.compute == .cpu && model.family == .gigachat) ? 512 : 128
        let state = try model.decodeContext(cache: cache, required: required, size: contextSize, limit: contextLimit,
                                            batchSize: batchSize, threads: threads, cancellation: cancellation)
        let context = state.pointer
        // A foreground request may interrupt preparation. Finish the current small
        // batch first so that the next request can use every completed token.
        let abort = history == .prefill ? shutdown : cancellation
        let batch = try LocalDecodeBatch(state: state, required: required, cancellation: cancellation, abort: abort) {
            model.discardContext(in: cache)
        }
        defer { withExtendedLifetime(batch) {} }

        #if DEBUG
        let prefillStart = ProcessInfo.processInfo.systemUptime
        #endif
        // For short ChatML decisions retain just the static system prefix, never the
        // utterance or the generated decision. Discard partial state on cancellation.
        var decisionPrefix = 0
        defer {
            if decisionPrefix > 0, !cancellation.isCancelled {
                model.saveDecisionContext(state, prefix: decisionPrefix)
            }
        }
        let promptLength: Int
        if let media {
            promptLength = try media.evaluate(context: context, batchSize: batchSize, cancellation: cancellation)
        } else {
            if cache == .chat {
                try cancellation.check()
                state.selectMode(options.chatMode, caching: modeCacheEnabled, prompt: tokens)
            }
            let common = state.matchingPrefix(of: tokens)
            let start = state.reusePrefix(matching: common)
            // Leave the final delimiter token for the real message. Tokenizers
            // may merge it with the first characters of the user's question.
            if history == .prefill {
                let end = max(0, tokens.count - 1)
                var position = start
                while position < end {
                    let next = min(position + batchSize, end)
                    try batch.evaluate(tokens[position..<next], start: position, logits: false)
                    state.record(tokens[position..<next])
                    position = next
                    options.onPrefill(position - start, end - start)
                }
                try cancellation.check()
                if state.recurrent { state.saveCheckpoint(at: end, family: model.family) }
                localGGUFLog.notice("Prepared conversation: \(end, privacy: .public) tokens, reused \(start, privacy: .public)")
                return .history(usage)
            }
            metrics.reusedTokenCount = start
            if options.chatMode != nil {
                localGGUFLog.notice("GGUF prompt: reused \(start, privacy: .public) of \(tokens.count, privacy: .public) tokens")
            }
            // Report work left after prefix reuse, just like LiteRT. A short
            // follow-up in a long chat should not flash a full prefill bar.
            let incoming = tokens.count - start
            let reportProgress = incoming > 256
            if reportProgress { options.onPrefill(0, incoming) }
            // A tool being offered says nothing about whether this is a new
            // turn. Advance the checkpoint on each user request, even when
            // the menu includes optional tools. Only tool results continue it.
            let continuingToolCall = messages.last?.role == "tool"
            // The assistant marker is a single special token on the hybrid
            // ChatML models. Stop before it: old reasoning/prefixes may be
            // stripped, whereas the complete user text is stable on replay.
            var lastRequestEnd: Int?
            if state.recurrent, model.family == .lfm3 || isQwen35,
               let marker = try? Self.promptTokens("<|im_start|>", vocab: model.vocab, maxTokens: 1, onUsage: { _ in }),
               let token = marker.first {
                lastRequestEnd = tokens.lastIndex(of: token)
                if cache == .decision, state.capacity <= 1024, let first = tokens.firstIndex(of: token),
                   let user = tokens[(first + 1)...].firstIndex(of: token), user != lastRequestEnd {
                    decisionPrefix = user
                    model.discardContext(in: .decision)
                }
            }
            var stableCatalog = 0
            if isQwen35, state.recurrent, start == 0,
               let catalog = try? prompt.qwen35StableToolCatalogPrefix(tools: tools),
               let catalogTokens = try? Self.promptTokens(catalog, vocab: model.vocab, maxTokens: tokens.count,
                                                          onUsage: { _ in }) {
                // A tokenizer can merge the catalog delimiter into the next
                // token. Save only the exact leading IDs in the full prompt.
                stableCatalog = catalogTokens.indices.first { catalogTokens[$0] != tokens[$0] } ?? catalogTokens.count
            }
            let checkpoint = cache == .chat
                ? state.checkpointPosition(promptCount: tokens.count, common: common, continuingToolCall: continuingToolCall,
                                           stableCatalog: stableCatalog, lastRequestEnd: lastRequestEnd)
                : decisionPrefix
            var position = start
            while position < tokens.count {
                if checkpoint > 0, position == checkpoint {
                    try cancellation.check()
                    state.saveCheckpoint(at: position, family: model.family)
                }
                let boundary = position < checkpoint ? checkpoint : tokens.count
                let end = min(position + batchSize, boundary)
                try batch.evaluate(tokens[position..<end], start: position, logits: end == tokens.count)
                state.record(tokens[position..<end])
                if reportProgress { options.onPrefill(end - start, incoming) }
                position = end
            }
            promptLength = tokens.count
        }
        let defaultTemperature: Float
        if isQwen35 {
            defaultTemperature = ModelFamily.qwen35Temperature(thinking: prompt.thinking)
        } else {
            defaultTemperature = model.sampling.suggestedTemperature
                ?? (tools.isEmpty ? (prompt.thinking ? 0.6 : 0.45) : 0)
        }
        let selected = options.temperature.flatMap { $0.isFinite ? min(max(0, $0), 2) : nil }
        let temperature = selected ?? (prompt.forcedToolPrefix != nil && !isQwen35 ? 0 : defaultTemperature)
        guard let sampler = Self.makeSampler(temperature: temperature, model: model,
                                             thinking: prompt.thinking, outputLimit: outputLimit) else {
            throw LocalEngineError.generation
        }
        // LFM3 and Qwen3.5 use the same sampling chain for prose and XML tool calls.
        let structured = model.family != .lfm3 && !isQwen35 && options.temperature == nil && temperature > 0 && !tools.isEmpty
            ? llama_sampler_init_greedy() : nil
        defer {
            llama_sampler_free(sampler)
            if let structured { llama_sampler_free(structured) }
        }
        if model.family == .lfm3 && temperature > 0 && model.sampling.repeatPenalty != 1 {
            // Repeat penalties include prompt tokens, even when their KV was reused.
            if let media {
                media.acceptTextTokens(in: sampler)
            } else {
                for token in tokens { llama_sampler_accept(sampler, token) }
            }
        }

        let latestUserText = messages.last(where: { $0.role == "user" })?.text
        var output = LocalOutput(prompt: prompt, tools: tools, latestUserText: latestUserText,
                                 onReasoning: options.onReasoning)
        var generated = 0
        var reachedOutputLimit = false
        defer { if generated > 0 { options.onUsage(promptTokens + generated) } }
        if let prefix = prompt.forcedToolPrefix {
            try output.append(Array(prefix.utf8)) { _ in }
        }
        // The first sample is available from prefill. Count only subsequent decode intervals.
        var firstSample: TimeInterval?
        var lastSample: TimeInterval = 0
        var lastUpdate: TimeInterval = 0
        defer {
            if let firstSample, generated > 1 {
                options.onDecode(.init(tokens: generated - 1, seconds: lastSample - firstSample))
            }
        }
        for offset in 0..<outputLimit {
            try cancellation.check()
            let token = llama_sampler_sample(output.generatingToolCall ? structured ?? sampler : sampler, context, -1)
            generated += 1
            lastSample = ProcessInfo.processInfo.systemUptime
            if let firstSample {
                if lastSample - lastUpdate >= 0.4 {
                    options.onDecode(.init(tokens: generated - 1, seconds: lastSample - firstSample))
                    lastUpdate = lastSample
                }
            } else {
                #if DEBUG
                metrics.prefillSeconds = lastSample - prefillStart
                metrics.inputTokens = promptTokens - metrics.reusedTokenCount
                #endif
                firstSample = lastSample
                lastUpdate = lastSample
            }
            if generated.isMultiple(of: 16) { options.onUsage(promptTokens + generated) }
            let piece = try Self.piece(model.vocab, token)
            if model.family == .gigachat,
               llama_vocab_is_eog(model.vocab, token) || piece.elementsEqual(LocalPrompt.gigaMessageSeparator.utf8)
                || piece.elementsEqual(LocalPrompt.gigaMessageSeparatorToken.utf8) {
                try output.endGigaTurn()
                break
            }
            if model.family == .gemma4,
               token == llama_vocab_eot(model.vocab) || piece.elementsEqual("<turn|>".utf8) {
                try output.endGemmaTurn()
                break
            }
            if llama_vocab_is_eog(model.vocab, token) {
                if piece.elementsEqual(prompt.callMarkers.1.utf8) { try output.append(piece, emit: onText) }
                break
            }
            if model.family == .template, llama_vocab_is_control(model.vocab, token),
               !piece.elementsEqual(prompt.callMarkers.0.utf8), !piece.elementsEqual(prompt.callMarkers.1.utf8),
               !piece.elementsEqual(prompt.thoughtMarkers.0.utf8), !piece.elementsEqual(prompt.thoughtMarkers.1.utf8) { break }
            try output.append(piece, emit: onText)
            if output.stopped { break }
            if offset + 1 == outputLimit {
                reachedOutputLimit = true
                break
            }
            try batch.evaluate([token][...], start: promptLength + offset, logits: true)
            if media == nil { state.record(token) }
        }
        try cancellation.check()
        return .reply(try output.finish(reachedOutputLimit: reachedOutputLimit, emit: onText))
    }

    /// Normally the whole conversation fits. Otherwise measure the fixed
    /// part and interpolate between actual token counts. Bound the number
    /// of tokenizations for uneven text (e.g. a long log after a short chat).
    private static func fitScreen(_ history: ScreenDialogueHistory, limit: Int,
                                  encode: ([Turn]) throws -> (String, VisionInput)) throws -> (String, VisionInput) {
        func measure(_ bytes: Int) throws -> (bytes: Int, cost: Int, input: (String, VisionInput)) {
            let input = try encode(history.conversation(bytes: bytes))
            return (bytes, max(input.1.tokens, input.1.positions), input)
        }
        let full = try measure(history.maximumBytes)
        if full.cost <= limit || full.bytes == 0 { return full.input }
        var high = (bytes: full.bytes, cost: full.cost)
        var low = try measure(0)
        for _ in 0..<4 {
            guard limit - low.cost > 32, high.bytes - low.bytes > 32 else { break }
            let fraction = Double(limit - low.cost) / Double(high.cost - low.cost)
            let next = try measure(low.bytes + Int(Double(high.bytes - low.bytes) * fraction * 0.97))
            if next.cost <= limit { low = next }
            else { high = (next.bytes, next.cost) }
        }
        return low.input
    }

    private static func promptTokens(
        _ formatted: String, vocab: OpaquePointer, maxTokens: Int, onUsage: (Int) -> Void
    ) throws -> [llama_token] {
        let bytes = formatted.utf8.count
        guard bytes <= maximumPromptBytes else { throw LocalEngineError.promptTooLong }
        var tokens = [llama_token](repeating: 0, count: maxTokens)
        let count = formatted.withCString { text in
            noikos_tokenize_prompt(vocab, text, Int32(bytes), &tokens, Int32(maxTokens))
        }
        if count < 0 {
            if count != Int32.min { onUsage(-Int(count)) }
            throw LocalEngineError.promptTooLong
        }
        guard count > 0 else { throw LocalEngineError.tokenizer }
        return Array(tokens.prefix(Int(count)))
    }

    private static func makeSampler(temperature: Float, model: LocalModel, thinking: Bool,
                                    outputLimit: Int) -> UnsafeMutablePointer<llama_sampler>? {
        if temperature == 0 { return llama_sampler_init_greedy() }
        guard let sampler = llama_sampler_chain_init(llama_sampler_chain_default_params()) else { return nil }
        let isQwen35 = model.family == .qwen35
        let topK = llama_sampler_init_top_k(isQwen35 ? 20 : model.sampling.topK)
        let topP = llama_sampler_init_top_p(isQwen35 ? (thinking ? 0.95 : 0.8) : model.sampling.topP, 1)
        let scale = llama_sampler_init_temp(temperature)
        // Gemma and Qwen3.5 apply temperature before the probability cutoff.
        var stages = model.family == .gemma4 || isQwen35 ? [topK, scale, topP] : [topK, topP, scale]
        stages.append(llama_sampler_init_dist(UInt32.max))
        if isQwen35 {
            // Apply the presence penalty to tokens generated in this round.
            stages.insert(llama_sampler_init_penalties(llama_vocab_n_tokens(model.vocab), Int32(outputLimit), 1, 0, 1.5), at: 0)
        } else if model.sampling.repeatPenalty != 1 {
            stages.insert(llama_sampler_init_penalties(llama_vocab_n_tokens(model.vocab), 64, model.sampling.repeatPenalty, 0, 0), at: 0)
        }
        for stage in stages {
            if let stage { llama_sampler_chain_add(sampler, stage) }
        }
        guard !stages.contains(nil) else {
            llama_sampler_free(sampler)
            return nil
        }
        return sampler
    }

    private static func piece(_ vocab: OpaquePointer, _ token: llama_token) throws -> [UInt8] {
        var buffer = [CChar](repeating: 0, count: 64)
        var count = llama_token_to_piece(vocab, token, &buffer, Int32(buffer.count), 0, true)
        if count < 0 {
            guard count >= -4096 else { throw LocalEngineError.generation }
            buffer = [CChar](repeating: 0, count: -Int(count))
            count = llama_token_to_piece(vocab, token, &buffer, Int32(buffer.count), 0, true)
        }
        guard count >= 0 else { throw LocalEngineError.generation }
        return buffer.prefix(Int(count)).map { UInt8(bitPattern: $0) }
    }
}
