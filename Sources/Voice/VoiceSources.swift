import Foundation

/// A chat's voice skills. Dictation and typed messages keep their normal permissions.
struct VoiceSources: Codable, Equatable {
    var web = true
    var knowledge = true
    var memory = false
    var documents = false
    var skills = false
    var weather = true
    // Older conversations predate hands-free reminders.
    var reminderAccess: Bool? = nil
    var reminders: Bool {
        get { reminderAccess ?? true }
        set { reminderAccess = newValue }
    }
    // Frozen at chat creation. nil identifies older chats without a saved choice.
    // Revoking live access always wins over a saved permission.
    var screen: Bool?

    private static let key = "dialogue.sources"

    static func load(from defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: key) else { return Self() }
        return (try? JSONDecoder().decode(Self.self, from: data)) ?? Self()
    }

    func save(to defaults: UserDefaults) {
        defaults.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }

    func permitsRead(_ name: String) -> Bool {
        switch name {
        case "web_search", "web_read": web
        case "kiwix_search": knowledge
        case "fact_search": memory
        case "library_list", "library_search", "library_read": documents
        default: false
        }
    }

    @MainActor
    func permits(_ binding: SkillBinding, runtime: SkillRuntime) -> Bool {
        guard binding.declaration.native, binding.destination == nil,
              runtime.library.isBundled(binding.owner) else { return false }
        if binding.owner == "reminders" {
            if binding.spec.name == "reminder_add" { return reminders }
            guard reminders else { return false }
        }
        guard !binding.mutates else { return false }
        if runtime.hub.isBuiltInWeather(binding, skills: runtime.library) { return weather }
        return skills && ["exchange_rates", "reminder_list"].contains(binding.spec.name)
    }

    @MainActor
    func tools(in runtime: SkillRuntime) -> [ToolSpec] {
        let sources = runtime.hub.specs().filter { permitsRead($0.name) }
        let native = runtime.bindings.filter { permits($0, runtime: runtime) }.map(\.spec)
        return sources + native
    }

    // Avoid offering a skill whose dependencies would restore a disabled source.
    @MainActor
    func excludes(_ info: SkillInfo) -> Bool {
        guard skills, info.servers.isEmpty else { return true }
        if info.id == "reminders" && !reminders { return true }
        return info.uses.contains { name in
            if name == "weather" { return !weather }
            if name == "reminder_list" { return !reminders }
            if name == "exchange_rates" { return false }
            return !permitsRead(name)
        }
    }
}

// One instance per GPT Live connection. Never pass the chat history or a
// model-supplied identifier to the live cancellation callback.
@MainActor
final class LiveReminderReceipt {
    var saved: (receipt: ReminderReceipt, chatID: UUID?)?
}

extension ChatSession {
    func liveReminderHandler(in scope: LiveReminderReceipt? = nil) -> (@MainActor @Sendable (String, String) async -> String)? {
        guard liveReminderBinding != nil else { return nil }
        return { [weak self] id, json in
            do {
                try Task.checkCancellation()
                guard let self, let binding = self.liveReminderBinding,
                      let arguments = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
                    return #"{"error":"Напоминание недоступно."}"#
                }
                let call = ToolCall(id: id, name: binding.spec.name, arguments: arguments)
                let chatID = self.items.isEmpty ? nil : self.folderSessionID
                let output = try await binding.invoke(call, hub: self.hub, chatID: chatID)
                scope?.saved = output.reminder.map { ($0, chatID) }
                return output.text
            } catch {
                return (try? toolJSON(["error": error.localizedDescription])) ?? #"{"error":"Не удалось создать напоминание."}"#
            }
        }
    }

    func liveReminderUndoHandler(in scope: LiveReminderReceipt) -> (@MainActor @Sendable () async -> String)? {
        guard liveReminderBinding != nil else { return nil }
        return { [weak self] in
            guard let self, self.liveReminderBinding != nil, let saved = scope.saved,
                  saved.chatID == nil || saved.chatID == self.folderSessionID else {
                return #"{"error":"В этом разговоре нет напоминания для отмены."}"#
            }
            scope.saved = nil
            do {
                return try self.hub.nativeSkills.reminders.undo(saved.receipt, chatID: saved.chatID).text
            } catch {
                return (try? toolJSON(["error": error.localizedDescription])) ?? #"{"error":"Не удалось отменить напоминание."}"#
            }
        }
    }

    private var liveReminderBinding: SkillBinding? {
        guard conversationToolsEnabled, historyAvailable, !loadingHistory,
              let binding = withConversationSkills({ runtime.binding("reminder_add") }),
              conversationVoiceSources.permits(binding, runtime: runtime) else { return nil }
        return binding
    }
}
