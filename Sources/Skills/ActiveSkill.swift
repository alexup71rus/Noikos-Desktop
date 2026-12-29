import Foundation

struct Artifact: Identifiable, Codable {
    private(set) var id = UUID()
    let title: String
    let height: Double
    let html: String
    var qr: QRSeed?
    var initialResult: String?
}

struct QRSeed: Codable {
    enum Kind: String, Codable, CaseIterable { case url, text, wifi, contact, scan }
    let kind: Kind
    let value: String
}

enum BuiltInSkillCard: String {
    case qr, randomizer, quiz

    init?(skillID: String, toolName: String) {
        guard let card = Self(rawValue: skillID), toolName == "render_" + card.rawValue else { return nil }
        self = card
    }
}

struct ActiveSkill {
    let id: String
    let instructions: String
    let isAuthored: Bool
    let source: ToolGroup?
    let servers: [SkillServer]
    let tool: ToolSpec?
    let instant: Bool
    let cardSkillID: String?
    var tools: [SkillTool]
    var uses: [String]
    private let checkRenderAvailability: @MainActor () throws -> Void
    private let title: String
    private let cardTitle: String?
    private let template: String?
    private let height: Double

    init(
        id: String, instructions: String, isAuthored: Bool, source: ToolGroup?, servers: [SkillServer],
        tool: ToolSpec?, instant: Bool, cardSkillID: String?, tools: [SkillTool] = [], uses: [String] = [],
        checkRenderAvailability: @escaping @MainActor () throws -> Void,
        title: String, cardTitle: String?, template: String?, height: Double
    ) {
        self.id = id
        self.instructions = instructions
        self.isAuthored = isAuthored
        self.source = source
        self.servers = servers
        self.tool = tool
        self.instant = instant
        self.cardSkillID = cardSkillID
        self.tools = tools
        self.uses = uses
        self.checkRenderAvailability = checkRenderAvailability
        self.title = title
        self.cardTitle = cardTitle
        self.template = template
        self.height = height
    }

    var builtInCard: BuiltInSkillCard? {
        tool.flatMap { BuiltInSkillCard(skillID: cardSkillID ?? id, toolName: $0.name) }
    }

    var renderer: ToolSpec? {
        tools.contains(where: { $0.render == "self" }) ? nil : tool
    }

    // Keep multi-tool procedures and authored workflows in the system turn.
    // For a standalone card the instructions describe just one function.
    var scopesInstructionsToRenderer: Bool {
        !isAuthored && !instant && servers.isEmpty && tools.isEmpty && uses.isEmpty && renderer != nil &&
            instructions.utf8.count <= 2048
    }

    @MainActor
    func render(_ arguments: [String: Any], quiz: QuizDeck? = nil) throws -> Artifact {
        try checkRenderAvailability()
        guard let tool else {
            throw SuperGemError("У навыка «\(title)» нет карточки.")
        }
        try SkillSchema.validate(arguments, against: tool.schema)
        let builtInCard = self.builtInCard
        if builtInCard == .qr, template == nil {
            let seed = QRSeed(kind: QRSeed.Kind(rawValue: arguments["kind"] as? String ?? "") ?? .url,
                              value: arguments["value"] as? String ?? "")
            return Artifact(title: title, height: height, html: "", qr: seed)
        }
        guard let template else { throw SuperGemError("Шаблон карточки недоступен.") }
        guard JSONSerialization.isValidJSONObject(arguments) else {
            throw SuperGemError("Данные карточки должны быть в формате JSON.")
        }
        var payload = arguments
        var initialResult: String?
        if builtInCard == .randomizer,
           arguments["mode"] as? String == "dice" || (arguments["mode"] == nil && arguments["sides"] != nil) {
            // Only dice have sides. A count alone is also valid for draws and teams.
            payload["mode"] = "dice"
            let count = arguments["count"] as? Int ?? 2
            let sides = arguments["sides"] as? Int ?? 6
            guard (1...12).contains(count), (2...1000).contains(sides) else {
                throw SuperGemError("Допустимо от 1 до 12 кубиков с числом граней от 2 до 1000.")
            }
            // The original throw is reproducible when the chat is reopened.
            // Further throws happen locally in the card.
            let roll = (0..<count).map { _ in Int.random(in: 1...sides) }
            payload["initialRoll"] = roll
            initialResult = "Первый бросок: " + roll.map(String.init).joined(separator: ", ") +
                ". Сумма: " + String(roll.reduce(0, +)) + ". Повторный бросок доступен в карточке."
        }
        if builtInCard == .quiz {
            // Only archive excerpts read on this device can supply Kiwix attribution.
            payload["kiwixQuestions"] = quiz?.questions.map(\.payload) ?? []
            payload["kiwixNotice"] = quiz?.notice
        }
        let data = try JSONSerialization.data(withJSONObject: payload)
        guard data.count <= 256 * 1024 else {
            throw SuperGemError("Слишком много данных для карточки.")
        }

        // Base64 keeps untrusted JSON out of HTML parsing and JavaScript syntax.
        let html = """
        <!doctype html>
        <html lang="ru"><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; connect-src 'none'; form-action 'none'; base-uri 'none'; frame-src 'none'; object-src 'none'">
        <meta http-equiv="x-dns-prefetch-control" content="off">
        <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
        <meta name="color-scheme" content="light dark">
        </head><body>
        <script id="artifact-data" type="application/octet-stream">\(data.base64EncodedString())</script>
        <script>
        Object.defineProperty(window, 'artifactData', { value: JSON.parse(
          new TextDecoder().decode(Uint8Array.from(atob(document.getElementById('artifact-data').textContent), c => c.charCodeAt(0)))
        ) });
        </script>
        \(template)
        </body></html>
        """
        return Artifact(title: cardTitle ?? title, height: height, html: html, initialResult: initialResult)
    }
}
