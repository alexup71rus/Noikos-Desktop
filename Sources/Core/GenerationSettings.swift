import Foundation
import CryptoKit

struct HistoryDefaults: Decodable {
    static let current: Self = {
        let value = DefaultResources.load(Self.self, "History")
        precondition((1..<100).contains(value.thresholdPercent) && value.reservedReplyTokens > 0 &&
                     value.keepRecentPairs > 0 && value.summaryTokenLimit > 0 && !value.instructions.isEmpty)
        return value
    }()

    let thresholdPercent, reservedReplyTokens, keepRecentPairs, summaryTokenLimit: Int
    let instructions: [String]
    let input, context, requestExcerpts: String
}

/// Chat, the local HTTP server and llama.cpp must enforce the same limits.
/// Existing chats store the chosen token count, not the index of a preset.
enum ContextWindow {
    private struct Configuration: Decodable {
        let windows: [Int]
        let previousWindows: [Int]
        let defaultWindow: Int
        let fallbackWindow: Int
    }

    private static let configuration: Configuration = {
        let value = DefaultResources.load(Configuration.self, "Generation")
        precondition(value.windows == Array(Set(value.windows)).sorted() &&
                     (value.windows + value.previousWindows).allSatisfy { (512...Int(Int32.max)).contains($0) } &&
                     value.windows.contains(value.defaultWindow) && value.windows.contains(value.fallbackWindow),
                     "Invalid context windows in Generation.json")
        return value
    }()

    static var presets: [Int] { configuration.windows }
    static var minimum: Int { presets[0] }
    static var maximum: Int { presets[presets.count - 1] }
    static var initial: Int { configuration.defaultWindow }
    // Requests outside the chat without explicit settings keep their smaller budget.
    static var fallback: Int { configuration.fallbackWindow }

    static func canRestore(_ value: Int) -> Bool {
        presets.contains(value) || (value <= maximum && configuration.previousWindows.contains(value))
    }

    static func limit(_ requested: Int, maximum modelLimit: Int?) -> Int {
        // Keep a saved smaller window until the user picks a new one.
        let chosen = configuration.previousWindows.contains(requested) ? requested : max(requested, minimum)
        return min(chosen, maximum, modelLimit ?? maximum)
    }
}

struct GenerationSettings: Codable, Equatable, Sendable {
    static let windows = ContextWindow.presets
    var contextLimit = ContextWindow.initial
    var autoCompact = true
    var temperature: Float?
    var thinking = false
    var effort = RemoteProfile.Reasoning.automatic

    func effectiveLimit(_ model: ModelCapabilities) -> Int {
        ContextWindow.limit(contextLimit, maximum: model.maxContext)
    }

    func windowChoices(for model: ModelCapabilities) -> [Int] {
        // Multiple presets can resolve to the same native limit. Keep a single
        // row with its actual size, retaining the current selection as its tag.
        var choices = [Int: Int]()
        for requested in Self.windows.reversed() {
            choices[ContextWindow.limit(requested, maximum: model.maxContext)] = requested
        }
        choices[effectiveLimit(model)] = contextLimit
        return choices.values.sorted()
    }

    static func key(fileID: String, remote: RemoteProfile?) -> String {
        let identity = remote.map { profile in
            let model = profile.base + "\n" + profile.model
            guard profile.usesLegacyGenerationSettings != true, let id = profile.providerID else { return model }
            return id.uuidString + "\n" + model
        } ?? fileID
        return "generation." + SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func load(_ key: String, remote: RemoteProfile?, defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: key), var value = try? JSONDecoder().decode(Self.self, from: data) else {
            return Self(thinking: remote == nil && defaults.bool(forKey: "thinking"), effort: remote?.reasoning ?? .automatic)
        }
        if !ContextWindow.canRestore(value.contextLimit) { value.contextLimit = ContextWindow.initial }
        if let remote, !remote.reasoningLevels.contains(value.effort) { value.effort = .automatic }
        if let temperature = value.temperature, !(0...2).contains(temperature) { value.temperature = nil }
        return value
    }

    func save(_ key: String, defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: key) }
    }
}

// A per-request snapshot. Settings may be edited while generation is running.
struct GenerationRequest {
    let model: ModelFile?
    var remote: RemoteProfile?
    let settings: GenerationSettings
    let capabilities: ModelCapabilities
    let chatMode: LocalOptions.ChatMode
    var adapter: LocalAdapter? = nil
    var compute = DesktopCompute()

    var limit: Int { settings.effectiveLimit(capabilities) }
    var thinking: Bool {
        capabilities.thinking == .always || (capabilities.thinking == .toggle && settings.thinking)
    }
    var projector: URL? { capabilities.vision ? model?.projectorURL : nil }
}
