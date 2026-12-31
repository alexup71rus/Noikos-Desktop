import CryptoKit
import Foundation

struct Artifact: Identifiable, Codable {
    private(set) var id = UUID()
    let title: String
    let height: Double
    let html: String
    var qr: QRSeed?
    var initialResult: String?

    // The transcript keeps its original HTML. When displaying a known built-in
    // diagram, reuse the original data and swap only the canvas implementation.
    var presentationHTML: String {
        guard html.contains("id=\"diagram\""), !html.contains("name=\"noikos-diagram\""),
              let start = html.range(of: "</script>\n<style>")?.lowerBound,
              let end = html.range(of: "\n</body></html>", options: .backwards)?.lowerBound else { return html }
        let begin = html.index(start, offsetBy: "</script>\n".count)
        guard begin < end else { return html }
        let hash = SHA256.hash(data: Data(html[begin..<end].utf8)).map { String(format: "%02x", $0) }.joined()
        guard ["a98b0ff257752a82d3ef0715961c436dec3542cfa9a85140470676756542512c",
               "bcdc40bff00b6d1395d40a23ab03844a4cf9fb7f46ed6ce87b2a9bea1f998f1b"].contains(hash),
              let url = Bundle.main.url(forResource: "card", withExtension: "html", subdirectory: "Bundled/diagram"),
              let current = try? String(contentsOf: url, encoding: .utf8) else { return html }
        return String(html[..<begin]) + current + String(html[end...])
    }
}

struct QRSeed: Codable {
    enum Kind: String, Codable, CaseIterable { case url, text, wifi, contact, scan }
    let kind: Kind
    let value: String
}

enum BuiltInSkillCard: String {
    case qr, randomizer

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
    let template: String?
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
    func render(_ arguments: [String: Any]) throws -> Artifact {
        try checkRenderAvailability()
        guard let tool else {
            throw NoikosError("У навыка «\(title)» нет карточки.")
        }
        try SkillSchema.validate(arguments, against: tool.schema)
        let builtInCard = self.builtInCard
        if builtInCard == .qr, template == nil {
            let seed = QRSeed(kind: QRSeed.Kind(rawValue: arguments["kind"] as? String ?? "") ?? .url,
                              value: arguments["value"] as? String ?? "")
            return Artifact(title: title, height: height, html: "", qr: seed)
        }
        guard let template else { throw NoikosError("Шаблон карточки недоступен.") }
        guard JSONSerialization.isValidJSONObject(arguments) else {
            throw NoikosError("Данные карточки должны быть в формате JSON.")
        }
        var payload = arguments
        var initialResult: String?
        if builtInCard == .randomizer {
            initialResult = try RandomSelection.prepare(&payload)
        }
        let data = try JSONSerialization.data(withJSONObject: payload)
        guard data.count <= 256 * 1024 else {
            throw NoikosError("Слишком много данных для карточки.")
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
