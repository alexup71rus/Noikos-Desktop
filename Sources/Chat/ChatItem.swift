import Foundation

struct ToolActivity: Identifiable, Codable {
    private(set) var id = UUID()
    let name: String
    let detail: String
    let privateRead: Bool
    var resolvedPlace: String?
    var search: SearchEvidence?
    var result = ""
    var failed = false

    static func label(_ name: String) -> String {
        ChatDefaults.current.activityLabels[name] ?? name
    }
}

struct SearchPage: Codable, Identifiable {
    let title: String
    let url: URL
    var snippet: String?
    var published: String?
    var id: URL { url }
}

// Keep display excerpts and their provenance together even when the model's
// context only has space for a subset of the results.
struct SearchEvidence: Codable {
    let provider: String
    var pages: [SearchPage] = []
    var articles: [KiwixResult] = []
    var unavailable: [String] = []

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

struct ChatItem: Identifiable, Codable {
    private(set) var id = UUID()
    let user: Bool
    var text = ""
    var editedAt: Date?
    // History and compaction address question/answer pairs. A deleted half
    // leaves only a fresh, empty slot until its counterpart is deleted too.
    var removed: Bool?
    // Older transcripts can display these entries, but they must never be replayed.
    var screenComment: Bool?
    var isLegacyScreenEvent: Bool {
        screenComment == true || activities.contains { $0.name == "Комментарии экрана" }
    }
    var screenInspection: Bool?
    var screenCapture: ScreenCaptureInfo?
    var canEdit: Bool { removed != true && (!text.isEmpty || user && !attachments.isEmpty) }
    var attachments: [Attachment] = []
    var activities: [ToolActivity] = []
    var artifacts: [Artifact] = []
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
        case stopped, closed, approvalNotGranted

        var continuationNotice: String? {
            switch self {
            case .stopped: "Ответ остановлен"
            case .closed: "Ответ прерван при закрытии приложения."
            case .approvalNotGranted: nil
            }
        }
    }
    var interruption: Interruption?

    var failedToolResponse: Bool {
        if let toolResponseFailed { return toolResponseFailed }
        // Legacy records predate the explicit flag. Their stored wording must stay stable.
        guard toolNamesByStep == nil, guidanceByStep == nil, let last = activities.last,
              last.failed, last.name == "Проверка вызова" else { return false }
        return text == "Не удалось завершить ответ. " + last.result
    }

    var allowsCardContinuation: Bool {
        if let interruption { return interruption.continuationNotice != nil }
        return problem == nil && !failedToolResponse
    }

    mutating func markInterrupted(_ reason: Interruption) {
        interruption = interruption ?? reason
        problem = problem ?? reason.continuationNotice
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
}


extension ChatItem {
    func turn(vision: Bool, omitImages: Bool = false) -> Turn {
        // A photo pinned to the QR scanner stays out of inference, including
        // historical replay after switching to a remote or vision model.
        let files = localQR == true ? attachments.filter { $0.jpeg == nil } : attachments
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
        let prompt = user && automaticPhotoRequest == true && !context.isEmpty ? context : text
        return Turn(role: user ? "user" : "assistant", text: prompt + data, images: sendImages ? files.compactMap(\.jpeg) : [],
                    sentAt: user ? createdAt : nil, utcOffset: user ? utcOffset : nil)
    }
}
