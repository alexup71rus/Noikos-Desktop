import CryptoKit
import Foundation

extension ContextMemory {
    static func searchCallIDs(_ turns: [Turn]) -> Set<String> {
        Set(turns.flatMap(\.calls).filter { ToolGroup.web.toolNames.contains($0.name) || $0.name == "kiwix_search" }.map(\.id))
    }

    static func searchResult(_ evidence: SearchEvidence, limit: Int, preceding: [Turn] = [],
                             readingPage: Bool = false) -> String {
        var result = SearchExcerpt(evidence)
        let searchIDs = searchCallIDs(preceding)
        var seen: [String: Set<String>] = [:]
        for turn in preceding where turn.role == "tool" && searchIDs.contains(turn.callID ?? "") {
            guard let prior = SearchExcerpt(text: turn.text) else { continue }
            for source in prior.sources {
                seen[source.id, default: []].formUnion(source.facts.map(SearchExcerpt.normalized))
            }
        }
        let hasSources = !result.sources.isEmpty
        let sources = result.sources.compactMap { source -> SearchExcerpt.Source? in
            var source = source
            // Deduplicate against earlier results, not within the passage:
            // two adjacent records can legitimately share the same label.
            let prior = seen[source.id]
            source.facts.removeAll { prior?.contains(SearchExcerpt.normalized($0)) == true }
            seen[source.id, default: []].formUnion(source.facts.map(SearchExcerpt.normalized))
            return prior == nil || !source.facts.isEmpty ? source : nil
        }
        result.sources = Array(sources.prefix(evidence.pages.isEmpty ? 3 : 5))
        if hasSources && result.sources.isEmpty { result.notes.append("Эти источники уже приведены выше.") }
        return result.render(bytes: readingPage ? WebArticle.budget(limit) : max(1200, limit * 3 / 4))
    }

    static func searchResultForHistory(_ text: String, limit: Int) -> String {
        compactSearchResult(text, bytes: max(720, limit / 4))
    }

    static func compactSearchResult(_ text: String, bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        // Search failures are JSON. Legacy successful searches used plain text.
        guard text.first(where: { !$0.isWhitespace }) != "{" else { return text }
        if let result = SearchExcerpt(text: text) {
            return result.render(bytes: bytes, keepingCitations: true)
        }
        guard !text.contains("\n\n") else { return text }
        return ChatReplay.excerpt(text, bytes: bytes - 3)
    }

    private struct SearchExcerpt {
        struct Source {
            let id: String
            let heading: String
            var facts: [String]
            var host: String? = nil
            var separator: String { heading.hasPrefix("[") ? " | " : "\n" }
            var minimumBytes: Int { facts.first.map { min(90, $0.utf8.count + 1) } ?? 0 }
        }

        let provider: String
        var notes: [String] = []
        var sources: [Source] = []

        init(_ evidence: SearchEvidence) {
            provider = Self.label(evidence.provider, bytes: 100)
            // Keep the UI's page numbers even when a previous call already
            // supplied a particular page. Adjacent rows share one passage.
            for (index, page) in evidence.pages.enumerated() {
                let title = Self.label(page.title, bytes: 144)
                let address = Self.address(page.url)
                let date = (page.savedDateLabel ?? page.published).map { " · " + Self.label($0, bytes: 40) } ?? ""
                // Providers sometimes prepend the same title to the extract.
                let facts = Self.facts(page.snippet ?? "").filter { Self.normalized($0) != Self.normalized(title) }
                sources.append(Source(id: Self.webID(address),
                                      heading: "[\(index + 1)] \(title)\n\(address)\(date)",
                                      facts: facts, host: page.url.host?.lowercased()))
            }
            for article in evidence.articles {
                let name = Self.label(article.title, bytes: 144)
                let archive = Self.label(article.archive, bytes: 100)
                sources.append(Source(id: "kiwix:\(archive)\n\(name)", heading: "Статья: \(name)\nАрхив: \(archive)",
                                      facts: Self.facts(article.text)))
            }
            if sources.isEmpty { notes.append("Совпадений нет.") }
            if !evidence.unavailable.isEmpty {
                notes.append("Недоступны: " + Self.label(evidence.unavailable.joined(separator: ", "), bytes: 240))
            }
        }

        init?(text: String) {
            let blocks = text.components(separatedBy: "\n\n")
            guard blocks.count > 1, let first = blocks.first, !first.contains("\n") else { return nil }
            provider = first
            for block in blocks.dropFirst() {
                let lines = block.split(separator: "\n", omittingEmptySubsequences: false)
                guard let title = lines.first else { continue }
                let provenance = lines.dropFirst().first ?? ""
                if title.prefixMatch(of: #/\[\d+\] /#) != nil, let address = provenance.split(separator: " ").first {
                    let body = lines.dropFirst(2).joined(separator: "\n")
                    sources.append(Source(id: Self.webID(String(address)), heading: "\(title)\n\(provenance)",
                                          facts: body.components(separatedBy: " | ").filter { !$0.isEmpty },
                                          host: URL(string: String(address))?.host?.lowercased()))
                } else if title.hasPrefix("Источник: "), provenance.hasPrefix("Ссылка: ") || provenance.hasPrefix("Домен: ") {
                    let url = provenance.split(separator: " ").dropFirst().first ?? ""
                    sources.append(Source(id: Self.webID(String(url)), heading: "\(title)\n\(provenance)",
                                          facts: Self.facts(lines.dropFirst(2).joined(separator: "\n"))))
                } else if title.hasPrefix("Статья: "), provenance.hasPrefix("Архив: ") {
                    let name = title.dropFirst("Статья: ".count)
                    let archive = provenance.dropFirst("Архив: ".count)
                    sources.append(Source(id: "kiwix:\(archive)\n\(name)", heading: "\(title)\n\(provenance)",
                                          facts: Self.facts(lines.dropFirst(2).joined(separator: "\n"))))
                } else if title.hasPrefix("«"), let separator = title.range(of: "» · ") {
                    let name = title[title.index(after: title.startIndex)..<separator.lowerBound]
                    let archive = title[separator.upperBound...]
                    sources.append(Source(id: "kiwix:\(archive)\n\(name)", heading: String(title),
                                          facts: Self.facts(lines.dropFirst().joined(separator: "\n"))))
                } else if let address = title.components(separatedBy: " · ").dropFirst().first,
                          address.hasPrefix("https://") || address.hasPrefix("http://") || (!address.contains(" ") && address.contains(".")) {
                    sources.append(Source(id: Self.webID(address), heading: String(title),
                                          facts: Self.facts(lines.dropFirst().joined(separator: "\n"))))
                } else if sources.isEmpty {
                    notes.append(block)
                } else {
                    sources[sources.count - 1].facts += Self.facts(block)
                }
            }
            guard !sources.isEmpty else { return nil }
        }

        func render(bytes: Int, keepingCitations: Bool = false) -> String {
            let header = [provider] + notes
            let headerSize = header.joined(separator: "\n\n").utf8.count
            var required = headerSize
            let sources = self.sources.filter { source in
                let cost = source.heading.utf8.count + 2 + source.minimumBytes
                guard keepingCitations || required + cost <= bytes else { return false }
                required += cost
                return true
            }
            let passages = sources.map { $0.facts.joined(separator: $0.separator) }
            // The small retry budget is soft when provenance is expensive.
            // Keep each complete citation and room for one short fact.
            var extra = max(0, bytes - required)
            let hostCounts = sources.compactMap(\.host).reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
            // Results from one site share its allowance when the window is tight.
            let weights = sources.map { 1.0 / Double($0.host.flatMap { hostCounts[$0] } ?? 1) }
            var weightLeft = weights.reduce(0, +)
            var excerpts = Array(repeating: "", count: sources.count)
            let order = sources.indices.sorted { passages[$0].utf8.count < passages[$1].utf8.count }
            for index in order {
                let reserved = sources[index].minimumBytes
                let share = reserved + min(extra, Int(Double(extra) * weights[index] / weightLeft))
                weightLeft -= weights[index]
                guard !passages[index].isEmpty else { continue }
                let value = Self.passage(sources[index], text: passages[index], bytes: share - 1)
                excerpts[index] = "\n" + value
                extra += reserved - (value.utf8.count + 1)
            }
            return (header + sources.indices.map { sources[$0].heading + excerpts[$0] }).joined(separator: "\n\n")
        }

        private static func passage(_ source: Source, text: String, bytes: Int) -> String {
            guard text.utf8.count > bytes else { return text }
            var complete = ""
            for fact in source.facts {
                let next = complete.isEmpty ? fact : complete + source.separator + fact
                guard next.utf8.count <= bytes else { break }
                complete = next
            }
            return complete.isEmpty ? ChatReplay.excerpt(text, bytes: bytes - 3) : complete
        }

        private static func line(_ value: String) -> String {
            value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }

        private static func label(_ value: String, bytes: Int) -> String {
            let value = line(value)
            return value.utf8.count <= bytes ? value : ChatReplay.excerpt(value, bytes: bytes - 3)
        }

        private static func address(_ url: URL) -> String {
            var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
            if let query = parts?.percentEncodedQueryItems {
                let retained = query.filter { item in
                    let name = item.name.lowercased()
                    return !name.hasPrefix("utm_") && name != "gclid" && name != "fbclid"
                }
                if retained.count != query.count { parts?.percentEncodedQueryItems = retained.isEmpty ? nil : retained }
            }
            let address = parts?.string ?? url.absoluteString
            if address.utf8.count <= 240 { return address }
            let hash = SHA256.hash(data: Data(address.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
            return label(url.host ?? "", bytes: 120) + "#" + hash
        }

        private static func facts(_ text: String) -> [String] {
            text.replacingOccurrences(of: #"([.!?…])\h+(?=[\p{Lu}\p{N}«])"#, with: "$1\n", options: .regularExpression)
                .split(whereSeparator: \.isNewline).map { line(String($0)) }.filter { !$0.isEmpty }
        }

        static func normalized(_ fact: String) -> String {
            fact.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
        }

        private static func webID(_ address: String) -> String {
            guard address.hasPrefix("https://") || address.hasPrefix("http://") else { return "web:" + address }
            guard var url = URLComponents(string: address) else { return address }
            url.scheme = nil
            url.host = url.host?.lowercased()
            url.fragment = nil
            return "web:" + (url.string ?? address)
        }
    }

    // The byte budget is advisory. Keep the latest result, call IDs and errors
    // intact while shortening earlier results only in the model's context.
    static func balanceSearchChain(_ turns: inout [Turn], limit: Int) {
        let ids = searchCallIDs(turns)
        guard ids.count > 1 else { return }
        let indices = turns.indices.filter { turns[$0].role == "tool" && ids.contains(turns[$0].callID ?? "") }
        var bytes = indices.reduce(0) { $0 + turns[$1].text.utf8.count }
        let budget = limit * 5 / 4
        for index in indices.dropLast() where bytes > budget {
            let text = turns[index].text
            let compact = searchResultForHistory(text, limit: limit)
            guard compact.utf8.count < text.utf8.count else { continue }
            turns[index].text = compact
            bytes -= text.utf8.count - compact.utf8.count
        }
    }
}
