import XCTest
@testable import MantosKit

final class MessageSegmentsTests: XCTestCase {
    func testPlainText() {
        XCTAssertEqual(MessageSegments.parse("просто текст"), [.text("просто текст")])
        XCTAssertEqual(MessageSegments.parse(""), [])
    }

    func testCodeBlockWithLanguage() {
        let s = MessageSegments.parse("Вот код:\n```swift\nlet a = 1\nprint(a)\n```\nГотово.")
        XCTAssertEqual(s, [.text("Вот код:"), .code(language: "swift", body: "let a = 1\nprint(a)", isOpen: false), .text("Готово.")])
    }

    func testCodeBlockWithoutLanguage() {
        XCTAssertEqual(MessageSegments.parse("```\nx\n```"), [.code(language: nil, body: "x", isOpen: false)])
    }

    func testOpenCodeBlockWhileStreaming() {
        XCTAssertEqual(MessageSegments.parse("Смотри:\n```python\ndef f():\n    pass"),
                       [.text("Смотри:"), .code(language: "python", body: "def f():\n    pass", isOpen: true)])
        XCTAssertEqual(MessageSegments.parse("```py"), [.code(language: "py", body: "", isOpen: true)])
    }

    func testThinkBlocks() {
        XCTAssertEqual(MessageSegments.parse("<think>сначала подумаю</think>Ответ"),
                       [.think("сначала подумаю", isOpen: false), .text("Ответ")])
        XCTAssertEqual(MessageSegments.parse("<think>ещё думаю"), [.think("ещё думаю", isOpen: true)])
    }

    func testCodeInsideThinkIsNotSplit() {
        let s = MessageSegments.parse("<think>a ```b``` c</think>ok")
        XCTAssertEqual(s, [.think("a ```b``` c", isOpen: false), .text("ok")])
    }

    func testMultipleBlocksKeepOrder() {
        let s = MessageSegments.parse("a\n```\n1\n```\nb\n```js\n2\n```")
        XCTAssertEqual(s.count, 4)
        XCTAssertEqual(s[2], .text("b"))
    }

    func testEveryPrefixOfAStreamingAnswerParsesWithoutCrash() {
        let text = "<think>план</think>Вот:\n```swift\nlet x = 1\n```\nИ ещё `inline`.\n"
        var i = text.startIndex
        while i < text.endIndex {
            _ = MessageSegments.parse(String(text[text.startIndex...i]))
            i = text.index(after: i)
        }
    }
}
