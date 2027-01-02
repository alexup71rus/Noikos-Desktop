import XCTest
@testable import NoikosDesktop

final class MarkdownTablesTests: XCTestCase {
    func testTableKeepsAlignmentCellsAndSurroundingText() throws {
        let source = #"""
        **Смета**

        Расход | Сумма | Код
        :--- | ---: | :---:
        Лодки | 4800 ₽ | `x|y`
        Пироги\|чай | 2400 ₽
        Залог | 500 ₽ | А | Лишнее

        Всего 7700 ₽.
        """#
        let header = MarkdownTableHeader(values: ["Расход", "Сумма", "Код"], alignments: [.leading, .trailing, .center])
        XCTAssertEqual(AnswerMarkdownBlock.parse(source), [
            .text("**Смета**"),
            .table(header, rows: [
                ["Лодки", "4800 ₽", "`x|y`"],
                ["Пироги|чай", "2400 ₽", ""],
                ["Залог", "500 ₽", "А"]
            ]),
            .text("Всего 7700 ₽.")
        ])
    }

    func testOnlyCompleteTableHeadersAndUnfencedRowsRenderAsTables() {
        let text = "| A | B |\n| --- |"
        XCTAssertEqual(AnswerMarkdownBlock.parse(text), [.text(text)])
        XCTAssertEqual(AnswerMarkdownBlock.parse("Обычный текст с A | B."), [.text("Обычный текст с A | B.")])
        XCTAssertEqual(AnswerMarkdownBlock.parse("Обычный текст с ```inline```."), [.text("Обычный текст с ```inline```.")])
        let table = "| A | B |\n| --- | --- |\n| 1 | 2 |"
        XCTAssertEqual(AnswerMarkdownBlock.parse("~~~text\n" + table + "\n~~~"), [.code(language: "text", content: table)])
        XCTAssertEqual(AnswerMarkdownBlock.parse("````text\n```\n" + table + "\n````"),
                       [.code(language: "text", content: "```\n" + table)])
        XCTAssertEqual(AnswerMarkdownBlock.parse("```\n" + table), [.code(language: "", content: table)])
        XCTAssertEqual(AnswerMarkdownBlock.parse("    | A | B |\n    | --- | --- |"),
                       [.text("    | A | B |\n    | --- | --- |")])
    }

    func testColumnsCompressBeforeTheyRequireHorizontalScrolling() {
        let header = MarkdownTableHeader(values: ["Маршрут вдоль озера", "Время", "Цена"],
                                         alignments: [.leading, .center, .trailing])
        let rows = [["У съезда с главной дороги", "09:25", "1800 ₽"]]
        for (viewport, unit) in [(264.0, 7.0), (435.0, 7.0), (435.0, 10.0)] {
            let widths = header.columnWidths(rows: rows, viewport: viewport, unit: unit)
            XCTAssertEqual(widths.reduce(0, +), viewport, accuracy: 0.01)
            XCTAssertTrue(widths.allSatisfy { $0 >= unit * 10 })
            XCTAssertGreaterThan(widths[0], widths[1])
        }
        let scroll = header.columnWidths(rows: rows, viewport: 180, unit: 7)
        XCTAssertGreaterThan(scroll.reduce(0, +), 180)
    }
}
