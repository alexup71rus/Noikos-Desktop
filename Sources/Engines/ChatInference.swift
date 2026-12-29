import Foundation

protocol ChatInference: Actor {
    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions, onText: @escaping @Sendable (String) -> Void) async throws -> Reply
    func unload() async
    func shutdown() async
    func resetConversation() async
}

extension ChatInference {
    func shutdown() async { await unload() }
    func resetConversation() async { await unload() }
}
