import SwiftUI
#if canImport(NoikosSearchKit) && NOIKOS_DOCUMENT_INDEX
import NoikosSearchKit
#endif

/// Groups verified tool output without interpreting the assistant's message text.
struct ChatPageSections {
    let read: [SearchPage]
    let found: [SearchPage]
    let articlesFirst: Bool
    private let secondaryPages: Set<ChatPageSource>

    init(sources: [SearchPage], activities: [ToolActivity]) {
        typealias Source = ChatPageSource
        var opened = Set<Source>()
        var searched: [SearchPage] = []
        var readings: [SearchPage] = []
        var preferArticles: Bool?
        var secondary = Set<Source>()
        var primary = Set<Source>()
        for activity in activities where !activity.failed {
            guard let evidence = activity.search else { continue }
            if Self.isRead(activity) {
                readings += evidence.pages.filter { Source($0).isWeb && opened.insert(Source($0)).inserted }
            } else {
                searched += evidence.pages
                if preferArticles == nil { preferArticles = evidence.articlesFirst }
                if evidence.articlesFirst == true {
                    secondary.formUnion(evidence.pages.map(Source.init))
                } else {
                    primary.formUnion(evidence.pages.map(Source.init))
                }
            }
        }
        articlesFirst = preferArticles == true
        secondaryPages = secondary.subtracting(primary)
        read = readings
        var seen = opened
        found = (searched + sources).filter { Source($0).isWeb && seen.insert(Source($0)).inserted }
    }

    static func isRead(_ activity: ToolActivity) -> Bool {
        activity.name == "web_read" || activity.name == "Чтение страницы" || activity.name == ToolActivity.label("web_read")
    }
}

private struct ChatPageSource: Hashable {
    let url: URL
    let isSaved: Bool

    init(_ page: SearchPage) {
        url = page.url
        isSaved = page.savedDate != nil
    }

    var isWeb: Bool {
        guard let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = url.host, !host.isEmpty else { return false }
        return url.user == nil && url.password == nil
    }
}

struct ChatPageLink<Label: View>: View {
    let page: SearchPage
    let database: URL
    @ViewBuilder let label: () -> Label
    @State private var selectedCopy: SearchPage?

    var body: some View {
        let source = ChatPageSource(page)
        if source.isWeb {
            if source.isSaved {
                Button { selectedCopy = page } label: { label() }
                    .buttonStyle(.plain)
                    .accessibilityHint("Открывает сохранённую копию")
                    .sheet(item: $selectedCopy) { copy in
                        NavigationStack {
                            reader(copy)
                                .toolbar {
                                    ToolbarItem(placement: .cancellationAction) {
                                        Button("Готово") { selectedCopy = nil }
                                    }
                                }
                        }
#if os(macOS)
                        .frame(minWidth: 480, idealWidth: 680, minHeight: 360, idealHeight: 560)
#endif
                    }
            } else {
                Link(destination: page.url, label: label)
            }
        }
    }

    @ViewBuilder
    private func reader(_ page: SearchPage) -> some View {
#if canImport(NoikosSearchKit) && NOIKOS_DOCUMENT_INDEX
        SavedArticleView(database: database, url: page.url, title: page.title,
                         excerpt: page.match == "title" ? nil : page.snippet,
                         startOffset: page.startOffset, revision: page.revision)
#else
        VStack(spacing: 14) {
            ContentUnavailableView("Копия недоступна", systemImage: "doc.questionmark",
                                   description: Text("Эта сборка не поддерживает просмотр сохранённых страниц."))
            Link("Открыть оригинал", destination: page.url)
                .accessibilityHint("Требуется интернет")
        }
        .padding()
        .navigationTitle("Сохранённая копия")
#endif
    }
}

#if canImport(NoikosSearchKit) && NOIKOS_DOCUMENT_INDEX
extension ChatPageSections {
    /// Prefer the pages actually read. A weak search hit should never
    /// illustrate an unrelated answer just because it happened to have photos.
    var pictures: [SearchPicture] {
        let pages = read.isEmpty ? found.filter {
            $0.match != "partial" && !secondaryPages.contains(ChatPageSource($0))
        } : read
        let titles = pages.filter { $0.match == "title" }
        let candidates = read.isEmpty && !titles.isEmpty ? titles : pages
        var pictures: [SearchPicture] = []
        var seen = Set<String>()
        for page in candidates {
            guard let addresses = page.images else { continue }
            for address in addresses.prefix(6) where seen.insert(address).inserted {
                if let picture = SearchPicture(address: address, title: page.title) {
                    pictures.append(picture)
                    if pictures.count == 12 { return pictures }
                }
            }
        }
        return pictures
    }

    var gallery: some View { SearchGallery(pictures) }
}

private struct ChatFilePictures: View {
    @ObservedObject var chat: ChatSession
    @ObservedObject var hub: ToolHub
    @ObservedObject var documents: DocumentSources
    let files: [FileEvidence]

    var body: some View {
        let photos = files.compactMap { file -> SearchPicture? in
            guard let photo = file.photo, chat.canShowPhoto(file) else { return nil }
            let identity = file.id + ":" + photo.version.base64EncodedString()
            return SearchPicture(fileID: identity, name: file.name,
                                 source: DocumentSource.displayName(for: file.path, source: file.source)) { [weak chat] in
                guard let chat else { throw CancellationError() }
                return try await chat.photoData(for: file)
            }
        }
        SearchGallery(photos)
            .id(photos.map(\.id))
        if photos.count < files.count {
            Label("Источник фото недоступен", systemImage: "photo.badge.exclamationmark")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct ChatFileGallery: View {
    let chat: ChatSession?
    let item: ChatItem

    var body: some View {
        if let chat, let files = item.fileEvidence?.filter({ $0.photo != nil }), !files.isEmpty {
            ChatFilePictures(chat: chat, hub: chat.hub, documents: chat.hub.documents, files: files)
                .id(ObjectIdentifier(chat))
        }
    }
}
#endif
