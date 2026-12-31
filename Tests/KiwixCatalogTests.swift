import XCTest
@testable import NoikosDesktop

final class KiwixCatalogTests: XCTestCase {
    func testPropertyQueryPrefersSubjectWithoutDisplacingWholeTitles() {
        let titles = ["Длина", "Волга", "Масса", "Венера", "Массаи", "Плотность", "Вода"]
        XCTAssertEqual(ZIMReader.rankedTitles(titles, query: "длина Волги"), ["Волга"])
        XCTAssertEqual(ZIMReader.rankedTitles(titles, query: "масса венеры"), ["Венера"])
        XCTAssertEqual(ZIMReader.rankedTitles(titles, query: "плотность воды"), ["Вода"])
        XCTAssertEqual(ZIMReader.rankedTitles(titles + ["Длина Волги"], query: "длина Волги"), ["Длина Волги"])
        XCTAssertFalse(ZIMReader.rankedTitles(titles, query: "Венера масса").contains("Массаи"))
        XCTAssertTrue(ZIMReader.rankedTitles(titles, query: "длина Волги", wholeTitle: true).isEmpty)
    }

    func testTitleRankingKeepsProgrammingLanguageSymbols() {
        for title in ["C", "C++", "C#"] {
            XCTAssertEqual(ZIMReader.rankedTitles(["C++", "C#", "C"], query: title), [title])
        }
        XCTAssertEqual(ZIMReader.rankedTitles(["C", "C#", "C++"], query: "язык C#"), ["C#"])
    }

    private let host = "https://lb.download.kiwix.org/zim/test/"

    private func parse(_ links: String, start: Int = 0, total: Int = 1) throws -> KiwixPage {
        let xml = """
        <feed xmlns="http://www.w3.org/2005/Atom" xmlns:os="http://a9.com/-/spec/opensearch/1.1/">
          <os:totalResults>\(total)</os:totalResults><os:startIndex>\(start)</os:startIndex>
          <entry><title>Пример</title><name>test_ru_all</name><language>rus</language>
            <author><name>Издатель</name></author><flavour>nopic</flavour>
            <tags>_ftindex:yes</tags><summary>А &amp; Б</summary>
            <updated>2026-10-10T00:00:00Z</updated>\(links)</entry>
        </feed>
        """
        return try KiwixCatalog.parse(Data(xml.utf8))
    }

    private func link(_ url: String, type: String = "application/x-zim", bytes: Int = 1024) -> String {
        #"<link rel="http://opds-spec.org/acquisition/open-access" type="\#(type)" href="\#(url)" length="\#(bytes)"/>"#
    }

    func testDirectZIMAndLegacyMetalinkIdentifySameRelease() throws {
        let url = host + "test_ru_all_nopic_2026-10.zim"
        let page = try parse(link(url), start: 32, total: 386)
        let current = try XCTUnwrap(page.books.first)
        let legacy = try XCTUnwrap(parse(link(url + ".meta4")).books.first)
        XCTAssertEqual(current, legacy)
        XCTAssertEqual(current.series, "test_ru_all|nopic")
        XCTAssertEqual(current.id, "test_ru_all_nopic_2026-10.zim.meta4")
        XCTAssertEqual(current.metalink.absoluteString, url + ".meta4")
        XCTAssertEqual(current.summary, "А & Б")
        XCTAssertEqual(current.issue, "10.2026")
        XCTAssertTrue(current.indexed)
        XCTAssertEqual(page.next, 33)
        XCTAssertEqual(page.total, 386)
        XCTAssertEqual(try JSONDecoder().decode(KiwixBook.self, from: JSONEncoder().encode(current)), legacy)

        let checksum = String(repeating: "a", count: 64)
        let xml = """
        <metalink xmlns="urn:ietf:params:xml:ns:metalink"><file name="test_ru_all_nopic_2026-10.zim">
          <size>1037</size><hash type="sha-256">\(checksum)</hash>
          <pieces><hash>part</hash></pieces>
          <url>https://mirror.example/test_ru_all_nopic_2026-10.zim</url>
          <url>https://mirror.example/test_ru_all_nopic_2026-10.zim</url>
          <url>\(url)</url><url>https://mirror.example/unrelated.zim</url>
        </file></metalink>
        """
        let download = try KiwixCatalog.parseMetalink(Data(xml.utf8), book: current)
        XCTAssertEqual(download.mirrors.map(\.absoluteString), ["https://mirror.example/test_ru_all_nopic_2026-10.zim", url])
        XCTAssertEqual(download.size, 1037)
        XCTAssertEqual(download.digest, checksum)
        for invalid in [xml.replacingOccurrences(of: checksum, with: ""),
                        xml.replacingOccurrences(of: "1037", with: "2048"),
                        xml.replacingOccurrences(of: "test_ru_all", with: "unrelated"),
                        xml.replacingOccurrences(of: "</metalink>", with: "<file name=\"test_ru_all_nopic_2026-10.zim\"/></metalink>")] {
            XCTAssertThrowsError(try KiwixCatalog.parseMetalink(Data(invalid.utf8), book: current))
        }
    }

    func testFiltersBrokenLinksWithoutLosingAValidLinkOrOffset() throws {
        let url = host + "tiny.zim"
        let good = link(url, type: "application/x-zim; charset=utf-8")
        let bad = link("https://invalid.example/file.zim")
        let page = try parse(bad + good + bad + """
            </entry><entry><title>Другое издание</title><name>duplicate</name>\(link(url + ".meta4"))
            </entry><entry><title>Пустая ссылка</title><name>bad</name>\(bad)
            """, start: 27, total: 31)
        XCTAssertEqual(page.books.map(\.id), ["tiny.zim.meta4"])
        XCTAssertEqual(page.next, 30)
        XCTAssertEqual(page.total, 31)
    }

    func testIncompatibleFeedIsNotAnEmptySearch() throws {
        for invalid in ["http://lb.download.kiwix.org/zim/a.zim", "https://lb.download.kiwix.org.example/a.zim",
                        "https://user@download.kiwix.org/zim/b.zim", host + "a.txt", host + "tiny.zim.meta4/"] {
            XCTAssertThrowsError(try parse(link(invalid)), invalid)
        }
        XCTAssertThrowsError(try parse(link(host + "tiny.zim", bytes: 0)))
        XCTAssertThrowsError(try KiwixCatalog.parse(Data("<html/>".utf8)))
        XCTAssertThrowsError(try KiwixCatalog.parse(Data("""
        <feed><entry><title>Пример</title><language>rus</language>\(link(host + "unreadable.txt"))</entry></feed>
        """.utf8)))
        let empty = try KiwixCatalog.parse(Data("<feed><totalResults>0</totalResults></feed>".utf8))
        XCTAssertTrue(empty.books.isEmpty)
        XCTAssertEqual(empty.total, 0)
        let langs = try KiwixCatalog.parse(Data("""
        <feed xmlns:dc="http://purl.org/dc/terms/"><entry><title>Russian</title><dc:language>rus</dc:language></entry></feed>
        """.utf8))
        XCTAssertEqual(langs.languages, ["rus": "Russian"])
    }

    func testSearchTrimsSpacesAndPreservesCyrillicPlusAndAmpersand() throws {
        let url = try KiwixCatalog.entriesURL(language: "rus", query: "  Тест C++ & Go\n", start: 42)
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertFalse(try XCTUnwrap(components.percentEncodedQuery).contains("+"))
        let pairs = try XCTUnwrap(components.queryItems)
        XCTAssertEqual(pairs.first { $0.name == "q" }?.value, "Тест C++ & Go")
        XCTAssertEqual(pairs.first { $0.name == "start" }?.value, "42")
        XCTAssertEqual(pairs.first { $0.name == "lang" }?.value, "rus")
        let all = try KiwixCatalog.entriesURL(language: "", query: " \n", start: 0)
        let filters = try XCTUnwrap(URLComponents(url: all, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertFalse(filters.contains { ["lang", "q"].contains($0.name) })
    }
}
