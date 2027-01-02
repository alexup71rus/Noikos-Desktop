import SwiftUI
import UniformTypeIdentifiers

/// The selection belongs to this chat. Picking a system folder never adds a
/// global source, and selecting a library entry does not copy its permissions.
struct ChatFolderMenu: View {
    @ObservedObject var chat: ChatSession
    @ObservedObject var documents: DocumentSources
    let choose: () -> Void

    var body: some View {
        let sources = documents.sources.filter { $0.kind == .folder && $0.enabled }
        if sources.isEmpty {
            Button("Выбрать папку…", systemImage: "folder.badge.plus") { choose() }
        } else {
            Menu("Папка чата", systemImage: "folder") {
                Button("Выбрать папку…", systemImage: "folder.badge.plus") { choose() }
                Divider()
                ForEach(sources) { source in
                    Button(source.displayName,
                           systemImage: chat.selectedFolder == source ? "checkmark" : "folder") {
                        chat.selectFolder(source)
                    }
                    .disabled(documents.unavailable.contains(source.id))
                }
            }
        }
    }
}

struct ChatFolderBadge: View {
    @ObservedObject var chat: ChatSession
    @ObservedObject var documents: DocumentSources
    let choose: () -> Void
    var remote: Bool

    var body: some View {
        if let folder = chat.chatFolder {
            let available = chat.selectedFolder != nil && !documents.unavailable.contains(folder.id)
            HStack(spacing: 0) {
                Menu {
                    Text(folder.name)
                    if available {
                        if remote { Text("Фрагменты получит сервер") }
                        if chat.canOfferEdits {
                            Picker("Доступ", selection: Binding(
                                get: { folder.allowsEdits }, set: chat.setFolderEditing
                            )) {
                                Text("Только чтение").tag(false)
                                Text("Изменения с подтверждением").tag(true)
                            }
                            .pickerStyle(.inline)
                        } else {
                            Text("Только чтение · инструменты недоступны")
                        }
                        Divider()
                    }
                    Button("Сменить папку…", systemImage: "folder") { choose() }
                    Button("Убрать из чата", systemImage: "minus.circle") { chat.updateFolder(nil) }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: available ? (folder.allowsEdits && chat.canOfferEdits ? "pencil" : "folder.fill") : "exclamationmark.triangle.fill")
                            .foregroundStyle(available ? Color.accentColor : Color.orange)
                        Text(available ? folder.name : "Нет доступа · " + folder.name)
                            .fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        if remote && available { Image(systemName: "cloud").foregroundStyle(.secondary) }
                        Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                    }
                    .padding(.leading, 12).padding(.trailing, 5)
                    .frame(minHeight: Self.size)
                    .contentShape(Rectangle())
                }
                #if os(macOS)
                .menuStyle(.button).menuIndicator(.hidden)
                #endif
                .buttonStyle(.plain)
                .disabled(chat.busy)
                .accessibilityLabel("Папка чата, " + folder.name)
                .accessibilityValue(available ? (folder.allowsEdits && chat.canOfferEdits ? "Изменения с подтверждением" : "Только чтение") : "Нет доступа")
                .accessibilityIdentifier("chatFolder")
                #if canImport(NoikosSearchKit) && NOIKOS_DOCUMENT_INDEX
                if available, let source = chat.selectedFolder {
                    LocalSearchButton(hub: chat.hub, folder: source)
                }
                #endif
                Button {
                    chat.updateFolder(nil)
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        .frame(width: Self.size, height: Self.size).contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(chat.busy)
                .accessibilityLabel("Убрать папку из чата")
            }
            .font(.subheadline)
            .background(Color.accentColor.opacity(0.09), in: .rect(cornerRadius: 13))
        }
    }

    #if os(iOS)
    static let size: CGFloat = 44
    #else
    static let size: CGFloat = 28
    #endif
}

#if canImport(NoikosSearchKit) && NOIKOS_DOCUMENT_INDEX
struct LocalSearchButton: View {
    let hub: ToolHub
    var folder: DocumentSource?
    @State private var searching = false
    @State private var hovering = false

    private var title: String { folder == nil ? "Поиск" : "Найти в папке" }

    var body: some View {
        let size = folder == nil ? 32 : ChatFolderBadge.size
        Button {
            searching = true
        } label: {
            Image(systemName: "magnifyingglass")
                .font(.system(size: folder == nil ? 15 : 14, weight: .medium))
                .frame(width: size, height: size)
                .background(.primary.opacity(hovering ? 0.085 : 0), in: Circle())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(title)
        .accessibilityIdentifier(folder == nil ? "localSearch" : "folderSearch")
        #if os(macOS)
        .keyboardShortcut(folder == nil ? KeyboardShortcut("k", modifiers: .command) : nil)
        .help(folder == nil ? "Поиск  ⌘K" : title)
        #else
        .help(title)
        #endif
        .sheet(isPresented: $searching) { LocalSearchView(hub: hub, folder: folder) }
    }
}
#endif

struct FileSources: View {
    let item: ChatItem

    var body: some View {
#if canImport(NoikosSearchKit) && NOIKOS_DOCUMENT_INDEX
        let files = item.fileEvidence?.filter { $0.photo == nil } ?? []
#else
        let files = item.fileEvidence ?? []
#endif
        if let first = files.first {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(files) { file in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(file.relativePath).fontWeight(.semibold).textSelection(.enabled)
                            Text(subtitle(file)).font(.caption).foregroundStyle(.secondary)
                            Text(file.text).font(.callout).textSelection(.enabled)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if file.id != files.last?.id { Divider() }
                    }
                }
                .padding(.vertical, 8)
            } label: {
                Label {
                    HStack(spacing: 5) {
                        Text(first.name).lineLimit(1).truncationMode(.middle)
                        if files.count > 1 { Text("+\(files.count - 1)").fontWeight(.semibold) }
                    }
                } icon: { Image(systemName: "doc.text") }
                .font(.subheadline)
            }
            .accessibilityIdentifier("fileEvidence")
            .padding(.vertical, 5)
        }
        if let receipts = item.fileReceipts, !receipts.isEmpty {
            Label {
                Text(verbatim: receipts.joined(separator: "\n"))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            } icon: { Image(systemName: "folder") }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("fileReceipts")
        }
        if let note = item.fileSearchNote {
            Text(note).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func subtitle(_ file: FileEvidence) -> String {
        [DocumentSource.displayName(for: file.path, source: file.source),
         file.read ? "Чтение файла" : "Фрагмент из поиска",
         file.line.map { "строка \($0)" } ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
