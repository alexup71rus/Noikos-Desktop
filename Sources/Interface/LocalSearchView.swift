#if canImport(NoikosSearchKit) && NOIKOS_DOCUMENT_INDEX
import Foundation
import NoikosSearchKit
import SwiftUI

@MainActor
struct LocalSearchView: View {
    private let database: URL
    private let folder: DocumentSource?
    @ObservedObject private var hub: ToolHub
    @ObservedObject private var documents: DocumentSources
    @ObservedObject private var kiwix: KiwixStore
    @State private var privateFolder: Bool

    init(hub: ToolHub, folder: DocumentSource? = nil) {
        database = hub.searchDatabase
        self.hub = hub
        documents = hub.documents
        kiwix = hub.kiwix
        self.folder = folder
        _privateFolder = State(initialValue: folder.map { folder in
            !hub.documents.sources.contains { $0.id == folder.id }
        } ?? false)
    }

    var body: some View {
        let documents = self.documents
        let hub = self.hub
        let kiwix = self.kiwix
        let folder = self.folder
        let privateFolder = self.privateFolder
        let selected = Self.permitted(in: documents, folder: folder, privateFolder: privateFolder)
        var revision = Hasher()
        for source in selected {
            revision.combine(source.id)
            revision.combine(source.bookmark)
        }
        let archives = hub.kiwixEnabled ? Set(kiwix.archives.filter(\.enabled).map(\.id)) : []
        let connectFolder: NoikosLocalSearchView.ConnectFolder?
        if folder == nil && !selected.contains(where: { !$0.isLocal }) {
            connectFolder = { url in
                try await documents.add([url], kind: .folder)
                guard documents.sources.contains(where: { $0.enabled && !$0.isLocal }) else {
                    throw NoikosError("Папка уже в источниках. Проверьте её в настройках документов.")
                }
            }
        } else {
            connectFolder = nil
        }
        return NoikosLocalSearchView(database: database, folderName: folder?.displayName,
                                    documentRevision: revision.finalize(), documentsAvailable: !selected.isEmpty,
                                    kiwixArchiveIDs: archives, searchKiwix: { query, scope in
            guard hub.kiwixEnabled else { throw NoikosError("Поиск по Kiwix выключен.") }
            let results = try await kiwix.search(query, allowedArchives: scope)
            guard hub.kiwixEnabled else { throw NoikosError("Поиск по Kiwix выключен.") }
            return NoikosLocalKiwixMatches(entries: results.results.map {
                NoikosLocalKiwixMatch(archive: $0.archive, title: $0.title, text: $0.text)
            }, incomplete: !results.unavailable.isEmpty)
        }, connectFolder: connectFolder) { query, limit in
            let sources = Self.permitted(in: documents, folder: folder, privateFolder: privateFolder)
            let results = try await documents.searchDocuments(query, sources: sources, limit: limit)
            let current = Self.permitted(in: documents, folder: folder, privateFolder: privateFolder)
            let allowed = Set(sources.filter { current.contains($0) }.map(\.id))
            let files = results.files.filter { file in
                file.path.split(separator: "/").first.map { allowed.contains(String($0)) } ?? false
            }
            return NoikosLocalDocumentMatches(files: files.map {
                NoikosLocalDocumentMatch(path: $0.path, source: DocumentSource.displayName(for: $0.path, source: $0.source),
                                         line: $0.line, text: $0.text,
                                         isPicture: ReadOnlyLibrary.isPhotoName($0.path, source: $0.source))
            }, incomplete: results.incomplete, skippedScans: results.skippedScans)
        } readDocument: { match, offset, locate in
            let sources = Self.permitted(in: documents, folder: folder, privateFolder: privateFolder)
            guard let root = match.path.split(separator: "/").first,
                  let source = sources.first(where: { $0.id == root }) else {
                throw NoikosError("Доступ к документу отключён.")
            }
            let line = locate ? (match.line ?? 1) : 1
            let excerpt = locate && match.line != nil ? match.text : ""
            var photo: FileEvidence?
            let json: String
            if privateFolder, let folder {
                json = try await documents.executeInFolder(folder, name: "library_read", path: match.path, query: excerpt,
                                                          offset: offset, cursor: "", resultBytes: 32_768, aroundLine: line, onPhoto: { photo = $0 })
            } else {
                json = try await documents.execute(name: "library_read", path: match.path, query: excerpt,
                                                   offset: offset, resultBytes: 32_768,
                                                   allowedSources: [source.id: source.chatAccessID], aroundLine: line, onPhoto: { photo = $0 })
            }
            guard Self.permitted(in: documents, folder: folder, privateFolder: privateFolder).contains(source) else {
                throw NoikosError("Доступ к документу отключён.")
            }
            if let photo, photo.path == match.path {
                let picture = SearchPicture(fileID: photo.path, name: photo.name, source: match.source) {
                    @MainActor func allowed() -> Bool {
                        Self.permitted(in: documents, folder: folder, privateFolder: privateFolder).contains(source)
                    }
                    guard allowed() else { throw NoikosError("Доступ к фото отключён.") }
                    let data = try await ReadOnlyLibrary.loadPhoto(for: photo, source: source, localURL: documents.localURL)
                    guard allowed() else { throw NoikosError("Доступ к фото отключён.") }
                    return data
                }
                return NoikosLocalDocumentPage(picture: picture)
            }
            let page = try JSONDecoder().decode(Page.self, from: Data(json.utf8))
            guard page.path == match.path else { throw NoikosError("Не удалось подтвердить путь к документу.") }
            return NoikosLocalDocumentPage(text: page.text, offset: page.offset ?? offset, nextOffset: page.next_offset)
        }
    }

    private static func permitted(in documents: DocumentSources, folder: DocumentSource?, privateFolder: Bool) -> [DocumentSource] {
        guard let folder else { return documents.sources.filter(\.enabled) }
        if privateFolder { return documents.canSearchInFolder(folder) ? [folder] : [] }
        return documents.sources.filter { $0.enabled && $0.id == folder.id && $0.bookmark == folder.bookmark && $0.kind == .folder }
    }

    private struct Page: Decodable {
        let path: String
        let text: String
        let offset: Int?
        let next_offset: Int?
    }
}
#endif
