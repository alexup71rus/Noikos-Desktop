import SwiftUI

struct ModelFolderSettings: View {
    @ObservedObject var catalog: ModelCatalog
    @State private var editing: ModelFolders.Role?
    @State private var path = ""
    @State private var problem: String?

    var body: some View {
        Section {
            row(.models, url: catalog.directory, standard: catalog.usingDefaultModels)
            row(.adapters, url: catalog.adapterDirectory, standard: catalog.usingDefaultAdapters)
            if !catalog.changingFoldersAllowed {
                Text("Для смены папки приостановите загрузку или дождитесь проверки файлов.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            HStack {
                Text("Папки на диске")
                Spacer()
                Button("Обновить") { catalog.refreshDirectories() }
                    .disabled(!catalog.changingFoldersAllowed).controlSize(.small)
            }
        }
        .sheet(item: $editing) { role in
            VStack(alignment: .leading, spacing: 14) {
                Text(role.title).font(.headline)
                Text(role == .models
                     ? "Выберите папку для загрузок. После переноса папки Models укажите здесь её новое расположение."
                     : "Выберите папку для чтения и импорта адаптеров. Ранее сохранённые файлы останутся на месте.")
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    TextField("Полный путь к папке", text: $path)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: path) { _, _ in problem = nil }
                    Button("Обзор…") { browse() }
                }
                if let problem { Text(problem).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
                HStack {
                    Button("По умолчанию") { apply(nil, to: role) }
                    Spacer()
                    Button("Отмена") { editing = nil }.keyboardShortcut(.cancelAction)
                    Button("Применить") {
                        do { apply(try ModelFolders.parse(path), to: role) }
                        catch { problem = error.localizedDescription }
                    }.keyboardShortcut(.defaultAction)
                }
            }.padding(20).frame(width: 530)
        }
    }

    private func row(_ role: ModelFolders.Role, url: URL, standard: Bool) -> some View {
        let accessible = ModelFolders.accessible(url)
        return HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(role.title)
                Text(url.path).lineLimit(1).truncationMode(.middle).font(.caption)
                    .foregroundStyle(.secondary).textSelection(.enabled).help(url.path)
                if !standard && !accessible {
                    Text("Папка недоступна. Подключите диск или измените путь.").font(.caption).foregroundStyle(.orange)
                } else if accessible && !FileManager.default.isWritableFile(atPath: url.path) {
                    Text("Только чтение").font(.caption).foregroundStyle(.orange)
                }
            }
            Spacer(minLength: 4)
            Button { NSWorkspace.shared.open(url) } label: { Image(systemName: "folder") }
                .help("Открыть в Finder").disabled(!accessible)
            Button("Изменить…") {
                path = url.path
                problem = nil
                editing = role
            }.disabled(!catalog.changingFoldersAllowed)
        }.controlSize(.small)
    }

    private func browse() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.showsHiddenFiles = true
        panel.prompt = "Выбрать"
        if let url = try? ModelFolders.parse(path), ModelFolders.accessible(url) { panel.directoryURL = url }
        if panel.runModal() == .OK, let url = panel.url { path = url.path }
    }

    private func apply(_ url: URL?, to role: ModelFolders.Role) {
        do {
            try catalog.chooseDirectory(url, for: role)
            editing = nil
        } catch { problem = error.localizedDescription }
    }
}
