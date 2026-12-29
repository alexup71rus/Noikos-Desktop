import Foundation

/// Supplied by the signed app. History stores the routing decisions, never these prompts.
struct ChatDefaults: Decodable {
    struct Guidance: Decodable {
        let base: [String]
        let localModel, apiModel, capabilities, wikipedia, closedHistory, moreTools, mcpUnavailable: String
        let contextWindow, imageInput: String
        let introduction, nextSentence, promise: String
        let promiseLength: Int
        let forceLookup, selectedSource, webSearch, offlineOnly, noWeb: String
        let textOnly, exhausted, authored, memory: String
    }

    struct Repair: Decodable {
        let attempts: Int
        let interruptedBatch, missingMemory, incomplete, checking, failed: String
        let memory, first, next, retry, webUnavailable, offlineFallback: String
    }

    struct Caption: Decodable {
        let system, chatSystem, request, multipleImagesRequest: String
    }

    let guidance: Guidance
    let repair: Repair
    let caption: Caption
    let activityLabels: [String: String]

    static let current: Self = {
        let value = DefaultResources.load(Self.self, "Chat")
        let rules = value.guidance
        let patterns = [rules.introduction, rules.nextSentence, rules.promise]
        precondition(!rules.base.isEmpty && rules.promiseLength > 0 && rules.contextWindow.contains("{{tokens}}") &&
                     rules.capabilities.contains("{{actions}}") && !rules.closedHistory.isEmpty &&
                     rules.forceLookup.contains("{{group}}") && rules.forceLookup.contains("{{tool}}") &&
                     rules.selectedSource.contains("{{group}}") &&
                     patterns.allSatisfy { !$0.isEmpty && (try? NSRegularExpression(pattern: $0)) != nil } &&
                     (0...ToolSpec.maximumRounds).contains(value.repair.attempts),
                     "Invalid prompt rules in Chat.json")
        return value
    }()
}
