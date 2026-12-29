import Foundation
import llama
import OSLog

final class LocalDecodeContext {
    enum Cache {
        case chat, decision, none

        init(using context: LocalOptions.ContextUse, withImages: Bool) {
            switch context {
            case .chat where !withImages: self = .chat
            case .decision where !withImages: self = .decision
            default: self = .none
            }
        }
    }

    let pointer: OpaquePointer
    let limit: Int
    let capacity: Int
    let recurrent: Bool
    private let slidingWindow: Int
    private let memory: llama_memory_t
    private var checkpoint: (count: Int, bytes: Data)?
    // The local voice and text templates have different system prefixes.
    // Only the active one needs a native context and its compute buffers.
    private struct SavedMode {
        let mode: LocalOptions.ChatMode
        let tokens: [llama_token]
        let bytes: Data
    }
    private var activeMode: LocalOptions.ChatMode?
    private var savedMode: SavedMode?
    var savedModeBytes: Int { savedMode?.bytes.count ?? 0 }
    private var tokens: [llama_token] = []

    func record(_ decoded: ArraySlice<llama_token>) { tokens.append(contentsOf: decoded) }
    func record(_ token: llama_token) { tokens.append(token) }

    init(model: OpaquePointer, size: Int, limit: Int, batchSize: Int, threads: Int32, compute: DesktopCompute.Mode) throws {
        self.limit = limit
        recurrent = llama_model_is_recurrent(model) || llama_model_is_hybrid(model)
        slidingWindow = Int(llama_model_n_swa(model))

        var parameters = llama_context_default_params()
        parameters.n_ctx = UInt32(size)
        parameters.n_batch = UInt32(batchSize)
        parameters.n_ubatch = UInt32(batchSize)
        parameters.n_outputs_max = 1
        parameters.n_threads = threads
        parameters.n_threads_batch = parameters.n_threads
        parameters.no_perf = true
        parameters.swa_full = false
        // In hybrid mode keep expert matmuls on CPU. Otherwise the scheduler
        // can copy their weights back to Metal on each prefill batch.
        parameters.op_offload = compute == .gpu
        parameters.offload_kqv = compute.usesGPU

        guard let context = llama_init_from_model(model, parameters) else { throw LocalEngineError.context }
        guard let memory = llama_get_memory(context) else {
            llama_free(context)
            throw LocalEngineError.context
        }
        pointer = context
        self.memory = memory
        capacity = Int(llama_n_ctx_seq(context))
    }

    deinit { llama_free(pointer) }

    func discardSavedMode() { savedMode = nil }

    func selectMode(_ mode: LocalOptions.ChatMode?, caching: Bool, prompt: [llama_token]) {
        defer { activeMode = mode }
        guard caching, let mode else {
            discardSavedMode()
            return
        }
        guard let activeMode, activeMode != mode else { return }
        let previous = savedMode
        savedMode = saveMode(activeMode)
        clearSequence()
        guard let previous, previous.mode == mode else { return }
        // A recurrent checkpoint is all-or-nothing. The chat may have been
        // edited or summarized since the previous use of this mode.
        if recurrent && (previous.tokens.count >= prompt.count || !prompt.starts(with: previous.tokens)) { return }
        let restored = previous.bytes.withUnsafeBytes { buffer in
            llama_state_seq_set_data(pointer, buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count, 0)
        }
        guard restored == previous.bytes.count,
              Int(llama_memory_seq_pos_max(memory, 0)) == previous.tokens.count - 1 else {
            clearSequence()
            return
        }
        tokens = previous.tokens
        // The ordinary prefix check still runs before any logits are requested.
    }

    private func saveMode(_ mode: LocalOptions.ChatMode) -> SavedMode? {
        if recurrent {
            // A generated assistant prefix can differ from its history form.
            // Return to the stable user boundary before saving the full sequence.
            guard let count = checkpoint?.count, count <= tokens.count, reusePrefix(matching: count) == count else { return nil }
        }
        guard !tokens.isEmpty, Int(llama_memory_seq_pos_max(memory, 0)) == tokens.count - 1 else { return nil }
        let size = llama_state_seq_get_size(pointer, 0)
        guard size > 0, let buffer = malloc(size) else { return nil }
        let written = llama_state_seq_get_data(pointer, buffer.assumingMemoryBound(to: UInt8.self), size, 0)
        guard written == size else { free(buffer); return nil }
        return SavedMode(mode: mode, tokens: tokens, bytes: Data(bytesNoCopy: buffer, count: size, deallocator: .free))
    }

    func checkpointPosition(promptCount: Int, common: Int, continuingToolCall: Bool, stableCatalog: Int,
                            lastRequestEnd: Int?) -> Int {
        guard recurrent, promptCount > 1 else { return 0 }
        let tail = lastRequestEnd ?? (promptCount - min(64, promptCount / 2))
        // With one bounded checkpoint prefer the whole conversation over a
        // small static catalog when reverting to it would require a long prefill.
        let target = stableCatalog > 0 && promptCount - stableCatalog <= 256 ? min(stableCatalog, tail) : tail
        guard continuingToolCall else { return target }
        // Across tool rounds retain a compatible snapshot. If it was invalidated,
        // take the replacement before the first changed token.
        if checkpoint != nil { return 0 }
        return common > 0 ? min(common, target) : target
    }

    func matchingPrefix(of prompt: [llama_token]) -> Int {
        // Decode at least one token from the new prompt to obtain fresh logits.
        var common = 0
        while common < min(prompt.count - 1, tokens.count), prompt[common] == tokens[common] {
            common += 1
        }
        return common
    }

    func reusePrefix(matching common: Int) -> Int {
        if common > 0 {
            if recurrent {
                if common == tokens.count && Int(llama_memory_seq_pos_max(memory, 0)) == common - 1 {
                    return common
                }
                if let checkpoint, checkpoint.count <= common, restore(checkpoint.bytes),
                   trim(to: checkpoint.count) {
                    tokens.removeSubrange(checkpoint.count...)
                    return checkpoint.count
                }
            } else if trim(to: common) {
                tokens.removeSubrange(common...)
                return common
            }
        }
        clearSequence()
        return 0
    }

    private func clearSequence() {
        llama_memory_clear(memory, false)
        tokens.removeAll(keepingCapacity: true)
        checkpoint = nil
    }

    private func trim(to count: Int) -> Bool {
        if !recurrent {
            // With a compact SWA cache, earlier cells may have been overwritten as the old answer grew.
            let minimum = Int(llama_memory_seq_pos_min(memory, 0))
            guard minimum >= 0, minimum <= max(0, count - slidingWindow) else { return false }
        }
        guard llama_memory_seq_rm(memory, 0, llama_pos(count), -1) else { return false }
        return Int(llama_memory_seq_pos_max(memory, 0)) == count - 1
    }

    // Recurrent state summarizes all earlier tokens and cannot be truncated like attention KV.
    // Keep one partial snapshot. The full-attention layers stay in their existing KV cache.
    func saveCheckpoint(at count: Int, family: ModelFamily) {
        guard count > 0 else { return }
        if checkpoint?.count == count { return }
        let flags = llama_state_seq_flags(LLAMA_STATE_SEQ_FLAGS_PARTIAL_ONLY)
        let size = llama_state_seq_get_size_ext(pointer, 0, flags)
        let ceiling = (family == .qwen35 ? 64 : 16) * 1024 * 1024
        guard size > 0, size <= ceiling else {
            localGGUFLog.debug("GGUF checkpoint size \(size, privacy: .public) is outside the budget")
            return
        }
        if checkpoint?.bytes.count != size {
            checkpoint = nil
            checkpoint = (count, Data(count: size))
        }
        let written = checkpoint?.bytes.withUnsafeMutableBytes { buffer in
            llama_state_seq_get_data_ext(pointer, buffer.bindMemory(to: UInt8.self).baseAddress, size, 0, flags)
        }
        if written == size {
            checkpoint?.count = count
        } else {
            checkpoint = nil
        }
    }

    private func restore(_ bytes: Data) -> Bool {
        let flags = llama_state_seq_flags(LLAMA_STATE_SEQ_FLAGS_PARTIAL_ONLY)
        return bytes.withUnsafeBytes { buffer in
            llama_state_seq_set_data_ext(pointer, buffer.bindMemory(to: UInt8.self).baseAddress, bytes.count, 0, flags)
        } == bytes.count
    }
}

/// Owns the native batch and the abort callback for one inference request.
final class LocalDecodeBatch {
    private let state: LocalDecodeContext
    private let pointer: OpaquePointer
    private let cancellation: CancellationFlag
    private let abort: CancellationFlag
    private let onDecodeFailure: () -> Void

    init(state: LocalDecodeContext, required: Int, cancellation: CancellationFlag, abort: CancellationFlag,
         onDecodeFailure: @escaping () -> Void) throws {
        guard state.capacity >= required, let batch = llama_batch_ext_init(state.pointer) else {
            throw LocalEngineError.context
        }
        self.state = state
        pointer = batch
        self.cancellation = cancellation
        self.abort = abort
        self.onDecodeFailure = onDecodeFailure
        llama_set_abort_callback(state.pointer, { data in
            guard let data else { return false }
            return Unmanaged<CancellationFlag>.fromOpaque(data).takeUnretainedValue().isCancelled
        }, Unmanaged.passUnretained(abort).toOpaque())
    }

    deinit {
        llama_batch_ext_free(pointer)
        llama_set_abort_callback(state.pointer, nil, nil)
        withExtendedLifetime(abort) {}
    }

    func evaluate(_ batchTokens: ArraySlice<llama_token>, start: Int, logits: Bool) throws {
        try cancellation.check()
        llama_batch_ext_clear(pointer)
        for (offset, token) in batchTokens.enumerated() {
            let index = llama_batch_ext_add_token(pointer, 0, token)
            var position = llama_pos(start + offset)
            guard index >= 0, llama_batch_ext_set_pos(pointer, index, &position) else {
                throw LocalEngineError.generation
            }
            if logits, offset == batchTokens.count - 1 {
                guard llama_batch_ext_set_output_logits(pointer, index, true) else {
                    throw LocalEngineError.generation
                }
            }
        }
        guard llama_process(state.pointer, LLAMA_PROCESS_TYPE_DECODE, pointer) == 0 else {
            onDecodeFailure()
            try cancellation.check()
            throw LocalEngineError.generation
        }
    }
}
