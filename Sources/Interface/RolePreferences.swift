import SwiftUI
import UniformTypeIdentifiers

struct RoleMenu: View {
    @EnvironmentObject private var app: ApplicationController
    @ObservedObject var roles: AssistantRoles
    var compact = false

    var body: some View {
        Menu {
            Picker("Роль в чате", selection: Binding(get: { roles.current.id }, set: { roles.select($0) })) {
                ForEach(roles.entries) { role in Text(role.name).tag(role.id) }
            }.pickerStyle(.inline)
            Divider()
            Button("Настроить роли…") { app.openSettings(.general) }
        } label: {
            Label(compact ? "Роль · " + roles.current.name : roles.current.name, systemImage: "person.crop.circle")
                .lineLimit(1).truncationMode(.tail)
        }
        .help("Роль в этом чате · " + roles.current.name)
        .accessibilityLabel("Роль в чате")
        .accessibilityValue(roles.current.name)
        .accessibilityIdentifier("ChooseRole")
    }
}

struct RolePreferences: View {
    @ObservedObject var roles: AssistantRoles
    @State private var filePanel = FilePanelHost()
    @State private var editing: AssistantRole?
    @State private var removal: AssistantRole?
    @State private var error: String?

    var body: some View {
        Section {
            Picker("В этом чате", selection: Binding(get: { roles.current.id }, set: { roles.select($0) })) {
                ForEach(roles.entries) { role in Text(role.name).tag(role.id) }
            }.accessibilityIdentifier("CurrentRole")
            Picker("Для новых чатов", selection: Binding(get: { roles.defaultID }, set: roles.setDefault)) {
                ForEach(roles.entries) { role in Text(role.name).tag(role.id) }
            }.accessibilityIdentifier("DefaultRole")
            LabeledContent("Инструкции · AGENTS.md") {
                HStack(spacing: 8) {
                    Button("Изменить…") { editing = roles.current }
                    Button("Новая роль…") { editing = .init(id: UUID().uuidString, name: "", instructions: "") }
                    Menu {
                        Button("Создать копию…") {
                            editing = .init(id: UUID().uuidString, name: "", instructions: roles.current.instructions)
                        }
                        Button("Сохранить как AGENTS.md…", action: export)
                        if roles.current.original == nil {
                            Button("Удалить роль…", role: .destructive) { removal = roles.current }
                        }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Действия с ролью")
                    .background(filePanel)
                }
            }
            Text(roles.current.instructions)
                .foregroundStyle(.secondary).lineLimit(4).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let error { Text(error).foregroundStyle(Color.errorText) }
        } header: {
            Text("Роли агента")
        } footer: {
            Text("Роль применяется со следующего сообщения или нового разговора в GPT Live.")
        }
        .sheet(item: $editing) { role in
            RoleEditor(roles: roles, draft: role)
        }
        .alert("Удалить роль?", isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
               presenting: removal) { item in
            Button("Отмена", role: .cancel) {}
            Button("Удалить", role: .destructive) {
                do { try roles.remove(item.id); error = nil }
                catch { self.error = error.localizedDescription }
            }
        } message: { item in
            Text("В чатах с ролью «\(item.name)» будет использоваться роль по умолчанию.")
        }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "AGENTS.md"
        let instructions = roles.current.instructions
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
    @State var draft: AssistantRole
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
            Text(error ?? "Изменения применятся ко всем чатам с этой ролью. Не добавляйте пароли и ключи.")
                .font(.callout).foregroundStyle(error == nil ? Color.secondary : Color.errorText)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if let original = draft.original {
                    Button("Сбросить") { draft = original; error = nil }.disabled(draft == original)
                }
                Spacer()
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Сохранить") {
                    do {
                        try roles.save(draft)
                        roles.select(draft.id)
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
            }
        }
        .frame(width: 460, height: 372).padding(22)
        .background(filePanel)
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
