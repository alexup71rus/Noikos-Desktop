import Foundation
import Combine

struct ToolApprovalDenied: LocalizedError {
    var errorDescription: String? { "Действие отменено." }
}

struct ActionCheckpointFailure: LocalizedError {
    let completed: Bool
    var errorDescription: String? {
        completed ? "Действие выполнено, но сохранить его результат не удалось. Проверьте его перед повторной попыткой."
                  : "Не удалось сохранить состояние чата. Действие не выполнялось."
    }
}

@MainActor
final class ChatSession: ObservableObject {
    @Published private(set) var items: [ChatItem] = []
    // Streaming updates usually need no copy of the full transcript.
    private var needsTranscriptProjection = false
    // The preview is display-only. Prompts and snapshots always use full pairs.
    @Published private(set) var historyPreview: [ChatItem]?
    private var historyLoad: Task<Void, Never>?
    var loadingHistory: Bool { historyPreview != nil }
    var hasTranscript: Bool { !items.isEmpty || spokenComments != nil || historyPreview?.isEmpty == false }
    var messages: [ChatItem] {
        if let historyPreview { return historyPreview }
        var result = needsTranscriptProjection ? Self.transcript(items) : items
        if let spokenComments { result.append(contentsOf: spokenComments.remarks.map(\.message)) }
        return result
    }

    private static func transcript(_ items: [ChatItem]) -> [ChatItem] {
        var result = [ChatItem]()
        result.reserveCapacity(items.count)
        for item in items {
            if let remarks = item.screenRemarks { result.append(contentsOf: remarks.map(\.message)) }
            if item.removed != true { result.append(item) }
        }
        return result
    }
    @Published private(set) var busy = false
    // Only the active generation round can be writing. History loads and tool
    // results can also change the last row, but should never trigger this signal.
    let writingReply = CurrentValueSubject<Bool, Never>(false)
    let messageSent = PassthroughSubject<(user: UUID, answer: UUID), Never>()
    // Ephemeral, scoped to the assistant turn. Never put progress speech or tool arguments in history.
    let voiceLookup = PassthroughSubject<(turn: UUID, event: VoiceLookupEvent), Never>()
    @Published private(set) var configuration: ChatConfiguration?
    @Published private(set) var hasUnavailableHistory = false
    @Published private var improvingSkill = false
    @Published var approval: ToolApproval?
    @Published var skillDraft: SkillDraft?
    @Published var draft = ""
    @Published var chatFolder: ChatFolder?
    var folderSessionID: UUID?
    @Published var attachments: [Attachment] = []
    @Published var selectedSkill: String?
    @Published var selectedGroup: ToolGroup?
    @Published var error: String?
    @Published var settings = GenerationSettings() {
        didSet { if !modelKey.isEmpty { settings.save(modelKey, defaults: defaults) } }
    }
    @Published private(set) var usage = 0
    private(set) var usageIsEstimate = false
    @Published private(set) var memory = ContextMemory()
    @Published private(set) var compactingHistory = false
    private(set) var interruptedCompaction = false
    let interruptHistory = PassthroughSubject<Void, Never>()
    // Only the next spoken turn may use this. Never part of ChatSnapshot.
    struct RecentScreenFrame {
        let jpeg: Data
        let scope: ScreenScope
        let windowContext: String?
        let recognizedText: [String]
        let expires: ContinuousClock.Instant
    }
    private(set) var recentScreenFrame: RecentScreenFrame?
    // The manifest owns the tail until a real question anchors it. Each remark
    // keeps its identity when it moves, without shifting compaction offsets.
    @Published private(set) var spokenComments: SpokenScreenComments?
    let commentAdded = PassthroughSubject<Void, Never>()
    var pendingCommentLines: [String] {
        remarksForQuestion?.compactMap { $0.included ? $0.text : nil } ?? []
    }

    private var remarksForQuestion: [ScreenRemark]? {
        spokenComments?.forQuestion(selection: conversationSelectionID, limit: ScreenViewing.savedCommentLimit(in: defaults))
    }

    // The short, isolated screen check only needs a few lines to avoid repetition.
    // Read them from history so edits and deletions take effect on the next check.
    var recentScreenRemarks: [String] {
        let count = ScreenRequestDefaults.current.comments.unansweredLimit
        var result = [String]()
        func collect(_ remarks: [ScreenRemark]) {
            for remark in remarks.reversed() where remark.included {
                result.append(String(remark.text.prefix(180)))
                if result.count == count { break }
            }
        }
        if let spokenComments, spokenComments.selection == conversationSelectionID {
            collect(spokenComments.remarks)
        }
        if result.count < count, currentScope == Self.historyScope(for: conversationRemote) {
            for index in stride(from: items.count - 2, through: max(contextStart, memory.start), by: -2) {
                if let remarks = items[index].screenRemarks { collect(remarks) }
                if result.count == count { break }
            }
        }
        return result.reversed()
    }

    func rememberSpokenComment(_ text: String, replacing prefix: String? = nil) {
        guard historyAvailable, !busy, !text.isEmpty else { return }
        let selection = conversationSelectionID
        var pending = spokenComments ?? SpokenScreenComments(selection: selection)
        if let prefix {
            guard pending.selection == selection, pending.remarks.last?.text == prefix else { return }
            pending.remarks[pending.remarks.count - 1].text = text
        } else {
            if selection != pending.selection {
                // Changing the provider of an unstarted chat must never forward its old screen context.
                pending.remarks = pending.forQuestion(selection: selection, limit: 0)
                pending.selection = selection
            }
            pending.remarks.append(ScreenRemark(text))
        }
        spokenComments = pending
        saveChat(changedFrom: items.count)
        if prefix == nil { commentAdded.send() }
    }

    func clearDraftScreenContext() {
        guard !hasTranscript else { return }
        forgetScreenFrame()
    }

    private var screenExpiry: Task<Void, Never>?
    private(set) var lastChatMode: LocalOptions.ChatMode?
    @Published var toolsEnabled: Bool {
        didSet {
            defaults.set(toolsEnabled, forKey: "chat.tools")
            if !toolsEnabled {
                selectedSkill = nil
                selectedGroup = nil
                if configuration == nil {
                    active.removeAll()
                    hub.setSkillServers([])
                }
            }
        }
    }
    private var modelKey = ""
    private var observers = Set<AnyCancellable>()
    var capabilities: ModelCapabilities {
        if catalog.isRemote {
            let profile = catalog.remoteProfile
            return Self.remoteCapabilities(profile)
        }
        var result = catalog.capabilities
        if catalog.current?.family == .qwen35, result.thinking == .toggle {
            result.defaultTemperature = ModelFamily.qwen35Temperature(thinking: settings.thinking)
        }
        return result
    }
    var contextLimit: Int { conversationSettings.effectiveLimit(conversationCapabilities) }
    var contextUsage: ContextUsage? {
        let limit = contextLimit
        guard usage > 0, limit > 0, hasConversationModel,
              hasRetainedContext else { return nil }
        return ContextUsage(tokens: usage, limit: limit)
    }
    var supportsTemperature: Bool {
        guard var profile = selectedRemote else { return true }
        profile.reasoning = settings.effort
        return profile.supportsTemperature
    }
    var selectedRemote: RemoteProfile? { catalog.isRemote ? catalog.remoteProfile : nil }
    var localGenerationActive: Bool { busy || improvingSkill || adapters.isImporting }
    var runtime: SkillRuntime { SkillRuntime(hub: hub, library: skills, active: active) }
    var modelSupportsTools: Bool { catalog.current.map { capabilities.supportsTools(for: $0.family) } ?? true }
    var availableTools: [ToolSpec] { availableTools(excludingMCP: nil) }
    func availableTools(excludingMCP server: String?) -> [ToolSpec] {
        modelSupportsTools ? hub.specs(excludingMCP: server) + runtime.bindings.map(\.spec) : []
    }
    var availableSkills: [SkillInfo] { skills.enabledSkills }

    func isSkillAvailable(_ id: String) -> Bool {
        guard modelSupportsTools, let info = availableSkills.first(where: { $0.id == id }) else { return false }
        guard info.servers.isEmpty || hub.mcpEnabled && info.servers.allSatisfy(hub.isApproved) else { return false }
        return info.tools.allSatisfy {
            if $0.native { return NativeSkillTools.definitions[$0.name]?.owner == id }
            return hub.mcpEnabled && $0.server.map(hub.isApproved) == true
        }
    }

    let catalog: ModelCatalog
    let skills: SkillLibrary
    let hub: ToolHub
    let engine: any ChatInference
    let defaults: UserDefaults
    let roles: AssistantRoles
    private let store: ChatStore?
    let adapters: StudioAdapterLibrary
    private var checkpoint: Task<Void, Never>?
    private var resetTask: Task<Void, Never>?
    private var historyChange: Task<Void, Error>?
    private var historyPaused = false

    private(set) var pendingSkillDraft: SkillDraft?
    private(set) var work: Task<Void, Never>?
    private var decision: CheckedContinuation<Bool, Never>?
    private(set) var active: [String: ActiveSkill] = [:]
    private(set) var currentScope = ""
    private(set) var contextStart = 0

    init(catalog: ModelCatalog, skills: SkillLibrary, hub: ToolHub,
         engine: any ChatInference = LocalEngine(), defaults: UserDefaults = .standard, store: ChatStore? = nil,
         studioAdapterDirectory: URL? = nil, roles: AssistantRoles? = nil, loadInBackground: Bool = false) {
        self.roles = roles ?? AssistantRoles(defaults: defaults)
        self.engine = engine
        self.defaults = defaults
        self.store = store
        self.adapters = StudioAdapterLibrary(catalog: catalog, defaults: defaults, directory: studioAdapterDirectory)
        self.toolsEnabled = defaults.object(forKey: "chat.tools") as? Bool ?? true
        self.catalog = catalog
        self.skills = skills
        self.hub = hub
        syncModel()
        catalog.selectionChanged.sink { [weak self] in self?.syncModel() }.store(in: &observers)
        if let store, loadInBackground {
            historyPaused = true
            historyPreview = []
            historyLoad = Task { [weak self] in
                do {
                    let restored = try await store.loadInBackground { [weak self] recent in
                        guard self?.loadingHistory == true else { return }
                        self?.historyPreview = Self.transcript(recent)
                    }
                    let migrated = self?.restore(.success(restored)) == true
                    self?.historyPaused = false
                    if migrated, let self { self.saveChat(changedFrom: self.items.count) }
                } catch {
                    self?.restore(.failure(error))
                    self?.historyPaused = false
                }
                self?.historyPreview = nil
                self?.historyLoad = nil
            }
        } else if let store, restore(Result { try store.load() }) {
            saveChat(changedFrom: items.count)
        }
        refreshServers()
        skills.$disabledSkillIDs.dropFirst().sink { [weak self] disabled in
            guard let self else { return }
            if let selectedSkill, disabled.contains(selectedSkill) { self.selectedSkill = nil }
            if configuration == nil {
                active = active.filter { !disabled.contains($0.key) }
                updateActiveServers()
            }
            objectWillChange.send()
        }.store(in: &observers)
        skills.$skills.dropFirst().sink { [weak self] updated in
            guard let self else { return }
            self.selectedSkill = nil
            self.hub.discovered.removeAll()
            // Reload invalidates previously approved bindings, even when the folder ID is unchanged.
            active.removeAll()
            updateActiveServers()
            self.hub.registerSkillServers(updated.flatMap(\.servers))
            objectWillChange.send()
        }.store(in: &observers)
        // A transfer can publish thousands of progress ticks. Only the installed
        // archives (including their enabled state) affect this chat's tool menu.
        Publishers.MergeMany(hub.objectWillChange, hub.mcp.objectWillChange, hub.documents.objectWillChange)
            .merge(with: hub.kiwix.$archives.dropFirst().map { _ in () })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                if let selectedGroup, !availableTools.contains(where: selectedGroup.includes) {
                    self.selectedGroup = nil
                }
                if let selectedSkill, !isSkillAvailable(selectedSkill) { self.selectedSkill = nil }
                self.objectWillChange.send()
            }.store(in: &observers)
        adapters.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &observers)
        adapters.observe { [weak self] in
            guard let self else { return true }
            return self.busy || self.improvingSkill
        }
    }

    func waitForHistory() async { await historyLoad?.value }

    @discardableResult
    private func restore(_ result: Result<ChatSnapshot?, Error>) -> Bool {
        switch result {
        case .success(let restored?):
            needsTranscriptProjection = restored.items.contains { $0.removed == true || $0.screenRemarks != nil }
            items = restored.items
            contextStart = restored.contextStart
            currentScope = restored.currentScope
            memory = restored.memory
            recordUsage(restored.usage, estimated: restored.usageIsEstimate ?? currentScope.hasPrefix("remote."))
            configuration = restored.configuration ?? migrateConfiguration(from: restored)
            spokenComments = restored.pendingComments
            error = restored.recoveryNotice
            var migrated = restored.configuration == nil && configuration != nil
            if configuration != nil, configuration?.voiceSources.screen == nil {
                configuration?.voiceSources.screen = ScreenViewing.savedEnabled(in: defaults)
                migrated = true
            }
            if configuration?.toolsEnabled == true,
               let reminders = skills.upgradedReminders(configuration?.skills["reminders"]) {
                configuration?.skills["reminders"] = reminders
                migrated = true
            }
            return migrated
        case .success(nil): return false
        case .failure:
            hasUnavailableHistory = true
            error = "Не удалось открыть сохранённую историю чата."
            return false
        }
    }

    func syncModel() {
        let remote = selectedRemote
        let key = GenerationSettings.key(fileID: catalog.selection, remote: remote)
        guard key != modelKey else { return }
        if configuration == nil { forgetScreenFrame() }
        // Loading a model must not turn its untouched defaults into a saved override.
        modelKey = ""
        settings = .load(key, remote: remote, defaults: defaults)
        modelKey = key
        if configuration == nil { recordUsage(0) }
    }

    func computeMode(for model: ModelFile) -> DesktopCompute.Mode {
        DesktopCompute.mode(for: model.id, defaults: defaults)
    }

    func computeSettings(for model: ModelFile) -> DesktopCompute {
        DesktopCompute.load(for: model.id, defaults: defaults)
    }

    func computeModes(for model: ModelFile) -> [DesktopCompute.Mode] {
        catalog.installedCapabilities(model)?.hasExperts == true ? DesktopCompute.Mode.allCases : [.cpu, .gpu]
    }

    func setCPUThreads(_ count: Int, for model: ModelFile) {
        guard catalog.current?.id == model.id, computeMode(for: model).usesCPUThreads,
              (1...DesktopCompute.maximum).contains(count), count != Int(computeSettings(for: model).threads) else { return }
        objectWillChange.send()
        DesktopCompute.setThreads(count, for: model.id, defaults: defaults)
    }

    func setComputeMode(_ mode: DesktopCompute.Mode, for model: ModelFile) {
        guard !localGenerationActive, catalog.current?.id == model.id,
              computeModes(for: model).contains(mode), mode != computeMode(for: model) else { return }
        objectWillChange.send()
        DesktopCompute.setMode(mode, for: model.id, defaults: defaults)
        catalog.localModelChanged.send()
    }

    func refreshServers() {
        // A previous chat can still use a disabled skill. Keep its permission revocable.
        hub.registerSkillServers(skills.skills.flatMap(\.servers))
        if let selectedSkill, !availableSkills.contains(where: { $0.id == selectedSkill }) { self.selectedSkill = nil }
        if let selectedGroup, !availableTools.contains(where: selectedGroup.includes) { self.selectedGroup = nil }
    }

    func reset() {
        guard !historyPaused, !busy, resetTask == nil else { return }
        interruptHistory.send()
        guard let store else { clearSession(); return }
        resetTask = Task { [weak self] in
            let result = await withCheckedContinuation { continuation in
                store.clear { continuation.resume(returning: $0) }
            }
            guard let self else { return }
            resetTask = nil
            switch result {
            case .success: clearSession()
            case .failure: error = "Не удалось удалить сохранённую историю чата."
            }
        }
    }

    private func clearSession() {
        needsTranscriptProjection = false
        spokenComments = nil
        items.removeAll()
        configuration = nil
        contextStart = 0
        currentScope = ""
        lastChatMode = nil
        forgetScreenFrame()
        interruptedCompaction = false
        if hasUnavailableHistory { error = nil }
        hasUnavailableHistory = false
        memory = ContextMemory()
        recordUsage(0)
        draft = ""
        attachments = []
        selectedSkill = nil
        selectedGroup = nil
        Task { [engine] in await engine.resetConversation() }
    }

    // A background notification can still reach the old session during a switch.
    func pauseHistory(discarding: Bool) async throws {
        await waitForHistory()
        guard !historyPaused, !localGenerationActive, resetTask == nil, approval == nil,
              skillDraft == nil else { throw NoikosError("Дождитесь завершения текущего действия.") }
        historyPaused = true
        guard let store else { return }
        do {
            try await store.finishWrites(recovering: discarding || !hasTranscript ? nil : historySnapshot)
        } catch {
            historyPaused = false
            throw NoikosError("Не удалось сохранить переписку. Текущий чат остался открыт.")
        }
    }

    func resumeHistory() { historyPaused = false }

    func changeMessage(_ original: ChatItem, to text: String?) async throws {
        guard !historyPaused, !localGenerationActive, !hasUnavailableHistory,
              resetTask == nil, approval == nil, skillDraft == nil else {
            throw NoikosError("Дождитесь завершения текущего действия.")
        }
        var updated = historySnapshot
        let pair = try updated.changeMessage(original, to: text)
        historyPaused = true
        defer { historyPaused = false; historyChange = nil }
        let change = Task { [self, updated] in
            if let store {
                do {
                    let removed = text == nil ? Set(original.attachments.map(\.id)) : []
                    let mirrored = try await store.saveChange(updated, pair: pair, previousCount: items.count,
                                                              removedAttachments: removed)
                    if !mirrored {
                        self.error = "Изменения сохранены. Не удалось обновить резервный индекс."
                    }
                } catch {
                    throw NoikosError("Не удалось сохранить изменения. Проверьте доступ к папке чатов.")
                }
            }
            needsTranscriptProjection = updated.items.contains { $0.removed == true || $0.screenRemarks != nil }
            spokenComments = updated.pendingComments
            forgetScreenFrame()
            items = updated.items
            contextStart = updated.contextStart
            currentScope = updated.currentScope
            memory = updated.memory
            recordUsage(updated.usage, estimated: updated.usageIsEstimate ?? currentScope.hasPrefix("remote."))
            configuration = updated.configuration
            await engine.resetConversation()
        }
        historyChange = change
        try await change.value
    }

    func cleanOldAttachments(in root: URL) async throws -> StorageMaintenance.AttachmentCleanup {
        guard !loadingHistory, historyChange == nil else { throw NoikosError("Дождитесь сохранения чата.") }
        try await pauseHistory(discarding: false)
        defer { resumeHistory() }
        let result = await Task.detached(priority: .utility) {
            StorageMaintenance.cleanOldAttachments(in: root)
        }.value
        // A later edit rewrites both halves of a pair. It must not recreate
        // an expired JPEG from an already open question.
        if !result.detached.isEmpty {
            var updated = items
            for i in updated.indices {
                for j in updated[i].attachments.indices where result.detached.contains(updated[i].attachments[j].id) {
                    updated[i].attachments[j].jpeg = nil
                    updated[i].attachments[j].photoUnavailable = nil
                }
            }
            items = updated
        }
        return result
    }

    func saveForTermination() async throws {
        if let change = historyChange { try await change.value }
        if let resetTask { await resetTask.value }
        // Completed turns already queue their own save. Only streaming text
        // needs an extra checkpoint before we drain and retry failed writes.
        if busy { await saveForBackground() }
        guard let store, !historyPaused, hasTranscript else { return }
        try await store.finishWrites(recovering: historySnapshot)
    }

    func saveForBackground() async {
        if let historyChange {
            try? await historyChange.value
            return
        }
        if let resetTask {
            await resetTask.value
            return
        }
        await withCheckedContinuation { continuation in
            saveChat(changedFrom: max(0, items.count - 1)) { continuation.resume() }
        }
    }

    private var historySnapshot: ChatSnapshot {
        ChatSnapshot(items: items, contextStart: contextStart, currentScope: currentScope,
                     memory: memory, usage: usage, generating: busy, usageIsEstimate: usageIsEstimate, configuration: configuration,
                     pendingComments: spokenComments)
    }

    func saveChat(changedFrom row: Int, completion: (@Sendable () -> Void)? = nil) {
        guard let store, !historyPaused, resetTask == nil, hasTranscript else { completion?(); return }
        store.save(historySnapshot, changedFrom: row) { [weak self] result in
            if case .failure(let failure) = result {
                let message = (failure as? ChatStore.MirrorFailure)?.errorDescription ?? "Не удалось сохранить историю чата."
                Task { @MainActor in
                    if self?.busy == false { self?.error = message }
                }
            }
            completion?()
        }
    }

    // Serialize the transition with periodic saves. A tool must never start while
    // the durable state still says it is waiting for permission.
    func checkpointWrite(row: Int, completed: Bool) async throws {
        guard let store else { return }
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                store.save(historySnapshot, changedFrom: row) { continuation.resume(with: $0) }
            }
        } catch { throw ActionCheckpointFailure(completed: completed) }
    }

    func recordReminder(_ event: ReminderStore.Event, text: String) async throws {
        let row = items.count
        var signal = ChatItem(user: true, text: event.record.title)
        signal.reminderSignal = event.date
        signal.reminderID = event.record.id
        signal.context = signal.historyText
        signal.utcOffset = TimeZone.current.secondsFromGMT(for: signal.createdAt)
        if let remarks = remarksForQuestion {
            signal.screenRemarks = remarks
            needsTranscriptProjection = true
        }
        spokenComments = nil
        items += [signal, ChatItem(user: false, text: text)]
        commentAdded.send()
        try await checkpointWrite(row: row, completed: true)
    }

    // Keep insertion, removal and history indexing private to the session. A running
    // turn can update its response without making the whole transcript writable.
    subscript(response index: Int) -> ChatItem {
        get { items[index] }
        _modify {
            precondition(!items[index].user)
            yield &items[index]
        }
    }

    var historyAvailable: Bool { !historyPaused && !hasUnavailableHistory && resetTask == nil && historyChange == nil }
    func recordUsage(_ tokens: Int, estimated: Bool = false) {
        usageIsEstimate = estimated && tokens > 0
        usage = tokens
    }
    func commitMemory(_ updated: ContextMemory) { memory = updated }
    func stageSkillDraft(_ draft: SkillDraft) { pendingSkillDraft = draft }

    func setActiveSkills(_ skills: [String: ActiveSkill]) {
        active = skills
        updateActiveServers()
    }

    func requestApproval(title: String, detail: String, files: [FolderChanges.File] = [], continuesSearch: Bool = false) async -> Bool {
        await withCheckedContinuation { pending in
            decision = pending
            approval = .init(title: title, detail: detail, files: files, continuesSearch: continuesSearch)
        }
    }


    // A streamed preamble can be discarded when the model chooses a tool.
    private(set) var canStreamVoiceEarly = false

    func setEarlyVoiceStreaming(_ enabled: Bool) { canStreamVoiceEarly = enabled }

    func beginCompaction() { compactingHistory = true }
    func clearCompactionInterruption() { interruptedCompaction = false }
    func endHistoryWork(prioritizingInput: Bool = false) {
        if compactingHistory {
            interruptedCompaction = prioritizingInput
            compactingHistory = false
        }
    }

    func stop() {
        work?.cancel()
        answer(false)
    }

    func answer(_ accepted: Bool) {
        let pending = decision
        decision = nil
        approval = nil
        pending?.resume(returning: accepted)
    }

    var skillImprover: ((String) async throws -> SkillDraft)? {
        guard !localGenerationActive, !catalog.checkingModel, catalog.isRemote || catalog.current != nil else { return nil }
        return { [weak self] request in
            guard let self, !self.localGenerationActive else { throw NoikosError("Сначала завершите текущий ответ.") }
            self.interruptHistory.send()
            self.improvingSkill = true
            defer {
                self.improvingSkill = false
                self.adapters.resumeRefreshIfNeeded()
            }
            let messages = [Turn(role: "system", text: SkillDraft.generationSystemPrompt),
                            Turn(role: "user", text: SkillDraft.generationPrompt(for: request))]
            var options = LocalOptions(contextLimit: self.contextLimit, temperature: 0, maxOutputTokens: 1024)
            let reply: Reply
            if self.catalog.isRemote {
                var profile = self.catalog.remoteProfile
                profile.reasoning = profile.briefReasoning
                options.temperature = nil
                reply = try await RemoteEngine.generate(profile: profile, messages: messages,
                                                         tools: [], options: options, onText: { _ in })
            } else if let model = self.catalog.current {
                options.adapter = try self.adapters.activeAdapter(for: model)
                options.compute = self.computeSettings(for: model)
                reply = try await self.engine.generate(file: model.localURL, family: model.family, messages: messages,
                                                       tools: [], thinking: false, forceTool: false, options: options, onText: { _ in })
            } else { throw NoikosError("Сначала выберите модель.") }
            try Task.checkCancellation()
            return try SkillDraft.parseGenerated(reply.text)
        }
    }

    func didCreateSkill(_ id: String) {
        guard let skill = skills.skills.first(where: { $0.id == id }) else { return }
        let title = skill.title
        let autoSelect = configuration == nil && toolsEnabled && skills.isEnabled(id)
        let note = autoSelect ? "Он выбран для первого сообщения." : "Он будет доступен в новых чатах."
        if let row = items.indices.last, items[row].toolTurns.contains(where: { $0.calls.contains { $0.name == "create_skill" } }) {
            items[row].text = "Навык «" + title + "» сохранён. " + note
            saveChat(changedFrom: row)
        }
        selectedSkill = autoSelect ? id : nil
        selectedGroup = nil
        refreshServers()
    }

    var canRetryWithoutThinking: Bool {
        guard !busy, !loadingHistory, !historyPaused, !hasUnavailableHistory, resetTask == nil,
              draft.isEmpty, attachments.isEmpty, selectedSkill == nil, selectedGroup == nil,
              currentScope == "local", items.count - contextStart >= 2,
              let reply = items.last, reply.ranOutWhileThinking,
              let model = conversationModel, model.sha256 == reply.modelSHA256 else { return false }
        let question = items[items.count - 2]
        guard question.user, question.unavailable != true, !question.context.isEmpty,
              question.attachments.isEmpty else { return false }
        return !localGenerationActive && conversationRemote == nil && conversationSettings.thinking &&
            conversationCapabilities.thinking == .toggle && lastChatMode != .voice &&
            reply.screenInspection != true && question.removed != true && reply.removed != true
    }

    func retryWithoutThinking() {
        guard canRetryWithoutThinking else { return }
        send(retry: true)
    }

    func send(spokenText: String? = nil, fastVoice: Bool = false, voiceSources: VoiceSources? = nil,
              screenControl: ScreenRequestControl? = nil, screenContext: String? = nil, retry: Bool = false) {
        guard !retry || (spokenText == nil && canRetryWithoutThinking) else { return }
        guard !historyPaused, !localGenerationActive, resetTask == nil else { return }
        guard !hasUnavailableHistory else {
            error = "Сохранённая история не открылась. Создайте новый чат, чтобы продолжить."
            return
        }
        let spoken = spokenText != nil
        let sources = spoken ? (configuration?.voiceSources ?? voiceSources ?? conversationVoiceSources) : nil
        let quickReply = spoken && (configuration?.fastVoice ?? fastVoice)
        let role = conversationRole.instructions
        let text = retry ? items[items.count - 2].context :
            (spokenText ?? draft).trimmingCharacters(in: .whitespacesAndNewlines)
        // A global shortcut may start a conversation while a draft is still open.
        // Files and tool choices in the composer belong to that draft.
        let originals = spoken ? [] : attachments
        guard !text.isEmpty || !originals.isEmpty else { return }
        syncModel()
        do {
            if let restored = try restoredLocalModelConfiguration() {
                configuration = restored
                saveChat(changedFrom: items.count)
            }
        } catch {
            self.error = error.localizedDescription
            return
        }
        var profile = conversationRemote
        let features = conversationCapabilities
        let startingTuning = conversationSettings
        var tuning = startingTuning
        if quickReply || retry {
            tuning.thinking = false
            tuning.effort = profile?.reasoningLevels.contains(.none) == true ? .none : .automatic
        }
        switch features.thinking {
        case .effort: profile?.reasoning = tuning.effort
        case .toggle: profile?.reasoning = tuning.thinking ? .medium : RemoteProfile.Reasoning.none
        default: profile?.reasoning = .automatic
        }
        let model = conversationModel
        if configuration == nil, currentScope.hasPrefix("remote."), Self.historyScope(for: profile) != currentScope {
            error = "Исходный сервер чата недоступен."
            return
        }
        guard profile != nil || model != nil else {
            error = configuration == nil ? "Сначала выберите модель." : "Исходная модель чата недоступна."
            return
        }
        guard !checkingConversationModel else {
            error = "Подождите, проверяю возможности модели."
            return
        }
        let usesJoyCaption = model?.family == .joyCaption
        let photoCount = originals.count(where: { $0.jpeg != nil })
        if usesJoyCaption, photoCount > 0, !features.vision {
            error = configuration == nil ? "Подключите модуль зрения JoyCaption в списке моделей."
                : "Этот чат создан без модуля зрения. Для фото начните новый чат с модулем зрения."
            return
        }
        let supportsTools = model.map { features.supportsTools(for: $0.family) } ?? true
        let chatToolsEnabled = conversationToolsEnabled
        let initialSkill = configuration != nil ? conversationPinnedSkill : selectedSkill
        let initialGroup = configuration != nil ? conversationPinnedGroup : selectedGroup
        let skill = supportsTools && chatToolsEnabled ? initialSkill : nil
        let group = supportsTools && chatToolsEnabled ? initialGroup : nil
        let pinnedSkill = spoken ? nil : skill
        let pinnedGroup = spoken ? nil : group
        let localQR = pinnedSkill == "qr" && photoCount > 0
        if !localQR, let model, model.projector != nil, !features.vision, photoCount > 0 {
            error = "Для этой модели нужен модуль зрения. Проверьте его в списке моделей."
            return
        }
        let question: String
        if !text.isEmpty {
            question = text
        } else if usesJoyCaption, photoCount == originals.count {
            question = photoCount == 1 ? LocalPrompt.joyCaptionRequest : LocalPrompt.joyCaptionMultipleImagesRequest
        } else {
            question = localQR ? "Распознай QR-код на фото." : "Разбери вложения."
        }
        let describingPhotos = usesJoyCaption && text.isEmpty && photoCount == originals.count
        let display = describingPhotos ? (photoCount == 1 ? "Опиши фото." : "Опиши фотографии по порядку.") : question
        var item = ChatItem(user: true, text: display, attachments: originals)
        item.utcOffset = TimeZone.current.secondsFromGMT(for: item.createdAt)
        item.analyzesPhotos = features.vision && !localQR
        if localQR { item.localQR = true }
        item.context = question
        if describingPhotos { item.automaticPhotoRequest = true }
        let enabled = supportsTools && chatToolsEnabled && (profile?.tools ?? true)
        let textSkill = conversationSkills.contains { $0.id == pinnedSkill && $0.isAuthored }
        if !enabled && (pinnedGroup != nil || (pinnedSkill != nil && !textSkill)) {
            error = "Включите поддержку инструментов в настройках сервера."
            return
        }
        let adapter: LocalAdapter?
        do {
            adapter = profile == nil ? try conversationAdapter(for: model) : nil
        } catch {
            self.error = error.localizedDescription
            return
        }
        if configuration == nil {
            configuration = captureConfiguration(model: model, remote: conversationRemote, features: features,
                tuning: startingTuning, adapter: adapter, pinnedSkill: skill, pinnedGroup: group,
                voiceSources: sources, fastVoice: spoken ? fastVoice : conversationFastVoice)
        }
        error = nil
        var control = spoken ? screenControl : nil
        if let recentScreenFrame, recentScreenFrame.expires > .now {
            control?.previous = recentScreenFrame
        }
        forgetScreenFrame()
        prepareContext(for: profile)
        if !retry {
            if let remarks = remarksForQuestion {
                item.screenRemarks = remarks
                needsTranscriptProjection = true
            }
            spokenComments = nil
        }
        let request = GenerationRequest(model: model, remote: profile, settings: tuning, capabilities: features,
                                        chatMode: spoken ? .voice : .text,
                                        adapter: adapter, compute: conversationCompute(for: model))
        var answer = ChatItem(user: false)
        if profile == nil {
            answer.modelSHA256 = model?.sha256
            lastChatMode = request.chatMode
        }
        if retry {
            // No new user turn. In particular, keep any later screen remarks pending.
            items[items.count - 1] = answer
        } else {
            items += [item, answer]
            messageSent.send((user: item.id, answer: answer.id))
        }
        if !spoken {
            draft = ""
            attachments = []
            selectedSkill = nil
            selectedGroup = nil
        }
        run { [self] in
            if !localQR && !features.vision && photoCount > 0 {
                items[items.count - 1].status = "Распознаю фото на Mac…"
                let recognition = Task.detached(priority: .userInitiated) {
                    try originals.map { file in
                        try Task.checkCancellation()
                        return try file.recognizingPhoto()
                    }
                }
                let results = try await withTaskCancellationHandler(operation: { try await recognition.value },
                                                                   onCancel: { recognition.cancel() })
                try Task.checkCancellation()
                items[items.count - 2].attachments = results
                saveChat(changedFrom: items.count - 2)
                if results.contains(where: { $0.jpeg != nil && $0.recognized.isEmpty }) {
                    throw NoikosError("Mac не распознал текст или объекты. Выберите модель с поддержкой фото и повторите запрос.")
                }
            }
            try await converse(request, pinnedSkill: pinnedSkill, pinnedGroup: pinnedGroup, allowTools: enabled,
                               voice: sources, role: role, screenControl: control,
                               screenContext: screenContext)
        }
    }

    func prepareContext(for profile: RemoteProfile?) {
        let scope = Self.historyScope(for: profile)
        guard scope != currentScope else { return }
        contextStart = items.count
        currentScope = scope
        lastChatMode = nil
        interruptedCompaction = false
        memory = ContextMemory(start: contextStart)
        recordUsage(0)
    }

    static func historyScope(for profile: RemoteProfile?) -> String {
        profile.map { "remote." + GenerationSettings.key(fileID: "", remote: $0) } ?? "local"
    }

    private func run(_ body: @escaping @MainActor () async throws -> Void) {
        busy = true
        saveChat(changedFrom: items.count - 2)
        if store != nil {
            checkpoint = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    await self?.saveForBackground()
                }
            }
        }
        work = Task {
            let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                                 reason: "Generating a Noikos reply")
            defer {
                ProcessInfo.processInfo.endActivity(activity)
                checkpoint?.cancel()
                checkpoint = nil
                items[items.count - 1].status = nil
                items[items.count - 1].isReasoning = false
                active.removeAll()
                hub.discovered.removeAll()
                hub.setSkillServers([])
                busy = false
                adapters.resumeRefreshIfNeeded()
                if !Task.isCancelled, let pendingSkillDraft { skillDraft = pendingSkillDraft }
                pendingSkillDraft = nil
                work = nil
                saveChat(changedFrom: items.count - 1)
            }
            do { try await body() }
            catch let denied as ToolApprovalDenied where !Task.isCancelled {
                items[items.count - 1].text = denied.localizedDescription
            } catch {
                let row = items.count - 1
                if items[row].hasUnconfirmedWrite {
                    items[row].problem = ToolActivity.unknownResult
                    if Task.isCancelled || error is CancellationError { items[row].markInterrupted(.stopped) }
                } else if let failure = error as? ActionCheckpointFailure {
                    items[row].problem = failure.localizedDescription
                } else if Task.isCancelled || error is CancellationError {
                    items[row].markInterrupted(.stopped)
                } else if case LocalEngineError.outputLimitReached = error {
                    items[row].markInterrupted(.outputLimit)
                } else {
                    items[row].problem = error.localizedDescription
                }
            }
        }
    }

    func rememberScreenFrame(_ frame: ScreenSnapshot.Result, scope: ScreenScope,
                             recognizedText: [String] = [],
                             lifetime: Duration = .seconds(ScreenRequestDefaults.current.look.followUpSeconds)) {
        forgetScreenFrame()
        let expires = ContinuousClock.now + lifetime
        recentScreenFrame = RecentScreenFrame(jpeg: frame.jpeg, scope: scope, windowContext: frame.windowContext,
                                              recognizedText: recognizedText, expires: expires)
        screenExpiry = Task { [weak self] in
            do { try await Task.sleep(until: expires, clock: .continuous) } catch { return }
            self?.forgetScreenFrame()
        }
    }

    func forgetScreenFrame() {
        screenExpiry?.cancel()
        screenExpiry = nil
        recentScreenFrame = nil
    }
}
