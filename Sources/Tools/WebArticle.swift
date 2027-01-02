import Foundation
import CryptoKit
import Darwin
#if canImport(NoikosSearchKit) && NOIKOS_DOCUMENT_INDEX
import NoikosSearchKit
#endif

struct WebArticle: Sendable {
    let url: URL
    let title: String
    let text: String
    var savedDate: String?
    var images: [String]?
    static let maxBytes = 4 * 1024 * 1024

    static func budget(_ limit: Int) -> Int { min(18_000, max(1_600, limit * 5 / 4)) }


    // This identifier has meaning only within the set of URLs authorized for the current turn.
    static func reference(_ url: URL) -> String {
        ArticleLinks.reference(url)
    }

    static func resolve(_ argument: String, among urls: Set<URL>) -> URL? {
        if let exact = urls.first(where: { $0.absoluteString == argument }) { return exact }
        guard argument.hasPrefix("page-") else { return nil }
        let matches = urls.filter { reference($0) == argument }
        return matches.count == 1 ? matches.first : nil
    }


    static func savedBudget(_ limit: Int) -> Int { min(6500, budget(limit) / 2) }

    func focusedEvidence(bytes: Int, question: String, section: String?, offset: Int?, fresh: Bool = false) throws -> String {
        let start: String.Index
        if let offset {
            guard offset >= 0, let index = text.index(text.startIndex, offsetBy: offset, limitedBy: text.endIndex),
                  index < text.endIndex else { throw NoikosError("Смещение выходит за пределы сохранённой страницы.") }
            start = index
        } else if text.utf8.count <= bytes {
            // A late match should not discard the introduction of a short page.
            start = text.startIndex
        } else {
            start = focusedStart(question: question, section: section)
        }
        let budget = max(128, bytes)
        var used = 0
        var end = start
        var boundary = start
        while end < text.endIndex {
            let next = text.index(after: end)
            let cost = text[end..<next].utf8.count
            guard used + cost <= budget else { break }
            used += cost
            if text[end].isWhitespace, used >= budget * 3 / 4 { boundary = next }
            end = next
        }
        if end < text.endIndex, boundary > start { end = boundary }
        guard end > start else { throw NoikosError("Не удалось выделить фрагмент страницы.") }
        let snippet = String(text[start..<end])
        let shortened = start > text.startIndex || end < text.endIndex
        var row: [String: Any] = ["url": url.absoluteString, "title": title, "snippet": snippet]
        row["savedDate"] = savedDate
        row["images"] = images
        if !fresh {
            let origin = text.distance(from: text.startIndex, to: start)
            row["startOffset"] = origin
            row["revision"] = Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString()
            if end < text.endIndex { row["nextOffset"] = origin + snippet.count }
        }
        let source = fresh ? "Оригинал из интернета" : SearchProvider.noikos.rawValue
        return try toolJSON(["provider": shortened ? source + " · выдержка" : source, "results": [row]])
    }

    private func focusedStart(question: String, section: String?) -> String.Index {
        func words(_ input: String) -> [String] {
            input.lowercased().split { !$0.isLetter && !$0.isNumber }.filter { $0.count >= 3 }.map(String.init)
        }
        func root(_ word: String) -> String { word.count >= 6 ? String(word.prefix(5)) : word }

        let section = section?.prefix(180).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let primary = Set(words(section).map(root))
        let secondary = Set(words(String(question.prefix(480))).map(root))
        guard !primary.isEmpty || !secondary.isEmpty else { return text.startIndex }

        let paragraphs = text.split(whereSeparator: \.isNewline)
        var best = text.startIndex
        var bestScore = 0
        for line in paragraphs {
            // Search long paragraphs in smaller windows so a late match is readable.
            var start = line.startIndex
            while start < line.endIndex {
                let end = line.index(start, offsetBy: 400, limitedBy: line.endIndex) ?? line.endIndex
                let block = String(line[start..<end])
                let roots = Set(words(block).map(root))
                let phrase = !section.isEmpty && block.lowercased().contains(section)
                let score = roots.intersection(primary).count * 8 + roots.intersection(secondary).count
                    + (phrase ? 25 : 0)
                if score > bestScore {
                    bestScore = score
                    best = start
                }
                start = end
            }
        }
        return best
    }

    /// Keep a lead and excerpts throughout a long article, including the conclusion.
    /// Pass whole paragraphs where possible so tables and short headings stay intact.
    func evidence(bytes: Int, offline: Bool = false) throws -> String {
        let shortened = text.utf8.count > bytes
        let snippet = shortened ? Self.excerpts(text, bytes: bytes) : text
        let source = offline ? SearchProvider.noikos.rawValue : "Страница"
        var result: [String: Any] = ["url": url.absoluteString, "title": title, "snippet": snippet]
        result["images"] = images
        result["savedDate"] = savedDate
        return try toolJSON(["provider": shortened ? source + " · выдержки" : source, "results": [result]])
    }

    static func excerpts(_ text: String, bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        let parts = text.split(whereSeparator: \.isNewline).map(String.init)
        var selected = Set<Int>()
        var remaining = bytes
        func take(_ index: Int) {
            let cost = parts[index].utf8.count + 1
            if cost <= remaining, selected.insert(index).inserted { remaining -= cost }
        }
        for i in parts.indices.prefix(2) { take(i) }
        if let last = parts.indices.last { take(last) }
        for i in parts.indices where parts[i].utf8.count < 90 && remaining > bytes / 2 {
            take(i)
        }
        // Spread the rest across sections before filling gaps from the beginning.
        var stride = parts.count / 2
        while stride > 0 {
            for i in Swift.stride(from: stride, to: parts.count, by: stride) { take(i) }
            stride /= 2
        }
        if remaining > bytes / 2 {
            // Long unbroken paragraphs need a word boundary instead.
            let words = text.split(whereSeparator: \.isWhitespace)
            var output = [Substring]()
            var space = bytes
            for word in words {
                guard word.utf8.count + 1 <= space else { break }
                space -= word.utf8.count + 1
                output.append(word)
            }
            if !output.isEmpty { return output.joined(separator: " ") }
            return String(decoding: text.utf8.prefix(max(0, bytes - 3)), as: UTF8.self)
        }
        return selected.sorted().map { parts[$0] }.joined(separator: "\n")
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    static func fetch(_ url: URL) async throws -> Self {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 25
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var target = url
        for _ in 0...4 {
            try Task.checkCancellation()
            let host = try publicHost(target)
            try await checkAddresses(host)
            try Task.checkCancellation()
            var request = URLRequest(url: target)
            request.setValue("text/html, application/xhtml+xml, text/plain", forHTTPHeaderField: "Accept")
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else { throw NoikosError("Сайт не вернул страницу.") }
            if [301, 302, 303, 307, 308].contains(http.statusCode),
               let location = http.value(forHTTPHeaderField: "Location"),
               let next = URL(string: location, relativeTo: target)?.absoluteURL {
                target = next
                continue
            }
            guard http.statusCode == 200 else {
                throw NoikosError("Сайт вернул HTTP \(http.statusCode). Содержимое страницы недоступно.")
            }
            let mime = response.mimeType?.lowercased() ?? ""
            guard ["text/html", "application/xhtml+xml", "text/plain"].contains(mime) else {
                throw NoikosError("По ссылке нет текстовой или HTML-страницы.")
            }
            let tooLarge = NoikosError("Страница больше 4 МБ. Вставьте нужный фрагмент в чат.")
            guard response.expectedContentLength <= maxBytes else { throw tooLarge }
            var data = Data()
            for try await byte in bytes {
                guard data.count < maxBytes else { throw tooLarge }
                if data.count.isMultiple(of: 16384) { try Task.checkCancellation() }
                data.append(byte)
            }
            try Task.checkCancellation()
            let encoding = response.textEncodingName?.lowercased()
            let input = String(data: data, encoding: .utf8) ??
                String(data: data, encoding: encoding == "windows-1251" ? .windowsCP1251 : .isoLatin1)
            guard let input, !input.contains("\0") else { throw NoikosError("Страница не содержит читаемого текста.") }
            let page: (title: String, text: String)
            if mime == "text/plain" { page = (host, input.trimmingCharacters(in: .whitespacesAndNewlines)) }
            else { page = try ArticleText.extract(input) }
            guard !page.text.isEmpty else { throw NoikosError("Нет доступного текста. Вставьте статью в чат.") }
            let images: [String]?
#if canImport(NoikosSearchKit) && NOIKOS_DOCUMENT_INDEX
            images = mime == "text/plain" ? nil : NoikosSearchCore.articleImages(html: input, origin: target)
#else
            images = nil
#endif
            return Self(url: target, title: page.title.isEmpty ? host : String(page.title.prefix(240)),
                        text: page.text, images: images)
        }
        throw NoikosError("Слишком много перенаправлений при чтении страницы.")
    }

    static func publicHost(_ url: URL) throws -> String {
        var ip = in_addr()
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, url.absoluteString.utf8.count <= 4096,
              let host = url.host?.lowercased(), host.contains("."), !host.hasSuffix("."),
              host.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46 }),
              ![".local", ".localhost", ".internal", ".lan", ".home.arpa"].contains(where: host.hasSuffix),
              inet_aton(host, &ip) == 0 else {
            throw NoikosError("Для чтения нужна публичная HTTPS-ссылка на сайт без логина и пароля.")
        }
        return host
    }

    private static func checkAddresses(_ host: String) async throws {
        try await Task.detached(priority: .userInitiated) {
            var head: UnsafeMutablePointer<addrinfo>?
            var hints = addrinfo()
            hints.ai_socktype = SOCK_STREAM
            guard getaddrinfo(host, "443", &hints, &head) == 0, let head else {
                throw NoikosError("Не удалось найти сайт. Проверьте адрес и подключение к интернету.")
            }
            defer { freeaddrinfo(head) }
            var current: UnsafeMutablePointer<addrinfo>? = head
            var destinations = Set<Destination>()
            while let address = current?.pointee {
                guard let socket = address.ai_addr else { throw AddressError.restricted }
                destinations.insert(destination(socket, verifyTunnel: usesSyntheticDNSRoute))
                current = address.ai_next
            }
            try validate(destinations)
        }.value
    }

    enum Destination { case internet, local, synthetic, restricted }

    enum AddressError: LocalizedError {
        case local, synthetic, restricted, mixed

        var errorDescription: String? {
            switch self {
            case .local: "DNS вернул локальный адрес. Чтение по этому адресу заблокировано."
            case .synthetic: "DNS вернул служебный адрес. Не удалось подтвердить маршрут через VPN. Проверьте настройки VPN и DNS."
            case .restricted: "DNS вернул непубличный адрес. Загрузка страницы остановлена."
            case .mixed: "DNS вернул и публичные, и непубличные адреса. Загрузка остановлена. Проверьте настройки DNS или VPN."
            }
        }
    }

    // URLSession may use any of the records. Never discard an unsafe result
    // just because another address for the same name passed the check.
    static func validate(_ addresses: Set<Destination>) throws {
        if addresses == [.internet] { return }
        if addresses.contains(.internet) { throw AddressError.mixed }
        if addresses.contains(.local) { throw AddressError.local }
        if addresses == [.synthetic] { throw AddressError.synthetic }
        throw AddressError.restricted
    }

    // Some tunnels map public names to 198.18.0.0/15. Never open this range on a LAN.
    private static func usesSyntheticDNSRoute(_ target: UnsafePointer<sockaddr>) -> Bool {
        guard Int32(target.pointee.sa_family) == AF_INET else { return false }
        func ipv4(_ socket: UnsafePointer<sockaddr>) -> UInt32 {
            socket.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr.bigEndian }
        }
        let destination = ipv4(target)
        guard syntheticIPv4(destination) else { return false }
        // A connected UDP socket selects the system route without sending a datagram.
        let descriptor = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { return false }
        defer { Darwin.close(descriptor) }
        var source = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard Darwin.connect(descriptor, target, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0,
              withUnsafeMutablePointer(to: &source, { pointer in
                  pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &size) }
              }) == 0, Int32(source.sin_family) == AF_INET else { return false }
        let local = source.sin_addr.s_addr.bigEndian
        guard syntheticIPv4(local), local != destination else { return false }
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let head = interfaces else { return false }
        defer { freeifaddrs(head) }
        let required = UInt32(IFF_UP | IFF_RUNNING | IFF_POINTOPOINT)
        var found = false
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let item = cursor?.pointee {
            defer { cursor = item.ifa_next }
            guard let address = item.ifa_addr, Int32(address.pointee.sa_family) == AF_INET,
                  ipv4(address) == local else { continue }
            // The chosen source must belong exclusively to an active tunnel.
            guard item.ifa_flags & required == required,
                  String(cString: item.ifa_name).hasPrefix("utun") else { return false }
            found = true
        }
        return found
    }

    static func syntheticIPv4(_ address: UInt32) -> Bool {
        address & 0xFFFE_0000 == 0xC612_0000
    }

    static func destination(_ address: UnsafePointer<sockaddr>,
                            verifyTunnel: (UnsafePointer<sockaddr>) -> Bool) -> Destination {
        switch Int32(address.pointee.sa_family) {
        case AF_INET:
            let raw = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            let kind = withUnsafeBytes(of: raw) { destinationIPv4($0[0], $0[1], $0[2]) }
            return kind == .synthetic && verifyTunnel(address) ? .internet : kind
        case AF_INET6:
            let raw = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
            return withUnsafeBytes(of: raw) { p in
                let mapped = p.prefix(10).allSatisfy { $0 == 0 } && p[10] == 255 && p[11] == 255
                let nat64 = p.prefix(12).elementsEqual([0, 100, 255, 155, 0, 0, 0, 0, 0, 0, 0, 0])
                if mapped {
                    // IPv4-mapped sockets use the IPv4 route. NAT64 uses an actual IPv6
                    // route, so the embedded IPv4 address cannot authorize a tunnel.
                    var v4 = sockaddr_in()
                    v4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                    v4.sin_family = sa_family_t(AF_INET)
                    v4.sin_port = in_port_t(443).bigEndian
                    v4.sin_addr.s_addr = p.loadUnaligned(fromByteOffset: 12, as: UInt32.self)
                    return withUnsafePointer(to: &v4) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { destination($0, verifyTunnel: verifyTunnel) }
                    }
                }
                if nat64 { return destinationIPv4(p[12], p[13], p[14]) }
                if p[0] & 0xfe == 0xfc || (p[0] == 0xfe && p[1] & 0xc0 == 0x80) ||
                    (p.prefix(15).allSatisfy { $0 == 0 } && p[15] == 1) { return .local }
                if p.prefix(4).elementsEqual([0x20, 1, 0x0d, 0xb8]) { return .restricted }
                return p[0] & 0xe0 == 0x20 ? .internet : .restricted
            }
        default: return .restricted
        }
    }

    static func destinationIPv4(_ first: UInt8, _ second: UInt8, _ third: UInt8) -> Destination {
        if syntheticIPv4(UInt32(first) << 24 | UInt32(second) << 16) { return .synthetic }
        if first == 10 || first == 127 || (first == 169 && second == 254) ||
            (first == 172 && (16...31).contains(second)) || (first == 192 && second == 168) { return .local }
        if first == 0 || first >= 224 || (first == 100 && (64...127).contains(second)) ||
            (first == 192 && second == 0 && third == 2) || (first == 198 && second == 51 && third == 100) ||
            (first == 203 && second == 0 && third == 113) { return .restricted }
        return .internet
    }
}
