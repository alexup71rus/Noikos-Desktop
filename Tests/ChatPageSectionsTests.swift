import Foundation
import XCTest
@testable import NoikosDesktop

final class ChatPageSectionsTests: XCTestCase {
    func testReadPagesUseVerifiedActivityAndKeepTheOtherRepresentation() {
        let address = URL(string: "https://example.org/article")!
        let savedSearch = SearchPage(title: "Сохранённый результат", url: address, savedDate: "2026-12-30")
        let liveSearch = SearchPage(title: "Онлайн-результат", url: address)
        let savedRead = SearchPage(title: "Прочитанная копия", url: address, snippet: "Фрагмент",
                                   savedDate: "2026-12-30", startOffset: 120, revision: "revision")
        let failed = SearchPage(title: "Не прочитано", url: URL(string: "https://example.org/unread")!)
        let unverified = SearchPage(title: "Только найдено", url: URL(string: "https://example.org/found")!)
        let unsupported = SearchPage(title: "Неверная схема", url: URL(string: "file:///tmp/private")!)
        let activities = [
            ToolActivity(name: ToolActivity.label("web_search"), detail: "", privateRead: false,
                         search: SearchEvidence(provider: "Noikos Search", pages: [savedSearch, liveSearch])),
            ToolActivity(name: ToolActivity.label("web_read"), detail: "", privateRead: false,
                         search: SearchEvidence(provider: "Noikos Search · выдержка", pages: [savedRead]), result: "done"),
            ToolActivity(name: ToolActivity.label("web_read"), detail: "", privateRead: false,
                         search: SearchEvidence(provider: "Страница", pages: [failed]), result: "error", failed: true)
        ]
        let pages = ChatPageSections(sources: [savedSearch, unverified, unsupported], activities: activities)
        XCTAssertEqual(pages.read.map(\.title), ["Прочитанная копия"])
        XCTAssertEqual(pages.read.first?.startOffset, 120)
        XCTAssertEqual(pages.found.map(\.title), ["Онлайн-результат", "Только найдено"])
    }
}
