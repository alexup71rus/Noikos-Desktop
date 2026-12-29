import Foundation

struct KiwixBook: Codable, Identifiable, Equatable, Sendable {
    let title: String
    let summary: String
    let name: String
    let flavour: String
    let language: String
    let category: String
    let date: String
    let indexed: Bool
    let size: Int64
    let metalink: URL
    var id: String { metalink.lastPathComponent }
    var series: String { name + "|" + flavour }

    var caption: String {
        if name == "wikipedia_ru_top" { return "Википедия · 50 000 статей" }
        if name == "wikipedia_ru_all" { return "Википедия · Все статьи" }
        if name == "wikivoyage_ru_all" { return "Викигид · Путешествия" }
        return title
    }
    var edition: String {
        switch flavour {
        case "nopic": "Без картинок"
        case "mini": "Кратко"
        case "maxi": "С картинками"
        default: flavour
        }
    }
    var priority: Int {
        let priority = ["wikipedia_ru_top|mini", "wikipedia_ru_top|nopic", "wikipedia_ru_all|mini", "wikipedia_ru_all|nopic",
                        "wikivoyage_ru_all|nopic", "wiktionary_ru_all|nopic", "wikipedia_ru_computer|nopic"]
        return priority.firstIndex(of: series) ?? 100
    }
    var label: String { [caption, edition].filter { !$0.isEmpty }.joined(separator: " · ") }
    var issue: String { date.split(separator: "-").reversed().joined(separator: ".") }
}

struct KiwixPage {
    var books: [KiwixBook] = []
    var languages: [String: String] = [:]
    var total = 0
    var next = 0
}

struct KiwixDownload: Codable {
    let book: KiwixBook
    let size: Int64
    let digest: String
    let mirrors: [URL]
}

enum KiwixCatalog {
    private static let base = URL(string: "https://opds.library.kiwix.org/catalog/v2/")!

    static func page(language: String, query: String = "", start: Int = 0) async throws -> KiwixPage {
        let url = try entriesURL(language: language, query: query, start: start)
        return try parse(await fetch(url))
    }

    static func entriesURL(language: String, query: String, start: Int) throws -> URL {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var items = [URLQueryItem(name: "count", value: "500"), URLQueryItem(name: "start", value: String(start))]
        if !language.isEmpty { items.append(.init(name: "lang", value: language)) }
        if !query.isEmpty { items.append(.init(name: "q", value: query)) }
        var parts = URLComponents(url: base.appending(path: "entries"), resolvingAgainstBaseURL: false)
        parts?.queryItems = items
        // OPDS decodes an unescaped plus as a space (e.g. C++).
        let encoded = parts?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        parts?.percentEncodedQuery = encoded
        guard let url = parts?.url else { throw SuperGemError("Не удалось составить запрос к каталогу Kiwix.") }
        return url
    }

    static func languages() async throws -> [String: String] {
        try parse(await fetch(base.appending(path: "languages"))).languages
    }

    static func download(_ book: KiwixBook) async throws -> KiwixDownload {
        try parseMetalink(await fetch(book.metalink), book: book)
    }

    private static func fetch(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("SuperGemDesktop/1.0 (macOS)", forHTTPHeaderField: "User-Agent")
        let data: Data, response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch let error as URLError where error.code != .cancelled {
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                throw SuperGemError("Проверьте подключение к интернету и повторите запрос.")
            case .timedOut:
                throw SuperGemError("Kiwix не успел ответить. Повторите запрос.")
            default:
                throw SuperGemError("Не удалось подключиться к Kiwix. Попробуйте позже.")
            }
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              data.count <= 12 * 1024 * 1024 else { throw SuperGemError("Kiwix не вернул данные каталога. Повторите позже.") }
        return data
    }

    static func parse(_ data: Data) throws -> KiwixPage {
        let reader = CatalogXML()
        try reader.read(data)
        guard reader.root == "feed" else { throw SuperGemError("Некорректный ответ каталога Kiwix.") }
        if reader.page.books.isEmpty && reader.page.languages.isEmpty &&
            (reader.entries > 0 || reader.page.next < reader.page.total) {
            throw SuperGemError("Kiwix вернул каталог, но ссылки на архивы не удалось прочитать.")
        }
        return reader.page
    }

    // Both formats identify the same release. Always fetch its Metalink first
    // for the exact length, SHA-256 and mirrors, including for direct ZIM links.
    static func metalinkURL(for href: String) -> URL? {
        guard let url = URL(string: href), url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), ["lb.download.kiwix.org", "download.kiwix.org"].contains(host),
              url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              !url.hasDirectoryPath else { return nil }
        if url.lastPathComponent.hasSuffix(".zim.meta4") { return url }
        if url.lastPathComponent.hasSuffix(".zim") { return url.appendingPathExtension("meta4") }
        return nil
    }

    // Older OPDS feeds round the length to the nearest KiB.
    static func parseMetalink(_ data: Data, book: KiwixBook) throws -> KiwixDownload {
        let reader = CatalogXML()
        try reader.read(data)
        let expected = book.metalink.deletingPathExtension().lastPathComponent
        guard reader.root == "metalink", reader.fileName == expected, reader.size > 0, book.size > 0,
              abs(reader.size - book.size) < 1024, reader.digest.utf8.count == 64,
              reader.digest.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw SuperGemError("Не удалось проверить сведения о выпуске. Обновите каталог Kiwix.")
        }
        let fallback = book.metalink.deletingPathExtension()
        var seen: Set<URL> = [fallback]
        let mirrors = reader.mirrors.filter { $0.lastPathComponent == expected && seen.insert($0).inserted }
        return KiwixDownload(book: book, size: reader.size, digest: reader.digest, mirrors: Array(mirrors.prefix(3)) + [fallback])
    }
}

private final class CatalogXML: NSObject, XMLParserDelegate {
    var page = KiwixPage()
    private(set) var entries = 0
    private var acquisition: (url: URL, length: Int64)?
    private var isSubsection = false
    private var bookIDs = Set<String>()
    var root = ""
    var fileName = ""
    var size: Int64 = 0
    var digest = ""
    var mirrors: [URL] = []
    private var stack: [String] = []
    private var value = ""
    private var attributes: [String: String] = [:]
    private var fields: [String: String] = [:]

    func read(_ data: Data) throws {
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = self
        guard parser.parse(), stack.isEmpty else { throw SuperGemError("Не удалось прочитать данные Kiwix.") }
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        let key = elementName.split(separator: ":").last.map(String.init) ?? elementName
        if stack.isEmpty { root = key }
        if stack == ["feed"], key == "entry" {
            fields = [:]
            acquisition = nil
            isSubsection = false
        }
        if stack == ["feed", "entry"], key == "link", attributeDict["rel"] == "subsection" {
            isSubsection = true
        }
        if stack == ["feed", "entry"], key == "link", acquisition == nil,
           let type = attributeDict["type"]?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased(),
           type == "application/x-zim" || type == "application/metalink4+xml",
           let href = attributeDict["href"], let url = KiwixCatalog.metalinkURL(for: href),
           let length = Int64(attributeDict["length"] ?? ""), length > 0 {
            acquisition = (url, length)
        }
        if stack == ["metalink"], key == "file" {
            // Never mix the name, hash and mirrors of different releases.
            guard fileName.isEmpty, let name = attributeDict["name"], !name.isEmpty else {
                parser.abortParsing()
                return
            }
            fileName = name
        }
        stack.append(key)
        attributes = attributeDict
        value = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { value.append(string) }
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) { value += String(decoding: CDATABlock, as: UTF8.self) }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard let key = stack.popLast() else { return }
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if stack == ["feed", "entry"] { fields[key] = text }
        if stack == ["feed"] {
            switch key {
            case "totalResults": page.total = max(Int(text) ?? 0, 0)
            case "startIndex": page.next = max(Int(text) ?? 0, 0)
            case "entry":
                entries += 1
                addEntry()
            default: break
            }
        }
        if stack.isEmpty, key == "feed" {
            guard page.next <= Int.max - entries else { parser.abortParsing(); return }
            page.next += entries
            if page.total == 0 { page.total = page.next }
        }
        if stack == ["metalink", "file"] {
            switch key {
            case "size": size = Int64(text) ?? 0
            case "hash" where attributes["type"] == "sha-256": digest = text.lowercased()
            case "url":
                if let url = URL(string: text), url.scheme == "https", url.host != nil,
                   url.user == nil, url.password == nil { mirrors.append(url) }
            default: break
            }
        }
    }

    private func addEntry() {
        guard let title = fields["title"], !title.isEmpty else { return }
        if fields["name"] == nil, acquisition == nil, isSubsection || fields["link"] == nil,
           let code = fields["language"], !code.isEmpty {
            page.languages[code] = title
            return
        }
        guard let name = fields["name"], !name.isEmpty, let (url, length) = acquisition,
              bookIDs.insert(url.lastPathComponent).inserted else { return }
        page.books.append(KiwixBook(title: title, summary: fields["summary"] ?? "", name: name,
                                    flavour: fields["flavour"] ?? "", language: fields["language"] ?? "",
                                    category: fields["category"] ?? "", date: String((fields["updated"] ?? "").prefix(7)),
                                    indexed: fields["tags"]?.contains("_ftindex:yes") == true, size: length, metalink: url))
    }
}
