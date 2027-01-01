import SwiftUI
import UniformTypeIdentifiers

struct SourcesPreferences: View {
    private struct Picker {
        let kind: DocumentSource.Kind
        var replacing: String?

        var types: [UTType] { kind == .folder ? [.folder] : [.data] }
    }

    @ObservedObject var hub: ToolHub
    @ObservedObject var sources: DocumentSources
    @State private var choosing = false
    @State private var picker: Picker?
    @State private var problem: String?
    @State private var adding = false

    var body: some View {
        Form {
            Section {
                Toggle("Чтение документов", isOn: $hub.libraryEnabled)
            } footer: {
                Text("Noikos ищет и читает файлы только в подключённых источниках. Отключение источника сохраняет файлы на диске.")
            }
            Section("Источники") {
                ForEach(sources.sources) { source in
                    HStack {
                        Toggle(isOn: Binding(get: { source.enabled }, set: {
                            do { try sources.setEnabled($0, id: source.id) }
                            catch { problem = error.localizedDescription }
                        })) {
                            Label {
                                Text(source.isLocal ? "Папка Noikos" : source.name)
                                    .lineLimit(1).truncationMode(.middle)
                            } icon: {
                                Image(systemName: source.kind == .folder ? "folder" : "doc.text")
                                    .foregroundStyle(Color.accentForeground)
                            }
                        }.toggleStyle(.checkbox)
                        if sources.unavailable.contains(source.id) {
                            Image(systemName: "exclamationmark.triangle")
                                .foregroundStyle(Color.warningText)
                                .help("Источник недоступен")
                                .accessibilityLabel("Источник недоступен")
                        }
                        Spacer()
                        if source.isLocal {
                            Button("Показать в Finder") {
                                do {
                                    try ReadOnlyLibrary.createDefault()
                                    NSWorkspace.shared.open(ReadOnlyLibrary.defaultURL)
                                } catch { problem = error.localizedDescription }
                            }
                        } else {
                            if sources.unavailable.contains(source.id) {
                                Button("Выбрать заново…") { choose(source.kind, replacing: source.id) }
                                    .disabled(adding)
                            }
                            RoundButton("minus.circle", "Убрать из списка") {
                                do { try sources.remove(source.id) } catch { problem = error.localizedDescription }
                            }
                            .disabled(adding)
                        }
                    }
                }
                HStack {
                    Button("Добавить папку…") { choose(.folder) }
                    Button("Добавить файлы…") { choose(.file) }
                    if adding { ProgressView().controlSize(.small) }
                }.disabled(adding)
                if let problem { Text(problem).foregroundStyle(Color.errorText) }
            }
        }
        .formStyle(.grouped)
        .task { await sources.refresh() }
        .fileImporter(isPresented: $choosing, allowedContentTypes: picker?.types ?? [.data],
                      allowsMultipleSelection: picker?.replacing == nil) { response in
            guard let picker else { return }
            self.picker = nil
            adding = true
            Task {
                defer { adding = false }
                do { try await sources.add(response.get(), kind: picker.kind, replacing: picker.replacing) }
                catch let error as CocoaError where error.code == .userCancelled { return }
                catch { problem = error.localizedDescription }
            }
        }
    }

    private func choose(_ kind: DocumentSource.Kind, replacing: String? = nil) {
        picker = Picker(kind: kind, replacing: replacing)
        problem = nil
        choosing = true
    }
}

struct KnowledgePreferences: View {
    @ObservedObject var hub: ToolHub
    @ObservedObject var store: KiwixStore
    @State private var choosing = false
    @State private var browsing = false
    @State private var deleting: KiwixArchive?
    @State private var cancelling: UUID?

    var body: some View {
        Form {
            Section {
                Toggle("Поиск по архивам Kiwix", isOn: $hub.kiwixEnabled)
            } footer: {
                Text("Добавьте энциклопедию или другой архив ZIM, чтобы искать информацию без интернета. При импорте Noikos создаст свою копию.")
            }
            Section {
                if store.syncingUSB {
                    HStack {
                        ProgressView().controlSize(.small)
                        VStack(alignment: .leading) {
                            Text(store.status)
                            if !store.currentTitle.isEmpty {
                                Text(store.currentTitle).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button("Остановить") { store.cancel() }.disabled(!store.canCancel)
                    }
                } else if let plan = store.usbPlan {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(plan.summary).monospacedDigit()
                        HStack {
                            Button("Скопировать") { store.confirmUSB() }.buttonStyle(.borderedProminent)
                            Button("Отмена") { store.dismissUSBPlan() }
                        }
                    }
                } else {
                    Button("Синхронизировать с iPhone", systemImage: "cable.connector") { store.compareUSB() }
                        .accessibilityIdentifier("KiwixUSBSync")
                        .disabled(store.busy)
                    if let message = store.usbMessage { Text(message).foregroundStyle(.secondary) }
                    if let error = store.usbError { Text(error).foregroundStyle(Color.errorText) }
                }
            } footer: {
                Text("Подключите iPhone кабелем и оставьте Noikos открытым. После сверки можно скопировать недостающие архивы в обе стороны. Нужен Xcode на Mac.")
            }
            Section("Архивы на Mac") {
                ForEach(store.archives) { archive in
                    HStack {
                        Toggle(isOn: Binding(get: { archive.enabled }, set: { store.setEnabled($0, for: archive.id) })) {
                            VStack(alignment: .leading) {
                                Text(archive.source)
                                Text(ModelFile.format(archive.size) + (archive.indexed ? "" : " · Поиск по заголовкам"))
                                    .foregroundStyle(.secondary).font(.caption)
                            }
                        }.toggleStyle(.checkbox)
                        Spacer()
                        RemoveButton("Удалить архив") { deleting = archive }
                    }.disabled(store.syncingUSB)
                }
                if store.busy && !store.syncingUSB {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(store.currentTitle)
                        HStack {
                            Text(store.status)
                            Spacer()
                            if let progress = store.progress {
                                Text(progress, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                            }
                        }.foregroundStyle(.secondary)
                        if let progress = store.progress {
                            ProgressView(value: progress)
                        } else if !store.canContinue {
                            ProgressView().progressViewStyle(.linear)
                        }
                        if let note = store.transferNote { Text(note).font(.caption) }
                        HStack {
                            if store.canPause { Button("Пауза") { store.pause() } }
                            if store.canContinue {
                                Button(store.canResume ? "Продолжить" : "Скачать заново") { store.continueDownload() }
                            }
                            if store.canCancel { Button("Отменить…") { cancelling = store.job } }
                        }
                    }
                }
                if let error = store.error { Text(error).foregroundStyle(Color.errorText) }
                HStack {
                    Button("Импорт ZIM…") { choosing = true }
                    Button("Каталог Kiwix…") { browsing = true }
                }.disabled(store.busy)
            }
        }
        .formStyle(.grouped)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [UTType(filenameExtension: "zim") ?? .data]) { result in
            do { store.importArchive(try result.get()) }
            catch let error as CocoaError where error.code == .userCancelled { return }
            catch { store.error = error.localizedDescription }
        }
        .sheet(isPresented: $browsing) { ArchiveBrowser(store: store) }
        .alert("Отменить добавление архива?", isPresented: .init(get: { cancelling != nil }, set: { if !$0 { cancelling = nil } }),
               presenting: cancelling) { id in
            Button("Оставить", role: .cancel) {}
            Button("Отменить и удалить копию", role: .destructive) { store.cancel(ifCurrent: id) }
        } message: { _ in Text("Noikos удалит только незавершённую копию.") }
        .alert("Удалить копию с Mac?", isPresented: .init(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
               presenting: deleting) { archive in
            Button("Отмена", role: .cancel) {}
            Button("Удалить", role: .destructive) { store.remove(archive) }
        } message: { archive in Text(archive.source) }
    }
}
