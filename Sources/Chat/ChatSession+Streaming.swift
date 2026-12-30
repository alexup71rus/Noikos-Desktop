import Foundation

extension ChatSession {
    private enum Event { case loading, projector, text(String), reasoning(String), usage(Int), decode(DecodeSample), progress(Int, Int), context(ContextUsage) }

    func generate(_ request: GenerationRequest, messages: [Turn], tools: [ToolSpec],
                          streamText: Bool, canCompact: Bool, measurement: inout ContextUsage?,
                          streamReasoning: Bool = true) async throws -> Reply {
        try Task.checkCancellation()
        setEarlyVoiceStreaming(tools.isEmpty && streamText)
        defer {
            setEarlyVoiceStreaming(false)
            if writingReply.value { writingReply.send(false) }
        }
        let row = items.count - 1
        self[response: row].status = request.remote == nil ? "Обрабатываю запрос…" : "Жду ответ сервера…"
        let initialText = items[row].text
        // Every callback reports the cumulative value for this round. Count prior tool
        // rounds once, without the time the tool ran or waited for approval.
        let priorDecode = items[row].decode
        let (stream, sink) = AsyncStream<Event>.makeStream()
        var measuredContext: ContextUsage?
        let reader = Task { @MainActor in
            var start: Date?
            var receivedThought = false
            var loading = false
            @MainActor func finishThought() {
                if let since = start {
                    self[response: row].reasoningDuration = (items[row].reasoningDuration ?? 0) + Date().timeIntervalSince(since)
                    self[response: row].isReasoning = false
                    start = nil
                }
            }
            defer { finishThought() }
            for await event in stream {
                guard !Task.isCancelled else { break }
                switch event {
                case .loading:
                    loading = true
                    self[response: row].status = "Загружаю модель…"
                case .projector:
                    loading = true
                    self[response: row].status = "Загружаю модуль зрения…"
                case let .text(value):
                    if !value.isEmpty && !writingReply.value { writingReply.send(true) }
                    finishThought()
                    self[response: row].status = nil
                    self[response: row].text += value
                case let .reasoning(value):
                    guard !value.isEmpty else { continue }
                    if writingReply.value { writingReply.send(false) }
                    if !receivedThought && !self[response: row].reasoning.isEmpty { self[response: row].reasoning += "\n\n" }
                    receivedThought = true
                    if start == nil { start = Date() }
                    self[response: row].status = nil
                    self[response: row].isReasoning = true
                    self[response: row].reasoning += value
                case let .decode(sample):
                    self[response: row].decode = priorDecode?.adding(sample) ?? sample
                case let .usage(tokens):
                    recordUsage(tokens)
                    if loading {
                        loading = false
                        self[response: row].status = "Готовлю ответ…"
                    }
                case let .progress(done, total):
                    self[response: row].status = Self.prefillStatus(done: done, total: total, prompt: measuredContext?.tokens)
                case let .context(value):
                    measuredContext = value
                }
            }
        }
        let update: @Sendable (String) -> Void = { if streamText { sink.yield(.text($0)) } }
        let options = LocalOptions(contextLimit: request.limit, chatMode: request.chatMode, temperature: request.settings.temperature,
                                   projector: request.projector, onReasoning: { if streamReasoning { sink.yield(.reasoning($0)) } },
                                   onUsage: { sink.yield(.usage($0)) }, autoCompact: canCompact,
                                   onPrefill: { sink.yield(.progress($0, $1)) },
                                   onLoad: { sink.yield(.loading) }, onProjectorLoad: { sink.yield(.projector) },
                                   onContext: { sink.yield(.context($0)) },
                                   adapter: request.adapter, compute: request.compute,
                                   onDecode: { sink.yield(.decode($0)) })
        return try await withTaskCancellationHandler {
            do {
                let reply: Reply
                if let profile = request.remote {
                    reply = try await RemoteEngine.generate(profile: profile, messages: messages, tools: tools, options: options, onText: update)
                } else if let model = request.model {
                    reply = try await engine.generate(file: model.localURL, family: model.family, messages: messages, tools: tools,
                                                      thinking: request.thinking, forceTool: false, options: options, onText: update)
                } else { throw NoikosError("Выберите модель.") }
                sink.finish()
                await reader.value
                try Task.checkCancellation()
                // A proposed forecast may be rejected before it has a source.
                if streamText { self[response: row].text = initialText + reply.text }
                self[response: row].status = nil
                return reply
            } catch {
                sink.finish()
                await reader.value
                measurement = measuredContext
                throw error
            }
        } onCancel: { reader.cancel() }
    }

    // Both runtimes report just the incoming suffix, after checking the cache.
    nonisolated static func prefillStatus(done: Int, total: Int, prompt: Int?) -> String {
        if done >= total { return "Готовлю ответ…" }
        let label = (prompt ?? total) > total ? "Дополняю контекст" : "Читаю контекст"
        return "\(label) · \(done) из \(total)"
    }
}
