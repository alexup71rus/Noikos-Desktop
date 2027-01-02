import Foundation
import Combine
import CryptoKit

struct SkillInfo: Identifiable {
    let id: String
    let title: String
    let summary: String
    let servers: [SkillServer]
    let artifactTool: String?
    let instant: Bool
    let isAuthored: Bool
    let cardSkillID: String?
    var tools: [SkillTool] = []
    var uses: [String] = []
    var example: SkillExample? = nil
}

@MainActor
final class SkillLibrary: ObservableObject {
    nonisolated static let activationName = ToolSpec.activationName
    nonisolated static let listingName = SkillCatalogSpecs.listingName
    typealias ImportPreview = SkillTransfer.Preview

    private static let hiddenCardsKey = "noikos.cards.hidden"
    @Published private(set) var hiddenCardIDs: Set<String>
    @Published private(set) var disabledSkillIDs: Set<String>
    private(set) lazy var savedCards = ChatCreationLibrary(
        root: defaultDirectory.deletingLastPathComponent().appending(path: "SavedCards", directoryHint: .isDirectory)
    )
    @Published private(set) var skills: [SkillInfo] = []
    @Published private(set) var errors: [String] = []
    @Published private(set) var directory: URL
    let defaultDirectory: URL

    private let bundledDirectory: URL?
    private let preferences: SkillPreferences
    private var entries: [String: SkillEntry] = [:]
    private var definitionFingerprints: [String: String] = [:]
    private var titleIDs: [String: String] = [:]
    private var catalogRevision = UUID()
    private let files = FileManager.default
    private var folderSkills: FolderSkills { FolderSkills(directory: directory, bundledDirectory: bundledDirectory) }
    private var authoredSkills: AuthoredSkills { AuthoredSkills(directory: directory) }
    private var transfer: SkillTransfer { SkillTransfer(folders: folderSkills, authored: authoredSkills) }

    init(
        directory: URL = DesktopPaths.root.appending(path: "Skills", directoryHint: .isDirectory),
        bundledDirectory: URL? = Bundle.main.url(forResource: "Bundled", withExtension: nil),
        defaults: UserDefaults = .standard
    ) {
        let defaultDirectory = directory.standardizedFileURL
        let preferences = SkillPreferences(defaults: defaults)
        let selected = preferences.selectedDirectory ?? defaultDirectory
        self.defaultDirectory = defaultDirectory
        self.directory = selected
        self.bundledDirectory = bundledDirectory
        self.preferences = preferences
        let disabled = preferences.disabledIDs(in: selected)
        self.disabledSkillIDs = disabled
        if let hidden = defaults.stringArray(forKey: Self.hiddenCardsKey) {
            hiddenCardIDs = Set(hidden)
        } else {
            // Preserve the visible list on upgrade, then allow an independent choice.
            hiddenCardIDs = disabled
            defaults.set(disabled.sorted(), forKey: Self.hiddenCardsKey)
        }
        reload()
    }

    struct ChatSkill: Codable {
        let instructions: String
        let textOnlyInstructions: String?
        let definition: String
        let templateDigest: Data?
    }

    private var conversationSkills: [String: ChatSkill]?

    func withConversationSkills<T>(_ scope: [String: ChatSkill]?, _ use: () throws -> T) rethrows -> T {
        let previous = conversationSkills
        conversationSkills = scope
        defer { conversationSkills = previous }
        return try use()
    }

    func chatSkills() -> [String: ChatSkill] {
        Dictionary(uniqueKeysWithValues: enabledSkills.compactMap { info in
            chatSkill(info).map { (info.id, $0) }
        })
    }

    private func chatSkill(_ info: SkillInfo) -> ChatSkill? {
        guard let definition = definitionFingerprints[info.id],
              let skill = try? activate(ToolCall(name: Self.activationName, arguments: ["name": info.id])) else { return nil }
        let textOnly = info.isAuthored ? try? activateTextOnly(info.id).instructions : nil
        return ChatSkill(instructions: skill.instructions, textOnlyInstructions: textOnly,
                         definition: definition, templateDigest: skill.template.map(Self.templateDigest))
    }

    // Only upgrade the original Apple-only bundle. Absence means the skill
    // was disabled when this chat was created. Never rebind a user folder.
    func upgradedReminders(_ saved: ChatSkill?) -> ChatSkill? {
        guard let saved, isBundled("reminders"), let info = entries["reminders"]?.info,
              saved.definition == "4d5bf942520254d9bb76f295eb5163a34cf372489f792b69442a1b84ef443092" ||
              saved.definition == "4e66faebe245a13b0ad8ff1a37e942bf33acd019b80c35f0e6dd794d392162af",
              info.tools.contains(where: { $0.native && $0.direct && $0.name == "reminder_add" }) else { return nil }
        return chatSkill(info)
    }

    private static func templateDigest(_ html: String) -> Data {
        Data(SHA256.hash(data: Data(html.utf8)))
    }

    private func skillDefinition(_ entry: SkillEntry, authoredDraft: SkillDraft? = nil,
                                 openedFolder: SkillFolderFiles? = nil) -> String? {
        let info = entry.info
        let bytes: Data?
        switch entry.source {
        case .folder(let url):
            bytes = try? (openedFolder ?? folderSkills.open(url)).read(FolderSkills.manifestName, limit: FolderSkills.manifestLimit)
        case .authored:
            guard let draft = authoredDraft ?? (try? draft(for: info.id)) else { return nil }
            bytes = try? JSONSerialization.data(withJSONObject: [info.id, draft.title, draft.source?.rawValue ?? "",
                                                                 draft.cardSkillID ?? "", draft.uses], options: [.sortedKeys])
        }
        guard let bytes else { return nil }
        var hash = SHA256()
        hash.update(data: Data([isBundled(info.id) ? 1 : 0]))
        hash.update(data: bytes)
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    var enabledSkills: [SkillInfo] { skills.filter { isEnabled($0.id) } }

    var reusableCards: [SkillInfo] {
        skills.compactMap { reusableCard($0.id)?.info }
    }

    private func reusableCard(_ id: String) -> SkillEntry? {
        guard let entry = entries[id], entry.canReuseCard else { return nil }
        return entry
    }

    func isEnabled(_ id: String) -> Bool {
        guard entries[id] != nil else { return false }
        guard let conversationSkills else { return !disabledSkillIDs.contains(id) }
        return conversationSkills[id].map { definitionFingerprints[id] == $0.definition } ?? false
    }

    enum Scope { case user, bundled, all }

    func skillIDs(in scope: Scope) -> Set<String> {
        let ids = Set(entries.keys)
        switch scope {
        case .user: return ids.subtracting(bundledIDs)
        case .bundled: return ids.intersection(bundledIDs)
        case .all: return ids
        }
    }

    func savedSelection(in scope: Scope) -> Set<String> {
        let saved = preferences.selection(in: scope, directory: directory)
        if scope == .all && saved.isEmpty {
            return savedSelection(in: .user).union(savedSelection(in: .bundled))
        }
        return skillIDs(in: scope).intersection(saved)
    }

    func setSkillsEnabled(_ enabled: Bool, in scope: Scope) {
        let ids = skillIDs(in: scope)
        let active = ids.subtracting(disabledSkillIDs)
        let isOn = !active.isEmpty
        guard !ids.isEmpty, isOn != enabled else { return }
        if enabled {
            let saved = savedSelection(in: scope)
            preferences.saveSelection(nil, in: .all, directory: directory)
            // Version 1.1.9 stored only disabled IDs. In that case the switch
            // explicitly offers to enable the entire group.
            storeDisabledIDs(disabledSkillIDs.subtracting(saved.isEmpty ? ids : saved))
        } else {
            if scope != .all { preferences.saveSelection(nil, in: .all, directory: directory) }
            preferences.saveSelection(active, in: scope, directory: directory)
            if scope == .all {
                for group in [Scope.user, .bundled] {
                    let subset = active.intersection(skillIDs(in: group))
                    if !subset.isEmpty { preferences.saveSelection(subset, in: group, directory: directory) }
                }
            }
            storeDisabledIDs(disabledSkillIDs.union(active))
        }
    }

    func setEnabled(_ enabled: Bool, for id: String) {
        guard entries[id] != nil, isEnabled(id) != enabled else { return }
        preferences.saveSelection(nil, in: .all, directory: directory)
        preferences.saveSelection(nil, in: isBundled(id) ? .bundled : .user, directory: directory)
        var updated = disabledSkillIDs
        if enabled {
            updated.remove(id)
        } else {
            updated.insert(id)
        }
        storeDisabledIDs(updated)
    }

    var usesDefaultDirectory: Bool { directory.standardizedFileURL == defaultDirectory }

    func selectDirectory(_ url: URL) throws {
        let standardized = url.standardizedFileURL
        let selected = try SkillFolderFiles(standardized).canonicalURL()
        let currentDefault = try? SkillFolderFiles(defaultDirectory).canonicalURL()
        guard selected != directory else { return }
        if selected == currentDefault {
            resetDirectory()
        } else {
            preferences.setDirectory(selected)
            changeDirectory(to: selected)
        }
    }

    func resetDirectory() {
        preferences.setDirectory(nil)
        changeDirectory(to: defaultDirectory)
    }

    private func changeDirectory(to directory: URL) {
        self.directory = directory
        let disabled = preferences.disabledIDs(in: directory)
        reload(disabled: disabled)
    }

    private func storeDisabledIDs(_ ids: Set<String>, notify: Bool = true) {
        preferences.saveDisabledIDs(ids, bundledIDs: bundledIDs, directory: directory)
        if notify { disabledSkillIDs = ids }
    }

    func draft(for id: String) throws -> SkillDraft {
        try authoredSkills.draft(for: id, entries: entries)
    }

    @discardableResult
    func save(_ draft: SkillDraft) throws -> String {
        let id = try authoredSkills.save(draft, entries: entries)
        reload()
        return id
    }

    func delete(_ draft: SkillDraft) throws {
        let id = try authoredSkills.delete(draft, entries: entries)
        reload()
        if disabledSkillIDs.contains(id) { storeDisabledIDs(disabledSkillIDs.subtracting([id])) }
    }

    func previewImport(from url: URL) throws -> ImportPreview {
        try transfer.preview(from: url, entries: entries)
    }

    @discardableResult
    func install(_ preview: ImportPreview) throws -> [String] {
        guard preview.destination == directory else {
            throw NoikosError("Папка навыков изменилась. Выберите файлы заново.")
        }
        reload()
        let ids = try transfer.install(preview, entries: entries)
        let disabled = disabledSkillIDs.union(ids)
        storeDisabledIDs(disabled, notify: false)
        reload(disabled: disabled)
        return ids
    }

    func export(_ id: String, to destination: URL) throws {
        guard let entry = entries[id] else { throw NoikosError("Навык недоступен.") }
        try transfer.export(entry, to: destination)
    }

    func reload() {
        reload(disabled: nil)
    }

    private func reload(disabled: Set<String>?) {
        var next: [String: SkillEntry] = [:]
        var problems: [String] = []
        if let bundledDirectory {
            do {
                let source = try SkillFolderFiles(bundledDirectory)
                try folderSkills.load(from: source, into: &next, errors: &problems)
            } catch {
                problems.append(error.localizedDescription)
            }
        }
        do {
            if usesDefaultDirectory {
                try files.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            let source = try SkillFolderFiles(directory)
            try folderSkills.load(from: source, into: &next, errors: &problems)
            authoredSkills.load(from: source, into: &next, errors: &problems)
        } catch {
            problems.append(error.localizedDescription)
        }
        entries = next
        definitionFingerprints = next.compactMapValues { skillDefinition($0) }
        catalogRevision = UUID()
        let titles = Dictionary(grouping: next.values, by: { $0.info.title })
        titleIDs = titles.compactMapValues { $0.count == 1 ? $0.first?.info.id : nil }
        if let disabled { disabledSkillIDs = disabled }
        skills = next.values.map(\.info).sorted { $0.id < $1.id }
        errors = problems
    }

    func fileLocation(for id: String) -> URL? {
        entries[id]?.source.url
    }

    func isBundled(_ id: String) -> Bool {
        guard let entry = entries[id], case .folder(let folder) = entry.source else { return false }
        return folder.deletingLastPathComponent().path == bundledDirectory?.path
    }

    // Expose the same names that users see. Keep IDs for collisions so a
    // custom title cannot shadow another skill or be mistaken for its ID.
    private func invocationName(_ info: SkillInfo) -> String {
        if entries[info.title] != nil || titleIDs[info.title] != info.id || info.title.count > SkillCatalogSpecs.labelLimit {
            return info.id
        }
        return info.title
    }

    // Only IDs shipped in the app may be used to rebuild Studio's built-in catalog.
    // User-authored titles and instructions stay on the device.
    private lazy var bundledIDs: Set<String> = {
        guard let bundledDirectory else { return [] }
        return Set((try? files.contentsOfDirectory(atPath: bundledDirectory.path)) ?? [])
    }()

    func bundledIDs(in ids: [String]) -> [String] { ids.filter(bundledIDs.contains) }

    func specs(excluding ignored: Set<String> = []) -> [ToolSpec] {
        let skills = enabledSkills.filter { !ignored.contains($0.id) }
        guard !skills.isEmpty else { return [] }
        return [SkillCatalogSpecs.activation(names: skills.map(invocationName)), SkillCatalogSpecs.listing]
    }

    func catalog(_ arguments: [String: Any], excluding ignored: Set<String> = []) -> String {
        let query = (arguments["query"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let page = max(1, min(SkillCatalogSpecs.maximumPage, arguments["page"] as? Int ?? 1))
        let available = enabledSkills.filter { !ignored.contains($0.id) }
        let words = query.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        var matches = available.filter { info in
            let text = info.title + " " + info.summary + " " + info.id
            return words.isEmpty || words.contains(where: text.localizedStandardContains)
        }
        // An inflected search word can miss a good skill. The model can still
        // select from the short page of available titles.
        if matches.isEmpty { matches = available }
        let pageSize = SkillCatalogSpecs.pageSize
        let entries = matches.dropFirst((page - 1) * pageSize).prefix(pageSize)
        guard !entries.isEmpty else { return "На этой странице нет навыков." }
        var lines = entries.map { info -> String in
            let name = invocationName(info)
            let label = name == info.title ? name : name + " («" + String(info.title.prefix(SkillCatalogSpecs.labelLimit)) + "»)"
            return label + " — " + String(info.summary.prefix(SkillCatalogSpecs.labelLimit))
        }
        if page * pageSize < matches.count {
            lines.append("Показана только часть каталога. Далее \(Self.listingName), page=\(page + 1).")
        }
        lines.append("Подключи нужный навык через \(Self.activationName) с его точным именем.")
        return lines.joined(separator: "\n")
    }

    var standaloneCards: [SkillInfo] {
        skills.filter { supportsStandaloneCard($0.id) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    var visibleCards: [SkillInfo] { standaloneCards.filter { !hiddenCardIDs.contains($0.id) } }

    func setCardVisible(_ visible: Bool, for id: String) {
        guard supportsStandaloneCard(id) else { return }
        if visible { hiddenCardIDs.remove(id) } else { hiddenCardIDs.insert(id) }
        preferences.defaults.set(hiddenCardIDs.sorted(), forKey: Self.hiddenCardsKey)
    }

    func canOpenCard(_ id: String) -> Bool {
        !hiddenCardIDs.contains(id) && supportsStandaloneCard(id)
    }

    private func supportsStandaloneCard(_ id: String) -> Bool {
        guard let entry = entries[id], !entry.info.isAuthored,
              entry.info.servers.isEmpty, !entry.info.tools.contains(where: { $0.render == "self" }),
              let tool = entry.tool else { return false }
        return (try? SkillSchema.validate([String: Any](), against: tool.schema)) != nil
    }

    private func validateFolder(_ entry: SkillEntry, source: SkillFolderFiles, template: String?) throws {
        guard let captured = conversationSkills?[entry.info.id] else { return }
        guard skillDefinition(entry, openedFolder: source) == captured.definition,
              captured.templateDigest == template.map(Self.templateDigest) else {
            throw NoikosError("Файлы навыка изменились. Обновите список навыков и начните новый чат.")
        }
    }

    func standaloneCard(_ id: String) throws -> Artifact {
        guard canOpenCard(id), let entry = entries[id] else { throw NoikosError("Карточка недоступна.") }
        return try load(entry, standalone: true).render([:])
    }

    func activate(_ call: ToolCall) throws -> ActiveSkill {
        guard call.name == Self.activationName, let name = call.arguments["name"] as? String,
              let entry = entries[name] ?? titleIDs[name].flatMap({ entries[$0] }) else {
            throw NoikosError("Неизвестный навык. Уточни имя через \(Self.listingName).")
        }
        guard isEnabled(entry.info.id) else { throw NoikosError("Навык «\(entry.info.title)» выключен.") }
        return try load(entry, standalone: false)
    }

    private func load(_ entry: SkillEntry, standalone: Bool) throws -> ActiveSkill {
        let id = entry.info.id
        switch entry.source {
        case .folder(let folder):
            // Validate the same opened folder and HTML that will supply this activation.
            let source = try folderSkills.open(folder)
            let instructions = try conversationSkills?[id]?.instructions ?? FolderSkills.instructions(in: source)
            guard instructions != nil || entry.hasActions else {
                throw NoikosError("Инструкции навыка недоступны.")
            }
            let template = try entry.templateFile.map { try FolderSkills.template(at: $0, in: source) }
            try validateFolder(entry, source: source, template: template)
            return ActiveSkill(
                id: id, instructions: instructions ?? "", isAuthored: false, source: nil, servers: entry.info.servers, tool: entry.tool,
                instant: entry.info.instant, cardSkillID: nil, tools: entry.info.tools, uses: entry.info.uses,
                checkRenderAvailability: renderAvailability(for: entry.info, standalone: standalone),
                title: entry.info.title, cardTitle: nil, template: template, height: entry.height
            )
        case .authored:
            return try activateAuthored(entry.info)
        }
    }

    func activateTextOnly(_ id: String) throws -> ActiveSkill {
        guard isEnabled(id), let info = entries[id]?.info, info.isAuthored else {
            throw NoikosError("Навык недоступен.")
        }
        return try activateAuthored(info, cards: false)
    }

    private func activateAuthored(_ info: SkillInfo, cards: Bool = true) throws -> ActiveSkill {
        let draft = try draft(for: info.id)
        let captured = conversationSkills?[info.id]
        if let captured {
            // The file can be edited before the catalog is reloaded. Validate
            // the same draft that supplies the sources and card for this turn.
            guard let entry = entries[info.id], skillDefinition(entry, authoredDraft: draft) == captured.definition else {
                throw NoikosError("Настройки навыка изменились. Обновите список навыков и начните новый чат.")
            }
        }
        var card: SkillEntry?
        var template: String?
        var instructions = draft.instructions
        if let cardID = draft.cardSkillID {
            if cards, isEnabled(cardID), let entry = reusableCard(cardID), let tool = entry.tool, let file = entry.templateFile,
               let source = try? folderSkills.open(file.deletingLastPathComponent()),
               let html = try? FolderSkills.template(at: file, in: source) {
                try validateFolder(entry, source: source, template: html)
                card = entry
                template = html
                instructions += """


                Карточка «\(entry.info.title)» доступна через \(tool.name). Если она нужна для выполнения инструкций, вызови инструмент и передай только известные значения. После вызова дай запрошенный текстовый результат.
                """
            } else {
                let title = entries[cardID]?.info.title ?? cardID
                instructions += "\n\nКарточка «\(title)» сейчас недоступна. Покажи результат текстом, числовые данные можно оформить таблицей."
            }
        }
        return ActiveSkill(
            id: info.id, instructions: (cards ? captured?.instructions : captured?.textOnlyInstructions) ?? instructions,
            isAuthored: true, source: draft.source, servers: [], tool: card?.tool,
            instant: false, cardSkillID: card?.info.id, uses: cards ? draft.uses : [],
            checkRenderAvailability: renderAvailability(for: info, card: card?.info),
            title: draft.title, cardTitle: card?.info.title, template: template, height: card?.height ?? FolderSkills.defaultCardHeight
        )
    }

    private func renderAvailability(for info: SkillInfo, card: SkillInfo? = nil, standalone: Bool = false) -> @MainActor () throws -> Void {
        let revision = catalogRevision
        let scope = conversationSkills
        return { [weak self] in
            guard let self, self.catalogRevision == revision,
                  standalone ? self.canOpenCard(info.id) : self.withConversationSkills(scope, { self.isEnabled(info.id) }) else {
                throw NoikosError("Навык «\(info.title)» больше не активен.")
            }
            if let card {
                guard self.withConversationSkills(scope, { self.isEnabled(card.id) }),
                      self.reusableCard(card.id)?.tool?.name == card.artifactTool else {
                    throw NoikosError("Карточка «\(card.title)» сейчас недоступна.")
                }
            }
        }
    }
}
