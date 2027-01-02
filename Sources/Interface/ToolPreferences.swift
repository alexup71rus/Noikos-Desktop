import SwiftUI
#if canImport(NoikosSearchKit)
import NoikosSearchKit
#endif

struct SkillServerPreferences: View {
    @ObservedObject var hub: ToolHub

    private var endpoints: [SkillServer] {
        var seen = Set<URL>()
        return hub.registeredSkillServers.filter { seen.insert($0.url).inserted }
    }

    var body: some View {
        if !endpoints.isEmpty {
            Section {
                ForEach(endpoints, id: \.url) { server in
                    VStack(alignment: .leading, spacing: 7) {
                        Toggle(isOn: Binding(get: { hub.isApproved(server) }, set: { hub.setApproval($0, for: server) })) {
                            VStack(alignment: .leading) {
                                Text(server.name)
                                Text(server.displayEndpoint).foregroundStyle(.secondary).font(.caption).textSelection(.enabled)
                            }
                        }
                        .disabled(!hub.mcpEnabled && !hub.isApproved(server))
                        if server.url.scheme?.lowercased() == "https" && hub.isApproved(server) {
                            SecretEditor(provider: "Bearer", saved: ToolSecrets.get(hub.skillSecretAccount(server.url)) != nil) {
                                try hub.setSkillBearer($0, for: server)
                            }
                        }
                    }
                }
            } header: {
                Text("Серверы из навыков")
            } footer: {
                Text("Включайте только знакомые адреса. Разрешение действует для навыков с этим адресом. Каждый вызов потребует отдельного подтверждения.")
            }
        }
    }
}

struct ToolsPreferences: View {
    @ObservedObject var chat: ChatSession
    @ObservedObject var hub: ToolHub

    @State private var langSearchKey = ""
    @State private var braveKey = ""

    var body: some View {
        Form {
            Section {
                Toggle("Использовать инструменты и навыки", isOn: $chat.toolsEnabled)
            } header: {
                if chat.configuration != nil { Text("Новые чаты") }
            }
            Section {
                Toggle("Личные факты", isOn: $hub.factsEnabled)
                Toggle("Документы", isOn: $hub.libraryEnabled)
                Toggle("Знания Kiwix", isOn: $hub.kiwixEnabled)
                Toggle("Серверы MCP", isOn: $hub.mcpEnabled)
            }.disabled(!chat.toolsEnabled)
            Section {
                Group {
                    Toggle("Искать и читать ссылки", isOn: $hub.webEnabled)
                    if hub.webEnabled {
                        Picker("Поиск", selection: $hub.webSearchProvider) {
                            ForEach(hub.searchProviders, id: \.self) { provider in
                                Text(provider.rawValue).tag(provider)
                            }
                        }
#if canImport(NoikosSearchKit)
                        if hub.webSearchProvider == .noikos {
                            Toggle("Дополнять из интернета", isOn: $hub.noikosAllowsFreshRead)
                        }
#endif
                        if hub.webSearchProvider == .duckDuckGo {
                            Toggle("Предпочитать русскоязычные сайты", isOn: $hub.preferRussianSearchDomains)
                        }
                        if hub.webSearchProvider == .langSearch {
                            Toggle("Сначала поиск по сайтам .ru", isOn: $hub.preferRussianSearchDomains)
                            Text("Для кириллицы без фильтра «site:». Если в .ru нет результатов, поиск продолжится по всему интернету.")
                                .font(.caption).foregroundStyle(.secondary)
                            SearchKeyEditor(provider: .langSearch, hub: hub, draft: $langSearchKey, save: hub.setLangSearchKey)
                        }
                        if hub.webSearchProvider == .brave {
                            SearchKeyEditor(provider: .brave, hub: hub, draft: $braveKey, save: hub.setBraveKey)
                        }
                    }
                }.disabled(!chat.toolsEnabled)
#if canImport(NoikosSearchKit)
                NoikosSearchButton(database: hub.searchDatabase)
#else
                Text(hub.webEnabled && hub.webSearchProvider == .noikos
                     ? "Для работы поиска выберите другой провайдер. Индекс и подписки требуют сборки с Noikos Search."
                     : "Для индекса и подписок RSS и Atom нужна сборка с Noikos Search.")
                    .foregroundStyle(.secondary)
#endif
            } header: {
                Text("Интернет")
            } footer: {
                if hub.webEnabled && hub.needsSearchKey(hub.webSearchProvider) {
                    Text("Нужен ключ \(hub.webSearchProvider.rawValue).")
                }
#if canImport(NoikosSearchKit)
                if hub.webEnabled && hub.webSearchProvider == .noikos {
                    Text(hub.noikosAllowsFreshRead
                         ? "Поиск работает по сохранённым страницам. Для загрузки оригинала Noikos спросит разрешение."
                         : "Noikos ищет и читает сохранённые страницы.")
                }
#endif
            }
        }.formStyle(.grouped)
    }
}

private struct SearchKeyEditor: View {
    let provider: SearchProvider
    @ObservedObject var hub: ToolHub
    let draft: Binding<String>
    let save: (String) throws -> Void
    @State private var canCopy = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SecretEditor(provider: provider.rawValue, saved: !hub.needsSearchKey(provider), draft: draft, save: save)
            if canCopy && hub.needsSearchKey(provider) {
                Button("Скопировать ключ \(provider.rawValue) из SuperGem") {
                    do { try hub.copySuperGemKey(provider) }
                    catch { problem = error.localizedDescription }
                }
                .buttonStyle(.link)
                if let problem { Text(problem).font(.caption).foregroundStyle(Color.errorText) }
            }
        }
        .onChange(of: hub.needsSearchKey(provider), initial: true) { _, missing in
            canCopy = missing && ToolSecrets.hasSuperGemKey(provider)
            problem = nil
        }
    }
}

private struct SecretEditor: View {
    let provider: String
    let saved: Bool
    var draft: Binding<String>? = nil
    var save: (String) throws -> Void
    @State private var localKey = ""
    @State private var installed: Bool?
    @State private var confirm = false
    @State private var problem: String?

    private var key: Binding<String> { draft ?? $localKey }

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                SecureField((installed ?? saved) ? "Новый ключ \(provider)" : "Ключ \(provider)", text: key)
                    .textFieldStyle(.roundedBorder)
                Button("Сохранить") { update(key.wrappedValue) }
                    .disabled(key.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if installed ?? saved {
                    Button("Удалить…", role: .destructive) { confirm = true }
                }
            }
            if let problem { Text(problem).font(.caption).foregroundStyle(Color.errorText) }
        }
        .onChange(of: saved) { _, _ in installed = nil }
        .alert("Удалить ключ \(provider) из Noikos?", isPresented: $confirm) {
            Button("Отмена", role: .cancel) {}
            Button("Удалить", role: .destructive) { update("") }
        }
    }

    private func update(_ value: String) {
        do {
            try save(value)
            installed = !value.isEmpty
            problem = nil
            key.wrappedValue = ""
        } catch { problem = error.localizedDescription }
    }
}

struct FactsPreferences: View {
    @ObservedObject var hub: ToolHub
    @ObservedObject private var reminders: ReminderStore

    init(hub: ToolHub) {
        self.hub = hub
        self.reminders = hub.reminders
    }

    @State private var reminderDraft: ReminderDraft?
    @State private var value = ""
    @State private var editing: PersonalFact?
    @State private var removing: PersonalFact?
    @State private var problem: String?
    @FocusState private var writing: Bool

    private var factEditor: some View {
        VStack(alignment: .leading, spacing: 9) {
            TextEditor(text: $value)
                .focused($writing)
                .font(.body)
                .multilineTextAlignment(.leading)
                .scrollContentBackground(.hidden)
                .frame(maxWidth: .infinity, minHeight: 86, alignment: .topLeading)
                .overlay(alignment: .topLeading) {
                    if value.isEmpty {
                        Text("Что нужно запомнить?")
                            .foregroundStyle(.secondary).padding(.leading, 5)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .padding(8)
                .background(.background, in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(writing ? Color.accentForeground : Color.secondary.opacity(0.25), lineWidth: writing ? 2 : 1)
                        .allowsHitTesting(false)
                }
                .accessibilityLabel("Что нужно запомнить?")
                .accessibilityIdentifier("FactEditor")
            HStack {
                Text("\(value.count) / 400")
                    .monospacedDigit().foregroundStyle(value.count > 400 ? Color.errorText : Color.secondary)
                Spacer()
                if editing != nil { Button("Отмена") { clear() } }
                Button("Сохранить") {
                    do {
                        try hub.checkFact(editing)
                        try hub.saveFact(id: editing?.id, text: value)
                        clear()
                    }
                    catch { problem = error.localizedDescription }
                }
                .disabled(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || value.count > 400)
                .accessibilityIdentifier("SaveFact")
            }
        }
        .padding(.vertical, 4)
        .id("fact-editor")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker("Память", selection: $reminders.showsReminders) {
                    Text("Факты").tag(false)
                    Text("Напоминания").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)
                .accessibilityIdentifier("memory.section")

                Spacer()

                if reminders.showsReminders {
                    Button {
                        reminderDraft = ReminderDraft()
                    } label: {
                        Label("Добавить", systemImage: "plus")
                    }
                    .help("Добавить напоминание")
                    .accessibilityIdentifier("reminders.add")
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)

            if reminders.showsReminders {
                ReminderPreferences(store: hub.reminders) { reminderDraft = ReminderDraft(editing: $0) }
            } else {
                ScrollViewReader { reader in
                    facts(reader)
                }
            }
        }
        .sheet(item: $reminderDraft) { draft in
            ReminderEditor(store: hub.reminders, draft: draft)
        }
    }

    private func facts(_ reader: ScrollViewProxy) -> some View {
        Form {
            Section {
                Toggle("Искать и сохранять факты", isOn: $hub.factsEnabled)
            } footer: {
                Text("Факты доступны во всех чатах. Изменения из чата требуют разрешения.")
            }
            Section(editing == nil ? "Новый факт" : "Редактирование") {
                factEditor
                if let problem { Text(problem).foregroundStyle(Color.errorText) }
                if editing == nil, hub.facts.count == ToolHub.factLimit {
                    Text("Память заполнена. Новый факт заменит самый старый.").foregroundStyle(.secondary)
                }
            }
            Section("Сохранено \(hub.facts.count) из \(ToolHub.factLimit)") {
                ForEach(hub.facts) { fact in
                    HStack {
                        Text(fact.text).textSelection(.enabled)
                        Spacer()
                        RoundButton("pencil", "Изменить") {
                            problem = nil
                            editing = fact
                            value = fact.text
                            reader.scrollTo("fact-editor", anchor: .center)
                            writing = true
                        }
                        RoundButton("bell", "Напомнить об этом…") {
                            reminderDraft = ReminderDraft(title: fact.text)
                        }
                        RemoveButton("Удалить факт") { removing = fact }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .alert("Удалить факт?", isPresented: .init(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { fact in
            Button("Отмена", role: .cancel) {}
            Button("Удалить", role: .destructive) {
                do {
                    try hub.checkFact(fact)
                    try hub.deleteFact(fact.id)
                    if fact.id == editing?.id { clear() }
                } catch { problem = error.localizedDescription }
            }
        } message: { fact in Text(fact.text) }
    }

    private func clear() {
        value = ""
        editing = nil
        problem = nil
    }
}
