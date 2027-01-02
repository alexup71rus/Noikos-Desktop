import Foundation
import CryptoKit

import Combine

// Retained as compatibility constants for Shared/ChatReplay.swift and collision checks.
enum ChatToolCatalog {
    static let toolName = ToolSpec.loaderName
    static let categoryArgument = "category"
}

enum CoreToolSpecs {
    static func savedWebRead(allowFresh: Bool) -> ToolSpec {
        let options = ["section", "offset"] + (allowFresh ? ["fresh"] : [])
        let summary = "Читать сохранённую страницу. В url передай ссылку текущего запроса или page-ID из поиска. section — нужный раздел, offset — значение next_offset для продолжения."
        let fresh = " Если копии недостаточно, fresh=true запросит разрешение на загрузку оригинала."
        return .object("web_read", summary + (allowFresh ? fresh : ""), ["url"],
                       optional: options, typed: ["offset": "integer", "fresh": "boolean"])
    }

    static let webRead = ToolSpec.object("web_read",
        "Прочитать текст страницы по HTTPS-ссылке из сообщения или результатов web_search.", ["url"])

    static func webSearch(hasSearchProvider: Bool) -> ToolSpec {
        let scope = hasSearchProvider ? "Поиск по интернету" : "Поиск по Википедии"
        return .object("web_search", "\(scope): ссылки и выдержки по ключевым словам.", ["query"])
    }

    static let facts: [ToolSpec] = [
        .object("fact_search", "Найти личные факты в памяти (пустой запрос — все).", optional: ["query"]),
        .object("fact_add", "Сохранить личный факт по просьбе пользователя.", ["text"]),
        .object("fact_update", "Обновить факт по ID.", ["id", "text"]),
        .object("fact_delete", "Удалить факт по ID.", ["id"])
    ]

    static let kiwix = ToolSpec.object("kiwix_search",
        "Поиск в офлайн-энциклопедии Kiwix по названию статьи.",
        ["query"], optional: ["section"])

    static let files: [ToolSpec] = [
        .object("library_list", "Без path — подключённые файлы и папки, с path из списка — содержимое папки.",
                optional: ["path", "offset"], typed: ["offset": "integer"]),
        .object("library_read", "Файл по path из списка или поиска. Продолжение с next_offset." + ReadOnlyLibrary.photoHint,
                ["path"], optional: ["offset"], typed: ["offset": "integer"]),
        .object("library_search", "Поиск по имени и тексту в подключённых источниках. Продолжение с next_cursor.",
                ["query"], optional: ["path", "cursor"])
    ]

    static func mcp(serverNames: [String]) -> [ToolSpec] {
        let server: [String: Any] = ["type": "string", "enum": serverNames]
        let discovery = ToolSpec(name: "mcp_list",
            summary: "Открыть доступные инструменты MCP. Фильтр по имени или описанию в query. Следующая страница — offset из next_offset.",
            schema: ["type": "object", "properties": ["server": server, "query": ["type": "string"],
                                                      "offset": ["type": "integer", "minimum": 0]],
                     "required": ["server"], "additionalProperties": false])
        return [
            discovery,
            .object("mcp_call", "Вызвать инструмент MCP после mcp_list.", ["server", "tool", "arguments"],
                    typed: ["arguments": "object"])
        ]
    }
}

struct PersonalFact: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var text: String
}

extension DocumentSource {
    var chatAccessID: String {
        guard let bookmark else { return "local" }
        return SHA256.hash(data: bookmark).map { String(format: "%02x", $0) }.joined()
    }
}

@MainActor
final class ToolHub: ObservableObject {
    struct WebUnavailable: LocalizedError {
        let errorDescription: String?
    }

    struct ChatPreferences: Codable {
        let webEnabled: Bool
        let factsEnabled: Bool
        let libraryEnabled: Bool
        let kiwixEnabled: Bool
        let mcpEnabled: Bool
        let searchProvider: SearchProvider
        let preferRussianDomains: Bool
        let noikosAllowsFreshRead: Bool
        let manualMCPRoutes: [String: UUID]
        let kiwixArchives: Set<UUID>
        let documentSources: [String: String]
    }

    var chatPreferences: ChatPreferences {
        .init(webEnabled: webEnabled, factsEnabled: factsEnabled, libraryEnabled: libraryEnabled,
              kiwixEnabled: kiwixEnabled, mcpEnabled: mcpEnabled, searchProvider: webSearchProvider,
              preferRussianDomains: preferRussianSearchDomains, noikosAllowsFreshRead: noikosAllowsFreshRead,
              manualMCPRoutes: Dictionary(mcp.enabledNames.compactMap { name in
                  mcp.approvalIdentity(server: name).map { (name, $0) }
              }, uniquingKeysWith: { first, _ in first }),
              kiwixArchives: Set(kiwix.archives.filter(\.enabled).map(\.id)),
              documentSources: Dictionary(documents.sources.filter(\.enabled).map { ($0.id, $0.chatAccessID) },
                                          uniquingKeysWith: { first, _ in first }))
    }

    func hasArchives(in preferences: ChatPreferences) -> Bool {
        preferences.kiwixEnabled && kiwix.archives.contains { $0.enabled && preferences.kiwixArchives.contains($0.id) }
    }

    private func hasDocuments(in preferences: ChatPreferences) -> Bool {
        preferences.libraryEnabled && documents.sources.contains {
            $0.enabled && preferences.documentSources[$0.id] == $0.chatAccessID
        }
    }

    typealias WebSearch = @MainActor (_ query: String, _ provider: SearchProvider, _ preferRussianDomains: Bool) async throws -> String
    typealias SkillMCPCall = @MainActor (_ url: URL, _ token: String?, _ tool: String, _ arguments: [String: Any]) async throws -> String
    typealias WebRead = @Sendable (URL) async throws -> WebArticle
    let searchDatabase: URL
    private let webRead: WebRead
    private let webSearch: WebSearch
    let skillMCPCall: SkillMCPCall
    static let factLimit = 100
    @Published private(set) var facts: [PersonalFact]
    let mcp: MCPManager
    var discovered = [String: [MCPCommand]]()
    private(set) var permissionRevision = UUID()

    private func revokePendingMCP() {
        permissionRevision = UUID()
        discovered.removeAll()
    }
    @Published private(set) var registeredSkillServers: [SkillServer] = []
    @Published private(set) var skillServers: [SkillServer] = []
    private(set) var genericSkillServers: Set<SkillServer> = []
    @Published private(set) var approvedSkillURLs: Set<String>
    let nativeSkills: NativeSkillTools
    var reminders: ReminderStore { nativeSkills.reminders.store }
    let documents: DocumentSources
    let kiwix: KiwixStore
    @Published var kiwixEnabled: Bool { didSet { defaults.set(kiwixEnabled, forKey: "tools.kiwix.enabled") } }
    @Published private(set) var hasLangSearchKey: Bool
    @Published private(set) var hasBraveKey: Bool
    @Published var preferRussianSearchDomains: Bool {
        didSet { defaults.set(preferRussianSearchDomains, forKey: "tools.web.preferRussianDomains") }
    }
    @Published var noikosAllowsFreshRead: Bool {
        didSet { defaults.set(noikosAllowsFreshRead, forKey: "tools.web.noikosAllowsFreshRead") }
    }

    @Published var webEnabled: Bool { didSet { defaults.set(webEnabled, forKey: "tools.web") } }
    @Published var factsEnabled: Bool { didSet { defaults.set(factsEnabled, forKey: "tools.facts.enabled") } }
    @Published var libraryEnabled: Bool { didSet { defaults.set(libraryEnabled, forKey: "tools.library.enabled") } }
    @Published var mcpEnabled: Bool {
        didSet {
            if oldValue != mcpEnabled { revokePendingMCP() }
            defaults.set(mcpEnabled, forKey: "tools.mcp.enabled")
        }
    }

    let defaults: UserDefaults

    var searchProviders: [SearchProvider] {
        var available: [SearchProvider] = []
#if canImport(NoikosSearchKit)
        available.append(.noikos)
#else
        // Never silently send a previously local query to an online service.
        if searchPreference == .noikos { available.append(.noikos) }
#endif
        return available + [.duckDuckGo, .wikipedia, .langSearch, .brave]
    }

    func needsSearchKey(_ provider: SearchProvider) -> Bool {
        switch provider {
        case .langSearch: !hasLangSearchKey
        case .brave: !hasBraveKey
        case .duckDuckGo, .wikipedia, .noikos: false
        }
    }

    @Published private var searchPreference: SearchProvider?
    var webSearchProvider: SearchProvider {
        get {
            if let searchPreference { return searchPreference }
            if hasLangSearchKey { return .langSearch }
            if hasBraveKey { return .brave }
            return .duckDuckGo
        }
        set {
            guard searchProviders.contains(newValue) else { return }
            searchPreference = newValue
            defaults.set(newValue.rawValue, forKey: "tools.web.provider")
        }
    }

    init(defaults: UserDefaults = .standard, kiwix: KiwixStore? = nil, mcp: MCPManager? = nil,
         documentDirectory: URL = ReadOnlyLibrary.defaultURL,
         searchDatabase: URL = PublicTools.indexURL,
         hasSecret: (String) -> Bool = ToolSecrets.contains,
         webSearch: @escaping WebSearch = { query, provider, preferRussianDomains in
             try await PublicTools.search(query, provider: provider, preferRussianDomains: preferRussianDomains)
         },
         webRead: @escaping WebRead = { try await WebArticle.fetch($0) },
         nativeSkills: NativeSkillTools? = nil,
         skillMCPCall: @escaping SkillMCPCall = { url, token, tool, arguments in
             try await MCPHTTP.call(url: url, token: token, name: tool, args: arguments)
         }) {
        self.searchDatabase = searchDatabase
        self.webSearch = webSearch
        self.webRead = webRead
        self.skillMCPCall = skillMCPCall
        self.nativeSkills = nativeSkills ?? NativeSkillTools(defaults: defaults)
        self.defaults = defaults
        self.documents = DocumentSources(defaults: defaults, localURL: documentDirectory)
        self.kiwix = kiwix ?? .shared
        kiwixEnabled = defaults.object(forKey: "tools.kiwix.enabled") as? Bool ?? true
        facts = defaults.data(forKey: "tools.facts")
            .flatMap { try? JSONDecoder().decode([PersonalFact].self, from: $0) } ?? []
        self.mcp = mcp ?? MCPManager(defaults: defaults)
        approvedSkillURLs = Set(defaults.stringArray(forKey: "tools.mcp.approved") ?? [])
        hasLangSearchKey = hasSecret("langsearch")
        hasBraveKey = hasSecret("brave")
        searchPreference = defaults.string(forKey: "tools.web.provider").flatMap(SearchProvider.init(rawValue:))
        preferRussianSearchDomains = defaults.object(forKey: "tools.web.preferRussianDomains") as? Bool ?? true
        noikosAllowsFreshRead = defaults.bool(forKey: "tools.web.noikosAllowsFreshRead")
        webEnabled = defaults.object(forKey: "tools.web") as? Bool ?? false
        factsEnabled = defaults.object(forKey: "tools.facts.enabled") as? Bool ?? true
        libraryEnabled = defaults.object(forKey: "tools.library.enabled") as? Bool ?? true
        mcpEnabled = defaults.object(forKey: "tools.mcp.enabled") as? Bool ?? true
    }

    func isBuiltInWeather(_ binding: SkillBinding, skills: SkillLibrary) -> Bool {
        let weather = WeatherSkillTool.definition
        return binding.owner == weather.owner && binding.spec.name == weather.spec.name &&
            binding.declaration.native && binding.declaration.server == nil && binding.declaration.remoteName == nil &&
            skills.isBundled(binding.owner)
    }

    func specs(excludingMCP server: String? = nil, preferences: ChatPreferences? = nil) -> [ToolSpec] {
        let settings = preferences ?? chatPreferences
        var tools: [ToolSpec] = []
        if settings.webEnabled {
            if settings.searchProvider == .noikos {
                tools.append(.object("web_search", "Поиск по локальным копиям сайтов. Сведения могут устареть.", ["query"]))
                tools.append(.object("web_read", "Прочитать сохранённую копию HTTPS-страницы по ссылке из сообщения или поиска.", ["url"]))
            } else {
                tools.append(CoreToolSpecs.webSearch(hasSearchProvider: settings.searchProvider != .wikipedia))
                tools.append(CoreToolSpecs.webRead)
            }
        }
        if settings.factsEnabled {
            tools += CoreToolSpecs.facts
        }
        if hasArchives(in: settings) {
            tools.append(CoreToolSpecs.kiwix)
        }
        if hasDocuments(in: settings) {
            tools += CoreToolSpecs.files
        }
        if settings.mcpEnabled && mcpEnabled {
            let names = Set(mcp.enabledNames + skillServers.map(\.name))
                .filter { $0 != server && genericMCPRoute($0, allowed: settings.manualMCPRoutes) != nil }.sorted()
            if !names.isEmpty { tools += CoreToolSpecs.mcp(serverNames: names) }
        }
        return tools
    }

    func resolveWebRead(_ call: ToolCall, question: String, allowedURLs: Set<URL>,
                        provider: SearchProvider? = nil) throws -> URL {
        let local = (provider ?? webSearchProvider) == .noikos
        let links = ArticleLinks(question, offline: local)
        guard !links.forbidsReading else { throw NoikosError("Чтение ссылок запрещено в этом сообщении.") }
        let raw = try Self.requiredText(call.arguments["url"], field: "url")
        let permitted = Set(links.urls).union(allowedURLs)
        guard let url = WebArticle.resolve(raw, among: permitted) else {
            throw NoikosError("Можно прочитать только ссылку из текущего сообщения или разрешённых результатов поиска.")
        }
        _ = try WebArticle.publicHost(url)
        return url
    }

    func freshWebReadURL(_ call: ToolCall, question: String, allowedURLs: Set<URL>,
                         preferences: ChatPreferences? = nil) throws -> URL? {
        guard call.name == "web_read", call.arguments["fresh"] as? Bool == true else { return nil }
        let settings = preferences ?? chatPreferences
        guard settings.webEnabled, settings.searchProvider == .noikos, settings.noikosAllowsFreshRead, noikosAllowsFreshRead else {
            throw NoikosError("Дополнение из интернета выключено.")
        }
        guard !ArticleLinks(question).forbidsInternet else {
            throw NoikosError("Дополнение из интернета запрещено в этом сообщении.")
        }
        guard call.arguments["offset"] == nil else {
            throw NoikosError("Смещение относится к сохранённой копии. Для оригинала укажи только ссылку или раздел.")
        }
        return try resolveWebRead(call, question: question, allowedURLs: allowedURLs, provider: settings.searchProvider)
    }

    func execute(_ call: ToolCall, question: String? = nil, allowedReadURLs: Set<URL> = [],
                 contextLimit: Int = ContextWindow.fallback, freshReadApproved: Bool = false,
                 preferences: ChatPreferences? = nil, onRead: () -> Void = {},
                 onPhoto: ((FileEvidence) -> Void)? = nil) async throws -> String {
        let settings = preferences ?? chatPreferences
        guard specs(preferences: settings).contains(where: { $0.name == call.name }) else {
            throw NoikosError("Инструмент недоступен.")
        }
        let args = call.arguments
        func required(_ name: String) throws -> String {
            try Self.requiredText(args[name], field: name)
        }
        switch call.name {
        case "web_read":
            let provider = settings.searchProvider
            let question = question ?? ""
            let freshURL = try freshWebReadURL(call, question: question, allowedURLs: allowedReadURLs, preferences: settings)
            guard freshURL == nil || freshReadApproved else {
                throw NoikosError("Для загрузки оригинала нужно подтверждение.")
            }
            let url = try freshURL ?? resolveWebRead(call, question: question, allowedURLs: allowedReadURLs, provider: provider)
            onRead()
            let local = provider == .noikos && freshURL == nil
            let page = try await local ? PublicTools.savedPage(url, database: searchDatabase) : webRead(url)
            try Task.checkCancellation()
            guard preferences != nil || (webEnabled && webSearchProvider == provider),
                  freshURL == nil || noikosAllowsFreshRead else {
                throw NoikosError("Настройки поиска изменились.")
            }
            if provider == .noikos {
                return try page.focusedEvidence(bytes: WebArticle.savedBudget(contextLimit),
                                                question: ArticleLinks(question).request, section: args["section"] as? String,
                                                offset: args["offset"] as? Int, fresh: freshURL != nil)
            }
            return try page.evidence(bytes: WebArticle.budget(contextLimit) - 480)
        case "web_search":
            let query = try required("query")
            guard ArticleLinks(query).urls.isEmpty else {
                throw NoikosError("Для страницы по ссылке используй web_read. В поиск передавай только ключевые слова.")
            }
            let provider = settings.searchProvider
            guard provider == .noikos || !ArticleLinks(question ?? "").forbidsInternet else {
                throw NoikosError("Поиск в интернете запрещён в этом сообщении.")
            }
            guard !needsSearchKey(provider) else {
                throw NoikosError("Сохраните ключ \(provider.rawValue) в настройках инструментов.")
            }
            do {
                onRead()
                let result = try await provider == .noikos
                    ? PublicTools.search(query, provider: provider, preferRussianDomains: false, database: searchDatabase)
                    : webSearch(query, provider, settings.preferRussianDomains)
                try Task.checkCancellation()
                guard preferences != nil || (webEnabled && webSearchProvider == provider) else { throw NoikosError("Настройки поиска изменились.") }
                return result
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                throw WebUnavailable(errorDescription: error.localizedDescription)
            }
        case "fact_search":
            let query = (args["query"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            onRead()
            return try toolJSON(matchingFacts(query)
                .map { ["id": $0.id.uuidString, "text": $0.text] })
        case "fact_add":
            let fact = try saveFact(id: nil, text: required("text"))
            return try toolJSON(["id": fact.id.uuidString, "text": fact.text])
        case "fact_update":
            let fact = try saveFact(id: factID(required("id")), text: required("text"))
            return try toolJSON(["id": fact.id.uuidString, "text": fact.text])
        case "fact_delete":
            try deleteFact(factID(required("id")))
            return try toolJSON(["deleted": true])
        case "kiwix_search":
            let query = try required("query")
            onRead()
            let result = try await kiwix.search(query, question: question, section: args["section"] as? String,
                                               allowedArchives: settings.kiwixArchives)
            guard preferences != nil || kiwixEnabled else { throw NoikosError("Поиск по Kiwix выключен.") }
            return String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        case "library_list", "library_read", "library_search":
            let query = call.name == "library_search" ? try required("query") : ""
            onRead()
            let result = try await documents.execute(name: call.name, path: args["path"] as? String ?? "",
                                                     query: query,
                                                     offset: args["offset"] as? Int ?? 0, cursor: args["cursor"] as? String ?? "",
                                                     allowedSources: settings.documentSources, onPhoto: onPhoto)
            guard preferences != nil || libraryEnabled else { throw NoikosError("Поиск по документам выключен.") }
            return result
        case "mcp_list":
            let name = try required("server")
            return try await discoverMCP(server: name, query: args["query"] as? String, offset: args["offset"] as? Int ?? 0,
                                         allowed: settings.manualMCPRoutes)
        default:
            throw NoikosError("Неизвестный инструмент.")
        }
    }

    private func matchingFacts(_ query: String) -> [PersonalFact] {
        guard !query.isEmpty else { return facts }
        let phraseMatches = facts.filter { $0.text.localizedStandardContains(query) }
        guard phraseMatches.isEmpty else { return phraseMatches }

        let words = Self.factWords(query)
        guard words.count > 1 else { return [] }
        return facts.filter { words.isSubset(of: Self.factWords($0.text)) }
    }

    private static func factWords(_ text: String) -> Set<String> {
        let normalized = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                                      locale: .current)
        return Set(normalized.split { !$0.isLetter && !$0.isNumber }.map(String.init))
    }

    @discardableResult
    func saveFact(id: UUID?, text: String) throws -> PersonalFact {
        let text = try Self.requiredText(text, field: "текст")
        guard text.count <= 400 else { throw NoikosError("Факт должен быть не длиннее 400 символов.") }
        if let id {
            guard let index = facts.firstIndex(where: { $0.id == id }) else {
                throw NoikosError("Факт не найден.")
            }
            let fact = PersonalFact(id: id, text: text)
            var changed = facts
            changed.remove(at: index)
            changed.insert(fact, at: 0)
            try persistFacts(changed)
            return fact
        }
        if let duplicate = facts.first(where: { $0.text.localizedCaseInsensitiveCompare(text) == .orderedSame }) {
            return duplicate
        }
        let fact = PersonalFact(text: text)
        try persistFacts(Array(([fact] + facts).prefix(Self.factLimit)))
        return fact
    }

    func deleteFact(_ id: UUID) throws {
        guard facts.contains(where: { $0.id == id }) else { throw NoikosError("Факт не найден.") }
        try persistFacts(facts.filter { $0.id != id })
    }

    // A settings editor can stay open while a USB transfer updates this fact.
    func checkFact(_ original: PersonalFact?) throws {
        if let original, !facts.contains(original) {
            throw NoikosError("Факт изменился. Откройте его заново, чтобы увидеть новую версию.")
        }
    }

    func synchronizedFacts() throws -> [PersonalFact] {
        if let stored = defaults.data(forKey: "tools.facts"),
           (try? JSONDecoder().decode([PersonalFact].self, from: stored)) != facts {
            throw NoikosError("Память изменилась или не открылась. Перезапустите Noikos и повторите обмен.")
        }
        return facts
    }

    // One write for the whole merge. Never evict older entries to make room.
    func applySynchronizedFacts(_ incoming: [PersonalFact]) throws {
        guard incoming.count <= Self.factLimit else {
            throw NoikosError("Вместе больше \(Self.factLimit) фактов. Освободите место в памяти и повторите обмен.")
        }
        guard Set(incoming.map(\.id)).count == incoming.count,
              incoming.allSatisfy({ (1...400).contains($0.text.count) && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              facts.allSatisfy({ old in incoming.contains { $0.id == old.id || $0.text.localizedCaseInsensitiveCompare(old.text) == .orderedSame } }) else {
            throw NoikosError("Не удалось объединить факты без потерь.")
        }
        if incoming != facts { try persistFacts(incoming) }
    }

    private func persistFacts(_ changes: [PersonalFact]) throws {
        defaults.set(try JSONEncoder().encode(changes), forKey: "tools.facts")
        facts = changes
    }

    private func factID(_ text: String) throws -> UUID {
        guard let id = UUID(uuidString: text) else { throw NoikosError("Факт не найден.") }
        return id
    }

    func copySuperGemKey(_ provider: SearchProvider,
                         copy: (SearchProvider) throws -> Void = ToolSecrets.copySuperGemKey) throws {
        guard needsSearchKey(provider) else { return }
        try copy(provider)
        if provider == .langSearch { hasLangSearchKey = true }
        if provider == .brave { hasBraveKey = true }
    }

    func setLangSearchKey(_ key: String) throws {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        try ToolSecrets.set(value.isEmpty ? nil : value, account: "langsearch")
        hasLangSearchKey = !value.isEmpty
    }

    func setBraveKey(_ key: String) throws {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        try ToolSecrets.set(value.isEmpty ? nil : value, account: "brave")
        hasBraveKey = !value.isEmpty
    }

    func registerSkillServers(_ servers: [SkillServer]) {
        registeredSkillServers = servers.filter { validMCPEndpoint($0.url) }
    }

    func setSkillServers(_ servers: [SkillServer], generic: [SkillServer]? = nil) {
        let active = servers.filter { validMCPEndpoint($0.url) }
        genericSkillServers = Set(generic ?? active).intersection(active)
        skillServers = active
    }

    func isApproved(_ server: SkillServer) -> Bool {
        approvedSkillURLs.contains(server.url.absoluteString)
    }

    func setApproval(_ approved: Bool, for server: SkillServer) {
        revokePendingMCP()
        if approved {
            approvedSkillURLs.insert(server.url.absoluteString)
        } else {
            approvedSkillURLs.remove(server.url.absoluteString)
        }
        defaults.set(approvedSkillURLs.sorted(), forKey: "tools.mcp.approved")
    }

    func callSkillMCP(_ server: SkillServer, tool: String, arguments: [String: Any]) async throws -> String {
        guard mcpEnabled, skillServers.contains(server), isApproved(server) else {
            throw NoikosError("Сервер навыка недоступен. Проверьте разрешение на подключение.")
        }
        try Task.checkCancellation()
        let token = server.url.scheme?.lowercased() == "https" ? try ToolSecrets.read(skillSecretAccount(server.url)) : nil
        return try await skillMCPCall(server.url, token, tool, arguments)
    }

    func setSkillBearer(_ bearer: String, for server: SkillServer) throws {
        let value = bearer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.isEmpty || server.url.scheme?.lowercased() == "https" else {
            throw NoikosError("Для токена MCP нужен адрес HTTPS.")
        }
        try ToolSecrets.set(value.isEmpty ? nil : value, account: skillSecretAccount(server.url))
        revokePendingMCP()
    }

    func skillSecretAccount(_ url: URL) -> String {
        "mcp.skill." + SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func requiredText(_ value: Any?, field: String) throws -> String {
        let text = (value as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw NoikosError("Заполните поле «\(field)».") }
        return text
    }
}

func toolJSON(_ value: Any) throws -> String {
    let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
    return String(decoding: data, as: UTF8.self)
}
