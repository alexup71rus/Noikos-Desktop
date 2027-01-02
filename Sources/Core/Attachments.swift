import Foundation
import AppKit
import PDFKit
import Vision
import ImageIO
import ZIPFoundation
import UniformTypeIdentifiers

struct Attachment: Identifiable, Codable {
    private(set) var id = UUID()
    let name: String
    let text: String
    var jpeg: Data?
    // Keep a missing image linked to its row even if the user edits its caption.
    var photoUnavailable: Bool?
    var labels: [String] = []
    var usedOCR = false
    var omittedPDFPages = 0
    var recognized: String {
        guard !labels.isEmpty else { return text }
        return text + "\nВозможное содержимое фото (предположение Vision): " + labels.joined(separator: ", ")
    }
    var summary: String {
        if photoUnavailable == true { return "Фото недоступно" }
        if jpeg != nil {
            if !usedOCR { return "Фото" }
            return text.isEmpty ? (labels.isEmpty ? "Фото без текста" : "Фото · Объекты") : "Фото · OCR"
        }
        return "\(text.count.formatted()) симв."
    }

    static func read(_ url: URL) throws -> Self {
        try read(url, recognizeScannedPDF: true)
    }

    static func read(_ url: URL, recognizeScannedPDF: Bool) throws -> Self {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let info = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .contentTypeKey])
        guard info.isRegularFile == true, (info.fileSize ?? Int.max) <= 32_000_000 else {
            throw NoikosError("Выберите файл размером до 32 МБ.")
        }
        let name = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        if info.contentType?.conforms(to: .image) == true {
            return try photo(Data(contentsOf: url), name: name)
        }
        let content: String
        var omittedPDFPages = 0
        switch ext {
        case "xlsx": content = try Workbook.read(url)
        case "pdf":
            let extracted = try pdf(url, recognizeScans: recognizeScannedPDF)
            content = extracted.text
            omittedPDFPages = extracted.omittedPages
        case "rtf": content = try NSAttributedString(url: url, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil).string
        default:
            guard info.contentType?.conforms(to: .text) == true || ["md","txt","csv","tsv","json","yml","yaml","log","xml","swift","py","js","ts","html","css","sql"].contains(ext) else {
                throw NoikosError("Выберите текст, PDF, CSV, TSV, XLSX или изображение.")
            }
            let bytes = try Data(contentsOf: url)
            let encoding: String.Encoding = bytes.starts(with: [0xff, 0xfe]) || bytes.starts(with: [0xfe, 0xff]) ? .utf16 : .utf8
            guard let text = String(data: bytes, encoding: encoding), !text.contains("\0") else {
                throw NoikosError("Текст должен быть в UTF-8 или UTF-16.")
            }
            content = text
        }
        let value = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty || omittedPDFPages > 0 else { throw NoikosError("В файле не найден текст.") }
        guard value.count <= 100_000 else { throw NoikosError("В файле больше 100 000 символов. Прикрепите нужный фрагмент.") }
        return .init(name: name, text: value, omittedPDFPages: omittedPDFPages)
    }

    static func photo(_ data: Data, name: String) throws -> Self {
        guard data.count <= 32_000_000, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1800
              ] as CFDictionary),
              let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else {
            throw NoikosError("Не удалось открыть изображение до 32 МБ.")
        }
        return .init(name: name, text: "", jpeg: jpeg)
    }

    // Decide at send time, after the user has finished choosing a model.
    // The multimodal path never runs Vision or sends its guesses to the model.
    func recognizingPhoto() throws -> Self {
        guard let jpeg, !usedOCR else { return self }
        guard let image = NSBitmapImageRep(data: jpeg)?.cgImage else { throw NoikosError("Не удалось открыть фото.") }
        let text = try Self.recognize(image)
        let classifier = VNClassifyImageRequest()
        try? VNImageRequestHandler(cgImage: image).perform([classifier])
        let labels = (classifier.results ?? []).filter { $0.confidence >= 0.3 }.prefix(6).map(\.identifier)
        var recognized = Self(name: name, text: text, jpeg: jpeg, labels: labels, usedOCR: true)
        recognized.id = id
        return recognized
    }

    private static func recognize(_ image: CGImage) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["ru-RU", "en-US"]
        request.usesLanguageCorrection = true
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }

    static let workbookTextRevision = "xlsx-2"

    static func libraryText(_ url: URL, recognizeScannedPDF: Bool) throws
        -> (contents: String, omittedPDFPages: Int, truncated: Bool) {
        let metadata = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard metadata.isRegularFile == true, (metadata.fileSize ?? Int.max) <= 32_000_000 else {
            throw NoikosError("Выберите файл размером до 32 МБ.")
        }
        let limit = 2 * 1_024 * 1_024
        if url.pathExtension.lowercased() == "pdf" {
            let extracted = try pdf(url, recognizeScans: recognizeScannedPDF, libraryLimit: limit)
            return (extracted.text.trimmingCharacters(in: .whitespacesAndNewlines),
                    extracted.omittedPages, extracted.truncated)
        }
        guard url.pathExtension.lowercased() == "xlsx" else { throw NoikosError("Поддерживаются PDF и XLSX.") }
        let extracted = try Workbook.extract(url, textLimit: limit)
        return (extracted.text.trimmingCharacters(in: .whitespacesAndNewlines), 0, extracted.truncated)
    }

    private static func pdf(_ url: URL, recognizeScans: Bool, libraryLimit: Int? = nil) throws
        -> (text: String, omittedPages: Int, truncated: Bool) {
        guard let document = PDFDocument(url: url), !document.isLocked,
              libraryLimit != nil || document.pageCount <= 60 else {
            throw NoikosError("Нужен PDF без пароля объёмом до 60 страниц.")
        }
        let maximumPages = recognizeScans ? 60 : 2_000
        let pageLimit = libraryLimit == nil ? document.pageCount : min(document.pageCount, maximumPages)
        var result = ""
        var omittedPages = 0
        for index in 0..<pageLimit {
            try Task.checkCancellation()
            guard let page = document.page(at: index) else { continue }
            let text = try autoreleasepool { () throws -> String in
                let existing = (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !existing.isEmpty { return existing }
                guard recognizeScans else {
                    omittedPages += 1
                    return ""
                }
                guard let image = page.thumbnail(of: CGSize(width: 1600, height: 1900), for: .mediaBox).cgImage(forProposedRect: nil, context: nil, hints: nil) else { return "" }
                return try recognize(image)
            }
            if !text.isEmpty { result += "\n[Страница \(index + 1)]\n" + text }
            let limit = libraryLimit ?? 400_000
            if result.utf8.count > limit {
                guard libraryLimit != nil else { throw NoikosError("Слишком много текста в PDF.") }
                return (prefixDocumentText(result, bytes: limit), omittedPages, true)
            }
        }
        return (result, omittedPages, pageLimit < document.pageCount)
    }
}

private func prefixDocumentText(_ text: String, bytes: Int) -> String {
    let utf8 = text.utf8
    guard utf8.count > bytes else { return text }
    var end = utf8.index(utf8.startIndex, offsetBy: bytes)
    while utf8[end] & 0b1100_0000 == 0b1000_0000 { utf8.formIndex(before: &end) }
    return String(decoding: utf8[..<end], as: UTF8.self)
}

// Read only cell content. Formulas use Excel's cached value and are never evaluated.
private final class Workbook: NSObject, XMLParserDelegate {
    private var shared: [String] = []
    private var rows = ""
    private var stringTable = false
    private var value = ""
    private var kind = ""
    private var capturing = false
    private var column = 0
    private var currentColumn = 0
    private var didOverflow = false
    private var reachedTextLimit = false
    private var textLimit = 400_000

    static func read(_ url: URL) throws -> String {
        try extract(url, textLimit: nil).text
    }

    static func extract(_ url: URL, textLimit: Int?) throws -> (text: String, truncated: Bool) {
        let archive = try Archive(url: url, accessMode: .read)
        let workbook = Workbook()
        workbook.textLimit = textLimit ?? 400_000
        var budget = 32_000_000
        func makeParser(_ entry: Entry) throws -> XMLParser {
            guard entry.uncompressedSize <= UInt64(budget) else { throw NoikosError("Слишком большая таблица.") }
            var buffer = Data()
            _ = try archive.extract(entry) { part in
                guard part.count <= budget else { throw NoikosError("Слишком большая таблица.") }
                budget -= part.count
                buffer.append(part)
            }
            let parser = XMLParser(data: buffer)
            parser.shouldProcessNamespaces = true
            parser.shouldResolveExternalEntities = false
            return parser
        }
        func parse(_ entry: Entry) throws {
            let parser = try makeParser(entry)
            parser.delegate = workbook
            let parsed = parser.parse()
            try Task.checkCancellation()
            let finished = parsed && !workbook.reachedTextLimit
            let canUsePrefix = textLimit != nil && workbook.reachedTextLimit
            guard !workbook.didOverflow, finished || canUsePrefix else {
                throw NoikosError("Не удалось прочитать лист XLSX или в нём слишком много ячеек.")
            }
        }
        if let strings = archive["xl/sharedStrings.xml"] {
            workbook.stringTable = true
            try parse(strings)
            workbook.stringTable = false
        }
        let metadata = WorkbookSheets()
        func readMetadata(_ path: String) throws -> Bool {
            guard let entry = archive[path], entry.uncompressedSize <= 1_048_576,
                  let parser = try? makeParser(entry) else { try Task.checkCancellation(); return false }
            parser.delegate = metadata
            let parsed = parser.parse()
            try Task.checkCancellation()
            return parsed
        }
        let namedSheets = try readMetadata("xl/workbook.xml") && readMetadata("xl/_rels/workbook.xml.rels")
            ? metadata.namedSheets : []
        let namedPaths = Set(namedSheets.map(\.path))
        let entries = archive.filter { entry in
            entry.type == .file && (namedPaths.contains(entry.path) ||
                (entry.path.hasPrefix("xl/worksheets/sheet") && entry.path.hasSuffix(".xml")))
        }
        var remaining = Dictionary(entries.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        let ordered = namedSheets.compactMap { sheet in
            remaining.removeValue(forKey: sheet.path).map { (entry: $0, name: sheet.name) }
        }
        let fallback = remaining.values
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            .map { (entry: $0, name: ($0.path as NSString).lastPathComponent) }
        guard !ordered.isEmpty || !fallback.isEmpty else { throw NoikosError("Листы XLSX не найдены.") }
        for sheet in ordered + fallback {
            try Task.checkCancellation()
            workbook.rows += "\n[\(sheet.name)]\n"
            try parse(sheet.entry)
            if workbook.reachedTextLimit { return (prefixDocumentText(workbook.rows, bytes: workbook.textLimit), true) }
        }
        return (workbook.rows, false)
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes attr: [String: String] = [:]) {
        switch name {
        case "row": column = 0
        case "si": value = ""
        case "c":
            value = ""
            kind = attr["t"] ?? ""
            currentColumn = (attr["r"] ?? "").utf8.prefix(3).prefix { 65...90 ~= $0 }.reduce(0) { $0 * 26 + Int($1) - 64 }
        case "v", "t": capturing = true
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { if capturing { value += string } }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        switch name {
        case "v", "t": capturing = false
        case "si" where stringTable: shared.append(value)
        case "row": rows += "\n"
        case "c" where !stringTable:
            let position = max(column + 1, currentColumn)
            rows += String(repeating: " | ", count: max(0, position - max(1, column)))
            column = position
            if kind == "s", let index = Int(value), shared.indices.contains(index) { rows += shared[index] }
            else { rows += value }
        default: break
        }
        if shared.count > 200_000 { didOverflow = true }
        if rows.utf8.count > textLimit { reachedTextLimit = true }
        if didOverflow || reachedTextLimit || Task.isCancelled { parser.abortParsing() }
    }
}

private final class WorkbookSheets: NSObject, XMLParserDelegate {
    private var sheets: [(name: String, relationship: String)] = []
    private var paths: [String: String] = [:]

    var namedSheets: [(name: String, path: String)] {
        sheets.compactMap { sheet in paths[sheet.relationship].map { (sheet.name, $0) } }
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes attr: [String: String] = [:]) {
        switch name {
        case "sheet":
            guard let title = attr["name"], !title.isEmpty,
                  let relationship = attr.first(where: { $0.key.hasSuffix(":id") })?.value else { return }
            sheets.append((title, relationship))
        case "Relationship":
            guard attr["TargetMode"]?.caseInsensitiveCompare("External") != .orderedSame,
                  attr["Type"]?.hasSuffix("/worksheet") == true, let id = attr["Id"],
                  let target = attr["Target"], let path = Self.packagePath(target) else { return }
            paths[id] = path
        default: break
        }
    }

    private static func packagePath(_ target: String) -> String? {
        guard let url = URLComponents(string: target), url.scheme == nil, url.host == nil,
              url.query == nil, url.fragment == nil, !url.path.isEmpty,
              !url.path.contains("\\"), !url.path.contains("\0") else { return nil }
        var components = url.path.hasPrefix("/") ? [] : ["xl"]
        for component in url.path.split(separator: "/") {
            switch component {
            case ".": continue
            case "..":
                guard !components.isEmpty else { return nil }
                components.removeLast()
            default: components.append(String(component))
            }
        }
        return components.isEmpty ? nil : components.joined(separator: "/")
    }
}
