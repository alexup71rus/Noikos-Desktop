import SwiftUI

struct ModelFolderSettings: View {
    @State private var filePanel = FilePanelHost()
    @ObservedObject var catalog: ModelCatalog
    @State private var expanded = false
    @State private var editing: ModelFolders.Role?
    @State private var path = ""
    @State private var problem: String?

    var body: some View {
        Section {
            DisclosureGroup(isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 10) {
                    row(.models, url: catalog.directory, standard: catalog.usingDefaultModels)
                    Divider()
                    row(.adapters, url: catalog.adapterDirectory, standard: catalog.usingDefaultAdapters)
                    HStack {
                        Button { catalog.refreshDirectories() } label: {
                            Label("Проверить папки", systemImage: "arrow.clockwise")
                        }
                        .disabled(!catalog.changingFoldersAllowed)
                        .controlSize(.small)
                        if catalog.scanningFolder {
                            ProgressView().controlSize(.small)
                        }
                    }
                    if !catalog.changingFoldersAllowed {
                        Text("Для смены папки приостановите загрузку или дождитесь проверки файлов.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 8)
            } label: {
                HStack {
                    Text("Папки на диске")
                    if !expanded && catalog.directoryOffline {
                        Spacer(minLength: 4)
                        Label("Папка моделей недоступна", systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(Color.warningText)
                    }
                }
            }
            if !catalog.scanningFolder && !catalog.folderIssues.isEmpty {
                DisclosureGroup("Проблемы при проверке GGUF (\(catalog.folderIssues.count))") {
                    Text(catalog.folderIssues.joined(separator: "\n")).font(.caption).textSelection(.enabled)
                }
            }
        }
        .sheet(item: $editing) { role in
            VStack(alignment: .leading, spacing: 14) {
                Text(role.title).font(.headline)
                Text(role == .models
                     ? "Выберите папку с моделями. SuperGem найдёт GGUF в ней и подпапках и будет сохранять новые загрузки сюда."
                     : "Выберите папку для чтения и импорта адаптеров. Ранее сохранённые файлы останутся на месте.")
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    TextField("Полный путь к папке", text: $path)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: path) { _, _ in problem = nil }
                    Button("Обзор…") { browse() }
                }
                if let problem { Text(problem).foregroundStyle(Color.errorText).fixedSize(horizontal: false, vertical: true) }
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
            .background(filePanel)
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
                    Text("Папка недоступна. Подключите диск или измените путь.").font(.caption).foregroundStyle(Color.warningText)
                } else if accessible && !FileManager.default.isWritableFile(atPath: url.path) {
                    Text("Только чтение").font(.caption).foregroundStyle(Color.warningText)
                }
            }
            Spacer(minLength: 4)
            Button { NSWorkspace.shared.open(url) } label: { Image(systemName: "folder") }
                .help("Открыть в Finder").accessibilityLabel("Открыть в Finder").disabled(!accessible)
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
        filePanel.present(panel) { path = $0.path }
    }

    private func apply(_ url: URL?, to role: ModelFolders.Role) {
        do {
            try catalog.chooseDirectory(url, for: role)
            editing = nil
        } catch { problem = error.localizedDescription }
    }
}
