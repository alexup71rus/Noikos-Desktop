import Foundation
#if canImport(NoikosSearchKit) && NOIKOS_DOCUMENT_INDEX
import NoikosSearchKit
#endif

extension ContextMemory {
    static func searchCallIDs(_ turns: [Turn]) -> Set<String> {
        Set(turns.flatMap(\.calls).filter { ToolGroup.web.toolNames.contains($0.name) || $0.name == "kiwix_search" }.map(\.id))
    }

    static func searchResult(_ evidence: SearchEvidence, limit: Int, preceding: [Turn] = [],
                             readingPage: Bool = false, query: String? = nil) -> String {
        let savedCards = !readingPage && evidence.isLocalSearch
        var result = SearchExcerpt(evidence, savedCards: savedCards, query: query)
        if readingPage {
            if let page = evidence.pages.first, let start = page.startOffset, let body = page.snippet,
               let source = result.sources.first {
                let next = page.nextOffset.map { "\nnext_offset: \($0)" } ?? ""
                return "\(result.provider)\n\noffset: \(start)\(next)\n\n\(source.heading)\n\(body)"
            }
            // The reader already bounded this contiguous passage. Preserve headings and table rows.
            if result.sources.count == 1, let body = evidence.pages.first?.snippet,
               body.utf8.count <= WebArticle.savedBudget(limit) {
                result.sources[0].facts = [body]
            }
            return result.render(bytes: WebArticle.budget(limit))
        }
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
        let pages = sources.filter { !$0.id.hasPrefix("kiwix:") }.sorted { $0.titleFit > $1.titleFit }.prefix(5)
        let articles = sources.filter { $0.id.hasPrefix("kiwix:") }.sorted { $0.titleFit > $1.titleFit }.prefix(3)
        // Give each source type space before adding further matches.
        result.sources = Array(pages.prefix(1)) + articles.prefix(1) + pages.dropFirst() + articles.dropFirst()
        if savedCards, !pages.isEmpty, !articles.isEmpty {
            result.sources[1].minimumPassageBytes = 360
            // An exact archive article is stronger evidence than an incidental mention on the web.
            if result.sources[1].titleFit > result.sources[0].titleFit {
                result.sources.swapAt(0, 1)
            }
        }
        if hasSources && result.sources.isEmpty { result.notes.append("Эти источники уже приведены выше.") }
        return result.render(bytes: max(1200, limit * 3 / 4),
                             minimumSources: pages.isEmpty || articles.isEmpty ? 0 : 2)
    }

    static func searchResultForHistory(_ text: String, limit: Int) -> String {
        compactSearchResult(text, bytes: max(720, limit / 4))
    }

    // Keep an exact prefix, including whitespace. The reader counts Swift
    // characters, whereas the context budget is measured in UTF-8 bytes.
    private static func compactSavedPage(_ text: String, bytes: Int) -> String? {
        let blocks = text.split(separator: "\n\n", maxSplits: 2, omittingEmptySubsequences: false)
        guard blocks.count == 3, blocks[1].hasPrefix("offset: "),
              let start = Int(blocks[1].prefix(while: { $0 != "\n" }).dropFirst(8)),
              (0...262144).contains(start) else { return nil }
        let lines = blocks[2].split(separator: "\n", maxSplits: 2, omittingEmptySubsequences: false)
        guard lines.count == 3 else { return nil }
        let header = "\(blocks[0])\n\noffset: \(start)\nnext_offset: "
        let citation = "\n\n\(lines[0])\n\(lines[1])\n"
        let budget = max(64, bytes - header.utf8.count - citation.utf8.count - 6)
        var used = 0
        let prefix = lines[2].prefix { character in
            used += character.utf8.count
            return used <= budget
        }
        guard !prefix.isEmpty, prefix.endIndex != lines[2].endIndex else { return text }
        return header + String(start + prefix.count) + citation + prefix
    }

    static func compactSearchResult(_ text: String, bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        // Search failures are JSON. Legacy successful searches used plain text.
        guard text.first(where: { !$0.isWhitespace }) != "{" else { return text }
        if let page = compactSavedPage(text, bytes: bytes) { return page }
        if var result = SearchExcerpt(text: text) {
            // Older transcripts recorded only the end of the original passage.
            result.notes.removeAll { $0.hasPrefix("next_offset: ") }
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
            var minimumPassageBytes: Int? = nil
            var titleFit = 0
            var minimumBytes: Int {
                if let minimumPassageBytes {
                    return min(minimumPassageBytes, facts.joined(separator: separator).utf8.count + 1)
                }
                return facts.first.map { min(90, $0.utf8.count + 1) } ?? 0
            }
        }

        let provider: String
        var notes: [String] = []
        var sources: [Source] = []

        init(_ evidence: SearchEvidence, savedCards: Bool, query: String?) {
#if canImport(NoikosSearchKit) && NOIKOS_DOCUMENT_INDEX
            let ranking = savedCards ? query.map { NoikosSearchRanking(query: $0) } : nil
#endif
            func titleFit(_ title: String, excerpt: String?, match: String? = nil) -> Int {
#if canImport(NoikosSearchKit) && NOIKOS_DOCUMENT_INDEX
                return ranking?.priority(title: title, excerpt: excerpt ?? "", match: match) ?? 0
#else
                guard savedCards, let query, !query.isEmpty else { return 0 }
                func key(_ value: String) -> String {
                    value.lowercased().replacingOccurrences(of: "ё", with: "е")
                        .replacingOccurrences(of: "\u{301}", with: "")
                        .split(whereSeparator: \.isWhitespace).joined(separator: " ")
                }
                let target = key(query)
                if key(title) == target { return 2 }
                if let end = title.firstIndex(of: "("), key(String(title[..<end])) == target { return 1 }
                return 0
#endif
            }

            provider = Self.label(evidence.provider, bytes: 100)
            // Keep the UI's page numbers even when a previous call already
            // supplied a particular page. Adjacent rows share one passage.
            for (index, page) in evidence.pages.enumerated() {
                let title = Self.label(page.title, bytes: 144)
                let address = savedCards ? WebArticle.reference(page.url) + " · " + Self.label(page.url.host ?? "", bytes: 72) : Self.address(page.url)
                if let offset = page.nextOffset {
                    notes.append("next_offset: \(offset)")
                }
                let date = (page.savedDateLabel ?? page.published).map { " · " + Self.label($0, bytes: 40) } ?? ""
                // Providers sometimes prepend the same title to the extract.
                let facts = Self.facts(page.snippet ?? "").filter { Self.normalized($0) != Self.normalized(title) }
                let passages = savedCards ? Self.cardHint(facts, query: query) : facts
                sources.append(Source(id: Self.webID(address.components(separatedBy: " · ")[0]),
                                      heading: "[\(index + 1)] \(title)\n\(address)\(date)\(savedCards ? page.matchLabel : "")",
                                      facts: passages, host: page.url.host?.lowercased(), titleFit: titleFit(page.title, excerpt: page.snippet, match: page.match)))
            }
            for article in evidence.articles {
                let name = Self.label(article.title, bytes: 640)
                let archive = Self.label(article.archive, bytes: 100)
                sources.append(Source(id: "kiwix:\(archive)\n\(name)", heading: "Статья: \(name)\nАрхив: \(archive)",
                                      facts: Self.facts(article.text), titleFit: titleFit(article.title, excerpt: article.text)))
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

        func render(bytes: Int, keepingCitations: Bool = false, minimumSources: Int = 0) -> String {
            let header = [provider] + notes
            let headerSize = header.joined(separator: "\n\n").utf8.count
            var required = headerSize
            let sources = self.sources.enumerated().compactMap { index, source -> Source? in
                let cost = source.heading.utf8.count + 2 + source.minimumBytes
                guard keepingCitations || index < minimumSources || required + cost <= bytes else { return nil }
                required += cost
                return source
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
                guard next.utf8.count <= bytes else {
                    if source.minimumPassageBytes != nil {
                        let separator = complete.isEmpty ? "" : source.separator
                        let remaining = bytes - complete.utf8.count - separator.utf8.count
                        if remaining >= 100 {
                            complete += separator + ChatReplay.excerpt(fact, bytes: remaining - 3)
                        }
                    }
                    break
                }
                complete = next
            }
            return complete.isEmpty ? ChatReplay.excerpt(text, bytes: bytes - 3) : complete
        }

        static func cardHint(_ facts: [String], query: String?) -> [String] {
            func words(_ text: String) -> [Substring] {
                text.split { !$0.isLetter && !$0.isNumber }.filter { $0.count >= 3 }
            }
            func key(_ word: Substring) -> String { String(word.lowercased().prefix(5)) }

            let terms = Set(words(query ?? "").map(key))
            var best: (fact: String, anchor: String.Index, score: Int)?
            for fact in facts where !terms.isEmpty {
                let matches = words(fact).filter { terms.contains(key($0)) }
                let score = Set(matches.map(key)).count
                if let match = matches.first, score > (best?.score ?? 0) {
                    best = (fact, match.startIndex, score)
                }
            }

            guard let fact = best?.fact ?? facts.first(where: { $0.count >= 55 }) ?? facts.first else { return [] }
            let limit = 130
            guard fact.count > limit else { return [fact] }
            var start = fact.startIndex
            if let anchor = best?.anchor, fact.distance(from: start, to: anchor) > limit - 30 {
                start = fact.index(anchor, offsetBy: -30)
                if let boundary = fact[start..<anchor].firstIndex(where: \.isWhitespace) {
                    start = fact.index(after: boundary)
                }
            }
            let left = start == fact.startIndex ? "" : "…"
            let tail = fact[start...]
            guard tail.count > limit - left.count else { return [left + tail] }
            let prefix = tail.prefix(limit - left.count - 1)
            if let end = prefix.lastIndex(where: \.isWhitespace), prefix.distance(from: prefix.startIndex, to: end) >= 100 {
                return [left + prefix[..<end] + "…"]
            }
            return [left + prefix + "…"]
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
            if address.utf8.count <= 240 {
                return address == url.absoluteString ? address : address + " · " + WebArticle.reference(url)
            }
            return WebArticle.reference(url) + " · " + label(url.host ?? "", bytes: 72)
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
