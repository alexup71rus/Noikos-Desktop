import SwiftUI
import UniformTypeIdentifiers

/// A document stays in the conversation until the user exports a copy.
/// HTML can also be added to the offline gallery under its stable identity.
struct CreationView: View {
    let value: ChatCreation
    @ObservedObject var saved: ChatCreationLibrary
    #if os(macOS)
    @EnvironmentObject private var app: ApplicationController
    let chatID: UUID
    var quick = false
    #else
    @Environment(\.artifactStateScope) private var scope
    @Environment(\.artifactStateStore) private var store
    var height: CGFloat = 0
    var expanded = false
    var toggle: (() -> Void)?
    #endif
    #if os(macOS)
    @State private var filePanel = FilePanelHost()
    #else
    @State private var exporting = false
    private var exportType: UTType { value.kind == .html ? .html : .noikosMarkdown }
    #endif
    @State private var showing = false
    @State private var failure: String?

    private var existing: ChatCreation? { saved.cards.first { $0.id == value.id } }
    private var current: Bool { existing?.revision == value.revision }
    private var fileName: String {
        let name = value.title.components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: "-")
        let safe = name.trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespaces))
        let base = String(safe.prefix(58))
        return base.isEmpty ? "Noikos" : base
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let artifact = value.artifact {
                #if os(iOS)
                ArtifactView(artifact: artifact, viewportHeight: height, expanded: expanded, toggleExpansion: toggle)
                    .id(artifact.id)
                #else
                ChatArtifactCard(card: artifact, chatID: chatID, quick: quick)
                #endif
            } else {
                Button { showing = true } label: {
                    VStack(alignment: .leading, spacing: 9) {
                        HStack(alignment: .firstTextBaseline, spacing: 9) {
                            Image(systemName: "doc.richtext").foregroundStyle(.tint)
                            Text(verbatim: value.title).font(.headline).fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                            Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(.secondary)
                        }
                        if let preview = documentPreview {
                            Text(verbatim: preview).font(.callout)
                                .foregroundStyle(.secondary).lineLimit(3)
                        }
                    }
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14).background(.secondary.opacity(0.08), in: .rect(cornerRadius: 16))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("openChatDocument")
            }
            HStack(spacing: 10) {
                if value.kind == .html {
                    Button(action: save) {
                        Label(current ? "Сохранено" : existing == nil ? "В карточки" : "Обновить в карточках",
                              systemImage: current ? "checkmark" : existing == nil ? "square.grid.2x2" : "arrow.triangle.2.circlepath")
                    }
                    .buttonStyle(.bordered).disabled(current)
                    .accessibilityIdentifier("saveChatCard")
                } else {
                    Button("Сохранить файл…", systemImage: "square.and.arrow.down") { export() }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("exportDocument")
                }
                Spacer(minLength: 0)
                Menu {
                    if value.kind == .html {
                        Button("Сохранить HTML…", systemImage: "square.and.arrow.down") { export() }
                        Button("Исходник", systemImage: "chevron.left.forwardslash.chevron.right") { showing = true }
                    }
                    Button(value.kind == .html ? "Скопировать HTML" : "Скопировать Markdown", systemImage: "doc.on.doc") {
                        #if os(iOS)
                        UIPasteboard.general.string = exportContents
                        #else
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(exportContents, forType: .string)
                        #endif
                    }
                } label: {
                    Image(systemName: "ellipsis").frame(width: ChatFolderBadge.size, height: ChatFolderBadge.size)
                        .contentShape(Rectangle())
                }
                #if os(macOS)
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                #endif
                .accessibilityLabel("Действия с файлом")
            }
            .font(.subheadline)
        }
        .sheet(isPresented: $showing) {
            NavigationStack {
                ScrollView {
                    Group {
                        if value.kind == .html {
                            Text(verbatim: exportContents).font(.system(.callout, design: .monospaced))
                        } else {
                            #if os(iOS)
                            RichMessage(source: value.content)
                            #else
                            AnswerText(text: value.content, quick: false)
                            #endif
                        }
                    }
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(18)
                }
                .navigationTitle(value.title)
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { showing = false } } }
            }
            #if os(macOS)
            .frame(minWidth: 430, idealWidth: 580, minHeight: 320, idealHeight: 510)
            #endif
        }
        #if os(macOS)
        .background(filePanel)
        #else
        .fileExporter(isPresented: $exporting, document: ExportDocument(text: exportContents),
                      contentType: exportType, defaultFilename: fileName) { result in
            if case .failure(let error) = result { failure = error.localizedDescription }
        }
        #endif
        .alert("Не удалось сохранить", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("Закрыть") { failure = nil }
        } message: { Text(failure ?? "") }
    }

    private var exportContents: String { value.artifact?.html ?? value.content }

    /// Keep Markdown source available for copying, but show an ordinary
    /// short paragraph in the chat, even for headings and table-first notes.
    private var documentPreview: String? {
        var lines = [String]()
        let edges = CharacterSet(charactersIn: "#| ").union(.whitespaces)
        for raw in value.content.prefix(600).split(whereSeparator: \.isNewline) {
            var line = raw.trimmingCharacters(in: edges)
            if line.isEmpty || line.allSatisfy({ "-|:~` ".contains($0) }) || line.hasPrefix("```") { continue }
            if line.contains("|") {
                line = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                    .joined(separator: " · ")
            }
            if let parsed = try? AttributedString(markdown: line, options: .init(interpretedSyntax: .inlineOnly)) {
                line = String(parsed.characters)
            }
            if !line.isEmpty, line != value.title { lines.append(line) }
            if lines.count == 3 { break }
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private func export() {
        #if os(macOS)
        let panel = NSSavePanel()
        let suffix = value.kind == .html ? ".html" : ".md"
        panel.nameFieldStringValue = fileName.lowercased().hasSuffix(suffix) ? fileName : fileName + suffix
        panel.canCreateDirectories = true
        let text = exportContents
        filePanel.present(panel) { url in
            do { try text.write(to: url, atomically: true, encoding: .utf8) }
            catch { failure = error.localizedDescription }
        }
        #else
        exporting = true
        #endif
    }

    private func save() {
        do {
            try saved.save(value)
            #if os(macOS)
            app.closeSavedCard(value)
            let scope = ArtifactStateScope.chat(chatID)
            let store = app.workspace.artifactStateStore
            #else
            guard let scope else { return }
            #endif
            guard let html = value.artifact?.presentationHTML else { return }
            let revision = ArtifactStateAdapters.revision(of: html, in: scope)
            let destination = ArtifactStateScope.standalone(value.standaloneID)
            if let state = store.read(scope.key(for: value.revision), revision: revision) {
                store.save(state, for: destination.key(for: value.revision),
                           revision: ArtifactStateAdapters.revision(of: html, in: destination))
            }
        } catch { failure = error.localizedDescription }
    }
}

#if os(iOS)
private extension UTType {
    static var noikosMarkdown: UTType { UTType(filenameExtension: "md", conformingTo: .plainText) ?? .plainText }
}

private struct ExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.html, .noikosMarkdown] }
    private let data: Data
    init(text: String) { data = Data(text.utf8) }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}
#endif
