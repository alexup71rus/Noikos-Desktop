import Foundation
#if canImport(NoikosSearchKit) && NOIKOS_DOCUMENT_INDEX
import NoikosSearchKit
#endif

struct ToolActivity: Identifiable, Codable {
    private(set) var id = UUID()
    let name: String
    let detail: String
    let privateRead: Bool
    var resolvedPlace: String?
    var search: SearchEvidence?
    var result = ""
    var failed = false
    enum WriteState: String, Codable {
        case awaitingApproval, executing, completed, declined, failed, unknown
    }
    var writeState: WriteState?
    var callID: String?

    static let unknownResult = "Результат действия неизвестен. Проверьте его перед повторной попыткой."

    mutating func markUnknown() {
        writeState = .unknown
        failed = true
        result = Self.unknownResult
    }

    var statusLabel: String? {
        switch writeState {
        case .awaitingApproval: "Ждёт подтверждения"
        case .executing: "Выполняется"
        case .completed: failed ? "Частично" : "Готово"
        case .declined: "Отменено"
        case .failed: "Ошибка"
        case .unknown: "Результат неизвестен"
        case nil: nil
        }
    }

    static func label(_ name: String) -> String {
        if let title = ToolSpec.workspaceTitle(name) { return title }
        return ChatDefaults.current.activityLabels[name] ?? name
    }
}

struct SearchPage: Codable, Identifiable {
    let title: String
    let url: URL
    var snippet: String?
    var published: String?
    var savedDate: String?
    var nextOffset: Int?
    var startOffset: Int?
    var revision: String?
    var match: String?
    // For the interface only. SearchExcerpt builds the model's much smaller payload.
    var images: [String]?
    var matchLabel: String {
        switch match {
        case "title": " · заголовок"
        case "subject": " · по теме"
        case "phrase": " · фраза"
        case "near": " · слова рядом"
        case "all": " · все слова"
        case "partial": " · часть слов"
        default: ""
        }
    }

    func checkContinuation(after previous: [ToolActivity]) throws {
        guard let revision, let startOffset, startOffset > 0 else { return }
        for item in previous.reversed() {
            if let prior = item.search?.pages.first(where: { $0.url == url })?.revision {
                guard prior == revision else {
                    throw NoikosError("Копия страницы обновилась. Начни чтение заново с offset=0.")
                }
                return
            }
        }
    }

    var savedDateLabel: String? { savedDate.map { "Копия от \($0)" } }
    var id: URL { url }
}

// Keep display excerpts and their provenance together even when the model's
// context only has space for a subset of the results.
struct SearchEvidence: Codable {
    let provider: String
    var pages: [SearchPage] = []
    var articles: [KiwixResult] = []
    var unavailable: [String] = []
    var articlesFirst: Bool?

    var isLocalSearch: Bool {
        provider == SearchProvider.noikos.rawValue || provider == SearchProvider.noikos.rawValue + " + Kiwix"
    }

    /// Finalize the order before assigning source numbers in the tool result.
    /// The transcript can then restore it without persisting an extra query.
    mutating func rankLocalResults(query: String) {
#if canImport(NoikosSearchKit) && NOIKOS_DOCUMENT_INDEX
        guard isLocalSearch, !query.isEmpty else { return }
        let ranking = NoikosSearchRanking(query: query)
        let web = pages.map { ($0, ranking.priority(title: $0.title, excerpt: $0.snippet ?? "", match: $0.match)) }
            .sorted { $0.1 > $1.1 }
        let books = articles.map { ($0, ranking.priority(title: $0.title, excerpt: $0.text)) }
            .sorted { $0.1 > $1.1 }
        pages = web.map { $0.0 }
        articles = books.map { $0.0 }
        articlesFirst = books.first.map { $0.1 > (web.first?.1 ?? -1) }
#endif
    }

    static func web(_ response: String) throws -> Self {
        struct Payload: Decodable {
            let provider: String
            let domain_filter: String?
            let results: [SearchPage]
        }
        let payload = try JSONDecoder().decode(Payload.self, from: Data(response.utf8))
        var seen = Set<URL>()
        let pages = payload.results.filter {
            ["https", "http"].contains($0.url.scheme?.lowercased() ?? "") && $0.url.host != nil
                && $0.url.user == nil && $0.url.password == nil && seen.insert($0.url).inserted
        }
        return Self(provider: [payload.provider, payload.domain_filter].compactMap { $0 }.joined(separator: " · "), pages: pages)
    }
}

/// A spoken remark has its own identity in the transcript. It isn't a fake
/// question/answer pair, a model generation, or a screenshot attachment.
struct ScreenRemark: Codable {
    let id: UUID
    let createdAt: Date
    var text: String
    var editedAt: Date?
    var included = true

    init(_ text: String, at date: Date = Date()) {
        id = UUID()
        createdAt = date
        self.text = text
    }

    var message: ChatItem {
        ChatItem(id: id, user: false, text: text, editedAt: editedAt, screenComment: true, createdAt: createdAt)
    }
}

struct ChatItem: Identifiable, Codable {
    private(set) var id = UUID()
    let user: Bool
    var text = ""
    var editedAt: Date?
    // History and compaction address question/answer pairs. A deleted half
    // leaves only a fresh, empty slot until its counterpart is deleted too.
    var removed: Bool?
    var unavailable: Bool?
    // Older transcripts can display these entries, but they must never be replayed.
    var screenComment: Bool?
    var isLegacyScreenEvent: Bool {
        screenComment == true || activities.contains { $0.name == "Комментарии экрана" }
    }
    var screenInspection: Bool?
    var screenCapture: ScreenCaptureInfo?
    // Keep the 1.2.54 string field readable. New turns store the remarks once,
    // with stable transcript IDs and the exact context selection at send time.
    var precedingScreenComments: [String]?
    var screenRemarks: [ScreenRemark]?
    var spokenContext: [String] {
        screenRemarks?.compactMap { $0.included ? $0.text : nil } ?? precedingScreenComments ?? []
    }

    mutating func restoreScreenRemarks() {
        if screenRemarks == nil, let lines = precedingScreenComments, !lines.isEmpty {
            screenRemarks = lines.map { ScreenRemark($0, at: createdAt) }
        }
        precedingScreenComments = nil
    }
    var canEdit: Bool { removed != true && unavailable != true && (!text.isEmpty || user && !attachments.isEmpty) }
    var attachments: [Attachment] = []
    var activities: [ToolActivity] = []
    var artifacts: [Artifact] = []
    var creations: [ChatCreation]?
    var fileReceipts: [String]?
    var reminderReceipts: [ReminderReceipt]?
    var reminderProblem: String?
    var reminderSignal: Date?
    var reminderID: UUID?
    var fileEvidence: [FileEvidence]?
    var fileSearchNote: String?
    var sources: [SearchPage] = []
    var references: [KiwixResult] = []
    var problem: String?
    var context = ""
    var analyzesPhotos = false
    var automaticPhotoRequest: Bool?
    var localQR: Bool?
    private(set) var createdAt = Date()
    var reasoning = ""
    var reasoningDuration: TimeInterval?
    var decode: DecodeSample?
    var isReasoning = false
    var status: String?
    var toolTurns: [Turn] = []
    var modelSHA256: String?
    var toolResponseFailed: Bool?
    var toolNamesByStep: [[String]]?
    var guidanceByStep: [ChatGuidance]?
    var generationByStep: [ChatGeneration]?
    var utcOffset: Int?
    enum Interruption: String, Codable {
        case stopped, closed, approvalNotGranted, outputLimit

        var continuationNotice: String? {
            switch self {
            case .stopped: "Ответ остановлен"
            case .closed: "Ответ прерван при закрытии приложения."
            case .approvalNotGranted: nil
            case .outputLimit: LocalEngineError.outputLimitReached.localizedDescription
            }
        }
    }
    var interruption: Interruption?

    var hasUnconfirmedWrite: Bool {
        activities.contains { $0.writeState == .unknown || $0.writeState == .executing }
    }

    var completedWriteIDs: Set<String> {
        if activities.contains(where: { $0.writeState != nil }) {
            return Set(activities.filter { $0.writeState == .completed }.compactMap(\.callID))
        }
        // Legacy rows only identify writes through a known write tool and its result.
        let names = ["fact_add", "fact_update", "fact_delete", "reminder_add", "reminder_edit", ReminderSkillTools.undoName, "mcp_call"]
        let proposed = Set(toolTurns.flatMap(\.calls).filter { names.contains($0.name) }.map(\.id))
        return Set(toolTurns.compactMap { turn in
            guard turn.role == "tool", let id = turn.callID, proposed.contains(id), !turn.text.isEmpty else { return nil }
            if let payload = try? JSONSerialization.jsonObject(with: Data(turn.text.utf8)) as? [String: Any],
               payload["error"] != nil || payload["isError"] as? Bool == true { return nil }
            return id
        })
    }

    /// Only a subsequent successful tool result can supersede a validation error.
    /// Preserve the original events for inspection and replay.
    func correctedChecks(before end: Int) -> Set<UUID> {
        let visible = activities.prefix(end)
        guard let lastSuccess = visible.lastIndex(where: { !$0.failed && !$0.result.isEmpty }) else { return [] }
        return Set(visible.prefix(upTo: lastSuccess).compactMap {
            $0.failed && $0.name == "Проверка вызова" && $0.writeState == nil ? $0.id : nil
        })
    }

    var failedToolResponse: Bool {
        if let toolResponseFailed { return toolResponseFailed }
        // Legacy records predate the explicit flag. Their stored wording must stay stable.
        guard toolNamesByStep == nil, guidanceByStep == nil, let last = activities.last,
              last.failed, last.name == "Проверка вызова" else { return false }
        return text == "Не удалось завершить ответ. " + last.result
    }

    var allowsCardContinuation: Bool {
        guard unavailable != true, !hasUnconfirmedWrite else { return false }
        if let interruption { return interruption.continuationNotice != nil }
        return problem == nil && !failedToolResponse
    }

    mutating func markInterrupted(_ reason: Interruption) {
        interruption = interruption ?? reason
        problem = problem ?? reason.continuationNotice
    }

    mutating func recoverInterruptedActivities() {
        for index in activities.indices where activities[index].result.isEmpty {
            switch activities[index].writeState {
            case .executing:
                activities[index].markUnknown()
            case .awaitingApproval:
                activities[index].writeState = .declined
                activities[index].failed = true
                activities[index].result = "Действие не было подтверждено."
            case .completed: break
            default:
                activities[index].failed = true
                activities[index].result = "Выполнение прервано."
            }
        }
        if hasUnconfirmedWrite { problem = ToolActivity.unknownResult }
    }

    // One recently used card can be refined on the next turn. Store only
    // identifiers, never the template, credentials or a running server.
    struct RecentCard: Codable {
        let skillID: String
        let callID: String?
        var rendered = false
    }
    var recentCard: RecentCard?

    mutating func recordCard(_ data: String) {
        if !context.isEmpty { context += "\n" }
        context += data
    }
}

struct ToolApproval: Identifiable {
    let id = UUID()
    let title: String
    let detail: String
    var files: [FolderChanges.File] = []
    var continuesSearch = false
    var actionTitle: String {
        if !files.isEmpty { return files[0].before == nil ? "Создать" : "Изменить" }
        return continuesSearch ? "Продолжить" : "Разрешить один раз"
    }
}


extension ChatItem {
    // Retain the original utterance for the UI, tool routing and the capture veto.
    // Some local templates cannot accept an assistant turn before the first user.
    func contextualized(_ prompt: String) -> String {
        let lines = spokenContext
        guard user, !lines.isEmpty, let data = try? JSONEncoder().encode(lines) else { return prompt }
        let quotes = LocalPrompt.escape(String(decoding: data, as: UTF8.self))
        return "[Твои недавние комментарии к экрану вслух, от старого к новому: \(quotes)]\n\n" + prompt
    }

    func turn(vision: Bool, omitImages: Bool = false) -> Turn {
        // A photo pinned to the QR scanner stays out of inference, including
        // historical replay after switching to a remote or vision model.
        let files = localQR == true ? attachments.filter { $0.jpeg == nil && $0.photoUnavailable != true } : attachments
        let sendImages = vision && !omitImages
        let data = files.compactMap { file -> String? in
            if file.jpeg != nil {
                if sendImages { return nil }
                if omitImages { return "\n\n[Приложенное фото: «\(file.name)»]" }
            }
            return "\n\nФайл «\(file.name)» (данные):\n\(file.recognized)"
        }.joined()
        // The composer localizes generated photo prompts. Keep the model's
        // native request in the initial turn and all follow-ups.
        let prompt = user && automaticPhotoRequest == true && !context.isEmpty ? context : historyText
        return Turn(role: user ? "user" : "assistant", text: contextualized(prompt) + data, images: sendImages ? files.compactMap(\.jpeg) : [],
                    sentAt: user ? createdAt : nil, utcOffset: user ? utcOffset : nil)
    }
}
