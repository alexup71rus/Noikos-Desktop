import SwiftUI
import UniformTypeIdentifiers

struct RoleMenu: View {
    @EnvironmentObject private var app: ApplicationController
    @ObservedObject var roles: AssistantRoles
    @ObservedObject var chat: ChatSession
    var compact = false
    @State private var showingPrompt = false

    private var title: String {
        let name = chat.conversationRole.name
        guard compact else { return name }
        let shortName = name.count > 14 ? String(name.prefix(13)) + "…" : name
        return "Роль · " + shortName
    }

    var body: some View {
        if let role = chat.configuration?.role {
            Button { showingPrompt = true } label: {
                Label(title, systemImage: "person.crop.circle")
                    .lineLimit(1).truncationMode(.tail)
            }
            .help("Показать промпт роли")
            .accessibilityLabel("Промпт роли «" + role.name + "»")
            .accessibilityIdentifier("SavedChatRole")
            .popover(isPresented: $showingPrompt) { SavedRolePrompt(role: role) }
        } else {
            Menu {
                Picker("Роль", selection: Binding(get: { roles.current.id }, set: { roles.select($0) })) {
                    ForEach(roles.entries) { role in Text(role.name).tag(role.id) }
                }.pickerStyle(.inline).labelsHidden()
                Divider()
                Button("Настроить роли…") { app.openSettings(.general) }
            } label: {
                Label(title, systemImage: "person.crop.circle")
                    .lineLimit(1).truncationMode(.tail)
            }
            .help("Выбрать роль")
            .accessibilityLabel("Роль")
            .accessibilityValue(roles.current.name)
            .accessibilityIdentifier("ChooseRole")
        }
    }
}

struct SavedRolePrompt: View {
    let role: AssistantRole

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(role.name, systemImage: "person.crop.circle")
                .labelStyle(.titleAndIcon).font(.headline)
            ViewThatFits(in: .vertical) {
                instructions.fixedSize(horizontal: false, vertical: true)
                ScrollView { instructions }
            }
            .frame(maxHeight: 280)
        }
        .padding(16).frame(width: 350)
    }

    private var instructions: some View {
        Text(verbatim: role.instructions).textSelection(.enabled).lineSpacing(3)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct RolePreferences: View {
    @ObservedObject var roles: AssistantRoles
    @State private var filePanel = FilePanelHost()
    @State private var managedID: String?
    @State private var editing: AssistantRole?
    @State private var removal: AssistantRole?
    @State private var error: String?

    private var managedRole: AssistantRole {
        roles.entries.first { $0.id == managedID }
            ?? roles.entries.first { $0.id == roles.defaultID }
            ?? .standard
    }

    var body: some View {
        Section {
            HStack {
                Picker("Роль", selection: Binding(get: { managedRole.id }, set: { managedID = $0 })) {
                    ForEach(roles.entries) { role in
                        Text(role.id == roles.defaultID ? role.name + " · по умолчанию" : role.name).tag(role.id)
                    }
                }.accessibilityIdentifier("ManageRole")
                if managedRole.id != roles.defaultID {
                    Button("Сделать основной") { roles.setDefault(managedRole.id) }
                        .accessibilityIdentifier("DefaultRole")
                }
            }
            LabeledContent("Промпт") {
                HStack(spacing: 8) {
                    Button("Изменить…") { editing = managedRole }
                    Button("Новая роль…") { editing = .init(id: UUID().uuidString, name: "", instructions: "") }
                    Menu {
                        Button("Создать копию…") {
                            editing = .init(id: UUID().uuidString, name: "", instructions: managedRole.instructions)
                        }
                        Button("Сохранить как AGENTS.md…", action: export)
                        if managedRole.original == nil {
                            Button("Удалить роль…", role: .destructive) { removal = managedRole }
                        }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Действия с ролью")
                    .background(filePanel)
                }
            }
            Text(managedRole.instructions)
                .foregroundStyle(.secondary).lineLimit(4).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let error { Text(error).foregroundStyle(Color.errorText) }
        } header: {
            Text("Роли")
        }
        .sheet(item: $editing) { role in
            RoleEditor(roles: roles, draft: role)
        }
        .alert("Удалить роль?", isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
               presenting: removal) { item in
            Button("Отмена", role: .cancel) {}
            Button("Удалить", role: .destructive) {
                do {
                    guard roles.entries.contains(item) else { throw NoikosError("Роль изменилась. Выберите её заново.") }
                    try roles.remove(item.id)
                    error = nil
                }
                catch { self.error = error.localizedDescription }
            }
        } message: { item in
            Text("Начатые чаты сохранят свои инструкции.")
        }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "AGENTS.md"
        let instructions = managedRole.instructions
        filePanel.present(panel) { url in
            do { try instructions.write(to: url, atomically: true, encoding: .utf8); error = nil }
            catch { self.error = error.localizedDescription }
        }
    }
}

private struct RoleEditor: View {
    @State private var filePanel = FilePanelHost()
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var roles: AssistantRoles
    @State private var draft: AssistantRole
    @State private var initial: AssistantRole?

    init(roles: AssistantRoles, draft: AssistantRole) {
        self.roles = roles
        _draft = State(initialValue: draft)
        _initial = State(initialValue: roles.entries.first { $0.id == draft.id })
    }

    @State private var makeDefault = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Роль").font(.title2.bold())
            TextField("Название", text: $draft.name).textFieldStyle(.roundedBorder)
            HStack {
                Text("Инструкции").fontWeight(.medium)
                Spacer()
                Button("Загрузить AGENTS.md…") { load() }
            }
            TextEditor(text: $draft.instructions)
                .font(.body).autocorrectionDisabled().scrollContentBackground(.hidden)
                .padding(8).background(.background, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.secondary.opacity(0.3)))
                .frame(minHeight: 170).accessibilityLabel("Инструкции для модели")
            if !roles.entries.contains(where: { $0.id == draft.id }) {
                Toggle("Использовать по умолчанию", isOn: $makeDefault).toggleStyle(.checkbox)
            }
            if let error {
                Text(error).font(.callout).foregroundStyle(Color.errorText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if let original = draft.original {
                    Button("Сбросить") { draft = original; error = nil }.disabled(draft == original)
                }
                Spacer()
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Сохранить", action: requestSave).keyboardShortcut(.defaultAction)
            }
        }
        .frame(width: 460).frame(minHeight: 372).padding(22)
        .background(filePanel)
    }

    private func requestSave() {
        do {
            guard roles.entries.first(where: { $0.id == draft.id }) == initial else {
                throw NoikosError("Роль изменилась. Откройте её заново, чтобы увидеть новую версию.")
            }
            try roles.save(draft)
            if makeDefault { roles.setDefault(draft.id) }
            dismiss()
        } catch { self.error = error.localizedDescription }
    }

    private func load() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .text, .plainText]
        panel.prompt = "Загрузить"
        filePanel.present(panel) { url in
            do {
                draft.instructions = try AssistantRole.readMarkdown(url)
                error = nil
            } catch { self.error = error.localizedDescription }
        }
    }
}
