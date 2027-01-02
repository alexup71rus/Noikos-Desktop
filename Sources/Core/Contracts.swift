import Foundation

struct NoikosError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct Turn: Codable {
    let role: String
    var text: String
    var calls: [ToolCall] = []
    var callID: String? = nil
    var images: [Data] = []
    var reasoning: String = ""
    var sentAt: Date?
    var utcOffset: Int?
    // Names exposed by a successful local loader. Never infer these from
    // tool output. The current allowlist supplies the actual definitions.
    var introducedTools: [String]?
    // Opaque Responses items live only between tool calls within one answer.
    var responseItems: [Data]?

    // Rebuild labels from the retained turns, so an appended message doesn't
    // change the cached prefix and a shortened history gets its own first date.
    static func withTimeContext(_ conversation: [Turn], preciseForLatest: Bool, keepRequestTimes: Bool = false) -> [Turn] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let day = DateFormatter()
        day.locale = Locale(identifier: "ru_RU")
        day.calendar = calendar
        day.timeZone = calendar.timeZone
        day.dateFormat = "d MMMM yyyy"

        let reminder = preciseForLatest ? conversation.lastIndex { $0.role == "user" } : nil
        var previous: String?
        var result = conversation
        for (index, turn) in conversation.enumerated() {
            guard turn.role == "user", let date = turn.sentAt else { continue }
            let zone = turn.utcOffset.flatMap { TimeZone(secondsFromGMT: $0) } ?? .current
            if calendar.timeZone != zone { calendar.timeZone = zone; day.timeZone = zone }
            let label: String
            // In the local GGUF chat a previous timestamp must not turn into
            // a day label when a follow-up is appended. Keep exactly the stamp
            // the model originally saw while the same clock tools are enabled.
            if index == reminder || (keepRequestTimes && preciseForLatest) {
                // A relative reminder needs the request time and UTC offset.
                let clock = ISO8601DateFormatter()
                clock.timeZone = calendar.timeZone
                label = clock.string(from: date)
            } else {
                let period = switch calendar.component(.hour, from: date) {
                case 6..<12: "утро"
                case 12..<18: "день"
                case 18..<24: "вечер"
                default: "ночь"
                }
                label = "\(day.string(from: date)), \(period)"
            }
            guard label != previous else { continue }
            result[index].text = "[\(label)]\n" + turn.text
            previous = label
        }
        return result
    }

    private enum CodingKeys: String, CodingKey {
        case role, text, calls, callID, images, reasoning, sentAt, utcOffset, introducedTools
    }
}

struct Reply {
    let text: String
    var calls: [ToolCall] = []
    var reasoning: String = ""
    var responseItems: [Data]?
}

enum ToolGroup: String, CaseIterable, Codable, Sendable {
    case kiwix = "Kiwix", files = "Документы", facts = "Память", web = "Веб-поиск"
    case mcp = "MCP"

    var toolNames: [String] {
        switch self {
        case .kiwix: ["kiwix_search"]
        case .web: ["web_search", "web_read"]
        case .files: ["library_list", "library_read", "library_search"]
        case .facts: ["fact_search", "fact_add", "fact_update", "fact_delete"]
        case .mcp: ["mcp_list", "mcp_call"]
        }
    }

    func includes(_ tool: ToolSpec) -> Bool { toolNames.contains(tool.name) }
}

struct ToolSpec {
    static let activationName = "activate_skill"
    // A folder or a draft can appear midway through a conversation. Reserve
    // these names even while the corresponding capabilities are unavailable.
    static let workspaceActions: Set<String> = [
        "write_files", "edit_file", "create_chat_creation", "read_chat_creation", "edit_chat_creation"
    ]
    static let loaderName = "load_tools"

    let name: String
    let summary: String
    let schema: [String: Any]
    var needsMessageTimes = false
    // A hint for local prefix caching only. Never sent to a provider.
    var isTemporary = false
}

/// Tracks validated calls across all model rounds in one user answer.
struct ToolCallBudget {
    private static let automaticUsesPerTool = 4
    private static let automaticCallsBeforeCheck = 12
    private var usesByName: [String: Int] = [:]
    private var unattendedCalls = 0

    mutating func record(_ name: String) -> String? {
        let uses = usesByName[name, default: 0] + 1
        usesByName[name] = uses
        unattendedCalls += 1
        if uses > Self.automaticUsesPerTool {
            return "Уже было четыре таких действия. Продолжить?"
        }
        if unattendedCalls > Self.automaticCallsBeforeCheck {
            return "Уже выполнено \(unattendedCalls - 1) действий. Продолжить?"
        }
        return nil
    }

    mutating func recordApproval(for name: String) {
        unattendedCalls = 0
        // Resume this lookup in batches. Other tools keep their own counters.
        usesByName[name] = 0
    }
}

struct ToolCall {
    var id: String = UUID().uuidString
    let name: String
    let arguments: [String: Any]

    /// Use the actual search terms for repeat checks. Unknown or sensitive
    /// actions still show all the arguments, including their destination.
    func approvalDetail(fallback: String) -> String {
        switch name {
        case "fact_search", "kiwix_search", "library_search", "library_read", "library_list", "web_search":
            let terms = ["query", "path", "url"].compactMap { arguments[$0] as? String }.filter { !$0.isEmpty }
            return terms.isEmpty ? fallback : terms.joined(separator: "\n")
        default: return fallback
        }
    }
}

extension ToolCall: Codable {
    private enum CodingKeys: String, CodingKey { case id, name, arguments }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id)
        name = try fields.decode(String.self, forKey: .name)
        let data = try fields.decode(Data.self, forKey: .arguments)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DecodingError.dataCorruptedError(forKey: .arguments, in: fields, debugDescription: "Expected a JSON object")
        }
        arguments = object
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(id, forKey: .id)
        try fields.encode(name, forKey: .name)
        try fields.encode(JSONSerialization.data(withJSONObject: arguments), forKey: .arguments)
    }
}

struct SkillServer: Hashable {
    let name: String
    let url: URL
    var displayEndpoint: String {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let query = parts?.query != nil
        parts?.query = nil
        return (parts?.string ?? url.host ?? name) + (query ? " (с параметрами URL)" : "")
    }
}

enum ThinkingSupport: String, Codable, Sendable {
    case none, toggle, always, effort
}

struct ModelCapabilities: Codable, Equatable, Sendable {
    var thinking: ThinkingSupport = .none
    var maxContext: Int? = nil
    var vision = false
    var details = ""
    var defaultTemperature: Float? = nil
    var hasExperts = false
    var templateTools: Bool? = nil

    func supportsTools(for family: ModelFamily) -> Bool {
        family == .template ? templateTools == true : family.supportsTools
    }
}

struct LocalAdapter: Sendable, Equatable {
    let url: URL
    let scale: Float
    var expectedSHA256: String? = nil
}

/// Token intervals after first sampling. Combine elapsed time, not per-round averages.
struct DecodeSample: Codable, Equatable, Sendable {
    let tokens: Int
    let seconds: Double

    var rate: Double? {
        guard tokens > 0, seconds > 0 else { return nil }
        let result = Double(tokens) / seconds
        return result.isFinite ? result : nil
    }

    func adding(_ round: Self) -> Self {
        Self(tokens: tokens + round.tokens, seconds: seconds + round.seconds)
    }
}

struct LocalOptions: Sendable {
    var contextLimit = ContextWindow.fallback
    // Auxiliary requests share weights but never overwrite the conversation.
    enum ContextUse: Sendable { case chat, decision, oneShot }
    var contextUse: ContextUse = .chat
    // Only the desktop conversation alternates between these two prompts.
    // API clients and auxiliary inference do not participate in switching.
    enum ChatMode: Sendable { case text, voice }
    var chatMode: ChatMode?
    var temperature: Float? = nil
    var projector: URL? = nil
    // Captured JPEGs already have a bounded profile. Ordinary attachments keep their own limit.
    var imagePixelLimit = 1280
    // Only one-shot screen observations can adapt to the measured image cost.
    var screenHistory: ScreenDialogueHistory?
    var onReasoning: @Sendable (String) -> Void = { _ in }
    var onUsage: @Sendable (Int) -> Void = { _ in }
    var onOutputTokens: @Sendable (Int) -> Void = { _ in }
    var autoCompact = false
    var maxOutputTokens: Int? = nil
    var onPrefill: @Sendable (Int, Int) -> Void = { _, _ in }
    var onLoad: @Sendable () -> Void = {}
    var onProjectorLoad: @Sendable () -> Void = {}
    var onContext: @Sendable (ContextUsage) -> Void = { _ in }
    var adapter: LocalAdapter? = nil
    var compute = DesktopCompute()
    var onDecode: @Sendable (DecodeSample) -> Void = { _ in }
    // Work between requests must not reload weights released manually or on idle.
    var residentOnly = false
}

struct ContextUsage: Sendable {
    let tokens: Int
    let limit: Int

    static func reserve(in limit: Int) -> Int { min(HistoryDefaults.current.reservedReplyTokens, limit / 4) }
    var hardInputLimit: Int { limit - Self.reserve(in: limit) }
    var softInputLimit: Int { limit * HistoryDefaults.current.thresholdPercent / 100 }
    var reachedCompactionThreshold: Bool { tokens >= softInputLimit }
}
