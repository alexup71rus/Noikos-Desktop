import Combine
import Foundation

struct Conversation: Identifiable, Codable, Equatable {
    let id: UUID
    var title: String
    var modified: Date
    var roleID: String?
    var customTitle: Bool?
}

@MainActor
final class DesktopWorkspace: ObservableObject {
    struct Tab: Identifiable {
        let id: UUID
        let chat: ChatSession
    }

    private struct Draft {
        let text: String
        let attachments: [Attachment]
        let skill: String?
        let group: ToolGroup?
        var commentOnly = false
    }

    let roles: AssistantRoles
    private(set) lazy var deviceSync = DeviceSync(hub: hub, roles: roles, defaults: defaults)
    let models: ModelCatalog
    let skills: SkillLibrary
    let hub: ToolHub
    let engine: any ChatInference
    private let directory: URL
    let artifactStateStore: ArtifactStateStore
    private let adapters: URL?
    private let defaults: UserDefaults
    private let selectionKey = "conversation.selected"
    private var drafts: [UUID: Draft] = [:]
    let modelMemory: ModelMemory
    let historyMaintenance = HistoryMaintenance()
    private var observations = Set<AnyCancellable>()
    @Published private(set) var conversations: [Conversation]
    @Published private(set) var hasUnlistedChats = false
    @Published private(set) var tab: Tab
    let reminderConversation = ReminderConversation()
    @Published private(set) var switching = false {
        didSet {
            reminderConversation.bind(switching ? nil : chat)
            if !switching { screenViewing?.resumeCommentsIfNeeded() }
        }
    }
    @Published private(set) var reading = false
    @Published private(set) var generating = false
    @Published private(set) var changingMessage = false
    @Published var focus = 0
    @Published var sidebarVisible = true {
        didSet { defaults.set(sidebarVisible, forKey: "sidebar.visible") }
    }
    @Published var message: String?
    weak var screenViewing: ScreenViewing?
    var chat: ChatSession { tab.chat }
    var navigationBlocked: Bool { switching || changingMessage || generating || reading || chat.skillDraft != nil || chat.localGenerationActive }
    var blocked: Bool { navigationBlocked || chat.loadingHistory }

    init(models: ModelCatalog, skills: SkillLibrary, hub: ToolHub, engine: any ChatInference = LocalEngine(),
         directory: URL = DesktopPaths.root.appending(path: "Conversations"),
         adapters: URL? = nil, defaults: UserDefaults = .standard) {
        self.models = models
        self.skills = skills
        self.hub = hub
        self.engine = engine
        self.directory = directory
        let defaultHistory = DesktopPaths.root.appending(path: "Conversations")
        self.artifactStateStore = directory.standardizedFileURL.path == defaultHistory.standardizedFileURL.path
            ? .shared : ArtifactStateStore(root: directory.appending(path: ".ArtifactState", directoryHint: .isDirectory))
        self.adapters = adapters
        self.defaults = defaults
        roles = AssistantRoles(defaults: defaults)
        sidebarVisible = defaults.object(forKey: "sidebar.visible") as? Bool ?? true

        let scan = try? Self.scanHistory(in: directory)
        let saved = (scan?.folders ?? []).compactMap(Self.readTitle).sorted { $0.modified > $1.modified }
        conversations = saved
        hasUnlistedChats = scan?.failed.isEmpty != true || scan?.folders.count != saved.count
        let selected = defaults.string(forKey: selectionKey)
        let current = saved.first { $0.id.uuidString == selected }
        let id = current?.id ?? UUID()
        roles.select(current?.roleID)
        let store = ChatStore(directory: directory.appending(path: id.uuidString))
        let chat = ChatSession(catalog: models, skills: skills, hub: hub, engine: engine,
                               defaults: defaults, store: store, studioAdapterDirectory: adapters, roles: roles,
                               loadInBackground: current != nil)
        chat.bindFolder(to: id, defaults: defaults)
        tab = Tab(id: id, chat: chat)
        modelMemory = ModelMemory(models: models, engine: engine, defaults: defaults, chat: chat)
        observeChat()
    }

    // A failed save can leave message files without a readable title or index.
    private nonisolated static func scanHistory(in directory: URL) throws -> (folders: [URL], failed: Set<UUID>) {
        let files = FileManager.default
        let type: FileAttributeType?
        do { type = try files.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return ([], []) }
        guard type == .typeDirectory else { throw NoikosError("Папка чатов недоступна.") }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isHiddenKey]
        var folders: [URL] = []
        var failed = Set<UUID>()
        for folder in try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) {
            guard let id = UUID(uuidString: folder.lastPathComponent) else { continue }
            do {
                let values = try folder.resourceValues(forKeys: keys)
                if values.isDirectory == true && values.isSymbolicLink == false { folders.append(folder) }
            } catch { failed.insert(id) }
        }
        return (folders, failed)
    }

    private static func readTitle(_ directory: URL) -> Conversation? {
        guard let id = UUID(uuidString: directory.lastPathComponent),
              (try? directory.resourceValues(forKeys: [.isHiddenKey]).isHidden) != true else { return nil }
        if let data = try? Data(contentsOf: directory.appending(path: "Title.plist")),
           let heading = try? PropertyListDecoder().decode(Conversation.self, from: data), heading.id == id { return heading }
        for file in ["Index.plist", "Index.backup.plist"] {
            let index = directory.appending(path: file)
            if let modified = try? index.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
                return Conversation(id: id, title: "Сохранённый чат", modified: modified)
            }
        }
        return nil
    }

    private func persist(_ row: Conversation) {
        let folder = directory.appending(path: row.id.uuidString)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try PropertyListEncoder().encode(row).write(to: folder.appending(path: "Title.plist"), options: .atomic)
            conversations = ([row] + conversations.filter { $0.id != row.id }).sorted { $0.modified > $1.modified }
        } catch { message = "Не удалось сохранить название чата. \(error.localizedDescription)" }
    }

    private func observeChat() {
        if !switching { reminderConversation.bind(chat) }
        observations.removeAll()
        historyMaintenance.observe(self)
        chat.$historyPreview.dropFirst().filter { $0 == nil }.sink { [weak self] _ in
            self?.objectWillChange.send()
        }.store(in: &observations)
        defaults.set(tab.id.uuidString, forKey: selectionKey)
        roles.$selection.dropFirst().sink { [weak self] selected in
            guard let self, self.chat.configuration == nil, var entry = self.conversations.first(where: { $0.id == self.tab.id }) else { return }
            entry.roleID = selected
            if !self.chat.hasTranscript {
                if let index = self.conversations.firstIndex(where: { $0.id == entry.id }) { self.conversations[index] = entry }
            } else {
                self.persist(entry)
            }
        }.store(in: &observations)
        chat.commentAdded.sink { [weak self] in
            self?.indexCurrentConversation()
        }.store(in: &observations)
        chat.$busy.removeDuplicates().sink { [weak self] busy in
            guard let self else { return }
            self.generating = busy
            guard busy, !self.chat.items.isEmpty else { return }
            self.indexCurrentConversation()
        }.store(in: &observations)
    }

    private func indexCurrentConversation() {
        let previous = conversations.first { $0.id == tab.id }
        let automatic = automaticTitle
        let keep = previous?.customTitle ?? (chat.items.count > 2 && previous?.title != automatic)
        let title = keep ? previous?.title ?? automatic : automatic
        persist(.init(id: tab.id, title: title, modified: Date(), roleID: chat.conversationRole.id, customTitle: keep))
    }

    private var automaticTitle: String {
        let first = chat.items.first { $0.user && $0.removed != true && $0.unavailable != true }
            ?? chat.items.first { $0.removed != true && $0.unavailable != true }
        if first == nil && chat.hasTranscript { return "Комментарии к экрану" }
        let title = first?.text.split(whereSeparator: \.isWhitespace).joined(separator: " ") ?? ""
        return title.isEmpty ? "Вложение" : String(title.prefix(86))
    }

    func editMessage(_ item: ChatItem, text: String) async throws {
        try await changeMessage(item, to: text)
    }

    func deleteMessage(_ item: ChatItem) async throws {
        try await changeMessage(item, to: nil)
    }

    private func changeMessage(_ item: ChatItem, to text: String?) async throws {
        guard !blocked else { throw NoikosError("Дождитесь завершения текущего действия.") }
        changingMessage = true
        defer { changingMessage = false }
        let oldTitle = automaticTitle
        let oldCards = Set(chat.items.flatMap { $0.artifactIDs })
        try await chat.changeMessage(item, to: text)
        let remainingCards = Set(chat.items.flatMap { $0.artifactIDs })
        artifactStateStore.removeCards(oldCards.subtracting(remainingCards), in: tab.id)
        if !chat.hasTranscript {
            if screenViewing?.comments?.chatID == tab.id { screenViewing?.endComments() }
            screenViewing?.endAlongside()
            conversations.removeAll { $0.id == tab.id }
        } else if var row = conversations.first(where: { $0.id == tab.id }) {
            // Legacy titles had no flag. Only replace them if they still match the original text.
            row.customTitle = row.customTitle ?? (row.title != oldTitle)
            if row.customTitle != true { row.title = automaticTitle }
            row.modified = Date()
            persist(row)
        }
    }

    private func forgetChat(_ id: UUID) {
        chat.hub.reminders.detach(chatID: id)
        ChatFolder.remove(id, in: defaults, documents: chat.hub.documents)
        artifactStateStore.removeChat(id)
    }

    func newChat() async {
        guard !navigationBlocked else { return }
        screenViewing?.endSharing()
        if !chat.loadingHistory && !chat.hasTranscript && !chat.hasUnavailableHistory &&
            chat.draft.isEmpty && chat.attachments.isEmpty && chat.chatFolder == nil {
            chat.clearDraftScreenContext()
            chat.updateFolder(nil)
            conversations.removeAll { $0.id == tab.id }
            roles.select(nil)
            chat.selectedSkill = nil
            chat.selectedGroup = nil
            focus += 1
            return
        }
        await open(UUID())
    }

    func select(_ id: UUID) async {
        guard conversations.contains(where: { $0.id == id }) else { return }
        await open(id)
        if tab.id == id { await chat.waitForHistory() }
    }

    private func open(_ id: UUID) async {
        guard id != tab.id, !navigationBlocked else { return }
        switching = true
        defer { switching = false }
        let old = tab
        do { try await old.chat.pauseHistory(discarding: false) }
        catch { message = error.localizedDescription; return }
        let hasDraft = !old.chat.draft.isEmpty || !old.chat.attachments.isEmpty ||
            (!old.chat.hasTranscript && old.chat.chatFolder != nil)
        let hasToolSelection = old.chat.selectedSkill != nil || old.chat.selectedGroup != nil
        // Before the first spoken remark there may be no saved chat to return to.
        let commentOnly = !hasDraft && !old.chat.hasTranscript && screenViewing?.comments?.chatID == old.id
        if hasDraft || commentOnly || (old.chat.hasTranscript && hasToolSelection) {
            drafts[old.id] = Draft(text: old.chat.draft, attachments: old.chat.attachments,
                                   skill: old.chat.selectedSkill, group: old.chat.selectedGroup, commentOnly: commentOnly)
            if (hasDraft || commentOnly) && !conversations.contains(where: { $0.id == old.id }) {
                let text = old.chat.draft.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                let preview = text.isEmpty
                    ? old.chat.attachments.first?.name ?? old.chat.chatFolder?.name ?? ""
                    : String(text.prefix(60))
                let title = commentOnly ? "Комментарии к экрану" : (preview.isEmpty ? "Черновик" : "Черновик · " + preview)
                conversations.insert(.init(id: old.id, title: title, modified: .now, roleID: roles.selection), at: 0)
            }
        } else if !old.chat.hasTranscript && !old.chat.hasUnavailableHistory {
            old.chat.updateFolder(nil)
            conversations.removeAll { $0.id == old.id }
        }
        await activate(id)
    }

    func discardEmptyCommentDraft(_ id: UUID) {
        guard drafts[id]?.commentOnly == true else { return }
        drafts[id] = nil
        conversations.removeAll { $0.id == id }
    }

    private func activate(_ id: UUID) async {
        observations.removeAll()
        roles.select(conversations.first { $0.id == id }?.roleID)
        await engine.resetConversation()
        hub.discovered.removeAll()
        hub.setSkillServers([])
        let store = ChatStore(directory: directory.appending(path: id.uuidString))
        let session = ChatSession(catalog: models, skills: skills, hub: hub, engine: engine, defaults: defaults,
                                  store: store, studioAdapterDirectory: adapters, roles: roles,
                                  loadInBackground: conversations.contains { $0.id == id })
        session.bindFolder(to: id, defaults: defaults)
        if let draft = drafts.removeValue(forKey: id) {
            if draft.commentOnly { conversations.removeAll { $0.id == id } }
            session.draft = draft.text
            session.attachments = draft.attachments
            if session.toolsEnabled {
                if let skill = draft.skill, session.isSkillAvailable(skill) { session.selectedSkill = skill }
                if let group = draft.group, session.availableTools.contains(where: group.includes) {
                    session.selectedGroup = group
                }
            }
        }
        tab = Tab(id: id, chat: session)
        modelMemory.observe(session)
        observeChat()
        focus += 1
    }

    func rename(_ id: UUID, to title: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !switching, !changingMessage, !title.isEmpty, var entry = conversations.first(where: { $0.id == id }) else { return }
        entry.title = String(title.prefix(120))
        entry.customTitle = true
        // A draft-only conversation is session-local, including its title.
        if (id == tab.id && !chat.hasTranscript || drafts[id] != nil) &&
            !FileManager.default.fileExists(atPath: directory.appending(path: id.uuidString + "/Index.plist").path) {
            if let index = conversations.firstIndex(where: { $0.id == id }) { conversations[index] = entry }
        } else { persist(entry) }
    }

    func remove(_ id: UUID) async {
        guard conversations.contains(where: { $0.id == id }) else { return }
        await remove(ids: [id])
        // Removing the active tab also selects its neighbour. As with select(),
        // callers can use that conversation when this operation returns.
        await chat.waitForHistory()
    }

    func removeAllChats() async {
        await remove(ids: Set(conversations.map(\.id)).union([tab.id]), all: true)
    }

    private func remove(ids: Set<UUID>, all: Bool = false) async {
        guard !blocked else { return }
        switching = true
        defer { switching = false }
        let current = tab.id
        if all { message = nil }
        if ids.contains(current) {
            do { try await chat.pauseHistory(discarding: true) }
            catch { message = error.localizedDescription; return }
        }
        let failed: Set<UUID>
        do {
            failed = try await Self.delete(ids: ids, from: directory, all: all)
            if all { hasUnlistedChats = !failed.isEmpty }
        } catch {
            if ids.contains(current) { chat.resumeHistory() }
            message = "Не удалось прочитать папку чатов. Повторите попытку."
            return
        }
        let removed = ids.subtracting(failed)
        for id in removed { forgetChat(id) }
        if all { artifactStateStore.removeChats(keeping: failed) }
        conversations.removeAll { removed.contains($0.id) }
        for id in removed { drafts[id] = nil }
        if removed.contains(current) {
            await activate(conversations.first?.id ?? UUID())
        } else if failed.contains(current) {
            chat.resumeHistory()
        }
        if !failed.isEmpty { message = "Не удалось удалить чаты (\(failed.count)). Повторите попытку." }
    }

    private nonisolated static func delete(ids: Set<UUID>, from directory: URL, all: Bool) async throws -> Set<UUID> {
        let folders: [URL]
        var failed = Set<UUID>()
        if all {
            let scan = try scanHistory(in: directory)
            folders = scan.folders
            failed = scan.failed
        } else {
            folders = ids.map { directory.appending(path: $0.uuidString) }
        }
        for folder in folders {
            guard let id = UUID(uuidString: folder.lastPathComponent) else { continue }
            do { try FileManager.default.removeItem(at: folder) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { continue }
            catch { failed.insert(id) }
        }
        return failed
    }

    func submit() {
        guard !blocked, !chat.busy else { return }
        chat.send()
        focus += 1
    }

    func attachImage(_ data: Data) {
        readAttachments(count: 1) { [try Attachment.photo(data, name: "Из буфера")] }
    }

    func attachFolder(_ url: URL) {
        guard !blocked else { return }
        reading = true
        Task {
            defer { reading = false; focus += 1 }
            do { try await chat.attachFolder(url) }
            catch is CancellationError {}
            catch { message = error.localizedDescription }
        }
    }

    func attach(_ urls: [URL]) {
        readAttachments(count: urls.count) { try urls.map { try Attachment.read($0) } }
    }

    private func readAttachments(count: Int, load: @escaping @Sendable () throws -> [Attachment]) {
        guard !blocked, count > 0 else { return }
        guard chat.attachments.count + count <= 8 else { message = "Можно прикрепить до восьми файлов."; return }
        reading = true
        Task {
            defer { reading = false; focus += 1 }
            do { chat.attachments += try await Task.detached(priority: .userInitiated, operation: load).value }
            catch { message = error.localizedDescription }
        }
    }
}
